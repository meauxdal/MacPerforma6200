# Video

The 6200's video is one chip, Valkyrie: registers and RAMDAC on the I/O bus, 1 MB of frame buffer at `F9000000`, a dot clock generator on Cuda's I²C bus, and a window that shows video input. The behaviour follows [MAME's valkyrie.cpp](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/valkyrie.cpp) and the timings Apple's LC 630 developer note, tables 3-13 and 3-14. The note has no 16-inch timing, so its porches are the LC III core's.

## Files

| File | What it is |
| --- | --- |
| [valkyrie.sv](../rtl/video/valkyrie.sv) | The module to instantiate. `valkyrie.qip` lists all the sources |
| [valkyrie_regs.sv](../rtl/video/valkyrie_regs.sv) | Registers, RAMDAC, monitor sense, interrupt |
| [valkyrie_clkgen.sv](../rtl/video/valkyrie_clkgen.sv) | The I²C target at address 28, and the PLL divider for M, N and P |
| [valkyrie_vram.sv](../rtl/video/valkyrie_vram.sv) | The CPU's frame buffer port, the line fetch and the DDR3 master |
| [valkyrie_beam.sv](../rtl/video/valkyrie_beam.sv) | Sync, pixels and colour tables on the dot clock |
| [valkyrie_dot_clock.sv](../rtl/video/valkyrie_dot_clock.sv) | Moves the PLL to a new divider. Separate, because it goes beside the PLL |

## Clocks

- `clk`: the 75 MHz system clock. Registers, CPU port and `DDRAM_CLK`.
- `clk_video`: the dot clock itself, so `ce_pixel` is always 1. It is a PLL output of 1209.6 MHz divided by 21 to 128. The PLL is MacLCIII_MiSTer's `rtl/pll_video.v`, unchanged; it starts at 40, which is 30.24 MHz and the 13-inch monitor.
- `clk_50`: for `valkyrie_dot_clock` and the framework's `pll_cfg_hdmi`.

`valkyrie_dot_clock` takes `dot_div` and the PLL's `locked`, and writes the output divider through `mgmt_*`. Connect those to `sys/pll_cfg/pll_cfg_hdmi.v`, and its `moving` to `valkyrie`'s `video_reset`. While a new rate settles (84 ms) there is no sync and no blanking interrupt. The SDC needs what MacLCIII.sdc does: `clk_video` asynchronous to everything else, and a second 17.361 ns clock on the same pin, because the PLL starts at 30.24 MHz and the 16-inch monitor runs it at 57.6.

| Timing register | Monitor | Dot clock, real | Here | Divider |
| --- | --- | --- | --- | --- |
| 2 | 512×384, 60 Hz | 15.667 MHz | 15.709 | 77 |
| 6 | 640×480, 67 Hz | 30.21 | 30.240 | 40 |
| 9 | 832×624, 75 Hz | 57.22 | 57.600 | 21 |
| 11 | 640×480, 60 Hz | 25.74 | 25.736 | 47 |
| 12 | 800×600, 60 Hz | 40.11 | 40.320 | 30 |
| 13 | 800×600, 72 Hz | 50.14 | 50.400 | 24 |

The real column is what the generator's formula gives for the M, N and P used in the bench. Those values are remembered from Linux's valkyriefb, not read out of this ROM. The divider follows whatever M, N and P the software writes, and is held between 21 and 128, so the clock never goes above 57.6 MHz.

## Connecting it

- **Registers**: `50F2A000` and `50F24000`, 8 KB each. `selected` is combinational from `bus_addr`. A beat takes three clocks, `ready` is registered and lasts one, and side effects happen on the edge with `bus_valid && ready`. Beats after a palette access, and in the 7 µs after reset while the colour tables are cleared, wait longer. `error` is always 0. Address bits 23:18 are ignored, as in PrimeTime; MAME decodes them, and `MIRROR = 0` does too.
- **Frame buffer**: `vram_*` uses the CPU's memory port conventions. `vram_addr` is CPU address bits 19:2. For the video-in buffers at `F9300000–F937FFFF` set `vram_vin` with address bits 18:2; for `F90xxxxx` clear it. The request can come and go with reset at any time.
- **DDR3**: 1 MB at byte address `28000000`, `DDR_BASE` in 64-bit words. The module drives a whole `DDRAM_*` port and has at most four reads in flight. If something else shares the port, an arbiter must return read data in order and must not split a write burst. Nothing else may write this 1 MB, because the CPU's port caches it.
- **Interrupt**: `irq` is a level, high while an enabled blanking interrupt is latched. It goes to the pseudo-VIA's slot interrupt.
- **I²C**: `scl` and `sda` are the bus lines in the `clk` domain, and SDA is low when any device's `sda_release` is 0.
- **Monitor**: 0 is 13-inch, 1 is 12-inch, 2 is VGA, 3 is 16-inch. It is read under reset, as the ROM looks at the sense lines once.
- **Video**: `hs` and `vs` are active high, as MiSTer wants them. `de` is one frame's active area without gaps.
- **`late_lines`** counts lines that were not fetched in time. Anything but 0 means the DDR3 was too slow.

The scaler's DDR3 port can lose step at startup, which shows as a black or displaced picture until a cold boot. The guard for it is a generated copy of the framework's `sysmem.sv`, not part of this subsystem. Copy it from MacLC_MiSTer commit 47f5bf17 (`configs/framework.tcl`, `configs/video_startup_guard.qip`, `scripts/video_startup_guard.tcl`) when the core gets its Quartus project.

## How it works

**CPU port.** Longword writes to one doubleword are gathered for up to eight clocks, then queued. Lines go in as four-beat bursts. Reads come from a 4 KB cache of 64-byte blocks that writes also update. A miss waits until the queue is empty and then reads the whole block, so it sees every earlier write. Reset stops the acknowledge but never a DDR3 burst.

**Scan-out.** Ten lines before a frame starts the beam asks for the registers to be copied, and the whole frame is drawn from that copy. A mode change therefore shows at the next frame. Lines are fetched up to four ahead, which is 80 µs at 832×624. The fetch waits for the CPU until only one line is ready, then goes first. A line shows what memory held when it was fetched.

**Video window.** In 8 bits a pixel, a dot whose value is the colour key shows the video buffer through the second colour table. The buffers and registers work, but nothing fills the buffers: there is no video input. YUV is not implemented, and MAME lacks it too.

## Differences from MAME

- Depth, blanking and window registers take effect at the next frame, not at once.
- The RAMDAC and byte registers ignore a beat without the top byte enabled.
- Timings 14 and 15 (1024×768) are ignored, as in MAME.

## Size

Quartus 17.0's synthesis of `valkyrie` alone gives 1,591 ALMs (an estimate), 2,094 registers, 16 M10Ks and no DSP blocks. The timing estimate before placement leaves 2.9 ns at 75 MHz and 4.2 ns at 57.6 MHz. The slowest paths are two levels of logic behind a state bit with a large fan-out. It has not been fitted yet.

## Checks

`bash verilator/video/run.sh [SEED]` in WSL lints everything and runs 54 tests in about 25 seconds:

- **Registers**: reset values, decode, byte lanes, sense codes, interrupt latch and period, blanking bit, and 60,000 random RAMDAC accesses against a model.
- **Dot clock**: the six timings, random M, N and P, wrong addresses, burst and single writes, a read, and the PLL register writes.
- **Frame buffer**: random runs of longword, byte and line traffic checked read by read and in DDR3 at the end, under the heaviest scan-out, with a DDR3 model that is calm or has random waits and 2 µs holes. Two more runs reset the machine in mid-access.
- **Frames**: all six timings at all five depths, and four window shapes at four timings, compared pixel by pixel with a software frame while the CPU keeps the DDR3 busy. Sync widths, porches and totals are checked in dots.

In the calm model a write takes 4.5 clocks and a mixed read 17 on average. Not checked: real hardware, the ROM's own register sequence, and the PLL itself, which the bench plays.
