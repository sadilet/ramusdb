# Phase 6.4b exclusive-DEL gate, pooled over rot_final and rot_probe (final code, interleaved)

| exclusive Engine.del, 20k-DEL window | base median (IQR) | new median (IQR) | new/base | ctl/base | runs |
|---|---|---|---|---|---|
| 100000 keys uniform hit | 123.2 (117-132) | 124.3 (117-136) | 1.009 | 0.994 | 60/60 |
| 100000 keys zipf hit | 122.5 (116-129) | 132.8 (119-140) | 1.083 | 1.030 | 60/60 |
| 1000000 keys uniform hit | 239.5 (225-299) | 256.1 (236-284) | 1.070 | 1.026 | 60/60 |
| 1000000 keys uniform miss | 64.7 (62-69) | 65.4 (63-70) | 1.011 | 1.005 | 60/60 |
| 1000000 keys zipf hit | 243.2 (226-294) | 256.1 (232-282) | 1.053 | 1.014 | 60/60 |
