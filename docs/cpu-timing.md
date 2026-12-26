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
| Load, to a dependent instruction or address | 2 | 2 |
| Integer divide | 20 in this 603e manual (the 603 is usually given as 37) | 7 to 23 |
| fdiv / fdivs | 33 / 18 | 33 / 19 |
| fmr, fneg, fabs, fsel | 3, one a cycle | 2, one every 2 |
| fadd, fmul, fmadd | 3 (double multiplies 4), one a cycle (double multiplies one every 2) | 6, one a cycle |
| Integer or load behind an unrelated FP operation | not held up | not held up (loops of both ran at 3.4 cycles an instruction, now 1.1) |

## Fits

CPU alone, Quartus 17.0 Lite, 75 MHz constraint. CPI columns: random programs / 603e integer vectors / 603e FP vectors / random FP programs, all without wait states.

| Fit | Commit | Seed | Fmax (100 C / -40 C) | Worst slack | CPI | What it holds, and what was slowest |
|---|---|---|---|---|---|---|
| base | 06cf9b1 | 1 | 67.34 / 66.54 | -1.69 | 2.651 / 1.518 / 2.354 / 3.425 | The import. More than 4,000 failing paths in 207 families: an operand through the ALU into CR0, the memory request, the cache's answer, the FPU's handoff, the decoder. |
| a1 | (part of 3035f81) | 1 | 61.36 / 63.69 | -2.96 | as base | mem_err and ID's registered decode only. Worse, from placement: the same CR0 path went from -1.5 to -3.0. |
| b1 | 3d332c0 | 1 | 66.31 / 68.16 | -1.75 | 2.632 / 1.544 / 2.386 / 3.840 | CR0, the memory request and the cache's answer are no longer critical. 684 endpoints fail of 17,600. Left: the rotator, and EX's stall into ID's registers. |
| c3 | 4209aa1 + 18d9071 | 1 | 69.55 / 69.82 | -1.05 | 2.622 / 1.544 / 2.392 / 3.771 | After the registered handshake, stalls, return stack and held requests, one rotator, the next fetch's candidates, and the pipelined FPU. 170 endpoints fail. Left, each a few nets: FEX into the redirect, a shift's mask, cntlzw into CR0, XER's string count into ID, a BAT match, a store's byte placement. |
| c4 | c271fe8 | 1 | 68.24 / 69.17 | -1.32 | 2.646 / 1.544 / 2.317 / 3.747 | 119 endpoints fail. One bad net group, mtfsb's FPSCR arithmetic into CR1, sets the figure; then the decoder's rD, a shift's mask, the table walker's compare, and the memory request into the cache's state. |
| c5 | 47d2f20 | 1 | 67.79 / 69.61 | -1.42 | 2.669 / 1.544 / 2.211 / 3.867 | A load's data forwarded into the next address, and operations passing queued FP ones. 78 endpoints fail, the worst of them single flops at the end of that forwarded address: whether the page lets an access be wide, and the lookup's outcome. |
| c6 | 89677be | 1 | 68.31 / 69.36 | -1.31 | 2.669 / 1.544 / 2.211 / 3.867 | 236 endpoints fail. MSR's trap enables through the FPU's readiness into EX's handshake (new: the FPU's ready had come to depend on whose request it is), and a rotate count forwarded from MEM. |
| c7 | 1ce22c2 | 1 | 69.30 / 70.96 | -1.10 | 2.697 / 1.544 / 2.211 / 3.868 | The fetch address no longer waits for EX. 74 endpoints fail: DSISR behind the exception decision, tlbie into the TLBs, a shift's fill, denormal operands into the FPU's state, DAR's compare. |
| c8 | e7beca9 | 1 | 66.97 / 68.54 | -1.60 | 2.697 / 1.544 / 2.211 / 3.868 | 279 endpoints fail. Placement: the change from c7 only shortened paths. Worst: whether an FP exception withholds the result, into the forwarding selects; the FPU's hold; logic into CR0; the FP registers' read address. |
| d1 | c8112b5 | 1 | 68.17 / 69.03 | -1.34 | 2.697 / 1.544 / 2.225 / 3.946 | 264 endpoints fail: a logical result's zero test into CR0, the branch target buffer's collision, the memory request behind MEM's fault, the decoder. |
| d1nr | c8112b5 | 1 | 69.75 / 69.30 | -1.10 | as d1 | The same source and seed with register retiming off: 114 endpoints fail instead of 264, and they are the RTL's own. `check.sh` has it off from here on. |
