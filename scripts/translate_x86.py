#!/usr/bin/env python3
"""Lower ExtraSmolNES's ARM64 instruction subset to x86-64 Mach-O assembly.

The emulator's labels, constants and data layout stay shared. Most ARM
registers live in a per-entry spill area. The hot registers, emulator
pointer and separate ARM stack pointer get fixed x86 registers. Native
calls use the Darwin x86-64 ABI; the audio callback gets its own spills.
"""

import argparse
import ast
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path
import re
import sys


PINNED = {
    "x0": "bx", "x1": "r8", "x2": "r9", "x3": "r10", "x9": "r11",
    "x19": "bp", "x20": "r12", "x28": "r15", "sp": "r14",
}
CONDITION = {
    "eq": "e", "ne": "ne", "lt": "l", "le": "le", "gt": "g", "ge": "ge",
    "lo": "b", "cc": "b", "ls": "be", "hi": "a", "hs": "ae", "cs": "ae",
    "mi": "s", "pl": "ns", "vs": "o", "vc": "no",
}
FLAG_WRITERS = {"cmp", "cmn", "tst", "subs", "adds", "ands", "fcmp", "ccmp"}
NATIVE_ARGS = {
    "_open": 2, "_lseek": 3, "_mmap": 6, "_munmap": 2, "_close": 1,
    "_usleep": 1, "_write": 3, "_memcpy": 3, "_puts": 1, "_powf": 0,
    "_objc_getClass": 1, "_sel_registerName": 1, "_objc_msgSend": 6,
    "_objc_autoreleasePoolPush": 0, "_objc_autoreleasePoolPop": 1,
    "_CGColorSpaceCreateDeviceRGB": 0, "_CGColorSpaceRelease": 1,
    "_CGBitmapContextCreate": 7, "_CGBitmapContextCreateImage": 1,
    "_CGImageRelease": 1, "_CGContextRelease": 1,
    "_AudioQueueNewOutput": 7, "_AudioQueueAllocateBuffer": 3,
    "_AudioQueueEnqueueBuffer": 4, "_AudioQueueStart": 2,
    "_AudioQueueStop": 2, "_AudioQueueDispose": 2,
}
REGISTER = re.compile(r"[wx](?:[0-9]|[12][0-9]|30)|[wx]zr|sp")
VECTOR = re.compile(r"[sd](?:[0-9]|1[0-5])")
SIZE = {8: "byte", 16: "word", 32: "dword", 64: "qword"}


def reg(base, width):
    if base.startswith("r"):
        return base + {8: "b", 16: "w", 32: "d", 64: ""}[width]
    return {8: base[0] + "l" if base in ("ax", "bx", "cx", "dx") else base + "l",
            16: base, 32: "e" + base, 64: "r" + base}[width]


def split_args(text):
    # The only quoted operand with an embedded delimiter in nes.s can
    # be a character literal. Brackets hold complete memory operands.
    token = r"(?:\[[^\]]+\]!?|'(?:\\.|[^'\\])'|[^,\[']+)+"
    return [part.group().strip() for part in re.finditer(token, text)]


def immediate(value):
    if not value.startswith("#"):
        raise ValueError(f"expected an immediate, got {value}")
    return re.sub(r"'(?:\\.|[^'\\])'", lambda m: str(ord(ast.literal_eval(m[0]))), value[1:])


def width(arm):
    return 32 if arm != "sp" and arm.startswith(("w", "s")) else 64


def storage(arm):
    if arm == "sp":
        return PINNED[arm], None
    xreg = "x" + arm[1:]
    if xreg in PINNED:
        return PINNED[xreg], None
    return None, 8 * int(arm[1:])


def xmm(arm):
    if not VECTOR.fullmatch(arm):
        raise ValueError(f"unsupported vector register: {arm}")
    return f"xmm{arm[1:]}"


@dataclass
class Line:
    number: int
    label: str
    op: str
    args: list[str]
    raw: str
    flags_out: bool = False


def parse(source):
    lines = []
    numeric = defaultdict(list)
    labels = {}
    for number, text in enumerate(source.splitlines(), 1):
        text = text.partition("//")[0].strip()
        if not text:
            continue
        match = re.match(r"([\w.]+):\s*(.*)", text)
        label = ""
        if match:
            label, text = match.groups()
            if label.isdigit():
                local = f"Larm_{label}_{number}"
                numeric[label].append((len(lines), local))
                label = local
            labels[label] = len(lines)
        op, _, args = re.sub(r"\s+", " ", text, count=1).partition(" ")
        lines.append(Line(number, label, op, split_args(args), text))

    for index, line in enumerate(lines):
        if line.op in {"b", "bl", "cbz", "cbnz", "tbz", "tbnz"} or line.op.startswith("b."):
            target = re.fullmatch(r"(\d+)([bf])", line.args[-1])
            if target:
                number, direction = target.groups()
                options = numeric[number]
                if direction == "b":
                    line.args[-1] = next(name for position, name in reversed(options) if position <= index)
                else:
                    line.args[-1] = next(name for position, name in options if position > index)

    # Instructions which leave NZCV alone on ARM must leave the host flags
    # alone if they are subsequently used. Propagate liveness through the
    # branches and loops. Calls define flags under the internal convention.
    live_in = [False] * (len(lines) + 1)
    changed = True
    while changed:
        changed = False
        for index in range(len(lines) - 1, -1, -1):
            line = lines[index]
            op = line.op
            target = labels.get(line.args[-1]) if line.args else None
            out = live_in[index + 1] if op not in {"b", "ret"} else False
            if target is not None and (op in {"b", "cbz", "cbnz", "tbz", "tbnz"} or op.startswith("b.")):
                out = out or live_in[target]
            used = op.startswith("b.") or op in {"ccmp", "csel", "cset", "cneg", "fcsel"}
            incoming = used or (out and op not in FLAG_WRITERS | {"bl"})
            line.flags_out = out
            if incoming != live_in[index]:
                live_in[index] = incoming
                changed = True
    return lines


class Translator:
    def __init__(self, source):
        self.lines = parse(source)
        self.code = []
        self.stubs = set()
        self.local = 0
        self.frame_pointer_live = any(
            re.search(r"\b[wx]29\b", operand)
            for line in self.lines
            for index, operand in enumerate(line.args)
            if not (index < 2 and line.op in {"stp", "ldp"})
            and not (index == 0 and line.op == "add")
        )

    def emit(self, *instructions):
        self.code.extend(instructions)

    def local_label(self):
        self.local += 1
        return f"Lx86_{self.local}"

    def read(self, arm, scratch, bits=None, sign_extended=False):
        bits = bits or width(arm)
        if arm in {"wzr", "xzr"}:
            return "0"
        if not REGISTER.fullmatch(arm) or arm == "x30":
            raise ValueError(f"unsupported source register: {arm}")
        pinned, spill = storage(arm)
        if sign_extended:
            operand = reg(pinned, 32) if pinned else f"dword ptr [r13 + {spill}]"
            self.emit(f"movsxd {reg(scratch, 64)}, {operand}")
            return reg(scratch, 64)
        if pinned:
            return reg(pinned, bits)
        return f"{SIZE[bits]} ptr [r13 + {spill}]"

    def read_to(self, arm, scratch, bits=None, sign_extended=False):
        operand = self.read(arm, scratch, bits, sign_extended)
        target = reg(scratch, bits or width(arm))
        if operand != target:
            self.emit(f"mov {target}, {operand}")
        return target

    def write(self, arm, scratch):
        if arm in {"xzr", "wzr"}:
            return
        pinned, spill = storage(arm)
        if pinned:
            if pinned != scratch:
                self.emit(f"mov {reg(pinned, width(arm))}, {reg(scratch, width(arm))}")
        else:
            self.emit(f"mov qword ptr [r13 + {spill}], {reg(scratch, 64)}")

    def move(self, dest, src):
        # Directly move between pinned registers and spills when widths permit.
        pinned, spill = storage(dest)
        bits = width(dest)
        if src.startswith("#"):
            arg = immediate(src)
            constant = int(arg, 0) if re.fullmatch(r"-?(?:[0-9]+|0x[0-9a-fA-F]+)", arg) else None
            if pinned:
                self.emit(f"mov {reg(pinned, bits)}, {arg}")
            elif constant is not None and (0 if bits == 32 else -0x80000000) <= constant < 0x80000000:
                self.emit(f"mov qword ptr [r13 + {spill}], {arg}")
            else:
                self.emit(f"mov {reg('ax', bits)}, {arg}")
                self.write(dest, "ax")
        elif pinned:
            self.emit(f"mov {reg(pinned, bits)}, {self.read(src, 'ax')}")
        else:
            self.read_to(src, "ax")
            self.write(dest, "ax")

    def operand(self, arm, scratch, bits, modifier=None):
        if arm.startswith("#"):
            value = immediate(arm)
            if modifier:
                shift, count = modifier.split()
                if shift != "lsl":
                    raise ValueError(f"unsupported immediate modifier: {modifier}")
                value = f"(({value}) << {immediate(count)})"
            if bits == 64 and re.fullmatch(r"0x[\da-fA-F]+", value) and int(value, 16) > 0x7FFFFFFF:
                self.emit(f"mov {reg(scratch, 64)}, {value}")
                return reg(scratch, 64)
            return value

        if not modifier:
            return self.read(arm, scratch, bits)
        shift, _, count = modifier.partition(" ")
        if shift in {"uxtw", "sxtw"}:
            if shift == "uxtw":
                # Moving a w register into an x register zero extends it.
                self.read_to(arm, scratch, 32)
            else:
                self.read(arm, scratch, 64, sign_extended=True)
            shift = "lsl"
        else:
            self.read_to(arm, scratch, bits)
        if count:
            self.emit(f"{ {'lsl': 'shl', 'lsr': 'shr', 'asr': 'sar'}[shift] } "
                      f"{reg(scratch, bits)}, {immediate(count)}")
        return reg(scratch, bits)

    def address(self, address, post=None):
        if not address.startswith("["):
            return "rip", f" + {address}", None
        update = address.endswith("!")
        parts = split_args(address[1:-2] if update else address[1:-1])
        base = parts[0]
        pinned, _ = storage(base)
        host = pinned or "dx"
        self.read_to(base, host)
        offset = ""
        if len(parts) > 1:
            if parts[1].startswith("#"):
                offset = f" + ({immediate(parts[1])})"
            else:
                index = parts[1]
                count = 0
                if len(parts) > 2:
                    extend, _, amount = parts[2].partition(" ")
                    if amount:
                        count = int(immediate(amount), 0)
                    if extend == "sxtw":
                        self.read(index, "si", 64, sign_extended=True)
                    elif extend in {"uxtw", "lsl"}:
                        self.read_to(index, "si")
                    else:
                        raise ValueError(f"unsupported index modifier: {parts[2]}")
                else:
                    self.read_to(index, "si")
                offset = f" + rsi*{1 << count}"
        if update:
            self.emit(f"lea {reg(host, 64)}, [{reg(host, 64)}{offset}]")
            self.write(base, host)
            offset = ""
        return reg(host, 64), offset, (base, host, post) if post else None

    def memory(self, op, args):
        pair = op in {"ldp", "stp"}
        loads = op.startswith("ld")
        registers = args[:2] if pair else args[:1]
        addr_idx = len(registers)
        host, offset, update = self.address(args[addr_idx], next(iter(args[addr_idx + 1:]), None))
        slot_bits = width(registers[0])
        # A post-indexed load must read through the old base even when
        # storing its result to another pinned register.
        if pair and loads and host in {reg(storage(r)[0], 64) for r in registers
                                       if REGISTER.fullmatch(r) and r != "x30" and storage(r)[0]}:
            self.emit(f"mov rdx, {host}")
            host = "rdx"
        for index, arm in enumerate(registers):
            # ARM's link register is saved on the emulated stack; the native
            # call instruction already keeps its return address separately.
            if arm == "x30" or (arm == "x29" and not self.frame_pointer_live):
                continue
            displacement = f" + {index * (slot_bits // 8)}" if index else ""
            bits = {"ldrb": 8, "strb": 8, "ldrh": 16, "strh": 16,
                    "ldrsb": 8, "ldrsh": 16, "ldrsw": 32}.get(op, slot_bits)
            operand = f"{SIZE[bits]} ptr [{host}{offset}{displacement}]"
            if VECTOR.fullmatch(arm):
                insn = "movss" if bits == 32 else "movsd"
                self.emit(f"{insn} {xmm(arm)}, {operand}" if loads else f"{insn} {operand}, {xmm(arm)}")
            elif loads:
                pinned, _ = storage(arm)
                scratch = pinned or "ax"
                insn = "mov"
                if op in {"ldrsb", "ldrsh", "ldrsw"}:
                    insn = "movsxd" if bits == 32 else "movsx"
                elif bits < 32:
                    insn = "movzx"
                self.emit(f"{insn} {reg(scratch, width(arm))}, {operand}")
                self.write(arm, scratch)
            else:
                value = self.read(arm, "ax", bits)
                if "ptr" in value:
                    self.emit(f"mov {reg('ax', bits)}, {value}")
                    value = reg("ax", bits)
                self.emit(f"mov {operand}, {value}")
        if update:
            base, scratch, post = update
            self.emit(f"lea {reg(scratch, 64)}, [{reg(scratch, 64)} + ({immediate(post)})]")
            self.write(base, scratch)

    def arithmetic(self, op, args):
        destination, first, *rest = args
        bits = width(destination)
        insn = {"add": "add", "adds": "add", "sub": "sub", "subs": "sub",
                "and": "and", "ands": "and", "orr": "or", "eor": "xor",
                "bic": "and", "mul": "imul"}[op]
        modifier = rest[1] if len(rest) > 1 else None
        pinned, _ = storage(destination)
        if op in {"add", "sub"} and rest[0].startswith("#"):
            # LEA uses 64-bit address computation and truncates for Wd.
            left = self.read_to(first, "ax", 64) if not storage(first)[0] else self.read(first, "ax", 64)
            right = self.operand(rest[0], "dx", bits, modifier)
            if not right.startswith("r"):
                scratch = pinned or "ax"
                sign = "-" if op == "sub" else "+"
                self.emit(f"lea {reg(scratch, bits)}, [{left} {sign} ({right})]")
                self.write(destination, scratch)
                return

        if op == "add" and REGISTER.fullmatch(rest[0]) and rest[0] not in {"wzr", "xzr"}:
            shift, _, amount = (modifier or "lsl").partition(" ")
            count = int(immediate(amount), 0) if amount else 0
            if shift in {"lsl", "uxtw", "sxtw"} and count <= 3:
                left = self.read(first, "ax", 64)
                if left == "0" or "ptr" in left:
                    left = self.read_to(first, "ax", 64)
                if shift == "uxtw":
                    self.read_to(rest[0], "dx", 32)
                    right = "rdx"
                else:
                    right = self.read(rest[0], "dx", 64, sign_extended=(shift == "sxtw"))
                    if "ptr" in right:
                        right = self.read_to(rest[0], "dx", 64)
                scratch = pinned or "ax"
                self.emit(f"lea {reg(scratch, bits)}, [{left} + {right}*{1 << count}]")
                self.write(destination, scratch)
                return

        rhs_pinned = storage(rest[0])[0] if REGISTER.fullmatch(rest[0]) and not rest[0].endswith("zr") else None
        scratch = pinned if destination == first or pinned != rhs_pinned else None
        scratch = scratch or "ax"
        left = self.read_to(first, scratch, bits)
        right = self.operand(rest[0], "dx", bits, modifier)
        if op == "bic":
            if rest[0].startswith("#") and right != "rdx":
                right = f"~({right})"
            else:
                if right != reg("dx", bits):
                    self.emit(f"mov {reg('dx', bits)}, {right}")
                self.emit(f"not {reg('dx', bits)}")
                right = reg("dx", bits)
        self.emit(f"{insn} {left}, {right}")
        self.write(destination, scratch)

    def compare(self, op, first, second, modifier=None):
        bits = width(first)
        a = self.read(first, "ax", bits)
        b = self.operand(second, "dx", bits, modifier)
        if op == "cmn" or a == "0" or ("ptr" in a and "ptr" in b):
            a = self.read_to(first, "ax", bits)
        if op == "tst" and "ptr" in b:
            self.emit(f"mov {reg('dx', bits)}, {b}")
            b = reg("dx", bits)
        self.emit(f"{ {'cmp': 'cmp', 'tst': 'test', 'cmn': 'add'}[op] } {a}, {b}")
        if op == "cmn":
            self.emit("cmc")
        elif op == "tst":
            # ARM ANDS clears C, represented as x86's borrow flag.
            self.emit("stc")

    def conditional_jump(self, op, args, flags_out):
        arm, *rest, target = args
        if flags_out:
            self.emit("pushfq")
        if op.startswith("cb"):
            operand = self.read(arm, "ax")
            if "ptr" in operand:
                self.emit(f"cmp {operand}, 0")
            else:
                self.emit(f"test {operand}, {operand}")
            branch = "e" if op == "cbz" else "ne"
        else:
            bit = int(immediate(rest[0]), 0)
            mask = 1 << bit
            if width(arm) == 64 and bit >= 31:
                self.emit(f"bt {self.read(arm, 'ax')}, {bit}")
                branch = "nc" if op == "tbz" else "c"
            else:
                self.emit(f"test {self.read(arm, 'ax')}, {mask}")
                branch = "e" if op == "tbz" else "ne"
        if flags_out:
            fallthrough = self.local_label()
            opposite = {"e": "ne", "ne": "e", "nc": "c", "c": "nc"}[branch]
            self.emit(f"j{opposite} {fallthrough}", "popfq", f"jmp {target}", f"{fallthrough}:", "popfq")
        else:
            self.emit(f"j{branch} {target}")

    def integer(self, op, args):
        dest, *src = args
        bits = width(dest)
        accum = reg("ax", bits)
        if op in {"ubfx", "sbfx", "bfi", "bfxil"}:
            arm, pos, length = src
            start = int(immediate(pos), 0)
            count = int(immediate(length), 0)
            mask = (1 << count) - 1
            self.read_to(arm, "ax")
            if op in {"bfi", "bfxil"}:
                insert_at = start if op == "bfi" else 0
                if op == "bfxil" and start:
                    self.emit(f"shr {accum}, {start}")
                self.emit(f"and {accum}, {mask}")
                if insert_at:
                    self.emit(f"shl {accum}, {insert_at}")
                self.read_to(dest, "dx")
                self.emit(f"and {reg('dx', bits)}, {~(mask << insert_at)}", f"or {accum}, {reg('dx', bits)}")
            elif op == "sbfx":
                if bits - start - count:
                    self.emit(f"shl {accum}, {bits - start - count}")
                self.emit(f"sar {accum}, {bits - count}")
            else:
                if start:
                    self.emit(f"shr {accum}, {start}")
                if start + count < bits:
                    self.emit(f"and {accum}, {mask}")
        elif op in {"lsl", "lsr", "asr", "ror"}:
            self.read_to(src[0], "ax")
            if src[1].startswith("#"):
                count = immediate(src[1])
            else:
                self.read_to(src[1], "cx")
                count = "cl"
            self.emit(f"{ {'lsl': 'shl', 'lsr': 'shr', 'asr': 'sar', 'ror': 'ror'}[op] } {accum}, {count}")
        elif op in {"movz", "movk"}:
            position = int(immediate(src[1].split()[1]), 0) if len(src) > 1 else 0
            value = int(immediate(src[0]), 0) << position
            if op == "movz":
                self.emit(f"mov {accum}, {value}")
            else:
                self.read_to(dest, "ax")
                self.emit(f"and {accum}, {~(0xFFFF << position)}", f"or {accum}, {value}")
        elif op == "udiv":
            self.read_to(src[0], "ax")
            divisor = self.read(src[1], "cx")
            self.emit("xor edx, edx", f"div {divisor}")
        elif op in {"madd", "msub"}:
            self.read_to(src[0], "ax")
            self.emit(f"imul {accum}, {self.read(src[1], 'dx')}")
            if op == "msub":
                self.emit(f"neg {accum}")
            self.emit(f"add {accum}, {self.read(src[2], 'dx')}")
        elif op in {"mvn", "neg"}:
            self.read_to(src[0], "ax")
            self.emit(f"{'not' if op == 'mvn' else 'neg'} {accum}")
        elif op == "sxtb":
            self.emit(f"movsx {accum}, {self.read(src[0], 'dx', 8)}")
        elif op == "uxtb":
            self.emit(f"movzx {accum}, {self.read(src[0], 'dx', 8)}")
        elif op in {"sxth", "uxth"}:
            self.emit(f"{'movsx' if op == 'sxth' else 'movzx'} {accum}, {self.read(src[0], 'dx', 16)}")
        else:
            raise ValueError(f"unsupported integer instruction: {op}")
        self.write(dest, "ax")

    def select(self, op, args, flags_out):
        dest, *operands, condition = args
        suffix = CONDITION[condition]
        if op == "cset":
            self.emit(f"set{suffix} al", "movzx eax, al")
            self.write(dest, "ax")
        elif op == "fcsel":
            selected = self.local_label()
            self.emit(f"movaps xmm14, {xmm(operands[1])}", f"j{suffix} {selected}",
                      f"movaps {xmm(dest)}, xmm14")
            done = self.local_label()
            self.emit(f"jmp {done}", f"{selected}:", f"movaps {xmm(dest)}, {xmm(operands[0])}", f"{done}:")
        else:
            bits = width(dest)
            self.read_to(operands[-1], "ax")
            if op == "csel":
                selected = self.read(operands[0], "dx")
                if selected == "0":
                    self.emit(f"mov {reg('dx', bits)}, 0")
                    selected = reg("dx", bits)
                self.emit(f"cmov{suffix} {reg('ax', bits)}, {selected}")
            else:
                changed = self.local_label()
                done = self.local_label()
                if flags_out:
                    self.emit("pushfq")
                self.emit(f"j{suffix} {changed}", f"jmp {done}", f"{changed}:", f"neg {reg('ax', bits)}", f"{done}:")
                if flags_out:
                    self.emit("popfq")
            self.write(dest, "ax")

    def floating_point(self, op, args):
        raw_dest, *operands = args
        dest = xmm(raw_dest) if VECTOR.fullmatch(raw_dest) else raw_dest
        kind = "ss" if raw_dest.startswith("s") else "sd"
        if op == "movi":
            if operands != ["#0"]:
                raise ValueError("movi only supports a zero constant")
            self.emit(f"xorps {dest}, {dest}")
        elif op == "fmov":
            self.emit(f"movaps {dest}, {xmm(operands[0])}")
        elif op == "scvtf":
            self.emit(f"cvtsi2{kind} {dest}, {self.read(operands[0], 'ax')}")
        elif op == "fcvtzs":
            self.emit(f"cvtts{'s' if width(operands[0]) == 32 else 'd'}2si "
                      f"{reg('ax', width(raw_dest))}, {xmm(operands[0])}")
            self.write(raw_dest, "ax")
        elif op == "fcmp":
            if operands[0] == "#0.0":
                self.emit("xorps xmm14, xmm14")
                second = "xmm14"
            else:
                second = xmm(operands[0])
            self.emit(f"ucomi{kind} {dest}, {second}")
        elif op == "fmadd":
            # The palette operands are finite, bounded floats. Multiply
            # and accumulate in double precision before rounding to float.
            first, second, third = map(xmm, operands)
            self.emit(f"cvtss2sd xmm14, {first}", f"cvtss2sd xmm15, {second}", "mulsd xmm14, xmm15",
                      f"cvtss2sd xmm15, {third}", "addsd xmm14, xmm15", f"cvtsd2ss {dest}, xmm14")
        else:
            first, second = map(xmm, operands)
            insn = {"fadd": "add", "fsub": "sub", "fmul": "mul", "fdiv": "div"}[op] + kind
            if dest == first:
                self.emit(f"{insn} {dest}, {second}")
            elif dest == second:
                self.emit(f"movaps xmm14, {first}", f"{insn} xmm14, {second}", f"movaps {dest}, xmm14")
            else:
                self.emit(f"movaps {dest}, {first}", f"{insn} {dest}, {second}")

    def translate(self, line, last):
        op, args = line.op, line.args
        if not op or op.startswith("."):
            self.emit(line.raw)
        elif op in {"b", "bl"}:
            target = args[0]
            if target.startswith("_"):
                if target == "_printf":
                    # Darwin AArch64 varargs are always passed on the ARM stack.
                    if not last or last.op != "adr" or last.args[0] != "x0":
                        raise ValueError("printf format must be set using adr before the call")
                    fmt = next(source.raw for source in self.lines if source.label == last.args[1])
                    count = sum(2 if token.startswith("%.*") else 1
                                for token in re.findall(r"%[^%]*?[a-zA-Z]", fmt))
                    stub = f"Lx86_printf_{count}"
                else:
                    if target not in NATIVE_ARGS:
                        raise ValueError(f"missing signature for external symbol {target}")
                    stub = f"Lx86_call{target}"
                    count = 0
                self.stubs.add((stub, target, count))
                target = stub
            self.emit(f"{'call' if op == 'bl' else 'jmp'} {target}")
        elif op.startswith("b."):
            # SSE comparisons use the x86 unsigned condition family.
            suffix = CONDITION[op[2:]]
            if last and last.op == "fcmp":
                suffix = {"l": "b", "le": "be", "g": "a", "ge": "ae"}.get(suffix, suffix)
            self.emit(f"j{suffix} {args[0]}")
        elif op in {"cbz", "cbnz", "tbz", "tbnz"}:
            self.conditional_jump(op, args, line.flags_out)
        elif op == "ret":
            self.emit("ret")
        elif op in {"cmp", "cmn", "tst"}:
            self.compare(op, *args)
        elif op == "ccmp":
            yes = self.local_label()
            done = self.local_label()
            raw_flags = int(immediate(args[2]), 0)
            if raw_flags not in {0, 4}:
                raise ValueError("unsupported ccmp NZCV fallback")
            self.emit(f"j{CONDITION[args[3]]} {yes}", f"mov eax, {1 if not raw_flags else 0}",
                      "cmp eax, 0", "stc", f"jmp {done}", f"{yes}:")
            self.compare("cmp", args[0], args[1])
            self.emit(f"{done}:")
        elif op in {"adr", "adrp"}:
            dest, label = args
            pinned, _ = storage(dest)
            scratch = pinned or "ax"
            self.emit(f"lea {reg(scratch, 64)}, [rip + {label.removesuffix('@PAGE')}]")
            self.write(dest, scratch)
        elif op == "mov":
            self.move(*args)
        elif op in {"add", "adds", "sub", "subs", "and", "ands", "orr", "eor", "bic", "mul"}:
            if args[2].endswith("@PAGEOFF"):
                # The preceding adrp already emitted the full RIP-relative address.
                target = args[2].removesuffix("@PAGEOFF")
                if (op != "add" or args[0] != args[1] or not last
                        or last.op != "adrp" or last.args != [args[0], target + "@PAGE"]):
                    raise ValueError("unpaired @PAGEOFF relocation")
                return
            if args[0] != "x29" or self.frame_pointer_live:
                self.arithmetic(op, args)
            if op == "adds":
                self.emit("cmc")
            elif op == "ands":
                self.emit("stc")
        elif op in {"csel", "cset", "cneg", "fcsel"}:
            self.select(op, args, line.flags_out)
        elif op in {"ldr", "ldp", "ldrb", "ldrh", "ldar", "ldrsb", "ldrsh", "ldrsw",
                    "str", "stp", "strb", "strh", "stlr"}:
            self.memory(op, args)
        elif op in {"movi", "fmov", "scvtf", "fcvtzs", "fcmp", "fmadd", "fadd", "fsub", "fmul", "fdiv"}:
            self.floating_point(op, args)
        else:
            self.integer(op, args)

    def native_entry(self, name, count):
        # Reserve an independent ARM stack and spill bank on the native
        # stack. Only _main and the OS audio callback enter with the C ABI.
        frame = 4096 + 256 + 8
        saved = ("rbp", "rbx", "r12", "r13", "r14", "r15")
        self.emit(f"{name}:")
        self.emit(*(f"push {register}" for register in saved))
        self.emit(f"sub rsp, {frame}", "lea r13, [rsp + 4096]", "mov r14, r13",
                  "xor r15d, r15d", "xor r12d, r12d", "xor ebp, ebp")
        self.emit("mov ebx, edi" if name == "_main" else "mov rbx, rdi")
        if count >= 2:
            self.emit("mov r8, rsi")
        if count >= 3:
            self.emit("mov r9, rdx")
        self.emit(f"call Larm{('_' if not name.startswith('_') else '') + name}",
                  "mov rax, rbx", f"add rsp, {frame}")
        self.emit(*(f"pop {register}" for register in reversed(saved)))
        self.emit("ret")

    def native_call(self, stub, target, varargs):
        # Translated calls may have either stack alignment. Keep the real
        # return address separate and put outgoing stack arguments first.
        self.emit(f"{stub}:", "mov rax, rsp", "and rsp, -16")
        stack_args = max(0, varargs - 5) if target == "_printf" else max(0, NATIVE_ARGS[target] - 6)
        payload = 64 if target == "_powf" else max(32 if target == "_objc_msgSend" else 0, stack_args * 8)
        frame = (payload + 8 + 15) & ~15
        self.emit(f"sub rsp, {frame}", f"mov qword ptr [rsp + {payload}], rax")
        sysv_args = ("rdi", "rsi", "rdx", "rcx", "r8", "r9")
        if target == "_printf":
            self.emit("mov rdi, rbx")
            for index in range(varargs):
                operand = f"qword ptr [r14 + {8 * index}]"
                if index < 5:
                    self.emit(f"mov {sysv_args[index + 1]}, {operand}")
                else:
                    self.emit(f"mov rax, {operand}", f"mov qword ptr [rsp + {8 * (index - 5)}], rax")
            self.emit("xor eax, eax")
        else:
            count = NATIVE_ARGS[target]
            for index in range(count):
                operand = self.read(f"x{index}", "ax")
                if index < 6:
                    self.emit(f"mov {sysv_args[index]}, {operand}")
                else:
                    self.emit(f"mov rax, {operand}", f"mov qword ptr [rsp + {8 * (index - 6)}], rax")
            if target == "_open":
                self.emit("xor eax, eax")
            elif target == "_objc_msgSend":
                invoke = self.local_label()
                self.emit(f"cmp {self.read('w12', 'ax')}, S_INITWIN", f"jne {invoke}")
                self.emit(*(f"movsd qword ptr [rsp + {8 * i}], xmm{i}" for i in range(4)))
                self.emit(f"{invoke}:", "xor eax, eax")
            elif target == "_powf":
                self.emit(*(f"movsd qword ptr [rsp + {8 * i}], xmm{i + 8}" for i in range(8)))
        self.emit(f"call {target}")
        if target == "_powf":
            self.emit(*(f"movsd xmm{i + 8}, qword ptr [rsp + {8 * i}]" for i in range(8)))
        self.emit("mov rbx, rax", f"mov rsp, qword ptr [rsp + {payload}]", "ret")

    def generate(self):
        self.emit("// Generated by scripts/translate_x86.py from nes.s.", ".intel_syntax noprefix")
        previous = None
        for line in self.lines:
            if line.label:
                if line.label == "_main":
                    self.native_entry("_main", 2)
                    self.emit("Larm_main:")
                elif line.label == "audio_cb":
                    self.native_entry("audio_cb", 3)
                    self.emit("Larm_audio_cb:")
                else:
                    self.emit(f"{line.label}:")
            start = len(self.code)
            try:
                self.translate(line, previous)
            except (KeyError, ValueError, StopIteration) as error:
                raise ValueError(f"line {line.number}: {line.raw}: {error}") from error
            if (line.flags_out and line.op not in FLAG_WRITERS
                    and any(insn.partition(" ")[0] in {
                        "add", "sub", "and", "or", "xor", "neg", "shr", "shl", "sar", "ror", "imul", "div"
                    } for insn in self.code[start:]) and line.op != "cneg"):
                self.code[start:start] = ["pushfq"]
                self.emit("popfq")
            if line.op:
                previous = line
        self.emit(".section __TEXT,__text,regular,pure_instructions")
        for stub in sorted(self.stubs):
            self.native_call(*stub)
        return "\n".join(self.code) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    args = parser.parse_args()
    try:
        sys.stdout.write(Translator(args.source.read_text()).generate())
    except ValueError as error:
        parser.exit(1, f"{args.source}: {error}\n")


if __name__ == "__main__":
    main()
