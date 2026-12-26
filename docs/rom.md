# Performa 6200CD firmware bring-up

Use an unmodified, user-supplied 4 MiB big-endian dump. Keep firmware and raw instruction traces out of Git. The reset bench checks the size and SHA-1 before compilation.

## Reproduce the checkpoint

Run on Linux or WSL with Icarus Verilog (tested with 12.0) and the
[CPU baseline tools](cpu.md). The runner fetches the pinned donor sources
on first use. A clean build took about 29 seconds locally.

```sh
bash verilator/reset.sh
bash verilator/reset.sh "/path/to/6200.ROM"
bash verilator/reset.sh "/path/to/6200.ROM" --through-delay
bash verilator/reset.sh "/path/to/6200.ROM" --cuda-checkpoint "/path/to/cuda341s0788.bin"
bash verilator/reset.sh "/path/to/6200.ROM" --cuda-sync "/path/to/cuda341s0788.bin"
bash verilator/reset.sh "/path/to/6200.ROM" --cuda-dfac "/path/to/cuda341s0788.bin"
```

The first command tests both bus interfaces and a synthetic PPC program.
The second adds the fast ROM test (1,024 instructions or 100,000 cycles).
The third runs the firmware delay loop without skipping reads (180,000
instructions or 8.6 million cycles per reset, 90 seconds for both resets).
It took 48 seconds locally with cached binaries. Both firmware tests
compare two cold resets and fail on unexpected stops. Logs under
`~/.cache/mac6200/reset/` include `firmware.log` for the fast run and
`handshake.log` for the longer run. They retain initial events, early
device probes, overlay changes, delay counts and the last 64 events.

The Cuda checkpoint runs the 6200 ROM with a firmware-driven HC05 connected
to VIA1. On a cold start with blank PRAM, Cuda releases host reset after
about 99 million fabric cycles at 75 MHz. The bench waits for that
release and then checks for TREQ falling after the host writes `E8`, counts
eight CB1 rising edges, compares the CB2 byte with the VIA shift register,
and checks that the host reads the resulting IFR bit 2. Two cold resets
are compared within a 180-second wall limit. Its trace is
`~/.cache/mac6200/reset/cuda.log`. The Cuda RTL is pinned to the same LC475
commit as the VIA and is taken from a sibling `MacLC475_MiSTer` checkout
on first use. The runner validates the user-supplied Cuda binary and writes
its byte-per-line hex file in the simulation cache.

`--cuda-sync` checks the first shift before continuing through the
host's `F0` port-B write, TREQ returning high, a second byte, and the ROM
returning success from its synchronization routine. Its trace is
`~/.cache/mac6200/reset/cuda-sync.log`.

`--cuda-dfac` continues to the ROM's first Cuda I²C command. The DFAC II
target acknowledges address byte `DE`, register `0C`, and value `00`.
The test then checks the first return byte at CB2, in the VIA shift
register, and in the host CPU's read at `40304D90`. Both cold resets
matched at 182,852 retired instructions and took 180 seconds locally,
including the build and bench checks. The first return byte was `FF`
on all three observations, with TIP high and the Cuda data pin released.
A separate trial with Cuda 2.40 (341S0060) also acknowledged the write
and produced the same initial `FF` read. A separate synthetic host
asserted TIP after Cuda's attention shift and received the success
reply `01 00 22`. The genuine ROM path keeps TIP high here.
The trace is `~/.cache/mac6200/reset/cuda-dfac.log`
and the two cold resets have a 220-second wall limit.

| Cuda firmware field | Reference value |
|---|---|
| Part and version | `341S0788`, Cuda 2.37 |
| Size | 4,352 bytes |
| SHA-1 | `ec23cc6214c472d61b98964928c40589517a3172` |

[MAME's Cuda BIOS table](https://github.com/mamedev/mame/blob/master/src/mame/apple/cuda.cpp#L354-L368)
lists 2.37 as the default for its V2xx device. The
[Performa 6200 configuration](https://github.com/mamedev/mame/blob/master/src/mame/apple/maccordyceps.cpp#L310-L357)
selects 341S0060 (2.40) for that device.

### Observed on the pinned donor

* Icarus counted 48 beats including error responses, 63 stalled cycles,
  one FIFO push and one pop. Tests cover a stalled reset, interior-word
  line requests, alias reads, RAM boundaries and fault containment.
* Synthetic code retired nine instructions and read back `12AB00AB` from
  RAM and r7 after word, byte and halfword stores. Both traces matched.
* The verified ROM branches from `FFF00100` to `FFF00108`. The first
  four retirements match the image. With no device responses it reached
  the model ID read after 87 retirements. With the provisional ID and
  Capella controls it released the overlay and reached the sound version
  probe after 132. With sound identification enabled, the store at
  `40304728` issued a byte write of `20` to `50F01E00`. The bench checks
  both the retired store and the later VIA1 output latch update.
* After ten VIA1 writes the ROM read `FF` from VIA2 at `50F03E00`.
  The fast test stops after 225 instructions with VIA1 port B reading
  `F8` at PC `40304E98`.
* The long test counts 84,992 reads in the first delay loop. The ROM
  subsequently writes `E8` to `50F00000` and reads it back at PC
  `40304998` after 176,895 instructions. PB4 (TACK) is low and PB3
  (TREQ) remains pulled high in this test mode, isolating the host output.
* With Cuda 2.37, TREQ fell 4,326 fabric cycles after the acknowledged
  `E8` write (57.7 µs at 75 MHz). VIA1 captured `FF` from eight CB1
  rising edges, and the Performa ROM read IFR2 set at PC `403049B4`.
  Two cold resets matched at 177,276 retired instructions. The run
  took 164 seconds locally, including the build and legacy bench checks
  that run before the firmware.
* After the ROM wrote `F0`, TREQ rose and a second eight-edge shift
  delivered `FF`. The ROM saw IFR2 in its word read at `40304A00`
  and returned from synchronization at `40304A30`. Both cold resets
  reached 177,938 retired instructions. The runner took 178 seconds
  with the build and the legacy bench checks.

### Simulation assumptions

The [bridge](../rtl/machine/capella.sv) serializes a line as eight
big-endian words. It passes the physical address to the target, which
masks the ROM offset. A target error or rejected decode latches a stop
until reset. There is no CPU machine-check delivery yet. The test uses
one time-base tick per eight CPU clocks and a synthetic wait pattern.

The [device model](../verilator/diagnostics.h) runs in C++ only. It uses
the provisional model ID below, treats upper-word control writes as
replicated, and tests diagnostic SRAM write gates, tag masks and aliases
independently of firmware. The ROM has yet to test these arrays.
[MAME's IOSB decode](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/iosb.cpp)
maps the sound and VIA1 accesses. The [PrimeTime III ASC model](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/devices/sound/asc.cpp)
supplies version `BB` and a provisional volume of `EE`. Only these two
audio registers are modeled. See [VIA assumptions](board.md#via-integration).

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

## Bounded first trace

1. Test aliases with synthetic address markers. Confirm that `FFF00100`, `FF300100` and `40300100` all return the same big-endian instruction at ROM offset `300100`.
2. With the identified dump, compare a short reset disassembly to retired PCs and instructions. Log physical transactions separately, including cycle, width, byte enables, direction, data, acknowledgement and overlay changes. Record exceptions with SRR0, SRR1 and MSR.
3. Stop at the first unimplemented access, unexpected exception, 1,024 retired instructions or 100,000 cycles, whichever comes first. Save the stop reason and last 64 events. Repeat from cold reset and compare. Advance the bound only for an identified next checkpoint.
4. Compare divergent accesses with the pinned MAME driver. Track the overlay switch, Capella probes and model ID as independent milestones until their ordering is observed.

## Board revision

[Apple's developer note](https://leopard-adc.pepas.com/documentation/Hardware/Developer_Notes/Macintosh_CPUs-PPC_Desktop/PPC_5200_6200.pdf#page=30) describes PrimeTime II. [MAME's driver notes](https://github.com/mamedev/mame/blob/163c0f30944484b8689670514e2d4e06ffbf1f40/src/mame/apple/maccordyceps.cpp#L20-L38) report PrimeTime III (343S1189, 16-bit audio) on a measured 6200CD. Prefer III as the working hypothesis. The driver reports Finder boots from ATA disk and SCSI CD but retains the `MACHINE_NOT_WORKING` flag. SCSI hard disk boot remains unverified.
