#!/usr/bin/env python3
"""Time a fixed number of headless frames on one or two emulator builds."""

import argparse
from pathlib import Path
from statistics import median
import subprocess
import time


def positive_int(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError("expected a positive integer")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rom", type=Path)
    parser.add_argument("--nes-bin", type=Path, default=Path(__file__).resolve().parents[1] / "nes")
    parser.add_argument("--baseline", type=Path, help="previous build for comparison")
    parser.add_argument("--frames", type=positive_int, default=1800)
    parser.add_argument("--runs", type=positive_int, default=5)
    args = parser.parse_args()

    rom = args.rom.resolve()
    binaries = [(label, path.resolve()) for label, path in
                (("baseline", args.baseline), ("current", args.nes_bin)) if path is not None]

    def run(binary, frames):
        subprocess.run([binary, "-h", str(frames), rom], check=True, stdout=subprocess.DEVNULL)

    samples = {label: [] for label, _ in binaries}
    for _, binary in binaries:
        run(binary, min(args.frames, 120))
    for index in range(args.runs):
        ordered = binaries if index % 2 == 0 else reversed(binaries)
        for label, binary in ordered:
            start = time.perf_counter()
            run(binary, args.frames)
            samples[label].append(time.perf_counter() - start)

    print(f"{rom.name} · {args.frames} frames · median of {args.runs} runs")
    medians = {label: median(times) for label, times in samples.items()}
    for label, binary in binaries:
        seconds = medians[label]
        print(f"{label:8} {seconds:.3f} s  {args.frames / seconds:,.0f} frames/s  "
              f"{binary.stat().st_size:,} bytes")
    if args.baseline is not None:
        print(f"Throughput change: {medians['baseline'] / medians['current'] - 1:+.1%}")


if __name__ == "__main__":
    main()
