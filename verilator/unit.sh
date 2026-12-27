#!/usr/bin/env bash
# Run the board's unit benches in parallel. Linux or WSL, Verilator 5.
# Usage: bash verilator/unit.sh [BENCH...]
set -uo pipefail
cd "$(dirname "$0")/.."
out="$HOME/.cache/mac6200/unit"
mkdir -p "$out"
io="rtl/io/rate_enable.sv rtl/io/via6522.sv"
declare -A sources=(
    [tb_asc_pt3]="rtl/machine/asc_pt3.sv $io"
    [tb_io_block]="rtl/machine/io_block.sv rtl/machine/asc_pt3.sv rtl/io/se30_scc.v rtl/io/se30_scc_chan.v $io"
    [tb_capella]="rtl/machine/capella.sv"
    [tb_primetime]="rtl/machine/primetime.sv $io"
    [tb_sdram]="rtl/sdram.sv"
    [tb_l2_cache]="rtl/machine/l2_cache.sv"
    [tb_rates]="rtl/io/adb_device.sv rtl/io/se30_adb_dev.v rtl/host/cuda_pram_host.sv"
    [tb_dfac2_i2c]="rtl/machine/dfac2_i2c.sv"
)
run() {
    local tb=$1
    # shellcheck disable=SC2086
    verilator --binary --timing -j 2 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
        -Wno-UNUSEDSIGNAL -Wno-PINCONNECTEMPTY -Wno-BLKSEQ -Wno-WIDTH \
        --top-module "$tb" --Mdir "$out/$tb" ${sources[$tb]} "verilator/$tb.sv" \
        > "$out/$tb.build.log" 2>&1 || { grep -E '%Error' "$out/$tb.build.log" | head; return 1; }
    timeout 60 "$out/$tb/V$tb" > "$out/$tb.log" 2>&1
}
names=("$@")
(( $# )) || names=("${!sources[@]}")
pids=()
for tb in "${names[@]}"; do run "$tb" & pids+=($!); done
rc=0
for i in "${!names[@]}"; do
    if wait "${pids[$i]}"; then echo "pass ${names[$i]}"
    else rc=1; echo "FAIL ${names[$i]}"; tail -8 "$out/${names[$i]}.log" 2>/dev/null; fi
done
exit "$rc"
