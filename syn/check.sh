#!/usr/bin/env bash
# Fit the CPU alone on the DE10-Nano's FPGA and list its slowest paths.
# Usage (Git Bash): bash syn/check.sh NAME [MHZ [SEED [QSF_LINE...]]]
# QSF lines are added last, so they override the settings below.
# Sources are copied into syn/build/NAME first, so later edits do not leak
# into a running fit. Every port but the clock is a virtual pin.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
name=$1 mhz=${2:-75} seed=${3:-1}
extra=("${@:4}")
bin=${QUARTUS_BIN:-/c/intelFPGA_lite/17.0/quartus/bin64}
dir="$root/syn/build/$name"
rm -rf "$dir"
mkdir -p "$dir/src"
cp "$root"/rtl/cpu/*.sv "$root/syn/check_core.sv" "$dir/src/"
cd "$dir"
{
    cat <<Q
set_global_assignment -name FAMILY "Cyclone V"
set_global_assignment -name DEVICE 5CSEBA6U23I7
set_global_assignment -name TOP_LEVEL_ENTITY check_core
set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files
set_global_assignment -name NUM_PARALLEL_PROCESSORS ALL
set_global_assignment -name OPTIMIZATION_MODE "HIGH PERFORMANCE EFFORT"
set_global_assignment -name OPTIMIZATION_TECHNIQUE SPEED
set_global_assignment -name PHYSICAL_SYNTHESIS_COMBO_LOGIC ON
set_global_assignment -name PHYSICAL_SYNTHESIS_REGISTER_DUPLICATION ON
set_global_assignment -name PHYSICAL_SYNTHESIS_REGISTER_RETIMING OFF
set_global_assignment -name ALLOW_POWER_UP_DONT_CARE ON
set_global_assignment -name SEED $seed
set_global_assignment -name MIN_CORE_JUNCTION_TEMP "-40"
set_global_assignment -name MAX_CORE_JUNCTION_TEMP 100
set_global_assignment -name SDC_FILE check.sdc
set_instance_assignment -name VIRTUAL_PIN ON -to "i_*"
set_instance_assignment -name VIRTUAL_PIN ON -to "o_*"
Q
    grep -o 'DSPPC603[A-Za-z0-9_]*\.sv' "$root/rtl/cpu/DSPPC603.qip" |
        sed 's|.*|set_global_assignment -name SYSTEMVERILOG_FILE src/&|'
    echo 'set_global_assignment -name SYSTEMVERILOG_FILE src/check_core.sv'
    if ((${#extra[@]})); then printf "%s\n" "${extra[@]}"; fi
} > check_core.qsf
printf 'QUARTUS_VERSION = "17.0"\nPROJECT_REVISION = "check_core"\n' > check_core.qpf
awk -v m="$mhz" 'BEGIN { printf "create_clock -name clk -period %.3f [get_ports clk]\nderive_clock_uncertainty\n", 1000/m }' > check.sdc
start=$SECONDS
"$bin/quartus_sh.exe" --flow compile check_core > compile.log 2>&1 ||
    { grep '^Error' compile.log | head -30; exit 1; }
echo "fit $name at $mhz MHz, seed $seed: $((SECONDS - start)) s"
bash "$root/syn/paths.sh" "$name"
