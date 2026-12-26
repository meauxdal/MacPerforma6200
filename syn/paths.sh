#!/usr/bin/env bash
# Report the last fit of syn/check.sh: size, Fmax and the slowest families of
# register pairs. Usage: bash syn/paths.sh NAME [COUNT]
# Cell-by-cell detail of the slowest 12 paths is left in detail.txt.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
bin=${QUARTUS_BIN:-/c/intelFPGA_lite/17.0/quartus/bin64}
cd "$root/syn/build/$1"
count=${2:-40}
grep -E '^(Logic util|Total reg|Total RAM Bl|Total DSP)' output_files/check_core.fit.summary
cat > paths.tcl <<'T'
project_open check_core
create_timing_netlist
read_sdc
update_timing_netlist
report_timing -setup -npaths 4000 -detail summary -file paths.txt
report_timing -setup -npaths 12 -detail full_path -file detail.txt
project_close
T
"$bin/quartus_sta.exe" -t paths.tcl > paths.log 2>&1 || { tail -5 paths.log; exit 1; }
grep -A5 'Model Fmax Summary' output_files/check_core.sta.rpt | grep -E 'Model|MHz' | tr -s ' '
awk -F';' '
    function fam(s,   n, p, i, r) {
        gsub(/ /, "", s); n = split(s, p, "|"); r = ""
        for (i = 1; i <= n; i++) {
            gsub(/\[[0-9]+\]/, "", p[i]); sub(/~.*/, "", p[i])
            gsub(/_OTERM[0-9]+|_NEW[0-9]+|_RTM[0-9]+|_RESYN[0-9]+|_DUPLICATE|_Duplicate(_[0-9]+)?/, "", p[i])
            if (p[i] ~ /^(altsyncram|auto_generated|ram_block)/ || p[i] ~ /^DSPPC603:cpu$/) continue
            sub(/^DSPPC603[a-z_]*:/, "", p[i])
            r = r (r == "" ? "" : "|") p[i]
        }
        return r
    }
    $2 ~ /^ *-?[0-9.]+ *$/ {
        k = fam($3) " -> " fam($4)
        if (!(k in n)) { order[++m] = k; slack[k] = $2 }
        n[k]++; if ($2 < 0) neg++
    }
    END { printf "failing paths listed: %d, families: %d\n", neg, m
          for (i = 1; i <= m && i <= '"$count"'; i++)
              printf "%8s (%4d) %s\n", slack[order[i]], n[order[i]], order[i] }
' paths.txt
