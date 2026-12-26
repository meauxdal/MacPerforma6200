#!/usr/bin/env bash
# Run from Linux or WSL. The optional ROM argument is a Linux path.
set -euo pipefail
cd_root=$(cd "$(dirname "$0")/.." && pwd)
if (( $# > 1 )); then echo "Usage: bash reset.sh [6200.rom]" >&2; exit 2; fi
if (( $# )); then
    rom=$(realpath -- "$1")
    if [[ ! -f $rom || $(stat -c %s "$rom") != 4194304 ||
          $(sha1sum < "$rom") != '0b34d7c692594695b39719c3bf21808985f89f2c  -' ]]; then
        echo "Expected the 4 MiB 077D.26F1 image documented in docs/rom.md" >&2
        exit 2
    fi
fi
cd "$cd_root"
out="$HOME/.cache/mac6200/reset"
mkdir -p "$out"
verilator --lint-only -Wall rtl/machine/capella.sv
iverilog -g2012 -s tb_capella -o "$out/bus" rtl/machine/capella.sv verilator/tb_capella.sv
timeout 5s vvp "$out/bus"

cpu=$(bash verilator/baseline.sh source)
mapfile -t rtl < <(grep -o 'DSPPC603[A-Za-z0-9_]*\.sv' "$cpu/DSPPC603.qip")
echo "Building reset bench in $out"
timeout -k 5s 120s verilator --cc --exe --build -j 2 -fno-case -Wall \
    -Wno-PINCONNECTEMPTY -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-SYMRSVDWORD \
    -Wno-DECLFILENAME --top-module reset_top --Mdir "$out/obj" -CFLAGS "-std=c++17" \
    "${rtl[@]/#/$cpu/}" rtl/machine/capella.sv verilator/reset_top.sv "$PWD/verilator/reset.cpp" \
    > "$out/build.log" 2>&1 || { rc=$?; tail -20 "$out/build.log"; exit "$rc"; }
timeout 10s "$out/obj/Vreset_top" | tee "$out/synthetic.log"
if (( $# )); then
    echo "Saving firmware trace in $out/firmware.log"
    rc=0
    timeout 15s "$out/obj/Vreset_top" "$rom" > "$out/firmware.log" || rc=$?
    tail -1 "$out/firmware.log"
    exit "$rc"
fi
