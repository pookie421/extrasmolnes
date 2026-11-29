# ExtraSmolNES

ExtraSmolNES is a compact NTSC NES emulator for macOS. It emulates the 2A03 CPU and APU, 2C02 PPU, two controller ports, and ten cartridge mapper numbers. AppKit and CoreGraphics display the 256×240 framebuffer with nearest-neighbor scaling, and AudioQueue plays 44.1 kHz mono audio.

The emulator is written in ARM64 assembly. The Intel build generates native x86-64 assembly from the same source. Both builds use macOS system libraries and frameworks at runtime. See [architecture and debugging](docs/architecture.md) for the shared core, translation, and test layout.

## Screenshots

| BladeBuster · ARM64 | PCM graphics demo · x86-64 through Rosetta |
| --- | --- |
| ![BladeBuster title screen with its pixel-art logo and score attack menu](docs/screenshots/bladebuster.png) | ![PCM graphics demo with a pixel-art portrait and animated stripes](docs/screenshots/pcm-demo.png) |

Both ROMs are available in the public `nes-test-roms` fixture checkout used below. [Test and demo ROMs](https://github.com/christopherpow/nes-test-roms/tree/95d8f621ae55cee0d09b91519a8989ae0e64753b/other)

## Quick start

Use macOS 12 or later with the Xcode Command Line Tools. Install Python 3.9 or later for the Intel build, tests, and benchmarks.

```sh
make
make test TEST_ARGS=--quick
```

Plain `make` selects the host architecture. Apple Silicon can run the Intel executable through Rosetta.

| Build | Command | Run |
| --- | --- | --- |
| Apple Silicon | `make nes` | `./nes game.nes` |
| Intel x86-64 | `make x86` | `./nes-x86_64 game.nes` |
| Intel assembly source | `make nes_x86_64.s` | Generates `nes_x86_64.s` for inspection |

Use the pinned fixture revision to try the ROMs shown above or reproduce the full tests.

```sh
git clone https://github.com/christopherpow/nes-test-roms.git /tmp/nes-test-roms
git -C /tmp/nes-test-roms checkout --detach 95d8f621ae55cee0d09b91519a8989ae0e64753b
./nes /tmp/nes-test-roms/other/BladeBuster.nes
```

Use `./nes-x86_64` in the examples when running the Intel build. Run the PCM demo with `/tmp/nes-test-roms/other/PCM.demo.wgraphics.nes`.

### Controls

Keyboard input drives controller 1.

| Key | NES button |
| --- | --- |
| Arrow keys or W A S D | D-pad |
| X or K | A |
| Z or J | B |
| Space | Select |
| Return | Start |
| Esc | Quit |

### Headless mode

```sh
./nes -h 600 -d /tmp/nes-test-roms/other/BladeBuster.nes
./nes -h 10 -p C000 -d /tmp/nes-test-roms/other/nestest.nes
```

- `-h frames` runs a positive decimal number of frames with window and audio-device setup bypassed. The PPU and APU still advance for checksums and timing tests.
- `-d` prints registers, memory status, CPU cycles, a framebuffer checksum, audio sample energy, and any recognized test-ROM output after the headless run.
- `-p hex_pc` overrides the reset PC. It accepts hexadecimal with an optional `0x` prefix. Regular ROMs use their reset vector.
- `--` marks the next argument as the ROM name, including names that start with a hyphen.

## Cartridge compatibility

| Mapper | Boards |
| --- | --- |
| 0, 1, 2, 3 | NROM, MMC1, UxROM, CNROM |
| 4 | MMC3 with default Sharp IRQ behavior, hard-wired mirroring (NES 2.0 submapper 2), or alternate NEC IRQ behavior (submapper 4) |
| 7, 11 | AxROM, Color Dreams |
| 34 | BNROM and NINA-001. The loader distinguishes them using the NES 2.0 submapper or the legacy CHR-ROM size. |
| 66, 71 | GxROM, Camerica |

The loader accepts iNES headers, trainers at `$7000–$71FF`, and NES 2.0 images with linear ROM sizes and supported NTSC configurations. Supported NES 2.0 CHR-RAM sizes are 1, 2, 4, and 8 KiB. PAL/Dendy timing, exponent-encoded ROM sizes, and battery-save files remain unsupported. The PPU uses a deterministic power-on palette and one fixed CPU/PPU clock alignment. [NES 2.0 format](https://www.nesdev.org/wiki/NES_2.0), [MMC3](https://www.nesdev.org/wiki/MMC3), [mapper 34](https://www.nesdev.org/wiki/INES_Mapper_034)

## Accuracy tests

| Command | Coverage |
| --- | --- |
| `make test TEST_ARGS=--quick` | Self-contained CPU, APU, ROM loader, and mapper tests. Runs headless with no external ROMs. |
| `make test` | Native build, live GUI and AudioQueue smoke test, and external accuracy ROMs and demos. |
| `make test-x86` | The full test suite for the Intel executable. |
| `make test-parity` | Both executables, including headless state and console output comparisons. Run on Apple Silicon with Rosetta. |

The verified parity run passed **110/110 accuracy ROMs and 11 public mapper demos**, plus the self-contained and GUI smoke tests on both builds. The accuracy cases exercise APU reset and length-counter collisions, OAM/DMC DMA overlap, controller and PPUDATA reads during DMA, consecutive PPUDATA reads, and both MMC3 IRQ behaviors. The self-contained tests also check all eight MMC3 CHR windows in both A12 modes. The external suite excludes the PPU power-up palette test, which checks a particular console's power-on contents.

Point the runner at another fixture checkout with `--rom-dir`. Pass `--no-gui` to run the full accuracy and demo suites on a machine without a desktop session.

```sh
make test TEST_ARGS="--rom-dir /path/to/nes-test-roms --no-gui"
```

## Size and speed

Measured on Apple Silicon against revision `4e733cf` with Apple clang 21.0.0. File size includes the ad-hoc signature. The zero-filled state column measures bytes reserved by Mach-O for emulator state and buffers.

| Build | Mach-O file | `__TEXT,__text` | Zero-filled state |
| --- | ---: | ---: | ---: |
| Previous ARM64 | 34,736 B | 14,328 B | 286,720 B |
| Current ARM64 | 34,672 B | 14,308 B | 282,624 B |
| Current x86-64 | 34,728 B | 24,787 B | 282,624 B |

Headless measurements use the median of five runs of 1,800 frames per ROM.

| ROM | Previous ARM64 | Current ARM64 | Throughput gain |
| --- | ---: | ---: | ---: |
| BladeBuster | 956 frames/s | 1,074 frames/s | 12.4% |
| PCM demo | 933 frames/s | 1,092 frames/s | 17.0% |

Build the previous revision in a temporary directory to reproduce the ARM64 speed comparison.

```sh
make nes
baseline_dir=$(mktemp -d)
git archive 4e733cf | tar -x -C "$baseline_dir"
make -C "$baseline_dir" nes
for rom in BladeBuster.nes PCM.demo.wgraphics.nes; do
  python3 scripts/bench_speed.py "/tmp/nes-test-roms/other/$rom" --baseline "$baseline_dir/nes"
done
```

Pass `--nes-bin ./nes-x86_64` to time the Intel executable. Use `make size` for the native binary's current section sizes. Use `make bench` for the ARM64 size comparison with smolnes. That comparison uses SDL2 and pkg-config to build smolnes. [smolnes](https://github.com/binji/smolnes)
