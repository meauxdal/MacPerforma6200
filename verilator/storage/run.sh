#!/usr/bin/env bash
# Lint and test rtl/storage. Run from Linux or WSL:
#   bash verilator/storage/run.sh [ata|scsi|storage]...
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$HOME/.cache/mac6200/storage"
mkdir -p "$out"
parts=("$@")
(( $# )) || parts=(ata scsi storage)
S=rtl/storage
B=verilator/storage
LINT=(-Wall -Wno-DECLFILENAME)

run_ata() {
    verilator --lint-only "${LINT[@]}" --top-module ata $S/ata.sv $S/ata_disk.sv
    verilator --cc --exe --build -O3 -j 4 "${LINT[@]}" -CFLAGS "-O2 -std=c++17" \
        --top-module ata --Mdir "$out/ata" -o tb_ata \
        $S/ata.sv $S/ata_disk.sv $B/tb_ata.cpp > "$out/ata.build.log" 2>&1 ||
        { tail -30 "$out/ata.build.log"; return 1; }
    local pids=() seed
    timeout 100 "$out/ata/tb_ata" directed & pids+=($!)
    timeout 100 "$out/ata/tb_ata" timing & pids+=($!)
    for seed in 11 12 13 14 15 16; do
        timeout 100 "$out/ata/tb_ata" $seed 250 & pids+=($!)
    done
    for seed in "${pids[@]}"; do wait "$seed"; done
}

# The donor bench on the bare 53C96
run_scsi() { bash $B/donor.sh; }

run_storage() {
    verilator --lint-only "${LINT[@]}" --top-module storage $S/*.sv
    verilator --cc --exe --build -O3 -j 4 "${LINT[@]}" -CFLAGS "-O2 -std=c++17" \
        --top-module storage --Mdir "$out/storage" -o tb_storage \
        $S/*.sv $B/tb_storage.cpp > "$out/storage.build.log" 2>&1 ||
        { tail -30 "$out/storage.build.log"; return 1; }
    local pids=() seed
    for seed in directed windows 31 32 33 34; do
        timeout 100 "$out/storage/tb_storage" $seed 80 & pids+=($!)
    done
    for seed in "${pids[@]}"; do wait "$seed"; done
}

for p in "${parts[@]}"; do
    "run_$p"
    echo "$p: passed"
done
