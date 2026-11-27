// ============================================================================
// Ultra-Small Complete NES Emulator in Pure ARM64 Assembly (macOS Mach-O)
// Implements:
//   - Ricoh 2A03 CPU (all 256 official + unofficial opcodes, cycle-exact bus)
//   - Ricoh 2C02 PPU (dot-accurate Loopy scrolling, BG, 8x8/8x16 sprites,
//                     Sprite 0 hit, diagonal overflow bug, VBL/NMI race,
//                     Bisqwit 512-color physical NTSC palette w/ RGB emphasis)
//   - Ricoh 2A03 APU (Pulse 1/2 w/ 1's/2's comp sweep, Triangle w/ linear ctr,
//                     Noise 15-bit LFSR, DMC w/ DMA & IRQ, 4/5-step Frame Ctr,
//                     exact hardware non-linear mixer + DC blocker @ 44.1kHz)
//   - Mappers: 0 (NROM), 1 (MMC1), 2 (UxROM), 3 (CNROM), 4 (MMC3 w/ A12 IRQ),
//              7 (AxROM), 11 (Color Dreams), 34 (BNROM), 66 (GxROM), 71 (Camerica)
//   - Cocoa NSWindow + CALayer nearest-neighbor + NSEvent input + AudioQueue
// ============================================================================

.equ EMU_SIZE,          0x46000     // 286,720 bytes (.zerofill BSS, 0 B on disk)

// Offsets from state base pointer x28 (0x0000..0x0FFF reachable in 1 instr)
.equ OFF_RAM,           0x0000      // 2048 B internal RAM ($0000-$07FF)
.equ OFF_CYCLES,        0x0800      // u64 total CPU cycles
.equ OFF_PRG_BASE,      0x0808      // ptr PRG ROM
.equ OFF_CHR_BASE,      0x0810      // ptr CHR ROM/RAM
.equ OFF_PRG_SIZE,      0x0818      // u64 PRG size bytes
.equ OFF_CHR_SIZE,      0x0820      // u64 CHR size bytes
.equ OFF_PRG_SLOT,      0x0828      // 4 x ptr ($8000,$A000,$C000,$E000)
.equ OFF_CHR_SLOT,      0x0848      // 8 x ptr ($0000..$1C00)
.equ OFF_NT_MAP,        0x0888      // 4 x u8 CIRAM 1K page indices
.equ OFF_MAPPER,        0x088C      // u8 mapper ID
.equ OFF_CHR_IS_RAM,    0x088D      // u8
.equ OFF_FOUR_SCR,      0x088E      // u8
.equ OFF_OPEN_BUS,      0x088F      // u8
.equ OFF_NMI_PEND,      0x0890      // u8
.equ OFF_IRQ_SAMPLE,    0x0891      // u8 sampled IRQ state (CLI/SEI delay)
.equ OFF_NMI_SUPPRESS,  0x0892      // u8
.equ OFF_ODD_FRAME,     0x0893      // u8
.equ OFF_IN_DMC_DMA,    0x0894      // u8
.equ OFF_FRAME_DONE,    0x0895      // u8
.equ OFF_CPU_HALTED,    0x0896      // u8
.equ OFF_DUMP_MODE,     0x0897      // u8

// PPU state (0x0898..0x091F)
.equ OFF_PPU_V,         0x0898      // u16
.equ OFF_PPU_T,         0x089A      // u16
.equ OFF_PPU_X,         0x089C      // u8
.equ OFF_PPU_W,         0x089D      // u8
.equ OFF_PPU_CTRL,      0x089E      // u8
.equ OFF_PPU_MASK,      0x089F      // u8
.equ OFF_PPU_STATUS,    0x08A0      // u8
.equ OFF_OAM_ADDR,      0x08A1      // u8
.equ OFF_PPU_BUF,       0x08A2      // u8
.equ OFF_PPU_OPENBUS,   0x08A3      // u8
.equ OFF_SCANLINE,      0x08A4      // u16 (0..261)
.equ OFF_DOT,           0x08A6      // u16 (0..340)
.equ OFF_BG_SH_LO,      0x08A8      // u16
.equ OFF_BG_SH_HI,      0x08AA      // u16
.equ OFF_AT_SH_LO,      0x08AC      // u16
.equ OFF_AT_SH_HI,      0x08AE      // u16
.equ OFF_NT_LATCH,      0x08B0      // u8
.equ OFF_AT_LATCH,      0x08B1      // u8
.equ OFF_BGLO_LATCH,    0x08B2      // u8
.equ OFF_BGHI_LATCH,    0x08B3      // u8
.equ OFF_SPR_CNT,       0x08B4      // u8
.equ OFF_SPR0_PRES,     0x08B5      // u8
.equ OFF_NMI_PREV,      0x08B6      // u8
.equ OFF_SPR_NCNT,      0x08B7      // u8
.equ OFF_SPR0_NPRES,    0x08B8      // u8
.equ OFF_SPR_LO,        0x08BC      // 8 B
.equ OFF_SPR_HI,        0x08C4      // 8 B
.equ OFF_SPR_ATTR,      0x08CC      // 8 B
.equ OFF_SPR_X,         0x08D4      // 8 B
.equ OFF_SEC_OAM,       0x08E0      // 32 B
.equ OFF_PAL_RAM,       0x0900      // 32 B

// Joypads & Sync/DMA State (0x0920..0x0927)
.equ OFF_JOY_STATE,     0x0920      // 2 B
.equ OFF_JOY_SHIFT,     0x0922      // 2 B
.equ OFF_JOY_STROBE,    0x0924      // u8
.equ OFF_NMI_SAMPLE,    0x0925      // u8 sampled NMI edge
.equ OFF_POLL_HOLD,     0x0926      // u8 !=0 freezes interrupt poll (OAM DMA / branch)
.equ OFF_FC_DELAY,      0x0927      // u8 $4017 reset countdown (3 or 4 CPU cycles)

// Mappers (0x0928..0x094F)
.equ OFF_MMC1_SR,       0x0928      // u8
.equ OFF_MMC1_CTRL,     0x0929      // u8
.equ OFF_MMC1_CHR0,     0x092A      // u8
.equ OFF_MMC1_CHR1,     0x092B      // u8
.equ OFF_MMC1_PRG,      0x092C      // u8
.equ OFF_MMC1_CYC,      0x0930      // u64
.equ OFF_MMC3_REGS,     0x0938      // 8 B
.equ OFF_MMC3_SEL,      0x0940      // u8
.equ OFF_MMC3_LATCH,    0x0941      // u8
.equ OFF_MMC3_CNT,      0x0942      // u8
.equ OFF_MMC3_RELOAD,   0x0943      // u8
.equ OFF_MMC3_IRQEN,    0x0944      // u8
.equ OFF_MMC3_IRQPEND,  0x0945      // u8
.equ OFF_MMC3_RAMPROT,  0x0946      // u8
.equ OFF_MMC3_A12PREV,  0x0947      // u8
.equ OFF_MMC3_A12LOW,   0x0948      // u16

// APU (0x0950..0x09EF)
.equ OFF_PULSE1,        0x0950      // 16 B
.equ OFF_PULSE2,        0x0960      // 16 B
// Pulse struct fields: +0 reg0, +1 reg1, +2 period(u16), +4 cnt(u16),
//   +6 len, +7 duty_pos, +8 env_start, +9 env_div, +10 env_decay,
//   +11 sw_reload, +12 sw_div, +13 is_p1
.equ OFF_TRI,           0x0970      // 16 B (+0 ctrl, +1 lin_rel_flag, +2 period(u16), +4 cnt(u16), +6 len, +7 linear, +8 step)
.equ OFF_NOISE,         0x0980      // 16 B (+0 reg0, +1 mode, +2 period(u16), +4 cnt(u16), +6 len, +8 env_start, +9 env_div, +10 env_decay, +12 lfsr(u16))
.equ OFF_DMC,           0x0990      // 24 B (+0 flags, +1 level, +2 start, +3 len_reg, +4 period(u16), +6 cnt(u16), +8 cur_addr(u16), +10 bytes_rem(u16), +12 buf, +13 buf_empty, +14 shift, +15 bits_rem, +16 silence, +17 irq)
.equ OFF_FC_CYC,        0x09B0      // u32
.equ OFF_FC_MODE,       0x09B4      // u8
.equ OFF_FC_INHIB,      0x09B5      // u8
.equ OFF_FC_IRQ,        0x09B6      // u8
.equ OFF_APU_EN,        0x09B7      // u8
.equ OFF_AUD_ACC,       0x09B8      // f32
.equ OFF_HP_X,          0x09BC      // f32
.equ OFF_HP_Y,          0x09C0      // f32
.equ OFF_AUD_WR,        0x09C4      // u32 atomic
.equ OFF_AUD_RD,        0x09C8      // u32 atomic
.equ OFF_AUD_LAST,      0x09CC      // s16
.equ OFF_HEADLESS,      0x09CE      // u8
.equ OFF_QUIT,          0x09CF      // u8
.equ OFF_HL_FRAMES,     0x09D0      // u32
.equ OFF_FRAME_CNT,     0x09D4      // u32
.equ OFF_AUD_ACTIVE,    0x09D8      // u32
.equ OFF_PC_OVR,        0x09DC      // u32 (0 = none, else PC+1)
.equ OFF_AUD_ENERGY,    0x09E0      // u64 sum of |sample| for test verify
.equ OFF_PPU_DECAY,     0x09E8      // 3 B open-bus capacitor decay timers (0..4, 5, 6..7)
.equ OFF_OVF_DOT,       0x09EC      // u16 PPU dot to assert sprite overflow flag

// GUI & ObjC handles (0x0A00..0x0BFF)
.equ OFF_CLS,           0x0A00      // 3 x ptr (NSApplication, NSWindow, NSString)
.equ OFF_SEL,           0x0A20      // 18 x ptr
.equ OFF_NSAPP,         0x0AC0
.equ OFF_NSWIN,         0x0AC8
.equ OFF_CALAYER,       0x0AD0
.equ OFF_CGCTX,         0x0AD8
.equ OFF_AQREF,         0x0AE0
.equ OFF_STR_NEAR,      0x0AE8
.equ OFF_STR_MODE,      0x0AF0
.equ OFF_ASBD,          0x0B00      // 40 B
.equ OFF_AQBUF,         0x0B30      // 3 x ptr

// Page/4K-aligned big buffers (reachable via single `add reg, x28, #N, lsl #12`)
.equ PAGE_CIRAM,        1           // 0x1000 (4 KB nametables)
.equ PAGE_PALRGB,       2           // 0x2000 (2 KB 512x4 RGB palette)
.equ PAGE_OAM,          3           // 0x3000 (256 B Primary OAM)
.equ PAGE_PRGRAM,       4           // 0x4000 (8 KB PRG-RAM)
.equ PAGE_CHRRAM,       6           // 0x6000 (8 KB CHR-RAM)
.equ PAGE_AUDRING,      8           // 0x8000 (8 KB audio ring 4096 x s16)
.equ PAGE_FB,           10          // 0xA000 (245,760 B 256x240 XRGB8888)

// Selector indices in OFF_SEL
.equ S_SHAREDAPP,       0
.equ S_SETACTPOL,       1
.equ S_ALLOC,           2
.equ S_INITWIN,         3
.equ S_SETTITLE,        4
.equ S_STRUTF8,         5
.equ S_CONTENTVIEW,     6
.equ S_SETWANTSLAYER,   7
.equ S_LAYER,           8
.equ S_SETMAGFILTER,    9
.equ S_SETCONTENTS,     10
.equ S_MAKEKEY,         11
.equ S_ACTIVATE,        12
.equ S_NEXTEVENT,       13
.equ S_SENDEVENT,       14
.equ S_TYPE,            15
.equ S_KEYCODE,         16
.equ S_ISVISIBLE,       17

.section __TEXT,__text,regular,pure_instructions
.global _main
.p2align 2

// ============================================================================
// _main(int argc, char **argv)
// ============================================================================
_main:
    stp     x27, x28, [sp, #-64]!
    stp     x25, x26, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x29, x30, [sp, #48]
    add     x29, sp, #48
    stp     x20, x21, [sp, #-32]!
    str     x22, [sp, #16]

    mov     x19, x0                 // argc
    mov     x20, x1                 // argv
    adrp    x28, _emu@PAGE
    add     x28, x28, _emu@PAGEOFF

    // Parse CLI flags: [-h <frames>] [-p <hex_pc>] [-d] <rom.nes>
    mov     w21, #1                 // i = 1
    mov     x22, #0                 // rom_path = NULL
L_arg_loop:
    cmp     w21, w19
    b.ge    L_args_done
    ldr     x0, [x20, w21, sxtw #3]
    ldrb    w1, [x0]
    cmp     w1, #'-'
    b.ne    L_arg_rom
    ldrb    w1, [x0, #1]
    cmp     w1, #'h'
    b.eq    L_arg_hl
    cmp     w1, #'d'
    b.eq    L_arg_dump
    cmp     w1, #'p'
    b.eq    L_arg_pc
    b       L_arg_next
L_arg_hl:
    mov     w1, #1
    strb    w1, [x28, #OFF_HEADLESS]
    add     w21, w21, #1
    cmp     w21, w19
    b.ge    L_args_done
    ldr     x0, [x20, w21, sxtw #3]
    bl      parse_num
    str     w0, [x28, #OFF_HL_FRAMES]
    b       L_arg_next
L_arg_dump:
    mov     w1, #1
    strb    w1, [x28, #OFF_DUMP_MODE]
    b       L_arg_next
L_arg_pc:
    add     w21, w21, #1
    cmp     w21, w19
    b.ge    L_args_done
    ldr     x0, [x20, w21, sxtw #3]
    bl      parse_num
    add     w0, w0, #1              // store PC+1 so 0 means none
    str     w0, [x28, #OFF_PC_OVR]
    b       L_arg_next
L_arg_rom:
    mov     x22, x0
L_arg_next:
    add     w21, w21, #1
    b       L_arg_loop

L_args_done:
    cbnz    x22, L_open_rom
    adr     x0, str_usage
    bl      _printf
    b       L_exit_err

L_open_rom:
    // fd = open(rom_path, O_RDONLY=0)
    mov     x0, x22
    mov     w1, #0
    bl      _open
    cmp     w0, #0
    b.lt    L_exit_err
    mov     w21, w0                 // fd

    // size = lseek(fd, 0, SEEK_END=2)
    mov     x1, #0
    mov     w2, #2
    bl      _lseek
    mov     x22, x0                 // file size
    cmp     x22, #16
    b.lt    L_exit_err

    // ptr = mmap(0, size, PROT_READ=1, MAP_PRIVATE=2, fd, 0)
    mov     x0, #0
    mov     x1, x22
    mov     w2, #1
    mov     w3, #2
    mov     w4, w21
    mov     x5, #0
    bl      _mmap
    cmn     x0, #1
    b.eq    L_exit_err
    mov     x23, x0                 // rom ptr
    mov     w0, w21
    bl      _close

    // Parse iNES header
    ldr     w0, [x23]
    ldr     w1, L_ines_magic
    cmp     w0, w1
    b.ne    L_exit_err

    ldrb    w0, [x23, #4]           // PRG 16K units
    lsl     x0, x0, #14
    str     x0, [x28, #OFF_PRG_SIZE]
    ldrb    w1, [x23, #5]           // CHR 8K units
    lsl     x1, x1, #13
    str     x1, [x28, #OFF_CHR_SIZE]

    ldrb    w2, [x23, #6]           // flags 6
    ldrb    w3, [x23, #7]           // flags 7
    // Check dirty iNES headers: if bytes 12..15 non-zero and (flags7 & 0x0C) == 0, ignore flags7
    and     w4, w3, #0x0C
    cmp     w4, #0x08
    b.eq    1f
    ldr     w4, [x23, #12]
    cbz     w4, 1f
    mov     w3, #0
1:
    lsr     w4, w2, #4
    and     w3, w3, #0xF0
    orr     w4, w4, w3
    strb    w4, [x28, #OFF_MAPPER]

    // Trainer skip (512 bytes if flags6 & 4)
    add     x5, x23, #16
    tst     w2, #4
    add     x6, x5, #512
    csel    x5, x6, x5, ne
    str     x5, [x28, #OFF_PRG_BASE]

    // CHR pointer: if chr_size == 0 -> CHR-RAM in BSS (PAGE_CHRRAM)
    cbnz    x1, 2f
    add     x6, x28, #PAGE_CHRRAM, lsl #12
    mov     w7, #0x2000
    str     x7, [x28, #OFF_CHR_SIZE]
    mov     w7, #1
    strb    w7, [x28, #OFF_CHR_IS_RAM]
    b       3f
2:
    add     x6, x5, x0
3:
    str     x6, [x28, #OFF_CHR_BASE]

    // Initial mirroring: 4-screen (flags6 & 8) -> 0x03020100, V (flags6 & 1) -> 0x01000100, H -> 0x01010000
    tst     w2, #8
    b.eq    4f
    mov     w7, #1
    strb    w7, [x28, #OFF_FOUR_SCR]
    ldr     w7, L_nt_4scr
    b       5f
4:
    tst     w2, #1
    ldr     w7, L_nt_vert
    ldr     w8, L_nt_horiz
    csel    w7, w7, w8, ne
5:
    str     w7, [x28, #OFF_NT_MAP]

    // Initialize mappers, Bisqwit palette, PPU, APU, CPU
    bl      mapper_init
    bl      pal_init_bisqwit
    bl      nes_reset

    ldrb    w0, [x28, #OFF_HEADLESS]
    cbnz    w0, L_main_loop

    bl      gui_init
    bl      audio_init

// ============================================================================
// Main Frame Loop (CPU state pinned: w20=PC, w21=A, w22=X, w23=Y, w24=S, w25=P)
// ============================================================================
L_main_loop:
    strb    wzr, [x28, #OFF_FRAME_DONE]
L_frame_step:
    ldrb    w0, [x28, #OFF_NMI_SAMPLE]
    cbz     w0, 1f
    strb    wzr, [x28, #OFF_NMI_SAMPLE]
    strb    wzr, [x28, #OFF_NMI_PEND]
    mov     w0, #0                  // vec 0 = NMI ($FFFA)
    bl      cpu_do_interrupt
    b       2f
1:
    ldrb    w0, [x28, #OFF_IRQ_SAMPLE]
    cbz     w0, 1f
    mov     w0, #1                  // vec 1 = IRQ ($FFFE)
    bl      cpu_do_interrupt
    b       2f
1:
    bl      cpu_step
2:
    ldrb    w0, [x28, #OFF_FRAME_DONE]
    cbz     w0, L_frame_step

    ldr     w0, [x28, #OFF_FRAME_CNT]
    add     w0, w0, #1
    str     w0, [x28, #OFF_FRAME_CNT]

    ldrb    w0, [x28, #OFF_HEADLESS]
    cbz     w0, L_gui_frame

    ldr     w0, [x28, #OFF_HL_FRAMES]
    subs    w0, w0, #1
    str     w0, [x28, #OFF_HL_FRAMES]
    b.gt    L_main_loop

    ldrb    w0, [x28, #OFF_DUMP_MODE]
    cbz     w0, L_exit_ok
    bl      dump_state
    b       L_exit_ok

L_gui_frame:
    bl      gui_present_and_events
    ldrb    w0, [x28, #OFF_QUIT]
    cbnz    w0, L_exit_ok

    // Pace to audio ring buffer if AudioQueue is active, else 16ms usleep
    ldr     w0, [x28, #OFF_AUD_ACTIVE]
    cbz     w0, L_fallback_sleep
L_aud_wait:
    add     x9, x28, #OFF_AUD_WR
    ldar    w1, [x9]
    add     x9, x28, #OFF_AUD_RD
    ldar    w2, [x9]
    sub     w1, w1, w2
    cmp     w1, #2205               // ~50ms ahead
    b.lt    L_main_loop
    mov     w0, #500
    bl      _usleep
    b       L_aud_wait
L_fallback_sleep:
    mov     w0, #16000
    bl      _usleep
    b       L_main_loop

L_exit_ok:
    mov     w0, #0
    b       L_ret
L_exit_err:
    mov     w0, #1
L_ret:
    ldr     x22, [sp, #16]
    ldp     x20, x21, [sp], #32
    ldp     x29, x30, [sp, #48]
    ldp     x23, x24, [sp, #32]
    ldp     x25, x26, [sp, #16]
    ldp     x27, x28, [sp], #64
    ret

// Parse decimal or 0x hex string in x0 -> x0
parse_num:
    mov     x1, #0
    mov     x4, #10
    ldrb    w2, [x0]
    cmp     w2, #'0'
    b.ne    1f
    ldrb    w2, [x0, #1]
    orr     w2, w2, #0x20
    cmp     w2, #'x'
    b.ne    1f
    add     x0, x0, #2
    mov     x4, #16
1:  ldrb    w2, [x0], #1
    cbz     w2, 4f
    sub     w3, w2, #'0'
    cmp     w3, #9
    b.ls    2f
    orr     w2, w2, #0x20
    sub     w3, w2, #('a' - 10)
2:  mul     x1, x1, x4
    add     x1, x1, x3
    b       1b
4:  mov     x0, x1
    ret

// ============================================================================
// Reset NES Hardware State
// ============================================================================
nes_reset:
    stp     x29, x30, [sp, #-16]!
    mov     w21, #0                 // A = 0
    mov     w22, #0                 // X = 0
    mov     w23, #0                 // Y = 0
    mov     w24, #0xFD              // S = $FD
    mov     w25, #0x24              // P = NV1BDIZC (I=1, bit5=1)
    mov     w0, #1
    strh    w0, [x28, #OFF_NOISE + 12]  // noise LFSR = 1
    strb    w0, [x28, #OFF_DMC + 13]    // dmc buf_empty = 1
    strb    w0, [x28, #OFF_DMC + 16]    // dmc silence = 1
    strb    w0, [x28, #OFF_PULSE1 + 13] // is_p1 = 1
    mov     w0, #261
    strh    w0, [x28, #OFF_SCANLINE]
    strh    wzr, [x28, #OFF_DOT]

    ldr     w0, [x28, #OFF_PC_OVR]
    cbz     w0, 1f
    sub     w20, w0, #1
    b       2f
1:
    mov     w0, #0xFFFC
    bl      mem_read_raw
    str     w0, [sp, #-16]!
    mov     w0, #0xFFFD
    bl      mem_read_raw
    ldr     w9, [sp], #16
    orr     w20, w9, w0, lsl #8
2:
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// Bisqwit Physical 2C02 NTSC 512-Color Palette Generator
// Generates all 64 colors x 8 emphasis combos into pal_rgb[512]
// ============================================================================
pal_init_bisqwit:
    stp     x27, x28, [sp, #-48]!
    stp     x25, x26, [sp, #16]
    stp     x29, x30, [sp, #32]
    stp     d8, d9, [sp, #-48]!
    stp     d10, d11, [sp, #16]
    stp     d12, d13, [sp, #32]

    add     x25, x28, #PAGE_PALRGB, lsl #12
    mov     w26, #0                 // pixel = 0..511
    adr     x27, L_pal_const

L_pal_loop:
    and     w0, w26, #0x0F          // color = pixel & 0x0F
    cmp     w0, #0x0E
    b.lt    1f
    mov     w1, #1
    b       2f
1:
    ubfx    w1, w26, #4, #2         // level = (pixel >> 4) & 3
2:
    // lo = levels[level + (color==0 ? 4 : 0)]
    cmp     w0, #0
    cset    w2, eq
    add     w2, w1, w2, lsl #2
    ldr     s8, [x27, w2, uxtw #2]  // s8 = lo
    // hi = levels[level + (color < 0xD ? 4 : 0)]
    cmp     w0, #0x0D
    cset    w2, lt
    add     w2, w1, w2, lsl #2
    ldr     s9, [x27, w2, uxtw #2]  // s9 = hi

    movi    d10, #0                 // y = 0
    movi    d11, #0                 // i = 0
    movi    d12, #0                 // q = 0
    mov     w19, #0                 // p = 0..11
    ldr     x22, L_wave_mask        // 0x00000003F03F03F0

L_wave_loop:
    and     w0, w26, #0x0F
    add     w2, w0, w19
    lsr     x3, x22, x2
    tst     x3, #1
    fcsel   s13, s9, s8, ne         // spot = hi or lo

    // De-emphasis bits: 0x40->p+12, 0x80->p+4, 0x100->p+8
    lsr     x3, x22, x19
    ubfx    w4, w3, #12, #1         // wave(p, 12)
    ubfx    w5, w3, #4, #1          // wave(p, 4)
    ubfx    w6, w3, #8, #1          // wave(p, 8)
    orr     w4, w4, w5, lsl #1
    orr     w4, w4, w6, lsl #2
    ubfx    w5, w26, #6, #3
    tst     w4, w5
    b.eq    4f
    ldr     s0, [x27, #32]          // 0.746f
    fmul    s13, s13, s0
4:
    // v = (spot - 0.518) / (1.962 - 0.518) / 12.0
    ldr     s0, [x27, #4]           // 0.518f
    fsub    s13, s13, s0
    ldr     s0, [x27, #36]          // 1 / (1.444 * 12.0)
    fmul    s13, s13, s0            // s13 = v

    fadd    s10, s10, s13           // y += v
    add     x21, x27, #68           // sin(pi*p/6) table (15 floats)
    add     w2, w19, #3
    ldr     s0, [x21, w2, uxtw #2]  // cos = sin(p + 3)
    fadd    s0, s0, s0              // sat = 2.0
    fmadd   s11, s0, s13, s11       // i += 2 * v * cos
    ldr     s0, [x21, w19, uxtw #2] // sin(p)
    fadd    s0, s0, s0
    fmadd   s12, s0, s13, s12       // q += 2 * v * sin

    add     w19, w19, #1
    cmp     w19, #12
    b.lt    L_wave_loop

    // Convert YIQ -> RGB + gamma (2.2/1.8) + clamp 0..255
    mov     w20, #0                 // packed RGB
    mov     w19, #0                 // ch = 0(R), 1(G), 2(B)
    add     x21, x27, #40           // matrix rows (2 floats per ch)
L_rgb_ch:
    ldp     s0, s1, [x21], #8
    fmul    s0, s0, s11             // ci * i
    fmadd   s0, s1, s12, s0         // ci*i + cq*q
    fadd    s0, s10, s0             // val = y + ci*i + cq*q
    fcmp    s0, #0.0
    b.gt    1f
    mov     w0, #0
    b       2f
1:
    ldr     s1, [x27, #64]          // 2.2 / 1.8 = 1.2222222f
    bl      _powf
    ldr     s1, [x27, #128]         // 255.0f
    fmul    s0, s0, s1
    fcvtzs  w0, s0
    cmp     w0, #255
    mov     w1, #255
    csel    w0, w1, w0, gt
2:
    lsl     w20, w20, #8
    orr     w20, w20, w0
    add     w19, w19, #1
    cmp     w19, #3
    b.lt    L_rgb_ch

    str     w20, [x25, w26, uxtw #2]
    add     w26, w26, #1
    cmp     w26, #512
    b.lt    L_pal_loop

    ldp     d12, d13, [sp, #32]
    ldp     d10, d11, [sp, #16]
    ldp     d8, d9, [sp], #48
    ldp     x29, x30, [sp, #32]
    ldp     x25, x26, [sp, #16]
    ldp     x27, x28, [sp], #48
    ret

.p2align 3
L_wave_mask:
    .quad 0x00000003F03F03F0
L_pal_const:
    .float 0.350, 0.518, 0.962, 1.550       // +0..12  levels low
    .float 1.094, 1.506, 1.962, 1.962       // +16..28 levels high
    .float 0.746                            // +32 attenuation
    .float 0.0577100646                     // +36 1 / ((1.962 - 0.518) * 12)
    .float  0.946882,  0.623557             // +40 R: ci, cq
    .float -0.274788, -0.635691             // +48 G: ci, cq
    .float -1.108545,  1.709007             // +56 B: ci, cq
    .float  1.2222222                       // +64 gamma 2.2 / 1.8
    // +68: sin(pi*p/6) for p=0..14 (cos(p)=sin(p+3))
    .float  0.0, 0.5, 0.8660254, 1.0, 0.8660254, 0.5, 0.0
    .float -0.5, -0.8660254, -1.0, -0.8660254, -0.5, 0.0, 0.5, 0.8660254
    .float  255.0                           // +128 scale

// ============================================================================
// 2A03 CPU Core (Preserves x19..x28 across memory & tick helpers!)
// Wait: cpu_read/cpu_write/tick_cycle ONLY touch x0..x17, x29, x30!
// ============================================================================
tick_cycle:
    stp     x29, x30, [sp, #-16]!
    // Sample IRQ before PPU/APU advances so final instruction cycle sees prev cycle state
    ldrb    w0, [x28, #OFF_POLL_HOLD]
    ldrb    w1, [x28, #OFF_IN_DMC_DMA]
    orr     w0, w0, w1
    cbnz    w0, 1f
    ldrb    w1, [x28, #OFF_FC_IRQ]
    ldrb    w2, [x28, #OFF_DMC + 17]
    ldrb    w3, [x28, #OFF_MMC3_IRQPEND]
    orr     w1, w1, w2
    orr     w1, w1, w3
    and     w2, w25, #4
    cmp     w1, #0
    ccmp    w2, #0, #0, ne
    cset    w0, eq
    strb    w0, [x28, #OFF_IRQ_SAMPLE]
1:
    // MMC3 M2 filter: count CPU cycles while A12==0 (clamped)
    ldrb    w0, [x28, #OFF_MMC3_A12PREV]
    cbnz    w0, 2f
    ldrh    w1, [x28, #OFF_MMC3_A12LOW]
    cmp     w1, #8
    b.ge    2f
    add     w1, w1, #1
    strh    w1, [x28, #OFF_MMC3_A12LOW]
2:
    ldr     x0, [x28, #OFF_CYCLES]
    add     x0, x0, #1
    str     x0, [x28, #OFF_CYCLES]
    bl      ppu_dot_step
    // Sample NMI edge after PPU dot #1 of the cycle
    ldrb    w0, [x28, #OFF_POLL_HOLD]
    ldrb    w1, [x28, #OFF_IN_DMC_DMA]
    orr     w0, w0, w1
    cbnz    w0, 3f
    ldrb    w0, [x28, #OFF_NMI_PEND]
    strb    w0, [x28, #OFF_NMI_SAMPLE]
3:
    bl      ppu_dot_step
    bl      ppu_dot_step
    bl      apu_step
    ldp     x29, x30, [sp], #16
    ret

// cpu_read(w0=addr16) -> w0=val8 (ticks 1 CPU cycle)
cpu_read:
    stp     x0, x30, [sp, #-16]!
    bl      tick_cycle
    ldr     w0, [sp]
    bl      mem_read_raw
    ldr     x30, [sp, #8]
    add     sp, sp, #16
    ret

// cpu_write(w0=addr16, w1=val8) (ticks 1 CPU cycle)
cpu_write:
    stp     x0, x1, [sp, #-16]!
    str     x30, [sp, #-16]!
    bl      tick_cycle
    ldr     x30, [sp], #16
    ldp     x0, x1, [sp], #16
    b       mem_write_raw

cpu_push: // w0 = byte
    mov     w1, w0
    orr     w0, w24, #0x0100
    sub     w24, w24, #1
    and     w24, w24, #0xFF
    b       cpu_write

cpu_pop: // -> w0 = byte
    add     w24, w24, #1
    and     w24, w24, #0xFF
    orr     w0, w24, #0x0100
    b       cpu_read

fetch_pc_byte:
    mov     w0, w20
    add     w20, w20, #1
    and     w20, w20, #0xFFFF
    b       cpu_read

fetch_pc_word:
    str     x30, [sp, #-16]!
    bl      fetch_pc_byte
    str     w0, [sp, #8]
    bl      fetch_pc_byte
    ldr     w1, [sp, #8]
    orr     w0, w1, w0, lsl #8
    ldr     x30, [sp], #16
    ret

// set_nz(w0=val8) -> preserves w0, updates N(bit7) and Z(bit1) in w25
set_nz:
    and     w0, w0, #0xFF
    bic     w25, w25, #0x80
    bic     w25, w25, #0x02
    and     w1, w0, #0x80
    orr     w25, w25, w1
    cmp     w0, #0
    cset    w1, eq
    orr     w25, w25, w1, lsl #1
    ret

// do_cmp(w0=reg8, w1=val8)
do_cmp:
    sub     w2, w0, w1
    bic     w25, w25, #0x01
    cmp     w2, #0
    cset    w3, ge
    orr     w25, w25, w3
    mov     w0, w2
    b       set_nz

// cpu_do_interrupt(w0 = 0(NMI), 1(IRQ), 2(BRK))
cpu_do_interrupt:
    stp     x19, x30, [sp, #-16]!
    mov     w19, w0
    cmp     w19, #2
    b.eq    1f
    mov     w0, w20                 // dummy read PC (cycles 1 & 2 for NMI/IRQ)
    bl      cpu_read
    mov     w0, w20
    bl      cpu_read
1:
    lsr     w0, w20, #8
    bl      cpu_push
    and     w0, w20, #0xFF
    bl      cpu_push
    // Push P: bit 5 always 1; bit 4 (B) = 1 only for BRK (w19==2)
    cmp     w19, #2
    mov     w1, #0x30
    mov     w2, #0x20
    csel    w1, w1, w2, eq
    orr     w0, w25, w1
    bl      cpu_push
    cbz     w19, 2f
    ldrb    w0, [x28, #OFF_NMI_SAMPLE]
    cbz     w0, 2f
    strb    wzr, [x28, #OFF_NMI_PEND]
    mov     w19, #0                 // NMI hijacks IRQ/BRK vector
2:
    strb    wzr, [x28, #OFF_NMI_SAMPLE]
    mov     w0, #1
    strb    w0, [x28, #OFF_POLL_HOLD] // vector fetch does not pre-arm next instruction NMI
    orr     w25, w25, #0x04           // I = 1
    strb    wzr, [x28, #OFF_IRQ_SAMPLE]
    // Vector: NMI=$FFFA, IRQ/BRK=$FFFE
    cmp     w19, #0
    mov     w0, #0xFFFA
    mov     w1, #0xFFFE
    csel    w19, w0, w1, eq
    mov     w0, w19
    bl      cpu_read
    sub     sp, sp, #16
    str     w0, [sp]
    add     w0, w19, #1
    bl      cpu_read
    strb    wzr, [x28, #OFF_POLL_HOLD]
    ldr     w1, [sp], #16
    orr     w20, w1, w0, lsl #8
    ldp     x19, x30, [sp], #16
    ret

// get_addr(w0=bbb, w1=force_extra, w2=use_y) -> w0 = addr16
get_addr:
    stp     x19, x30, [sp, #-32]!
    stp     w1, w2, [sp, #16]       // [sp,#16]=force_extra, [sp,#20]=use_y
    mov     w19, w0
    cbz     w19, L_am_indx
    cmp     w19, #1
    b.eq    L_am_zp
    cmp     w19, #2
    b.eq    L_am_imm
    cmp     w19, #3
    b.eq    L_am_abs
    cmp     w19, #4
    b.eq    L_am_indy
    cmp     w19, #5
    b.eq    L_am_zpxy
    cmp     w19, #6
    b.eq    L_am_absy
L_am_absx: // bbb==7
    bl      fetch_pc_word
    ldr     w2, [sp, #20]
    cbnz    w2, L_am_idx_y
    mov     w1, w22                 // X
    b       L_am_idx_common
L_am_absy: // bbb==6
    bl      fetch_pc_word
L_am_idx_y:
    mov     w1, w23                 // Y
L_am_idx_common:
    // w0=base, w1=idx
    str     w0, [sp, #24]
    str     w1, [sp, #28]
    add     w2, w0, w1
    and     w3, w0, #0xFF00
    and     w4, w2, #0xFF00
    ldr     w5, [sp, #16]           // force_extra
    cmp     w3, w4
    cset    w6, ne
    str     w6, [sp, #16]           // save crossed flag for SHX/SHY/AHX/TAS
    orr     w5, w5, w6
    cbz     w5, 1f
    and     w0, w2, #0xFF
    orr     w0, w3, w0              // dummy read wrong-page addr
    bl      cpu_read
    ldp     w0, w1, [sp, #24]
    add     w2, w0, w1
1:
    ldr     w6, [sp, #16]
    and     w0, w2, #0xFFFF
    orr     w0, w0, w6, lsl #16
    b       L_am_done
L_am_indx: // (zp, X)
    bl      fetch_pc_byte
    str     w0, [sp, #24]
    bl      cpu_read                // dummy read zp
    ldr     w0, [sp, #24]
    add     w1, w0, w22
    and     w0, w1, #0xFF
    b       L_am_ind_ptr
L_am_indy: // (zp), Y
    bl      fetch_pc_byte
L_am_ind_ptr:
    str     w0, [sp, #24]
    bl      cpu_read
    str     w0, [sp, #28]           // lo
    ldr     w0, [sp, #24]
    add     w0, w0, #1
    and     w0, w0, #0xFF
    bl      cpu_read
    ldr     w1, [sp, #28]
    orr     w0, w1, w0, lsl #8      // base
    cmp     w19, #4
    b.eq    L_am_idx_y              // (zp),Y adds Y w/ page cross
    b       L_am_done
L_am_zp:
    bl      fetch_pc_byte
    b       L_am_done
L_am_imm:
    mov     w0, w20
    add     w20, w20, #1
    and     w20, w20, #0xFFFF
    b       L_am_done
L_am_abs:
    bl      fetch_pc_word
    b       L_am_done
L_am_zpxy:
    bl      fetch_pc_byte
    str     w0, [sp, #24]
    bl      cpu_read                // dummy read zp
    ldr     w0, [sp, #24]
    ldr     w2, [sp, #20]
    cbnz    w2, 1f
    add     w0, w0, w22
    b       2f
1:
    add     w0, w0, w23
2:
    and     w0, w0, #0xFF
L_am_done:
    ldp     x19, x30, [sp], #32
    ret

// do_alu(w0=aaa, w1=val8) -> executes ORA,AND,EOR,ADC,-,LDA,CMP,SBC
do_alu:
    stp     x19, x30, [sp, #-16]!
    and     w1, w1, #0xFF
    cbz     w0, L_alu_ora
    cmp     w0, #1
    b.eq    L_alu_and
    cmp     w0, #2
    b.eq    L_alu_eor
    cmp     w0, #3
    b.eq    L_alu_adc
    cmp     w0, #5
    b.eq    L_alu_lda
    cmp     w0, #6
    b.eq    L_alu_cmp
    // aaa==7: SBC -> invert M and fall into ADC!
    eor     w1, w1, #0xFF
L_alu_adc:
    and     w2, w25, #1             // C
    add     w3, w21, w1
    add     w3, w3, w2              // sum = A + M + C
    bic     w25, w25, #0x40         // clear V and C
    bic     w25, w25, #0x01
    cmp     w3, #0xFF
    cset    w4, gt
    orr     w25, w25, w4            // new C
    eor     w4, w21, w1             // A ^ M
    mvn     w4, w4                  // ~(A ^ M)
    eor     w5, w21, w3             // A ^ sum
    and     w4, w4, w5
    and     w4, w4, #0x80
    lsr     w4, w4, #1              // V at bit 6
    orr     w25, w25, w4
    and     w21, w3, #0xFF
    mov     w0, w21
    bl      set_nz
    b       L_alu_ret
L_alu_ora:
    orr     w21, w21, w1
    mov     w0, w21
    bl      set_nz
    b       L_alu_ret
L_alu_and:
    and     w21, w21, w1
    mov     w0, w21
    bl      set_nz
    b       L_alu_ret
L_alu_eor:
    eor     w21, w21, w1
    mov     w0, w21
    bl      set_nz
    b       L_alu_ret
L_alu_lda:
    mov     w21, w1
    mov     w0, w21
    bl      set_nz
    b       L_alu_ret
L_alu_cmp:
    mov     w0, w21
    bl      do_cmp
L_alu_ret:
    ldp     x19, x30, [sp], #16
    ret

// do_rmw(w0=aaa, w1=val8) -> w0=new8 (ASL,ROL,LSR,ROR,-,-,DEC,INC)
do_rmw:
    stp     x19, x30, [sp, #-16]!
    and     w1, w1, #0xFF
    cmp     w0, #6
    b.eq    L_rmw_dec
    cmp     w0, #7
    b.eq    L_rmw_inc
    and     w2, w25, #1             // old C
    bic     w25, w25, #1
    cmp     w0, #2
    b.ge    L_rmw_right
    // 0=ASL, 1=ROL
    ubfx    w3, w1, #7, #1
    orr     w25, w25, w3
    lsl     w3, w1, #1
    cmp     w0, #1
    csel    w2, w2, wzr, eq
    orr     w0, w3, w2
    b       L_rmw_nz
L_rmw_right: // 2=LSR, 3=ROR
    and     w3, w1, #1
    orr     w25, w25, w3
    lsr     w3, w1, #1
    cmp     w0, #3
    csel    w2, w2, wzr, eq
    orr     w0, w3, w2, lsl #7
    b       L_rmw_nz
L_rmw_dec:
    sub     w0, w1, #1
    b       L_rmw_nz
L_rmw_inc:
    add     w0, w1, #1
L_rmw_nz:
    bl      set_nz
    ldp     x19, x30, [sp], #16
    ret

// ============================================================================
// cpu_step: Unified aaabbbcc 256-opcode execution
// ============================================================================
cpu_step:
    stp     x29, x30, [sp, #-32]!
    ldrb    w0, [x28, #OFF_CPU_HALTED]
    cbz     w0, 1f
    bl      tick_cycle
    b       L_cpu_exit
1:
    bl      fetch_pc_byte
    mov     w19, w0                 // w19 = opcode

    and     w0, w19, #3             // cc
    cbz     w0, L_op_cc0
    cmp     w0, #1
    b.eq    L_op_cc1
    cmp     w0, #2
    b.eq    L_op_cc2
    b       L_op_cc3

// ---- cc == 00 ----
L_op_cc0:
    ubfx    w1, w19, #2, #3         // bbb
    ubfx    w2, w19, #5, #3         // aaa
    cmp     w1, #4
    b.eq    L_cc0_branch
    cmp     w1, #2
    b.eq    L_cc0_stack_y
    cmp     w1, #6
    b.eq    L_cc0_flags
    cbz     w1, L_cc0_b0

    // bbb in {1, 3, 5, 7}
    mov     w0, w1
    cmp     w2, #4
    ccmp    w1, #7, #0, eq
    cset    w1, eq                  // force_extra = (aaa==4 && bbb==7) SHY
    mov     w2, #0
    bl      get_addr
    mov     w26, w0
    cmp     w19, #0x4C
    b.eq    L_cc0_jmp
    cmp     w19, #0x6C
    b.eq    L_cc0_jmp_ind
    ubfx    w2, w19, #5, #3         // aaa
    ubfx    w1, w19, #2, #3         // bbb
    cmp     w2, #1
    b.eq    L_cc0_bit
    cmp     w2, #4
    b.eq    L_cc0_sty
    cmp     w2, #5
    b.eq    L_cc0_ldy
    cmp     w2, #6
    b.ge    L_cc0_cp
L_cc0_nop_mem:
    mov     w0, w26
    bl      cpu_read
    b       L_cpu_done
L_cc0_jmp:
    mov     w20, w26
    b       L_cpu_done
L_cc0_jmp_ind:
    mov     w0, w26
    bl      cpu_read
    str     w0, [sp, #20]
    and     w0, w26, #0xFF00
    add     w1, w26, #1
    and     w1, w1, #0xFF
    orr     w0, w0, w1
    bl      cpu_read
    ldr     w1, [sp, #20]
    orr     w20, w1, w0, lsl #8
    b       L_cpu_done
L_cc0_bit:
    cmp     w1, #5
    b.ge    L_cc0_nop_mem
    mov     w0, w26
    bl      cpu_read
    bic     w25, w25, #0xC0
    bic     w25, w25, #0x02
    and     w1, w0, #0xC0
    orr     w25, w25, w1
    tst     w0, w21
    cset    w1, eq
    orr     w25, w25, w1, lsl #1
    b       L_cpu_done
L_cc0_sty:
    mov     w3, w23
    cmp     w1, #7
    b.eq    L_st_glitch_wr
    b       L_st_wr
L_cc0_ldy:
    mov     w0, w26
    bl      cpu_read
    b       L_y_nz
L_cc0_cp:
    cmp     w1, #5
    b.ge    L_cc0_nop_mem
    mov     w0, w26
    bl      cpu_read
L_cp_val:
    mov     w1, w0
    tst     w19, #0x20
    csel    w0, w22, w23, ne
    bl      do_cmp
    b       L_cpu_done

L_cc0_branch:
    bl      fetch_pc_byte
    mov     w26, w0
    adr     x9, L_br_masks
    ubfx    w1, w19, #6, #2
    ldrb    w2, [x9, w1, uxtw]
    tst     w25, w2
    cset    w3, ne
    ubfx    w4, w19, #5, #1
    cmp     w3, w4
    b.ne    L_cpu_done
    sxtb    w1, w26
    add     w2, w20, w1
    and     w2, w2, #0xFFFF
    eor     w3, w2, w20
    tst     w3, #0xFF00
    b.ne    2f
    // Taken branch without page cross skips interrupt poll on cycle 3
    str     w2, [sp, #20]
    mov     w1, #1
    strb    w1, [x28, #OFF_POLL_HOLD]
    mov     w0, w20
    bl      cpu_read
    strb    wzr, [x28, #OFF_POLL_HOLD]
    ldr     w2, [sp, #20]
    b       1f
2:
    str     w2, [sp, #20]
    mov     w0, w20
    bl      cpu_read
    ldr     w2, [sp, #20]
    and     w0, w20, #0xFF00
    and     w1, w2, #0xFF
    orr     w0, w0, w1
    bl      cpu_read
    ldr     w2, [sp, #20]
1:
    mov     w20, w2
    b       L_cpu_done

L_cc0_stack_y:
    mov     w0, w20
    bl      cpu_read
    ubfx    w2, w19, #5, #3
    cbz     w2, 1f                  // PHP
    cmp     w2, #2
    b.eq    2f                      // PHA
    b.gt    3f
    orr     w0, w24, #0x0100        // PLP
    bl      cpu_read
    bl      cpu_pop
    bic     w0, w0, #0x10
    orr     w25, w0, #0x20
    b       L_cpu_done
1:  orr     w0, w25, #0x30
    bl      cpu_push
    b       L_cpu_done
2:  mov     w0, w21
    bl      cpu_push
    b       L_cpu_done
3:  cmp     w2, #3
    b.ne    4f
    orr     w0, w24, #0x0100        // PLA
    bl      cpu_read
    bl      cpu_pop
    b       L_a_nz
4:  cmp     w2, #5
    b.eq    5f                      // TAY
    b.gt    6f
    sub     w0, w23, #1             // DEY
    b       L_y_nz
5:  mov     w0, w21                 // TAY
    b       L_y_nz
6:  cmp     w2, #6
    b.ne    7f
    add     w0, w23, #1             // INY
    b       L_y_nz
7:  add     w0, w22, #1             // INX
    b       L_x_nz

L_cc0_flags:
    mov     w0, w20
    bl      cpu_read
    cmp     w19, #0x98
    b.eq    1f
    cmp     w19, #0xB8
    b.eq    2f
    adr     x9, L_flag_masks
    ubfx    w1, w19, #6, #2
    ldrb    w2, [x9, w1, uxtw]
    tst     w19, #0x20
    b.ne    3f
    bic     w25, w25, w2
    b       L_cpu_done
3:  orr     w25, w25, w2
    b       L_cpu_done
1:  mov     w0, w23                 // TYA
    b       L_a_nz
2:  bic     w25, w25, #0x40
    b       L_cpu_done

L_cc0_b0:
    cbz     w2, 1f                  // BRK
    cmp     w2, #1
    b.eq    2f                      // JSR
    cmp     w2, #4
    b.ge    4f
    mov     w0, w20                 // RTI (bit5=0), RTS (bit5=1)
    bl      cpu_read
    orr     w0, w24, #0x0100
    bl      cpu_read
    tst     w19, #0x20
    b.ne    3f
    bl      cpu_pop
    bic     w0, w0, #0x10
    orr     w25, w0, #0x20
3:  bl      cpu_pop
    mov     w26, w0
    bl      cpu_pop
    orr     w20, w26, w0, lsl #8
    tst     w19, #0x20
    b.eq    L_cpu_done
    mov     w0, w20
    bl      cpu_read
    add     w20, w20, #1
    and     w20, w20, #0xFFFF
    b       L_cpu_done
1:  bl      fetch_pc_byte
    mov     w0, #2
    bl      cpu_do_interrupt
    b       L_cpu_done
2:  bl      fetch_pc_byte
    mov     w26, w0
    orr     w0, w24, #0x0100
    bl      cpu_read
    lsr     w0, w20, #8
    bl      cpu_push
    and     w0, w20, #0xFF
    bl      cpu_push
    mov     w0, w20
    bl      cpu_read
    orr     w20, w26, w0, lsl #8
    b       L_cpu_done
4:  bl      fetch_pc_byte
    ubfx    w2, w19, #5, #3
    cmp     w2, #5
    b.eq    L_y_nz
    b.gt    L_cp_val
    b       L_cpu_done

// ---- cc == 01 ----
L_op_cc1:
    cmp     w19, #0x89
    b.ne    1f
    bl      fetch_pc_byte
    b       L_cpu_done
1:
    ubfx    w0, w19, #2, #3
    ubfx    w2, w19, #5, #3
    cmp     w2, #4
    cset    w1, eq
    mov     w2, #0
    bl      get_addr
    mov     w26, w0
    ubfx    w2, w19, #5, #3
    cmp     w2, #4
    b.eq    2f
    bl      cpu_read
    mov     w1, w0
    ubfx    w0, w19, #5, #3
    bl      do_alu
    b       L_cpu_done
2:
    mov     w3, w21
    b       L_st_wr

// ---- cc == 10 ----
L_op_cc2:
    ubfx    w1, w19, #2, #3
    ubfx    w2, w19, #5, #3
    cbz     w1, L_cc2_b0
    cmp     w1, #4
    b.eq    L_cc2_kil
    cmp     w1, #2
    b.eq    L_cc2_b2
    cmp     w1, #6
    b.eq    L_cc2_b6

    bl      get_addr_cc23
    cmp     w2, #4
    b.eq    L_cc2_stx
    cmp     w2, #5
    b.eq    L_cc2_ldx

    // RMW: ASL, ROL, LSR, ROR, DEC, INC
    mov     w0, w2
    mov     w1, w26
    bl      do_rmw_mem
    b       L_cpu_done
L_cc2_stx:
    mov     w3, w22
    ubfx    w1, w19, #2, #3
    cmp     w1, #7
    b.eq    L_st_glitch_wr
    b       L_st_wr
L_cc2_ldx:
    mov     w0, w26
    bl      cpu_read
    b       L_x_nz

L_cc2_b0:
    cmp     w2, #4
    b.lt    L_cc2_kil
    bl      fetch_pc_byte
    cmp     w19, #0xA2
    b.eq    L_x_nz
    b       L_cpu_done
L_cc2_kil:
    mov     w0, #1
    strb    w0, [x28, #OFF_CPU_HALTED]
    b       L_cpu_done
L_cc2_b2:
    mov     w0, w20
    bl      cpu_read
    ubfx    w2, w19, #5, #3
    cmp     w2, #4
    b.ge    1f
    mov     w0, w2
    mov     w1, w21
    bl      do_rmw
    mov     w21, w0
    b       L_cpu_done
1:
    b.eq    2f
    cmp     w2, #5
    b.eq    3f
    cmp     w2, #6
    b.ne    L_cpu_done
    sub     w0, w22, #1
    b       L_x_nz
2:  mov     w0, w22
    b       L_a_nz
3:  mov     w0, w21
    b       L_x_nz
L_cc2_b6:
    mov     w0, w20
    bl      cpu_read
    cmp     w19, #0x9A
    b.eq    1f
    cmp     w19, #0xBA
    b.ne    L_cpu_done
    mov     w0, w24
    b       L_x_nz
1:  mov     w24, w22
    b       L_cpu_done

// ---- cc == 11 ----
L_op_cc3:
    ubfx    w1, w19, #2, #3
    ubfx    w2, w19, #5, #3
    cmp     w1, #2
    b.eq    L_cc3_imm

    bl      get_addr_cc23
    cmp     w2, #4
    b.eq    L_cc3_sax
    cmp     w2, #5
    b.eq    L_cc3_lax
    // SLO..ISC: RMW then ALU!
    mov     w0, w2
    mov     w1, w26
    bl      do_rmw_mem
    mov     w1, w0
    ubfx    w0, w19, #5, #3
    bl      do_alu
    b       L_cpu_done
L_cc3_sax:
    and     w3, w21, w22
    ubfx    w1, w19, #2, #3
    cmp     w1, #6
    b.ne    1f
    mov     w24, w3
1:
    cmp     w1, #4
    ccmp    w1, #6, #4, ne
    b.ge    L_st_glitch_wr
    b       L_st_wr
L_cc3_lax:
    mov     w0, w26
    bl      cpu_read
L_lax_nz:
    mov     w21, w0
    b       L_x_nz

L_cc3_imm:
    bl      fetch_pc_byte
    mov     w26, w0
    ubfx    w2, w19, #5, #3
    cmp     w2, #2
    b.lt    1f
    b.eq    2f
    cmp     w2, #3
    b.eq    3f
    cmp     w2, #4
    b.eq    4f
    cmp     w2, #5
    b.eq    5f
    cmp     w2, #6
    b.eq    6f
    mov     w0, #7
    mov     w1, w26
    bl      do_alu
    b       L_cpu_done
1:  and     w21, w21, w26
    mov     w0, w21
    bl      set_nz
    bic     w25, w25, #1
    orr     w25, w25, w21, lsr #7
    b       L_cpu_done
2:  and     w1, w21, w26
    mov     w0, #2
    bl      do_rmw
    mov     w21, w0
    b       L_cpu_done
3:  and     w1, w21, w26
    and     w2, w25, #1
    lsr     w0, w1, #1
    orr     w21, w0, w2, lsl #7
    mov     w0, w21
    bl      set_nz
    bic     w25, w25, #0x40
    bic     w25, w25, #0x01
    ubfx    w1, w21, #6, #1
    orr     w25, w25, w1
    ubfx    w2, w21, #5, #1
    eor     w1, w1, w2
    orr     w25, w25, w1, lsl #6
    b       L_cpu_done
4:  mov     w0, #0xEE
    orr     w0, w21, w0
    and     w0, w0, w22
    and     w0, w0, w26
    b       L_a_nz
5:  mov     w0, w26
    b       L_lax_nz
6:  and     w0, w21, w22
    sub     w1, w0, w26
    bic     w25, w25, #1
    cmp     w1, #0
    cset    w2, ge
    orr     w25, w25, w2
    mov     w0, w1
L_x_nz:
    bl      set_nz
    mov     w22, w0
    b       L_cpu_done
L_y_nz:
    bl      set_nz
    mov     w23, w0
    b       L_cpu_done
L_a_nz:
    bl      set_nz
    mov     w21, w0
    b       L_cpu_done
L_st_glitch_wr:
    ubfx    w2, w26, #8, #8         // eff_hi
    tst     w26, #(1 << 16)         // crossed page?
    add     w4, w2, #1
    csel    w2, w2, w4, ne          // base_hi+1 (if crossed, eff_hi is already base_hi+1)
    and     w3, w3, w2
    b.eq    L_st_wr
    bfi     w26, w3, #8, #8         // on page cross, corrupted addr_hi = stored val
L_st_wr:
    mov     w0, w26
    mov     w1, w3
    bl      cpu_write

L_cpu_done:
L_cpu_exit:
    ldp     x29, x30, [sp], #32
    ret

// get_addr_cc23() -> w26=addr16, w2=aaa
get_addr_cc23:
    str     x30, [sp, #-16]!
    cmp     w2, #4
    ccmp    w2, #5, #4, ne
    cset    w3, eq
    cmp     w2, #5
    cset    w1, ne
    ubfx    w0, w19, #2, #3
    mov     w2, w3
    bl      get_addr
    mov     w26, w0
    ubfx    w2, w19, #5, #3
    ldr     x30, [sp], #16
    ret

// do_rmw_mem(w0=aaa, w1=addr16) -> w0=new8 (read, dummy write, RMW, write)
do_rmw_mem:
    stp     x19, x30, [sp, #-16]!
    stp     w0, w1, [sp, #-16]!
    mov     w0, w1
    bl      cpu_read
    mov     w19, w0
    ldr     w0, [sp, #4]
    mov     w1, w19
    bl      cpu_write
    ldr     w0, [sp]
    mov     w1, w19
    bl      do_rmw
    str     w0, [sp]
    mov     w1, w0
    ldr     w0, [sp, #4]
    bl      cpu_write
    ldr     w0, [sp], #16
    ldp     x19, x30, [sp], #16
    ret

// ============================================================================
// CPU Memory Map & Mappers 0, 1, 2, 3, 4
// ============================================================================
mem_read_raw: // (w0=addr16) -> w0=val8
    stp     x29, x30, [sp, #-16]!
    and     w0, w0, #0xFFFF
    cmp     w0, #0x2000
    b.lt    L_rd_ram
    cmp     w0, #0x4000
    b.lt    L_rd_ppu
    sub     w1, w0, #0x4000
    cmp     w1, #0x20
    b.lt    L_rd_io
    cmp     w0, #0x6000
    b.lt    L_rd_open
    cmp     w0, #0x8000
    b.lt    L_rd_prgram
    ubfx    w1, w0, #13, #2
    add     x9, x28, #OFF_PRG_SLOT
    ldr     x9, [x9, w1, uxtw #3]
    and     w2, w0, #0x1FFF
    ldrb    w0, [x9, w2, uxtw]
    b       L_rd_ret
L_rd_ram:
    and     w0, w0, #0x7FF
    ldrb    w0, [x28, w0, uxtw]
    b       L_rd_ret
L_rd_ppu:
    and     w0, w0, #7
    bl      ppu_reg_read
    b       L_rd_ret
L_rd_io:
    cmp     w1, #0x15
    b.eq    1f
    cmp     w1, #0x16
    b.eq    2f
    cmp     w1, #0x17
    b.eq    3f
L_rd_open:
    ldrb    w0, [x28, #OFF_OPEN_BUS]
    b       L_rd_ret
1:  bl      apu_read_4015
    b       L_rd_ret
2:  mov     w1, #0
    b       4f
3:  mov     w1, #1
4:
    ldrb    w2, [x28, #OFF_JOY_STROBE]
    cbz     w2, 5f
    add     x9, x28, #OFF_JOY_STATE
    ldrb    w0, [x9, w1, uxtw]
    and     w0, w0, #1
    orr     w0, w0, #0x40
    b       L_rd_ret
5:
    add     x9, x28, #OFF_JOY_SHIFT
    ldrb    w0, [x9, w1, uxtw]
    lsr     w2, w0, #1
    orr     w2, w2, #0x80
    strb    w2, [x9, w1, uxtw]
    and     w0, w0, #1
    orr     w0, w0, #0x40
    b       L_rd_ret
L_rd_prgram:
    ldrb    w1, [x28, #OFF_MAPPER]
    cmp     w1, #4
    b.ne    1f
    ldrb    w2, [x28, #OFF_MMC3_RAMPROT]
    tbz     w2, #7, L_rd_open
1:
    and     w0, w0, #0x1FFF
    add     x9, x28, #PAGE_PRGRAM, lsl #12
    ldrb    w0, [x9, w0, uxtw]
L_rd_ret:
    strb    w0, [x28, #OFF_OPEN_BUS]
    ldp     x29, x30, [sp], #16
    ret

mem_write_raw: // (w0=addr16, w1=val8)
    stp     x29, x30, [sp, #-16]!
    and     w0, w0, #0xFFFF
    and     w1, w1, #0xFF
    strb    w1, [x28, #OFF_OPEN_BUS]
    cmp     w0, #0x2000
    b.lt    L_wr_ram
    cmp     w0, #0x4000
    b.lt    L_wr_ppu
    sub     w2, w0, #0x4000
    cmp     w2, #0x20
    b.lt    L_wr_io
    cmp     w0, #0x6000
    b.lt    L_wr_ret
    cmp     w0, #0x8000
    b.lt    L_wr_prgram
    bl      mapper_write
    b       L_wr_ret
L_wr_ram:
    and     w0, w0, #0x7FF
    strb    w1, [x28, w0, uxtw]
    b       L_wr_ret
L_wr_ppu:
    and     w0, w0, #7
    bl      ppu_reg_write
    b       L_wr_ret
L_wr_io:
    cmp     w2, #0x14
    b.eq    L_wr_oamdma
    cmp     w2, #0x16
    b.eq    L_wr_joy
    bl      apu_write
    b       L_wr_ret
L_wr_joy:
    and     w1, w1, #1
    ldrb    w2, [x28, #OFF_JOY_STROBE]
    strb    w1, [x28, #OFF_JOY_STROBE]
    orr     w2, w2, w1
    cbz     w2, L_wr_ret
    ldrh    w2, [x28, #OFF_JOY_STATE]
    strh    w2, [x28, #OFF_JOY_SHIFT]
    b       L_wr_ret
L_wr_oamdma:
    lsl     w9, w1, #8
    mov     w10, #1
    strb    w10, [x28, #OFF_POLL_HOLD]
    sub     sp, sp, #16
    str     w9, [sp]
    bl      tick_cycle
    ldr     x0, [x28, #OFF_CYCLES]
    tbz     x0, #0, 1f
    bl      tick_cycle
1:
    str     wzr, [sp, #4]
2:
    ldr     w9, [sp]
    ldr     w10, [sp, #4]
    add     w0, w9, w10
    bl      cpu_read
    mov     w1, w0
    mov     w0, #0x2004
    bl      cpu_write
    ldr     w10, [sp, #4]
    add     w10, w10, #1
    str     w10, [sp, #4]
    cmp     w10, #256
    b.lt    2b
    add     sp, sp, #16
    strb    wzr, [x28, #OFF_POLL_HOLD]
    b       L_wr_ret
L_wr_prgram:
    ldrb    w2, [x28, #OFF_MAPPER]
    cmp     w2, #4
    b.ne    1f
    ldrb    w3, [x28, #OFF_MMC3_RAMPROT]
    and     w3, w3, #0xC0
    cmp     w3, #0x80
    b.ne    L_wr_ret
1:
    and     w0, w0, #0x1FFF
    add     x9, x28, #PAGE_PRGRAM, lsl #12
    strb    w1, [x9, w0, uxtw]
L_wr_ret:
    ldp     x29, x30, [sp], #16
    ret

// ============================================================================
// Mappers 0 (NROM), 1 (MMC1), 2 (UxROM), 3 (CNROM), 4 (MMC3)
// ============================================================================
set_prg_8k: // (w0=slot 0..3, w1=8k_bank)
    ldr     x2, [x28, #OFF_PRG_SIZE]
    lsr     x2, x2, #13
    udiv    x3, x1, x2
    msub    x1, x3, x2, x1
    ldr     x4, [x28, #OFF_PRG_BASE]
    add     x4, x4, x1, lsl #13
    add     x5, x28, #OFF_PRG_SLOT
    str     x4, [x5, w0, uxtw #3]
    ret

set_prg_16k: // (w0=slot 0 or 2, w1=16k_bank)
    stp     x0, x30, [sp, #-16]!
    lsl     w1, w1, #1
    str     w1, [sp, #4]
    bl      set_prg_8k
    ldr     w0, [sp]
    ldr     w1, [sp, #4]
    add     w0, w0, #1
    add     w1, w1, #1
    bl      set_prg_8k
    ldr     x30, [sp, #8]
    add     sp, sp, #16
    ret

set_chr_1k: // (w0=slot 0..7, w1=1k_bank)
    ldr     x2, [x28, #OFF_CHR_SIZE]
    lsr     x2, x2, #10
    udiv    x3, x1, x2
    msub    x1, x3, x2, x1
    ldr     x4, [x28, #OFF_CHR_BASE]
    add     x4, x4, x1, lsl #10
    add     x5, x28, #OFF_CHR_SLOT
    str     x4, [x5, w0, uxtw #3]
    ret

set_chr_4k: // (w0=slot 0 or 4, w1=4k_bank)
    stp     x0, x30, [sp, #-16]!
    lsl     w1, w1, #2
    str     w1, [sp, #4]
    mov     w2, #0
    str     w2, [sp, #-16]!
1:
    ldr     w0, [sp, #16]
    ldr     w1, [sp, #20]
    ldr     w2, [sp]
    add     w0, w0, w2
    add     w1, w1, w2
    bl      set_chr_1k
    ldr     w2, [sp]
    add     w2, w2, #1
    str     w2, [sp]
    cmp     w2, #4
    b.lt    1b
    add     sp, sp, #16
    ldr     x30, [sp, #8]
    add     sp, sp, #16
    ret

set_chr_8k: // (w0=8k_bank)
    stp     x0, x30, [sp, #-16]!
    lsl     w1, w0, #1
    mov     w0, #0
    bl      set_chr_4k
    ldr     w1, [sp]
    lsl     w1, w1, #1
    add     w1, w1, #1
    mov     w0, #4
    bl      set_chr_4k
    ldr     x30, [sp, #8]
    add     sp, sp, #16
    ret

mapper_init:
    str     x30, [sp, #-16]!
    mov     w0, #0
    mov     w1, #0
    bl      set_prg_16k
    ldrb    w0, [x28, #OFF_MAPPER]
    cmp     w0, #7
    b.ne    4f
    str     wzr, [x28, #OFF_NT_MAP]  // AxROM powers on 1-screen A
4:
    cmp     w0, #66
    b.eq    5f
    cmp     w0, #34
    ccmp    w0, #7, #4, ne
    ccmp    w0, #11, #4, ne
    b.ne    6f
5:  mov     w1, #1
    b       0f
6:
    ldr     x1, [x28, #OFF_PRG_SIZE]
    lsr     x1, x1, #14
    sub     w1, w1, #1              // last 16K bank
0:
    mov     w0, #2
    bl      set_prg_16k
    mov     w0, #0
    bl      set_chr_8k

    ldrb    w0, [x28, #OFF_MAPPER]
    cmp     w0, #1
    b.eq    1f
    cmp     w0, #4
    b.eq    2f
    b       3f
1:  mov     w0, #0x10
    strb    w0, [x28, #OFF_MMC1_SR]
    mov     w0, #0x0C
    strb    w0, [x28, #OFF_MMC1_CTRL]
    mvn     x0, xzr
    str     x0, [x28, #OFF_MMC1_CYC]
    bl      mmc1_apply
    b       3f
2:  mov     w0, #0x80
    strb    w0, [x28, #OFF_MMC3_RAMPROT]
    bl      mmc3_apply
3:
    ldr     x30, [sp], #16
    ret

mapper_write: // (w0=addr16, w1=val8)
    str     x30, [sp, #-16]!
    ldrb    w2, [x28, #OFF_MAPPER]
    cmp     w2, #1
    b.eq    L_mw_mmc1
    cmp     w2, #2
    b.eq    L_mw_uxrom
    cmp     w2, #3
    b.eq    L_mw_cnrom
    cmp     w2, #4
    b.eq    L_mw_mmc3
    cmp     w2, #7
    b.eq    L_mw_axrom
    cmp     w2, #11
    b.eq    L_mw_colordreams
    cmp     w2, #34
    b.eq    L_mw_bnrom
    cmp     w2, #66
    b.eq    L_mw_gxrom
    cmp     w2, #71
    b.eq    L_mw_camerica
L_mw_ret:
    ldr     x30, [sp], #16
    ret

L_mw_axrom: // Mapper 7 (AxROM): bits 0..2=32K PRG, bit 4=1-screen NT
    ubfx    w0, w1, #4, #1
    adr     x9, L_mmc1_mir
    ldr     w2, [x9, w0, uxtw #2]
    str     w2, [x28, #OFF_NT_MAP]
    and     w1, w1, #7
    b       L_set_prg_32k

L_mw_colordreams: // Mapper 11: bits 0..1=32K PRG, bits 4..7=8K CHR
    str     w1, [sp, #-16]!
    ubfx    w0, w1, #4, #4
    bl      set_chr_8k
    ldr     w1, [sp], #16
    and     w1, w1, #3
    b       L_set_prg_32k

L_mw_camerica: // Mapper 71: $9xxx bit4=1scr mir, $C000-$FFFF=16K PRG
    lsr     w2, w0, #12
    cmp     w2, #0xC
    b.ge    L_mw_uxrom
    cmp     w2, #9
    b.ne    L_mw_ret
    ubfx    w0, w1, #4, #1
    adr     x9, L_mmc1_mir
    ldr     w2, [x9, w0, uxtw #2]
    str     w2, [x28, #OFF_NT_MAP]
    b       L_mw_ret

L_mw_bnrom: // Mapper 34 (BNROM): bits 0..3=32K PRG
    and     w1, w1, #15
    b       L_set_prg_32k

L_mw_gxrom: // Mapper 66 (GxROM/MHROM): bits 4..5=32K PRG, bits 0..1=8K CHR, w/ bus conflict
    str     w1, [sp, #-16]!
    bl      mem_read_raw
    ldr     w1, [sp], #16
    and     w1, w1, w0
    str     w1, [sp, #-16]!
    and     w0, w1, #3
    bl      set_chr_8k
    ldr     w1, [sp], #16
    ubfx    w1, w1, #4, #2
L_set_prg_32k:
    lsl     w1, w1, #1
    str     w1, [sp, #-16]!
    mov     w0, #0
    bl      set_prg_16k
    ldr     w1, [sp], #16
    add     w1, w1, #1
    mov     w0, #2
    bl      set_prg_16k
    b       L_mw_ret

L_mw_uxrom:
    mov     w0, #0
    bl      set_prg_16k
    b       L_mw_ret

L_mw_cnrom:
    mov     w0, w1
    bl      set_chr_8k
    b       L_mw_ret

L_mw_mmc1:
    ldr     x2, [x28, #OFF_CYCLES]
    ldr     x3, [x28, #OFF_MMC1_CYC]
    str     x2, [x28, #OFF_MMC1_CYC]
    sub     x2, x2, x3
    cmp     x2, #2
    b.lt    L_mw_ret                // ignore consecutive cycle writes
    tst     w1, #0x80
    b.eq    1f
    mov     w2, #0x10
    strb    w2, [x28, #OFF_MMC1_SR]
    ldrb    w2, [x28, #OFF_MMC1_CTRL]
    orr     w2, w2, #0x0C
    strb    w2, [x28, #OFF_MMC1_CTRL]
    bl      mmc1_apply
    b       L_mw_ret
1:
    ldrb    w2, [x28, #OFF_MMC1_SR]
    and     w3, w2, #1              // complete flag
    lsr     w2, w2, #1
    and     w1, w1, #1
    orr     w2, w2, w1, lsl #4
    cbz     w3, 2f
    ubfx    w0, w0, #13, #2
    add     x9, x28, #OFF_MMC1_CTRL
    strb    w2, [x9, w0, uxtw]
    mov     w2, #0x10
    strb    w2, [x28, #OFF_MMC1_SR]
    bl      mmc1_apply
    b       L_mw_ret
2:
    strb    w2, [x28, #OFF_MMC1_SR]
    b       L_mw_ret

mmc1_apply:
    stp     x19, x30, [sp, #-16]!
    ldrb    w19, [x28, #OFF_MMC1_CTRL]
    and     w1, w19, #3             // mirroring
    adr     x9, L_mmc1_mir
    ldr     w2, [x9, w1, uxtw #2]
    ldrb    w3, [x28, #OFF_FOUR_SCR]
    cbnz    w3, 1f
    str     w2, [x28, #OFF_NT_MAP]
1:
    // CHR mode (ctrl >> 4) & 1
    tst     w19, #0x10
    b.ne    2f
    ldrb    w1, [x28, #OFF_MMC1_CHR0]
    lsr     w0, w1, #1
    bl      set_chr_8k
    b       3f
2:
    mov     w0, #0
    ldrb    w1, [x28, #OFF_MMC1_CHR0]
    bl      set_chr_4k
    mov     w0, #4
    ldrb    w1, [x28, #OFF_MMC1_CHR1]
    bl      set_chr_4k
3:
    // PRG mode (ctrl >> 2) & 3 (plus SUROM bit 4 of CHR0 if PRG > 256K)
    ldrb    w2, [x28, #OFF_MMC1_PRG]
    and     w2, w2, #0x0F
    ldr     x3, [x28, #OFF_PRG_SIZE]
    cmp     x3, #(256 * 1024)
    b.le    4f
    ldrb    w4, [x28, #OFF_MMC1_CHR0]
    and     w4, w4, #0x10
    orr     w2, w2, w4
4:
    ubfx    w0, w19, #2, #2
    cmp     w0, #2
    b.lt    5f                      // 0,1: 32K
    b.eq    6f                      // 2: fix first, switch $C000
    // 3: switch $8000, fix last
    mov     w1, w2
    lsr     x3, x3, #14
    sub     w3, w3, #1
    and     w3, w3, #0x0F
    and     w2, w2, #0x10           // SUROM 256K bank
    orr     w19, w3, w2
    b       7f
5:  bic     w1, w2, #1
    add     w19, w1, #1
    b       7f
6:  and     w1, w2, #0x10
    mov     w19, w2
7:
    mov     w0, #0
    bl      set_prg_16k
    mov     w0, #2
    mov     w1, w19
    bl      set_prg_16k
    ldp     x19, x30, [sp], #16
    ret

L_mw_mmc3:
    ubfx    w2, w0, #13, #2
    lsl     w2, w2, #1
    and     w3, w0, #1
    orr     w2, w2, w3
    cbz     w2, 1f
    cmp     w2, #1
    b.eq    2f
    cmp     w2, #2
    b.eq    3f
    cmp     w2, #3
    b.eq    4f
    cmp     w2, #4
    b.eq    5f
    cmp     w2, #5
    b.eq    6f
    cmp     w2, #6
    b.eq    7f
    // $E001: IRQ enable
    mov     w0, #1
    strb    w0, [x28, #OFF_MMC3_IRQEN]
    b       L_mw_ret
1:  strb    w1, [x28, #OFF_MMC3_SEL]
    bl      mmc3_apply
    b       L_mw_ret
2:  ldrb    w0, [x28, #OFF_MMC3_SEL]
    and     w0, w0, #7
    add     x9, x28, #OFF_MMC3_REGS
    strb    w1, [x9, w0, uxtw]
    bl      mmc3_apply
    b       L_mw_ret
3:  ldrb    w0, [x28, #OFF_FOUR_SCR]
    cbnz    w0, L_mw_ret
    tst     w1, #1
    ldr     w2, L_nt_horiz
    ldr     w3, L_nt_vert
    csel    w2, w2, w3, ne
    str     w2, [x28, #OFF_NT_MAP]
    b       L_mw_ret
4:  strb    w1, [x28, #OFF_MMC3_RAMPROT]
    b       L_mw_ret
5:  strb    w1, [x28, #OFF_MMC3_LATCH]
    b       L_mw_ret
6:  strb    wzr, [x28, #OFF_MMC3_CNT]
    mov     w0, #1
    strb    w0, [x28, #OFF_MMC3_RELOAD]
    b       L_mw_ret
7:  strb    wzr, [x28, #OFF_MMC3_IRQEN]
    strb    wzr, [x28, #OFF_MMC3_IRQPEND]
    b       L_mw_ret

mmc3_apply:
    str     x30, [sp, #-16]!
    ldr     x4, [x28, #OFF_PRG_SIZE]
    lsr     x4, x4, #13             // num 8K banks
    sub     w4, w4, #1              // last
    sub     w5, w4, #1              // second-to-last
    add     x9, x28, #OFF_MMC3_REGS
    ldrb    w6, [x9, #6]
    and     w6, w6, #0x3F
    ldrb    w7, [x9, #7]
    and     w7, w7, #0x3F
    ldrb    w0, [x28, #OFF_MMC3_SEL]
    tst     w0, #0x40
    b.ne    1f
    // PRG mode 0: [R6, R7, -2, -1]
    stp     w4, w5, [sp, #-16]!
    stp     w6, w7, [sp, #-16]!
    mov     w0, #0
    mov     w1, w6
    bl      set_prg_8k
    ldr     w1, [sp, #4]
    mov     w0, #1
    bl      set_prg_8k
    ldr     w1, [sp, #20]
    mov     w0, #2
    bl      set_prg_8k
    b       2f
1:  // PRG mode 1: [-2, R7, R6, -1]
    stp     w4, w5, [sp, #-16]!
    stp     w6, w7, [sp, #-16]!
    mov     w0, #0
    mov     w1, w5
    bl      set_prg_8k
    ldr     w1, [sp, #4]
    mov     w0, #1
    bl      set_prg_8k
    ldr     w1, [sp]
    mov     w0, #2
    bl      set_prg_8k
2:
    ldr     w1, [sp, #16]
    add     sp, sp, #32
    mov     w0, #3
    bl      set_prg_8k

    // CHR slots: [R0&~1, R0|1, R1&~1, R1|1, R2, R3, R4, R5] ^ (A12_inv ? 4 : 0)
    sub     sp, sp, #16
    str     wzr, [sp]
3:
    ldr     w2, [sp]
    add     x9, x28, #OFF_MMC3_REGS
    cmp     w2, #2
    b.lt    4f
    cmp     w2, #4
    b.lt    5f
    ldrb    w1, [x9, w2, uxtw]
    b       6f
4:  ldrb    w1, [x9, #0]
    bic     w1, w1, #1
    orr     w1, w1, w2
    b       6f
5:  ldrb    w1, [x9, #1]
    bic     w1, w1, #1
    and     w3, w2, #1
    orr     w1, w1, w3
6:
    ldrb    w0, [x28, #OFF_MMC3_SEL]
    tst     w0, #0x80
    eor     w3, w2, #4
    csel    w0, w3, w2, ne
    bl      set_chr_1k
    ldr     w2, [sp]
    add     w2, w2, #1
    str     w2, [sp]
    cmp     w2, #8
    b.lt    3b
    add     sp, sp, #16
    ldr     x30, [sp], #16
    ret

mmc3_a12_check: // (w0 = ppu_addr14)
    ldrb    w1, [x28, #OFF_MAPPER]
    cmp     w1, #4
    b.ne    4f
    ubfx    w0, w0, #12, #1         // current A12
    ldrb    w1, [x28, #OFF_MMC3_A12PREV]
    strb    w0, [x28, #OFF_MMC3_A12PREV]
    cbz     w0, 4f                  // A12==0: tick_cycle counts M2 low cycles
    ldrh    w2, [x28, #OFF_MMC3_A12LOW]
    strh    wzr, [x28, #OFF_MMC3_A12LOW]
    cbnz    w1, 4f
    cmp     w2, #3                  // rising edge requires >= 3 CPU cycles low
    b.lt    4f
    // Clock scanline counter
    ldrb    w3, [x28, #OFF_MMC3_CNT]
    ldrb    w4, [x28, #OFF_MMC3_RELOAD]
    cbz     w3, 2f
    cbnz    w4, 2f
    sub     w3, w3, #1
    b       3f
2:
    ldrb    w3, [x28, #OFF_MMC3_LATCH]
    strb    wzr, [x28, #OFF_MMC3_RELOAD]
3:
    strb    w3, [x28, #OFF_MMC3_CNT]
    cbnz    w3, 4f
    ldrb    w4, [x28, #OFF_MMC3_IRQEN]
    cbz     w4, 4f
    mov     w4, #1
    strb    w4, [x28, #OFF_MMC3_IRQPEND]
4:
    ret

// ============================================================================
// 2C02 PPU Core (Dot-exact Loopy scrolling, sprites, Sprite 0 hit, NMI)
// ============================================================================
pal_mirror: // (w0=idx5) -> w0=mirrored idx5
    and     w0, w0, #0x1F
    mov     w2, #0x13
    and     w1, w0, w2
    cmp     w1, #0x10
    bic     w2, w0, #0x10
    csel    w0, w2, w0, eq
    ret

ppu_update_nmi:
    ldrb    w0, [x28, #OFF_PPU_CTRL]
    ldrb    w1, [x28, #OFF_PPU_STATUS]
    and     w0, w0, w1
    ubfx    w0, w0, #7, #1          // nmi_now = ctrl.7 && status.7
    ldrb    w2, [x28, #OFF_NMI_PREV]
    strb    w0, [x28, #OFF_NMI_PREV]
    cbz     w0, 1f
    cbnz    w2, 2f
    mov     w3, #1
    strb    w3, [x28, #OFF_NMI_PEND]
    ret
1:
    strb    wzr, [x28, #OFF_NMI_PEND]
2:
    ret

ppu_chr_read: // (w0=addr14) -> w0=byte
    stp     x0, x30, [sp, #-16]!
    and     w0, w0, #0x1FFF
    str     w0, [sp]
    bl      mmc3_a12_check
    ldr     w0, [sp]
    ldr     x30, [sp, #8]
    add     sp, sp, #16
    ubfx    w1, w0, #10, #3
    add     x9, x28, #OFF_CHR_SLOT
    ldr     x9, [x9, w1, uxtw #3]
    and     w2, w0, #0x3FF
    ldrb    w0, [x9, w2, uxtw]
    ret

ppu_vram_read: // (w0=addr14) -> w0=byte
    and     w0, w0, #0x3FFF
    cmp     w0, #0x2000
    b.lt    ppu_chr_read
    mov     w1, #0x3F00
    cmp     w0, w1
    b.ge    1f
    stp     x0, x30, [sp, #-16]!
    bl      mmc3_a12_check
    ldr     w0, [sp]
    ldr     x30, [sp, #8]
    add     sp, sp, #16
    ubfx    w1, w0, #10, #2
    add     x9, x28, #OFF_NT_MAP
    ldrb    w1, [x9, w1, uxtw]
    and     w2, w0, #0x3FF
    orr     w2, w2, w1, lsl #10
    add     x9, x28, #PAGE_CIRAM, lsl #12
    ldrb    w0, [x9, w2, uxtw]
    ret
1:
    str     x30, [sp, #-16]!
    bl      pal_mirror
    add     x9, x28, #OFF_PAL_RAM
    ldrb    w0, [x9, w0, uxtw]
    ldr     x30, [sp], #16
    ret

ppu_vram_write: // (w0=addr14, w1=val8)
    and     w0, w0, #0x3FFF
    mov     w2, #0x3F00
    cmp     w0, w2
    b.ge    L_pvw_pal
    stp     x0, x1, [sp, #-16]!
    str     x30, [sp, #-16]!
    bl      mmc3_a12_check
    ldr     x30, [sp], #16
    ldp     x0, x1, [sp], #16
    cmp     w0, #0x2000
    b.lt    L_pvw_chr
    ubfx    w2, w0, #10, #2
    add     x9, x28, #OFF_NT_MAP
    ldrb    w2, [x9, w2, uxtw]
    and     w3, w0, #0x3FF
    orr     w3, w3, w2, lsl #10
    add     x9, x28, #PAGE_CIRAM, lsl #12
    strb    w1, [x9, w3, uxtw]
    ret
L_pvw_chr:
    ldrb    w2, [x28, #OFF_CHR_IS_RAM]
    cbz     w2, 1f
    ubfx    w2, w0, #10, #3
    add     x9, x28, #OFF_CHR_SLOT
    ldr     x9, [x9, w2, uxtw #3]
    and     w3, w0, #0x3FF
    strb    w1, [x9, w3, uxtw]
1:
    ret
L_pvw_pal:
    stp     x1, x30, [sp, #-16]!
    bl      pal_mirror
    ldr     w1, [sp]
    and     w1, w1, #0x3F
    add     x9, x28, #OFF_PAL_RAM
    strb    w1, [x9, w0, uxtw]
    ldr     x30, [sp, #8]
    add     sp, sp, #16
    ret

ppu_reg_read: // (w0=reg0..7) -> w0=byte
    stp     x29, x30, [sp, #-16]!
    cmp     w0, #2
    b.eq    L_pr_status
    cmp     w0, #4
    b.eq    L_pr_oamdata
    cmp     w0, #7
    b.eq    L_pr_ppudata
    ldrb    w0, [x28, #OFF_PPU_OPENBUS]
    b       L_pr_ret
L_pr_status:
    ldrb    w1, [x28, #OFF_PPU_STATUS]
    ldrb    w2, [x28, #OFF_PPU_OPENBUS]
    and     w1, w1, #0xE0
    and     w2, w2, #0x1F
    orr     w0, w1, w2
    ldrb    w1, [x28, #OFF_PPU_STATUS]
    bic     w1, w1, #0x80
    strb    w1, [x28, #OFF_PPU_STATUS]
    strb    wzr, [x28, #OFF_PPU_W]
    str     w0, [sp, #-16]!
    bl      ppu_update_nmi
    // Race condition check at scanline 241 (OFF_DOT==1 -> before dot 1; 2..3 -> just after dot 1..2)
    ldrh    w1, [x28, #OFF_SCANLINE]
    cmp     w1, #241
    b.ne    2f
    ldrh    w2, [x28, #OFF_DOT]
    cmp     w2, #1
    b.ne    1f
    mov     w3, #1
    strb    w3, [x28, #OFF_NMI_SUPPRESS]
    b       2f
1:
    cmp     w2, #2
    b.lt    2f
    cmp     w2, #3
    b.gt    2f
    strb    wzr, [x28, #OFF_NMI_PEND]
2:
    ldr     w0, [sp], #16
    strb    w0, [x28, #OFF_PPU_OPENBUS]
    mov     w8, #0xE0
    bl      ppu_ob_refresh
    b       L_pr_ret
L_pr_oamdata:
    ldrb    w1, [x28, #OFF_OAM_ADDR]
    add     x9, x28, #PAGE_OAM, lsl #12
    ldrb    w0, [x9, w1, uxtw]
    and     w2, w1, #3
    cmp     w2, #2
    b.ne    1f
    bic     w0, w0, #0x1C
1:
    strb    w0, [x28, #OFF_PPU_OPENBUS]
    mov     w8, #0xFF
    bl      ppu_ob_refresh
    b       L_pr_ret
L_pr_ppudata:
    ldrh    w0, [x28, #OFF_PPU_V]
    and     w1, w0, #0x3FFF
    str     w1, [sp, #-16]!
    mov     w2, #0x3F00
    cmp     w1, w2
    b.lt    1f
    // Palette read: immediate return, update buffer from underlying $2Fxx
    mov     w0, w1
    bl      ppu_vram_read
    ldrb    w2, [x28, #OFF_PPU_MASK]
    tst     w2, #1
    and     w3, w0, #0x30
    csel    w0, w3, w0, ne
    ldrb    w2, [x28, #OFF_PPU_OPENBUS]
    and     w2, w2, #0xC0
    orr     w0, w0, w2
    str     w0, [sp, #4]
    ldr     w0, [sp]
    bic     w0, w0, #0x1000
    bl      ppu_vram_read
    strb    w0, [x28, #OFF_PPU_BUF]
    ldr     w0, [sp, #4]
    mov     w8, #0x3F
    b       2f
1:
    ldrb    w2, [x28, #OFF_PPU_BUF]
    str     w2, [sp, #4]
    mov     w0, w1
    bl      ppu_vram_read
    strb    w0, [x28, #OFF_PPU_BUF]
    ldr     w0, [sp, #4]
    mov     w8, #0xFF
2:
    add     sp, sp, #16
    strb    w0, [x28, #OFF_PPU_OPENBUS]
    bl      ppu_ob_refresh
    str     w0, [sp, #-16]!
    bl      ppu_inc_v_2007
    ldr     w0, [sp], #16
L_pr_ret:
    ldp     x29, x30, [sp], #16
    ret

ppu_ob_refresh: // w8 = mask (0xE0/0x3F/0xFF); preserves w0..w7
    mov     w9, #45
    tst     w8, #0x80
    b.eq    1f
    strb    w9, [x28, #(OFF_PPU_DECAY + 0)]
1:
    tst     w8, #0x20
    b.eq    2f
    strb    w9, [x28, #(OFF_PPU_DECAY + 1)]
2:
    tst     w8, #0x01
    b.eq    3f
    strb    w9, [x28, #(OFF_PPU_DECAY + 2)]
3:
    ret

ppu_inc_v_2007:
    ldrh    w1, [x28, #OFF_PPU_V]
    ldrb    w2, [x28, #OFF_PPU_CTRL]
    tst     w2, #4
    mov     w3, #32
    mov     w4, #1
    csel    w3, w3, w4, ne
    add     w1, w1, w3
    and     w1, w1, #0x7FFF
    strh    w1, [x28, #OFF_PPU_V]
    mov     w0, w1
    b       mmc3_a12_check

ppu_reg_write: // (w0=reg0..7, w1=val8)
    stp     x29, x30, [sp, #-16]!
    strb    w1, [x28, #OFF_PPU_OPENBUS]
    mov     w8, #0xFF
    bl      ppu_ob_refresh
    cbz     w0, L_pw_ctrl
    cmp     w0, #1
    b.eq    L_pw_mask
    cmp     w0, #3
    b.eq    L_pw_oamaddr
    cmp     w0, #4
    b.eq    L_pw_oamdata
    cmp     w0, #5
    b.eq    L_pw_scroll
    cmp     w0, #6
    b.eq    L_pw_addr
    cmp     w0, #7
    b.eq    L_pw_data
    b       L_pw_ret
L_pw_ctrl:
    strb    w1, [x28, #OFF_PPU_CTRL]
    ldrh    w2, [x28, #OFF_PPU_T]
    bic     w2, w2, #0x0C00
    and     w3, w1, #3
    orr     w2, w2, w3, lsl #10
    strh    w2, [x28, #OFF_PPU_T]
    ldrh    w2, [x28, #OFF_SCANLINE]
    cmp     w2, #261
    b.ne    1f
    ldrh    w2, [x28, #OFF_DOT]
    cmp     w2, #1
    b.eq    L_pw_ret
1:
    bl      ppu_update_nmi
    b       L_pw_ret
L_pw_mask:
    strb    w1, [x28, #OFF_PPU_MASK]
    b       L_pw_ret
L_pw_oamaddr:
    strb    w1, [x28, #OFF_OAM_ADDR]
    b       L_pw_ret
L_pw_oamdata:
    ldrb    w2, [x28, #OFF_OAM_ADDR]
    and     w3, w2, #3
    cmp     w3, #2
    b.ne    1f
    bic     w1, w1, #0x1C
1:
    add     x9, x28, #PAGE_OAM, lsl #12
    strb    w1, [x9, w2, uxtw]
    add     w2, w2, #1
    and     w2, w2, #0xFF
    strb    w2, [x28, #OFF_OAM_ADDR]
    b       L_pw_ret
L_pw_data:
    ldrh    w0, [x28, #OFF_PPU_V]
    bl      ppu_vram_write
    bl      ppu_inc_v_2007
    b       L_pw_ret
L_pw_scroll:
    ldrb    w2, [x28, #OFF_PPU_W]
    ldrh    w3, [x28, #OFF_PPU_T]
    cbnz    w2, 1f
    bic     w3, w3, #0x001F
    orr     w3, w3, w1, lsr #3
    strh    w3, [x28, #OFF_PPU_T]
    and     w4, w1, #7
    strb    w4, [x28, #OFF_PPU_X]
    b       L_pw_tog
1:
    mov     w4, #0x73E0
    bic     w3, w3, w4
    and     w4, w1, #7
    orr     w3, w3, w4, lsl #12
    and     w4, w1, #0xF8
    orr     w3, w3, w4, lsl #2
    strh    w3, [x28, #OFF_PPU_T]
    b       L_pw_tog
L_pw_addr:
    ldrb    w2, [x28, #OFF_PPU_W]
    cbnz    w2, 1f
    and     w4, w1, #0x3F
    strb    w4, [x28, #OFF_PPU_T + 1]
    b       L_pw_tog
1:
    strb    w1, [x28, #OFF_PPU_T]
    ldrh    w0, [x28, #OFF_PPU_T]
    strh    w0, [x28, #OFF_PPU_V]
    bl      mmc3_a12_check
L_pw_tog:
    ldrb    w2, [x28, #OFF_PPU_W]
    eor     w2, w2, #1
    strb    w2, [x28, #OFF_PPU_W]
L_pw_ret:
    ldp     x29, x30, [sp], #16
    ret

ppu_inc_x:
    ldrh    w0, [x28, #OFF_PPU_V]
    and     w1, w0, #0x1F
    cmp     w1, #31
    b.eq    1f
    add     w0, w0, #1
    strh    w0, [x28, #OFF_PPU_V]
    ret
1:
    bic     w0, w0, #0x1F
    eor     w0, w0, #0x0400
    strh    w0, [x28, #OFF_PPU_V]
    ret

ppu_inc_y:
    ldrh    w0, [x28, #OFF_PPU_V]
    and     w1, w0, #0x7000
    cmp     w1, #0x7000
    b.eq    1f
    add     w0, w0, #0x1000
    strh    w0, [x28, #OFF_PPU_V]
    ret
1:
    bic     w0, w0, #0x7000
    ubfx    w1, w0, #5, #5          // coarse Y
    cmp     w1, #29
    b.eq    2f
    cmp     w1, #31
    b.eq    3f
    add     w1, w1, #1
    b       4f
2:
    mov     w1, #0
    eor     w0, w0, #0x0800
    b       4f
3:
    mov     w1, #0
4:
    bic     w0, w0, #0x03E0
    orr     w0, w0, w1, lsl #5
    strh    w0, [x28, #OFF_PPU_V]
    ret

// Evaluate sprites on scanline (0..239) for next scanline (scanline + 1)
ppu_eval_sprites:
    add     x9, x28, #PAGE_OAM, lsl #12
    add     x10, x28, #OFF_SEC_OAM
    ldrh    w0, [x28, #OFF_SCANLINE] // target row diff = scanline - oam_y
    ldrb    w1, [x28, #OFF_PPU_CTRL]
    tst     w1, #0x20
    mov     w2, #16
    mov     w3, #8
    csel    w2, w2, w3, ne          // height = 8 or 16
    mov     w3, #0                  // n = 0..63
    mov     w4, #0                  // count = 0..8
    mov     w14, #65                // current dot in sprite eval (65..256)
    strb    wzr, [x28, #OFF_SPR0_NPRES]
    strh    wzr, [x28, #OFF_OVF_DOT]
L_eval_loop:
    cmp     w4, #8
    b.ge    L_eval_overflow
    lsl     w5, w3, #2              // n*4
    ldrb    w6, [x9, w5, uxtw]      // oam_y
    sub     w7, w0, w6              // diff = scanline - oam_y
    cmp     w7, #0
    b.lt    1f
    cmp     w7, w2
    b.ge    1f
    // In range! (+8 dots total incl. +2 at 1:)
    cbnz    w3, 2f
    mov     w11, #1
    strb    w11, [x28, #OFF_SPR0_NPRES]
2:
    lsl     w11, w4, #2
    ldr     w12, [x9, w5, uxtw]     // copy 4 bytes (Y, tile, attr, X)
    str     w12, [x10, w11, uxtw]
    add     w4, w4, #1
    add     w14, w14, #6
1:
    add     w14, w14, #2
    add     w3, w3, #1
    cmp     w3, #64
    b.lt    L_eval_loop
    b       L_eval_done

L_eval_overflow:
    // Hardware diagonal OAM overflow bug: increment n AND m when out of range
    mov     w5, #0                  // m = 0..3
3:
    lsl     w6, w3, #2
    add     w6, w6, w5
    ldrb    w6, [x9, w6, uxtw]
    sub     w7, w0, w6
    cmp     w7, #0
    b.lt    4f
    cmp     w7, w2
    b.ge    4f
    add     w14, w14, #1            // dot on which $2002.5 asserts
    strh    w14, [x28, #OFF_OVF_DOT]
    b       L_eval_done
4:
    add     w14, w14, #2
    add     w3, w3, #1
    add     w5, w5, #1
    and     w5, w5, #3
    cmp     w3, #64
    b.lt    3b
L_eval_done:
    strb    w4, [x28, #OFF_SPR_NCNT]
    ret

// Fetch pattern bytes for sprite slot i (w0 = 0..7) during dots 257..320
ppu_fetch_sprite: // (w0=slot 0..7)
    stp     x0, x30, [sp, #-16]!
    ldrb    w1, [x28, #OFF_SPR_NCNT]
    cmp     w0, w1
    b.ge    L_pfs_dummy
    add     x9, x28, #OFF_SEC_OAM
    lsl     w1, w0, #2
    ldr     w2, [x9, w1, uxtw]      // w2 = [X<<24 | attr<<16 | tile<<8 | y]
    and     w3, w2, #0xFF           // y
    ubfx    w4, w2, #8, #8          // tile
    ubfx    w5, w2, #16, #8         // attr
    ubfx    w6, w2, #24, #8         // x
    add     x10, x28, #OFF_SPR_ATTR
    strb    w5, [x10, w0, uxtw]
    add     x10, x28, #OFF_SPR_X
    strb    w6, [x10, w0, uxtw]

    ldrh    w7, [x28, #OFF_SCANLINE]
    sub     w7, w7, w3              // row = scanline - oam_y
    ldrb    w8, [x28, #OFF_PPU_CTRL]
    tst     w8, #0x20
    b.ne    L_pfs_8x16
    // 8x8 sprite
    tst     w5, #0x80               // V-flip
    eor     w9, w7, #7
    csel    w7, w9, w7, ne
    ubfx    w8, w8, #3, #1          // $0000 or $1000
    lsl     w8, w8, #12
    orr     w8, w8, w4, lsl #4
    orr     w8, w8, w7
    b       L_pfs_read
L_pfs_8x16:
    tst     w5, #0x80
    eor     w9, w7, #15
    csel    w7, w9, w7, ne
    and     w8, w4, #1
    lsl     w8, w8, #12             // bit 0 selects pattern table
    bic     w4, w4, #1
    cmp     w7, #8
    add     w9, w4, #1
    csel    w4, w9, w4, ge
    and     w7, w7, #7
    orr     w8, w8, w4, lsl #4
    orr     w8, w8, w7
L_pfs_read:
    str     w8, [sp, #4]
    mov     w0, w8
    bl      ppu_chr_read
    ldr     w1, [sp]
    add     x9, x28, #OFF_SPR_LO
    strb    w0, [x9, w1, uxtw]
    ldr     w0, [sp, #4]
    add     w0, w0, #8
    bl      ppu_chr_read
    ldr     w1, [sp]
    add     x9, x28, #OFF_SPR_HI
    strb    w0, [x9, w1, uxtw]
    b       L_pfs_ret
L_pfs_dummy:
    // Dummy tile $FF fetch so MMC3 A12 still triggers cleanly on empty scanlines
    ldrb    w8, [x28, #OFF_PPU_CTRL]
    tst     w8, #0x20
    b.ne    1f
    ubfx    w8, w8, #3, #1
    lsl     w8, w8, #12
    orr     w0, w8, #0x0FF0
    b       2f
1:
    mov     w0, #0x1FF0
2:
    str     w0, [sp, #4]
    bl      ppu_chr_read
    ldr     w0, [sp, #4]
    add     w0, w0, #8
    bl      ppu_chr_read
L_pfs_ret:
    ldr     x30, [sp, #8]
    add     sp, sp, #16
    ret

// ppu_dot_step: Advance PPU by 1 dot
ppu_dot_step:
    stp     x19, x30, [sp, #-16]!
    ldrh    w10, [x28, #OFF_SCANLINE]   // w10 = scanline (0..261)
    ldrh    w11, [x28, #OFF_DOT]        // w11 = dot (0..340)
    orr     w19, w11, w10, lsl #16      // w19 = (scanline << 16) | dot
    ldrb    w12, [x28, #OFF_PPU_MASK]
    tst     w12, #0x18
    cset    w13, ne                     // w13 = rend_enabled

    // Pre-render dot 1: clear VBL, Spr0Hit, Overflow
    cmp     w10, #261
    ccmp    w11, #1, #0, eq
    b.ne    1f
    ldrb    w0, [x28, #OFF_PPU_STATUS]
    bic     w0, w0, #0xE0
    strb    w0, [x28, #OFF_PPU_STATUS]
    strb    wzr, [x28, #OFF_NMI_SUPPRESS]
    strb    wzr, [x28, #OFF_SPR_CNT]
    strb    wzr, [x28, #OFF_SPR_NCNT]
    strb    wzr, [x28, #OFF_SPR0_NPRES]
    strb    wzr, [x28, #OFF_NMI_PREV]
    strh    wzr, [x28, #OFF_OVF_DOT]
    b       L_ppu_active
1:
    // Scanline 241 dot 1: set VBL and frame_done
    cmp     w10, #241
    ccmp    w11, #1, #0, eq
    b.ne    L_ppu_active
    ldrb    w0, [x28, #OFF_NMI_SUPPRESS]
    cbnz    w0, 2f
    ldrb    w0, [x28, #OFF_PPU_STATUS]
    orr     w0, w0, #0x80
    strb    w0, [x28, #OFF_PPU_STATUS]
    bl      ppu_update_nmi
2:
    // Decay PPU open-bus bit groups {0xC0, 0x20, 0x1F} after 45 frames (~750ms)
    ldrb    w0, [x28, #OFF_PPU_OPENBUS]
    mov     w1, #0
    movz    w2, #0x20C0
    movk    w2, #0x001F, lsl #16
    add     x9, x28, #OFF_PPU_DECAY
3:
    ldrb    w3, [x9, x1]
    cbz     w3, 4f
    sub     w3, w3, #1
    strb    w3, [x9, x1]
    cbnz    w3, 4f
    and     w4, w2, #0xFF
    bic     w0, w0, w4
4:
    lsr     w2, w2, #8
    add     w1, w1, #1
    cmp     w1, #3
    b.lt    3b
    strb    w0, [x28, #OFF_PPU_OPENBUS]
    mov     w0, #1
    strb    w0, [x28, #OFF_FRAME_DONE]
    b       L_ppu_advance

L_ppu_active:
    cmp     w10, #240
    b.lt    1f
    cmp     w10, #261
    b.ne    L_ppu_advance               // scanlines 240..260 are idle
1:

    // Visible pixel output: scanline < 240 && 1 <= dot <= 256
    cmp     w10, #240
    b.ge    L_ppu_fetch
    cmp     w11, #1
    b.lt    L_ppu_fetch
    cmp     w11, #256
    b.gt    L_ppu_fetch

    // ---- Render pixel (px = dot - 1) ----
    sub     w0, w11, #1                 // px = 0..255
    mov     w1, #0                      // bg_col = 0
    mov     w2, #0                      // bg_pal = 0
    tst     w12, #0x08                  // BG enable
    b.eq    L_px_spr
    cmp     w0, #8
    b.ge    1f
    tst     w12, #0x02                  // BG left-8 enable
    b.eq    L_px_spr
1:
    ldrb    w3, [x28, #OFF_PPU_X]
    mov     w4, #15
    sub     w3, w4, w3                  // bit = 15 - fine_x
    ldrh    w4, [x28, #OFF_BG_SH_LO]
    lsr     w4, w4, w3
    and     w1, w4, #1
    ldrh    w4, [x28, #OFF_BG_SH_HI]
    lsr     w4, w4, w3
    and     w4, w4, #1
    orr     w1, w1, w4, lsl #1          // bg_col
    ldrh    w4, [x28, #OFF_AT_SH_LO]
    lsr     w4, w4, w3
    and     w2, w4, #1
    ldrh    w4, [x28, #OFF_AT_SH_HI]
    lsr     w4, w4, w3
    and     w4, w4, #1
    orr     w2, w2, w4, lsl #1          // bg_pal

L_px_spr:
    mov     w3, #0                      // spr_col
    mov     w4, #0                      // spr_pal
    mov     w5, #0                      // spr_prio (0=front, 1=behind)
    mov     w6, #0                      // is_spr0
    tst     w12, #0x10                  // SPR enable
    b.eq    L_px_mux
    cmp     w0, #8
    b.ge    1f
    tst     w12, #0x04                  // SPR left-8 enable
    b.eq    L_px_mux
1:
    ldrb    w7, [x28, #OFF_SPR_CNT]
    cbz     w7, L_px_mux
    mov     w8, #0                      // i = 0..spr_cnt-1
    add     x9, x28, #OFF_SPR_X
    add     x14, x28, #OFF_SPR_ATTR
    add     x15, x28, #OFF_SPR_LO
    add     x16, x28, #OFF_SPR_HI
L_spr_px_loop:
    ldrb    w17, [x9, w8, uxtw]         // spr_x[i]
    sub     w17, w0, w17                // dx = px - spr_x
    cmp     w17, #0
    b.lt    2f
    cmp     w17, #8
    b.ge    2f
    ldrb    w5, [x14, w8, uxtw]         // attr
    tst     w5, #0x40                   // H-flip
    mov     w3, #7
    sub     w3, w3, w17
    csel    w17, w17, w3, ne            // bit index
    ldrb    w3, [x15, w8, uxtw]
    lsr     w3, w3, w17
    and     w3, w3, #1
    ldrb    w4, [x16, w8, uxtw]
    lsr     w4, w4, w17
    and     w4, w4, #1
    orr     w3, w3, w4, lsl #1          // spr_col
    cbz     w3, 2f
    and     w4, w5, #3                  // spr_pal
    ubfx    w5, w5, #5, #1              // spr_prio
    cmp     w8, #0
    ldrb    w6, [x28, #OFF_SPR0_PRES]
    csel    w6, w6, wzr, eq
    b       L_px_mux
2:
    add     w8, w8, #1
    cmp     w8, w7
    b.lt    L_spr_px_loop

L_px_mux:
    cbz     w1, 1f
    cbz     w3, 2f
    // Both non-zero: check Sprite 0 hit!
    cbz     w6, 3f
    cmp     w0, #255
    b.eq    3f
    ldrb    w7, [x28, #OFF_PPU_STATUS]
    orr     w7, w7, #0x40
    strb    w7, [x28, #OFF_PPU_STATUS]
3:
    cbz     w5, 4f                      // prio 0 -> sprite in front
2:  orr     w7, w1, w2, lsl #2          // BG wins
    b       L_px_color
1:  cbz     w3, 5f
4:  orr     w7, w3, w4, lsl #2          // SPR wins
    orr     w7, w7, #0x10
    b       L_px_color
5:
    mov     w7, #0                      // backdrop
    // If rendering off and ppu_v in $3F00-$3FFF, output palette[v & 0x1F]
    cbnz    w13, L_px_color
    ldrh    w8, [x28, #OFF_PPU_V]
    and     w8, w8, #0x3FFF
    mov     w9, #0x3F00
    cmp     w8, w9
    b.lt    L_px_color
    mov     w7, w8
    mov     w9, #0x13
    and     w8, w7, w9
    cmp     w8, #0x10
    bic     w9, w7, #0x10
    csel    w7, w9, w7, eq
    and     w7, w7, #0x1F

L_px_color:
    add     x9, x28, #OFF_PAL_RAM
    ldrb    w7, [x9, w7, uxtw]
    tst     w12, #1                     // grayscale
    and     w8, w7, #0x30
    and     w7, w7, #0x3F
    csel    w7, w8, w7, ne
    and     w8, w12, #0xE0              // emphasis bits 5..7 -> bits 6..8
    orr     w7, w7, w8, lsl #1
    add     x9, x28, #PAGE_PALRGB, lsl #12
    ldr     w7, [x9, w7, uxtw #2]
    lsl     w8, w10, #8
    add     w8, w8, w0                  // scanline * 256 + px
    add     x9, x28, #PAGE_FB, lsl #12
    str     w7, [x9, w8, uxtw #2]

L_ppu_fetch:
    cbz     w13, L_ppu_advance          // rendering disabled -> skip Loopy/fetches

    // Sprite evaluation starts at dot 65 on visible scanlines (0..239)
    cmp     w10, #240
    b.ge    1f
    cmp     w11, #65
    b.ne    5f
    bl      ppu_eval_sprites
    lsr     w10, w19, #16
    and     w11, w19, #0xFFFF
5:
    ldrh    w0, [x28, #OFF_OVF_DOT]
    cbz     w0, 1f
    cmp     w11, w0
    b.ne    1f
    ldrb    w1, [x28, #OFF_PPU_STATUS]
    orr     w1, w1, #0x20
    strb    w1, [x28, #OFF_PPU_STATUS]
    strh    wzr, [x28, #OFF_OVF_DOT]
1:
    // Sprite pattern fetches during dots 260, 268, ..., 316 (dot >= 257 && dot <= 320 && (dot & 7) == 4)
    cmp     w11, #257
    b.lt    2f
    cmp     w11, #320
    b.gt    2f
    and     w0, w11, #7
    cmp     w0, #4
    b.ne    2f
    sub     w0, w11, #260
    lsr     w0, w0, #3                  // slot 0..7
    bl      ppu_fetch_sprite
    lsr     w10, w19, #16
    and     w11, w19, #0xFFFF
2:
    // Copy evaluated sprite counts at dot 321
    cmp     w11, #321
    b.ne    3f
    ldrb    w0, [x28, #OFF_SPR_NCNT]
    strb    w0, [x28, #OFF_SPR_CNT]
    ldrb    w0, [x28, #OFF_SPR0_NPRES]
    strb    w0, [x28, #OFF_SPR0_PRES]
3:
    // BG fetch & shifter update on dots 1..256 and 321..336
    cmp     w11, #1
    b.lt    L_loopy_hv
    cmp     w11, #256
    b.le    L_bg_step
    cmp     w11, #321
    b.lt    L_loopy_hv
    cmp     w11, #336
    b.gt    L_loopy_hv
L_bg_step:
    // Shift all 4 contiguous 16-bit shifters left by 1 without lane bleed
    ldr     x0, [x28, #OFF_BG_SH_LO]
    lsl     x0, x0, #1
    bic     x0, x0, #0x0001000100010001
    str     x0, [x28, #OFF_BG_SH_LO]

    and     w0, w11, #7
    cmp     w0, #1
    b.eq    L_bg_nt
    cmp     w0, #3
    b.eq    L_bg_at
    cmp     w0, #4
    b.eq    L_bg_plane
    cmp     w0, #6
    b.eq    L_bg_plane
    cbnz    w0, L_loopy_hv

    // dot % 8 == 0: write low bytes of shifters + inc_x
    ldrb    w1, [x28, #OFF_BGLO_LATCH]
    strb    w1, [x28, #OFF_BG_SH_LO]
    ldrb    w1, [x28, #OFF_BGHI_LATCH]
    strb    w1, [x28, #OFF_BG_SH_HI]
    ldrb    w2, [x28, #OFF_AT_LATCH]
    sbfx    w1, w2, #0, #1
    strb    w1, [x28, #OFF_AT_SH_LO]
    sbfx    w1, w2, #1, #1
    strb    w1, [x28, #OFF_AT_SH_HI]
    bl      ppu_inc_x
    b       L_loopy_hv

L_bg_nt:
    ldrh    w0, [x28, #OFF_PPU_V]
    and     w0, w0, #0x0FFF
    orr     w0, w0, #0x2000
    bl      ppu_vram_read
    strb    w0, [x28, #OFF_NT_LATCH]
    b       L_loopy_hv
L_bg_at:
    ldrh    w0, [x28, #OFF_PPU_V]
    and     w1, w0, #0x0C00
    lsr     w2, w0, #4
    and     w2, w2, #0x38
    lsr     w3, w0, #2
    and     w3, w3, #0x07
    orr     w0, w1, #0x2000
    orr     w0, w0, #0x3C0
    orr     w0, w0, w2
    orr     w0, w0, w3
    bl      ppu_vram_read
    ldrh    w1, [x28, #OFF_PPU_V]
    and     w2, w1, #0x40
    lsr     w2, w2, #4              // (v >> 4) & 4
    and     w3, w1, #2              // v & 2
    orr     w2, w2, w3              // shift = 0,2,4,6
    lsr     w0, w0, w2
    and     w0, w0, #3
    strb    w0, [x28, #OFF_AT_LATCH]
    b       L_loopy_hv
L_bg_plane:
    ldrb    w0, [x28, #OFF_PPU_CTRL]
    ubfx    w0, w0, #4, #1
    lsl     w0, w0, #12
    ldrb    w1, [x28, #OFF_NT_LATCH]
    orr     w0, w0, w1, lsl #4
    ldrh    w2, [x28, #OFF_PPU_V]
    orr     w0, w0, w2, lsr #12
    and     w4, w11, #2             // 0 at dot%8==5, 2 at dot%8==7
    add     w0, w0, w4, lsl #2      // +0 or +8
    bl      ppu_chr_read
    ubfx    w4, w19, #1, #1         // 0 or 1
    add     x9, x28, #OFF_BGLO_LATCH
    strb    w0, [x9, w4, uxtw]

L_loopy_hv:
    lsr     w10, w19, #16
    and     w11, w19, #0xFFFF
    cmp     w11, #256
    b.ne    1f
    bl      ppu_inc_y
    b       L_ppu_advance
1:
    cmp     w11, #257
    b.ne    2f
    mov     w2, #0x041F
    b       3f
2:
    cmp     w10, #261
    b.ne    L_ppu_advance
    cmp     w11, #280
    b.lt    L_ppu_advance
    cmp     w11, #304
    b.gt    L_ppu_advance
    mov     w2, #0x7BE0
3:
    ldrh    w0, [x28, #OFF_PPU_V]
    ldrh    w1, [x28, #OFF_PPU_T]
    bic     w0, w0, w2
    and     w1, w1, w2
    orr     w0, w0, w1
    strh    w0, [x28, #OFF_PPU_V]

L_ppu_advance:
    lsr     w10, w19, #16
    and     w11, w19, #0xFFFF
    ldrb    w0, [x28, #OFF_ODD_FRAME]
    cmp     w10, #261
    b.ne    1f
    cmp     w11, #338
    b.ne    0f
    ldrb    w12, [x28, #OFF_PPU_MASK]
    tst     w12, #0x18              // latch skip decision at dot 338
    bic     w0, w0, #2
    orr     w1, w0, #2
    csel    w0, w1, w0, ne
    strb    w0, [x28, #OFF_ODD_FRAME]
    b       1f
0:
    cmp     w11, #339
    b.ne    1f
    cmp     w0, #3                  // odd_frame(1) & skip_latched(2)
    b.ne    1f
    strh    wzr, [x28, #OFF_DOT]
    strh    wzr, [x28, #OFF_SCANLINE]
    strb    wzr, [x28, #OFF_ODD_FRAME]
    b       L_ppu_ret
1:
    add     w11, w11, #1
    cmp     w11, #341
    b.lt    2f
    mov     w11, #0
    add     w10, w10, #1
    cmp     w10, #262
    b.lt    2f
    mov     w10, #0
    ldrb    w0, [x28, #OFF_ODD_FRAME]
    and     w0, w0, #1
    eor     w0, w0, #1
    strb    w0, [x28, #OFF_ODD_FRAME]
2:
    strh    w11, [x28, #OFF_DOT]
    strh    w10, [x28, #OFF_SCANLINE]
L_ppu_ret:
    ldp     x19, x30, [sp], #16
    ret

// ============================================================================
// 2A03 APU Core (Pulse 1/2, Triangle, Noise, DMC, Frame Counter, Nonlinear Mix)
// ============================================================================
apu_read_4015:
    mov     w0, #0
    ldrb    w1, [x28, #OFF_PULSE1 + 6]
    cmp     w1, #0
    cset    w1, ne
    orr     w0, w0, w1
    ldrb    w1, [x28, #OFF_PULSE2 + 6]
    cmp     w1, #0
    cset    w1, ne
    orr     w0, w0, w1, lsl #1
    ldrb    w1, [x28, #OFF_TRI + 6]
    cmp     w1, #0
    cset    w1, ne
    orr     w0, w0, w1, lsl #2
    ldrb    w1, [x28, #OFF_NOISE + 6]
    cmp     w1, #0
    cset    w1, ne
    orr     w0, w0, w1, lsl #3
    ldrh    w1, [x28, #OFF_DMC + 10]
    cmp     w1, #0
    cset    w1, ne
    orr     w0, w0, w1, lsl #4
    ldrb    w1, [x28, #OFF_FC_IRQ]
    cmp     w1, #0
    cset    w1, ne
    orr     w0, w0, w1, lsl #6
    ldrb    w1, [x28, #OFF_DMC + 17]
    cmp     w1, #0
    cset    w1, ne
    orr     w0, w0, w1, lsl #7
    strb    wzr, [x28, #OFF_FC_IRQ]     // reading $4015 clears Frame IRQ only
    ret

apu_write: // (w0=addr16, w1=val8)
    stp     x29, x30, [sp, #-16]!
    and     w0, w0, #0x1F
    cmp     w0, #8
    b.lt    L_aw_pulse
    cmp     w0, #12
    b.lt    L_aw_tri
    cmp     w0, #16
    b.lt    L_aw_noise
    cmp     w0, #20
    b.lt    L_aw_dmc
    cmp     w0, #0x15
    b.eq    L_aw_4015
    cmp     w0, #0x17
    b.eq    L_aw_4017
    b       L_aw_ret

L_aw_pulse: // reg 0..3 -> OFF_PULSE1, 4..7 -> OFF_PULSE2
    ubfx    w2, w0, #2, #1          // ch = 0 or 1
    add     x9, x28, #OFF_PULSE1
    add     x9, x9, w2, uxtw #4     // x9 = pulse struct
    and     w3, w0, #3
    cbz     w3, 1f
    cmp     w3, #1
    b.eq    2f
    cmp     w3, #2
    b.eq    3f
    // reg 3: period hi, len load, duty_pos=0, env_start=1
    and     w5, w1, #7
    strb    w5, [x9, #3]
    mov     w5, #1
    lsl     w5, w5, w2
    bl      apu_load_len
    strb    wzr, [x9, #7]
    mov     w4, #1
    strb    w4, [x9, #8]
    b       L_aw_ret
1:  strb    w1, [x9, #0]
    b       L_aw_ret
2:  strb    w1, [x9, #1]
    mov     w4, #1
    strb    w4, [x9, #11]
    b       L_aw_ret
3:  strb    w1, [x9, #2]
    b       L_aw_ret

apu_load_len: // (x9=struct, w1=val, w5=enable_mask)
    ldrb    w4, [x28, #OFF_APU_EN]
    tst     w4, w5
    b.eq    1f
    lsr     w4, w1, #3
    adr     x10, L_len_table
    ldrb    w4, [x10, w4, uxtw]
    strb    w4, [x9, #6]
1:  ret

L_aw_tri:
    and     w2, w0, #3
    cbz     w2, 1f
    cmp     w2, #2
    b.eq    2f
    cmp     w2, #3
    b.ne    L_aw_ret
    and     w5, w1, #7
    strb    w5, [x28, #OFF_TRI + 3]
    add     x9, x28, #OFF_TRI
    mov     w5, #4
    bl      apu_load_len
    mov     w4, #1
    strb    w4, [x28, #OFF_TRI + 1]   // lin_rel_flag = 1
    b       L_aw_ret
1:  strb    w1, [x28, #OFF_TRI + 0]
    b       L_aw_ret
2:  strb    w1, [x28, #OFF_TRI + 2]
    b       L_aw_ret

L_aw_noise:
    and     w2, w0, #3
    cbz     w2, 1f
    cmp     w2, #2
    b.eq    2f
    cmp     w2, #3
    b.ne    L_aw_ret
    add     x9, x28, #OFF_NOISE
    mov     w5, #8
    bl      apu_load_len
    mov     w4, #1
    strb    w4, [x28, #OFF_NOISE + 8] // env_start = 1 (unified!)
    b       L_aw_ret
1:  strb    w1, [x28, #OFF_NOISE + 0]
    b       L_aw_ret
2:  ubfx    w4, w1, #7, #1
    strb    w4, [x28, #OFF_NOISE + 1]
    and     w4, w1, #0xF
    adr     x10, L_noise_table
    ldrh    w4, [x10, w4, uxtw #1]
    strh    w4, [x28, #OFF_NOISE + 2]
    b       L_aw_ret

L_aw_dmc:
    and     w2, w0, #3
    cbz     w2, 1f
    cmp     w2, #1
    b.eq    2f
    cmp     w2, #2
    b.eq    3f
    strb    w1, [x28, #OFF_DMC + 3]
    b       L_aw_ret
1:  strb    w1, [x28, #OFF_DMC + 0]
    and     w4, w1, #0xF
    adr     x10, L_dmc_table
    ldrh    w4, [x10, w4, uxtw #1]
    strh    w4, [x28, #OFF_DMC + 4]
    tst     w1, #0x80
    b.ne    L_aw_ret
    strb    wzr, [x28, #OFF_DMC + 17]
    b       L_aw_ret
2:  and     w1, w1, #0x7F
    strb    w1, [x28, #OFF_DMC + 1]
    b       L_aw_ret
3:  strb    w1, [x28, #OFF_DMC + 2]
    b       L_aw_ret

L_aw_4015:
    and     w1, w1, #0x1F
    strb    w1, [x28, #OFF_APU_EN]
    strb    wzr, [x28, #OFF_DMC + 17]
    add     x9, x28, #OFF_PULSE1 + 6
    mov     w2, #0
1:  lsr     w3, w1, w2
    tbnz    w3, #0, 2f
    strb    wzr, [x9]
2:  add     x9, x9, #16
    add     w2, w2, #1
    cmp     w2, #4
    b.lt    1b
    tst     w1, #16
    b.ne    5f
    strh    wzr, [x28, #OFF_DMC + 10]
    b       L_aw_ret
5:  ldrh    w2, [x28, #OFF_DMC + 10]
    cbnz    w2, L_aw_ret
    ldrb    w2, [x28, #OFF_DMC + 2]
    lsl     w2, w2, #6
    orr     w2, w2, #0xC000
    strh    w2, [x28, #OFF_DMC + 8]
    ldrb    w2, [x28, #OFF_DMC + 3]
    lsl     w2, w2, #4
    orr     w2, w2, #1
    strh    w2, [x28, #OFF_DMC + 10]
    bl      dmc_fill_buf
    b       L_aw_ret

L_aw_4017:
    ubfx    w2, w1, #7, #1
    strb    w2, [x28, #OFF_FC_MODE]
    ubfx    w3, w1, #6, #1
    strb    w3, [x28, #OFF_FC_INHIB]
    cbz     w3, 1f
    strb    wzr, [x28, #OFF_FC_IRQ]
1:
    ldr     x0, [x28, #OFF_CYCLES]
    and     w0, w0, #1
    add     w0, w0, #3              // even cycle -> 3 cycles, odd -> 4 cycles
    strb    w0, [x28, #OFF_FC_DELAY]
L_aw_ret:
    ldp     x29, x30, [sp], #16
    ret

// dmc_fill_buf: if buf_empty && bytes_rem > 0 && !in_dmc_dma -> DMA fetch
dmc_fill_buf:
    ldrb    w0, [x28, #OFF_DMC + 13]
    cbz     w0, 3f
    ldrh    w1, [x28, #OFF_DMC + 10]
    cbz     w1, 3f
    ldrb    w2, [x28, #OFF_IN_DMC_DMA]
    cbnz    w2, 3f
    stp     x29, x30, [sp, #-16]!
    mov     w2, #1
    strb    w2, [x28, #OFF_IN_DMC_DMA]
    ldrh    w0, [x28, #OFF_DMC + 8]
    bl      mem_read_raw
    strb    w0, [x28, #OFF_DMC + 12]
    strb    wzr, [x28, #OFF_DMC + 13]
    ldrh    w0, [x28, #OFF_DMC + 8]
    add     w0, w0, #1
    mov     w1, #0x8000
    cmp     w0, #0x10000
    csel    w0, w1, w0, eq
    strh    w0, [x28, #OFF_DMC + 8]
    ldrh    w1, [x28, #OFF_DMC + 10]
    sub     w1, w1, #1
    strh    w1, [x28, #OFF_DMC + 10]
    cbnz    w1, 1f
    ldrb    w2, [x28, #OFF_DMC + 0]
    tst     w2, #0x40               // loop
    b.eq    2f
    ldrb    w2, [x28, #OFF_DMC + 2]
    lsl     w2, w2, #6
    orr     w2, w2, #0xC000
    strh    w2, [x28, #OFF_DMC + 8]
    ldrb    w2, [x28, #OFF_DMC + 3]
    lsl     w2, w2, #4
    orr     w2, w2, #1
    strh    w2, [x28, #OFF_DMC + 10]
    b       1f
2:  tst     w2, #0x80               // IRQ enable
    b.eq    1f
    mov     w2, #1
    strb    w2, [x28, #OFF_DMC + 17]
1:
    // Steal 4 DMA cycles cleanly
    bl      tick_cycle
    bl      tick_cycle
    bl      tick_cycle
    bl      tick_cycle
    strb    wzr, [x28, #OFF_IN_DMC_DMA]
    ldp     x29, x30, [sp], #16
3:  ret

// tick_env(x9 = pulse or noise struct: +0 reg0, +8 start, +9 div, +10 decay)
tick_env:
    ldrb    w0, [x9, #8]
    ldrb    w1, [x9, #0]            // reg0
    cbz     w0, 1f
    strb    wzr, [x9, #8]
    mov     w2, #15
    strb    w2, [x9, #10]
    and     w2, w1, #0xF
    strb    w2, [x9, #9]
    ret
1:
    ldrb    w2, [x9, #9]
    cbnz    w2, 2f
    and     w2, w1, #0xF
    strb    w2, [x9, #9]
    ldrb    w3, [x9, #10]
    cbz     w3, 3f
    sub     w3, w3, #1
    strb    w3, [x9, #10]
    ret
3:  tst     w1, #0x20               // loop flag
    b.eq    4f
    mov     w3, #15
    strb    w3, [x9, #10]
4:  ret
2:
    sub     w2, w2, #1
    strb    w2, [x9, #9]
    ret

// sweep_target(x9 = pulse base) -> w0 = target period
sweep_target:
    ldrh    w0, [x9, #2]            // current period
    ldrb    w1, [x9, #1]            // reg1
    and     w2, w1, #7              // shift
    lsr     w3, w0, w2              // delta = period >> shift
    tst     w1, #8                  // negate
    b.eq    1f
    sub     w0, w0, w3
    ldrb    w4, [x9, #13]           // is_p1
    sub     w0, w0, w4              // Pulse 1 one's complement (-1)
    ret
1:
    add     w0, w0, w3
    ret

tick_sweep: // x9 = pulse base
    str     x30, [sp, #-16]!
    bl      sweep_target
    ldrb    w1, [x9, #1]            // reg1
    ldrb    w2, [x9, #12]           // sw_div
    cbnz    w2, 1f
    // div == 0: check enable, shift != 0, period >= 8, target <= 0x7FF
    tst     w1, #0x80
    b.eq    1f
    tst     w1, #7
    b.eq    1f
    ldrh    w3, [x9, #2]
    cmp     w3, #8
    b.lt    1f
    cmp     w0, #0x7FF
    b.gt    1f
    cmp     w0, #0
    csel    w0, wzr, w0, lt
    strh    w0, [x9, #2]
1:
    ldrb    w3, [x9, #11]           // sw_reload
    cbz     w2, 2f
    cbnz    w3, 2f
    sub     w2, w2, #1
    strb    w2, [x9, #12]
    b       3f
2:
    ubfx    w2, w1, #4, #3
    strb    w2, [x9, #12]
    strb    wzr, [x9, #11]
3:
    ldr     x30, [sp], #16
    ret

apu_clock_quarter:
    str     x30, [sp, #-16]!
    add     x9, x28, #OFF_PULSE1
    bl      tick_env
    add     x9, x28, #OFF_PULSE2
    bl      tick_env
    add     x9, x28, #OFF_NOISE
    bl      tick_env
    // Triangle linear counter
    ldrb    w0, [x28, #OFF_TRI + 0]
    ldrb    w1, [x28, #OFF_TRI + 1] // reload flag
    cbz     w1, 1f
    and     w2, w0, #0x7F
    strb    w2, [x28, #OFF_TRI + 7]
    b       2f
1:
    ldrb    w2, [x28, #OFF_TRI + 7]
    cbz     w2, 2f
    sub     w2, w2, #1
    strb    w2, [x28, #OFF_TRI + 7]
2:
    tst     w0, #0x80               // control/halt flag
    b.ne    3f
    strb    wzr, [x28, #OFF_TRI + 1]
3:
    ldr     x30, [sp], #16
    ret

apu_clock_half:
    str     x30, [sp, #-16]!
    // Length counters for P1(+0,0x20), P2(+16,0x20), Tri(+32,0x80), Noise(+48,0x20)
    add     x9, x28, #OFF_PULSE1
    mov     w2, #0                  // ch = 0..3
1:
    ldrb    w0, [x9, #0]
    ldrb    w1, [x9, #6]
    cmp     w2, #2
    mov     w3, #0x80
    mov     w4, #0x20
    csel    w3, w3, w4, eq
    tst     w0, w3
    ccmp    w1, #0, #4, eq          // if halt != 0, force Z=1 to skip length dec
    b.eq    2f
    sub     w1, w1, #1
    strb    w1, [x9, #6]
2:
    add     x9, x9, #16
    add     w2, w2, #1
    cmp     w2, #4
    b.lt    1b
    add     x9, x28, #OFF_PULSE1
    bl      tick_sweep
    add     x9, x28, #OFF_PULSE2
    bl      tick_sweep
    ldr     x30, [sp], #16
    ret

// pulse_output(x9 = pulse base) -> w0 = 0..15
pulse_output:
    str     x30, [sp, #-16]!
    ldrb    w0, [x9, #6]            // len
    cbz     w0, 1f
    ldrh    w0, [x9, #2]            // period
    cmp     w0, #8
    b.lt    1f
    bl      sweep_target
    cmp     w0, #0x7FF
    b.gt    1f
    ldrb    w0, [x9, #0]
    ubfx    w1, w0, #6, #2          // duty 0..3
    ldrb    w2, [x9, #7]            // duty_pos 0..7
    lsl     w1, w1, #3
    add     w1, w1, w2
    ldr     w3, L_pulse_duties
    lsr     w3, w3, w1
    tbz     w3, #0, 1f
    tst     w0, #0x10               // const vol
    and     w1, w0, #0xF
    ldrb    w2, [x9, #10]           // env_decay
    csel    w0, w1, w2, ne
    ldr     x30, [sp], #16
    ret
1:
    mov     w0, #0
    ldr     x30, [sp], #16
    ret

apu_step:
    stp     x19, x30, [sp, #-16]!
    // 1. Triangle timer (every CPU cycle)
    ldrh    w0, [x28, #OFF_TRI + 4]
    cbnz    w0, 1f
    ldrh    w0, [x28, #OFF_TRI + 2]
    strh    w0, [x28, #OFF_TRI + 4]
    ldrb    w1, [x28, #OFF_TRI + 6]
    ldrb    w2, [x28, #OFF_TRI + 7]
    cbz     w1, 2f
    cbz     w2, 2f
    ldrb    w3, [x28, #OFF_TRI + 8]
    add     w3, w3, #1
    and     w3, w3, #31
    strb    w3, [x28, #OFF_TRI + 8]
    b       2f
1:
    sub     w0, w0, #1
    strh    w0, [x28, #OFF_TRI + 4]
2:
    // 2. Pulse 1 & 2 timers (every other CPU cycle)
    ldr     x0, [x28, #OFF_CYCLES]
    tbnz    x0, #0, L_apu_noise
    add     x9, x28, #OFF_PULSE1
    bl      10f
    add     x9, x28, #OFF_PULSE2
    bl      10f
    b       L_apu_noise
10:
    ldrh    w1, [x9, #4]
    cbnz    w1, 11f
    ldrh    w1, [x9, #2]
    strh    w1, [x9, #4]
    ldrb    w2, [x9, #7]
    add     w2, w2, #1
    and     w2, w2, #7
    strb    w2, [x9, #7]
    ret
11:
    sub     w1, w1, #1
    strh    w1, [x9, #4]
    ret

L_apu_noise:
    ldrh    w0, [x28, #OFF_NOISE + 4]
    subs    w0, w0, #1
    b.gt    1f
    ldrh    w0, [x28, #OFF_NOISE + 2]
    strh    w0, [x28, #OFF_NOISE + 4]
    ldrh    w1, [x28, #OFF_NOISE + 12]
    ldrb    w2, [x28, #OFF_NOISE + 1]
    lsr     w3, w1, #1
    lsr     w4, w1, #6
    cbnz    w2, 2f
    mov     w4, w3
2:
    eor     w4, w1, w4
    and     w4, w4, #1
    lsr     w1, w1, #1
    orr     w1, w1, w4, lsl #14
    strh    w1, [x28, #OFF_NOISE + 12]
    b       L_apu_dmc
1:
    strh    w0, [x28, #OFF_NOISE + 4]

L_apu_dmc:
    bl      dmc_fill_buf
    ldrh    w0, [x28, #OFF_DMC + 6]
    subs    w0, w0, #1
    b.gt    1f
    ldrh    w0, [x28, #OFF_DMC + 4]
    strh    w0, [x28, #OFF_DMC + 6]
    ldrb    w1, [x28, #OFF_DMC + 16] // silence
    cbnz    w1, 2f
    ldrb    w2, [x28, #OFF_DMC + 14] // shift
    ldrb    w3, [x28, #OFF_DMC + 1]  // level
    tst     w2, #1
    b.eq    3f
    cmp     w3, #125
    b.gt    4f
    add     w3, w3, #2
    b       4f
3:  cmp     w3, #2
    b.lt    4f
    sub     w3, w3, #2
4:  strb    w3, [x28, #OFF_DMC + 1]
2:
    ldrb    w2, [x28, #OFF_DMC + 14]
    lsr     w2, w2, #1
    strb    w2, [x28, #OFF_DMC + 14]
    ldrb    w3, [x28, #OFF_DMC + 15]
    subs    w3, w3, #1
    b.gt    5f
    mov     w3, #8
    ldrb    w4, [x28, #OFF_DMC + 13] // buf_empty
    strb    w4, [x28, #OFF_DMC + 16] // silence = buf_empty
    cbnz    w4, 5f
    ldrb    w5, [x28, #OFF_DMC + 12] // buf
    strb    w5, [x28, #OFF_DMC + 14] // shift = buf
    mov     w5, #1
    strb    w5, [x28, #OFF_DMC + 13] // buf_empty = 1
5:
    strb    w3, [x28, #OFF_DMC + 15]
    b       L_apu_fc
1:
    strh    w0, [x28, #OFF_DMC + 6]

L_apu_fc:
    ldr     w0, [x28, #OFF_FC_CYC]
    add     w0, w0, #1
    str     w0, [x28, #OFF_FC_CYC]
    ldrb    w5, [x28, #OFF_FC_DELAY]
    cbz     w5, 10f
    sub     w5, w5, #1
    strb    w5, [x28, #OFF_FC_DELAY]
    cbnz    w5, 10f
    str     wzr, [x28, #OFF_FC_CYC]
    ldrb    w2, [x28, #OFF_FC_MODE]
    cbnz    w2, L_fc_qh
    b       L_apu_sample
10:
    ldrb    w2, [x28, #OFF_FC_MODE]
    adr     x10, L_fc_steps
    cmp     w2, #0
    cset    w3, ne
    add     w3, w3, #3              // last_idx: 3 (4-step) or 4 (5-step)
    ldrh    w4, [x10, w3, uxtw #1]
    add     w4, w4, #1              // 29830 (mode 0) or 37282 (mode 1)
    cmp     w0, w4
    b.lt    11f
    str     wzr, [x28, #OFF_FC_CYC]
    cbnz    w2, L_apu_sample
    b       L_fc_set_irq            // mode 0 asserts IRQ on 29830 too
11:
    cbnz    w2, 12f
    sub     w5, w4, #2              // 29828
    cmp     w0, w5
    b.eq    L_fc_set_irq
12:
    mov     w1, #0
1:
    ldrh    w4, [x10, w1, uxtw #1]
    cmp     w0, w4
    b.eq    3f
    add     w1, w1, #1
    cmp     w1, w3
    b.le    1b
    b       L_apu_sample
3:
    cmp     w1, #3
    b.ne    4f
    cbnz    w2, L_apu_sample        // mode 1 ignores step 3 (29829)
L_fc_set_irq_qh:
    ldrb    w4, [x28, #OFF_FC_INHIB]
    cbnz    w4, L_fc_qh
    mov     w4, #1
    strb    w4, [x28, #OFF_FC_IRQ]
    b       L_fc_qh
L_fc_set_irq:
    ldrb    w4, [x28, #OFF_FC_INHIB]
    cbnz    w4, L_apu_sample
    mov     w4, #1
    strb    w4, [x28, #OFF_FC_IRQ]
    b       L_apu_sample
4:
    tbnz    w1, #2, L_fc_qh         // step 4 -> quarter + half
    tbnz    w1, #0, L_fc_qh         // step 1 -> quarter + half
L_fc_q:
    bl      apu_clock_quarter
    b       L_apu_sample
L_fc_qh:
    bl      apu_clock_quarter
    bl      apu_clock_half

L_apu_sample:
    // Downsample 1789773 Hz -> 44100 Hz (40.58442 CPU cycles/sample)
    ldr     s0, [x28, #OFF_AUD_ACC]
    adr     x10, L_apu_const
    ldr     s1, [x10]               // 1.0f
    ldr     s2, [x10, #4]           // 40.58442f
    fadd    s0, s0, s1
    fcmp    s0, s2
    b.lt    L_apu_acc_st
    fsub    s0, s0, s2
    str     s0, [x28, #OFF_AUD_ACC]

    // Mix all 5 channels using exact NES hardware non-linear equations
    add     x9, x28, #OFF_PULSE1
    bl      pulse_output
    mov     w19, w0
    add     x9, x28, #OFF_PULSE2
    bl      pulse_output
    add     w0, w0, w19             // w0 = p1 + p2 (0..30)

    adr     x10, L_apu_const
    movi    d0, #0                  // pulse_out = 0
    cbz     w0, 1f
    scvtf   s1, w0
    ldr     s2, [x10, #8]           // 8128.0f
    fdiv    s1, s2, s1
    ldr     s2, [x10, #12]          // 100.0f
    fadd    s1, s1, s2
    ldr     s2, [x10, #16]          // 95.88f
    fdiv    s0, s2, s1
1:
    // Triangle (0..15)
    ldrh    w1, [x28, #OFF_TRI + 2]
    cmp     w1, #2
    b.ge    2f
    mov     w1, #7
    b       3f
2:  ldrb    w1, [x28, #OFF_TRI + 8]
    cmp     w1, #16
    mov     w2, #15
    sub     w2, w2, w1
    sub     w3, w1, #16
    csel    w1, w2, w3, lt
3:  scvtf   s1, w1
    ldr     s2, [x10, #20]          // 8227.0f
    fdiv    s1, s1, s2

    // Noise (0..15)
    ldrb    w2, [x28, #OFF_NOISE + 6]
    ldrh    w3, [x28, #OFF_NOISE + 12]
    mov     w4, #0
    cbz     w2, 4f
    tbnz    w3, #0, 4f
    ldrb    w2, [x28, #OFF_NOISE + 0]
    tst     w2, #0x10
    and     w3, w2, #0xF
    ldrb    w4, [x28, #OFF_NOISE + 10]
    csel    w4, w3, w4, ne
4:  scvtf   s2, w4
    ldr     s3, [x10, #24]          // 12241.0f
    fdiv    s2, s2, s3
    fadd    s1, s1, s2

    // DMC (0..127)
    ldrb    w2, [x28, #OFF_DMC + 1]
    scvtf   s2, w2
    ldr     s3, [x10, #28]          // 22638.0f
    fdiv    s2, s2, s3
    fadd    s1, s1, s2              // s1 = tnd_sum

    movi    d2, #0
    fcmp    s1, #0.0
    b.eq    5f
    ldr     s3, [x10]               // 1.0f
    fdiv    s1, s3, s1
    ldr     s3, [x10, #12]          // 100.0f
    fadd    s1, s1, s3
    ldr     s3, [x10, #32]          // 159.79f
    fdiv    s2, s3, s1
5:
    fadd    s0, s0, s2              // s0 = total (0.0 .. ~1.0)
    ldr     s1, [x10, #36]          // 32767.0f
    fmul    s0, s0, s1

    // DC-blocking 1-pole high-pass: y = x - prev_x + 0.996 * prev_y
    ldr     s1, [x28, #OFF_HP_X]
    ldr     s2, [x28, #OFF_HP_Y]
    str     s0, [x28, #OFF_HP_X]
    fsub    s0, s0, s1
    ldr     s3, [x10, #40]          // 0.996f
    fmul    s2, s2, s3
    fadd    s0, s0, s2
    str     s0, [x28, #OFF_HP_Y]

    fcvtzs  w0, s0
    mov     w1, #32767
    neg     w2, w1
    cmp     w0, w1
    csel    w0, w1, w0, gt
    cmp     w0, w2
    csel    w0, w2, w0, lt

    // Accumulate energy for headless APU verification
    cmp     w0, #0
    cneg    w1, w0, lt
    ldr     x2, [x28, #OFF_AUD_ENERGY]
    add     x2, x2, w1, uxtw
    str     x2, [x28, #OFF_AUD_ENERGY]

    // Push into 4096-sample ring buffer
    add     x9, x28, #OFF_AUD_WR
    ldar    w1, [x9]
    add     x9, x28, #OFF_AUD_RD
    ldar    w2, [x9]
    sub     w3, w1, w2
    cmp     w3, #4095
    b.ge    L_apu_ret
    and     w3, w1, #4095
    add     x9, x28, #PAGE_AUDRING, lsl #12
    strh    w0, [x9, w3, uxtw #1]
    add     w1, w1, #1
    add     x9, x28, #OFF_AUD_WR
    stlr    w1, [x9]
    b       L_apu_ret

L_apu_acc_st:
    str     s0, [x28, #OFF_AUD_ACC]
L_apu_ret:
    ldp     x19, x30, [sp], #16
    ret

// ============================================================================
// AudioQueue Callback & Init (44.1kHz 16-bit Signed Mono PCM)
// ============================================================================
audio_cb: // (x0=emu, x1=AudioQueueRef, x2=AudioQueueBufferRef)
    stp     x27, x28, [sp, #-32]!
    stp     x29, x30, [sp, #16]
    mov     x28, x0
    mov     w0, #1
    str     w0, [x28, #OFF_AUD_ACTIVE]

    ldr     x3, [x2, #8]            // buf->mAudioData
    mov     w4, #1470
    str     w4, [x2, #16]           // buf->mAudioDataByteSize = 735 * 2

    add     x9, x28, #OFF_AUD_WR
    ldar    w5, [x9]                // wr
    add     x10, x28, #OFF_AUD_RD
    ldar    w6, [x10]               // rd
    add     x11, x28, #PAGE_AUDRING, lsl #12
    ldrh    w7, [x28, #OFF_AUD_LAST]
    mov     w12, #0                 // i = 0..734
1:
    cmp     w6, w5
    b.eq    2f
    and     w13, w6, #4095
    ldrh    w7, [x11, w13, uxtw #1]
    add     w6, w6, #1
2:
    strh    w7, [x3, w12, uxtw #1]
    add     w12, w12, #1
    cmp     w12, #735
    b.lt    1b

    strh    w7, [x28, #OFF_AUD_LAST]
    stlr    w6, [x10]

    mov     x0, x1
    mov     x1, x2
    mov     w2, #0
    mov     x3, #0
    bl      _AudioQueueEnqueueBuffer

    ldp     x29, x30, [sp, #16]
    ldp     x27, x28, [sp], #32
    ret

audio_init:
    stp     x19, x30, [sp, #-16]!
    // Fill AudioStreamBasicDescription at OFF_ASBD
    add     x9, x28, #OFF_ASBD
    mov     w0, #44100
    scvtf   d0, w0
    str     d0, [x9, #0]            // mSampleRate = 44100.0
    ldr     w0, L_lpcm_id
    str     w0, [x9, #8]            // mFormatID = 'lpcm'
    mov     w0, #12                 // kAudioFormatFlagIsSignedInteger | Packed
    str     w0, [x9, #12]
    mov     w0, #2
    mov     w1, #1
    stp     w0, w1, [x9, #16]       // mBytesPerPacket=2, mFramesPerPacket=1
    stp     w0, w1, [x9, #24]       // mBytesPerFrame=2, mChannelsPerFrame=1
    mov     w0, #16
    str     w0, [x9, #32]           // mBitsPerChannel

    mov     x0, x9
    adr     x1, audio_cb
    mov     x2, x28
    mov     x3, #0
    mov     x4, #0
    mov     w5, #0
    add     x6, x28, #OFF_AQREF
    bl      _AudioQueueNewOutput

    mov     w19, #0
1:
    ldr     x0, [x28, #OFF_AQREF]
    mov     w1, #1470
    add     x2, x28, #OFF_AQBUF
    add     x2, x2, w19, uxtw #3
    bl      _AudioQueueAllocateBuffer
    add     x9, x28, #OFF_AQBUF
    ldr     x1, [x9, w19, uxtw #3]
    mov     w2, #1470
    str     w2, [x1, #16]           // mAudioDataByteSize = 1470
    ldr     x0, [x28, #OFF_AQREF]
    mov     w2, #0
    mov     x3, #0
    bl      _AudioQueueEnqueueBuffer
    add     w19, w19, #1
    cmp     w19, #3
    b.lt    1b

    ldr     x0, [x28, #OFF_AQREF]
    mov     x1, #0
    bl      _AudioQueueStart
    ldp     x19, x30, [sp], #16
    ret

// ============================================================================
// Cocoa Window + CoreGraphics + CALayer Nearest + NSEvent Keyboard Input
// ============================================================================
objc_call: // (x0=receiver, w12=sel_idx, x2..x5/d0..d3 preserved)
    add     x9, x28, #OFF_SEL
    ldr     x1, [x9, w12, uxtw #3]
    b       _objc_msgSend

nsstr: // (x2=cstr) -> x0=NSString*
    ldr     x0, [x28, #OFF_CLS + 16]
    mov     w12, #S_STRUTF8
    b       objc_call

gui_init:
    stp     x19, x30, [sp, #-16]!
    // Register 3 ObjC classes
    adr     x19, L_objc_classes
    add     x9, x28, #OFF_CLS
    mov     w10, #0
1:
    mov     x0, x19
    stp     x9, x10, [sp, #-16]!
    bl      _objc_getClass
    ldp     x9, x10, [sp], #16
    str     x0, [x9, w10, uxtw #3]
2:  ldrb    w0, [x19], #1
    cbnz    w0, 2b
    add     w10, w10, #1
    cmp     w10, #3
    b.lt    1b

    // Register 18 ObjC selectors
    adr     x19, L_objc_sels
    add     x9, x28, #OFF_SEL
    mov     w10, #0
3:
    mov     x0, x19
    stp     x9, x10, [sp, #-16]!
    bl      _sel_registerName
    ldp     x9, x10, [sp], #16
    str     x0, [x9, w10, uxtw #3]
4:  ldrb    w0, [x19], #1
    cbnz    w0, 4b
    add     w10, w10, #1
    cmp     w10, #18
    b.lt    3b

    // app = [NSApplication sharedApplication]; [app setActivationPolicy:0]
    ldr     x0, [x28, #OFF_CLS + 0]
    mov     w12, #S_SHAREDAPP
    bl      objc_call
    str     x0, [x28, #OFF_NSAPP]
    mov     w12, #S_SETACTPOL
    mov     x2, #0
    bl      objc_call

    // win = [[NSWindow alloc] initWithContentRect:{100,100,512,480} styleMask:15 backing:2 defer:0]
    ldr     x0, [x28, #OFF_CLS + 8]
    mov     w12, #S_ALLOC
    bl      objc_call
    mov     w9, #100
    scvtf   d0, w9
    fmov    d1, d0
    mov     w9, #512
    scvtf   d2, w9
    mov     w9, #480
    scvtf   d3, w9
    mov     w2, #15
    mov     w3, #2
    mov     w4, #0
    mov     w12, #S_INITWIN
    bl      objc_call
    str     x0, [x28, #OFF_NSWIN]

    // [win setTitle:[NSString stringWithUTF8String:"NES"]]
    adr     x2, str_title
    bl      nsstr
    mov     x2, x0
    ldr     x0, [x28, #OFF_NSWIN]
    mov     w12, #S_SETTITLE
    bl      objc_call

    adr     x2, str_nearest
    bl      nsstr
    str     x0, [x28, #OFF_STR_NEAR]
    adr     x2, str_runloop
    bl      nsstr
    str     x0, [x28, #OFF_STR_MODE]

    // view = [win contentView]; [view setWantsLayer:1]; layer = [view layer]
    ldr     x0, [x28, #OFF_NSWIN]
    mov     w12, #S_CONTENTVIEW
    bl      objc_call
    mov     x19, x0
    mov     w2, #1
    mov     w12, #S_SETWANTSLAYER
    bl      objc_call
    mov     x0, x19
    mov     w12, #S_LAYER
    bl      objc_call
    str     x0, [x28, #OFF_CALAYER]

    ldr     x2, [x28, #OFF_STR_NEAR]
    mov     w12, #S_SETMAGFILTER
    bl      objc_call

    // cg_ctx = CGBitmapContextCreate(framebuf, 256, 240, 8, 1024, cs, 0x2006)
    bl      _CGColorSpaceCreateDeviceRGB
    mov     x5, x0
    add     x0, x28, #PAGE_FB, lsl #12
    mov     w1, #256
    mov     w2, #240
    mov     w3, #8
    mov     w4, #1024
    mov     w6, #0x2006
    bl      _CGBitmapContextCreate
    str     x0, [x28, #OFF_CGCTX]

    ldr     x0, [x28, #OFF_NSWIN]
    mov     w2, #0
    mov     w12, #S_MAKEKEY
    bl      objc_call
    ldr     x0, [x28, #OFF_NSAPP]
    mov     w2, #1
    mov     w12, #S_ACTIVATE
    bl      objc_call

    ldp     x19, x30, [sp], #16
    ret

gui_present_and_events:
    stp     x19, x30, [sp, #-16]!
    bl      _objc_autoreleasePoolPush
    str     x0, [sp, #-16]!

    ldr     x0, [x28, #OFF_CGCTX]
    bl      _CGBitmapContextCreateImage
    mov     x19, x0
    ldr     x0, [x28, #OFF_CALAYER]
    mov     x2, x19
    mov     w12, #S_SETCONTENTS
    bl      objc_call
    mov     x0, x19
    bl      _CGImageRelease

L_ev_loop:
    ldr     x0, [x28, #OFF_NSAPP]
    mov     x2, #-1
    mov     x3, #0
    ldr     x4, [x28, #OFF_STR_MODE]
    mov     w5, #1
    mov     w12, #S_NEXTEVENT
    bl      objc_call
    cbz     x0, L_ev_done
    mov     x19, x0
    mov     w12, #S_TYPE
    bl      objc_call
    sub     x1, x0, #10
    cmp     x1, #1
    b.ls    L_ev_key
    ldr     x0, [x28, #OFF_NSAPP]
    mov     x2, x19
    mov     w12, #S_SENDEVENT
    bl      objc_call
    b       L_ev_loop

L_ev_key:
    eor     w2, w1, #1
    str     w2, [sp, #8]
    mov     x0, x19
    mov     w12, #S_KEYCODE
    bl      objc_call
    cmp     w0, #0x35
    b.ne    1f
    mov     w1, #1
    strb    w1, [x28, #OFF_QUIT]
    b       L_ev_loop
1:
    adr     x9, L_keymap
2:
    ldrb    w1, [x9], #1
    cmp     w1, #0xFF
    b.eq    L_ev_loop
    ldrb    w2, [x9], #1
    cmp     w1, w0
    b.ne    2b
    ldrb    w3, [x28, #OFF_JOY_STATE]
    ldr     w4, [sp, #8]
    cbz     w4, 3f
    orr     w3, w3, w2
    b       4f
3:  bic     w3, w3, w2
4:  strb    w3, [x28, #OFF_JOY_STATE]
    b       L_ev_loop

L_ev_done:
    ldr     x0, [x28, #OFF_NSWIN]
    mov     w12, #S_ISVISIBLE
    bl      objc_call
    cbnz    w0, 1f
    mov     w1, #1
    strb    w1, [x28, #OFF_QUIT]
1:
    ldr     x0, [sp], #16
    bl      _objc_autoreleasePoolPop
    ldp     x19, x30, [sp], #16
    ret

// ============================================================================
// Headless Verification Dump (PC, A, X, Y, S, P, RAM[2..3], FB sum, Audio)
// ============================================================================
dump_state:
    str     x30, [sp, #-16]!
    // Compute FNV-1a/simple checksum over 256x240 framebuf
    add     x9, x28, #PAGE_FB, lsl #12
    mov     w10, #(256 * 240)
    mov     w11, #0
1:
    ldr     w12, [x9], #4
    add     w11, w11, w12
    eor     w11, w11, w11, lsr #13
    ror     w11, w11, #27
    subs    w10, w10, #1
    b.ne    1b

    ldrb    w1, [x28, #2]           // $02 (nestest official error)
    ldrb    w2, [x28, #3]           // $03 (nestest unofficial error)
    ldr     x3, [x28, #OFF_CYCLES]
    ldr     x4, [x28, #OFF_AUD_ENERGY]
    add     x9, x28, #PAGE_PRGRAM, lsl #12
    ldrb    w5, [x9, #0]            // $6000 (blargg status)
    ldrb    w6, [x28, #0xF0]        // $F0 (2005 blargg status)
    ldrb    w7, [x28, #0xF8]        // $F8 (2005 blargg status)
    // Print via printf(fmt, ...) — on Darwin ARM64 varargs go on stack!
    sub     sp, sp, #112
    str     x20, [sp, #0]           // PC
    str     x21, [sp, #8]           // A
    str     x22, [sp, #16]          // X
    str     x23, [sp, #24]          // Y
    str     x24, [sp, #32]          // S
    str     x25, [sp, #40]          // P
    str     x1,  [sp, #48]          // $02
    str     x2,  [sp, #56]          // $03
    str     x3,  [sp, #64]          // cycles
    str     x11, [sp, #72]          // fb_hash
    str     x4,  [sp, #80]          // aud_energy
    str     x5,  [sp, #88]          // $6000
    str     x6,  [sp, #96]          // $F0
    str     x7,  [sp, #104]         // $F8
    adr     x0, str_dump
    bl      _printf
    add     sp, sp, #112
    add     x9, x28, #PAGE_PRGRAM, lsl #12
    ldr     w6, [x9]
    lsr     w6, w6, #8
    movz    w7, #0xB0DE
    movk    w7, #0x0061, lsl #16
    cmp     w6, w7
    b.ne    1f
    add     x0, x9, #4
    bl      _puts
    b       6f
1:
    // Print ASCII text rows from CIRAM nametables (rows 0..29, 32..61)
    sub     sp, sp, #48
    add     x20, x28, #PAGE_CIRAM, lsl #12
    mov     w21, #0                 // row 0..63
2:
    and     w0, w21, #31
    cmp     w0, #30
    b.ge    5f                      // skip attribute table rows 30,31,62,63
    mov     w1, #0                  // col 0..31
    mov     w2, #0                  // trimmed len
    mov     w3, #0                  // ASCII letter count
3:
    add     w4, w1, w21, lsl #5
    ldrb    w5, [x20, w4, uxtw]
    sub     w7, w5, #0x20
    cmp     w7, #94
    mov     w6, #' '
    csel    w5, w5, w6, ls
    strb    w5, [sp, w1, uxtw]
    cmp     w5, #0x20
    b.eq    4f
    add     w2, w1, #1
    orr     w7, w5, #0x20
    sub     w7, w7, #'a'
    cmp     w7, #25
    b.hi    4f
    add     w3, w3, #1
4:
    add     w1, w1, #1
    cmp     w1, #32
    b.lt    3b
    cmp     w3, #3
    b.lt    5f
    strb    wzr, [sp, w2, uxtw]
    mov     x0, sp
    bl      _puts
5:
    add     w21, w21, #1
    cmp     w21, #64
    b.lt    2b
    add     sp, sp, #48
6:
    ldr     x30, [sp], #16
    ret

// ============================================================================
// Constant Tables & Strings (Packed inside __TEXT)
// ============================================================================
.p2align 2
L_ines_magic:   .long 0x1A53454E
L_nt_4scr:      .long 0x03020100
L_mmc1_mir:     .long 0x00000000, 0x01010101
L_nt_vert:      .long 0x01000100
L_nt_horiz:     .long 0x01010000
L_pulse_duties: .long 0x9F786040
L_lpcm_id:      .long 0x6C70636D

L_apu_const:
    .float 1.0, 40.58442, 8128.0, 100.0, 95.88
    .float 8227.0, 12241.0, 22638.0, 159.79, 32767.0, 0.996

L_br_masks:     .byte 0x80, 0x40, 0x01, 0x02
L_flag_masks:   .byte 0x01, 0x04, 0x00, 0x08

L_len_table:
    .byte 10, 254, 20, 2, 40, 4, 80, 6, 160, 8, 60, 10, 14, 12, 26, 14
    .byte 12, 16, 24, 18, 48, 20, 96, 22, 192, 24, 72, 26, 16, 28, 32, 30

.p2align 1
L_noise_table:
    .short 4, 8, 16, 32, 64, 96, 128, 160, 202, 254, 380, 508, 762, 1016, 2034, 4068
L_dmc_table:
    .short 428, 380, 340, 320, 286, 254, 226, 214, 190, 160, 142, 128, 106, 84, 72, 54
L_fc_steps:
    .short 7457, 14913, 22371, 29829, 37281

// (keyCode, NES_button_mask) terminated by 0xFF
// Bits: 0=A, 1=B, 2=Sel, 3=Start, 4=Up, 5=Down, 6=Left, 7=Right
L_keymap:
    .byte 0x07, 0x01, 0x28, 0x01    // X, K -> A
    .byte 0x06, 0x02, 0x26, 0x02    // Z, J -> B
    .byte 0x31, 0x04                // Space -> Select
    .byte 0x24, 0x08                // Return -> Start
    .byte 0x7E, 0x10, 0x0D, 0x10    // Up, W -> Up
    .byte 0x7D, 0x20, 0x01, 0x20    // Down, S -> Down
    .byte 0x7B, 0x40, 0x00, 0x40    // Left, A -> Left
    .byte 0x7C, 0x80, 0x02, 0x80    // Right, D -> Right
    .byte 0xFF

str_usage:      .asciz "usage: nes [-h frames] [-p hex_pc] [-d] <rom.nes>\n"
str_title:      .asciz "NES"
str_nearest:    .asciz "nearest"
str_runloop:    .asciz "kCFRunLoopDefaultMode"
str_dump:       .asciz "PC=%04X A=%02X X=%02X Y=%02X S=%02X P=%02X $02=%02X $03=%02X cyc=%llu fb=%08X aud=%llu $6000=%02X $F0=%02X $F8=%02X\n"

L_objc_classes:
    .asciz "NSApplication"
    .asciz "NSWindow"
    .asciz "NSString"

L_objc_sels:
    .asciz "sharedApplication"
    .asciz "setActivationPolicy:"
    .asciz "alloc"
    .asciz "initWithContentRect:styleMask:backing:defer:"
    .asciz "setTitle:"
    .asciz "stringWithUTF8String:"
    .asciz "contentView"
    .asciz "setWantsLayer:"
    .asciz "layer"
    .asciz "setMagnificationFilter:"
    .asciz "setContents:"
    .asciz "makeKeyAndOrderFront:"
    .asciz "activateIgnoringOtherApps:"
    .asciz "nextEventMatchingMask:untilDate:inMode:dequeue:"
    .asciz "sendEvent:"
    .asciz "type"
    .asciz "keyCode"
    .asciz "isVisible"

.zerofill __DATA,__bss,_emu,EMU_SIZE,12




