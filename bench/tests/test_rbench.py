"""Correctness tests for the load generator, run against a fake RESP server.

The point is to prove that rbench does NOT silently accept bad behaviour: error replies,
wrong values, missing keys, wrong DEL results, dropped connections and hangs must all
show up as failed operations and an invalid run, while a correct server gives a clean
valid run, and the budgets/early-termination flags behave as specified.

    python3 -m unittest discover -s bench/tests -v        (needs bench/build/rbench)
"""
import json
import socket
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

RBENCH = Path(__file__).resolve().parents[1] / "build" / "rbench"


class FakeServer:
    """Correct in-memory GET/SET/DEL/PING server, with one injectable misbehaviour.

    mode: None | "err" | "wrong_len" | "null" | "drop" | "hang" | "del0" | "wrong_key"
    The misbehaviour starts after `after` GETs (or SETs for "err_set") have been served.
    """

    def __init__(self, mode=None, after=0):
        self.mode, self.after = mode, after
        self.data = {}
        self.gets = 0
        self.lock = threading.Lock()
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(64)
        self.port = self.sock.getsockname()[1]
        self.stop = False
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while not self.stop:
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(c,), daemon=True).start()

    @staticmethod
    def read_cmd(f):
        line = f.readline()
        if not line:
            return None
        assert line[:1] == b"*", line
        n = int(line[1:])
        args = []
        for _ in range(n):
            ln = int(f.readline()[1:])
            args.append(f.read(ln + 2)[:-2])
        return args

    def serve(self, c):
        f = c.makefile("rb")
        try:
            while True:
                a = self.read_cmd(f)
                if a is None:
                    return
                cmd = a[0].upper()
                if cmd == b"PING":
                    c.sendall(b"+PONG\r\n")
                elif cmd == b"SET":
                    if self.mode == "err_set" and self.gets >= self.after:
                        c.sendall(b"-ERR boom\r\n")
                        continue
                    with self.lock:
                        self.data[a[1]] = a[2]
                    c.sendall(b"+OK\r\n")
                elif cmd == b"GET":
                    with self.lock:
                        self.gets += 1
                        misbehave = self.gets > self.after
                        v = self.data.get(a[1])
                    if misbehave and self.mode == "err":
                        c.sendall(b"-ERR boom\r\n")
                    elif misbehave and self.mode == "wrong_len" and v is not None:
                        v = v[:-1]
                        c.sendall(b"$%d\r\n%s\r\n" % (len(v), v))
                    elif misbehave and self.mode == "wrong_key" and v is not None:
                        v = b"deadbeef" + v[8:]
                        c.sendall(b"$%d\r\n%s\r\n" % (len(v), v))
                    elif misbehave and self.mode == "null":
                        c.sendall(b"$-1\r\n")
                    elif misbehave and self.mode == "drop":
                        c.close()
                        return
                    elif misbehave and self.mode == "hang":
                        threading.Event().wait(30)
                        return
                    elif v is None:
                        c.sendall(b"$-1\r\n")
                    else:
                        c.sendall(b"$%d\r\n%s\r\n" % (len(v), v))
                elif cmd == b"DEL":
                    with self.lock:
                        existed = self.data.pop(a[1], None) is not None
                    if self.mode == "del0":
                        existed = False
                    c.sendall(b":%d\r\n" % (1 if existed else 0))
                else:
                    c.sendall(b"-ERR unknown command\r\n")
        except (OSError, AssertionError, ValueError):
            pass
        finally:
            try:
                c.close()
            except OSError:
                pass

    def close(self):
        self.stop = True
        self.sock.close()


def run_rbench(server, **kw):
    opts = {"workload": "get", "clients": 2, "pipeline": 4, "keys": 5000, "warmup": 0.3, "duration": 1,
            "io-timeout": 2, "seed": 7}
    opts.update({k.replace("_", "-"): v for k, v in kw.items()})
    with tempfile.TemporaryDirectory() as d:
        out = Path(d) / "r.json"
        cmd = [str(RBENCH), "--port", str(server.port), "--json", str(out)]
        for k, v in opts.items():
            if v is True:
                cmd.append(f"--{k}")
            else:
                cmd += [f"--{k}", str(v)]
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        return p, (json.loads(out.read_text()) if out.exists() else None)


@unittest.skipUnless(RBENCH.exists(), "build rbench first: bench/ramusbench.py build --client-only")
class RbenchCorrectness(unittest.TestCase):
    def setUp(self):
        self.servers = []

    def tearDown(self):
        for s in self.servers:
            s.close()

    def server(self, mode=None, after=0):
        s = FakeServer(mode, after)
        self.servers.append(s)
        return s

    # ---- a correct server gives clean, valid runs for every workload ----
    def test_correct_server_all_workloads(self):
        for wl, extra in (("get", {}), ("update", {}), ("mixed", {"read_pct": 50}), ("set", {}), ("del", {"duration": 5})):
            with self.subTest(workload=wl):
                p, r = run_rbench(self.server(), workload=wl, **extra)
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertTrue(r["valid"], r["invalid_reasons"])
                self.assertEqual(r["measure"]["failed_ops"], 0)
                self.assertGreater(r["measure"]["ok_ops"], 0)
                self.assertEqual(r["post_verify"]["failed"], 0)
                self.assertEqual(r["post_verify"]["done"], True)
                if wl in ("get", "update", "mixed", "del"):
                    self.assertTrue(r["dataset"]["digest_match"])

    # ---- bad server behaviour is detected, counted and makes the run invalid ----
    def assert_detected(self, mode, after, counter, workload="get", **kw):
        p, r = run_rbench(self.server(mode, after), workload=workload, **kw)
        self.assertIsNotNone(r, p.stderr)
        self.assertFalse(r["valid"], f"{mode}: run must be invalid")
        self.assertGreater(r["measure"]["failed_ops"] + r["warmup"]["failed_ops"], 0, mode)
        total = r["measure"]["failures"][counter] + r["warmup"][counter]
        self.assertGreater(total, 0, f"{mode}: {counter} must be counted: {r['measure']['failures']}")
        return r

    def test_error_replies(self):
        r = self.assert_detected("err", 5000, "error_replies")  # after populate+verify (5000 GETs)
        self.assertTrue(any("boom" in s for s in r["measure"]["error_samples"]))

    def test_wrong_value_length(self):
        self.assert_detected("wrong_len", 5000, "bad_replies")

    def test_wrong_value_for_key(self):
        self.assert_detected("wrong_key", 5000, "bad_replies")

    def test_null_for_existing_key(self):
        self.assert_detected("null", 5000, "bad_replies")

    def test_wrong_del_result(self):
        r = self.assert_detected("del0", 0, "bad_replies", workload="del", duration=5)
        self.assertGreater(r["measure"]["by_op"]["del"]["failed"], 0)

    def test_connection_dropped(self):
        self.assert_detected("drop", 5000, "io_errors")

    def test_hang_is_a_timeout_not_a_hang(self):
        self.assert_detected("hang", 5000, "io_errors", clients=1, pipeline=1)

    def test_corrupt_dataset_caught_before_the_run(self):
        # server corrupts values from the very first GET: verification must reject the dataset
        p, r = run_rbench(self.server("wrong_key", 0), workload="get")
        self.assertFalse(r["valid"])
        self.assertEqual(r["measure"]["ok_ops"], 0)
        self.assertEqual(p.returncode, 3)
        self.assertGreater(r["dataset"]["verify_failed"], 0)

    def test_nothing_listening(self):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()
        p = subprocess.run([str(RBENCH), "--port", str(port), "--duration", "1", "--warmup", "0"], capture_output=True, text=True)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("cannot connect", p.stderr)

    # ---- budgets and early termination ----
    def test_set_key_budget(self):
        p, r = run_rbench(self.server(), workload="set", duration=10, max_set_keys=20000, pipeline=8)
        t = r["termination"]
        self.assertTrue(t["early_terminated"])
        self.assertEqual(t["termination_reason"], "key_budget")
        self.assertEqual(t["successful_ops"], 20000)
        self.assertEqual(t["budget"]["limit_reached"], "key_budget")
        self.assertEqual(t["budget"]["keys_issued"], 20000)
        self.assertLess(t["actual_duration_s"], 10)
        self.assertTrue(r["valid"], r["invalid_reasons"])

    def test_set_memory_budget(self):
        # 16 + 64 = 80 bytes per key; 1 MiB budget -> 13107 keys, the key budget is far larger
        p, r = run_rbench(self.server(), workload="set", duration=10, max_set_mb=1, pipeline=8)
        t = r["termination"]
        self.assertTrue(t["early_terminated"])
        self.assertEqual(t["termination_reason"], "memory_budget")
        self.assertEqual(t["budget"]["effective_key_limit"], (1 << 20) // 80)
        self.assertEqual(t["successful_ops"], (1 << 20) // 80)

    def test_del_budget_is_the_key_count(self):
        p, r = run_rbench(self.server(), workload="del", duration=10, keys=8000, pipeline=8)
        t = r["termination"]
        self.assertTrue(t["early_terminated"])
        self.assertEqual(t["termination_reason"], "key_budget")
        self.assertEqual(t["successful_ops"], 8000)
        self.assertEqual(r["post_verify"]["failed"], 0)

    def test_normal_run_is_not_flagged(self):
        p, r = run_rbench(self.server(), workload="get", duration=1)
        t = r["termination"]
        self.assertFalse(t["early_terminated"])
        self.assertEqual(t["termination_reason"], "duration_elapsed")
        self.assertAlmostEqual(t["actual_duration_s"], 1.0, places=2)

    def test_same_seed_same_dataset_digest(self):
        _, a = run_rbench(self.server(), workload="get", seed=11)
        _, b = run_rbench(self.server(), workload="get", seed=11)
        _, c = run_rbench(self.server(), workload="get", seed=12)
        self.assertEqual(a["dataset"]["digest"], b["dataset"]["digest"])
        self.assertNotEqual(a["dataset"]["digest"], c["dataset"]["digest"])

    def test_pipeline_larger_than_socket_buffers_does_not_deadlock(self):
        # 256 x 4 KiB values mixed: >1 MiB of requests and replies per batch
        p, r = run_rbench(self.server(), workload="mixed", read_pct=50, pipeline=256, value_size=4096, keys=2000, clients=2)
        self.assertTrue(r["valid"], r["invalid_reasons"])
        self.assertGreater(r["measure"]["ok_ops"], 0)

    def test_cleanup_removes_keys(self):
        s = self.server()
        p, r = run_rbench(s, workload="update", cleanup=True, run_id="abcd")
        self.assertTrue(r["valid"], r["invalid_reasons"])
        self.assertEqual(len(s.data), 0)
        self.assertGreaterEqual(r["cleanup"]["deleted"], 5000)


if __name__ == "__main__":
    unittest.main()
