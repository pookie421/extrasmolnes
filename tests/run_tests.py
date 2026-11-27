#!/usr/bin/env python3
"""Verification harness for extrasmolnes:
  1. Self-contained synthetic 6502 CPU/PPU/APU/GUI smoke tests (no external ROMs needed).
  2. Standard nes-test-roms accuracy suites (nestest, instr_test-v5, instr_timing,
     instr_misc, cpu_dummy_reads/writes, cpu_exec_space, branch_timing_tests,
     cpu_interrupts_v2, ppu_vbl_nmi, vbl_nmi_timing, sprite_hit_tests_2005,
     sprite_overflow_tests, ppu_read_buffer, ppu_open_bus, oam_read, oam_stress,
     blargg_ppu_tests_2005, apu_test, blargg_apu_2005, mmc3_test_2 Rev B).
  3. Open-source homebrew/demo ROMs across Mappers 0, 1, 2, 3, 4, 7, 11, 34
     (plus optional Mapper 66 local commercial ROM check).
"""

import argparse
import os
import re
import struct
import subprocess
import sys
import tempfile
import time
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor

REPO_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
NES_BIN = os.path.join(REPO_DIR, "nes")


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


def run_nes(path, frames=300, pc=None, timeout=60):
    cmd = [NES_BIN, "-h", str(frames), "-d"]
    if pc:
        cmd += ["-p", pc]
    cmd.append(path)
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    lines = r.stdout.strip().splitlines()
    hdr = lines[0] if lines else ""
    msg = " | ".join(lines[1:]).strip()

    def hx(k):
        m = re.search(re.escape(k) + r"=([0-9A-Fa-f]+)", hdr)
        return int(m.group(1), 16) if m else -1

    return {
        "rc": r.returncode,
        "hdr": hdr,
        "msg": msg,
        "s6000": hx("$6000"),
        "f0": hx("$F0"),
        "f8": hx("$F8"),
        "z2": hx("$02"),
        "z3": hx("$03"),
        "fb": hx("fb"),
        "aud": hx("aud"),
    }


def run_unit_tests(with_gui=True):
    """Run built-in synthetic 6502/PPU/APU + optional GUI smoke tests."""
    with tempfile.TemporaryDirectory() as td:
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

        p1 = os.path.join(td, "unit_cpu.nes")
        with open(p1, "wb") as f:
            f.write(make_ines(pack_16k(a.resolve(), irq=a.labels["irq"])))
        r = run_nes(p1, frames=4)
        assert r["z2"] == 0xAA, f"unit_cpu failed: {r}"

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

        p2 = os.path.join(td, "unit_apu.nes")
        with open(p2, "wb") as f:
            f.write(make_ines(pack_16k(b.resolve(), irq=b.labels["dirq"])))
        r = run_nes(p2, frames=3)
        assert r["z2"] == 0xAA and r["z3"] >= 1 and r["aud"] > 1000, f"unit_apu failed: {r}"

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
            p3 = os.path.join(td, "gui.nes")
            with open(p3, "wb") as f:
                f.write(make_ines(pack_16k(c.resolve()), bytes(chr_rom)))
            proc = subprocess.Popen([NES_BIN, p3], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            time.sleep(0.5)
            rc = proc.poll()
            proc.terminate()
            proc.wait(timeout=3)
            assert rc is None, f"Cocoa GUI exited prematurely with rc={rc}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rom-dir", default="/tmp/nes-test-roms")
    ap.add_argument("--unit-only", action="store_true")
    ap.add_argument("--no-gui", action="store_true")
    ap.add_argument("--smb-dh", default=os.path.expanduser("~/Downloads/Super Mario Bros. + Duck Hunt (USA).nes"))
    args = ap.parse_args()

    if not os.path.exists(NES_BIN):
        subprocess.run(["make", "-C", REPO_DIR, "nes"], check=True)

    run_unit_tests(with_gui=not args.no_gui)
    print("[PASS] Self-contained CPU/APU/GUI smoke tests")

    if args.unit_only:
        return 0
    if not os.path.isdir(args.rom_dir):
        print(f"[SKIP] {args.rom_dir} not found; run with --rom-dir or clone christopherpow/nes-test-roms")
        return 0

    root = args.rom_dir
    jobs = [("nestest", "nestest.nes", f"{root}/other/nestest.nes", 10, "C000", "z0203")]

    suite_specs_6000 = [
        ("instr_test-v5", "instr_test-v5/rom_singles", 600, {}),
        ("instr_timing", "instr_timing/rom_singles", 600, {"1-instr_timing.nes": 1800}),
        ("instr_misc", "instr_misc/rom_singles", 600, {}),
        ("cpu_dummy_reads", "cpu_dummy_reads", 300, {}),
        ("cpu_dummy_writes", "cpu_dummy_writes", 300, {"cpu_dummy_writes_oam.nes": 1500}),
        ("cpu_exec_space", "cpu_exec_space", 300, {"test_cpu_exec_space_apu.nes": 600}),
        ("cpu_interrupts_v2", "cpu_interrupts_v2/rom_singles", 400, {}),
        ("ppu_vbl_nmi", "ppu_vbl_nmi/rom_singles", 400, {}),
        ("ppu_read_buffer", "ppu_read_buffer", 2200, {}),
        ("ppu_open_bus", "ppu_open_bus", 300, {}),
        ("oam_read", "oam_read", 300, {}),
        ("oam_stress", "oam_stress", 3200, {}),
        ("apu_test", "apu_test/rom_singles", 600, {}),
        ("mmc3_test_2 (Rev B)", "mmc3_test_2/rom_singles", 300, {"4-scanline_timing.nes": 1200}),
    ]
    for sname, rel, default_fr, overrides in suite_specs_6000:
        d = f"{root}/{rel}"
        for f in sorted(os.listdir(d)):
            if not f.endswith(".nes"):
                continue
            if sname.startswith("mmc3_test_2") and f == "6-MMC3_alt.nes":
                continue  # Rev A mutually exclusive with Rev B (5-MMC3)
            mode = "ciram" if sname == "cpu_dummy_reads" else "6000"
            jobs.append((sname, f, f"{d}/{f}", overrides.get(f, default_fr), None, mode))

    for sname, rel, fr in (
        ("read_joy3 (thorough)", "read_joy3/thorough_test.nes", 600),
        ("dmc_dma_during_read4", "dmc_dma_during_read4/dma_2007_write.nes", 600),
        ("dmc_dma_during_read4", "dmc_dma_during_read4/read_write_2007.nes", 600),
    ):
        jobs.append((sname, os.path.basename(rel), f"{root}/{rel}", fr, None, "ciram"))

    for suite in ("branch_timing_tests", "vbl_nmi_timing", "sprite_hit_tests_2005.10.05", "sprite_overflow_tests"):
        d = f"{root}/{suite}"
        for f in sorted(os.listdir(d)):
            if f.endswith(".nes"):
                jobs.append((suite, f, f"{d}/{f}", 300, None, "f8"))

    for f in sorted(os.listdir(f"{root}/blargg_ppu_tests_2005.09.15b")):
        if f.endswith(".nes") and f != "power_up_palette.nes":
            jobs.append(("blargg_ppu_tests_2005 (func)", f, f"{root}/blargg_ppu_tests_2005.09.15b/{f}", 200, None, "f0"))

    for f in sorted(os.listdir(f"{root}/blargg_apu_2005.07.30")):
        if f.endswith(".nes") and f[:2] <= "08":
            jobs.append(("blargg_apu_2005 (01..08)", f, f"{root}/blargg_apu_2005.07.30/{f}", 200, None, "f0"))

    def worker(j):
        sname, fname, path, fr, pc, mode = j
        res = run_nes(path, fr, pc)
        if mode == "z0203":
            ok = res["z2"] == 0 and res["z3"] == 0
            det = f"$02={res['z2']:02X} $03={res['z3']:02X}"
        elif mode == "6000":
            ok = res["s6000"] == 0 and "Passed" in res["msg"]
            det = f"$6000={res['s6000']:02X}"
        elif mode == "ciram":
            ok = "Passed" in res["msg"]
            det = res["msg"] or "(empty console)"
        elif mode == "f8":
            ok = res["f8"] == 1
            det = f"$F8={res['f8']:02X}"
        else:
            ok = res["f0"] == 1
            det = f"$F0={res['f0']:02X}"
        return sname, fname, ok, det

    with ThreadPoolExecutor(max_workers=8) as ex:
        results = list(ex.map(worker, jobs))

    by_suite = defaultdict(list)
    for r in results:
        by_suite[r[0]].append(r[1:])

    passed = sum(1 for _, _, ok, _ in results if ok)
    print(f"\nStandard Accuracy Suites: {passed}/{len(results)} ROMs passed")
    fails = 0
    for sname, items in by_suite.items():
        p = sum(1 for _, ok, _ in items if ok)
        print(f"  {sname:30s} {p}/{len(items)}")
        for fname, ok, det in items:
            if not ok:
                fails += 1
                print(f"    [FAIL] {fname}: {det}")

    # Open-source / homebrew / real ROM smoke runs across Mappers 0,1,2,3,4,7,11,34 (+66 if present)
    real_roms = [
        ("Mapper 0", "other/Sayoonara!.NES", 180),
        ("Mapper 0", "nes15-1.0.0/nes15-NTSC.nes", 180),
        ("Mapper 1", "other/Retrocoders - Years behind.NES", 180),
        ("Mapper 2", "240pee/240pee.nes", 120),
        ("Mapper 2", "other/PCM.demo.wgraphics.nes", 180),
        ("Mapper 3", "other/CMC80s.NES", 180),
        ("Mapper 3", "other/quantum_disco_brothers_by_wAMMA.nes", 180),
        ("Mapper 4", "other/BladeBuster.nes", 180),
        ("Mapper 7", "other/oam3.nes", 120),
        ("Mapper 11", "other/test001.nes", 120),
        ("Mapper 34", "240pee/240pee-bnrom.nes", 120),
    ]
    print("\nReal / Open-Source ROM Mapper Smoke Matrix:")
    for m, rel, fr in real_roms:
        p = f"{root}/{rel}"
        res = run_nes(p, fr)
        ok = res["rc"] == 0 and res["fb"] not in (0, -1)
        if not ok:
            fails += 1
        print(f"  [{'PASS' if ok else 'FAIL'}] {m:9s} {rel:42s} fb={res['fb']:08X} aud={res['aud']}")

    if os.path.exists(args.smb_dh):
        res = run_nes(args.smb_dh, 180)
        ok = res["rc"] == 0 and res["fb"] not in (0, -1)
        if not ok:
            fails += 1
        print(f"  [{'PASS' if ok else 'FAIL'}] Mapper 66 {os.path.basename(args.smb_dh):42s} fb={res['fb']:08X} aud={res['aud']}")

    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
