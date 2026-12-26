#!/usr/bin/env bash
# Run upstream DSPPC603 tests in an isolated Linux/WSL cache. No ROM needed.
set -euo pipefail
cpu=28803d10c93b9937a6606fa1f73449a871bb0c1a
ref=3f070249f2da8f1b951751da427fa1743f2e507d
root="$HOME/.cache/mac6200/${cpu:0:8}"
case ${1:-all} in
    all|vectors|pipeline|full|source) stage=${1:-all} ;;
    *) echo "Usage: bash baseline.sh [all|vectors|pipeline|full|source]" >&2; exit 2 ;;
esac
mkdir -p "$root"
cd "$root"

checkout() {
    local dir=$1 repo=$2 rev=$3 tmp
    if [[ ! -e $dir ]]; then
        tmp=$(mktemp -d "$dir.XXXXXXXX")
        git init -q "$tmp"
        git -C "$tmp" remote add origin "https://github.com/$repo.git"
        timeout 45s git -C "$tmp" fetch --depth=1 --filter=blob:none origin "$rev"
        if [[ $dir == pippin ]]; then
            git -C "$tmp" sparse-checkout set --no-cone /rtl/DSPPC603/ \
                /rtl/machine/Pippin_machine.qip /cputest/runs/results_603e_6300_run1.csv \
                /verilator/{Makefile,run.py,run_core.py,vector_dut.sv,sim_main.cpp,ref/,progs.py,fpmodel.py,perf.py,core_main.cpp,cdc_main.cpp}
        fi
        timeout 45s git -C "$tmp" checkout --detach "$rev"
        mv -T "$tmp" "$dir"
    fi
    if [[ $(git -C "$dir" rev-parse HEAD) != "$rev" || -n $(git -C "$dir" status --porcelain) ]]; then
        echo "Expected a clean $dir checkout at $rev in $root" >&2
        exit 1
    fi
}

checkout pippin danifunker/ApplePippin_MiSTer "$cpu"
if [[ $stage == source ]]; then
    echo "$root/pippin/rtl/DSPPC603"
    exit 0
fi
if [[ $stage != vectors ]]; then
    checkout dingus dingusdev/dingusppc "$ref"
fi
cd pippin
export DINGUS="$root/dingus" HOME="$root/simhome" PYTHONDONTWRITEBYTECODE=1
export PIPPIN_BUILD="$root/compact" VJOBS=2 MAKEFLAGS=-j2
# Avoid pathological decoder expansion in Verilator 5.032.
export VERILATOR="verilator -fno-case"
mkdir -p "$HOME"
echo "Logs in $root"
verilator --version
run() {
    local name=$1 limit=$2 rc=0
    shift 2
    echo "Running $name"
    echo running > "$root/$name.log.exit"
    { time timeout -k 5s "$limit" "$@"; } > "$root/$name.log" 2>&1 || rc=$?
    echo "$rc" > "$root/$name.log.exit"
    tail -n 10 "$root/$name.log"
    return "$rc"
}

if [[ $stage == vectors || $stage == all ]]; then
    run compact-lint 30s make -s -C verilator CPU=603 BUILD="$PIPPIN_BUILD/cpu603" lint
    run compact-fmadd 60s python3 verilator/run.py --cpu 603 --name FMADD
    run vectors 30s python3 verilator/run.py --cpu 603
    grep -Eq '^integer +12531 vectors +11524 pass +0 fail +1007 unimplemented' "$root/vectors.log"
    grep -Eq '^floating point +66961 vectors +64013 pass +0 fail +2948 unimplemented' "$root/vectors.log"
    grep -q '132 vectors, 132 identical to the real chip, 0 differ' "$root/vectors.log"
fi
if [[ $stage == vectors ]]; then exit 0; fi
if [[ $stage == full ]]; then
    run pipeline-full 180s python3 -u verilator/run_core.py --cpu 603
else
    run pipeline-quick 180s python3 -u verilator/run_core.py --cpu 603 --quick
fi
# The upstream bench truncates half-periods to whole picoseconds.
run cdc75 10s "$PIPPIN_BUILD/cpu603/cdc/cdc_tb" --count 5000 --pa 13334 --pb 10000 --stall 30 --seed 3
