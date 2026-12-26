# Performa 6200CD motherboard plan

Use Apple's [5200/75 and 6200/75 Developer Note](https://leopard-adc.pepas.com/documentation/Hardware/Developer_Notes/Macintosh_CPUs-PPC_Desktop/PPC_5200_6200.pdf#page=28), chapter 2, figure 2-1 and printed pages 16–19 for chip boundaries. The [connector descriptions](https://leopard-adc.pepas.com/documentation/Hardware/Developer_Notes/Macintosh_CPUs-PPC_Desktop/PPC_5200_6200.pdf#page=43) distinguish the internal IDE disk from the internal SCSI CD-ROM and external SCSI devices. Register addresses, interrupt bits and reset values still need firmware evidence.

## Board revision and clocks

Target the **PrimeTime III (343S1189), 16-bit audio** board. [MAME's Cordyceps driver](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/maccordyceps.cpp) identifies this part in the measured 6200CD and places the developer note's PrimeTime II in some early 5200s. Use Apple's functional grouping as a starting point and verify individual registers against the selected ROM. MAME reports Finder boots from ATA and SCSI CD. Test those paths independently of external SCSI disk boot.

Keep **75 MHz** as the FPGA timing target. For comparison, MAME derives a 37.4272 MHz bus from 31.3344 MHz × 43/36, doubles it to 74.8544 MHz for the CPU, and uses a 15.6672 MHz ATA timing reference. Its SCSI formula gives about 19.956 MHz, while Apple lists 18.75 MHz. Start with configurable enables based on the MAME model and compare both SCSI settings against transfer and interrupt traces. Treat MAME's per-region waits as simulation hypotheses, not verified physical measurements.

## First integration boundary

Model transactions before pin timing. The 603 side has a 64-bit data bus, 4 MB ROM and 256 KB L2. Capella bridges to a 32-bit 68040 bus. F108 controls RAM and includes **IDE**, SCC and SCSI. Plan for PrimeTime III to handle I/O sizing and byte steering, including longword accumulation for SCSI. Keep IDE in the F108 design even if an external SCSI disk boots first.

Start with one outstanding request, 8 MB RAM and L2 bypassed. Keep the CPU adapter separate from address decode. Log address, width, byte enables, direction, data, target and completion. For each device, derive the allowed access widths and side effects from the ROM trace. Report unmapped accesses with the issuing PC. Treat the ROM and cache control registers as a separate requirement even while L2 is bypassed.

**First test** — use a byte-array RAM reference and an I/O FIFO that counts reads and writes. Verify big-endian byte, halfword and word accesses at each lane, split transfers across words where the CPU permits them, and line fills/writebacks with stalls. Confirm that each accepted I/O beat changes the FIFO exactly once, no speculative line fill reaches a device, and unsupported accesses terminate deterministically.

## Donors and acceptance checks

Paths below are relative to `rtl/` in the local **MacLC475_MiSTer** checkout at `473d7c7`, unless specified. [IOSB wiring](https://github.com/meauxdal/MacLC475_MiSTer/blob/473d7c74501c8a66cbee29eabe0b746dd5b8eece/rtl/iosb.sv) shows the connected modules. These are candidates from source inspection. Verify licensing, dependencies and actual 6200 behavior before importing.

| Subsystem | Candidate and gap | First acceptance check |
| --- | --- | --- |
| Capella and F108 RAM | New bridge and decode. Apple identifies LC 630 memory logic. LC475 MEMCjr register behavior remains unverified for this board. | Replay ROM bank sizing, check alias boundaries and read back distinct patterns. |
| PrimeTime III | Adapt `via6522.sv` and inspect `iosb.sv` for VIA2 interrupt handling. Derive a new interrupt map. | Mask, trigger, enable and acknowledge timers and VBL. Check simultaneous pending sources and retriggering. |
| Cuda and ADB | `cuda/`, `adb_device.sv`. Confirm firmware revision, clock enables, PRAM persistence and I²C support. The donor expects a local firmware file. | Complete a VIA handshake, read RTC, retain a PRAM byte across reset and deliver keyboard and mouse events. |
| F108 SCSI | `ncr53c96.sv` models controller and targets. Validate PrimeTime III packing and controller timing. | Replay ROM selection and transfer sequences. Check FIFO order, residual count and IRQ clear, then read a known sector. |
| F108 IDE and serial | Identify an ATA PIO donor. LC475 uses `se30_scc.v` and `se30_scc_chan.v`. Apple specifies an 8 MHz SCC PCLK. | Verify absent disk detection, IDENTIFY, sector byte order, SCC register selection and idle polling. |
| Valkyrie | Evaluate `vram_scan.sv` and `vram_ddr3.sv` for 1 MB display memory. Implement Valkyrie registers, palette and monitor sense separately. | Capture one ROM-selected mode. Check stride, color bars, palette updates and VBL cadence under RAM contention. |
| SWIM II and audio | Inspect `lc475_swim2.v` and `easc.sv`. MacLCIII_MiSTer `25a01fc` has a playback-only `dfac.sv`. DFAC II needs its own Cuda I²C investigation. | Verify empty-drive polling, stereo channel order, buffer interrupts and volume changes. |

Port selected [Quadra 800 benches](https://github.com/meauxdal/MacQuadra800_MiSTer/tree/de78b304ec512d5d5b8de4a159281f89879a605d/verilator) after comparing interfaces. Start with `tb_ncr53c96.sv`, `tb_scsi_irq_ack_race.v` and `tb_via_irq_race.v`. Keep 6200 trace reproductions separate so passing a donor test cannot conceal a board-specific failure.
