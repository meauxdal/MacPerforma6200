# Performance on hardware

Speedometer 4.02 (PowerPC native) under System 7.5.5 on a DE10-Nano, 8 MB, 13-inch monitor, one iteration each. All figures are ratios to a Quadra 605, unless they are seconds. Its graphics test needs a monochrome mode and is skipped. The disk test ran on a SCSI image.

| | A01 | A02 | A03 |
| --- | --- | --- | --- |
| Commit | 0158854 | 567b30f | 5418c63 |
| Clock | 60 MHz | 60 MHz | 60 MHz |
| CPU core | import plus first timing changes | reworked, pipelined FPU | reworked, pipelined FPU |
| Second-level cache | none | none | 128 KB |
| **CPU** | 3.064 |  | 3.239 |
| **Disk** | 1.779 |  | 1.994 |
| **Math** | 162.2 |  | 166.4 |
| **Benchmark mix** | 9.923 | 10.174 | 10.427 |
| KWhetstones/s | 20,209 | 20,810 | 21,250 |
| Dhrystones/s | 51,896 | 55,824 | 57,453 |
| Towers, s | 0.179 | 0.170 | 0.167 |
| Quick sort, s | 0.161 | 0.161 | 0.155 |
| Bubble sort, s | 0.312 | 0.312 | 0.306 |
| Queens, s | 0.153 | 0.153 | 0.150 |
| Puzzle, s | 0.313 | 0.315 | 0.304 |
| Permutations, s | 0.204 | 0.200 | 0.196 |
| Integer matrix, s | 0.182 | 0.182 | 0.171 |
| Sieve, s | 0.546 | 0.547 | 0.527 |

There are no figures from a real 6200 yet, which has a 75 MHz clock and 256 KB of second-level cache.
