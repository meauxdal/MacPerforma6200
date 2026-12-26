#!/usr/bin/env bash
# Build the whole MiSTer core from the last commit. Git Bash on Windows.
# Usage: bash syn/core.sh [SEED [QSF_LINE...]]
# The commit is exported to syn/build/core, so edits under way stay out of the
# build. The result is copied to output_files/MacPerforma6200.rbf, with its
# commit, seed and slack beside it in MacPerforma6200.txt.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
seed=${1:-1}
shift || true
bin=${QUARTUS_BIN:-/c/intelFPGA_lite/17.0/quartus/bin64}
core=MacPerforma6200
cd "$root"
# A lock is stale when no Quartus has run beside it for two minutes.
idle=0
until mkdir syn/build/.lock 2>/dev/null; do
    sleep 5
    if tasklist | grep -qi '^quartus_'; then idle=0; else idle=$((idle + 1)); fi
    if (( idle > 24 )); then rm -rf syn/build/.lock; idle=0; fi
done
echo "core build, pid $$" > syn/build/.lock/owner
trap 'rm -rf "$root/syn/build/.lock"' EXIT
# A flow started without the lock still has to finish first.
while tasklist | grep -qiE 'quartus_(map|fit|asm|sta)'; do sleep 5; done
commit=$(git rev-parse --short HEAD)
dir="$root/syn/build/core"
rm -rf "$dir"
mkdir -p "$dir/local"
git archive "$commit" | tar x -C "$dir"
cp -r local/software "$dir/local/"
cd "$dir"
sed -i "s/^set_global_assignment -name SEED .*/set_global_assignment -name SEED $seed/" $core.qsf
for line in "$@"; do printf '\n%s\n' "$line" >> $core.qsf; done
start=$SECONDS
"$bin/quartus_sh.exe" --flow compile $core > compile.log 2>&1 ||
    { grep -E '^Error' compile.log | head -20; exit 1; }
{
    echo "commit $commit, seed $seed, $((SECONDS - start)) s, options: $*"
    grep -E '^(Logic util|Total reg|Total block mem|Total RAM Bl|Total DSP)' output_files/$core.fit.summary
    awk '/^Type/ { t = $0 } /^Slack/ { s = $3; if (!(t in w) || s < w[t]) w[t] = s }
         END { for (t in w) print w[t], t }' output_files/$core.sta.summary | sort -n | head -8
} | tee "$dir/summary.txt"
mkdir -p "$root/output_files"
cp output_files/$core.rbf "$root/output_files/"
cp summary.txt "$root/output_files/$core.txt"
