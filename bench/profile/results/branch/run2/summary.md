# Branch economics: summary


```
Sat Nov 28 00:16:23 EET 2026
0.17.1
Darwin Adilets-MacBook-Neo.local 25.6.0 Darwin Kernel Version 25.6.0: Sat Jul 11 15:27:21 PDT 2026; root:xnu-12377.161.13~4/RELEASE_ARM64_T8140 arm64
Now drawing from 'AC Power'
```


## 1. Cost of BRANCH vs index size

Engine level (no network). Timings: plain allocator, median of the runs; allocations and bytes: counting-allocator pass.

| keys | runs | fork ns (batch, median) | spread | single p50 ns | single p99 ns | DELBRANCH ns (undiverged) | engine allocs/fork | malloc B/fork | index allocs | index live Δ B | root refs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1k | 5 | 63 | 30% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 10k | 5 | 53 | 22% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 100k | 5 | 56 | 24% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 1M | 5 | 59 | 6% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 5M | 5 | 62 | 150% | 42 | 125 | 16 | 1.01 | 130 | 0 | 0 | 1001 |

Keys grow 5,000x (1k to 5M); fork time (batch) changes 0.97x. Populate memory per key (malloc): 1k: 111.8 B, 10k: 109.2 B, 100k: 110.9 B, 1M: 111.1 B, 5M: 110.1 B. Clock-read pair costs 17 ns (single-fork columns are quantized to the 24 MHz clock, about 41 ns).

## 2. Write divergence after a fork: update of existing keys

### uniform update, 1M keys, 5 repetitions (arm order rotated)

ns/op per window of writes (median; spread = max/min over repetitions). `uniq` = distinct keys written up to the end of the window.

| writes | uniq | base ns | fork ns | x base | spread | write-on-main ns | x base | spread | drop-parent ns | x base | spread |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 100 | 185 | 583 | 3.15x | 17% | 631 | 3.41x | 34% | 664 | 3.59x | 7% |
| 100-300 | 300 | 145 | 502 | 3.46x | 4% | 519 | 3.58x | 68% | 502 | 3.46x | 9% |
| 300-1k | 1,000 | 152 | 514 | 3.39x | 5% | 512 | 3.37x | 7% | 514 | 3.38x | 8% |
| 1k-3k | 2,995 | 150 | 533 | 3.55x | 4% | 536 | 3.56x | 8% | 520 | 3.45x | 7% |
| 3k-10k | 9,951 | 154 | 515 | 3.34x | 8% | 515 | 3.34x | 3% | 512 | 3.33x | 5% |
| 10k-30k | 29,544 | 154 | 505 | 3.27x | 9% | 510 | 3.31x | 7% | 162 | 1.05x | 5% |
| 30k-100k | 95,133 | 155 | 425 | 2.74x | 8% | 419 | 2.70x | 5% | 157 | 1.01x | 7% |
| 100k-300k | 258,876 | 158 | 333 | 2.11x | 4% | 324 | 2.05x | 6% | 156 | 0.99x | 6% |
| 300k-1M | 631,662 | 163 | 232 | 1.43x | 3% | 230 | 1.41x | 4% | 166 | 1.02x | 10% |

Mutation path of the forked branch per window (exact counts), against the unforked baseline (baseline is always 100% in place, 1 alloc / 92 B per update):

| writes | in place | COW | allocs/op | bytes alloc/op | frees/op | bytes freed/op | in place (write on main) |
|---|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 0.0% | 100.0% | 5.66 | 1069 | 1.73 | 457 | 0.0% |
| 100-300 | 0.5% | 99.5% | 5.66 | 1064 | 2.17 | 572 | 0.5% |
| 300-1k | 0.9% | 99.1% | 5.62 | 1062 | 2.42 | 639 | 0.9% |
| 1k-3k | 2.3% | 97.7% | 5.55 | 1047 | 2.81 | 739 | 2.3% |
| 3k-10k | 7.9% | 92.1% | 5.33 | 994 | 2.87 | 746 | 7.9% |
| 10k-30k | 20.1% | 79.9% | 4.81 | 876 | 2.67 | 678 | 20.1% |
| 30k-100k | 41.0% | 59.0% | 3.91 | 674 | 2.26 | 546 | 41.0% |
| 100k-300k | 61.6% | 38.4% | 2.94 | 472 | 1.71 | 384 | 61.6% |
| 300k-1M | 85.2% | 14.8% | 1.75 | 238 | 1.06 | 185 | 85.2% |

Parent dropped after 10k writes (`drop` arm): DELBRANCH of the parent took 1,813 us, freed 2.68 MiB in 26,013 frees (median over 6 runs of the time pass). Share of writes in place in the windows after the drop: 10k-30k: 100%, 30k-100k: 100%, 100k-300k: 100%, 300k-1M: 100%.

### zipf update, 1M keys, 5 repetitions (arm order rotated)

ns/op per window of writes (median; spread = max/min over repetitions). `uniq` = distinct keys written up to the end of the window.

| writes | uniq | base ns | fork ns | x base | spread | write-on-main ns | x base | spread | drop-parent ns | x base | spread |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 86 | 158 | 502 | 3.17x | 31% | 567 | 3.58x | 34% | 546 | 3.45x | 15% |
| 100-300 | 232 | 109 | 398 | 3.64x | 8% | 406 | 3.72x | 6% | 399 | 3.65x | 11% |
| 300-1k | 689 | 114 | 382 | 3.34x | 6% | 383 | 3.35x | 9% | 379 | 3.31x | 12% |
| 1k-3k | 1,855 | 113 | 360 | 3.20x | 7% | 361 | 3.20x | 10% | 358 | 3.17x | 11% |
| 3k-10k | 5,421 | 110 | 327 | 2.96x | 7% | 326 | 2.95x | 8% | 319 | 2.89x | 12% |
| 10k-30k | 14,007 | 112 | 294 | 2.62x | 3% | 296 | 2.64x | 14% | 112 | 1.00x | 9% |
| 30k-100k | 38,451 | 110 | 251 | 2.27x | 2% | 257 | 2.32x | 13% | 110 | 1.00x | 9% |
| 100k-300k | 92,359 | 110 | 201 | 1.83x | 3% | 202 | 1.84x | 5% | 110 | 1.00x | 8% |
| 300k-1M | 223,607 | 112 | 160 | 1.43x | 2% | 161 | 1.44x | 2% | 111 | 1.00x | 6% |

Mutation path of the forked branch per window (exact counts), against the unforked baseline (baseline is always 100% in place, 1 alloc / 92 B per update):

| writes | in place | COW | allocs/op | bytes alloc/op | frees/op | bytes freed/op | in place (write on main) |
|---|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 14.0% | 86.0% | 5.01 | 935 | 1.60 | 398 | 14.0% |
| 100-300 | 27.0% | 73.0% | 4.38 | 806 | 1.83 | 438 | 27.0% |
| 300-1k | 35.0% | 65.0% | 4.04 | 730 | 1.90 | 442 | 35.0% |
| 1k-3k | 42.5% | 57.5% | 3.67 | 655 | 1.98 | 449 | 42.5% |
| 3k-10k | 51.3% | 48.7% | 3.27 | 568 | 1.96 | 429 | 51.3% |
| 10k-30k | 61.6% | 38.4% | 2.81 | 468 | 1.79 | 368 | 61.6% |
| 30k-100k | 73.0% | 27.0% | 2.29 | 357 | 1.57 | 292 | 73.0% |
| 100k-300k | 83.3% | 16.7% | 1.82 | 256 | 1.36 | 221 | 83.3% |
| 300k-1M | 90.9% | 9.1% | 1.46 | 182 | 1.17 | 162 | 90.9% |

Parent dropped after 10k writes (`drop` arm): DELBRANCH of the parent took 959 us, freed 1.63 MiB in 14,945 frees (median over 6 runs of the time pass). Share of writes in place in the windows after the drop: 10k-30k: 100%, 30k-100k: 100%, 100k-300k: 100%, 300k-1M: 100%.


## 3. Memory of a diverging fork (update of existing keys)

### uniform update, 1M keys

| writes | uniq keys | Δ live (index) | Δ live (malloc) | Δ live, unforked | B / unique key | B / write | dev only | main only | shared | live / 2 full copies | tables shared |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | 0 | 0 B | 0 B | 0 B | - | - | 0 B | 0 B | 100.07 MiB | 50.0% | 100.0% |
| 100 | 100 | 59.77 KiB | 68.64 KiB | 0 B | 612 | 612 | 59.77 KiB | 59.77 KiB | 100.01 MiB | 50.0% | 99.9% |
| 300 | 300 | 155.76 KiB | 177.50 KiB | 0 B | 532 | 532 | 155.76 KiB | 155.76 KiB | 99.92 MiB | 50.1% | 99.7% |
| 1,000 | 1,000 | 444.56 KiB | 501.19 KiB | 0 B | 455 | 455 | 444.56 KiB | 444.56 KiB | 99.64 MiB | 50.2% | 99.2% |
| 3,000 | 2,995 | 1.02 MiB | 1.13 MiB | 0 B | 358 | 357 | 1.02 MiB | 1.02 MiB | 99.05 MiB | 50.5% | 98.1% |
| 10,000 | 9,951 | 2.68 MiB | 2.91 MiB | 0 B | 282 | 281 | 2.68 MiB | 2.68 MiB | 97.39 MiB | 51.3% | 94.8% |
| 30,000 | 29,544 | 6.45 MiB | 6.94 MiB | 0 B | 229 | 226 | 6.45 MiB | 6.45 MiB | 93.62 MiB | 53.2% | 87.3% |
| 100,000 | 95,133 | 15.01 MiB | 16.08 MiB | 0 B | 165 | 157 | 15.01 MiB | 15.01 MiB | 85.06 MiB | 57.5% | 71.1% |
| 300,000 | 258,876 | 31.68 MiB | 33.85 MiB | 0 B | 128 | 111 | 31.68 MiB | 31.68 MiB | 68.39 MiB | 65.8% | 44.7% |
| 1,000,000 | 631,662 | 67.04 MiB | 71.28 MiB | 0 B | 111 | 70 | 67.04 MiB | 67.04 MiB | 33.03 MiB | 83.5% | 9.8% |

Reading: `Δ live` is memory added since the fork; the unforked baseline adds nothing (an update replaces an entry of the same size). `dev only` / `main only` are bytes reachable from one branch alone, `shared` from both (census). Index live bytes equal the census total at every row: yes.

### zipf update, 1M keys

| writes | uniq keys | Δ live (index) | Δ live (malloc) | Δ live, unforked | B / unique key | B / write | dev only | main only | shared | live / 2 full copies | tables shared |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | 0 | 0 B | 0 B | 0 B | - | - | 0 B | 0 B | 100.07 MiB | 50.0% | 100.0% |
| 100 | 86 | 52.41 KiB | 60.34 KiB | 0 B | 624 | 537 | 52.41 KiB | 52.41 KiB | 100.02 MiB | 50.0% | 99.9% |
| 300 | 232 | 124.21 KiB | 141.75 KiB | 0 B | 548 | 424 | 124.21 KiB | 124.21 KiB | 99.95 MiB | 50.1% | 99.8% |
| 1,000 | 689 | 321.20 KiB | 362.89 KiB | 0 B | 477 | 329 | 321.20 KiB | 321.20 KiB | 99.76 MiB | 50.2% | 99.5% |
| 3,000 | 1,855 | 723.32 KiB | 805.88 KiB | 0 B | 399 | 247 | 723.32 KiB | 723.32 KiB | 99.36 MiB | 50.4% | 98.7% |
| 10,000 | 5,421 | 1.63 MiB | 1.79 MiB | 0 B | 316 | 171 | 1.63 MiB | 1.63 MiB | 98.44 MiB | 50.8% | 96.9% |
| 30,000 | 14,007 | 3.55 MiB | 3.84 MiB | 0 B | 266 | 124 | 3.55 MiB | 3.55 MiB | 96.52 MiB | 51.8% | 93.1% |
| 100,000 | 38,451 | 7.88 MiB | 8.46 MiB | 0 B | 215 | 83 | 7.88 MiB | 7.88 MiB | 92.19 MiB | 53.9% | 84.5% |
| 300,000 | 92,359 | 14.70 MiB | 15.76 MiB | 0 B | 167 | 51 | 14.70 MiB | 14.70 MiB | 85.37 MiB | 57.3% | 71.6% |
| 1,000,000 | 223,607 | 28.19 MiB | 30.14 MiB | 0 B | 132 | 30 | 28.19 MiB | 28.19 MiB | 71.88 MiB | 64.1% | 49.7% |

Reading: `Δ live` is memory added since the fork; the unforked baseline adds nothing (an update replaces an entry of the same size). `dev only` / `main only` are bytes reachable from one branch alone, `shared` from both (census). Index live bytes equal the census total at every row: yes.


## 4. Write divergence after a fork: insert of new keys

### uniform insert, 1M keys, 5 repetitions (arm order rotated)

ns/op per window of writes (median; spread = max/min over repetitions). `uniq` = distinct keys written up to the end of the window.

| writes | uniq | base ns | fork ns | x base | spread | write-on-main ns | x base | spread | drop-parent ns | x base | spread |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 100 | 161 | 585 | 3.63x | 31% | 591 | 3.66x | 17% | 620 | 3.85x | 11% |
| 100-300 | 300 | 150 | 501 | 3.34x | 16% | 484 | 3.22x | 5% | 501 | 3.34x | 15% |
| 300-1k | 1,000 | 150 | 518 | 3.45x | 9% | 512 | 3.41x | 4% | 541 | 3.60x | 11% |
| 1k-3k | 3,000 | 146 | 522 | 3.58x | 9% | 509 | 3.49x | 118% | 531 | 3.64x | 11% |
| 3k-10k | 10,000 | 147 | 492 | 3.34x | 8% | 485 | 3.29x | 4% | 492 | 3.34x | 12% |
| 10k-30k | 30,000 | 148 | 432 | 2.93x | 9% | 433 | 2.93x | 7% | 156 | 1.06x | 12% |
| 30k-100k | 100,000 | 144 | 328 | 2.28x | 4% | 336 | 2.33x | 7% | 146 | 1.02x | 13% |
| 100k-300k | 300,000 | 144 | 260 | 1.80x | 6% | 260 | 1.80x | 1% | 143 | 0.99x | 13% |
| 300k-1M | 1,000,000 | 150 | 229 | 1.53x | 5% | 231 | 1.54x | 3% | 149 | 1.00x | 7% |

Mutation path of the forked branch per window (exact counts), against the unforked baseline (baseline is always 100% in place, 1 alloc / 92 B per update):

| writes | in place | COW | allocs/op | bytes alloc/op | frees/op | bytes freed/op | in place (write on main) |
|---|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 0.0% | 100.0% | 5.72 | 1072 | 1.77 | 467 | 0.0% |
| 100-300 | 0.5% | 99.5% | 5.58 | 1063 | 2.12 | 561 | 0.5% |
| 300-1k | 1.9% | 98.1% | 5.58 | 1055 | 2.42 | 639 | 1.9% |
| 1k-3k | 4.2% | 95.8% | 5.51 | 1034 | 2.74 | 720 | 4.2% |
| 3k-10k | 13.5% | 86.5% | 5.18 | 952 | 2.70 | 701 | 13.5% |
| 10k-30k | 34.1% | 65.9% | 4.46 | 773 | 2.26 | 568 | 34.1% |
| 30k-100k | 64.6% | 35.4% | 3.38 | 504 | 1.59 | 365 | 64.6% |
| 100k-300k | 79.0% | 21.0% | 2.86 | 376 | 1.25 | 263 | 79.0% |
| 300k-1M | 86.4% | 13.6% | 2.56 | 297 | 1.05 | 188 | 86.4% |

Parent dropped after 10k writes (`drop` arm): DELBRANCH of the parent took 1,157 us, freed 1.69 MiB in 12,218 frees (median over 6 runs of the time pass). Share of writes in place in the windows after the drop: 10k-30k: 100%, 30k-100k: 100%, 100k-300k: 100%, 300k-1M: 100%.


## 4b. Memory of a fork that inserts new keys

### uniform insert, 1M keys

| writes | uniq keys | Δ live (index) | Δ live (malloc) | Δ live, unforked | B / unique key | B / write | dev only | main only | shared | live / 2 full copies | tables shared |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | 0 | 0 B | 0 B | 0 B | - | - | 0 B | 0 B | 100.07 MiB | 50.0% | 100.0% |
| 100 | 100 | 59.01 KiB | 67.75 KiB | 10.42 KiB | 604 | 604 | 59.01 KiB | 48.59 KiB | 100.02 MiB | 50.0% | 99.9% |
| 300 | 300 | 157.11 KiB | 178.77 KiB | 31.12 KiB | 536 | 536 | 157.11 KiB | 125.98 KiB | 99.95 MiB | 50.1% | 99.7% |
| 1,000 | 1,000 | 441.90 KiB | 496.84 KiB | 103.50 KiB | 453 | 453 | 441.90 KiB | 338.40 KiB | 99.74 MiB | 50.2% | 99.3% |
| 3,000 | 3,000 | 1.03 MiB | 1.14 MiB | 311.47 KiB | 360 | 360 | 1.03 MiB | 741.80 KiB | 99.35 MiB | 50.4% | 98.1% |
| 10,000 | 10,000 | 2.71 MiB | 2.93 MiB | 1.01 MiB | 284 | 284 | 2.71 MiB | 1.69 MiB | 98.38 MiB | 51.1% | 94.8% |
| 30,000 | 30,000 | 6.61 MiB | 7.11 MiB | 3.04 MiB | 231 | 231 | 6.61 MiB | 3.57 MiB | 96.50 MiB | 52.5% | 87.5% |
| 100,000 | 100,000 | 15.93 MiB | 17.06 MiB | 10.15 MiB | 167 | 167 | 15.93 MiB | 5.78 MiB | 94.29 MiB | 55.2% | 72.5% |
| 300,000 | 300,000 | 37.50 MiB | 40.04 MiB | 30.44 MiB | 131 | 131 | 37.50 MiB | 7.06 MiB | 93.01 MiB | 59.7% | 49.1% |
| 1,000,000 | 1,000,000 | 110.65 MiB | 117.54 MiB | 101.18 MiB | 116 | 116 | 110.65 MiB | 9.47 MiB | 90.60 MiB | 69.9% | 16.7% |

Reading: `Δ live` is memory added since the fork; the unforked baseline adds only the new keys. `dev only` / `main only` are bytes reachable from one branch alone, `shared` from both (census). Index live bytes equal the census total at every row: yes.


## 5. Many branches: memory per branch and per diverged key

1M keys in `main`; K branches forked from it, then **each branch writes its own w distinct keys** (disjoint sets, each key once, uniform random). Index = exact bytes the trie requested; malloc = bytes libc reserved.

| K | w / branch | Δ live after K forks | malloc B / fork | Δ per branch (median) | min - max | B / diverged key (index) | B / diverged key (malloc) | total added | B / key over all | added vs base size | live vs (K+1) full copies | index - census |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100 | 0 B | 16 | 58.14 KiB | 58.14 KiB - 58.14 KiB | 595 | 682 | 58.14 KiB | 595 | 0.1% | 50.03% | 0 |
| 1 | 1,000 | 0 B | 16 | 441.48 KiB | 441.48 KiB - 441.48 KiB | 452 | 508 | 441.48 KiB | 452 | 0.4% | 50.22% | 0 |
| 1 | 10,000 | 0 B | 16 | 2.68 MiB | 2.68 MiB - 2.68 MiB | 281 | 305 | 2.68 MiB | 281 | 2.7% | 51.34% | 0 |
| 10 | 100 | 0 B | 61 | 60.00 KiB | 59.28 KiB - 60.56 KiB | 614 | 705 | 598.86 KiB | 613 | 0.6% | 9.14% | 0 |
| 10 | 1,000 | 0 B | 61 | 442.61 KiB | 438.20 KiB - 444.52 KiB | 453 | 510 | 4.32 MiB | 453 | 4.3% | 9.48% | 0 |
| 10 | 10,000 | 0 B | 61 | 2.69 MiB | 2.68 MiB - 2.70 MiB | 282 | 306 | 26.91 MiB | 282 | 26.9% | 11.54% | 0 |
| 100 | 100 | 0 B | 83 | 59.92 KiB | 57.73 KiB - 61.45 KiB | 614 | 704 | 5.85 MiB | 613 | 5.8% | 1.05% | 0 |
| 100 | 1,000 | 0 B | 83 | 442.25 KiB | 436.96 KiB - 449.83 KiB | 453 | 510 | 43.18 MiB | 453 | 43.2% | 1.42% | 0 |
| 100 | 10,000 | 0 B | 83 | 2.69 MiB | 2.68 MiB - 2.71 MiB | 283 | 306 | 269.39 MiB | 282 | 269.2% | 3.66% | 0 |

Time and mutation path of the divergence writes themselves (plain allocator, median over the runs; every branch starts shared with `main` and K-1 others, so the early writes are COW):

| K | w / branch | ns/op (median branch) | first / last branch | writes/s | COW share | allocs/op |
|---|---:|---:|---:|---:|---:|---:|
| 1 | 100 | 570 | 570 / 570 | 1,754k | 100.0% | 5.61 |
| 1 | 1,000 | 562 | 562 / 562 | 1,781k | 99.4% | 5.65 |
| 1 | 10,000 | 553 | 553 / 553 | 1,810k | 94.2% | 5.41 |
| 10 | 100 | 517 | 607 / 530 | 1,933k | 100.0% | 5.67 |
| 10 | 1,000 | 516 | 553 / 503 | 1,939k | 99.4% | 5.63 |
| 10 | 10,000 | 534 | 550 / 522 | 1,872k | 94.2% | 5.40 |
| 100 | 100 | 472 | 778 / 476 | 2,121k | 99.9% | 5.64 |
| 100 | 1,000 | 508 | 562 / 588 | 1,967k | 99.4% | 5.62 |
| 100 | 10,000 | 533 | 606 / 526 | 1,877k | 94.4% | 5.42 |

Discarding the branches one by one in creation order, `main` kept (times: plain allocator, median over runs):

| K | w / branch | DELBRANCH median us | max us | freed (median) | ns / freed block | freed = what the branch added | live back to base |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100 | 52.8 | 53.0 | 58.14 KiB | 138 | yes | yes |
| 1 | 1,000 | 417.7 | 422.2 | 441.48 KiB | 126 | yes | yes |
| 1 | 10,000 | 2,466.0 | 2,513.2 | 2.68 MiB | 95 | yes | yes |
| 10 | 100 | 44.3 | 59.5 | 60.00 KiB | 113 | yes | yes |
| 10 | 1,000 | 333.9 | 412.9 | 442.61 KiB | 101 | yes | yes |
| 10 | 10,000 | 2,321.0 | 2,499.5 | 2.69 MiB | 89 | yes | yes |
| 100 | 100 | 35.9 | 68.7 | 59.92 KiB | 92 | yes | yes |
| 100 | 1,000 | 307.7 | 421.5 | 442.25 KiB | 93 | yes | yes |
| 100 | 10,000 | 2,246.8 | 3,578.8 | 2.69 MiB | 86 | yes | yes |

### Discarding `main` first (parent first), then the branches

| K | w / branch | DELBRANCH main us | freed by main | of live | freed by 1st branch | freed by last branch | last branch us | live before | live at the end |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100 | 72.9 | 58.14 KiB | 0.06% | 100.07 MiB | 100.07 MiB | 49,931 | 100.13 MiB | 0 |
| 1 | 1,000 | 498.0 | 441.48 KiB | 0.43% | 100.07 MiB | 100.07 MiB | 47,699 | 100.50 MiB | 0 |
| 1 | 10,000 | 2,720.1 | 2.68 MiB | 2.61% | 100.07 MiB | 100.07 MiB | 47,924 | 102.75 MiB | 0 |
| 10 | 100 | 5.5 | 5.16 KiB | 0.01% | 60.34 KiB | 100.07 MiB | 46,970 | 100.65 MiB | 0 |
| 10 | 1,000 | 12.4 | 12.38 KiB | 0.01% | 440.01 KiB | 100.07 MiB | 47,038 | 104.39 MiB | 0 |
| 10 | 10,000 | 248.6 | 272.25 KiB | 0.21% | 2.69 MiB | 100.07 MiB | 47,060 | 126.98 MiB | 0 |
| 100 | 100 | 0.9 | 264 B | 0.00% | 59.07 KiB | 100.07 MiB | 47,565 | 105.92 MiB | 0 |
| 100 | 1,000 | 7.9 | 8.51 KiB | 0.01% | 442.27 KiB | 100.07 MiB | 46,736 | 143.25 MiB | 0 |
| 100 | 10,000 | 245.9 | 270.96 KiB | 0.07% | 2.70 MiB | 100.07 MiB | 45,820 | 369.46 MiB | 0 |

## 6. Discarding a diverged branch

`main` with 1M keys, `dev` forked, `dev` receives w uniform random updates, then one of the two is deleted. Everything the deleted branch exclusively held is freed in one synchronous call (L35). Times: plain allocator, median of the runs; bytes: counting pass.

Deleting `dev`:

| w | uniq keys | runs | DELBRANCH us | spread | frees | freed (index) | freed (malloc) | ns / free | live == base |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 10k | 9,956 | 3 | 2,308 | 5% | 25,940 | 2.68 MiB | 2.90 MiB | 89 | yes |
| 100k | 95,188 | 3 | 12,630 | 2% | 184,385 | 15.02 MiB | 16.10 MiB | 68 | yes |
| 1M | 632,834 | 3 | 61,187 | 36% | 911,247 | 67.16 MiB | 71.40 MiB | 67 | yes |

Deleting `main`:

| w | uniq keys | runs | DELBRANCH us | spread | frees | freed (index) | freed (malloc) | ns / free | live == base |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 10k | 9,956 | 3 | 2,787 | 5% | 25,940 | 2.68 MiB | 2.90 MiB | 107 | yes |
| 100k | 95,188 | 3 | 13,161 | 19% | 184,385 | 15.02 MiB | 16.10 MiB | 71 | yes |
| 1M | 632,834 | 3 | 45,159 | 1% | 911,247 | 67.16 MiB | 71.40 MiB | 50 | yes |

