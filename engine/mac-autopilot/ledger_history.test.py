import json
import os
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

import ledger_history
import waste_report


NOW = datetime(2026, 10, 30, 12, tzinfo=timezone.utc)


class SchedulerLogLinesTest(unittest.TestCase):
    def test_skips_and_counts_only_stamps_over_five_minutes_ahead(self):
        now = datetime.now(timezone.utc)
        future = f"[{now + timedelta(hours=8):%Y-%m-%dT%H:%M:%SZ}] worker cost type=implement\n"
        near_stamp = f"{now + timedelta(seconds=60):%Y-%m-%dT%H:%M:%SZ}"
        near_future = f"[{near_stamp}] tick done\n"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "scheduler.log"
            path.write_text(future + near_future)
            rows, future_stamped = waste_report.read_log(path)

        self.assertEqual(future_stamped, 1)
        self.assertEqual(rows, [(near_stamp, "tick done")])

    def test_helper_keeps_exact_boundary_and_reports_missing_file(self):
        boundary = f"[{NOW + timedelta(seconds=300):%Y-%m-%dT%H:%M:%SZ}] tick done\n"
        too_far = f"[{NOW + timedelta(seconds=301):%Y-%m-%dT%H:%M:%SZ}] tick done\n"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "scheduler.log"
            path.write_text(boundary + too_far)
            self.assertEqual(ledger_history.scheduler_log_lines(path, NOW), ([boundary], 1))
            self.assertEqual(ledger_history.scheduler_log_lines(Path(directory) / "missing.log", NOW), (None, 0))

    def test_release_acceptances_ignores_far_future_scheduler_rows(self):
        with tempfile.TemporaryDirectory() as directory:
            future = datetime.now(timezone.utc) + timedelta(minutes=10)
            (Path(directory) / "scheduler.log").write_text(f"[{future:%Y-%m-%dT%H:%M:%SZ}] release-closer: deployed=abc1234 closed=[101]\n")
            self.assertEqual(ledger_history.release_acceptances(directory), [])

    def test_release_acceptances_ignores_far_future_events_markdown_rows(self):
        future = NOW + timedelta(minutes=10)
        with tempfile.TemporaryDirectory() as directory:
            alerts = Path(directory) / "alerts"
            alerts.mkdir()
            (alerts / "events.md").write_text(
                f"[{future:%Y-%m-%dT%H:%M:%SZ}] release-closer: deployed=abc1234 closed=[101]\n")
            self.assertEqual(ledger_history.release_acceptances(directory, now=NOW), [])


class ConflictRepairsTest(unittest.TestCase):
    def count(self, *units):
        return ledger_history.conflict_repairs(list(units), NOW - timedelta(hours=24), NOW, lambda at: datetime.strptime(at, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc) if at else None)

    def test_two_conflict_events_in_one_second_share_one_repair(self):
        same_second = [{"stage": "merge-conflict", "at": "2026-10-30T08:41:03Z"}, {"stage": "merge-conflict", "at": "2026-10-30T08:41:03Z"}]
        pair = {"id": "pr-3822", "history": same_second + [{"stage": "repair-pending"}, {"stage": "write-start", "at": "2026-10-30T08:50:00Z"}]}
        self.assertEqual(self.count(pair), 1)
        # a later conflict followed by its own write-start is a second repair; an unrepaired conflict counts nothing
        again = {"id": "u2", "history": pair["history"] + [{"stage": "merge-conflict", "at": "2026-10-30T09:30:00Z"}, {"stage": "write-start", "at": "2026-10-30T09:40:00Z"}]}
        self.assertEqual(self.count(again), 2)
        self.assertEqual(self.count({"id": "u3", "history": same_second}), 0)
        # a conflict before the window still shares its repair with one inside it: one repair
        old = {"id": "u4", "history": [{"stage": "merge-conflict", "at": "2026-10-28T08:00:00Z"}] + pair["history"]}
        self.assertEqual(self.count(old), 1)


class UnitSummaryTest(unittest.TestCase):
    def test_streamed_ledgers_keep_live_precedence_and_unit_summaries(self):
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory)
            (runtime / "units.json").write_text(json.dumps({"units": [
                {"id": "issue-1", "title": "Live title", "task": "hidden prompt",
                 "review_findings": [{"detail": "x"}], "history": [{"detail": "}" * 70000}]},
                {"id": "issue-2", "title": "Live only", "history": [{"detail": "nested [ text"}]},
            ]}, separators=(",", ":")))
            (runtime / "units-archive.json").write_text(json.dumps({"units": [
                {"id": "issue-1", "title": "Archived title"},
                {"id": "issue-3", "title": "Archive only"},
            ]}, separators=(",", ":")))

            rows = ledger_history.load_units(runtime)
            dashboard_rows = ledger_history.load_units(runtime, drop_fields={"task", "review_findings"})
            summaries = ledger_history.load_unit_summaries(runtime)

        self.assertEqual([row["id"] for row in rows], ["issue-1", "issue-2", "issue-3"])
        self.assertEqual([row["title"] for row in rows], ["Live title", "Live only", "Archive only"])
        self.assertEqual(rows[0]["task"], "hidden prompt")
        self.assertNotIn("task", dashboard_rows[0])
        self.assertNotIn("review_findings", dashboard_rows[0])
        self.assertEqual(summaries, [
            {"id": "issue-1", "title": "Live title"},
            {"id": "issue-2", "title": "Live only"},
            {"id": "issue-3", "title": "Archive only"},
        ])

    def test_load_units_handles_live_sized_histories_within_budget(self):
        unit_count = 2078
        event_count = 56078
        event = {"stage": "closed", "at": "2026-12-13T20:00:00Z", "result": "completed", "payload": "x" * 500}
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory)
            for name, start, stop in (("units.json", 0, 266), ("units-archive.json", 266, unit_count)):
                with (runtime / name).open("w", encoding="utf-8") as target:
                    target.write('{"units":[')
                    for index in range(start, stop):
                        if index > start:
                            target.write(",")
                        history = [event] * (27 if index < 2050 else 26)
                        json.dump({"id": f"unit-{index}", "stage": "closed", "history": history}, target, separators=(",", ":"))
                    target.write("]}")

            fixture_bytes = sum(os.path.getsize(runtime / name) for name in ("units.json", "units-archive.json"))
            started = time.monotonic()
            units = ledger_history.load_units(runtime)
            elapsed = time.monotonic() - started

        self.assertEqual(len(units), unit_count)
        self.assertEqual(sum(len(unit.get("history") or []) for unit in units), event_count)
        self.assertGreater(fixture_bytes, 30_000_000)
        self.assertLess(fixture_bytes, 40_000_000)
        self.assertLess(elapsed, 5, f"load_units took {elapsed:.2f}s for {unit_count} units and {event_count} history events")
        print(f"load_units parsed {unit_count} units and {event_count} history events in {elapsed:.2f}s ({fixture_bytes} bytes)")


if __name__ == "__main__":
    unittest.main()
