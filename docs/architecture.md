# Architecture and debugging

## Emulator core

[nes.s](../nes.s) contains the emulator and the macOS frontend. On startup it memory-maps the cartridge read-only, validates the header and bank sizes, then initializes the mapper, video palette, and reset state.

| Area | Entry points in `nes.s` |
| --- | --- |
| Cartridge loading and frame loop | `_main`, `L_header_rom_sizes`, `L_main_loop` |
| CPU instruction and bus timing | `cpu_step`, `cpu_read`, `cpu_write`, `tick_cycle`, `run_dma` |
| Cartridge bank switching | `mapper_init`, `mapper_write`, `L_set_banks` |
| PPU, rendering, and video memory | `ppu_dot_step`, `ppu_reg_read`, `ppu_reg_write`, `ppu_vram_read` |
| APU, sampling, and audio delivery | `apu_step`, `audio_init`, `audio_cb` |
| Window, input, and diagnostic output | `gui_init`, `gui_present_and_events`, `dump_state` |

On ARM64, `x28` points to the emulator state and `w20` through `w25` hold the emulated PC, A, X, Y, stack pointer, and status. The `OFF_*` and `PAGE_*` constants describe internal RAM, mapped cartridge banks, device registers, the audio ring, and the framebuffer. Mapper writes update pointers for four 8 KiB PRG slots and eight 1 KiB CHR slots.

MMC3 uses R0 and R1 for two 2 KiB CHR banks and R2 through R5 for four 1 KiB CHR banks. Its A12 inversion bit swaps the two halves of pattern memory. R6 and R7 are PRG selectors. The synthetic MMC3 regression programs distinct values into all eight registers and verifies the resulting CHR data through `$2007`. [MMC3 bank layout](https://www.nesdev.org/wiki/Programming_MMC3#CHR_banking)

`tick_cycle` advances three PPU dots and one APU step per CPU cycle. CPU reads arbitrate pending OAM and DMC DMA before returning a bus value, including the side effects of repeated reads. The PPU signals frame completion at vblank. The window then presents the framebuffer and polls keyboard events. AudioQueue consumes samples from a ring buffer. Headless runs keep the emulated video and audio timing active while skipping the window and device setup.

## Intel build

[scripts/translate_x86.py](../scripts/translate_x86.py) lowers the ARM64 instruction subset used by `nes.s` into Intel-syntax Mach-O assembly. It preserves the emulator's labels and state layout, maps frequently used ARM registers to x86-64 registers, and keeps other registers in a per-entry spill area. Native call stubs handle macOS calling conventions for system-library calls, Objective-C messages, and variadic output. The audio callback enters with its own spill area.

Use `make nes_x86_64.s` to inspect the generated listing. Make core changes in `nes.s` so they apply to both builds. If a change needs a new ARM64 instruction form or changes a native call signature, update the translator and rerun parity. Translation errors include the source line that failed.

## Reading a headless run

```sh
./nes -h 10 -p C000 -d /tmp/nes-test-roms/other/nestest.nes
```

The first output line contains the final CPU state and diagnostic values. `cyc` and `aud` are decimal. CPU registers, memory status bytes, and `fb` are hexadecimal. The values at `$02`, `$03`, `$6000`, `$F0`, and `$F8` are reported for fixtures that use those addresses for status. The harness checks each ROM's own result convention and compares the parsed fields and console output across builds.

For a core or translator change, run the quick parity tests first. The full parity suite adds external ROMs and the graphical smoke tests.

```sh
make test-parity TEST_ARGS=--quick
make test-parity
```

[tests/run_tests.py](../tests/run_tests.py) lists the fixture paths, frame limits, and expected results. See the [README](../README.md#accuracy-tests) for fixture setup.
