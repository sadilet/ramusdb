# Branch economics: summary


```
Sat Nov 28 03:26:47 EET 2026
0.17.1
Darwin Adilets-MacBook-Neo.local 25.6.0 Darwin Kernel Version 25.6.0: Sat Jul 11 15:27:21 PDT 2026; root:xnu-12377.161.13~4/RELEASE_ARM64_T8140 arm64
Now drawing from 'AC Power'
```


## 1. Cost of BRANCH vs index size

Engine level (no network). Timings: plain allocator, median of the runs; allocations and bytes: counting-allocator pass.

| keys | runs | fork ns (batch, median) | spread | single p50 ns | single p99 ns | DELBRANCH ns (undiverged) | engine allocs/fork | malloc B/fork | index allocs | index live Δ B | root refs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1k | 5 | 63 | 267% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 10k | 5 | 54 | 179% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 100k | 5 | 61 | 64% | 42 | 125 | 16 | 1.01 | 130 | 0 | 0 | 1001 |
| 1M | 5 | 64 | 80% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 5M | 5 | 66 | 30% | 42 | 125 | 16 | 1.01 | 130 | 0 | 0 | 1001 |

Keys grow 5,000x (1k to 5M); fork time (batch) changes 1.03x. Populate memory per key (malloc): 1k: 111.8 B, 10k: 109.3 B, 100k: 110.9 B, 1M: 111.1 B, 5M: 110.1 B. Clock-read pair costs 18 ns (single-fork columns are quantized to the 24 MHz clock, about 41 ns).

## 2. Write divergence after a fork: update of existing keys

### uniform update, 1M keys, 5 repetitions (arm order rotated)

ns/op per window of writes (median; spread = max/min over repetitions). `uniq` = distinct keys written up to the end of the window.

| writes | uniq | base ns | fork ns | x base | spread | write-on-main ns | x base | spread | drop-parent ns | x base | spread |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 100 | 188 | 492 | 2.62x | 49% | 535 | 2.84x | 55% | 573 | 3.04x | 10% |
| 100-300 | 300 | 183 | 351 | 1.92x | 28% | 353 | 1.93x | 11% | 354 | 1.94x | 21% |
| 300-1k | 1,000 | 212 | 353 | 1.67x | 22% | 322 | 1.52x | 17% | 350 | 1.65x | 11% |
| 1k-3k | 2,995 | 194 | 288 | 1.49x | 83% | 293 | 1.51x | 9% | 298 | 1.54x | 11% |
| 3k-10k | 9,951 | 191 | 261 | 1.37x | 107% | 266 | 1.39x | 8% | 269 | 1.41x | 11% |
| 10k-30k | 29,544 | 190 | 232 | 1.22x | 27% | 233 | 1.22x | 30% | 207 | 1.09x | 26% |
| 30k-100k | 95,133 | 188 | 179 | 0.95x | 15% | 180 | 0.96x | 19% | 198 | 1.06x | 47% |
| 100k-300k | 258,876 | 190 | 148 | 0.78x | 9% | 152 | 0.80x | 21% | 198 | 1.04x | 40% |
| 300k-1M | 631,662 | 190 | 165 | 0.87x | 13% | 179 | 0.94x | 43% | 217 | 1.14x | 28% |

Mutation path of the forked branch per window (exact counts), against the unforked baseline (baseline is always 100% in place, 1 alloc / 92 B per update):

| writes | in place | COW | allocs/op | bytes alloc/op | frees/op | bytes freed/op | in place (write on main) |
|---|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 0.0% | 100.0% | 3.93 | 612 | 0.00 | 0 | 0.0% |
| 100-300 | 0.5% | 99.5% | 3.49 | 492 | 0.00 | 0 | 0.5% |
| 300-1k | 0.9% | 99.1% | 3.20 | 422 | 0.00 | 0 | 0.9% |
| 1k-3k | 2.3% | 97.7% | 2.74 | 309 | 0.00 | 0 | 2.3% |
| 3k-10k | 7.9% | 92.1% | 2.46 | 249 | 0.01 | 1 | 7.9% |
| 10k-30k | 20.1% | 79.9% | 2.15 | 200 | 0.02 | 2 | 20.1% |
| 30k-100k | 41.0% | 59.0% | 1.71 | 134 | 0.06 | 6 | 41.0% |
| 100k-300k | 61.6% | 38.4% | 1.41 | 104 | 0.18 | 17 | 61.6% |
| 300k-1M | 85.2% | 14.8% | 1.15 | 96 | 0.47 | 43 | 85.2% |

Parent dropped after 10k writes (`drop` arm): DELBRANCH of the parent took 2,003 us, freed 2.68 MiB in 26,013 frees (median over 6 runs of the time pass). Share of writes in place in the windows after the drop: 10k-30k: 100%, 30k-100k: 100%, 100k-300k: 100%, 300k-1M: 100%.

### zipf update, 1M keys, 5 repetitions (arm order rotated)

ns/op per window of writes (median; spread = max/min over repetitions). `uniq` = distinct keys written up to the end of the window.

| writes | uniq | base ns | fork ns | x base | spread | write-on-main ns | x base | spread | drop-parent ns | x base | spread |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 86 | 169 | 655 | 3.87x | 125% | 634 | 3.75x | 50% | 663 | 3.92x | 10% |
| 100-300 | 232 | 147 | 270 | 1.84x | 9% | 275 | 1.88x | 23% | 280 | 1.91x | 5% |
| 300-1k | 689 | 141 | 256 | 1.81x | 11% | 254 | 1.80x | 20% | 260 | 1.84x | 8% |
| 1k-3k | 1,855 | 132 | 220 | 1.66x | 13% | 225 | 1.70x | 15% | 219 | 1.65x | 9% |
| 3k-10k | 5,421 | 126 | 186 | 1.48x | 7% | 187 | 1.48x | 38% | 185 | 1.47x | 15% |
| 10k-30k | 14,007 | 125 | 166 | 1.32x | 14% | 172 | 1.37x | 22% | 129 | 1.03x | 9% |
| 30k-100k | 38,451 | 118 | 147 | 1.24x | 12% | 152 | 1.29x | 19% | 121 | 1.03x | 7% |
| 100k-300k | 92,359 | 116 | 128 | 1.11x | 19% | 132 | 1.14x | 15% | 118 | 1.02x | 12% |
| 300k-1M | 223,607 | 120 | 118 | 0.98x | 19% | 118 | 0.98x | 16% | 117 | 0.98x | 32% |

Mutation path of the forked branch per window (exact counts), against the unforked baseline (baseline is always 100% in place, 1 alloc / 92 B per update):

| writes | in place | COW | allocs/op | bytes alloc/op | frees/op | bytes freed/op | in place (write on main) |
|---|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 14.0% | 86.0% | 3.55 | 550 | 0.14 | 13 | 14.0% |
| 100-300 | 27.0% | 73.0% | 2.81 | 392 | 0.27 | 25 | 27.0% |
| 300-1k | 35.0% | 65.0% | 2.49 | 320 | 0.35 | 32 | 35.0% |
| 1k-3k | 42.5% | 57.5% | 2.11 | 244 | 0.42 | 38 | 42.5% |
| 3k-10k | 51.3% | 48.7% | 1.81 | 184 | 0.49 | 45 | 51.3% |
| 10k-30k | 61.6% | 38.4% | 1.59 | 153 | 0.57 | 52 | 61.6% |
| 30k-100k | 73.0% | 27.0% | 1.38 | 125 | 0.65 | 60 | 73.0% |
| 100k-300k | 83.3% | 16.7% | 1.20 | 103 | 0.73 | 67 | 83.3% |
| 300k-1M | 90.9% | 9.1% | 1.10 | 95 | 0.81 | 75 | 90.9% |

Parent dropped after 10k writes (`drop` arm): DELBRANCH of the parent took 1,005 us, freed 1.63 MiB in 14,945 frees (median over 6 runs of the time pass). Share of writes in place in the windows after the drop: 10k-30k: 100%, 30k-100k: 100%, 100k-300k: 100%, 300k-1M: 100%.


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
| 0-100 | 100 | 177 | 428 | 2.42x | 30% | 468 | 2.64x | 20% | 485 | 2.74x | 29% |
| 100-300 | 300 | 152 | 343 | 2.25x | 18% | 328 | 2.15x | 11% | 332 | 2.18x | 3% |
| 300-1k | 1,000 | 150 | 338 | 2.25x | 10% | 319 | 2.12x | 6% | 328 | 2.18x | 11% |
| 1k-3k | 3,000 | 150 | 292 | 1.95x | 11% | 276 | 1.85x | 10% | 288 | 1.93x | 14% |
| 3k-10k | 10,000 | 147 | 261 | 1.77x | 9% | 253 | 1.72x | 8% | 258 | 1.75x | 13% |
| 10k-30k | 30,000 | 146 | 237 | 1.62x | 8% | 230 | 1.57x | 10% | 153 | 1.05x | 9% |
| 30k-100k | 100,000 | 145 | 186 | 1.28x | 9% | 184 | 1.26x | 10% | 145 | 1.00x | 7% |
| 100k-300k | 300,000 | 151 | 160 | 1.06x | 8% | 165 | 1.09x | 31% | 150 | 1.00x | 9% |
| 300k-1M | 1,000,000 | 157 | 165 | 1.05x | 11% | 167 | 1.06x | 27% | 159 | 1.01x | 6% |

Mutation path of the forked branch per window (exact counts), against the unforked baseline (baseline is always 100% in place, 1 alloc / 92 B per update):

| writes | in place | COW | allocs/op | bytes alloc/op | frees/op | bytes freed/op | in place (write on main) |
|---|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 0.0% | 100.0% | 3.95 | 604 | 0.00 | 0 | 0.0% |
| 100-300 | 0.5% | 99.5% | 3.46 | 502 | 0.00 | 0 | 0.5% |
| 300-1k | 1.9% | 98.1% | 3.16 | 418 | 0.01 | 2 | 1.9% |
| 1k-3k | 4.2% | 95.8% | 2.79 | 317 | 0.02 | 4 | 4.2% |
| 3k-10k | 13.5% | 86.5% | 2.55 | 262 | 0.07 | 11 | 13.5% |
| 10k-30k | 34.1% | 65.9% | 2.37 | 233 | 0.18 | 28 | 34.1% |
| 30k-100k | 64.6% | 35.4% | 2.13 | 190 | 0.33 | 51 | 64.6% |
| 100k-300k | 79.0% | 21.0% | 2.03 | 172 | 0.42 | 59 | 79.0% |
| 300k-1M | 86.4% | 13.6% | 2.02 | 161 | 0.51 | 52 | 86.4% |

Parent dropped after 10k writes (`drop` arm): DELBRANCH of the parent took 1,223 us, freed 1.69 MiB in 12,218 frees (median over 6 runs of the time pass). Share of writes in place in the windows after the drop: 10k-30k: 100%, 30k-100k: 100%, 100k-300k: 100%, 300k-1M: 100%.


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
| 1 | 100 | 491 | 491 / 491 | 2,037k | 100.0% | 3.83 |
| 1 | 1,000 | 400 | 400 / 400 | 2,499k | 99.4% | 3.32 |
| 1 | 10,000 | 301 | 301 / 301 | 3,324k | 94.2% | 2.60 |
| 10 | 100 | 381 | 457 / 382 | 2,623k | 100.0% | 3.93 |
| 10 | 1,000 | 334 | 397 / 318 | 2,997k | 99.4% | 3.30 |
| 10 | 10,000 | 264 | 300 / 262 | 3,789k | 94.2% | 2.61 |
| 100 | 100 | 353 | 632 / 370 | 2,830k | 99.9% | 3.92 |
| 100 | 1,000 | 304 | 419 / 330 | 3,284k | 99.4% | 3.30 |
| 100 | 10,000 | 249 | 323 / 285 | 4,014k | 94.4% | 2.61 |

Discarding the branches one by one in creation order, `main` kept (times: plain allocator, median over runs):

| K | w / branch | DELBRANCH median us | max us | freed (median) | ns / freed block | freed = what the branch added | live back to base |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100 | 54.8 | 56.0 | 58.14 KiB | 143 | yes | yes |
| 1 | 1,000 | 434.0 | 435.4 | 441.48 KiB | 131 | yes | yes |
| 1 | 10,000 | 2,472.7 | 2,961.2 | 2.68 MiB | 95 | yes | yes |
| 10 | 100 | 45.1 | 56.6 | 60.00 KiB | 115 | yes | yes |
| 10 | 1,000 | 343.3 | 433.5 | 442.61 KiB | 104 | yes | yes |
| 10 | 10,000 | 2,341.8 | 2,493.4 | 2.69 MiB | 90 | yes | yes |
| 100 | 100 | 35.9 | 56.9 | 59.92 KiB | 92 | yes | yes |
| 100 | 1,000 | 321.9 | 597.7 | 442.25 KiB | 98 | yes | yes |
| 100 | 10,000 | 2,349.6 | 2,761.0 | 2.69 MiB | 90 | yes | yes |

### Discarding `main` first (parent first), then the branches

| K | w / branch | DELBRANCH main us | freed by main | of live | freed by 1st branch | freed by last branch | last branch us | live before | live at the end |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100 | 73.0 | 58.14 KiB | 0.06% | 100.07 MiB | 100.07 MiB | 51,424 | 100.13 MiB | 0 |
| 1 | 1,000 | 514.9 | 441.48 KiB | 0.43% | 100.07 MiB | 100.07 MiB | 51,384 | 100.50 MiB | 0 |
| 1 | 10,000 | 2,735.1 | 2.68 MiB | 2.61% | 100.07 MiB | 100.07 MiB | 48,260 | 102.75 MiB | 0 |
| 10 | 100 | 6.5 | 5.16 KiB | 0.01% | 60.34 KiB | 100.07 MiB | 51,291 | 100.65 MiB | 0 |
| 10 | 1,000 | 12.7 | 12.38 KiB | 0.01% | 440.01 KiB | 100.07 MiB | 49,609 | 104.39 MiB | 0 |
| 10 | 10,000 | 274.1 | 272.25 KiB | 0.21% | 2.69 MiB | 100.07 MiB | 50,162 | 126.98 MiB | 0 |
| 100 | 100 | 1.6 | 264 B | 0.00% | 59.07 KiB | 100.07 MiB | 50,780 | 105.92 MiB | 0 |
| 100 | 1,000 | 8.1 | 8.51 KiB | 0.01% | 442.27 KiB | 100.07 MiB | 50,674 | 143.25 MiB | 0 |
| 100 | 10,000 | 268.2 | 270.96 KiB | 0.07% | 2.70 MiB | 100.07 MiB | 49,900 | 369.46 MiB | 0 |

## 6. Discarding a diverged branch

`main` with 1M keys, `dev` forked, `dev` receives w uniform random updates, then one of the two is deleted. Everything the deleted branch exclusively held is freed in one synchronous call (L35). Times: plain allocator, median of the runs; bytes: counting pass.

Deleting `dev`:

| w | uniq keys | runs | DELBRANCH us | spread | frees | freed (index) | freed (malloc) | ns / free | live == base |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 10k | 9,956 | 3 | 2,553 | 19% | 25,940 | 2.68 MiB | 2.90 MiB | 98 | yes |
| 100k | 95,188 | 3 | 13,170 | 20% | 184,385 | 15.02 MiB | 16.10 MiB | 71 | yes |
| 1M | 632,834 | 3 | 55,317 | 29% | 911,247 | 67.16 MiB | 71.40 MiB | 61 | yes |

Deleting `main`:

| w | uniq keys | runs | DELBRANCH us | spread | frees | freed (index) | freed (malloc) | ns / free | live == base |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 10k | 9,956 | 3 | 2,965 | 13% | 25,940 | 2.68 MiB | 2.90 MiB | 114 | yes |
| 100k | 95,188 | 3 | 14,413 | 23% | 184,385 | 15.02 MiB | 16.10 MiB | 78 | yes |
| 1M | 632,834 | 3 | 52,414 | 16% | 911,247 | 67.16 MiB | 71.40 MiB | 58 | yes |

