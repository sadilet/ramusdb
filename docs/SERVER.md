# RamusDB network server

`ramusdb-server` exposes the RamusDB engine over TCP using RESP2, the Redis wire
protocol, so `redis-cli` and ordinary Redis client libraries can talk to it. The engine is
the same one the library uses (`src/engine/`); the server only adds a network front end
and does not store or branch anything itself.

## Start the server

```sh
zig build server                      # builds and runs on 127.0.0.1:6380
zig build server -- --port 6379       # options go after --
zig build                             # or build once and run the binary
./zig-out/bin/ramusdb-server --addr 127.0.0.1 --port 6380
```

| Option | Default | Meaning |
|---|---|---|
| `--addr ADDRESS` | `127.0.0.1` | IPv4 or IPv6 address literal to listen on. |
| `--port PORT` | `6380` | TCP port. `0` picks a free port (printed at start-up). |
| `--max-connections N` | `1024` | More clients than this are told `-ERR max number of clients reached` and closed. |
| `--reuse-address` | off | Sets `SO_REUSEADDR` **and** `SO_REUSEPORT` (see Limitations, L41). |
| `-h`, `--help` | | Print usage. |

The server starts with an empty engine that has one branch, `main`. Data lives in memory
only and is gone when the process exits. Stop it with Ctrl-C.

The server has no authentication or encryption. It listens on loopback by default; think
before binding it to anything else.

## Production build

`zig build server` uses Zig's default optimization mode, **Debug**, which is slow and
meant for development. For a real run, build with an optimization mode and install:

```sh
# Recommended: optimized, but keeps Zig's safety checks (bounds, overflow, assertions).
zig build -Doptimize=ReleaseSafe -p ./dist
# Fastest: removes the safety checks; a bug then becomes undefined behavior, not a crash.
zig build -Doptimize=ReleaseFast -p ./dist

./dist/bin/ramusdb-server --addr 127.0.0.1 --port 6380
```

`-p DIR` is the install prefix, so the binary is `DIR/bin/ramusdb-server` (one executable of about
0.5 MB with no runtime files; the `-linux-musl` targets below give a fully static one). `-p /usr/local` installs it system-wide.

To build for another machine, add `-Dtarget`, for example for a Linux server from macOS:

```sh
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl -p ./dist-linux
zig build -Doptimize=ReleaseSafe -Dtarget=aarch64-linux-musl -p ./dist-linux-arm
```

Which mode: `ReleaseSafe` is the sensible default for a database, because an out-of-range
index or an overflow stops the process instead of corrupting data. Measured on one Apple
silicon machine with `redis-benchmark -t set,get -n 200000 -c 50` against loopback:
unpipelined, both modes reach about 125-145k requests per second (the network round trip
dominates). With `-P 16` pipelining, `GET` was about 1.9M (ReleaseSafe) and 2.1M
(ReleaseFast) requests per second and `SET` 0.65M and 1.8M. Choose `ReleaseFast` only after
measuring that you need it.

What the server does **not** do for you, and a production setup has to provide:

- **No persistence.** Everything is in memory and lost on exit.
- **No authentication or TLS.** Keep the default `127.0.0.1`, or put it behind something
  that provides both (an SSH tunnel, a VPN, a TLS proxy such as `stunnel`). Do not bind
  `0.0.0.0` on an untrusted network.
- **No daemon mode or signal handling.** Run it under a supervisor (`systemd`, `launchd`,
  `supervisord`, a container) that restarts it; Ctrl-C and SIGTERM just end the process.
  Output goes to stderr.
- **Limits** (see Limitations L39): 1024 connections by default (`--max-connections`),
  no idle timeout, up to about 64 MiB of buffered input per connection.

A minimal `systemd` unit:

```ini
[Service]
ExecStart=/usr/local/bin/ramusdb-server --addr 127.0.0.1 --port 6380
Restart=on-failure
DynamicUser=yes
```

## Use it with redis-cli

```sh
redis-cli -p 6380
```

(`redis-cli --pipe`, `-x`, and `-3` all work; with `-3` it falls back to RESP2.)

```text
127.0.0.1:6380> SET foo bar
OK
127.0.0.1:6380> GET foo
"bar"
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

(`redis-cli -p 6379` works the same if you started the server with `--port 6379`.)

**The selected branch belongs to the connection.** Each `redis-cli` process is one
connection and starts on `main`. This is why the session above must be typed in one
interactive `redis-cli` (or piped into one):

```sh
printf 'SET foo bar\nBRANCH dev\nUSE dev\nSET foo baz\nGET foo\nUSE main\nGET foo\n' | redis-cli -p 6380
```

Running `redis-cli -p 6380 USE dev` and then `redis-cli -p 6380 GET foo` as two commands
reads `main` the second time, because the second command is a new connection. Another
client that is connected at the same time is never affected by your `USE`.

Values may contain spaces and any bytes (quote them in `redis-cli`):
`SET "hello world" "a b  c"`. `redis-cli -x SET key < file` stores a file's bytes.

## Commands

Command names are case-insensitive; keys, values and branch names are case-sensitive
byte strings. The number of arguments is checked exactly.

| Command | Reply | Notes |
|---|---|---|
| `GET key` | bulk string, or null (`$-1`) | Reads the connection's selected branch. |
| `SET key value` | `+OK` | Writes to the selected branch. |
| `DEL key` | `:1` if the key existed, `:0` if not | One key only. |
| `BRANCH name` | `+OK` | Creates `name` from the connection's *selected* branch (not necessarily `main`), sharing structure with it. Does not select it. `-ERR branch 'name' already exists` if taken. |
| `USE name` | `+OK` | Selects `name` for this connection only. `-ERR branch 'name' does not exist` otherwise. |
| `BRANCHES` | array of bulk strings | Every branch name, sorted. The same for all connections. |
| `DELBRANCH name` | `+OK` | Deletes a branch and frees what only it held. Refused for `main` and for the branch this connection has selected (see below). |
| `PING [message]` | `+PONG`, or the message as a bulk string | |
| `ECHO message` | the message as a bulk string | |
| `HELLO [2]` | array: `server`, `ramusdb`, `proto`, `2`, `mode`, `standalone` | RESP2 only. `HELLO 3` gets `-NOPROTO sorry, this protocol version is not supported`, after which clients such as `redis-cli -3` continue in RESP2. |
| `QUIT` | `+OK`, then the server closes the connection | |

Errors are RESP error replies and the connection stays open:

| Situation | Reply |
|---|---|
| Unknown command | `-ERR unknown command 'NAME'` |
| Wrong number of arguments | `-ERR wrong number of arguments for 'get' command` |
| Missing / existing branch | `-ERR branch 'x' does not exist` / `-ERR branch 'x' already exists` |
| `DELBRANCH main` | `-ERR cannot delete the default branch 'main'` |
| `DELBRANCH` of the connection's own branch | `-ERR cannot delete the branch selected by this connection; USE another branch first` |
| Allocation failure in the engine | `-OOM out of memory` (the branch is unchanged) |

A *malformed request* gets `-ERR Protocol error: <reason>` and the connection is closed,
because the byte stream cannot be re-synchronized.

**Deleting branches.** `main` cannot be deleted: every new connection starts on it and
`BRANCH` is based on the selected branch, so without `main` the server would be unusable
until restarted. A connection also cannot delete the branch it is standing on. Other
connections are not asked: if one of them has the deleted branch selected, its next
commands get `-ERR branch 'x' does not exist` until it runs `USE` (for example `USE main`).
The memory only that branch used is freed immediately. A deleted name can be created again;
the new branch starts as a copy of the then-selected branch, not of the old data.

Branch semantics are exactly the engine's: every branch is a complete, independently
readable version of the data. There is no overlay and no lookup in a parent branch.
Writes to one branch never change another.

## RESP2 support

Requests are arrays of bulk strings, which is what `redis-cli` and client libraries send,
or inline commands (below). Replies use simple strings, errors, integers, arrays, bulk
strings and the null bulk string.

**Inline commands** are plain text lines, so the server can be used with `nc` or `telnet`
and `redis-cli --pipe` can finish its handshake:

```sh
printf 'PING\r\nSET x "a b"\r\nGET x\r\nQUIT\r\n' | nc 127.0.0.1 6380
```

A request is inline if it does not start with `*`. Arguments are separated by whitespace;
inside double quotes the escapes `\n \r \t \b \a \xHH \" \\` work, and inside single quotes
only `\'` does. A closing quote must be followed by whitespace or the end of the line;
otherwise (or if a quote is never closed) the server replies
`-ERR Protocol error: unbalanced quotes in request` and closes the connection. The line
ends at `\n` (a `\r` before it is dropped); blank lines are ignored.

The parser does not assume that a TCP read ends where a command ends. It handles a command
split across any number of reads, many commands in one read, and arbitrary bytes inside
bulk strings (length-prefixed, so spaces and CRLF in values are fine).

Limits (constants in `Limits`, `src/server/resp.zig`): 1024 arguments per command, 64 MiB
per bulk string, 64 bytes per `*`/`$` header line, 64 KiB per inline line.

Not supported: RESP3 (`HELLO 3` is refused), pub/sub, transactions, and every command not
listed above. `redis-cli --pipe` works.

## Architecture

```
src/server_main.zig      CLI: parses options, starts the server on a fresh Engine
src/server/server.zig    TCP: listener, accept loop, one task per connection, the engine lock
src/server/connection.zig  one client: input buffer, framing loop, owns the Session (no I/O)
src/server/session.zig   connection-local state: the selected branch (an owned name copy)
src/server/commands.zig  validates arguments, calls the Engine, writes the RESP reply
src/server/resp.zig      RESP2 parser and reply encoders (no I/O, no engine)
src/engine/…             the existing engine, unchanged
```

Dependencies point one way: `server` → `connection` → `commands` → `resp`, `session`,
`Engine`. The engine knows nothing about networking and stays usable on its own.

**Execution model.** Zig 0.17 networking goes through `std.Io`. Every connection is its own
task (`Io.Group.concurrent`), so an idle or slow client never blocks the others. Commands
run one at a time: a single `Io.Mutex` is held while a connection executes the commands it
has received, and never during socket I/O. The engine is single-threaded and always sees
one caller. A GET's value is copied into the reply buffer while the lock is held, which
respects the engine's rule that a `get` slice is short-lived.

`Connection` has no sockets, so the exact code the server runs is tested with plain byte
strings (partial reads, pipelining, malformed input). `server.zig` only moves bytes.

**Connection lifecycle.** A task owns its socket, input buffer, reply buffer and session
and releases all of them on every exit path: end of stream, reset, protocol error, QUIT,
server shutdown. Replies are queued in memory and flushed when the pipeline is drained, or
every 64 KiB for long pipelines. An idle connection frees the input buffer of a large
request. `Server.run` ends by canceling every connection and waiting for the tasks.

## Tests

```sh
zig build test                              # everything; the Debug run takes about a minute
zig build test -Doptimize=ReleaseSafe       # the same tests in a few seconds
```

| File | What it covers |
|---|---|
| `src/tests/resp_test.zig` | Parser (incl. every prefix of a request, limits, malformed input, inline commands with quotes and escapes), reply encoders. |
| `src/tests/commands_test.zig` | Commands, arity, errors, branch isolation, connection-local selection, `BRANCHES`/`DELBRANCH` (including memory returned and the deleted-under-another-connection case), `ECHO`/`HELLO`, inline commands, framing across reads, pipelining, protocol errors, out-of-memory, through `Connection` (no sockets). |
| `src/tests/server_test.zig` | Real loopback TCP: sessions, inline commands, multiple clients, branch deletion across clients, partial reads with pauses, 3 MiB values, disconnects (mid-command, without reading replies), connection limit, shutdown, address errors. |

The socket tests need loopback networking and bind port 0 (a free port).
