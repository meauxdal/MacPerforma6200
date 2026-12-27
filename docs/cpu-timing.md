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

Not fitted: `faba67e` (EX's waits as registers) and the seeds 2 and 3 planned for it. No version has been fitted with more than one seed yet, so none of these figures has a known spread.

### The whole core

Built by `syn/core.sh`, seed 1. The slack is the worst setup slack of the machine's clock.

| Commit | Clock | Slack | What was slowest |
|---|---|---|---|
| 0158854 | 60 MHz | met | |
| abceab8 | 66.67 MHz | -2.036 | Cuda's 68HC05, which needed a multicycle constraint. The CPU's worst was -0.087, EX's handshake into the fetch address. |
| b9b9966 | 66.67 MHz | -0.688 | Only the CPU: WB's data forwarded into the next address (`wb_valid` to `dcache.r_v`), and a store's placement. |
| 7d69df2 | 75 MHz | -2.290 | 574 endpoints, register retiming off. The table below. It boots System 7.5.5 on hardware. |
| 863799f | 75 MHz | -2.639 | 525 endpoints at 100 C (404 at -40 C, worst -2.463). The forwarded address into the memory unit's state, then `dcache.r_addr` at -1.827. Outside the CPU, the floppy decoder's cylinder into its memory address, -2.346 at -40 C. |
| 90424db | 75 MHz | -2.810 | 658 endpoints at 100 C (344 at -40 C, worst -2.152). The grant below works: the memory unit's state fails only at -40 C, by 0.018, and `dcache.r_addr` by 0.469. The worst is now EX leaving: 447 of the 658 have their worst path from `mem_unit.cp` or `dcache.r_sure`. The floppy decoder is at -1.980 at -40 C. |
| ebcaecf | 75 MHz | -2.005 | The best 75 MHz fit up to 02751ba: total negative slack -138.120, from -454.163. The 20 worst paths, -2.005 to -1.704, all go from the CR (`cr_q`, `cr0_nz`) to the branch target buffer's RAM addresses: the branch decision choosing the redirect's row. In all, 316 endpoints fail at 100 C and 191 at -40 C (worst -1.999); 117 of the 316 are those RAM addresses. Outside the CPU, the floppy's `tcnt` is at -0.384. |
| 02751ba | 75 MHz | -2.837 | Worse overall: total negative slack -376.044, 672 endpoints at 100 C and 401 at -40 C (worst -2.662). The CR's paths, which this commit cut, now pass (`cr_q` +0.189). The worst is the fetch's own loop: the branch target buffer's collision compare (`fw_idx`, merged with `btb_lru_idx`, against `btb_read_idx`) through the hit to its RAM addresses, 262 endpoints from those registers against 7 in ebcaecf. |
| 1ccddab | 75 MHz | -1.753 | Build A11, fitted at af51661 with the same RTL. The smallest worst miss at 75 MHz; total negative slack -147.333 (ebcaecf -138.120). 33,784 ALMs, 417 RAM blocks. The branch target buffer is gone from the 20 worst paths, -1.753 to -1.643: 18 go from `wb_result[1]`, `ea_wb_a` and `ea_wb_b` to the MMU's `D_FAULT` and to `itt_spec_h`, two from the FPU's `ez[0]` to `zal[80]`. 100 C only. |

Families of the 75 MHz build, worst slack of each. The counts are the coordinator's and count paths, not endpoints:

| From | To | Slack (count) |
|---|---|---|
| `fq_a_wb` | `dcache.r_v` | -2.290 (107) |
| `ea_held` | `dcache.r_v` | -2.084 (157) |
| `ea_held` | `dcache.landed_word_next` | -1.908 (44) |
| `wb_result` | `dcache.r_v` | -1.778 (30) |
| `ea_held` | data cache RAM addresses | -1.695 |
| `mem_own_left_q`, `fq_own_q` | `mem_unit.desc.win` | -1.626 |
| `fq_b_wb` | `dcache.r_v` | -1.483 (69) |
| `fpu.fin_own` | `mmu.d_cached_valid`, `tbl` | -1.214, -1.189 (88) |
| branch target buffer RAM | itself | -1.119 |
| `dcache.r_addr` | `resv_valid` | -1.080 |
| `fpu.ez` | `fpu.zal` | -1.019 |
| `fpu.lz_q` | `fpu.top_q` | -0.817 |

Outside the CPU the first is Capella's byte enables into the SCC, at -1.172.

## The request's grant

In 863799f the worst path carried EX's request (`mu_valid`, ready about 10 ns into the cycle, behind the forwarded address, its adder and the alignment check) to the MMU, through the cache's grant and back into the memory unit's state, about 4 ns more. Two changes, neither of which moves an event by a cycle: the regression's cycle counts and counters are identical to those of 863799f.

- Whether a request passed through from EX would be granted (`mu_dir_go`) is found without knowing if there is one. The two meet at the memory unit's state, the MMU's `d_outstanding` and the cache's `r_v`. Held requests, and so `S_REQ1` and `S_RSP1`, see only their own grant, from registers. The cache already read its RAMs for every address, granted or not. The idea is BeBox's, whose data cache request has no grant (`notes/ppc603-cores.md` in the workspace).
- The forwarded address's select is a register (`ea_wb_a`, `ea_wb_b`): cut 1 below.

## EX leaving

In 90424db the worst path went from `mem_unit.cp` or `dcache.r_sure` through MEM's room (`mem_room`) and `ex_leave` to state that only steers predictions. About 11.5 ns of its 15.6 ns was wiring. That state no longer waits for MEM's room:

- **The fold epoch** (-2.220) steps in the instruction's first cycle in EX. Entries are learned only as operations leave EX, so their order against the step is the same.
- **The branch target buffer's sweep** (-2.810) starts from registers, while the epoch is 15. That epoch lasts only until the sweep has started, and the sweep drops what is learned in it. Before, the epoch went back to 0 a cycle before the reads were turned off, so by reading the code an entry of the previous epoch 0 could still hit in that cycle. A sweep now comes every 15 steps, not 16.
- **The committed return stack** (-2.734) moves when the branch is decided. If a fault or an interrupt then takes the branch away, its pointer, count and top are put back.
- **The count written to the branch target buffer** (-2.062) is chosen without the commit, which only enables the write.

The regression passes. Its cycle counts change by +0.024% in total: 42 of 75 runs are identical, and the largest change is +1.6% in an interrupt test that also ran 1.1% more instructions. Behind these at 100 C come `fpscr` (-1.842, also from `ex_leave`), `fq_b_mem_r` to `rot_res_q` (-1.766), `btb_read_idx` to the MMU's RAM (-1.692) and `ea_wb_a` to `dcache.r_wide_ok` (-1.436).

Outside the CPU, the floppy encoder and decoder register the block numbers they compute from the cylinder and the side. In lockstep with the old modules over a whole 800K disk, and samples of the 400K, 720K and 1.44 MB formats, every output was the same in every clock.

## The branch decision

In ebcaecf the worst path went from the CR bit through `br_taken`, then the redirect decision (`btb_rd_redir`), then the choice of the row, to the branch target buffer's RAM addresses. Of the 118 detailed paths behind `br_taken` at 100 C, 84 went through the redirect decision and 34 straight into the choice.

The redirect is now decided for a taken and for an untaken branch apart (`btb_rd_tgt`, `btb_rd_seq`), and `br_taken` only picks one of the two. With the three rows (target, sequential, predicted) each address bit is a function of six signals, one LUT, so the predicted row gets no further level. An assertion compares the row with the old expression. The regression passes with identical cycle counts, and the machine's first 500 ms in simulation are identical to ebcaecf's. In the fit of 02751ba the CR's paths are gone from the failing ones.

That fit is worse all the same, and one seed cannot say how much of it is the change. Placement is a large part: endpoints that start neither in the fetch's loop nor in the CR went from -69 to -184 ns in total, and the ITT's RAM addresses, which do not pass the changed choice, now fail 77 times at 100 C. The worst path spends 10.8 of its 15.4 ns on wiring. Whether the new choice also lengthened the predicted row's path is open: ebcaecf's fit was not kept, and only one endpoint of that loop at the branch target buffer's RAMs failed there (-0.021).

Not helped: `lr`, compared with the prediction in front of the same addresses (-1.352). Behind it, at 100 C and -40 C: the FPU's `r_c.rn` to `fin_result` (-0.933, -1.663), `completion_head` to `mo_dep_q` (-1.399, -1.112), `mem_unit.cp` to the data cache's RAM (-0.903, -0.465) and `ex_fdep` to `fpscr` (-0.787, -0.216).

## The collision compare

In the fit of 02751ba the worst path starts at the branch target buffer's collision compare: `fw_idx` against `btb_read_idx`, then `btb_forward0`, `btb_hit0`, and the choice of the next row. The compare and the forward take 3.5 of the path's 15.4 ns before the hit begins.

The compare existed because the RAMs were `no_rw_check`: a row read while it was written was undefined, so it was made to miss. The RAMs now give the row as it was, which is what a read one cycle earlier gives, and the compare and the forwarded row are gone. Quartus already builds 70 other RAMs of this design that way (`OLD_DATA`). Tag and target are written in the same cycle, so the old pair belongs together. A fold entry, which EX does not verify, ends by its epoch, and the hit still checks that as the row is used.

The regression passes. Its cycle counts change by +0.003% in total: 37 of 77 runs are identical, the rest lie between -0.46% and +0.23%. The machine's first 500 ms in simulation are identical to 02751ba's, so no collision changes anything there. In its fit the map report gives all four RAMs as `OLD_DATA`, and the loop is gone from the 20 worst paths. Those now start at the forwarded address: see the next section.

## The misaligned address

In A11's fit 18 of the 20 worst paths go from the forwarded address (`wb_result[1]`, `ea_wb_a`, `ea_wb_b`; -1.753 to -1.643) to the MMU's `D_FAULT` and to the predictions' history, `itt_spec_h`. The source gives it away: bit 1 of the address decides, for the accesses that must be word-aligned, whether EX takes an alignment exception. That went through the address adder, `ex_exc` and the redirect. Read from the code, not from a path report. The other two run from the FPU's `ez` through a subtraction and the 161-bit shifter to `zal`. Four changes:

- **The low bits are added apart from the address** (`ea_low_nz`), once for each of the four places the two operands can come from, and the registered selects only choose. Which accesses must be aligned is a register (`exq.word`).
- **An exception restores the history a cycle later**, with `far_q`, as the fetch is redirected then too. It only steers predictions.
- **The MMU's cancel leaves the misaligned address out** (`mu_cancel`). That operation has asked for nothing, and an assertion checks that no older access is waiting for a translation.
- **fadd's distance is found as the operands are loaded** (`a_dist`, `a_over`, `a_lost`), from the two exponents, so the shifter starts from registers. The risk is at the other end: the exponents come out of EX's forwarding, now in front of a three-way sum.

The regression passes with output identical to 1ccddab's, cycle counts included, and the machine's first 500 ms in simulation are identical too. It takes misaligned exceptions, but never one with a forwarded address: that case rests on the assertion that compares `ea_low_nz` with the adder for every operation in EX.

## Five paths at 75 MHz

The Dec 27 09:28 whole-machine fit (seed 1, slow 100 °C) reached 65.89 MHz. Worst setup slack was −1.844 ns, total negative slack −308.883 ns. The alignment and `ez` paths above left the worst twenty. Counting the worst path to each of 677 failing endpoints, three sources account for 481 of them.

- **MEM** (294 from `S_HOLD0`). Interrupt eligibility is computed separately from the bus state. A payload entering MEM implies EX is ready, so the new slot's address and load dependencies can use ID's valid and hold directly. The retained slot gets its own matches.
- **Instruction translation** (100 from `ixl_page_q`). Compare the page entering the translation register with the possible next PCs in parallel. Register the selected match alongside the PC, including stalls and redirects. The translation's invalidation rules are unchanged.
- **Prediction** (87 from `pred_hold`). Qualify held hits and live reads at the preceding edge. A held folded branch still checks its epoch and MSR on every cycle.
- **FPU** (−1.844 ns from `lz_q[1]` to `sk_q`, 10.470 ns of wiring). Select the leading bit by group and position beside the normalization shifter to steer the correction.
- **Fetch** (−1.741 ns from `fetch_stage_head` to `id_dec_q.rb_rd`). Decode rB use and the immediate in each slot before selecting the head.

The full CPU regression output matches the pre-change run byte for byte, including reported cycle counts. Simulation checks the changed decisions against their old expressions. Quartus 17 elaborates the CPU.

The Dec 27 11:05 fit of 16bf757 (seed 1, slow 100 °C) reached 65.96 MHz, −1.827 ns worst setup, −73.812 ns total, 245 failing endpoints and 34,061 ALMs. Only 14 endpoints now have their worst path from `S_HOLD0`. The new page match misses by 0.602 ns on its input. The worst path from `pred_hold` passes by 2.416 ns, and `lz_q` to `sk_q` by 1.367 ns. The fetch head to rB use passes by 10.209 ns, with a remaining miss of 0.046 ns to FP use.

## SPR reads, integer compares and data translation

- **SPR read to MEM** (−1.827 ns, 11.119 ns of routing). Register the read enable and individual selects for the four SPRGs and sixteen BATs in ID. The data still comes from the live registers in EX.
- **Forwarded rB to CR** (−1.538 ns). Compare the six distinct pairs of possible sources in parallel. The forwarding selects choose equality. For A greater than B use the inverse carry from B − A, flipping the order for opposite signs in a signed compare.
- **Completion to cached translation validity** (−1.440 ns). A far redirect masks all four entries together. Clear the stored bits at the following edge, keeping a new install then. Request cancellation and the cycle when a translation stops matching are unchanged.

The full CPU regression matches 16bf757's output byte for byte. Simulation checks the bank reads, comparison and effective valid bits against the original behavior. All 1,024 SPR numbers also matched the old decode and bank index in an isolated test. Quartus 17 elaborates the CPU.

The Dec 27 12:37 fit of bd16e7f (seed 1, slow 100 °C) reached 67.06 MHz, −1.578 ns setup, +0.244 ns hold, −168.224 ns total setup slack, 407 failing endpoints and 34,321 ALMs. The SPRG/BAT selects to MEM pass by 0.493 ns (LR still misses by 0.414 ns), forwarded B to CR by 1.459 ns and fo_head to the MMU redirect bit by 3.521 ns.

## Exception control, FPU completion and branch prediction

Three sources accounted for 320 of the 407 endpoint failures in that fit.

- **Exception control** (76 from `ex_dec.cop`, −1.578 ns to SRR0). Decode dcbz in ID and test the live HID0 in EX. Combine the FP trap request with the other exception causes directly. The FP trap itself still requires the operation to complete.
- **FPU completion** (192 from `fin_v`, −1.095 ns to SPRG). Register queue ownership alongside the answer. If the head is waiting for FP, the next answer belongs to it because the unit answers in order. Keep the slot FIFO for writing results that arrive before their entries can pop.
- **Branch prediction** (52 from `cr_q`, −1.242 ns to BTB metadata). Decode both CR outcomes in ID, test CTR against one in EX and prepare both possible BTB read rows in parallel. The branch still sees the preceding operation's CR update.

The full regression output matches bd16e7f byte for byte, including cycle counts. Simulation checks the new decisions against the previous expressions and Quartus 17 elaborates the CPU.

The Dec 27 13:13 fit of ab2a330 (seed 1, slow 1100 mV at 100 °C) reached 68.95 MHz, −1.170 ns setup, +0.253 ns CPU hold, −33.352 ns total setup slack, 114 failing endpoints and 34,238 ALMs. The worst paths into SRR0 and SPRG pass by 0.750 and 0.715 ns respectively. CR to BTB metadata passes by 1.380 ns.

## Writeback and FP alignment

- **`wb_valid`** started the worst path to 46 failing endpoints. The longest ran through EX stall, FP queue admission and redirect to `btb_live` (−1.170 ns). Register the denormal single flag only for a valid writeback and register the OR of the three FP source matches alongside the forwarding selects. EX waits when both flags are set, including when an instruction stays in EX.
- **`wb_result`** accounted for 23 failures, 18 in FP alignment. Bit 18 went through a fraction test to `a_dist` (−1.030 ns) and `a_lost` (−1.000 ns). For a single with exponent zero, the registered denormal flag already distinguishes a value that widens to a normal double from zero. Use it for the exponent class. Treating a zero exponent as one in the alignment arithmetic changes only its low bit.

Simulation checks the wait, forwarded class and effective exponents against their previous definitions. The full regression output matches ab2a330 byte for byte, including cycles. Quartus 17 elaborates the CPU. The next fit should also check the paths into `wb_fden_q` and `wb_fp_match_q`.

The Dec 27 13:52 fit of 649a437 (seed 1, slow 1100 mV at 100 °C) reached 65.66 MHz, −1.896 ns setup, −153.600 ns total, 348 failing endpoints and 34,065 ALMs. At −40 °C: −1.532 ns, −75.854 ns, 223 endpoints. The paths cut here pass: `wb_result` to `a_dist` by 0.708 ns and to `a_lost` by 0.985 ns. The worst from `wb_valid` misses by 0.219 ns. The new registers pass too, into `wb_fden_q` by 0.026 ns and `wb_fp_match_q` by 3.887 ns, out of them by 0.050 and 0.016 ns. The worst paths are in logic this change did not touch.

## Landed words and HID0

Three sources accounted for 209 of the 348 endpoint failures in that fit: `lz_q` (96, −1.069 ns), `hid0` (58, −1.026 ns to `ras_stop_q`) and `mem_unit.cp` (55, −1.896 ns to `landed_word_next`, 73% of it wiring).

- **`landed_word` and `landed_word_next`.** Keep the pending store's word and a wide store's second for another cycle, and register only which of them the read wants. The read's address no longer picks a word out of the line.
- **The next word's compares** (`pend_w1`, −1.393 ns; `pend_2nd1`, `landed_w1`). Compare the word read with the constant moved to the other side, so that no adder follows the address.
- **HID0 in the data cache.** Take the enable with the request, as `r_sure` does. The instruction cache keeps the live bit.
- **HID0 and dcbz.** Decide the alignment exception in ID. Whatever follows a write of HID0 is refetched, so HID0 cannot change under a dcbz in EX.

The report did not show which way `hid0` reached `ras_stop_q`; both ways found by reading the code are cut. `lz_q` is not: its shift and the correction behind it have no cut that keeps the cycle count.

The full regression output matches 649a437 byte for byte, including cycles. So do the machine's first 500 ms, bus trace and program counters alike. Simulation checks each new decision against the old one, and breaking the next-word select, the cache's enable or the dcbz decision on purpose stops the regression.

The Dec 27 15:00 fit of 25f370f (seed 1, slow 1100 mV at 100 °C) reached 64.14 MHz, −2.259 ns setup, −264.563 ns total, 422 failing endpoints and 34,186 ALMs. The CPU improved: 235 endpoints, −63.1 ns total, −1.325 ns worst (`wb_result` to `mem_result`); at −40 °C, 111 and −1.416 ns (`r_c.rn` to `fin_result`). The colliding store's word select passes by 2.617 ns, `pend_w1` by 0.279 ns and the worst path from `hid0` by 2.758 ns. The worst from `mem_unit.cp` misses by 0.416 ns. `landed_w1` still misses by 0.942 ns, from `desc.tw`. `wb_valid` slipped to −0.953 ns.

## The serial chip's strobe

The other 185 failures of that fit, −201.3 ns in all, ran from Capella's bus address through the I/O decode into the SCC, which was placed in the far corner of the chip (one wire took 3.9 ns). `io_block` now registers the SCC's strobe, direction and D/C select a clock ahead, as it already did the data. No clock is added.

`verilator/tb_io_block.sv` writes and reads back both channels and makes 40,000 random accesses. The answers and their clocks are the same as before the change, and breaking the strobe, the direction or the select stops it. The machine's first 500 ms never reach the SCC, so they say nothing here. Not through Quartus yet.

## The next cut

Cut 1 is in 90424db. Cuts 3 and 5 are implemented above. The list below records the original proposals in their estimated order of gain.

1. **The forwarded address (the hub).** `fq_a_wb & ~ea_held` is a gate with a fan-out of about 100 in front of every address bit. Register that select itself: its next value is ID's WB match as an operation enters EX, or EX's own match unless its operands are captured in this cycle. That should take a level and about 1.7 ns off every path that starts there.
2. **The request into `dcache.r_v`.** Six levels follow the page matches. Give the cache the four matches, each already gated by its entry's ok, and make `r_v` one function: early terms, or a direct request it can take and any of the four.
3. **`landed_word` and `landed_word_next`.** They are picked out of the line being written by the new address. In a lookup that line can only be the pending store's, so keep the stored word and a wide store's second a cycle longer and register one select, as `pend_2nd0` is. Check the claim that a fill's write is never what a lookup lands on; the existing `landed_word` assertion covers it.
4. **Store data.** Only `stfiwx` takes an FP register through the integer byte placement. Give it its own input to the last choice, so forwarded FP data skips the shift.
5. **The queue's head and EX.** The FPU answers in order, so an answer while the head is pending is the head's: `cq_live` needs no slot compare. Register "a queued operation's answer is here" in the unit.
6. **SPR writes.** Choose the register by the registered one-hot `ex_spr_sel`, not by comparing the number behind the commit. Flush the MMU's cached translations from `far_q`, a cycle after the redirect.
7. **The branch target buffer.** Keep each way's next row (`pred_w_idx`) as a net of its own; Quartus had put part of that choice behind the tag compare.
8. **The data cache's hit.** A store hit does not change a tag, only the dirty bit. If lookups wait one cycle after a write that does change one (dcbz, dcbf, dcbi, a snoop's invalidation), the hit needs only the RAM's own compares. The tag RAMs must then give old data on a collision, so `no_rw_check` has to go from them.
9. **The FPU.** Find `top_q` for both normalisations before the choice. If `zal` stays critical, send fadd through the multiplier's stage: one more cycle of latency, but one shifter fewer.

Then fit it with at least three seeds, and compare whole-core builds at 75 MHz with the table above.
