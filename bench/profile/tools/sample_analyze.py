#!/usr/bin/env python3
"""Analysis of macOS `sample` call-graph files (server_sample.py writes them).

  sample_analyze.py split      FILE PHASE [PHASE ...]       self samples per phase and function family
  sample_analyze.py alloc-free FILE PHASE                   malloc side vs free side under one phase
  sample_analyze.py lines      FILE PHASE FUNC [SOURCE.zig] self samples of FUNC by source line
  sample_analyze.py threads    FILE                         Ramus server: where the connection threads spend time

PHASE is a function name as `sample` prints it, e.g. engine.set or engine.del; a self sample
belongs to a phase when the phase function is the sample's frame or one of its ancestors.
Example: sample_analyze.py lines results/set/investigation/sample-loop-1m.txt engine.set \\
             trie_index.insertAt src/engine/trie_index.zig
"""
import re
import sys
from collections import defaultdict

PAT = re.compile(r"^([ +!:|]*?)(\d+) (\S.*?)  \(in (.*?)\)")


def read(path):
    lines = open(path).read().split("\n")
    return lines, next(i for i, l in enumerate(lines) if l.startswith("Call graph:")) + 1


def cmd_split(path, phases):
    """Attributes the SELF samples of a call graph to phases and function families.
    For every self sample the phase is the nearest ancestor whose name is one of the given
    functions. Families: malloc/free = libsystem_malloc and the DYLD stubs of malloc/free,
    mem* = bzero/memmove/memset, other = everything else by name."""
    phases = set(phases)
    lines, start = read(path)
    end = next(i for i, l in enumerate(lines) if l.startswith("Total number in stack")) if any(
        l.startswith("Total number in stack") for l in lines) else len(lines)
    stack, nodes = [], []
    for l in lines[start:end]:
        m = PAT.match(l)
        if not m:
            continue
        col, cnt, name, mod = len(m.group(1)), int(m.group(2)), m.group(3).strip(), m.group(4)
        while stack and stack[-1]["col"] >= col:
            stack.pop()
        phase = None
        for s in reversed(stack):
            if s["name"] in phases:
                phase = s["name"]
                break
        if name in phases:
            phase = name
        node = {"col": col, "cnt": cnt, "name": name, "mod": mod, "phase": phase, "kids": 0}
        if stack:
            stack[-1]["kids"] += cnt
        stack.append(node)
        nodes.append(node)

    def family(n):
        if n["mod"] == "libsystem_malloc.dylib" or n["name"].startswith("DYLD-STUB$$") and n["name"][11:] in ("malloc", "free", "_platform_bzero"):
            return "malloc/free"
        if n["mod"] == "libsystem_platform.dylib" or n["name"].startswith("DYLD-STUB$$mem"):
            return "mem* (bzero/memmove/memset)"
        return n["name"]

    agg = defaultdict(lambda: defaultdict(int))
    tot = defaultdict(int)
    for n in nodes:
        self_ = n["cnt"] - n["kids"]
        if self_ <= 0 or n["phase"] is None:
            continue
        agg[n["phase"]][family(n)] += self_
        tot[n["phase"]] += self_
    for ph in sorted(tot):
        print(f"\n{ph}: {tot[ph]} self samples")
        for fam, c in sorted(agg[ph].items(), key=lambda kv: -kv[1])[:10]:
            print(f"  {c:>6} {100 * c / tot[ph]:5.1f}%  {fam}")


def cmd_alloc_free(path, phase):
    """Splits the libsystem_malloc self samples under one phase function into malloc and free side."""
    lines, start = read(path)
    stack, nodes = [], []
    for l in lines[start:]:
        m = PAT.match(l)
        if not m:
            continue
        col, cnt, name, mod = len(m.group(1)), int(m.group(2)), m.group(3).strip(), m.group(4)
        while stack and stack[-1]["col"] >= col:
            stack.pop()
        n = {"col": col, "cnt": cnt, "name": name, "mod": mod, "kids": 0,
             "ph": name == phase or any(s["name"] == phase for s in stack)}
        if stack:
            stack[-1]["kids"] += cnt
        stack.append(n)
        nodes.append(n)
    agg = defaultdict(int)
    tot = 0
    for n in nodes:
        s = n["cnt"] - n["kids"]
        if s <= 0 or not n["ph"]:
            continue
        tot += s
        low = n["name"].lower()
        if n["mod"].startswith("libsystem_malloc") or "dyld-stub$$malloc" in low or "dyld-stub$$free" in low:
            side = "free side" if "free" in low else "malloc side"
            agg[side] += s
        elif n["mod"].startswith("libsystem_platform"):
            agg["mem* (bzero etc.)"] += s
        else:
            agg["program code"] += s
    print(f"{phase}: {tot} self samples")
    for k, v in sorted(agg.items(), key=lambda kv: -kv[1]):
        print(f"  {v:>6} {100 * v / tot:5.1f}%  {k}")


def cmd_lines(path, phase, func, srcpath=None):
    """Self samples of one function, by source line, under one phase function."""
    src = open(srcpath).read().split("\n") if srcpath else None
    lines, start = read(path)
    stack, nodes = [], []
    for l in lines[start:]:
        m = PAT.match(l)
        if not m:
            continue
        col, cnt, name = len(m.group(1)), int(m.group(2)), m.group(3).strip()
        ln = re.search(r"\.zig:(\d+)\s*$", l)
        while stack and stack[-1]["col"] >= col:
            stack.pop()
        ph = any(s["name"] == phase for s in reversed(stack)) or name == phase
        n = {"col": col, "cnt": cnt, "name": name, "ph": ph, "kids": 0, "ln": int(ln.group(1)) if ln else 0}
        if stack:
            stack[-1]["kids"] += cnt
        stack.append(n)
        nodes.append(n)
    by, tot = defaultdict(int), 0
    for n in nodes:
        s = n["cnt"] - n["kids"]
        if s > 0 and n["ph"] and n["name"] == func:
            by[n["ln"]] += s
            tot += s
    print(f"{func} self samples under {phase}: {tot}")
    for ln, c in sorted(by.items(), key=lambda kv: -kv[1])[:12]:
        text = src[ln - 1].strip() if src and ln else "?"
        print(f"{c:5} {100 * c / tot:5.1f}%  line {ln}: {text}")


def cmd_threads(path):
    """Classifies the CONNECTION-THREAD samples of a `sample` file of the Ramus server.

    A thread is a connection thread if its stacks contain `Io.Group.concurrent` (the task that
    runs serveConnection). Idle pool threads (parked in __ulock_wait2 without any connection
    frame), the accept thread and the main thread are excluded: they would otherwise be
    mistaken for contention. Self samples of the connection threads are put in buckets:
      mutex wait   a frame under Server.execute / the command mutex lock: __ulock_wait*, psynch, pthread_mutex
      recv         __recvmsg ... (waiting for the client)
      send         __sendmsg ...
      insert compute  trie_index.* (insertAt, releaseNode, tryUpdateInPlace, ...), malloc/free, mem*, hash
      other        everything else (RESP parse, reply formatting, dispatch)
    """
    lines, start = read(path)
    threads = []
    cur = None
    stack = []
    for l in lines[start:]:
        if l.startswith("Total number in stack") or l.startswith("Sort by top of stack"):
            break
        # thread header lines ("    N Thread_...") do not contain "(in ...)": split the call graph on them
        if re.match(r"^    \d+ Thread_", l):
            cur = []
            threads.append(cur)
            stack = []
            continue
        m = PAT.match(l)
        if not m or cur is None:
            continue
        col, cnt, name, mod = len(m.group(1)), int(m.group(2)), m.group(3).strip(), m.group(4)
        while stack and stack[-1]["col"] >= col:
            stack.pop()
        node = {"col": col, "cnt": cnt, "name": name, "mod": mod, "kids": 0}
        if stack:
            stack[-1]["kids"] += cnt
        stack.append(node)
        cur.append(node)

    def bucket(n):
        nm = n["name"]
        lo = nm.lower()
        if re.search(r"ulock_wait|psynch|pthread_mutex|unfair_lock", lo):
            return "mutex wait (parked)"
        if re.search(r"recvmsg|recvfrom|^__read$|^read$", lo):
            return "recv (waiting for the client)"
        if re.search(r"sendmsg|sendto|^write$|__write", lo):
            return "send"
        if n["mod"].startswith("libsystem_malloc") or re.search(r"dyld-stub\$\$(malloc|free)", lo) or lo in ("malloc", "free", "_free"):
            return "malloc/free"
        if n["mod"].startswith("libsystem_platform") or re.search(r"memmove|memcpy|memset|bzero", lo):
            return "mem* (copy/zero)"
        if nm.startswith("engine.trie_index.") or nm.startswith("trie_index."):
            return "index: " + nm.split("trie_index.", 1)[1]
        if re.search(r"wyhash|mem\.eql", lo):
            return "hash / key compare"
        return "other: " + nm

    is_conn = [any("Group.concurrent" in n["name"] for n in t) for t in threads]
    agg = defaultdict(int)
    per_thread = []
    for t, ok in zip(threads, is_conn):
        if not ok:
            continue
        tot = 0
        for n in t:
            s = n["cnt"] - n["kids"]
            if s > 0:
                agg[bucket(n)] += s
                tot += s
        per_thread.append(tot)
    tot = sum(agg.values())
    print(f"threads in sample: {len(threads)}; connection threads: {sum(is_conn)}; samples per connection thread: {per_thread}")
    print(f"connection-thread self samples: {tot}")
    for b, c in sorted(agg.items(), key=lambda kv: -kv[1])[:16]:
        print(f"  {c:>7} {100 * c / tot:5.1f}%  {b}")
    park = agg.get("mutex wait (parked)", 0)
    recv = agg.get("recv (waiting for the client)", 0)
    send = agg.get("send", 0)
    comp = sum(c for b, c in agg.items() if b.startswith(("index:", "malloc/free", "mem*", "hash")))
    other = tot - park - recv - send - comp
    print(f"\nconnection-thread time: mutex-parked {100 * park / tot:.1f}%  recv {100 * recv / tot:.1f}%  send {100 * send / tot:.1f}%  "
          f"index+allocator compute {100 * comp / tot:.1f}%  other (parse/format/dispatch) {100 * other / tot:.1f}%")


COMMANDS = {"split": (cmd_split, 2, None), "alloc-free": (cmd_alloc_free, 2, 2), "lines": (cmd_lines, 3, 4),
            "threads": (cmd_threads, 1, 1)}


def main():
    a = sys.argv[1:]
    if not a or a[0] not in COMMANDS:
        sys.exit(__doc__)
    fn, lo, hi = COMMANDS[a[0]]
    rest = a[1:]
    if len(rest) < lo or (hi is not None and len(rest) > hi):
        sys.exit(__doc__)
    if a[0] == "split":
        fn(rest[0], rest[1:])
    else:
        fn(*rest)


if __name__ == "__main__":
    main()
