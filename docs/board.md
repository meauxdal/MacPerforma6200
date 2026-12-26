# Performa 6200CD motherboard plan

Use Apple's [5200/75 and 6200/75 Developer Note](https://leopard-adc.pepas.com/documentation/Hardware/Developer_Notes/Macintosh_CPUs-PPC_Desktop/PPC_5200_6200.pdf#page=28), chapter 2, figure 2-1 and printed pages 16–19 for chip boundaries. The [connector descriptions](https://leopard-adc.pepas.com/documentation/Hardware/Developer_Notes/Macintosh_CPUs-PPC_Desktop/PPC_5200_6200.pdf#page=43) distinguish the internal IDE disk from the internal SCSI CD-ROM and external SCSI devices. Register addresses, interrupt bits and reset values still need firmware evidence.

## Board revision and clocks

Target the **PrimeTime III (343S1189), 16-bit audio** board. [MAME's Cordyceps driver](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/maccordyceps.cpp) identifies this part in the measured 6200CD and places the developer note's PrimeTime II in some early 5200s. Use Apple's functional grouping as a starting point and verify individual registers against the selected ROM. MAME reports Finder boots from ATA and SCSI CD. Test those paths independently of external SCSI disk boot.

Keep **75 MHz** as the FPGA timing target. For comparison, MAME derives a 37.4272 MHz bus from 31.3344 MHz × 43/36, doubles it to 74.8544 MHz for the CPU, and uses a 15.6672 MHz ATA timing reference. Its SCSI formula gives about 19.956 MHz, while Apple lists 18.75 MHz. Start with configurable enables based on the MAME model and compare both SCSI settings against transfer and interrupt traces. Treat MAME's per-region waits as simulation hypotheses, not verified physical measurements.

## VIA integration

[PrimeTime RTL](../rtl/machine/primetime.sv) decodes byte accesses in
`50000000–50001FFF` and `50002000–50003FFF`, mirrored across bits 23–18.
Bits 12–9 select the register. VIA1 accepts a full word read with one
strobe and replicates the register byte across the four lanes. The
Performa ROM uses this form to poll IFR. Other multi-byte requests fail
without issuing a strobe. The [VIA1 donor](https://github.com/meauxdal/MacLC475_MiSTer/blob/874381825054336cb5a2948c8ffce90cdebc2c3c/rtl/via6522.sv)
is Gideon Zweijtzer's GPL 3.0 implementation. The simulation runner checks
its Git blob ID and keeps the file outside this repository. A fractional
enable produces a 783.36 kHz E clock at 75 MHz. The falling edge samples
the request once and the following cycle returns registered data.

The second window follows the [Quadra pseudo-VIA register layout](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/devices/machine/pseudovia.cpp)
and [PrimeTime wiring](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/iosb.cpp).
It responds independently of E. The bench checks the volume-down reset
latch, interrupt enable masks, simultaneous slot and SCSI events, and a
sound edge concurrent with flag clearing. The legacy reset modes hold VIA1 inputs
at PA=`80`, PB=`08`, handshake pins high, and VIA2 sources idle.

With Cuda enabled, VIA1 PB3 reads TREQ and PB4/PB5 drive TACK/TIP,
with undriven host outputs pulled high. Cuda drives the external CB1
clock and shares CB2 with VIA1 through the GPIO output enables.
[The Cuda wrapper](../rtl/machine/cuda_link.sv) uses the 75 MHz fabric
clock and the donor MCU's fractional clock enable. The reset bench powers
Cuda independently and waits for it to assert and release host reset before
starting the PPC. External ADB devices, persistent storage, and runtime
system reset and NMI are outside this checkpoint.

Cuda's I²C bus now connects to [the DFAC II register interface](../rtl/machine/dfac2_i2c.sv)
at 7-bit address `6F`. SDA is pulled low by either device and SCL is
driven by Cuda. The target uses the Performa 6200CD reset values and
write masks documented in [MAME's DFAC II model](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/dfac2.cpp).
This covers the digital register interface with neither audio jack
connected. Audio processing and the Valkyrie I²C target remain open.

The reset bench prioritizes VIA2 at IPL 2 over VIA1 at IPL 1.
[Capella's interrupt model](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/capella.cpp)
latches a PPC interrupt on a change to the 68k IPL, including a return
to zero. The pending bit is readable and cleared by writing the low
byte at `5300001F`. The inverted IPL is at `53000027`. A synthetic ROM
enables the VIA1 T1 interrupt and checks the PPC external interrupt
vector, IPL readback and Capella acknowledgement. The Cuda startup ROM
trace checks completion by polling VIA1.

## Transaction boundary

Model transactions before pin timing. The 603 side has a 64-bit data bus, 4 MB ROM and 256 KB L2. Capella bridges to a 32-bit 68040 bus. F108 controls RAM and includes **IDE**, SCC and SCSI. Plan for PrimeTime III to handle I/O sizing and byte steering, including longword accumulation for SCSI. Keep IDE in the F108 design even if an external SCSI disk boots first.

Start with one outstanding request, 8 MB RAM and L2 bypassed. Keep the CPU adapter separate from address decode. Log address, width, byte enables, direction, data, target and completion. For each device, derive the allowed access widths and side effects from the ROM trace. Report unmapped accesses with the issuing PC. Treat the ROM and cache control registers as a separate requirement even while L2 is bypassed.

**First test** — use a byte-array RAM reference and an I/O FIFO that counts reads and writes. Verify big-endian byte, halfword and word accesses at each lane, split transfers across words where the CPU permits them, and line fills/writebacks with stalls. Confirm that each accepted I/O beat changes the FIFO exactly once, no speculative line fill reaches a device, and unsupported accesses terminate deterministically.

## Donors and acceptance checks

Paths below are relative to `rtl/` in the local **MacLC475_MiSTer** checkout at `473d7c7`, unless specified. [IOSB wiring](https://github.com/meauxdal/MacLC475_MiSTer/blob/473d7c74501c8a66cbee29eabe0b746dd5b8eece/rtl/iosb.sv) shows the connected modules. These are candidates from source inspection. Verify licensing, dependencies and actual 6200 behavior before importing.

| Subsystem | Candidate and gap | First acceptance check |
| --- | --- | --- |
| Capella and F108 RAM | New bridge and decode. Apple identifies LC 630 memory logic. LC475 MEMCjr register behavior remains unverified for this board. | Replay ROM bank sizing, check alias boundaries and read back distinct patterns. |
| PrimeTime III | VIA1 and pseudo-VIA registers integrated. VIA IRQs reach the PPC through Capella in simulation. | Verify VBL delivery and the system ROM interrupt handler once boot advances. |
| Cuda and ADB | `cuda/`, `adb_device.sv`. Confirm firmware revision, clock enables, PRAM persistence and I²C support. The donor expects a local firmware file. | Complete a VIA handshake, read RTC, retain a PRAM byte across reset and deliver keyboard and mouse events. |
| F108 SCSI | `ncr53c96.sv` models controller and targets. Validate PrimeTime III packing and controller timing. | Replay ROM selection and transfer sequences. Check FIFO order, residual count and IRQ clear, then read a known sector. |
| F108 IDE and serial | Identify an ATA PIO donor. LC475 uses `se30_scc.v` and `se30_scc_chan.v`. Apple specifies an 8 MHz SCC PCLK. | Verify absent disk detection, IDENTIFY, sector byte order, SCC register selection and idle polling. |
| Valkyrie | Evaluate `vram_scan.sv` and `vram_ddr3.sv` for 1 MB display memory. Implement Valkyrie registers, palette and monitor sense separately. | Capture one ROM-selected mode. Check stride, color bars, palette updates and VBL cadence under RAM contention. |
| SWIM II and audio | Inspect `lc475_swim2.v` and `easc.sv`. MacLCIII_MiSTer `25a01fc` has a playback-only `dfac.sv`. DFAC II needs its own Cuda I²C investigation. | Verify empty-drive polling, stereo channel order, buffer interrupts and volume changes. |

Port selected [Quadra 800 benches](https://github.com/meauxdal/MacQuadra800_MiSTer/tree/de78b304ec512d5d5b8de4a159281f89879a605d/verilator) after comparing interfaces. Start with `tb_ncr53c96.sv`, `tb_scsi_irq_ack_race.v` and `tb_via_irq_race.v`. Keep 6200 trace reproductions separate so passing a donor test cannot conceal a board-specific failure.
