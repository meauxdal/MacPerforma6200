# CPU timing at 75 MHz

The goal is for `rtl/cpu` (DSPPC603) to meet 75 MHz (13.333 ns) on the DE10-Nano's 5CSEBA6U23I7 with margin, and to stay as close to a real 603's cycle counts as that allows. This file records what was changed, why, and what every fit said, failures included.

## How it is measured

- `bash syn/check.sh NAME 75 SEED` fits the CPU alone. The memory and snoop ports are registered in `syn/check_core.sv`, and every pin but the clock is virtual. "Worst slack" is the worse of the two slow corners (1100 mV at 100 C and at -40 C).
- `bash verilator/cputest.sh full NAME` is the regression: 82 upstream runs (the 603e's own integer and FP vectors as programs, exceptions, translation, caches, interrupts, 1.07 million random instructions in lockstep with dingusppc), the execution-unit vectors, and this repo's bus-error test. Every committed change passes it.
- Cycles per instruction (CPI) come from the same runs, those without wait states: random programs, the 603e integer vectors, the 603e FP vectors, and random FP programs. They compare versions of this core with each other. They are not a benchmark of Mac OS.
- One fit's worst slack says little by itself. The same source moves by 0.5 to 2 ns between seeds and after unrelated edits, because one badly placed net can cost 2 ns. Judge a change by the number of logic levels in the path, and a version by several seeds.

## A 603's own cycle counts

From the MPC603e User's Manual (`RetroDocs/apple/Motorola/MPC603EUM.pdf`, tables 6-1 to 6-6), against this core:

| Operation | 603/603e | This core |
|---|---|---|
| Load, to a dependent instruction | 2 | 2 (3 to a dependent address) |
| Integer divide | 20 in this 603e manual (the 603 is usually given as 37) | 7 to 23 |
| fdiv / fdivs | 33 / 18 | 33 / 19 |
| fmr, fneg, fabs, fsel | 3, one a cycle | 2, one every 2 |
| fadd, fmul, fmadd | 3 (double multiplies 4), one a cycle (double multiplies one every 2) | 6, one a cycle |

