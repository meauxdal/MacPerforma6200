#!/usr/bin/env bash
# Run the upstream CPU tests against this repo's rtl/cpu. Linux or WSL.
# Usage: bash verilator/cputest.sh [quick|full|vectors|buserr] [NAME]
# buserr is this repo's own bus-error test (cputest.cpp); full includes it.
# NAME picks a build directory, so two versions can be tested side by side.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
mode=${1:-full} name=${2:-work}
base="$HOME/.cache/mac6200/28803d10"
[[ -d $base/dingus && -d $base/pippin ]] || bash "$here/verilator/baseline.sh" pipeline
dir="$HOME/.cache/mac6200/cputest/$name"
mkdir -p "$dir/tree/rtl/DSPPC603" "$dir/home"
cp -r --update "$base/pippin/"{verilator,cputest} "$dir/tree/"
mkdir -p "$dir/tree/rtl/machine"
cp --update "$base/pippin/rtl/machine/Pippin_machine.qip" "$dir/tree/rtl/machine/"
rsync -rc --delete --include='*.sv' --include='*.qip' --exclude='*' \
    "$here/rtl/cpu/" "$dir/tree/rtl/DSPPC603/"
cd "$dir/tree"
# (our units have outputs the upstream benches leave unconnected)
grep -q PINMISSING verilator/Makefile || sed -i "s/^WARN := -Wall/& -Wno-PINMISSING/" verilator/Makefile
export DINGUS="$base/dingus" HOME="$dir/home" PYTHONDONTWRITEBYTECODE=1
export PIPPIN_BUILD="$dir/build" VJOBS=${VJOBS:-6} VERILATOR="verilator -fno-case"
vectors() { python3 verilator/run.py --cpu 603 > "$dir/vectors.log" 2>&1; }
pipeline() { python3 -u "$here/verilator/cputest.py" . --cpu 603 "$@"; }
buserr() {
    mkdir -p "$dir/buserr"
    $VERILATOR --cc --exe --build --assert -Wno-fatal -Wno-lint -j 4 --top-module DSPPC603 \
        -Mdir "$dir/buserr" -CFLAGS "-O1" -o buserr \
        $(grep -o 'DSPPC603[A-Za-z0-9_]*\.sv' "$here/rtl/cpu/DSPPC603.qip" | sed "s|^|rtl/DSPPC603/|") \
        "$here/verilator/cputest.cpp" > "$dir/buserr/build.log" 2>&1 || { tail -20 "$dir/buserr/build.log"; return 1; }
    local s
    for s in 0 20 50 80; do "$dir/buserr/buserr" $s 7 || return 1; done
}
rc=0
case $mode in
    vectors) vectors || rc=$?; tail -8 "$dir/vectors.log" ;;
    quick) pipeline --quick || rc=$? ;;
    buserr) buserr || rc=$? ;;
    full) vectors & pid=$!
          buserr > "$dir/buserr.log" 2>&1 & pid2=$!
          pipeline || rc=$?
          wait "$pid" || rc=$?
          tail -4 "$dir/vectors.log"
          wait "$pid2" || rc=$?
          cat "$dir/buserr.log" ;;
    *) echo "Usage: bash cputest.sh [quick|full|vectors|buserr] [NAME]" >&2; exit 2 ;;
esac
echo "exit $rc"
exit "$rc"
