# extrasmolnes

Ultra-small, complete Nintendo Entertainment System (NES) emulator written in pure ARM64 assembly (`nes.s`) for Apple Silicon macOS.

Emulates the Ricoh 2A03 CPU, 2C02 PPU, 2A03 APU, controllers, and core commercial mappers with native macOS `Cocoa` / `CoreGraphics` / `QuartzCore` video and real-time 44.1 kHz `AudioQueue` sound — with **zero external libraries**, **`14,328` bytes** of `__TEXT,__text` (`14,580` B total `__TEXT` sections, strictly `< 16 KiB`), and a **`34,736`-byte** signed Mach-O binary on disk.

## Features

- **2A03 CPU**: Complete official + unofficial opcodes (`LAX`, `SAX`, `ANC`, `ALR`, `ARR`, `XAA`, `AXS`, `SLO`–`ISC`, `SHX`/`SHY`/`AHX`/`TAS` w/ page-cross glitch), BCD disabled, `JMP ($xxFF)` page wrap, 1-instruction `CLI`/`SEI`/`PLP` IRQ delay, RMW dummy writes, penultimate-cycle NMI/IRQ sampling, interrupt hijacking, OAM DMA (`513`/`514` cycles), and DMC DMA cycle stealing.
- **2C02 PPU**: Dot-exact Loopy `v`/`t`/`x`/`w` scroll & fetch pipeline, `8×8` and `8×16` sprites, Sprite 0 hit (`0..254`), cycle-accurate sprite overflow (`dot = 65 + ...`) with hardware diagonal OAM overflow bug, PPU open-bus 3-group capacitor decay, VBL/NMI suppression race dots (`(241, 1..3)`), odd-frame dot skip, palette mirroring, and dynamically generated 512-color Bisqwit NTSC palette with grayscale & RGB emphasis.
- **2A03 APU**: Pulse 1 & 2 (1's/2's-complement sweeps + envelopes), Triangle (linear + length counters), Noise (15-bit LFSR short/long modes), DMC (cycle-accurate period table, sample DMA & IRQ), `$4017` `3`/`4`-cycle write jitter (`4`/`5`-step frame counter), non-linear hardware mixer, and DC-blocking high-pass filter @ 44.1 kHz via Apple `AudioQueue`.
- **Mappers**: `0` (NROM), `1` (MMC1 w/ SUROM 512K & consecutive-write filter), `2` (UxROM), `3` (CNROM), `4` (MMC3 Rev B w/ M2-filtered PPU `A12` rising-edge scanline IRQ), `7` (AxROM w/ single-screen mirroring), `11` (Color Dreams), `34` (BNROM), `66` (GxROM/MHROM w/ bus conflicts), and `71` (Camerica).
- **Native Frontend**: `NSApplication` + `NSWindow` + nearest-neighbor `CALayer` + `CGBitmapContext` (`256×240` upscaled to `512×480`), `NSEvent` keyboard input, and `-nostdlib` system linkage only.

## Build & Run

```sh
make
./nes <rom.nes>
```

Useful targets and flags:

```sh
./nes -h <frames> [-p <hex_pc>] [-d] <rom.nes>   # Headless run + register / $6000 / $F0 / $F8 / console dump
make size                                        # Print on-disk size and Mach-O segment/section breakdown
make bench                                       # Reproduce ARM64 binary-size comparison against binji/smolnes
make test                                        # Run synthetic + standard nes-test-roms accuracy & mapper suites
```

## Controls

| Key | NES Button |
| :--- | :--- |
| `Arrow keys` / `W A S D` | D-Pad |
| `X` / `K` | A |
| `Z` / `J` | B |
| `Space` | Select |
| `Return` | Start |
| `Esc` | Quit |

## Binary Size Breakdown (`size -m nes`)

- `__TEXT,__text`: **`14,328` bytes** (`< 16,384` B; includes CPU/PPU/APU/mappers, Bisqwit NTSC synthesizer, Cocoa/AudioQueue frontend, tables, and strings)
- `__TEXT,__stubs`: `252` bytes (`21` dynamic stubs)
- Total `__TEXT` sections: **`14,580` bytes** (single `16 KiB` `__TEXT` segment page)
- `__DATA,__got`: `168` bytes (`-Wl,-no_data_const` folds GOT into the `16 KiB` `__DATA` page)
- `__DATA,__bss`: `286,720` bytes (`.zerofill`, `0` bytes on disk)
- Signed Mach-O file on disk: **`34,736` bytes** (`__TEXT` 16,384 B + `__DATA` 16,384 B + `__LINKEDIT` 1,968 B)

## Reproducible ARM64 Size Comparison vs `smolnes`

Run `./scripts/compare_smolnes.sh` (or `make bench`) to clone/build [binji/smolnes](https://github.com/binji/smolnes) (`rev 007eb03`) for Apple Silicon ARM64 (`Apple clang 21.0.0`, `macOS 27.3`, Homebrew `sdl2-compat 2.32.74` / `sdl3 3.4.20`) and compare directly against `nes`:

| Binary | Disk Size (B) | `__TEXT,__text` (B) | Total `__TEXT` (B) | BSS / RAM (B) | 3rd-Party Dynamic Deps | Savings vs `smolnes` |
| :--- | ---: | ---: | ---: | ---: | :--- | :--- |
| **`extrasmolnes` (`nes`)** | **34,736** | **14,328** | **14,580** | **286,720** | **None (OS frameworks only)** | baseline |
| `smolnes` (`-O2` upstream default) | 54,344 | 8,660 | 9,280 | 3,231,746 | `libSDL2-2.0.0.dylib` | `nes` is **36.1% smaller** (`-19,608` B) |
| `smolnes` (`-O2 + strip -x`) | 52,672 | 8,660 | 9,280 | 3,231,746 | `libSDL2-2.0.0.dylib` | `nes` is **34.1% smaller** (`-17,936` B) |
| `smolnes` (`-Oz -Wl,-dead_strip,-S + strip -x`) | 52,640 | 7,224 | 7,862 | 3,231,746 | `libSDL2-2.0.0.dylib` | `nes` is **34.0% smaller** (`-17,904` B) |

Why `extrasmolnes` produces a ~34–36% smaller Mach-O executable and uses **11.3× less RAM** despite implementing far more hardware:
- `smolnes` emits separate `__DATA_CONST` and `__DATA` Mach-O `16 KiB` pages (4 file-backed segments vs 3 in `extrasmolnes`), statically reserves ~3.08 MiB in `__DATA,__common`, and relies on external `libSDL2` (`523,840` B + `libSDL3` `2,522,016` B at runtime).
- `smolnes` compiles smaller `__text` primarily because it omits the **2A03 APU / sound entirely**, omits **unofficial CPU opcodes**, omits **cycle-exact dummy R/W, DMA cycle stealing, interrupt timing, PPU open bus decay, diagonal sprite overflow, VBL race dots, and M2-filtered MMC3 A12 IRQ**, and hardcodes a 64-color palette + mappers `0/1/2/3/4/7` (`66` GxROM unsupported).

## Accuracy & Compatibility Results (`make test`)

Verified via `python3 tests/run_tests.py` against `christopherpow/nes-test-roms`:

- **Self-contained unit & Cocoa/AudioQueue smoke suite**: **PASS** (CLI delay, unofficial opcodes, `$4016` open-loop bits, DMC DMA/IRQ, live GUI presentation)
- **Standard Accuracy Suites (`101/101` configured test ROMs passing)**:
  - **CPU**: `nestest` (`-p C000`, `1/1`), `instr_test-v5` (`16/16`), `instr_timing` (`2/2`), `instr_misc` (`4/4`), `cpu_dummy_reads` (`1/1`), `cpu_dummy_writes` (`2/2`), `cpu_exec_space` (`2/2`), `branch_timing_tests` (`3/3`), `cpu_interrupts_v2` (`5/5`)
  - **PPU**: `ppu_vbl_nmi` (`10/10`), `vbl_nmi_timing` (`7/7`), `sprite_hit_tests_2005.10.05` (`11/11`), `sprite_overflow_tests` (`5/5`), `ppu_read_buffer` (`1/1`), `ppu_open_bus` (`1/1`), `oam_read` (`1/1`), `oam_stress` (`1/1`), `blargg_ppu_tests_2005.09.15b` (`4/4` functional: `palette_ram`, `sprite_ram`, `vbl_clear_time`, `vram_access`)
  - **APU & Timing**: `apu_test` (`8/8`), `blargg_apu_2005.07.30` (`01..08`, `8/8`), `read_joy3/thorough_test` (`1/1`), `dmc_dma_during_read4` (`dma_2007_write`, `read_write_2007`, `2/2`)
  - **Mappers**: `mmc3_test_2` Rev B (`5/5`: `1-clocking`, `2-details`, `3-A12_clocking`, `4-scanline_timing`, `5-MMC3`)
- **Known out-of-scope / failing sub-tests in `nes-test-roms`** (not masked):
  - `blargg_ppu_tests_2005/power_up_palette` (`$F0=02`, checks blargg's console's hardware palette RAM power-up state)
  - `mmc3_test_2/6-MMC3_alt` (`$6000=02`, Rev A behavior mutually exclusive with Rev B `5-MMC3`)
  - `blargg_apu_2005.07.30` `09.reset_timing`, `10.len_halt_timing`, `11.len_reload_timing` (`$F0=04/03/04` sub-cycle halt/reload edge timing)
  - `sprdma_and_dmc_dma` (`$6000=01`) and `dmc_dma_during_read4` `dma_2007_read`/`dma_4016_read`/`double_2007_read`
- **Verified Commercial & Open-Source Game/Demo ROMs**:
  - Commercial (local user ROM): `Super Mario Bros. + Duck Hunt (USA).nes` (**Mapper 66** GxROM — verified headless & live Cocoa/AudioQueue)
  - Open-source ROMs across core mappers (`nes-test-roms`): `Sayoonara!.NES` & `nes15-NTSC.nes` (**Mapper 0**), `Retrocoders - Years behind.NES` (**Mapper 1**), `240pee.nes` & `PCM.demo.wgraphics.nes` (**Mapper 2**), `CMC80s.NES` & `quantum_disco_brothers_by_wAMMA.nes` (**Mapper 3**), `BladeBuster.nes` (**Mapper 4**), `oam3.nes` (**Mapper 7**), `test001.nes` (**Mapper 11**), `240pee-bnrom.nes` (**Mapper 34**).
