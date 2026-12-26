#!/usr/bin/env bash
# The Quadra 800's 53C96 bench (both driver dialects, CD-ROM windows, CD
# audio, two-half sector buffer) against rtl/storage/ncr53c96.sv, with ce
# tied high. Needs the MacQuadra800_MiSTer and Main_MiSTer checkouts beside
# this one. The bench is fetched from git and adapted, not copied here.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$HOME/.cache/mac6200/storage/donor"
q=../MacQuadra800_MiSTer rev=de78b304
mac="$(cd ../Main_MiSTer/support/mac && pwd)"
mkdir -p "$out/sim"
get() { git -C "$q" show "$rev:verilator/$1" | tr -d '\r' > "$out/$1"; }
get tb_ncr53c96.sv; get cd_win_dpi.cpp
get sim/cd_window.cpp; get sim/cd_window.h
# hps_io's byte order, and the ports added for this core
sed -i -e 's/\.sd_buff_addr(sd_buff_addr), \.sd_buff_dout(sd_buff_dout)/.sd_buff_addr(sd_buff_addr), .sd_buff_dout(dout_le)/' \
    -e 's/\.sd_buff_din(sd_buff_din), \.sd_buff_wr(sd_buff_wr)/.sd_buff_din(din_le), .sd_buff_wr(sd_buff_wr),\n\t.st_addr(sd_buff_addr), .st_dout(dout_le), .st_wr(sd_buff_wr), .img_readonly(1'"'"'b0)/' \
    -e 's/^ncr53c96 dut (/wire [15:0] dout_le = {sd_buff_dout[7:0], sd_buff_dout[15:8]}, din_le;\nassign sd_buff_din = {din_le[7:0], din_le[15:8]};\nncr53c96 dut (/' \
    -e "/T16g inq vendor W/s/\"W\"/\"M\"/; /T16g inq vendor W/s/8'h57/8'h4d/" \
    "$out/tb_ncr53c96.sv"
verilator --binary --timing -j 4 -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN \
    -CFLAGS "-I$out/sim -I$out -I$mac" --top-module tb_ncr53c96 --Mdir "$out/obj" \
    -o tb "$out/tb_ncr53c96.sv" rtl/storage/{ncr53c96,cd_audio,rate_enable}.sv \
    "$out/cd_win_dpi.cpp" "$out/sim/cd_window.cpp" "$mac/mac_cdrom_resp.cpp" \
    "$mac/mac_cdrom_play.cpp" > "$out/build.log" 2>&1 ||
    { grep -m20 -E 'rror' "$out/build.log"; exit 1; }
timeout 100 "$out/obj/tb" > "$out/tb.log" 2>&1 || { tail "$out/tb.log"; exit 1; }
grep -E 'FAIL|PASS|checks' "$out/tb.log" | head -30
if grep -q FAIL "$out/tb.log"; then exit 1; fi
