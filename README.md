<p align="center">
  <img src="docs/logo/logo-fan.svg#gh-light-mode-only" alt="ramusDB" width="320">
  <img src="docs/logo/logo-fan-white.svg#gh-dark-mode-only" alt="ramusDB" width="320">
</p>

RamusDB is an in-memory key-value database written in Zig. It supports branches, so you can fork your data like a git branch and change each copy independently. It speaks the Redis protocol, so `redis-cli` and regular Redis clients work with it.

```sh
zig build server -Doptimize=ReleaseFast    # starts on 127.0.0.1:6380
```

More: [server](docs/SERVER.md), [memory](docs/MEMORY.md), [benchmarks](bench/README.md).
