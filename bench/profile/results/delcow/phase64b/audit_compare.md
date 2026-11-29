# Phase 6.4b reclamation audit of Engine.del (final code), base vs new

| arm dist warm W0 M | checkIndex | live bytes (base = new) | census = live | frees / bytes on dropping the fork (base = new) | live after drop | identical |
|---|---|---|---|---|---|---|
| prod uniform del 100000 20000 | ok/ok | 110727960 | True | 56445 / 5796880 | 104931080 | True |
| prod uniform set 0 1000 | ok/ok | 105277440 | True | 1915 / 346360 | 104931080 | True |
| prod uniform set 0 1000000 | ok/ok | 104931080 | True | 0 / 0 | 104931080 | True |
| prod uniform set 10000 2500 | ok/ok | 108048624 | True | 28345 / 3117544 | 104931080 | True |
| prod uniform set 100000 20000 | ok/ok | 120599648 | True | 184938 / 15668568 | 104931080 | True |
| prod uniform set 1000000 20000 | ok/ok | 173865312 | True | 890716 / 68934232 | 104931080 | True |
| prod zipf set 0 1000 | ok/ok | 105277024 | True | 1895 / 345944 | 104931080 | True |
| prod zipf set 10000 2500 | ok/ok | 106848432 | True | 16094 / 1917352 | 104931080 | True |
| prod zipf set 100000 20000 | ok/ok | 112858560 | True | 80241 / 7927480 | 104931080 | True |
| prod zipf set 1000000 20000 | ok/ok | 128525992 | True | 296962 / 23594912 | 104931080 | True |
| prod_solo uniform set 0 1000 | ok/ok | 104824952 | True | 0 / 0 | 104824952 | True |
| prod_solo uniform set 10000 2500 | ok/ok | 104665208 | True | 0 / 0 | 104665208 | True |
| prod_solo uniform set 100000 20000 | ok/ok | 102803768 | True | 0 / 0 | 102803768 | True |
| prod_solo uniform set 1000000 20000 | ok/ok | 102803768 | True | 0 / 0 | 102803768 | True |
| prod_solo zipf set 0 1000 | ok/ok | 104824776 | True | 0 / 0 | 104824776 | True |
| prod_solo zipf set 10000 2500 | ok/ok | 104664808 | True | 0 / 0 | 104664808 | True |
| prod_solo zipf set 100000 20000 | ok/ok | 102803528 | True | 0 / 0 | 102803528 | True |
| prod_solo zipf set 1000000 20000 | ok/ok | 102803528 | True | 0 / 0 | 102803528 | True |
