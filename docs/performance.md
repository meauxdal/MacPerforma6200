# Performance on hardware

Speedometer 4.02 (PowerPC native) under System 7.5.5 on a DE10-Nano, 8 MB, 13-inch monitor, one iteration each. All figures are ratios to a Quadra 605, unless they are seconds. Its graphics test needs a monochrome mode and is skipped. The disk test ran on a SCSI image.

| | A01 | A02 |
| --- | --- | --- |
| Commit | 0158854 | 567b30f |
| Clock | 60 MHz | 60 MHz |
| CPU core | import plus first timing changes | reworked, pipelined FPU |
| Second-level cache | none | none |
| **CPU** | 3.064 |  |
| **Disk** | 1.779 |  |
| **Math** | 162.2 |  |
| **Benchmark mix** | 9.923 | 10.174 |
| KWhetstones/s | 20,209 | 20,810 |
| Dhrystones/s | 51,896 | 55,824 |
| Towers, s | 0.179 | 0.170 |
| Quick sort, s | 0.161 | 0.161 |
| Bubble sort, s | 0.312 | 0.312 |
| Queens, s | 0.153 | 0.153 |
| Puzzle, s | 0.313 | 0.315 |
| Permutations, s | 0.204 | 0.200 |
| Integer matrix, s | 0.182 | 0.182 |
| Sieve, s | 0.546 | 0.547 |

There are no figures from a real 6200 yet, which has a 75 MHz clock and 256 KB of second-level cache.
