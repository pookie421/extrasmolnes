#!/usr/bin/env python3
"""Run synthetic and external ROM tests, optionally comparing two binaries."""

from __future__ import annotations

import argparse
import os
import platform
import struct
import subprocess
import sys
import tempfile
import time
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

REPO_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
NATIVE_TARGET = "nes-x86_64" if platform.machine() == "x86_64" else "nes"


class TestFailure(Exception):
    """A ROM failed to execute or reported an unexpected result."""


def require(condition, message):
    if not condition:
        raise TestFailure(message)


class MiniAsm6502:
    """Minimal 6502 assembler for self-contained iNES regression tests."""

    def __init__(self, org=0xC000):
        self.org = org
        self.buf = bytearray()
        self.labels = {}
        self.fixups = []

    def pc(self):
        return self.org + len(self.buf)

    def label(self, name):
        self.labels[name] = self.pc()

    def emit(self, *bs):
        self.buf.extend(bs)

    def sei(self): self.emit(0x78)
    def cli(self): self.emit(0x58)
    def sec(self): self.emit(0x38)
    def nop(self): self.emit(0xEA)
    def pha(self): self.emit(0x48)
    def pla(self): self.emit(0x68)
    def rti(self): self.emit(0x40)
    def txa(self): self.emit(0x8A)
    def inx(self): self.emit(0xE8)
    def dey(self): self.emit(0x88)
    def kil(self): self.emit(0x02)
    def lda_imm(self, v): self.emit(0xA9, v & 0xFF)
    def ldx_imm(self, v): self.emit(0xA2, v & 0xFF)
    def ldy_imm(self, v): self.emit(0xA0, v & 0xFF)
    def and_imm(self, v): self.emit(0x29, v & 0xFF)
    def cmp_imm(self, v): self.emit(0xC9, v & 0xFF)
    def cpx_imm(self, v): self.emit(0xE0, v & 0xFF)
    def lda_zp(self, a): self.emit(0xA5, a & 0xFF)
    def sta_zp(self, a): self.emit(0x85, a & 0xFF)
    def inc_zp(self, a): self.emit(0xE6, a & 0xFF)
    def lda_abs(self, a): self.emit(0xAD, a & 0xFF, (a >> 8) & 0xFF)
    def sta_abs(self, a): self.emit(0x8D, a & 0xFF, (a >> 8) & 0xFF)
    def sta_absx(self, a): self.emit(0x9D, a & 0xFF, (a >> 8) & 0xFF)

    def _br(self, op, lbl):
        self.emit(op, 0)
        self.fixups.append(("rel", len(self.buf) - 1, lbl))

    def beq(self, lbl): self._br(0xF0, lbl)
    def bne(self, lbl): self._br(0xD0, lbl)
    def bcs(self, lbl): self._br(0xB0, lbl)

    def jmp(self, lbl):
        self.emit(0x4C, 0, 0)
        self.fixups.append(("abs", len(self.buf) - 2, lbl))

    def resolve(self):
        out = bytearray(self.buf)
        for kind, off, lbl in self.fixups:
            target = self.labels[lbl]
            if kind == "rel":
                rel = target - (self.org + off + 1)
                assert -128 <= rel <= 127
                out[off] = rel & 0xFF
            else:
                out[off] = target & 0xFF
                out[off + 1] = (target >> 8) & 0xFF
        return bytes(out)


def make_ines(prg_16k, chr_8k=b"", mapper=0, mirroring=0):
    hdr = bytearray(16)
    hdr[:4] = b"NES\x1a"
    hdr[4] = len(prg_16k) // 16384
    hdr[5] = len(chr_8k) // 8192
    hdr[6] = ((mapper & 0x0F) << 4) | (mirroring & 1)
    hdr[7] = mapper & 0xF0
    return bytes(hdr) + prg_16k + chr_8k


def pack_16k(code, reset=0xC000, nmi=0xC000, irq=0xC000):
    rom = bytearray(16384)
    rom[:len(code)] = code
    struct.pack_into("<HHH", rom, 0x3FFA, nmi, reset, irq)
    return bytes(rom)


def run_nes(binary, path, frames, pc=None):
    cmd = [binary, "-h", str(frames), "-d"]
    if pc is not None:
        cmd += ["-p", pc]
    cmd.append(path)
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=60)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise TestFailure(f"{binary}: {exc}") from exc
    require(result.returncode == 0, f"{binary} exited {result.returncode}: {result.stderr.strip() or result.stdout.strip()}")

    header, _, console = result.stdout.strip().partition("\n")
    fields = dict(token.split("=", 1) for token in header.split() if "=" in token)
    try:
        state = {
            key: int(fields[key], 10 if key in ("cyc", "aud") else 16)
            for key in ("PC", "A", "X", "Y", "S", "P", "$02", "$03", "cyc", "fb", "aud", "$6000", "$F0", "$F8")
        }
    except (KeyError, ValueError) as exc:
        raise TestFailure(f"{binary} returned an invalid state dump: {header!r}") from exc
    return state, console


def check_pair(binary, comparison, path, frames, pc=None):
    state, console = run_nes(binary, path, frames, pc)
    if comparison:
        other, other_console = run_nes(comparison, path, frames, pc)
        differences = [f"{key} {value:#x} vs {other[key]:#x}" for key, value in state.items() if value != other[key]]
        if console != other_console:
            differences.append("console output differs")
        require(not differences, f"{Path(path).name} differs between executables: {', '.join(differences)}")
    return state, console


def check_rejected(binary, args):
    result = subprocess.run([binary, *args], capture_output=True, text=True, errors="replace", timeout=5)
    require(result.returncode > 0, f"{binary} did not reject {' '.join(map(str, args))}: exit {result.returncode}")


def run_loader_tests(directory, binary, comparison):
    # Read the first trainer byte into zero page and halt, or leave zero with no trainer.
    code = bytes([0xAD, 0x00, 0x70, 0x85, 0x02, 0xA9, 0x5A, 0x85, 0x03, 0x02])
    valid = make_ines(pack_16k(code))
    trainer = bytearray(valid[:16])
    trainer[6] |= 4
    trainer = bytes(trainer) + bytes([0xA5]) * 512 + valid[16:]
    legacy = valid[:7] + b"DiskDude!" + valid[16:]
    nes2 = bytearray(valid)
    nes2[7] = 8
    nes2[11] = 7  # 8 KiB CHR RAM
    unsupported_nes2 = bytearray(nes2)
    unsupported_nes2[8] = 1  # Mapper 256
    exponent_nes2 = bytearray(nes2)
    exponent_nes2[9] = 0x0F
    pal_nes2 = bytearray(nes2)
    pal_nes2[12] = 1
    for name, data, expected, pc in (
        ("valid", valid, 0, None),
        ("trailing", valid + b"trailing metadata", 0, "0xC000"),
        ("trainer", trainer, 0xA5, None),
        ("legacy", legacy, 0, "C000"),
        ("nes2", nes2, 0, None),
    ):
        path = directory / f"{name}.nes"
        path.write_bytes(data)
        state, _ = check_pair(binary, comparison, path, 1, pc)
        require(state["$02"] == expected and state["$03"] == 0x5A,
                f"{name} ROM: $02={state['$02']:02X} $03={state['$03']:02X}, expected $02={expected:02X} $03=5A")

    # Write PPUDATA at $0020 and read the mirror at $0420 on a 1 KiB CHR chip.
    a = MiniAsm6502()
    for register, value in ((0x2006, 0), (0x2006, 0x20), (0x2007, 0x73), (0x2006, 4), (0x2006, 0x20)):
        a.lda_imm(value)
        a.sta_abs(register)
    a.lda_abs(0x2007)
    a.lda_abs(0x2007)
    a.sta_zp(2)
    a.kil()
    path = directory / "nes2-chr-ram.nes"
    header = bytearray(nes2[:16])
    header[11] = 4
    path.write_bytes(header + pack_16k(a.resolve()))
    state, _ = check_pair(binary, comparison, path, 1)
    require(state["$02"] == 0x73, f"NES 2.0 CHR RAM mirror returned ${state['$02']:02X}")

    for name, data in (
        ("short-header", valid[:15]),
        ("bad-magic", b"BAD!" + valid[4:]),
        ("short-prg", valid[:-1]),
        ("short-trainer", trainer[:16 + 511]),
        ("short-chr", make_ines(valid[16:], bytes(8192))[:-1]),
        ("zero-prg", make_ines(b"")),
        ("unsupported-mapper", make_ines(valid[16:], mapper=5)),
        ("unsupported-nes2-mapper", unsupported_nes2),
        ("unsupported-nes2-size-format", exponent_nes2),
        ("unsupported-nes2-pal", pal_nes2),
    ):
        path = directory / f"{name}.nes"
        path.write_bytes(data)
        for exe in filter(None, (binary, comparison)):
            check_rejected(exe, ["-h", "1", path])

    path = directory / "valid.nes"
    for args in (
        ["-h"], ["-h", "0", path], ["-h", "-1", path], ["-h", "1abc", path],
        ["-p"], ["-h", "1", "-p", "xyz", path], ["-h", "1", "-p", "10000", path],
        ["-h", "1", "--unknown", path], ["-h", "1", path, path],
    ):
        for exe in filter(None, (binary, comparison)):
            check_rejected(exe, args)


def run_nina_tests(directory, binary, comparison):
    a = MiniAsm6502()
    a.sei()

    def expect(address, value, step):
        a.lda_abs(address)
        a.cmp_imm(value)
        a.beq(f"step{step}")
        a.lda_imm(step)
        a.sta_zp(2)
        a.kil()
        a.label(f"step{step}")

    expect(0x9000, 0xA0, 1)
    for address, value in ((0x7FFD, 1), (0x7FFE, 3), (0x7FFF, 5)):
        a.lda_imm(value)
        a.sta_abs(address)
    expect(0x9000, 0xB0, 2)
    expect(0x7FFD, 1, 3)
    expect(0x7FFE, 3, 4)
    expect(0x7FFF, 5, 5)
    for base, value, step in ((0x00, 0xB3, 6), (0x10, 0xA5, 7)):
        a.lda_imm(base)
        a.sta_abs(0x2006)
        a.lda_imm(0)
        a.sta_abs(0x2006)
        a.lda_abs(0x2007)  # Prime the PPU data read buffer.
        expect(0x2007, value, step)
    a.lda_imm(0xAA)
    a.sta_zp(2)
    a.kil()

    # Code is duplicated in both 32 KiB PRG banks so execution survives the switch.
    main = pack_16k(a.resolve())
    bank0 = bytearray(16384) + main
    bank1 = bytearray(bank0)
    bank0[0x1000] = 0xA0  # CPU address $9000 in bank 0.
    bank1[0x1000] = 0xB0
    chr_rom = bytearray(32768)
    chr_rom[3 * 4096] = 0xB3
    chr_rom[5 * 4096] = 0xA5
    legacy = make_ines(bank0 + bank1, chr_rom, mapper=34)
    nes2 = bytearray(legacy)
    nes2[7] |= 8
    nes2[8] = 0x10  # Mapper 34 submapper 1 identifies the NINA-001 board.
    nes2[10] = 7  # 8 KiB PRG RAM
    for name, data in (("nina-ines", legacy), ("nina-nes2", nes2)):
        path = directory / f"{name}.nes"
        path.write_bytes(data)
        state, _ = check_pair(binary, comparison, path, 1)
        require(state["$02"] == 0xAA, f"{name} board failed at step {state['$02']}")


def run_mmc3_chr_test(directory, binary, comparison):
    a = MiniAsm6502(0xE000)  # The last PRG bank remains fixed during register writes.
    a.sei()

    def write(address, value):
        a.lda_imm(value)
        a.sta_abs(address)

    for register, bank in enumerate((3, 7, 9, 10, 13, 14, 4, 5)):
        write(0x8000, register)
        write(0x8001, bank)

    normal = (2, 3, 6, 7, 9, 10, 13, 14)
    for mode, expected in ((0, normal), (0x80, normal[4:] + normal[:4])):
        write(0x8000, mode)
        for slot, bank in enumerate(expected):
            step = 1 + (mode >> 7) * 8 + slot
            write(0x2006, slot * 4)
            write(0x2006, 0x27)
            a.lda_abs(0x2007)  # Prime the buffered PPUDATA read.
            a.lda_abs(0x2007)
            a.cmp_imm(0x80 + bank)
            a.beq(f"step{step}")
            a.sta_zp(3)
            a.lda_imm(step)
            a.sta_zp(2)
            a.kil()
            a.label(f"step{step}")

    a.lda_imm(0xAA)
    a.sta_zp(2)
    a.kil()
    prg = bytes(0x4000) + pack_16k(bytes(0x2000) + a.resolve(), reset=0xE000)
    chr_rom = b"".join(bytes([0x80 + bank]) * 1024 for bank in range(32))
    path = directory / "mmc3-chr.nes"
    path.write_bytes(make_ines(prg, chr_rom, mapper=4))
    state, _ = check_pair(binary, comparison, path, 1)
    require(state["$02"] == 0xAA,
            f"MMC3 CHR window check failed at step {state['$02']} with data ${state['$03']:02X}")


def run_unit_tests(binary, comparison, with_gui):
    """Run synthetic CPU/APU/loader tests and optional GUI smoke tests."""
    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        # 1. CLI 1-instruction delay + unofficial opcodes + $4016 open-loop read
        a = MiniAsm6502(0xC000)
        a.sei()
        a.lda_imm(0x00); a.sta_abs(0x4017)
        a.ldx_imm(0)
        a.label("wfc"); a.ldy_imm(50)
        a.label("inn"); a.dey(); a.bne("inn")
        a.inx(); a.bne("wfc")
        a.lda_imm(0x00); a.sta_zp(0x11)
        a.cli(); a.lda_imm(0x77); a.nop()
        a.lda_zp(0x11); a.cmp_imm(0x77); a.beq("cli_ok"); a.lda_imm(1); a.sta_zp(2); a.kil()
        a.label("cli_ok")
        a.sec(); a.lda_imm(0x0F); a.sta_zp(0x20); a.lda_imm(0x77)
        a.emit(0x27, 0x20); a.cmp_imm(0x17); a.beq("rla_ok"); a.lda_imm(2); a.sta_zp(2); a.kil()
        a.label("rla_ok")
        a.emit(0x47, 0x20); a.cmp_imm(0x18); a.beq("sre_ok"); a.lda_imm(3); a.sta_zp(2); a.kil()
        a.label("sre_ok")
        a.emit(0x67, 0x20); a.cmp_imm(0xA0); a.beq("rra_ok"); a.lda_imm(4); a.sta_zp(2); a.kil()
        a.label("rra_ok")
        a.emit(0x0B, 0x8F); a.bcs("anc_ok"); a.lda_imm(5); a.sta_zp(2); a.kil()
        a.label("anc_ok")
        a.emit(0x4B, 0x82); a.cmp_imm(0x40); a.beq("alr_ok"); a.lda_imm(6); a.sta_zp(2); a.kil()
        a.label("alr_ok")
        a.ldx_imm(0xFF); a.lda_imm(0x55); a.emit(0xCB, 0x11)
        a.cpx_imm(0x44); a.beq("axs_ok"); a.lda_imm(7); a.sta_zp(2); a.kil()
        a.label("axs_ok")
        a.lda_imm(1); a.sta_abs(0x4016); a.lda_imm(0); a.sta_abs(0x4016)
        for _ in range(8):
            a.lda_abs(0x4016)
        a.lda_abs(0x4016); a.and_imm(1); a.cmp_imm(1); a.beq("joy_ok")
        a.lda_imm(8); a.sta_zp(2); a.kil()
        a.label("joy_ok")
        a.lda_imm(0xAA); a.sta_zp(2); a.kil()
        a.label("irq"); a.pha(); a.sta_zp(0x11); a.lda_abs(0x4015); a.pla(); a.rti()

        p1 = td / "unit_cpu.nes"
        p1.write_bytes(make_ines(pack_16k(a.resolve(), irq=a.labels["irq"])))
        state, _ = check_pair(binary, comparison, p1, frames=4)
        require(state["$02"] == 0xAA, f"unit_cpu failed: {state}")

        # 2. DMC DMA + DMC IRQ + Pulse sweep audio output
        b = MiniAsm6502(0xC000)
        b.sei()
        b.lda_imm(0x11); b.sta_abs(0x4015)
        b.lda_imm(0xBF); b.sta_abs(0x4000)
        b.lda_imm(0x81); b.sta_abs(0x4001)
        b.lda_imm(0x80); b.sta_abs(0x4002)
        b.lda_imm(0x18); b.sta_abs(0x4003)
        b.lda_imm(0x8F); b.sta_abs(0x4010)
        b.lda_imm(0x40); b.sta_abs(0x4011)
        b.lda_imm(0x00); b.sta_abs(0x4012)
        b.lda_imm(0x01); b.sta_abs(0x4013)
        b.lda_imm(0x11); b.sta_abs(0x4015)
        b.cli()
        b.label("wd"); b.lda_zp(3); b.beq("wd")
        b.lda_imm(0xAA); b.sta_zp(2)
        b.label("spin"); b.jmp("spin")
        b.label("dirq"); b.lda_abs(0x4015); b.and_imm(0x80); b.beq("nd")
        b.inc_zp(3); b.lda_imm(0x01); b.sta_abs(0x4015)
        b.label("nd"); b.rti()

        p2 = td / "unit_apu.nes"
        p2.write_bytes(make_ines(pack_16k(b.resolve(), irq=b.labels["dirq"])))
        state, _ = check_pair(binary, comparison, p2, frames=3)
        require(state["$02"] == 0xAA and state["$03"] >= 1 and state["aud"] > 1000, f"unit_apu failed: {state}")

        run_loader_tests(td, binary, comparison)
        run_nina_tests(td, binary, comparison)
        run_mmc3_chr_test(td, binary, comparison)

        # 3. Live Cocoa + CoreGraphics + AudioQueue smoke test
        if with_gui:
            chr_rom = bytearray(8192)
            for i in range(64):
                for y in range(8):
                    chr_rom[i * 16 + y] = (i * 17 + y) & 0xFF
                    chr_rom[i * 16 + 8 + y] = (i * 31 ^ y) & 0xFF
            c = MiniAsm6502(0xC000)
            c.sei()
            c.lda_imm(0x3F); c.sta_abs(0x2006); c.lda_imm(0x00); c.sta_abs(0x2006)
            for col in (0x0F, 0x16, 0x27, 0x30):
                c.lda_imm(col); c.sta_abs(0x2007)
            c.lda_imm(0x0E); c.sta_abs(0x2001)
            c.label("gl"); c.jmp("gl")
            p3 = td / "gui.nes"
            p3.write_bytes(make_ines(pack_16k(c.resolve()), bytes(chr_rom)))
            for exe in filter(None, (binary, comparison)):
                with subprocess.Popen([exe, p3], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as proc:
                    try:
                        time.sleep(0.75)
                        rc = proc.poll()
                        require(rc is None, f"{exe} GUI exited prematurely with status {rc}")
                    finally:
                        if proc.poll() is None:
                            proc.terminate()
                        try:
                            proc.wait(timeout=3)
                        except subprocess.TimeoutExpired:
                            proc.kill()
                            proc.wait()



@dataclass(frozen=True)
class RomTest:
    suite: str
    path: Path
    frames: int
    mode: str
    pc: str | None = None
    expected_crc: tuple[str, ...] = ()


def fixture_roms(root, relative, count):
    directory = root / relative
    roms = sorted(directory.glob("*.nes"))
    require(len(roms) >= count, f"expected at least {count} test ROMs in {directory}, found {len(roms)}")
    return roms


def accuracy_tests(root, scratch):
    yield RomTest("nestest", root / "other/nestest.nes", 10, "z0203", "C000")
    suites = [
        ("instr_test-v5", "instr_test-v5/rom_singles", 16, 600, {}),
        ("instr_timing", "instr_timing/rom_singles", 2, 600, {"1-instr_timing.nes": 1800}),
        ("instr_misc", "instr_misc/rom_singles", 4, 600, {}),
        ("cpu_dummy_reads", "cpu_dummy_reads", 1, 300, {}),
        ("cpu_dummy_writes", "cpu_dummy_writes", 2, 300, {"cpu_dummy_writes_oam.nes": 1500}),
        ("cpu_exec_space", "cpu_exec_space", 2, 300, {"test_cpu_exec_space_apu.nes": 600}),
        ("cpu_interrupts_v2", "cpu_interrupts_v2/rom_singles", 5, 400, {}),
        ("ppu_vbl_nmi", "ppu_vbl_nmi/rom_singles", 10, 400, {}),
        ("ppu_read_buffer", "ppu_read_buffer", 1, 2200, {}),
        ("ppu_open_bus", "ppu_open_bus", 1, 300, {}),
        ("oam_read", "oam_read", 1, 300, {}),
        ("oam_stress", "oam_stress", 1, 3200, {}),
        ("apu_test", "apu_test/rom_singles", 8, 600, {}),
        ("mmc3_test_2 (Rev B)", "mmc3_test_2/rom_singles", 6, 300, {"4-scanline_timing.nes": 1200}),
    ]
    for suite, relative, count, frames, overrides in suites:
        for path in fixture_roms(root, relative, count):
            if suite == "mmc3_test_2 (Rev B)" and path.name == "6-MMC3_alt.nes":
                continue  # This ROM expects an MMC3 Rev A.
            mode = "ciram" if suite == "cpu_dummy_reads" else "6000"
            yield RomTest(suite, path, overrides.get(path.name, frames), mode)

    # The original iNES header cannot distinguish the two MMC3 IRQ revisions.
    stock = root / "mmc3_test_2/rom_singles/6-MMC3_alt.nes"
    image = bytearray(stock.read_bytes())
    require(len(image) >= 16 and image[:4] == b"NES\x1a", f"invalid iNES fixture {stock}")
    image[7] = (image[7] & ~0x0C) | 0x08
    image[8:16] = bytes((0x40, 0, 7, 0, 0, 0, 0, 0))  # MMC3 Rev A, 8 KiB PRG RAM
    tagged = scratch / stock.name
    tagged.write_bytes(image)
    yield RomTest("mmc3_test_2 (Rev A)", tagged, 300, "6000")

    for suite, relative in (
        ("read_joy3 (thorough)", "read_joy3/thorough_test.nes"),
        ("dmc_dma_during_read4", "dmc_dma_during_read4/dma_4016_read.nes"),
        ("dmc_dma_during_read4", "dmc_dma_during_read4/dma_2007_write.nes"),
        ("dmc_dma_during_read4", "dmc_dma_during_read4/read_write_2007.nes"),
    ):
        yield RomTest(suite, root / relative, 600, "ciram")
    yield RomTest("dmc_dma_during_read4", root / "dmc_dma_during_read4/dma_2007_read.nes", 600, "crc",
                  expected_crc=("159A7A8F", "5E3DF9C4"))
    yield RomTest("dmc_dma_during_read4", root / "dmc_dma_during_read4/double_2007_read.nes", 600, "crc",
                  expected_crc=("F018C287",))
    for name in ("sprdma_and_dmc_dma.nes", "sprdma_and_dmc_dma_512.nes"):
        yield RomTest("sprdma_and_dmc_dma", root / "sprdma_and_dmc_dma" / name, 600, "6000")

    for suite, count in (
        ("branch_timing_tests", 3), ("vbl_nmi_timing", 7),
        ("sprite_hit_tests_2005.10.05", 11), ("sprite_overflow_tests", 5),
    ):
        for path in fixture_roms(root, suite, count):
            yield RomTest(suite, path, 300, "f8")

    for path in fixture_roms(root, "blargg_ppu_tests_2005.09.15b", 5):
        if path.name != "power_up_palette.nes":
            yield RomTest("blargg_ppu_tests_2005 (func)", path, 200, "f0")
    for path in fixture_roms(root, "blargg_apu_2005.07.30", 11):
        yield RomTest("blargg_apu_2005", path, 200, "f0")


def check_accuracy(test, state, console):
    if test.mode == "z0203":
        return state["$02"] == 0 and state["$03"] == 0, f"$02={state['$02']:02X} $03={state['$03']:02X}"
    lines = [line.strip() for line in console.splitlines() if line.strip()]
    passed = "Passed" in lines
    message = " | ".join(lines)
    if test.mode == "6000":
        return state["$6000"] == 0 and passed, f"$6000={state['$6000']:02X} {message}".rstrip()
    if test.mode == "ciram":
        return passed, message or "empty console"
    if test.mode == "crc":
        return any(line in test.expected_crc for line in lines), message or "empty console"
    status = "$F8" if test.mode == "f8" else "$F0"
    return state[status] == 1, f"{status}={state[status]:02X}"


def run_accuracy_tests(binary, comparison, root, workers):
    def run(test):
        try:
            require(test.path.is_file(), f"missing ROM {test.path}")
            state, console = check_pair(binary, comparison, test.path, test.frames, test.pc)
            return check_accuracy(test, state, console)
        except TestFailure as exc:
            return False, str(exc)

    by_suite = defaultdict(list)
    with tempfile.TemporaryDirectory() as scratch, ThreadPoolExecutor(max_workers=workers) as pool:
        tests = list(accuracy_tests(root, Path(scratch)))
        for test, (passed, detail) in zip(tests, pool.map(run, tests)):
            by_suite[test.suite].append((test.path.name, passed, detail))

    passed_count = sum(ok for items in by_suite.values() for _, ok, _ in items)
    print(f"\nStandard accuracy suites · {passed_count}/{len(tests)} ROMs passed")
    for suite, items in by_suite.items():
        print(f"  {suite:30s} {sum(passed for _, passed, _ in items)}/{len(items)}")
        for name, ok, detail in items:
            if not ok:
                print(f"    [FAIL] {name} · {detail}")
    return passed_count == len(tests)


def run_mapper_tests(binary, comparison, root, smb_dh):
    demos = [
        (0, "other/Sayoonara!.NES", 180),
        (0, "nes15-1.0.0/nes15-NTSC.nes", 180),
        (1, "other/Retrocoders - Years behind.NES", 180),
        (2, "240pee/240pee.nes", 120),
        (2, "other/PCM.demo.wgraphics.nes", 180),
        (3, "other/CMC80s.NES", 180),
        (3, "other/quantum_disco_brothers_by_wAMMA.nes", 180),
        (4, "other/BladeBuster.nes", 180),
        (7, "other/oam3.nes", 120),
        (11, "other/test001.nes", 120),
        (34, "240pee/240pee-bnrom.nes", 120),
    ]
    tests = [(mapper, root / relative, frames) for mapper, relative, frames in demos]
    if smb_dh is not None:
        tests.append((66, smb_dh.resolve(), 180))

    print("\nMapper smoke tests")
    all_passed = True
    for mapper, path, frames in tests:
        try:
            require(path.is_file(), f"missing ROM {path}")
            state, _ = check_pair(binary, comparison, path, frames)
            require(state["fb"] != 0, "framebuffer checksum is zero")
        except TestFailure as exc:
            print(f"  [FAIL] Mapper {mapper:2d} {path.name:42s} {exc}")
            all_passed = False
        else:
            print(f"  [PASS] Mapper {mapper:2d} {path.name:42s} fb={state['fb']:08X} aud={state['aud']}")
    return all_passed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rom-dir", type=Path, default=Path("/tmp/nes-test-roms"), help="nes-test-roms checkout")
    parser.add_argument("--unit-only", action="store_true", help="skip external ROMs")
    parser.add_argument("--no-gui", action="store_true", help="skip the live Cocoa/AudioQueue test")
    parser.add_argument("--quick", action="store_true", help="run only self-contained headless tests")
    parser.add_argument("--nes-bin", type=Path, help=f"emulator executable (default: build {NATIVE_TARGET})")
    parser.add_argument("--compare-bin", type=Path, help="also test this executable and compare headless dumps")
    parser.add_argument("--jobs", type=int, default=8, help="maximum parallel accuracy tests")
    parser.add_argument("--smb-dh", type=Path, help="optional, locally owned Super Mario Bros. + Duck Hunt ROM")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")

    binary = args.nes_bin.resolve() if args.nes_bin else Path(REPO_DIR) / NATIVE_TARGET
    comparison = args.compare_bin.resolve() if args.compare_bin else None
    with_gui = not (args.no_gui or args.quick)
    try:
        if args.nes_bin is None:
            subprocess.run(["make", "-C", REPO_DIR, NATIVE_TARGET], check=True)
        for exe in filter(None, (binary, comparison)):
            require(os.path.isfile(exe) and os.access(exe, os.X_OK), f"executable not found: {exe}")
        run_unit_tests(binary, comparison, with_gui)
        print("[PASS] Self-contained CPU, APU, ROM loader and mapper tests")
        if with_gui:
            print("[PASS] Cocoa and AudioQueue smoke test")
        if args.unit_only or args.quick:
            return 0
        root = args.rom_dir.resolve()
        require(root.is_dir(), f"ROM fixtures not found at {root}. Pass --rom-dir or use --quick.")
        accuracy_passed = run_accuracy_tests(binary, comparison, root, args.jobs)
        mapper_passed = run_mapper_tests(binary, comparison, root, args.smb_dh)
    except (TestFailure, OSError, subprocess.SubprocessError) as exc:
        print(f"[FAIL] {exc}", file=sys.stderr)
        return 1
    return 0 if accuracy_passed and mapper_passed else 1


if __name__ == "__main__":
    sys.exit(main())
