#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SMOLNES_DIR="${SMOLNES_DIR:-/tmp/smolnes}"
SMOLNES_BASELINE=007eb038f9bcddcbc400b4fd3878927f2016e545
TMP_OUT="$(mktemp -d)"
trap 'rm -rf "$TMP_OUT"' EXIT

if [ ! -f "$SMOLNES_DIR/smolnes.c" ]; then
    git clone --no-checkout https://github.com/binji/smolnes.git "$SMOLNES_DIR"
    git -C "$SMOLNES_DIR" checkout --detach "$SMOLNES_BASELINE"
fi

if ! command -v pkg-config >/dev/null 2>&1 || ! pkg-config --exists sdl2; then
    echo "error: SDL2 and pkg-config are required to compile smolnes (brew install sdl2 pkg-config)" >&2
    exit 1
fi

make -C "$REPO_DIR" nes >/dev/null

SDL_FLAGS="$(pkg-config --cflags --libs sdl2)"
SMOL_WARN="-std=c99 -Wno-everything"

# 1. smolnes upstream Makefile default (-O2 -g, unstripped)
# shellcheck disable=SC2086
clang -arch arm64 -O2 -g $SMOL_WARN $SDL_FLAGS "$SMOLNES_DIR/smolnes.c" -o "$TMP_OUT/smolnes-O2"

# 2. smolnes (-O2, stripped + ad-hoc signed)
cp "$TMP_OUT/smolnes-O2" "$TMP_OUT/smolnes-O2-strip"
strip -x "$TMP_OUT/smolnes-O2-strip"
codesign -f -s - "$TMP_OUT/smolnes-O2-strip" >/dev/null 2>&1

# 3. smolnes (-Oz + dead_strip + strip -x + ad-hoc signed)
# shellcheck disable=SC2086
clang -arch arm64 -Oz $SMOL_WARN $SDL_FLAGS -Wl,-dead_strip,-S "$SMOLNES_DIR/smolnes.c" -o "$TMP_OUT/smolnes-Oz-strip"
strip -x "$TMP_OUT/smolnes-Oz-strip"
codesign -f -s - "$TMP_OUT/smolnes-Oz-strip" >/dev/null 2>&1

SMOLNES_REV="$(git -C "$SMOLNES_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

python3 - "$REPO_DIR/nes" "$TMP_OUT/smolnes-O2" "$TMP_OUT/smolnes-O2-strip" "$TMP_OUT/smolnes-Oz-strip" "$SMOLNES_REV" << 'PY'
import os, re, subprocess, sys

labels = [
    ("extrasmolnes (nes)", sys.argv[1]),
    ("smolnes (-O2 default)", sys.argv[2]),
    ("smolnes (-O2 + strip)", sys.argv[3]),
    ("smolnes (-Oz + dead_strip + strip)", sys.argv[4]),
]
rev = sys.argv[5]

def inspect(path):
    disk = os.stat(path).st_size
    sm = subprocess.check_output(["size", "-m", path], text=True)
    text_sect = 0
    text_seg_tot = 0
    bss_sz = 0
    seg = None
    for line in sm.splitlines():
        m_seg = re.match(r"Segment\s+(\S+):\s+(\d+)", line)
        if m_seg:
            seg = m_seg.group(1)
            continue
        m_sec = re.match(r"\s+Section\s+(\S+):\s+(\d+)", line)
        if m_sec and seg == "__TEXT":
            if m_sec.group(1) == "__text":
                text_sect = int(m_sec.group(2))
        if m_sec and seg == "__DATA" and m_sec.group(1) in ("__bss", "__common"):
            bss_sz += int(m_sec.group(2))
        m_tot = re.match(r"\s+total\s+(\d+)", line)
        if m_tot and seg == "__TEXT":
            text_seg_tot = int(m_tot.group(1))
    ol = subprocess.check_output(["otool", "-L", path], text=True).splitlines()[1:]
    third_party = [l.strip().split(" ")[0] for l in ol if not l.strip().startswith(("/usr/lib/", "/System/Library/"))]
    return disk, text_sect, text_seg_tot, bss_sz, third_party

rows = [(name, inspect(p)) for name, p in labels]
ext_disk = rows[0][1][0]

print(f"ARM64 Mach-O Benchmark (smolnes rev {rev})")
print(f"{'Binary':36s} {'Disk (B)':>10s} {'__text (B)':>11s} {'__TEXT (B)':>11s} {'BSS/RAM (B)':>12s} {'3rd-Party Deps'}")
print("-" * 112)
for name, (disk, text_s, text_tot, bss, deps) in rows:
    dep_s = ", ".join(os.path.basename(d) for d in deps) if deps else "None (OS only)"
    delta = "" if disk == ext_disk else f" (nes {(disk - ext_disk) * 100.0 / disk:.1f}% smaller, -{disk - ext_disk} B)"
    print(f"{name:36s} {disk:10d} {text_s:11d} {text_tot:11d} {bss:12d}   {dep_s}{delta}")
PY
