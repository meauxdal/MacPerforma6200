#!/usr/bin/env bash
# Run from Linux or WSL. ROM arguments are Linux paths.
set -euo pipefail
cd_root=$(cd "$(dirname "$0")/.." && pwd)
if ! { (( $# <= 1 )) || [[ $# == 2 && $2 == --through-delay ]] ||
       [[ $# == 3 && ( $2 == --cuda-checkpoint || $2 == --cuda-sync || $2 == --cuda-dfac ) ]]; }; then
    echo "Usage: bash reset.sh [6200.rom [--through-delay | {--cuda-checkpoint|--cuda-sync|--cuda-dfac} cuda341s0788.bin]]" >&2
    exit 2
fi
if (( $# )); then
    rom=$(realpath -- "$1")
    if [[ ! -f $rom || $(stat -c %s "$rom") != 4194304 ||
          $(sha1sum < "$rom") != '0b34d7c692594695b39719c3bf21808985f89f2c  -' ]]; then
        echo "Expected the 4 MiB 077D.26F1 image documented in docs/rom.md" >&2
        exit 2
    fi
fi
if (( $# == 3 )); then
    cuda_bin=$(realpath -- "$3")
    if [[ ! -f $cuda_bin || $(stat -c %s "$cuda_bin") != 4352 ||
          $(sha1sum < "$cuda_bin") != 'ec23cc6214c472d61b98964928c40589517a3172  -' ]]; then
        echo "Expected the 4352-byte Cuda 2.37 (341S0788) image documented in docs/rom.md" >&2
        exit 2
    fi
fi
cd "$cd_root"
out="$HOME/.cache/mac6200/reset"
mkdir -p "$out"
verilator --lint-only -Wall rtl/machine/capella.sv
iverilog -g2012 -s tb_capella -o "$out/bus" rtl/machine/capella.sv verilator/tb_capella.sv
timeout 5s vvp "$out/bus"
iverilog -g2012 -s tb_dfac2_i2c -o "$out/dfac" rtl/machine/dfac2_i2c.sv verilator/tb_dfac2_i2c.sv
timeout 5s vvp "$out/dfac"

# Use the same unmodified VIA as the local LC475, without depending on
# that working tree or adding third-party RTL to the project.
rev=874381825054336cb5a2948c8ffce90cdebc2c3c
via="$out/via6522.sv"
if [[ ! -f $via ]]; then
    if ! git -C ../MacLC475_MiSTer show "$rev:rtl/via6522.sv" > "$via.tmp" 2>/dev/null; then
        curl -fsSL --max-time 20 "https://raw.githubusercontent.com/meauxdal/MacLC475_MiSTer/$rev/rtl/via6522.sv" -o "$via.tmp"
    fi
    mv "$via.tmp" "$via"
fi
[[ $(git hash-object --no-filters "$via") == cac8ca8d37d903eb58a919a4353ca18921d425cd ]] ||
    { echo "Unexpected VIA source in $via" >&2; exit 1; }
iverilog -g2012 -s tb_primetime -o "$out/via" "$via" rtl/machine/primetime.sv verilator/tb_primetime.sv
timeout 5s vvp "$out/via"

cpu=$(bash verilator/baseline.sh source)
mapfile -t rtl < <(grep -o 'DSPPC603[A-Za-z0-9_]*\.sv' "$cpu/DSPPC603.qip")
cuda_rtl=()
obj="$out/obj"
build_log="$out/build.log"
synthetic_log="$out/synthetic.log"
if (( $# == 3 )); then
    cuda_sources=$(bash verilator/cuda_sources.sh "$out")
    mapfile -t cuda_rtl <<< "$cuda_sources"
    cuda_rtl+=(+define+RESET_WITH_CUDA verilator/cuda.vlt rtl/machine/{cuda_link,dfac2_i2c}.sv)
    obj="$out/obj_cuda"
    build_log="$out/cuda-build.log"
    synthetic_log="$out/cuda-synthetic.log"
    od -v -An -tx1 "$cuda_bin" | awk '{ for (i = 1; i <= NF; ++i) print $i }' > "$out/cuda341s0788.hex"
fi
echo "Building reset bench in $out"
timeout -k 5s 120s verilator --cc --exe --build -j 2 -fno-case -Wall \
    -Wno-PINCONNECTEMPTY -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-SYMRSVDWORD \
    -Wno-DECLFILENAME --top-module reset_top --Mdir "$obj" -CFLAGS "-std=c++17" \
    "${rtl[@]/#/$cpu/}" "$via" rtl/machine/{primetime,capella}.sv "${cuda_rtl[@]}" \
    verilator/reset_top.sv "$PWD/verilator/reset.cpp" \
    > "$build_log" 2>&1 || { rc=$?; tail -20 "$build_log"; exit "$rc"; }
cd "$out"
timeout 10s "$obj/Vreset_top" | tee "$synthetic_log"
if (( $# )); then
    trace="$out/firmware.log"
    limit=15s
    mode=()
    if (( $# == 2 )); then trace="$out/handshake.log"; limit=90s; mode=("$2"); fi
    if (( $# == 3 )); then trace="$out/cuda.log"; limit=180s; mode=("$2"); fi
    if (( $# == 3 )) && [[ $2 == --cuda-sync ]]; then trace="$out/cuda-sync.log"; fi
    if (( $# == 3 )) && [[ $2 == --cuda-dfac ]]; then trace="$out/cuda-dfac.log"; limit=220s; fi
    echo "Saving firmware trace in $trace"
    rc=0
    timeout -k 5s "$limit" "$obj/Vreset_top" "$rom" "${mode[@]}" > "$trace" || rc=$?
    tail -1 "$trace"
    exit "$rc"
fi
