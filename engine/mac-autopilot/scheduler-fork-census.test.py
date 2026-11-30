import importlib.util
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest


path = Path(__file__).with_name("scheduler-fork-census.py")
spec = importlib.util.spec_from_file_location("scheduler_fork_census", path)
census = importlib.util.module_from_spec(spec)
spec.loader.exec_module(census)


class ForkCensusTest(unittest.TestCase):
    def test_counts_forks_by_origin_phase_and_excludes_threads_and_failed_calls(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "trace"
            markers = Path(tmp) / "markers"
            trace.write_text(
                "100 9.900000 fork() = 99\n"
                "100 10.100000 clone(flags=SIGCHLD) = 101\n"
                "101 10.200000 fork() = 102\n"
                "100 10.300000 clone(flags=CLONE_THREAD) = 103\n"
                "103 10.400000 fork() = 104\n"
                "100 10.500000 clone3({}, 88) = -1 ENOSYS\n"
                "100 10.600000 vfork( <unfinished ...>\n"
                "100 10.700000 <... vfork resumed>) = 105\n"
                "105 11.100000 clone(flags=SIGCHLD) = 106\n"
                "100 11.200000 fork() = 107\n"
                "100 11.300000 wait4(105, NULL, 0, NULL) = 105\n"
            )
            markers.write_text(
                "10.000000\t100\tstart\talpha\tunknown\n"
                "11.000000\t100\tend\talpha\t1.250\n"
                "11.010000\t100\tstart\tbeta\tunknown\n"
                "12.000000\t100\tend\tbeta\t0.500\n"
            )
            self.assertEqual(
                census.census(trace, markers),
                "alpha:forks=5/cpu=unknown/waited_cpu=1.250s,beta:forks=1/cpu=unknown/waited_cpu=0.500s,unattributed:forks=1/cpu=unknown",
            )

    def test_synchronous_child_cpu_remains_known(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "trace"
            markers = Path(tmp) / "markers"
            trace.write_text("100 10.100000 fork() = 101\n100 10.200000 wait4(101, NULL, 0, NULL) = 101\n")
            markers.write_text("10.000000\t100\tstart\talpha\tunknown\n11.000000\t100\tend\talpha\t0.500\n")
            self.assertEqual(census.census(trace, markers), "alpha:forks=1/cpu=0.500s")

    def test_detached_worker_forks_are_excluded(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "trace"
            markers = Path(tmp) / "markers"
            trace.write_text("100 10.100000 fork() = 101\n101 10.200000 fork() = 102\n")
            markers.write_text("10.000000\t100\tstart\talpha\tunknown\n10.150000\t101\tdetach\tworker\tunknown\n11.000000\t100\tend\talpha\t0.500\n")
            self.assertEqual(census.census(trace, markers), "alpha:forks=1/cpu=unknown/waited_cpu=0.500s")

    def test_unfinished_phase_has_unknown_cpu(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "trace"
            markers = Path(tmp) / "markers"
            trace.write_text("")
            markers.write_text("10.000000\t100\tstart\tinterrupted\tunknown\n")
            self.assertEqual(census.census(trace, markers), "interrupted:forks=0/cpu=unknown/waited_cpu=0.000s")

    @unittest.skipUnless(shutil.which("strace") and Path("/proc").is_dir(), "Linux strace is required")
    def test_finishes_when_root_exits_and_does_not_kill_a_detached_child(self):
        with tempfile.TemporaryDirectory() as tmp:
            record = Path(tmp) / "record"
            pid_file = Path(tmp) / "pid"
            script = 'sleep 20 >/dev/null 2>&1 & printf "%s\\n" "$!" > "$1"'
            result = subprocess.run([sys.executable, str(path), "--record", str(record), "--", "bash", "-c", script, "_", str(pid_file)], capture_output=True, text=True, timeout=6)
            pid = int(pid_file.read_text())
            try:
                os.kill(pid, 0)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("tick-fork-census rc=0", record.read_text())
            finally:
                os.kill(pid, signal.SIGTERM)


if __name__ == "__main__":
    unittest.main()
