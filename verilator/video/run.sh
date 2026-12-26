#!/usr/bin/env bash
# Lint the video subsystem and run its bench: every timing at every depth,
# the video window, the registers, the dot clock and frame buffer traffic.
# Usage (Linux or WSL): bash verilator/video/run.sh [SEED]
# Frames are left as PPM in ~/.cache/mac6200/video/frames.
set -euo pipefail
cd "$(dirname "$0")/../.."
seed=${1:-1}
out="$HOME/.cache/mac6200/video"
rm -rf "$out/frames" "$out/logs"
mkdir -p "$out/frames" "$out/logs"
rtl=(rtl/video/valkyrie*.sv)
verilator --lint-only -Wall --top-module video_tb "${rtl[@]}" verilator/video/video_tb.sv
verilator --cc --exe --build -j 8 -O3 -Wall --x-initial unique --x-assign unique \
    -CFLAGS "-O2 -std=c++17" --Mdir "$out/obj" --top-module video_tb \
    "${rtl[@]}" verilator/video/video_tb.sv verilator/video/video_tb.cpp > "$out/logs/build.log" 2>&1 ||
    { tail -40 "$out/logs/build.log"; exit 1; }
{
    echo regs "$seed"
    echo i2c "$seed"
    for s in 0 1 2 3; do echo vram $((seed * 4 + s)); done
    for s in 0 1; do echo reset $((seed * 2 + s)); done
    for t in 2 6 9 11 12 13; do
        for d in 0 1 2 3 4; do echo frame $t $d 0 "$seed" "$out/frames"; done
    done
    for t in 2 6 9 12; do
        for w in 1 2 3 4; do echo frame $t 3 $w $((seed + w)) "$out/frames"; done
    done
} | xargs -P 8 -L 1 bash -c \
    'log="$0/logs/$(echo "${@:1:5}" | tr " " -).log"; "$0/obj/Vvideo_tb" "$@" > "$log" 2>&1 ||
     { echo "FAILED: $*"; tail -8 "$log"; exit 1; }' "$out"
cat "$out"/logs/{vram,reset}*.log
echo "video: $(grep -l ^PASS "$out"/logs/*.log | wc -l) tests passed"
