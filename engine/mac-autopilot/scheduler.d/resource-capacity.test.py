import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).with_name('resource-capacity.py')


class ResourceCapacityTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'latest.json'
        self.now = time.time()
        self.sample = {
            'at': self.now,
            'boot': Path('/proc/sys/kernel/random/boot_id').read_text().strip(),
            'cpu_pct': 50,
            'scheduler': {'sample_seconds': 2, 'window_seconds': 30, 'cpu_urgent_below_pct': 85, 'cpu_min_pct': 90, 'cpu_ceiling_pct': 97},
            'window': {'at': self.now, 'samples': 15, 'cpu_samples_pct': [80] * 15, 'mean_cpu_pct': 80},
            'memory': {'available_mib': 300, 'reserve_mib': 100, 'worker_mib': 100, 'reclaim_first': False, 'oom_events': 0},
        }
        self.write()

    def write(self):
        self.path.write_text(json.dumps(self.sample))

    def run_gate(self, mode):
        return subprocess.run([sys.executable, str(SCRIPT), mode, str(self.path)], capture_output=True, text=True)

    def set_mean(self, value):
        self.sample['window']['mean_cpu_pct'] = value
        self.sample['window']['cpu_samples_pct'] = [value] * 15
        self.write()

    def test_bands_and_stop_conditions(self):
        self.assertTrue(self.run_gate('probe').stdout.startswith('urgent:'))
        self.set_mean(85)
        self.assertTrue(self.run_gate('probe').stdout.startswith('add:'))
        self.set_mean(89)
        self.assertEqual(self.run_gate('probe').returncode, 0)
        self.set_mean(90)
        self.assertNotEqual(self.run_gate('probe').returncode, 0)
        self.set_mean(97)
        self.assertNotEqual(self.run_gate('probe').returncode, 0)
        self.set_mean(70)
        self.sample['cpu_pct'] = 97
        self.write()
        self.assertNotEqual(self.run_gate('reserve').returncode, 0)
        self.sample['cpu_pct'] = 50
        self.sample['memory']['reclaim_first'] = True
        self.write()
        self.assertNotEqual(self.run_gate('reserve').returncode, 0)

    def test_shared_window_budget_is_atomic_and_resets(self):
        count = 12
        procs = [subprocess.Popen([sys.executable, str(SCRIPT), 'reserve', str(self.path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(count)]
        for proc in procs:
            proc.communicate(timeout=10)
        cores = min(os.cpu_count(), len(os.sched_getaffinity(0))) if hasattr(os, "sched_getaffinity") else os.cpu_count()
        expected = min(2, max(1, math.floor(0.1 * cores)))
        self.assertEqual(sum(proc.returncode == 0 for proc in procs), expected)
        self.assertNotEqual(self.run_gate('reserve').returncode, 0)
        self.sample['window']['at'] = self.now + 0.1
        self.write()
        self.assertEqual(self.run_gate('reserve').returncode, 0)
        self.sample['window']['at'] = self.now
        self.write()
        self.assertNotEqual(self.run_gate('reserve').returncode, 0)

    def test_stale_incomplete_and_corrupt_fail_closed(self):
        self.sample['at'] -= 7
        self.write()
        self.assertNotEqual(self.run_gate('reserve').returncode, 0)
        self.sample['at'] = self.now
        self.sample['window']['cpu_samples_pct'].pop()
        self.write()
        self.assertNotEqual(self.run_gate('probe').returncode, 0)
        self.path.write_text('{')
        self.assertNotEqual(self.run_gate('probe').returncode, 0)


if __name__ == '__main__':
    unittest.main()
