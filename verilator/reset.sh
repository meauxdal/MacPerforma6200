#!/usr/bin/env bash
# Run from Linux or WSL. The optional ROM argument is a Linux path.
set -euo pipefail
cd_root=$(cd "$(dirname "$0")/.." && pwd)
if (( $# > 2 )) || [[ $# == 2 && $2 != --through-delay ]]; then
    echo "Usage: bash reset.sh [6200.rom [--through-delay]]" >&2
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
cd "$cd_root"
out="$HOME/.cache/mac6200/reset"
mkdir -p "$out"
verilator --lint-only -Wall rtl/machine/capella.sv
iverilog -g2012 -s tb_capella -o "$out/bus" rtl/machine/capella.sv verilator/tb_capella.sv
timeout 5s vvp "$out/bus"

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
echo "Building reset bench in $out"
timeout -k 5s 120s verilator --cc --exe --build -j 2 -fno-case -Wall \
    -Wno-PINCONNECTEMPTY -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-SYMRSVDWORD \
    -Wno-DECLFILENAME --top-module reset_top --Mdir "$out/obj" -CFLAGS "-std=c++17" \
    "${rtl[@]/#/$cpu/}" "$via" rtl/machine/{primetime,capella}.sv verilator/reset_top.sv "$PWD/verilator/reset.cpp" \
    > "$out/build.log" 2>&1 || { rc=$?; tail -20 "$out/build.log"; exit "$rc"; }
timeout 10s "$out/obj/Vreset_top" | tee "$out/synthetic.log"
if (( $# )); then
    trace="$out/firmware.log"
    limit=15s
    if (( $# == 2 )); then trace="$out/handshake.log"; limit=90s; fi
    echo "Saving firmware trace in $trace"
    rc=0
    timeout -k 5s "$limit" "$out/obj/Vreset_top" "$rom" "${@:2}" > "$trace" || rc=$?
    tail -1 "$trace"
    exit "$rc"
fi
