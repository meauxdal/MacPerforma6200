# PowerPC 603 bring-up

Use Dani Sarfati's [ApplePippin_MiSTer snapshot](https://github.com/danifunker/ApplePippin_MiSTer/commit/28803d10c93b9937a6606fa1f73449a871bb0c1a) at `28803d10c93b9937a6606fa1f73449a871bb0c1a` as the candidate donor. Its [import notes](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/docs/cpu_import.md) trace the CPU to MacPPC7300's DSPPC604 at `21ba191`. Keep the 603 changes and test harness together. Tests run against an external checkout. No donor RTL or vector files are vendored here.

## Reproduce the ROM-free baseline

From the repository root on Linux or WSL, run [baseline.sh](../verilator/baseline.sh).
The first run fetches the pinned Pippin CPU and benches plus the
[DingusPPC reference](https://github.com/dingusdev/dingusppc/commit/3f070249f2da8f1b951751da427fa1743f2e507d).
It runs upstream build scripts with two compiler jobs. No Mac firmware is required.

```sh
bash verilator/baseline.sh           # lint, FMADD, vectors, quick pipeline, CDC
bash verilator/baseline.sh vectors   # lint and execution units only
bash verilator/baseline.sh pipeline  # quick pipeline and CDC only
bash verilator/baseline.sh full      # 20-seed pipeline and CDC only
```

The script checks donor revisions and working trees. Sources, binaries,
per-stage logs and corresponding `*.log.exit` files live under
`~/.cache/mac6200/28803d10/`. Exit 124 indicates an inconclusive timeout.
Run one instance at a time. Use a fresh cache after a toolchain change.

## Observed results

WSL with Verilator 5.032, GNU Make 4.4.1, GCC 15.2 and Python 3.14.4.
The [upstream Makefile](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/verilator/Makefile)
defaults to 604. Always select 603 explicitly. Default Verilator case
expansion produced two 46 MiB C++ files and compilation exceeded 120 s.
Using `-fno-case` left the donor source unchanged and reduced a clean
FMADD build and run to 18–24 s. All three lint targets passed.

| Check | Result |
|---|---|
| FMADD subset | 2,600 matches |
| Execution units | 11,524 integer, 64,013 floating-point and 132 undefined divide matches, zero mismatches |
| Quick pipeline | 44 checks passed, 214,387 random instructions compared, 35 s with cached binaries |
| Full pipeline | 82 checks passed, 1,071,375 random instructions compared, 57 s with cached binaries |
| Additional memory crossing | 5,000 replies, zero errors, final memory matched at 13,334 ps CPU and 10,000 ps memory periods with 30% stalls |

The [vector bench](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/verilator/sim_main.cpp)
classifies 1,007 integer and 2,948 floating-point rows as unimplemented
at the execution-unit boundary. The [pipeline suite](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/verilator/run_core.py)
runs the CSV as programs, including memory operations, and separately
tests snoops, exceptions, interrupts, translation and random lockstep.
The original 79,624 rows came from a Performa 6300CD with a 603e.
These checks establish a functional donor baseline. The 6200 PVR revision,
board behavior, physical clock crossing and 75 MHz timing still need validation.

## Import boundary

* Preserve the [QIP](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/rtl/DSPPC603/DSPPC603.qip) and its 17 SystemVerilog files in order, package first. The Makefile also reads the Pippin machine QIP during parsing. Remove that dependency from a CPU-only harness.
* The [package header](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/rtl/DSPPC603/DSPPC603_pkg.sv) specifies GPL-2.0-or-later. The [7300 donor](https://github.com/danifunker/MacPPC7300_MiSTer/blob/21ba191/LICENSE) carries GPL v2 text. Preserve notices and provenance, and check coverage of unmarked files, test code and vector data before redistribution. Keep the original checkout available for external tests.

## 6200 integration tests

* Start with the [CPU defaults](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/rtl/DSPPC603/DSPPC603.sv) for two 8 KiB, two-way L1 caches. Treat `PVR=0x00030100` as provisional. Drive `reset_pc`, level-sensitive `ext_irq` and single-cycle `tb_tick` from the board model. Verify decrementer cadence independently of memory stalls.
* The CPU exports one outstanding request held through acknowledgment. A 32-byte line starts at bits 255–224, a single word occupies bits 31–0, and `mem_addr` omits bits 1–0. Check line ordering, byte enables, delayed acknowledgments and exactly one side effect per MMIO access before connecting devices. Model Capella at this transaction boundary.
* Exercise software TLB misses, page-crossing misalignment and cache-inhibited I/O before trusting ROM progress. [Upstream limitations](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/README.md) include a missing alignment exception and roughly 63 MHz worst-case timing in the Pippin. At 75 MHz the period is 13.33 ns. Measure our own paths before splitting translation from cache lookup, then compare cycles per workload and replay regressions.
