<p align="center">
  <img src="docs/logo/logo-fan.svg#gh-light-mode-only" alt="ramusDB" width="320">
  <img src="docs/logo/logo-fan-white.svg#gh-dark-mode-only" alt="ramusDB" width="320">
</p>

**RamusDB is an experimental in-memory key-value database, written in Zig, built around cheap, independently writable branches.** Fork your data like a git branch in nanoseconds, change each copy independently, and connect with `redis-cli`. You pay only for the memory as branches diverge.

**Questions, bugs: [join the Discord](https://discord.gg/MBcJMvvfw).**

## Branches

`BRANCH dev` creates a branch without copying any data. Both branches point at the same root; a write copies only the path it touches.

```mermaid
flowchart LR
    subgraph s1["1. after BRANCH dev: one shared root"]
        direction TB
        m1(["main"]) --> r1(("root"))
        d1(["dev"]) --> r1
        r1 --> a1["subtree A"]
        r1 --> b1["subtree B"]
    end
    subgraph s2["2. after SET on dev: only the path is copied"]
        direction TB
        m2(["main"]) --> r2(("root"))
        d2(["dev"]) --> r3(("root'"))
        r2 --> a2["subtree A"]
        r2 --> b2["subtree B"]
        r3 --> a2
        r3 --> b3["subtree B' (copy)"]
    end
    s1 --> s2
```

- **Cheap branch creation:** a new branch retains the source branch's root; nothing is copied.
- **Shared data structures:** each branch is a complete version of a persistent, reference-counted HAMT; unchanged subtrees are shared by every branch that contains them.
- **Independent mutations via copy-on-write:** a write never changes another branch. A branch that exclusively owns its path mutates it in place; a shared path is copied first.

```sh
zig build server -Doptimize=ReleaseFast    # starts on 127.0.0.1:6380
redis-cli -p 6380                          # in another terminal
```

```text
127.0.0.1:6380> SET foo bar
OK
127.0.0.1:6380> BRANCH dev
OK
127.0.0.1:6380> USE dev
OK
127.0.0.1:6380> SET foo baz
OK
127.0.0.1:6380> GET foo
"baz"
127.0.0.1:6380> USE main
OK
127.0.0.1:6380> GET foo
"bar"
```

The server implements `GET`, `SET`, `DEL`, `BRANCH`, `USE`, `BRANCHES`, `DELBRANCH`, `PING`, `ECHO`, `HELLO` and `QUIT`. It is not a Redis replacement: no persistence, no authentication, no RESP3, no other Redis commands ([details](docs/SERVER.md)).

## Benchmark snapshot: RamusDB vs Redis

![RamusDB vs Redis: GET throughput, GET latency and SET of new keys](docs/bench/readme-snapshot.svg)

Plain key-value operations on a single branch (`main`), same C load generator for both servers, loopback TCP, Redis 8.12.0 with persistence off and one I/O thread, on one Apple A18 Pro laptop. Throughput and latency are separate charts: latency is the per-command round trip seen by the client.

> **Preliminary.** One small machine, short measurement windows, client and servers sharing cores. The GET runs are 3 repetitions of 3 s on 100k keys, taken at an earlier commit (`3ca9030`); the SET runs are 5 repetitions of 0.8-1.5 s. In the GET runs RamusDB used about 2-2.5 cores of server CPU against 0.7-0.9 for Redis. DEL is not shown: RamusDB is ahead with 1 client and behind (0.73x) with 8. Branch operations are not benchmarked here. Methodology, other workloads and raw data: [`bench/README.md`](bench/README.md), [`mini-demo` summary](bench/results/mini-demo/summary.txt). Regenerate the chart from those files with `python3 bench/readme_chart.py`.

## Cost of a write on a branch

![Writes on a forked branch, before and after: time and bytes per write](docs/bench/readme-cow.svg)

A write on a branch that still shares its tree with another branch used to copy the whole path from the root. Now it mutates what the branch owns exclusively and copies only the shared part. Results and memory are the same, the writes are cheaper: with 1M keys and a fork that keeps writing existing keys while `main` is alive, 289 → 164 ns and 336 → 104 B per write over the first million writes (1.76x; before the change). New keys: 1.5x. Zipf-distributed keys: 1.5x. The chart shows the overhead that remains compared with a branch that was never forked: about twice the time right after a fork, gone after roughly 30k writes.

> **Preliminary.** One laptop, in-process (no network), uniform keys unless stated. A write on a branch that owns its path was not changed (92 B, 170-180 ns here); the first writes after a fork still cost up to twice that. DEL on a fork got the same treatment in Phase 6.4b (1.7x-2.5x faster at 1M keys during the first 300k writes after a fork, 64-87% fewer bytes; [`DEL_COW_REPORT.md`](bench/profile/reports/DEL_COW_REPORT.md) section 10), with a possible cost of up to about 8% on an unforked DEL ([L92](LIMITATIONS.md)). A cost of up to about 10% on that exclusive update cannot be excluded ([L87](LIMITATIONS.md)). Methodology and raw data: [`COW_REPORT.md`](bench/profile/reports/COW_REPORT.md) (section 10). Regenerate the chart from the result files with `python3 bench/readme_cow_chart.py`.

## More

- [`docs/SERVER.md`](docs/SERVER.md): commands, RESP support, production build, architecture of the server.
- [`docs/MEMORY.md`](docs/MEMORY.md): how the index and branches own and free memory.
- [`docs/TESTING.md`](docs/TESTING.md): test tiers, ownership verification, randomized branch-isolation fuzz, mutation survey.
- [`bench/README.md`](bench/README.md): benchmark suite, methodology and results.
- [`LIMITATIONS.md`](LIMITATIONS.md): known limitations, bugs and assumptions.

## License

Apache License 2.0, see [`LICENSE`](LICENSE). The vendored C library in [`vendor/hamt`](vendor/hamt) keeps its own MIT license.
