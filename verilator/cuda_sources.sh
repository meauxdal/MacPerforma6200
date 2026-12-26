#!/usr/bin/env bash
# Materialize the pinned Cuda RTL from the local LC475 Git object store.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
donor="$root/../MacLC475_MiSTer"
out="${1:-$HOME/.cache/mac6200/reset}/cuda"
rev=874381825054336cb5a2948c8ffce90cdebc2c3c
mkdir -p "$out"
while read -r blob path; do
    dest="$out/${path##*/}"
    if [[ ! -f $dest || $(git hash-object --no-filters "$dest") != "$blob" ]]; then
        tmp=$(mktemp "$out/source.XXXXXX")
        if ! git -C "$donor" show "$rev:$path" > "$tmp" ||
           [[ $(git hash-object --no-filters "$tmp") != "$blob" ]]; then
            rm -f -- "$tmp"
            echo "Expected $path at $rev in $donor" >&2
            exit 1
        fi
        mv -f -- "$tmp" "$dest"
    fi
    printf '%s\n' "$dest"
done <<'SOURCES'
e01f480524657ae7216d9faeb767faa2662534eb rtl/rate_enable.sv
c2761c94129c7984795f5644df6189fdc9a3bda3 rtl/cuda/m68hc05_alu.sv
7b76bccd206b32489bb40d591209bb4a96559349 rtl/cuda/m68hc05_core.sv
4c5b5f28aeb311dc13899bb9b68cea6e662b5187 rtl/cuda/cuda_mcu.sv
e4e141c0f1055f5430797ba70de92c146d00d14d rtl/cuda/cuda_board.sv
SOURCES
