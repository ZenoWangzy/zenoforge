#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
python3 - "$script_dir" <<'PY'
import importlib.util
import json
import multiprocessing
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(sys.argv[1])
WORKER_CLASSES = ("implement", "repair", "review", "advisor")
spec = importlib.util.spec_from_file_location("admission", ROOT / "execution-admission.py")
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


def record_completion(home, worker_class, cgroup, barrier):
    barrier.wait(timeout=10)
    if not guard.record_scope_memory_peak(home, worker_class, cgroup):
        raise RuntimeError(f"{worker_class} completion was not recorded")


class MemoryPeakRetention(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name) / "agent"
        self.cgroups = Path(directory.name) / "cgroups"
        self.peak = self.cgroups / "worker.scope" / "memory.peak"
        self.peak.parent.mkdir(parents=True)
        self.samples = self.home / "locks" / "execution-memory-peaks.jsonl"
        environment = patch.dict(os.environ, ZF_EXECUTION_CGROUP_ROOT=str(self.cgroups))
        environment.start()
        self.addCleanup(environment.stop)

    def record(self, worker_class, peak_mb):
        self.peak.write_text(str(peak_mb * 1024 * 1024))
        self.assertTrue(guard.record_scope_memory_peak(self.home, worker_class, "/worker.scope"))

    def estimate(self, worker_class, calibrate=True):
        settings = {"calibrate": calibrate, "estimates_mb": {
            "implement": 1024, "repair": 1280, "review": 1536, "advisor": 2048,
        }}
        return guard.worker_memory_estimate(self.home, worker_class, 4096, settings)

    def test_review_p90_survives_more_than_200_implement_completions(self):
        for peak in [600] * 9 + [700]:
            self.record("review", peak)
        for peak in range(1000, 1201):
            self.record("implement", peak)
        self.assertEqual(self.estimate("review"), 600)
        self.assertEqual(guard.memory_peak_samples(self.home, "review"), [600] * 9 + [700])

    def test_each_class_keeps_its_newest_200_valid_rows_in_order(self):
        lines = [json.dumps({"class": name, "memory_peak_mb": peak})
                 for peak in range(1000, 1201) for name in WORKER_CLASSES]
        invalid_peaks = (0, -1, True, False, 1.5, "1200", None)
        lines.extend(json.dumps({"class": name, "memory_peak_mb": invalid_peaks[index % 7]})
                     for index in range(201) for name in WORKER_CLASSES)
        lines.extend(["not-json", "[]", "null", "42", "{}",
                      '{"class":"unknown","memory_peak_mb":9999}',
                      '{"class":["review"],"memory_peak_mb":9999}',
                      '{"class":{},"memory_peak_mb":9999}',
                      '{"class":"review"}', '{"memory_peak_mb":9999}'])
        self.samples.parent.mkdir(parents=True)
        self.samples.write_text("\n".join(lines) + "\n")
        self.record("advisor", 1201)
        rows = [json.loads(line) for line in self.samples.read_text().splitlines()]
        self.assertEqual(len(rows), 800)
        self.assertEqual({row["class"] for row in rows}, set(WORKER_CLASSES))
        for name in WORKER_CLASSES:
            with self.subTest(worker_class=name):
                expected = list(range(1002, 1202)) if name == "advisor" else list(range(1001, 1201))
                peaks = [row["memory_peak_mb"] for row in rows if row["class"] == name]
                self.assertEqual(peaks, expected)
                self.assertTrue(all(type(peak) is int and peak > 0 for peak in peaks))

    def test_missing_class_uses_its_configured_estimate(self):
        for name, expected in zip(WORKER_CLASSES, (1024, 1280, 1536, 2048)):
            self.assertEqual(self.estimate(name), expected)
        self.record("implement", 3000)
        for name, expected in (("repair", 1280), ("review", 1536), ("advisor", 2048)):
            self.assertEqual(self.estimate(name), expected)
        self.assertEqual(self.estimate("unknown"), 4096)

    def test_disabled_calibration_uses_configured_estimates_despite_samples(self):
        for name, expected in zip(WORKER_CLASSES, (1024, 1280, 1536, 2048)):
            with self.subTest(worker_class=name):
                self.record(name, 3000)
                self.assertEqual(self.estimate(name, calibrate=False), expected)

    def test_nearest_rank_p90_uses_observed_peak_without_interpolation(self):
        for peak in (1200, 600, 1100, 700, 1000, 800, 900):
            self.record("review", peak)
        self.assertEqual(self.estimate("review"), 1200)

    def test_calibrated_estimates_have_a_512_mib_floor(self):
        for name in WORKER_CLASSES:
            with self.subTest(worker_class=name):
                self.record(name, 1)
                self.assertEqual(self.estimate(name), 512)

    def test_concurrent_completions_keep_both_samples_at_the_quota(self):
        self.samples.parent.mkdir(parents=True)
        rows = [{"class": name, "memory_peak_mb": peak}
                for peak in range(1000, 1200) for name in WORKER_CLASSES]
        self.samples.write_text("".join(json.dumps(row) + "\n" for row in rows))
        context = multiprocessing.get_context("fork")
        barrier = context.Barrier(3)
        children = []
        try:
            for name, peak in (("repair", 1701), ("review", 1901)):
                scope = self.cgroups / f"{name}.scope"
                scope.mkdir()
                (scope / "memory.peak").write_text(str(peak * 1024 * 1024))
                child = context.Process(target=record_completion,
                                        args=(self.home, name, f"/{name}.scope", barrier))
                child.start()
                children.append(child)
            barrier.wait(timeout=10)
            for child in children:
                child.join(timeout=10)
                self.assertEqual(child.exitcode, 0)
        finally:
            for child in children:
                if child.is_alive():
                    child.terminate()
                child.join(timeout=5)
        rows = [json.loads(line) for line in self.samples.read_text().splitlines()]
        self.assertEqual(len(rows), 800)
        for name in WORKER_CLASSES:
            expected = list(range(1000, 1200))
            if name == "repair":
                expected = list(range(1001, 1200)) + [1701]
            elif name == "review":
                expected = list(range(1001, 1200)) + [1901]
            self.assertEqual([row["memory_peak_mb"] for row in rows if row["class"] == name], expected)

    def test_failed_peak_read_leaves_existing_store_intact(self):
        self.record("review", 640)
        before = self.samples.read_bytes()
        for contents in (None, "not-a-number", "0", "-1"):
            with self.subTest(contents=contents):
                if contents is None:
                    self.peak.unlink()
                else:
                    self.peak.write_text(contents)
                self.assertFalse(guard.record_scope_memory_peak(self.home, "review", "/worker.scope"))
                self.assertEqual(self.samples.read_bytes(), before)

    def test_successful_record_replaces_store_and_keeps_it_private(self):
        self.record("review", 640)
        before = self.samples.read_text()
        with self.samples.open() as previous:
            self.record("implement", 1024)
            self.assertEqual(previous.read(), before)
        self.assertEqual(guard.memory_peak_samples(self.home, "implement"), [1024])
        self.assertEqual(guard.memory_peak_samples(self.home, "review"), [640])
        self.assertEqual(self.samples.stat().st_mode & 0o777, 0o600)

    def test_admission_source_does_not_grow_above_its_starting_size(self):
        self.assertLessEqual(len((ROOT / "execution-admission.py").read_text().splitlines()), 807)


unittest.main(argv=[sys.argv[0]])
PY
