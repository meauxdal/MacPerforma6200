# Macintosh Performa 6200CD for MiSTer

A core for the 75 MHz PowerPC 603 Macintosh of 1995, on the DE10-Nano. It is in early development.

## State

- **On a MiSTer**: boots System 7.5.5 from an IDE disk to the Finder, at the real machine's 75 MHz in test builds (A06), and at 60 MHz with all timing met (A03). Video, sound, keyboard, mouse, SCSI disks, the CD-ROM and the floppy drive work in first tests, and it scores [ten to fourteen times a Quadra 605](docs/performance.md) in Speedometer's native benchmark mix. See the end of [docs/rom.md](docs/rom.md) for what was tried and how to make a disk that starts.
- **CPU timing**: the unmodified CPU reached 66.5 MHz by itself and now reaches about 70. The whole core misses 75 MHz by 2.3 ns; [docs/cpu-timing.md](docs/cpu-timing.md) has the work in progress. `CPU_60MHZ` or `CPU_66MHZ` in the QSF builds at a lower clock.
- **Known problem, low priority**: a reset from the menu does not always bring the machine back, and the core then has to be loaded again (seen on hardware 2026-12-26; cause not confirmed). First suspect: Cuda is not told of the reset. `cuda_link.sv` ties `external_reset_n` high, while the LC 475 this Cuda comes from drives it with the machine's reset, so here its firmware can stay in the middle of a transaction with a VIA that has just been cleared.
- **Untested on hardware**: CD audio, the serial port, a PRAM image.
- **Not there yet**: sound input, the video input.

## The machine

| Part | Source |
| --- | --- |
| PowerPC 603 | [rtl/cpu](rtl/cpu/README.md): Dani Sarfati's DSPPC603, with our timing work on top |
| Capella, the 603 to 68040 bus bridge | [rtl/machine/capella.sv](rtl/machine/capella.sv) |
| PrimeTime III: VIAs, sound, SCC and SWIM II | [rtl/machine](rtl/machine), with the LC 475's chips in [rtl/io](rtl/io/README.md) |
| Cuda and ADB | the LC 475's MCU running Apple's firmware |
| Valkyrie video, 1 MB in DDR3 | [docs/video.md](docs/video.md) |
| F108: IDE and SCSI | [rtl/storage](rtl/storage) |
| Main memory, 8 to 64 MB | [rtl/sdram.sv](rtl/sdram.sv) |

[docs/board.md](docs/board.md) describes the board and [docs/cpu.md](docs/cpu.md) the CPU's origin and tests.

## What you need

- The 4 MB ROM of the 5200/6200 family, `63ABFD3F` ([how to check it](docs/rom.md#identify-the-local-image)), as `games/MacPerforma6200/boot0.rom` on the MiSTer.
- To build: Quartus 17.0 Lite and Cuda's firmware 341S0788 as `local/software/cuda341s0788.hex`, one byte in hex per line.

Neither is included.

## Tests

On Linux or WSL, with Verilator 5:

```sh
bash verilator/unit.sh                 # the board's own benches
bash verilator/video/run.sh            # Valkyrie
bash verilator/storage/run.sh          # IDE and SCSI
bash verilator/cputest.sh full         # the CPU's regression
bash verilator/system.sh CUDA.bin      # builds the whole-machine simulator
```
