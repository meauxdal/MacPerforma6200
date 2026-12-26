# DSPPC603

Dani Sarfati's PowerPC 603 core, first imported byte for byte from [ApplePippin_MiSTer 28803d10](https://github.com/danifunker/ApplePippin_MiSTer/tree/28803d10c93b9937a6606fa1f73449a871bb0c1a/rtl/DSPPC603) (2026-10-25). The package header licenses it under the GPL, version 2 or later. The import is its own commit, so `git diff <import commit> -- rtl/cpu` shows everything changed here.

It is no longer unmodified. The timing work, its results and what it does to cycle counts are in [docs/cpu-timing.md](../../docs/cpu-timing.md). Every change has to pass `bash verilator/cputest.sh` and `bash syn/elab.sh`.
