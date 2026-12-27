# Performa 6200CD firmware bring-up

Use an unmodified, user-supplied 4 MiB dump. Keep firmware and traces out of Git.

## Run it

`bash verilator/system.sh CUDA.bin` builds a simulator of the complete machine and prints its path. Run it from its own directory:

```sh
cd ~/.cache/mac6200/system
obj/system --rom 6200.ROM --ms 1000 --io io.txt --frame shot --every-ms 500
obj/system --rom 6200.ROM --ms 1000 --save a.bin       # continue later with --load a.bin
obj/system --rom 6200.ROM --ms 1000 --disk disk.hda --pc pc.txt --from-ms 900
```

Times count from the CPU's release. Cuda takes a second and a half to release it on a cold start; in simulation its clock runs sixteen times faster until then. A simulated second takes four to five minutes.

## Compare it with MAME

MAME's 6200 driver is the reference. It boots the ROM to the flashing question mark in under ten seconds of machine time, and to the Finder from an IDE disk. The driver is newer than MAME 0.289, so it has to be built from source (`SUBTARGET=perf6200 SOURCES=src/mame/apple/maccordyceps.cpp`), and a small local patch in its `machine_start` logs every access to `50000000–53FFFFFF`, the board ID and the expansion space.

`verilator/iodiff.py MAME.txt OURS.txt` lines the two traces up. It leaves out what differs between any two machines: polled reads, timers and interrupt flags. Start both with a blank PRAM, or the ROM takes another path: it reads the chime's volume from an initialized one.

| Milestone | Result |
| --- | --- |
| Capella reset, sound chip probe, both VIAs | the same accesses |
| Cuda handshake, first I²C write to DFAC II, PRAM read | the same packets and replies |
| Startup chime | the same samples, written at the same pace |

## Identify the local image

| Field | Reference value |
|---|---|
| Firmware version | `077D.26F1` |
| Boot identifier | `Boot Cordyceps 6` |
| Apple checksum | `63ABFD3F` |
| Whole-file CRC32 | `2F47A6EA` |
| Whole-file SHA-1 | `0b34d7c692594695b39719c3bf21808985f89f2c` |

[DingusPPC's identity table](https://github.com/dingusdev/dingusppc/blob/82aa59be4a51fd1c891925433d8afe2f6477fb49/machines/romidentity.cpp#L81-L96) associates the ROM with several models. [MAME's ROM definition](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/maccordyceps.cpp#L418-L431) supplies the file hashes. Check size and `Get-FileHash -Algorithm SHA1` before using this baseline. Investigate a mismatch as a possible alternate revision or dump layout.

## First physical decoder

These are emulator-derived test expectations. Hardware confirmation remains open. Use [MAME's PowerPC reset PC](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/devices/cpu/powerpc/ppccom.cpp#L1374) and [6200 map](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/maccordyceps.cpp#L265-L298) to drive the donor's [reset_pc input](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/rtl/DSPPC603/DSPPC603.sv#L129).

| Physical address | Expected behavior |
|---|---|
| `FFF00100` | Reset PC. First instruction comes from ROM byte offset `300100`. |
| `FF000000–FFFFFFFF`, `40000000–4FFFFFFF` | Both mirror the 4 MiB ROM. Use address bits 21 through 0. |
| `41000000–410FFFFF` | Read ROM and release the F108 overlay. Check the first subsequent low RAM access. |
| `51000000–510FFFFF`, `52000000–520FFFFF` | Capella cache data and tag windows respectively, mirrored every 256 KiB. |
| `53000007/0F/17/1F/27` | Capella reset candidate, control A/B, interrupt acknowledge and inverted IPL. Preserve byte lanes. |
| `5FFFFFFC` | Board ID. MAME configures `A55A2250` but its header lists `3250` among the 6200 IDs. Verify against firmware branches or hardware. |

The [overlay read tap](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/maccordyceps.cpp#L146-L155) and [F108 implementation](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/f108.cpp#L140-L168) leave low memory unmapped while the overlay is active if F108 has no ROM pointer. Log early low accesses before assuming a Quadra-style ROM at zero.

Give [Capella](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/capella.cpp) priority over broad I/O aliases. Even with L2 acceleration bypassed, retain diagnostic data and tag storage in simulation. Test the control write gates and high/low word replication against observed probes.

## Board revision

[Apple's developer note](https://leopard-adc.pepas.com/documentation/Hardware/Developer_Notes/Macintosh_CPUs-PPC_Desktop/PPC_5200_6200.pdf#page=30) describes PrimeTime II. [MAME's driver notes](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/maccordyceps.cpp#L20-L38) report PrimeTime III (343S1189, 16-bit audio) on a measured 6200CD. Prefer III as the working hypothesis. The driver reports Finder boots from ATA disk and SCSI CD but retains the `MACHINE_NOT_WORKING` flag. SCSI hard disk boot remains unverified.

## On hardware

**2026-12-26, build A00 (60 MHz, commit 3bdd518):** the DE10-Nano plays the startup chime and then the failure chime, as the simulation of the same commit did: a VIA2 write came back as a bus error (fixed in 1eb3fbc). The build meets all timing at 33,399 ALMs (80 %) and 279 RAM blocks.

**2026-12-26, build A01 (60 MHz, commit 0158854):** without a disk it reaches the blinking floppy icon. With a System 7.5.5 IDE disk it starts to the Finder in about 40 seconds from the core's load, in color at 640×480, with the right time. Mouse, keyboard, menus and windows work, and "About This Macintosh" reports a Power Macintosh with 8,192K.

The same build mounted four drives at once: the IDE disk, a SCSI disk (Mac OS rebuilt its desktop file on it), a CD-ROM from a CUE image and a 1.44 MB floppy. A hard restart brought up the "not shut down properly" notice, so writes to the IDE disk persist. Speedometer 4.02 runs its native tests and names the CPU a PPC603; [performance.md](performance.md) has the scores.

### A disk that starts from IDE

The ROM takes its IDE driver from the disk, and images made for SCSI Macs have none. The test disk joins the partition map and the `Apple_Driver_ATA` partitions of a Mac OS 9.2.2 image with the HFS partition of a System 7.5.5 one. The same image starts in MAME.

**2026-12-26, builds A02 and A03 (60 MHz):** A02 has the reworked CPU, A03 also the second-level cache. Both start with all four drives. A02 ran idle for 16 minutes after its benchmarks and kept the time. A03 also starts with 64 MB of memory and with the 16-inch monitor at 832×624.

A-10 Attack! 1.1 starts from its CD on A03 as far as its registration dialog.

**Build A04 (66.67 MHz)** stayed black: a 16-bit millisecond counter in the PRAM host never expired above 65.5 MHz, so the machine was held in reset. Fixed in d0d9089; use A03 or anything after A04.

More on A03: with "Floppy write" on, a folder made and named on the 1.44 MB floppy was in the image file after Put Away. The machine then stood for three hours and twenty minutes with a menu held open, and still answered and kept the time. Restart from the Finder's Special menu shuts down cleanly and comes back to the Finder. Left to try: Shut Down, CD audio, the serial port, NMI and a PRAM image.

**Build A05 (66.67 MHz, commit b9b9966)** starts to the Finder with all four drives and finishes the benchmarks. It misses setup by 0.688 ns in the CPU at the worst corner, so treat it as a test build; A03 at 60 MHz meets all timing.

**Build A06 (75 MHz, commit 7d69df2)** is the first at the real machine's clock. It starts to the Finder with all four drives and finishes the benchmarks. It misses setup by 2.290 ns at the worst corner, so it is a test build.

**Build A11 (75 MHz, commit af51661)** starts to the Finder with the IDE and SCSI disks. The A-10 CD does not mount: as the Finder starts it reports "Disk initialization failed because the disk is locked!" without a key pressed. A09 shows the same notice; A03 started from that CD.

### Shut Down and the menu's reset

Up to A11, Shut Down in the Finder left a black screen that no reset from the menu could end, "Clear PRAM and reset" included; only loading the core again did. It happened on both MiSTers.

**Cause:** the 6200 has soft power. For the Mac's power-off command (`$0A`, handler `$1872` in 341S0788) Cuda pulls PA0 low, which switches the main supply off, and waits for the 5 V on PB0 to go away. The core had the LC 475's wiring, where the power is always there and PA0 cannot be driven, so Cuda went round its power-off routine (`$1173`) and never reset the Mac. A menu reset does not restart Cuda, so the ROM then polled a Cuda that did not answer. In simulation on f1861c6 the ROM got through 51 lines of device accesses in the 250 ms after such a reset, against 25,756 in a cold start.

**Fix:** `cuda_board.sv` models the supply that PA0 switches. After Shut Down, Cuda holds the Mac in reset, and keeps the time. The menu's reset is also the power key: `cuda_link.sv` holds it down until the power is on, so a Cuda that is running never sees it. The Mac starts about 1.1 to 1.5 seconds after the reset. PA4 now reads low, because high would start the Mac again by itself. The keyboard's own power key does not turn it on yet.

`verilator/tb_cuda_off.sh` tests Cuda alone, and an `off` case of `system --resets` the whole machine, which then repeats a cold start's accesses. Both enter the power-off command in Cuda's firmware; Mac OS itself has not been shut down in simulation, and the fix is untested on hardware.

Resets of a running Mac were tried earlier, before Shut Down was found to be the trigger. `system --resets FILE` (`verilator/system.cpp`) forks the running machine for each case: 14 resets in the ROM's first 240 ms, some inside Cuda exchanges, all came back, and every register compared as after a cold start but for data, clock dividers and the drives' idle values.

**128 menu resets on hardware all came back** (2026-12-27, the living room MiSTer, 64 MB, copies of the IDE and SCSI disks, the A-10 CD). `scripts/reset_loop.py` presses the keys on the MiSTer and checks the frame buffer and the scaler's picture:

| Build | Monitor | Resets | Failed |
| --- | --- | --- | --- |
| A09 | 13-inch | 39 | 0 |
| A09 | 16-inch | 30 | 0 |
| A10 | 13-inch | 31 | 0 |
| A11 | 13-inch | 28 | 0 |

They came at random moments from the ROM's start to the running Finder. At 16-inch every reset moves the dot clock's PLL to 30.24 MHz and back. The first 41 on A09 checked the frame buffer and that frames arrived, not the picture's contents. So neither Mac OS running, nor the PLL, nor A10's timing misses make it fail often on this machine. None of them came after a Shut Down.

A black screen with a working OSD does not say whether the Mac stopped or only its picture is missing, since the scaler shows the OSD without a picture from the core. Listen for the startup chime, and in the failed state read the frame buffer over SSH (1 MB of DDR3 at `28000000`): if the ROM has drawn there, the CPU runs and the fault is in the video path. A reset does change the rate, back to 30.24 MHz, whenever the Mac had set another.
