# Performance on hardware

Speedometer 4.02 (PowerPC native) under System 7.5.5 on a DE10-Nano, 8 MB, 13-inch monitor, one iteration each. All figures are ratios to a Quadra 605, unless they are seconds. Its graphics test needs a monochrome mode and is skipped. The disk test ran on a SCSI image.

| | A01 | A02 | A03 | A05 |
| --- | --- | --- | --- | --- |
| Commit | 0158854 | 567b30f | 5418c63 | b9b9966 |
| Clock | 60 MHz | 60 MHz | 60 MHz | 66.67 MHz |
| CPU core | import plus first timing changes | reworked, pipelined FPU | reworked, pipelined FPU | later timing work |
| Second-level cache | none | none | 128 KB | 128 KB |
| **CPU** | 3.064 |  | 3.239 | 3.617 |
| **Disk** | 1.779 |  | 1.994 | 2.108 |
| **Math** | 162.2 |  | 166.4 | 194.1 |
| **Benchmark mix** | 9.923 | 10.174 | 10.427 | 12.685 |
| KWhetstones/s | 20,209 | 20,810 | 21,250 | 26,854 |
| Dhrystones/s | 51,896 | 55,824 | 57,453 | 63,612 |
| Towers, s | 0.179 | 0.170 | 0.167 | 0.149 |
| Quick sort, s | 0.161 | 0.161 | 0.155 | 0.139 |
| Bubble sort, s | 0.312 | 0.312 | 0.306 | 0.274 |
| Queens, s | 0.153 | 0.153 | 0.150 | 0.134 |
| Puzzle, s | 0.313 | 0.315 | 0.304 | 0.274 |
| Permutations, s | 0.204 | 0.200 | 0.196 | 0.178 |
| Integer matrix, s | 0.182 | 0.182 | 0.171 | 0.155 |
| Sieve, s | 0.546 | 0.547 | 0.527 | 0.472 |

There are no figures from a real 6200 yet, which has a 75 MHz clock and 256 KB of second-level cache.
