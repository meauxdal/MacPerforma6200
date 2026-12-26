# Performance on hardware

Speedometer 4.02 (PowerPC native) under System 7.5.5 on a DE10-Nano, 8 MB, 13-inch monitor, one iteration each. All figures are ratios to a Quadra 605, unless they are seconds. Its graphics test needs a monochrome mode and is skipped. The disk test ran on a SCSI image.

| | A01 |
| --- | --- |
| Commit | 0158854 |
| Clock | 60 MHz |
| CPU core | import plus first timing changes |
| Second-level cache | none |
| **CPU** | 3.064 |
| **Disk** | 1.779 |
| **Math** | 162.2 |
| **Benchmark mix** | 9.923 |
| KWhetstones/s | 20,209 |
| Dhrystones/s | 51,896 |
| Towers, s | 0.179 |
| Quick sort, s | 0.161 |
| Bubble sort, s | 0.312 |
| Queens, s | 0.153 |
| Puzzle, s | 0.313 |
| Permutations, s | 0.204 |
| Integer matrix, s | 0.182 |
| Sieve, s | 0.546 |

There are no figures from a real 6200 yet, which has a 75 MHz clock and 256 KB of second-level cache.
