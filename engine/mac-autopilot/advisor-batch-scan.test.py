#!/usr/bin/env python3
from datetime import datetime, timezone
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch


MODULE_PATH = Path(__file__).with_name("advisor-batch-scan.py")
SPEC = importlib.util.spec_from_file_location("advisor_batch_scan", MODULE_PATH)
SCAN_MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SCAN_MODULE)


class AdvisorBatchScanTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.logs = self.root / "logs"
        self.jobs = self.root / "jobs"
        self.logs.mkdir()
        self.jobs.mkdir()
        self.now = int(time.time())
        self.recorded_at = datetime.fromtimestamp(self.now, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.now_text = self.recorded_at

    def write_result(self, name, **values):
        result = {
            "recorded_at": self.recorded_at,
            "outcome": "completed",
            "exit_code": 0,
            "job_id": name,
            "advisor_error_codes": [],
        }
        result.update(values)
        (self.logs / f"advisor-batch-{name}.result.json").write_text(json.dumps(result), encoding="utf-8")

    def test_unchanged_inputs_are_reused_and_changes_are_scanned(self):
        self.write_result("00-errors", advisor_error_codes=[
            "ADVISOR_MODEL_UNVERIFIED",
            "ADVISOR_ANSWER_TIMEOUT",
            "ADVISOR_SEND_NOT_CONFIRMED",
            "ADVISOR_SESSION_SIGNED_OUT",
            "ADVISOR_SESSION_UNREADABLE",
        ])
        self.write_result("01-invalid-job", job_id=[], advisor_error_codes=["ADVISOR_WRONG_ACCOUNT"])
        self.write_result("02-fallback", model_fallback_signature="picker-not-found")
        self.write_result("03-failure-a", outcome="job-failed", exit_code=1)
        self.write_result("04-failure-b", outcome="job-timeout", exit_code=1)
        self.write_result("05-diagnostic", job_id="diagnostic", outcome="completed")
        diagnostic = self.jobs / "diagnostic" / "answer.err"
        diagnostic.parent.mkdir()
        diagnostic.write_text("ADVISOR_ANSWER_TIMEOUT", encoding="utf-8")

        events, metrics = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)
        self.assertEqual(metrics["result_files_read"], 6)
        self.assertEqual(metrics["directory_scans"], 1)
        self.assertEqual(metrics["result_files_statted"], 6)
        self.assertEqual(metrics["diagnostic_files_read"], 1)
        self.assertIn("ADVISOR_ERROR\tADVISOR_WRONG_ACCOUNT", events)
        self.assertIn("ADVISOR_FALLBACK\tpicker-not-found", events)
        self.assertIn("ADVISOR_CONSECUTIVE_FAILURES", events)

        reused_events, reused_metrics = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)
        self.assertEqual(reused_events, events)
        self.assertEqual(reused_metrics["result_files_read"], 0)
        self.assertEqual(reused_metrics["result_bytes_read"], 0)
        self.assertEqual(reused_metrics["directory_scans"], 0)
        self.assertEqual(reused_metrics["result_files_statted"], 6)
        self.assertEqual(reused_metrics["diagnostic_files_read"], 0)
        self.assertEqual(reused_metrics["diagnostic_bytes_read"], 0)

        self.write_result("06-new", advisor_error_codes=["ADVISOR_WRONG_ACCOUNT"])
        changed_events, changed_metrics = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)
        self.assertEqual(changed_metrics["result_files_read"], 1)
        self.assertEqual(changed_metrics["directory_scans"], 1)
        self.assertEqual(changed_metrics["result_files_statted"], 7)
        self.assertGreater(changed_metrics["result_bytes_read"], 0)
        self.assertIn("ADVISOR_ERROR\tADVISOR_WRONG_ACCOUNT", changed_events)

        diagnostic.write_text("ADVISOR_ANSWER_TIMEOUT ADVISOR_WRONG_ACCOUNT", encoding="utf-8")
        diagnostic_events, diagnostic_metrics = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)
        self.assertEqual(diagnostic_metrics["result_files_read"], 0)
        self.assertEqual(diagnostic_metrics["directory_scans"], 0)
        self.assertEqual(diagnostic_metrics["diagnostic_files_read"], 1)
        self.assertGreater(diagnostic_metrics["diagnostic_bytes_read"], 0)
        self.assertIn("ADVISOR_ERROR\tADVISOR_WRONG_ACCOUNT", diagnostic_events)

        result_path = self.logs / "advisor-batch-00-errors.result.json"
        previous_stat = result_path.stat()
        result = json.loads(result_path.read_text(encoding="utf-8"))
        result["recorded_at"] = datetime.fromtimestamp(self.now - 1, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        replacement = json.dumps(result)
        self.assertEqual(len(replacement), previous_stat.st_size)
        result_path.write_text(replacement, encoding="utf-8")
        os.utime(result_path, ns=(previous_stat.st_atime_ns, previous_stat.st_mtime_ns))
        current_stat = result_path.stat()
        self.assertEqual(current_stat.st_size, previous_stat.st_size)
        self.assertEqual(current_stat.st_mtime_ns, previous_stat.st_mtime_ns)
        self.assertNotEqual(current_stat.st_ctime_ns, previous_stat.st_ctime_ns)
        changed_result_events, changed_result_metrics = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)
        self.assertEqual(changed_result_metrics["result_files_read"], 1)
        self.assertEqual(changed_result_metrics["diagnostic_files_read"], 0)
        self.assertIn("ADVISOR_ERROR\tADVISOR_MODEL_UNVERIFIED", changed_result_events)

        aged_now = self.now + 3 * SCAN_MODULE.DAY_SECONDS
        aged_stamp = datetime.fromtimestamp(aged_now, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        _, aged_metrics = SCAN_MODULE.scan(self.logs, self.jobs, aged_now, aged_stamp, True)
        self.assertEqual(aged_metrics["result_files_read"], 0)
        self.assertEqual(aged_metrics["directory_scans"], 0)
        cache = json.loads((self.root / ".advisor-batch-scan-cache.json").read_text(encoding="utf-8"))
        self.assertEqual(cache["files"], {})

    def test_cold_start_reads_result_with_old_ctime_when_recorded_at_is_recent(self):
        self.write_result("old-ctime", advisor_error_codes=["ADVISOR_ANSWER_TIMEOUT"])
        result_path = self.logs / "advisor-batch-old-ctime.result.json"
        original_stat = Path.stat
        cutoff_ns = (self.now - SCAN_MODULE.DAY_SECONDS) * 1_000_000_000

        def old_ctime(path, *args, **kwargs):
            stat = original_stat(path, *args, **kwargs)
            if path == result_path:
                return type("StatWithOldCtime", (), {
                    "st_ctime_ns": cutoff_ns - 1,
                    "st_ino": stat.st_ino,
                    "st_mode": stat.st_mode,
                    "st_mtime_ns": stat.st_mtime_ns,
                    "st_size": stat.st_size,
                })()
            return stat

        with patch.object(Path, "stat", old_ctime):
            events, metrics = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)

        self.assertEqual(metrics["result_files_read"], 1)
        self.assertIn("ADVISOR_ERROR\tADVISOR_ANSWER_TIMEOUT", events)

    def test_clock_rollback_rescans_previously_expired_result(self):
        self.write_result("clock-rollback", advisor_error_codes=["ADVISOR_ANSWER_TIMEOUT"])
        future_now = self.now + 3 * SCAN_MODULE.DAY_SECONDS
        future_text = datetime.fromtimestamp(future_now, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        future_events, future_metrics = SCAN_MODULE.scan(self.logs, self.jobs, future_now, future_text, True)
        self.assertNotIn("ADVISOR_ERROR\tADVISOR_ANSWER_TIMEOUT", future_events)
        self.assertEqual(future_metrics["result_files_read"], 1)
        cache = json.loads((self.root / ".advisor-batch-scan-cache.json").read_text(encoding="utf-8"))
        self.assertEqual(cache["files"], {})
        last_now = json.loads((self.root / ".advisor-batch-scan-last-now.json").read_text(encoding="utf-8"))
        self.assertEqual(last_now["last_now"], future_now)

        events, metrics = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)
        self.assertEqual(metrics["directory_scans"], 1)
        self.assertEqual(metrics["result_files_read"], 1)
        self.assertIn("ADVISOR_ERROR\tADVISOR_ANSWER_TIMEOUT", events)

    def test_integer_valued_float_exit_code_is_success(self):
        self.write_result("00-failure", outcome="job-failed", exit_code=1)
        self.write_result("01-float-success", outcome="completed", exit_code=0.0)
        self.write_result("02-failure", outcome="job-failed", exit_code=1)

        events, _ = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)

        self.assertNotIn("ADVISOR_CONSECUTIVE_FAILURES", events)

    def test_expired_entries_are_not_reopened_when_directory_changes(self):
        self.write_result("expired", recorded_at=self.recorded_at)
        future_now = self.now + 3 * SCAN_MODULE.DAY_SECONDS
        future_text = datetime.fromtimestamp(future_now, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        _, first_metrics = SCAN_MODULE.scan(self.logs, self.jobs, future_now, future_text, True)
        self.assertEqual(first_metrics["result_files_read"], 1)
        cache_path = self.root / ".advisor-batch-scan-cache.json"
        cache = json.loads(cache_path.read_text(encoding="utf-8"))
        self.assertEqual(cache["files"], {})

        next_text = datetime.fromtimestamp(future_now + 1, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.write_result("new", recorded_at=next_text, advisor_error_codes=["ADVISOR_ANSWER_TIMEOUT"])
        events, metrics = SCAN_MODULE.scan(self.logs, self.jobs, future_now + 1, next_text, True)

        self.assertEqual(metrics["directory_scans"], 1)
        self.assertEqual(metrics["result_files_read"], 1)
        self.assertIn("ADVISOR_ERROR\tADVISOR_ANSWER_TIMEOUT", events)

    def test_last_now_updates_without_rewriting_result_cache(self):
        self.write_result("last-now")
        SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)
        cache_path = self.root / ".advisor-batch-scan-cache.json"
        cache_inode = cache_path.stat().st_ino
        later_now = self.now + 1
        later_text = datetime.fromtimestamp(later_now, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        _, metrics = SCAN_MODULE.scan(self.logs, self.jobs, later_now, later_text, True)

        self.assertEqual(metrics["result_files_read"], 0)
        self.assertEqual(cache_path.stat().st_ino, cache_inode)
        last_now_path = self.root / ".advisor-batch-scan-last-now.json"
        last_now = json.loads(last_now_path.read_text(encoding="utf-8"))
        self.assertEqual(last_now["last_now"], later_now)

    def test_check_only_does_not_write_cache(self):
        self.write_result("check-only", advisor_error_codes=["ADVISOR_ANSWER_TIMEOUT"])
        events, _ = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, False)
        self.assertIn("ADVISOR_ERROR\tADVISOR_ANSWER_TIMEOUT", events)
        self.assertFalse((self.root / ".advisor-batch-scan-cache.json").exists())
        self.assertFalse((self.root / ".advisor-batch-scan-last-now.json").exists())

    def test_unreadable_result_is_retried(self):
        (self.logs / "advisor-batch-unreadable.result.json").mkdir()
        _, first = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)
        self.assertEqual(first["result_read_failures"], 1)
        _, second = SCAN_MODULE.scan(self.logs, self.jobs, self.now, self.now_text, True)
        self.assertEqual(second["result_read_failures"], 1)
        self.assertEqual(second["directory_scans"], 1)


if __name__ == "__main__":
    unittest.main()
