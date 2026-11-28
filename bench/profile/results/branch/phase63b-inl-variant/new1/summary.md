# Branch economics: summary


```
Sat Nov 28 02:07:34 EET 2026
0.17.1
Darwin Adilets-MacBook-Neo.local 25.6.0 Darwin Kernel Version 25.6.0: Sat Jul 11 15:27:21 PDT 2026; root:xnu-12377.161.13~4/RELEASE_ARM64_T8140 arm64
Now drawing from 'AC Power'
```


## 1. Cost of BRANCH vs index size

Engine level (no network). Timings: plain allocator, median of the runs; allocations and bytes: counting-allocator pass.

| keys | runs | fork ns (batch, median) | spread | single p50 ns | single p99 ns | DELBRANCH ns (undiverged) | engine allocs/fork | malloc B/fork | index allocs | index live Δ B | root refs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1k | 5 | 64 | 24% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 10k | 5 | 55 | 8% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 100k | 5 | 58 | 25% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 1M | 5 | 63 | 11% | 42 | 125 | 15 | 1.01 | 130 | 0 | 0 | 1001 |
| 5M | 5 | 72 | 34% | 42 | 125 | 16 | 1.01 | 130 | 0 | 0 | 1001 |

Keys grow 5,000x (1k to 5M); fork time (batch) changes 1.11x. Populate memory per key (malloc): 1k: 111.8 B, 10k: 109.3 B, 100k: 110.9 B, 1M: 111.1 B, 5M: 110.1 B. Clock-read pair costs 17 ns (single-fork columns are quantized to the 24 MHz clock, about 41 ns).

## 2. Write divergence after a fork: update of existing keys

### uniform update, 1M keys, 5 repetitions (arm order rotated)

ns/op per window of writes (median; spread = max/min over repetitions). `uniq` = distinct keys written up to the end of the window.

| writes | uniq | base ns | fork ns | x base | spread | write-on-main ns | x base | spread | drop-parent ns | x base | spread |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 100 | 153 | 454 | 2.97x | 24% | 473 | 3.09x | 54% | 461 | 3.01x | 18% |
| 100-300 | 300 | 142 | 331 | 2.33x | 24% | 363 | 2.55x | 14% | 349 | 2.45x | 10% |
| 300-1k | 1,000 | 139 | 316 | 2.27x | 13% | 327 | 2.35x | 11% | 318 | 2.29x | 13% |
| 1k-3k | 2,995 | 144 | 276 | 1.91x | 5% | 285 | 1.97x | 8% | 277 | 1.92x | 25% |
| 3k-10k | 9,951 | 142 | 244 | 1.72x | 7% | 251 | 1.77x | 3% | 246 | 1.73x | 47% |
| 10k-30k | 29,544 | 137 | 221 | 1.62x | 5% | 222 | 1.62x | 11% | 139 | 1.02x | 21% |
| 30k-100k | 95,133 | 137 | 172 | 1.26x | 3% | 170 | 1.24x | 4% | 137 | 1.00x | 30% |
| 100k-300k | 258,876 | 146 | 146 | 1.00x | 5% | 144 | 0.98x | 4% | 143 | 0.98x | 29% |
| 300k-1M | 631,662 | 168 | 168 | 1.00x | 16% | 161 | 0.96x | 29% | 158 | 0.94x | 45% |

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

Parent dropped after 10k writes (`drop` arm): DELBRANCH of the parent took 1,724 us, freed 2.68 MiB in 26,013 frees (median over 6 runs of the time pass). Share of writes in place in the windows after the drop: 10k-30k: 100%, 30k-100k: 100%, 100k-300k: 100%, 300k-1M: 100%.

### zipf update, 1M keys, 5 repetitions (arm order rotated)

ns/op per window of writes (median; spread = max/min over repetitions). `uniq` = distinct keys written up to the end of the window.

| writes | uniq | base ns | fork ns | x base | spread | write-on-main ns | x base | spread | drop-parent ns | x base | spread |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 0-100 | 86 | 131 | 396 | 3.02x | 11% | 424 | 3.23x | 9% | 420 | 3.20x | 12% |
| 100-300 | 232 | 117 | 266 | 2.27x | 13% | 279 | 2.39x | 25% | 276 | 2.36x | 20% |
| 300-1k | 689 | 111 | 251 | 2.26x | 7% | 248 | 2.23x | 8% | 248 | 2.23x | 19% |
| 1k-3k | 1,855 | 113 | 213 | 1.88x | 5% | 215 | 1.90x | 9% | 209 | 1.84x | 17% |
| 3k-10k | 5,421 | 110 | 181 | 1.65x | 6% | 182 | 1.65x | 8% | 176 | 1.59x | 12% |
| 10k-30k | 14,007 | 113 | 159 | 1.41x | 33% | 161 | 1.43x | 15% | 109 | 0.96x | 19% |
| 30k-100k | 38,451 | 112 | 142 | 1.27x | 11% | 143 | 1.28x | 19% | 108 | 0.96x | 32% |
| 100k-300k | 92,359 | 114 | 125 | 1.09x | 27% | 125 | 1.09x | 11% | 109 | 0.95x | 28% |
| 300k-1M | 223,607 | 129 | 114 | 0.88x | 23% | 114 | 0.89x | 8% | 110 | 0.85x | 28% |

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

Parent dropped after 10k writes (`drop` arm): DELBRANCH of the parent took 957 us, freed 1.63 MiB in 14,945 frees (median over 6 runs of the time pass). Share of writes in place in the windows after the drop: 10k-30k: 100%, 30k-100k: 100%, 100k-300k: 100%, 300k-1M: 100%.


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
| 0-100 | 100 | 181 | 511 | 2.83x | 25% | 582 | 3.22x | 46% | 604 | 3.34x | 22% |
| 100-300 | 300 | 166 | 342 | 2.06x | 14% | 333 | 2.01x | 9% | 322 | 1.94x | 21% |
| 300-1k | 1,000 | 163 | 334 | 2.05x | 11% | 320 | 1.96x | 7% | 316 | 1.94x | 12% |
| 1k-3k | 3,000 | 163 | 291 | 1.79x | 8% | 274 | 1.69x | 10% | 286 | 1.76x | 14% |
| 3k-10k | 10,000 | 162 | 260 | 1.60x | 6% | 261 | 1.60x | 10% | 251 | 1.54x | 10% |
| 10k-30k | 30,000 | 161 | 230 | 1.43x | 10% | 240 | 1.49x | 16% | 156 | 0.97x | 7% |
| 30k-100k | 100,000 | 155 | 216 | 1.39x | 30% | 199 | 1.28x | 14% | 149 | 0.96x | 2% |
| 100k-300k | 300,000 | 149 | 164 | 1.10x | 89% | 157 | 1.05x | 13% | 146 | 0.98x | 4% |
| 300k-1M | 1,000,000 | 160 | 169 | 1.06x | 80% | 164 | 1.03x | 17% | 156 | 0.98x | 9% |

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

Parent dropped after 10k writes (`drop` arm): DELBRANCH of the parent took 1,214 us, freed 1.69 MiB in 12,218 frees (median over 6 runs of the time pass). Share of writes in place in the windows after the drop: 10k-30k: 100%, 30k-100k: 100%, 100k-300k: 100%, 300k-1M: 100%.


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
| 1 | 100 | 403 | 403 / 403 | 2,482k | 100.0% | 3.83 |
| 1 | 1,000 | 365 | 365 / 365 | 2,741k | 99.4% | 3.32 |
| 1 | 10,000 | 279 | 279 / 279 | 3,586k | 94.2% | 2.60 |
| 10 | 100 | 415 | 490 / 398 | 2,411k | 100.0% | 3.93 |
| 10 | 1,000 | 332 | 357 / 325 | 3,009k | 99.4% | 3.30 |
| 10 | 10,000 | 260 | 285 / 246 | 3,851k | 94.2% | 2.61 |
| 100 | 100 | 342 | 510 / 361 | 2,923k | 99.9% | 3.92 |
| 100 | 1,000 | 297 | 397 / 303 | 3,363k | 99.4% | 3.30 |
| 100 | 10,000 | 249 | 312 / 294 | 4,023k | 94.4% | 2.61 |

Discarding the branches one by one in creation order, `main` kept (times: plain allocator, median over runs):

| K | w / branch | DELBRANCH median us | max us | freed (median) | ns / freed block | freed = what the branch added | live back to base |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100 | 54.8 | 54.8 | 58.14 KiB | 143 | yes | yes |
| 1 | 1,000 | 426.4 | 444.2 | 441.48 KiB | 128 | yes | yes |
| 1 | 10,000 | 2,473.0 | 2,512.0 | 2.68 MiB | 95 | yes | yes |
| 10 | 100 | 45.9 | 57.0 | 60.00 KiB | 117 | yes | yes |
| 10 | 1,000 | 333.8 | 435.2 | 442.61 KiB | 101 | yes | yes |
| 10 | 10,000 | 2,326.3 | 2,539.5 | 2.69 MiB | 89 | yes | yes |
| 100 | 100 | 36.1 | 84.5 | 59.92 KiB | 92 | yes | yes |
| 100 | 1,000 | 308.4 | 432.8 | 442.25 KiB | 94 | yes | yes |
| 100 | 10,000 | 2,271.1 | 13,663.4 | 2.69 MiB | 87 | yes | yes |

### Discarding `main` first (parent first), then the branches

| K | w / branch | DELBRANCH main us | freed by main | of live | freed by 1st branch | freed by last branch | last branch us | live before | live at the end |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100 | 75.8 | 58.14 KiB | 0.06% | 100.07 MiB | 100.07 MiB | 54,287 | 100.13 MiB | 0 |
| 1 | 1,000 | 516.0 | 441.48 KiB | 0.43% | 100.07 MiB | 100.07 MiB | 47,974 | 100.50 MiB | 0 |
| 1 | 10,000 | 2,813.5 | 2.68 MiB | 2.61% | 100.07 MiB | 100.07 MiB | 49,048 | 102.75 MiB | 0 |
| 10 | 100 | 5.6 | 5.16 KiB | 0.01% | 60.34 KiB | 100.07 MiB | 48,367 | 100.65 MiB | 0 |
| 10 | 1,000 | 12.6 | 12.38 KiB | 0.01% | 440.01 KiB | 100.07 MiB | 48,228 | 104.39 MiB | 0 |
| 10 | 10,000 | 262.1 | 272.25 KiB | 0.21% | 2.69 MiB | 100.07 MiB | 50,288 | 126.98 MiB | 0 |
| 100 | 100 | 1.4 | 264 B | 0.00% | 59.07 KiB | 100.07 MiB | 53,473 | 105.92 MiB | 0 |
| 100 | 1,000 | 8.2 | 8.51 KiB | 0.01% | 442.27 KiB | 100.07 MiB | 49,329 | 143.25 MiB | 0 |
| 100 | 10,000 | 287.8 | 270.96 KiB | 0.07% | 2.70 MiB | 100.07 MiB | 55,724 | 369.46 MiB | 0 |

## 6. Discarding a diverged branch

`main` with 1M keys, `dev` forked, `dev` receives w uniform random updates, then one of the two is deleted. Everything the deleted branch exclusively held is freed in one synchronous call (L35). Times: plain allocator, median of the runs; bytes: counting pass.

Deleting `dev`:

| w | uniq keys | runs | DELBRANCH us | spread | frees | freed (index) | freed (malloc) | ns / free | live == base |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 10k | 9,956 | 3 | 2,325 | 10% | 25,940 | 2.68 MiB | 2.90 MiB | 90 | yes |
| 100k | 95,188 | 3 | 13,019 | 10% | 184,385 | 15.02 MiB | 16.10 MiB | 71 | yes |
| 1M | 632,834 | 3 | 56,818 | 22% | 911,247 | 67.16 MiB | 71.40 MiB | 62 | yes |

Deleting `main`:

| w | uniq keys | runs | DELBRANCH us | spread | frees | freed (index) | freed (malloc) | ns / free | live == base |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 10k | 9,956 | 3 | 2,931 | 6% | 25,940 | 2.68 MiB | 2.90 MiB | 113 | yes |
| 100k | 95,188 | 3 | 13,833 | 5% | 184,385 | 15.02 MiB | 16.10 MiB | 75 | yes |
| 1M | 632,834 | 3 | 49,022 | 19% | 911,247 | 67.16 MiB | 71.40 MiB | 54 | yes |

