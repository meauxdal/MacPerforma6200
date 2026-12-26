# Storage

`rtl/storage/storage.sv` holds the F108's ATA interface with the internal hard disk, and the F108's 53C96 with a CD-ROM (ID 3) and two hard disks (IDs 0 and 1). Register addresses and bus behaviour follow MAME's `f108.cpp` and `iosb.cpp`. The SCSI controller, its targets and the CD audio engine are imported from MacLC475_MiSTer `473d7c7` (GPL 2). Each imported file lists its changes at the top. The ATA drive was written for this core.

## Slots

| Index | Image | Suggested `hps_io` slot |
| --- | --- | --- |
| 0 | IDE hard disk | any free slot |
| 1 | CD-ROM, SCSI ID 3 | 4 |
| 2 | SCSI disk, ID 0 | 0 |
| 3 | SCSI disk, ID 1 | 1 |

The index is only this module's order. Main's Mac family serves the CD-ROM on slot 4 and buffers writes on slots 0 and 1, so the top level should map the indices to those slots. `hps_io` needs `WIDE=1`, `BLKSZ=2` and the same clock. Bits 7:0 of a word are the even disk byte, in simulation too. The ATA disk asks for up to 8 blocks at a time, CD audio for 5, everything else for 1.

Images are remembered over a machine reset, so the top level needs no mount replay. A request the platform may already have seen always runs to its end, even through a reset, so no sector is written in part.

## ATA

One drive, device 0. PIO only, with LBA and CHS addressing, up to 8 sectors per block for READ and WRITE MULTIPLE, and capacities up to 128 GB. DMA commands are aborted.

- **No image:** every register reads `FF`. The ROM's ATA Manager (its setup code is at `408848D0`) reads the task file first and gives up at once if it is all ones. Otherwise it soft-resets the drive and polls the status for up to 10 seconds. The image therefore has to be mounted before the ROM gets there.
- **Writes:** good status appears only after the platform has taken the last sector. Main reports no write errors, so a failure on the SD card itself is invisible.
- **Reads:** the guest starts on the first sector while the rest of a transaction arrives. After two commands in sequence, the drive reads ahead.
- **Speed:** with `ata_fast` low, cycles take MAME's bus overhead plus the programmed active and recovery counts, about 3 MB/s with the ROM's settings. With it high, the bench reads 15 MB/s.
- **Interrupt:** `ata_irq` shows in bit 5 of `50F1A101`. MAME also wires it to VIA2 as slot input bit 4.

## SCSI

- **Clock:** everything in `scsi_slow` runs one clock in three, the 25 MHz at which the LC 475 uses it on hardware. `rtl/storage/storage.sdc` gives those paths three clocks and must be part of the project. Without it the timing report is wrong.
- **Turbo window:** each halfword waits for DRQ. After 40 us without it the access ends in a bus error, for reads and writes alike. MAME limits only reads.
- **Slow SD card:** the 40 us do not run while a block transfer is out, up to about 1.3 seconds. The CPU is held meanwhile. MAME does not do this. It comes from the LC 475, where failing such accesses broke transfers on hardware. `SCSI_STALL_HOLDS_FOR_IO=0` gives MAME's behaviour.
- **CD-ROM:** with our Main fork the drive uses its CD windows, including CUE and CHD images and audio. With a stock Main it answers by itself as a one-track data disc, which the LC 475 does not do: there the drive stays off the bus.

## Tests

`bash verilator/storage/run.sh [ata|scsi|storage]` from WSL runs all three parts by default. `scsi` is the Quadra 800's 53C96 bench on the imported file and needs the MacQuadra800_MiSTer and Main_MiSTer checkouts beside this one.

## Size and timing

Synthesis alone (Quartus 17.0, `quartus_map`) estimates 3,939 ALMs, 17 M10Ks and 2 DSP blocks: roughly a third is ATA. The timing estimate before placement leaves 0.86 ns at 75 MHz in the worst corner. A real fit has not been run, and nothing here has been on hardware.
