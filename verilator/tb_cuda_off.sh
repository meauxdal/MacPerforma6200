#!/usr/bin/env bash
# Run tb_cuda_off.sv, about 15 seconds. Linux or WSL, Verilator 5.
# Usage: bash verilator/tb_cuda_off.sh CUDA.bin (341S0788)
set -euo pipefail
cuda=$(realpath -- "$1")
cd "$(dirname "$0")/.."
r=$PWD out="$HOME/.cache/mac6200/unit/tb_cuda_off"
mkdir -p "$out"
cd "$out"
od -v -An -tx1 "$cuda" | awk '{ for (i = 1; i <= NF; ++i) print $i }' > cuda341s0788.hex
verilator --binary --timing -O3 -j 8 -Wno-fatal -Wno-lint -Wno-WIDTH -Wno-style \
    --top-module tb_cuda_off --Mdir obj "$r"/verilator/tb_cuda_off.sv \
    "$r"/rtl/machine/cuda_link.sv "$r"/rtl/io/cuda/*.sv "$r"/rtl/io/adb_device.sv \
    "$r"/rtl/io/se30_adb_dev.v "$r"/rtl/io/rate_enable.sv \
    > build.log 2>&1 || { grep Error build.log | head; exit 1; }
timeout 100 ./obj/Vtb_cuda_off | tee run.log
grep -q '^pass$' run.log
