#!/usr/bin/env bash
# Check that Quartus 17 accepts the CPU: analysis and elaboration only, in
# about half a minute. Usage (Git Bash): bash syn/elab.sh
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
bin=${QUARTUS_BIN:-/c/intelFPGA_lite/17.0/quartus/bin64}
dir="$root/syn/build/elab"
mkdir -p "$dir"
cd "$dir"
{
    echo 'set_global_assignment -name FAMILY "Cyclone V"'
    echo 'set_global_assignment -name DEVICE 5CSEBA6U23I7'
    echo 'set_global_assignment -name TOP_LEVEL_ENTITY check_core'
    grep -o 'DSPPC603[A-Za-z0-9_]*\.sv' "$root/rtl/cpu/DSPPC603.qip" |
        sed 's|.*|set_global_assignment -name SYSTEMVERILOG_FILE ../../../rtl/cpu/&|'
    echo 'set_global_assignment -name SYSTEMVERILOG_FILE ../../check_core.sv'
} > check_core.qsf
printf 'QUARTUS_VERSION = "17.0"\nPROJECT_REVISION = "check_core"\n' > check_core.qpf
"$bin/quartus_map.exe" --analysis_and_elaboration check_core > elab.log 2>&1 ||
    { grep '^Error' elab.log | head -20; exit 1; }
echo "Quartus elaborates the CPU"
