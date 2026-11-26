"""Ground-truth check of rbench's operation counts against Redis's own counters.

Redis counts every command it executes (INFO stats: total_commands_processed). After a
real rbench run, the number of commands rbench claims to have issued (populate + verify +
warm-up + measured + late + post-verify) must equal what Redis says it executed, except
for the handful of control commands this test itself sent. If rbench over- or
under-counted operations, throughput numbers would be wrong.

    python3 -m unittest discover -s bench/tests -v
"""
import json
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(HERE))
RBENCH = HERE / "build" / "rbench"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def info_commands(port):
    import ramusbench
    text = ramusbench.resp_call("127.0.0.1", port, "INFO", "stats")
    return int(re.search(r"total_commands_processed:(\d+)", text).group(1))


@unittest.skipUnless(RBENCH.exists() and shutil.which("redis-server"), "needs bench/build/rbench and redis-server")
class RedisCounts(unittest.TestCase):
    def test_counts_match_redis(self):
        import ramusbench
        port = free_port()
        tmp = tempfile.mkdtemp()
        proc = subprocess.Popen(["redis-server", str(HERE / "conf" / "redis.conf"), "--port", str(port), "--dir", tmp],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for _ in range(100):
                try:
                    if ramusbench.resp_call("127.0.0.1", port, "PING") == "PONG":
                        break
                except OSError:
                    time.sleep(0.05)
            for wl, pipe in (("mixed", 16), ("update", 1), ("get", 64)):
                with self.subTest(workload=wl, pipeline=pipe):
                    before = info_commands(port)  # this INFO itself is counted by Redis
                    out = Path(tmp) / "r.json"
                    subprocess.run([str(RBENCH), "--port", str(port), "--workload", wl, "--read-pct", "70", "--clients", "4",
                                    "--pipeline", str(pipe), "--keys", "20000", "--warmup", "0.5", "--duration", "1.5",
                                    "--json", str(out)], check=True, capture_output=True)
                    r = json.loads(out.read_text())
                    after = info_commands(port)
                    claimed = (r["dataset"]["populated"] + r["dataset"]["verify_checked"]
                               + r["warmup"]["ok_ops"] + r["warmup"]["failed_ops"]
                               + r["measure"]["total_ops"] + r["measure"]["failures"]["ops_finished_after_window"]
                               + r["post_verify"]["checked"] + 1)  # +1: rbench's initial PING
                    # Redis also executed our two INFO calls (one before, one after; the 'before' one is
                    # in `before`, the 'after' one is in `after`), so the delta covers: rbench + 1 INFO.
                    executed = after - before - 1
                    self.assertTrue(r["valid"], r["invalid_reasons"])
                    self.assertEqual(claimed, executed,
                                     f"rbench claims {claimed} commands, Redis executed {executed} (diff {claimed - executed})")
        finally:
            proc.terminate()
            proc.wait()
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
