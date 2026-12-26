#!/usr/bin/env bash
# Build the whole-machine simulator. Linux or WSL.
# Usage: bash verilator/system.sh CUDA.bin [BUILD_NAME]; prints the binary's
# path. The sound chip runs 16 times too fast, which shortens the startup
# chime; set REAL_SOUND=1 to keep its real pace. Run it from its own directory, where Cuda's hex image lies.
set -euo pipefail
cd "$(dirname "$0")/.."
cuda=$(realpath -- "$1") name=${2:-system}
out="$HOME/.cache/mac6200/$name"
mkdir -p "$out"
od -v -An -tx1 "$cuda" | awk '{ for (i = 1; i <= NF; ++i) print $i }' > "$out/cuda341s0788.hex"
mapfile -t cpu < <(grep -o 'DSPPC603[A-Za-z0-9_]*\.sv' rtl/cpu/DSPPC603.qip | sed 's,^,rtl/cpu/,')
mapfile -t extra < <([[ -f verilator/system.f ]] && cat verilator/system.f)
fast_sound=+define+SIM_FAST_SOUND
[[ -z ${REAL_SOUND:-} ]] || fast_sound=+define+SIM_REAL_SOUND
verilator --cc --exe --build -j 10 -O3 --x-assign fast --x-initial fast --noassert --savable \
    ${THREADS:+--threads "$THREADS"} \
    +define+SIM_SKIP_HOLD $fast_sound ${PROFILE:+--prof-cfuncs -LDFLAGS -pg -CFLAGS -pg} \
    -fno-case -Wno-fatal -Wno-WIDTH -Wno-TIMESCALEMOD -Wno-SYMRSVDWORD -Wno-PINCONNECTEMPTY \
    --top-module sim_top --Mdir "$out/obj" -o system \
    -CFLAGS "-O3 -march=native -std=c++17" -MAKEFLAGS "OPT_FAST=-O3 OPT_SLOW=-O1" \
    "${cpu[@]}" -f rtl/machine/machine.f "${extra[@]}" verilator/sim_top.sv "$PWD/verilator/system.cpp" \
    > "$out/build.log" 2>&1 || { grep -E '%Error|error:' "$out/build.log" | head -20; exit 1; }
echo "$out/obj/system"
