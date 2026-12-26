# PowerPC 603 bring-up

Use Dani Sarfati's [ApplePippin_MiSTer snapshot](https://github.com/danifunker/ApplePippin_MiSTer/commit/28803d10c93b9937a6606fa1f73449a871bb0c1a) at `28803d10c93b9937a6606fa1f73449a871bb0c1a` as the candidate donor. Its [import notes](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/docs/cpu_import.md) trace the CPU to MacPPC7300's DSPPC604 at `21ba191`. Keep the 603 changes and test harness together. No donor files have been imported or tested here.

## First checks without a Mac ROM

Work from the pinned upstream checkout on Linux or WSL. The [Makefile](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/verilator/Makefile) defaults to **604**, so select 603 explicitly. Keep the generated model separate from other checkouts. Run each step individually and record tool versions, elapsed time, exit status and any mismatches. The timeouts below are initial limits, not runtime estimates. A timeout is inconclusive.

```sh
export PIPPIN_BUILD="$PWD/.bench-6200" VJOBS=2
timeout 30s make -C verilator CPU=603 BUILD="$PIPPIN_BUILD/cpu603" lint
timeout 120s python3 verilator/run.py --cpu 603 --name FMADD
timeout 60s python3 verilator/run.py --cpu 603
```

The [vector runner](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/verilator/run.py) needs `vector_dut.sv`, `sim_main.cpp`, the Makefile and `cputest/runs/results_603e_6300_run1.csv`. Verify the filtered run executes nonzero vectors. The [historical baseline](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/docs/DSPPC603_notes.md) reports 11,524 integer, 64,013 floating-point and 132 undefined divide matches. The 3,955 remaining rows require the pipeline. These data came from a **6300CD with a 603e**, so they cannot validate 6200-specific cache geometry or PVR revision.

Next, provision the DingusPPC reference (upstream used `3f070249`) and set `DINGUS` to its source tree. Even [run_core.py](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/verilator/run_core.py) with `--cpu 603 --quick` builds the reference through `verilator/ref/`. Measure that run before scheduling the full suite with wait states, snoops, exceptions and lockstep comparison. Repeat these checks after extraction before changing CPU logic.

## Import boundary

* Preserve the [QIP](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/rtl/DSPPC603/DSPPC603.qip) and its 17 SystemVerilog files in order, package first. The Makefile also reads the Pippin machine QIP during parsing. Remove that dependency from a CPU-only harness.
* The [package header](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/rtl/DSPPC603/DSPPC603_pkg.sv) specifies GPL-2.0-or-later. The [7300 donor](https://github.com/danifunker/MacPPC7300_MiSTer/blob/21ba191/LICENSE) carries GPL v2 text. Preserve notices and provenance, and check coverage of unmarked files, test code and vector data before redistribution. Keep the original checkout available for external tests.

## 6200 integration tests

* Start with the [CPU defaults](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/rtl/DSPPC603/DSPPC603.sv) for two 8 KiB, two-way L1 caches. Treat `PVR=0x00030100` as provisional. Drive `reset_pc`, level-sensitive `ext_irq` and single-cycle `tb_tick` from the board model. Verify decrementer cadence independently of memory stalls.
* The CPU exports one outstanding request held through acknowledgment. A 32-byte line starts at bits 255–224, a single word occupies bits 31–0, and `mem_addr` omits bits 1–0. Check line ordering, byte enables, delayed acknowledgments and exactly one side effect per MMIO access before connecting devices. Model Capella at this transaction boundary.
* Exercise software TLB misses, page-crossing misalignment and cache-inhibited I/O before trusting ROM progress. [Upstream limitations](https://github.com/danifunker/ApplePippin_MiSTer/blob/28803d10c93b9937a6606fa1f73449a871bb0c1a/README.md) include a missing alignment exception and roughly 63 MHz worst-case timing in the Pippin. At 75 MHz the period is 13.33 ns. Measure our own paths before splitting translation from cache lookup, then compare cycles per workload and replay regressions.
