# Macintosh Performa 6200CD for MiSTer

The goal is to boot a 75 MHz PowerPC 603 Macintosh on the DE10-Nano.
In Verilator the unmodified DSPPC603 runs the 6200 ROM through the
[Capella bridge](rtl/machine/capella.sv) and [PrimeTime VIA registers](rtl/machine/primetime.sv).
The ROM initializes both VIAs and drives Cuda TACK low after 176,895
instructions in the host-only test. PrimeTime can also connect VIA1 to
[firmware-driven Cuda](rtl/machine/cuda_link.sv) for the first byte exchange.
Full boot and hardware timing remain open.

On Linux or WSL run `bash verilator/reset.sh` for the synthetic bus and CPU
tests. Add the path to a local 077D.26F1 ROM for the fast VIA checkpoint.
Append `--through-delay` for the [longer handshake test](docs/rom.md).
Use `--cuda-checkpoint /path/to/cuda341s0788.bin` after the 6200 ROM path
to run the same startup with Cuda and check the first VIA1 shift.
Use `--cuda-sync` with both ROMs to check both startup shifts.
Use `--cuda-dfac` with both ROMs to check the first DFAC II write and
compare the first return byte on CB2 with what the PPC reads.
The [donor CPU regression](docs/cpu.md) runs separately.

## Next milestone

Verify Cuda's complete response packets and connect the Valkyrie I²C target.
See the [motherboard plan](docs/board.md) for donors.

## Design decisions

- Start with Dani Sarfati's DSPPC603. Keep its MMU, FPU and separate 8 KiB
  caches. Use the 7300 as a reference for memory transactions and debugging.
  Leave PCI, Grand Central and the 604 out of the machine.
- Model Capella at the CPU request boundary. Split or steer transfers for
  the 32-bit board. Verify byte lanes and exactly one side effect per device
  access, including when the target stalls. Keep device traffic uncached.
- Target the measured PrimeTime III variant provisionally. Record where it
  differs from Apple's published diagram. Start with 8 MiB RAM, 4 MiB ROM
  and 1 MiB of separate video memory. Verify RAM sizing before expanding it.
- Separate the ROM-visible L2 data, tag and control windows from actual
  cache acceleration. Test writes, aliases and readback with acceleration
  bypassed. Use simulation memory for these windows first.

## Milestones and acceptance checks

| Stage | Evidence needed to move on |
| --- | --- |
| CPU baseline | Record donor revision, license status, tool versions, passing vectors and known exceptions. Preserve the baseline before changing the pipeline. |
| Reset and RAM | Repeat the reset trace, test bus steering, pass Capella diagnostics and observe firmware sizing RAM. Investigate the first divergence before extending the run. |
| Interactive startup | Verify timer and interrupt acknowledgement, Cuda transactions and Valkyrie framebuffer writes. Capture a startup screen and demonstrate ADB pointer movement. |
| First Finder | Start with one read-only SCSI CD target if the controller and driver probes match. Otherwise prioritize ATA PIO. Verify System 7.5.3 compatibility with the chosen media. |
| Usable 6200CD | Boot from an IDE disk, read a SCSI CD, persist a file across cold boots on a disposable image and run both native PPC and emulated 68K programs. Add sound, floppy and more display modes independently. |
| Performance | Demonstrate 75 MHz timing closure, sustained memory and video operation, and compare a fixed workload with real hardware where available. Record any fidelity gaps. |

MAME reports Finder boots via ATA and SCSI CD in its
[Cordyceps driver](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/maccordyceps.cpp).
That makes both paths worth testing. A SCSI hard disk boot remains unverified.

## Timing and capacity

Track timing from the CPU baseline onward. At 75 MHz the cycle budget is
13.33 ns. The [Pippin timing notes](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/README.md)
report about 63 MHz worst-case for that integration. Recheck the longest
paths locally before retiming translation or cache lookup. For each change,
compare exception state, cycles per workload and elapsed time at the achieved
clock. A faster clock can lose performance if every load takes another cycle.

The [donor's isolated CPU results](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/docs/DSPPC603_notes.md)
use 14,895 of 41,910 ALMs and 107 of 553 M10Ks. This leaves 446 blocks
before the MiSTer framework, board logic and caches beyond L1.

The [7300 L2](https://github.com/danifunker/MacPPC7300_MiSTer/blob/539e5c02c347af10616a474b86feeb41ecfe6eef/rtl/machine/MacPPC7300_l2.sv)
uses eight 32-bit banks per 32-byte line. With 8,192 lines and an
8,192 × 1 mapping, 256 KiB of data would take 256 M10Ks before tags and
control, leaving 190. This is a packing estimate. Avoid duplicating the
diagnostic SRAM and cache data in FPGA RAM. Compare bypass, 128 KiB and
256 KiB configurations only once the diagnostic behavior is understood.
Check dirty eviction, reset, ROM reload and visibility to other bus masters.

Record incremental ALMs, M10Ks, DSPs, setup and hold slack as subsystems
land. Keep the upstream MiSTer template unchanged. Defer expansion cards,
networking and other Macintosh models until the base machine is stable.
