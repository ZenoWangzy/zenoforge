import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stderr
from datetime import datetime, timedelta, timezone
from io import StringIO
from pathlib import Path
from unittest.mock import patch

HELPER = Path(__file__).with_name("cancel-audit-append.py")
UTC_FORMAT = "%Y-%m-%dT%H:%M:%SZ"


def format_at(value):
    return value.strftime(UTC_FORMAT)


def read_rows(path):
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]


def run_helper(path, now, row):
    return subprocess.run(
        [sys.executable, str(HELPER), str(path), now],
        input=json.dumps(row),
        text=True,
        capture_output=True,
    )


def cancellation_metrics():
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "mac-autopilot"))
    from cancel_audit import cancel_metrics
    return cancel_metrics


def load_appender():
    spec = importlib.util.spec_from_file_location("cancel_audit_append", HELPER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CancelAuditAppendTest(unittest.TestCase):
    def test_appends_prunes_at_ninety_days_and_preserves_recent_metrics(self):
        now = datetime(2026, 4, 1, tzinfo=timezone.utc)
        cutoff = now - timedelta(days=90)

        def row(run_id, at, reason):
            return {"when": format_at(at), "run_id": run_id, "repo": "org/repo", "reason": reason}

        fixture = [
            row("expired", cutoff - timedelta(seconds=1), "ci deferred"),
            row("cutoff", cutoff, "ci hold"),
            row("newer", cutoff + timedelta(seconds=1), "other"),
            row("48h", now - timedelta(hours=48), "ci hold"),
            row("24h", now - timedelta(hours=24), "ci deferred"),
            row("recent", now - timedelta(hours=6), "repair dispatched"),
        ]
        appended = row("appended", now, "review blocked")
        unpruned = fixture + [appended]
        since_24h = now - timedelta(hours=24)
        since_48h = now - timedelta(hours=48)
        cancel_metrics = cancellation_metrics()
        expected_24h = cancel_metrics(unpruned, since_24h, now)
        expected_48h = cancel_metrics(unpruned, since_48h, now)

        with tempfile.TemporaryDirectory() as directory:
            audit = Path(directory) / "agent" / "logs" / "actions-run-cancellations.jsonl"
            audit.parent.mkdir(parents=True)
            audit.write_text("".join(json.dumps(item) + "\n" for item in fixture), encoding="utf-8")
            result = run_helper(audit, format_at(now), appended)

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(read_rows(audit), fixture[1:] + [appended])
            actual = read_rows(audit)
            self.assertEqual(cancel_metrics(actual, since_24h, now), expected_24h)
            self.assertEqual(cancel_metrics(actual, since_48h, now), expected_48h)

    def test_prune_failure_keeps_appended_audit_row(self):
        appender = load_appender()
        now = "2026-04-01T00:00:00Z"
        appended = {"when": now, "run_id": "current", "repo": "org/repo"}

        with tempfile.TemporaryDirectory() as directory:
            audit = Path(directory) / "agent" / "logs" / "actions-run-cancellations.jsonl"
            audit.parent.mkdir(parents=True)
            audit.write_text(
                json.dumps({"when": "2025-12-31T23:59:59Z", "run_id": "expired", "repo": "org/repo"}) + "\n",
                encoding="utf-8",
            )
            errors = StringIO()
            with patch.object(appender, "prune", side_effect=OSError("prune failed")):
                with redirect_stderr(errors):
                    appender.append_and_prune(audit, appended, now)

            self.assertEqual([item["run_id"] for item in read_rows(audit)], ["expired", "current"])
            self.assertIn("retention failed", errors.getvalue())

    def test_concurrent_appends_are_not_lost(self):
        now = "2026-04-01T00:00:00Z"
        appends = [
            {"when": now, "run_id": str(index), "repo": "org/repo", "reason": "ci deferred"}
            for index in range(24)
        ]

        with tempfile.TemporaryDirectory() as directory:
            audit = Path(directory) / "agent" / "logs" / "actions-run-cancellations.jsonl"
            audit.parent.mkdir(parents=True)
            audit.write_text(
                json.dumps({"when": "2025-12-31T23:59:59Z", "run_id": "expired", "repo": "org/repo"}) + "\n",
                encoding="utf-8",
            )
            with ThreadPoolExecutor(max_workers=len(appends)) as pool:
                results = list(pool.map(lambda item: run_helper(audit, now, item), appends))

            self.assertTrue(all(result.returncode == 0 for result in results), [result.stderr for result in results])
            actual = read_rows(audit)
            self.assertEqual({item["run_id"] for item in actual}, {item["run_id"] for item in appends})
            self.assertEqual(len(actual), len(appends))


if __name__ == "__main__":
    unittest.main()
