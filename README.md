# extrasmolnes

Ultra-small, complete Nintendo Entertainment System (NES) emulator written in pure ARM64 assembly (`nes.s`) for Apple Silicon macOS.

Emulates the full 2A03 CPU, 2C02 PPU, 2A03 APU, controllers, and core mappers with native macOS `Cocoa` / `CoreGraphics` / `QuartzCore` video and real-time `AudioQueue` 44.1 kHz audio — with zero external libraries and **`13,454` bytes** of `__text` (`34,688`-byte signed Mach-O binary at Apple Silicon's 16 KB page-alignment floor).

## Features

- **2A03 CPU**: Complete official + unofficial opcodes (`LAX`, `SAX`, `ANC`, `ALR`, `ARR`, `XAA`, `AXS`, `SLO`–`ISC`, `SHX`/`SHY`/`AHX`/`TAS`), BCD disabled, `JMP ($xxFF)` page wrap, 1-instruction `CLI`/`SEI`/`PLP` IRQ delay, RMW dummy writes, and OAM/DMC DMA.
- **2C02 PPU**: Dot-by-dot Loopy `v`/`t`/`x`/`w` scroll & fetch pipeline, 8x8 and 8x16 sprites, Sprite 0 hit, diagonal sprite overflow bug, VBL/NMI suppression race, odd-frame dot skip, palette mirroring, and Bisqwit's 512-color NTSC palette synthesis with grayscale & RGB emphasis.
- **2A03 APU**: Pulse 1 & 2 (1's/2's-complement sweeps + envelopes), Triangle (linear counter), Noise (15-bit LFSR short/long modes), DMC (sample DMA + IRQ), 4/5-step frame counter, exact non-linear mixer, and 1-pole DC-blocking HPF @ 44.1 kHz via `AudioQueue`.
- **Mappers**: `0` (NROM), `1` (MMC1 w/ SUROM), `2` (UxROM), `3` (CNROM), `4` (MMC3 w/ A12 scanline IRQ), and `66` (GxROM/MHROM w/ bus conflicts).
- **Native Frontend**: `NSApplication` + `NSWindow` + nearest-neighbor `CALayer` + `CGBitmapContext` (`256×240` upscaled to `512×480`) + `NSEvent` keyboard input.

## Build & Run

```sh
make
./nes <rom.nes>
```

Optional headless / debug flags:

```sh
./nes -h <frames> [-p <hex_pc>] [-d] <rom.nes>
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

## Binary Breakdown (`make`)

- `__TEXT,__text`: `13,454` bytes (instructions, Bisqwit palette math, lookup tables, strings)
- `__TEXT,__stubs`: `240` bytes (`20` dynamic stubs)
- `__DATA,__got`: `160` bytes (`20` GOT slots)
- `__DATA,__bss`: `286,720` bytes (`.zerofill`, `0` bytes on disk)
- Signed Mach-O file on disk: `34,688` bytes (`__TEXT` 16 KB + `__DATA` 16 KB + `__LINKEDIT` 1,920 B)
