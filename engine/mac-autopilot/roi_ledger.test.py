import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

import roi_ledger


class RoiLedgerCompaction(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.metrics = self.home / "metrics"
        self.metrics.mkdir()

    def event(self, event_id, ts, wall_s):
        return {
            "schema_version": 1,
            "record_type": "event",
            "event_type": "unit-end",
            "event_id": event_id,
            "repo": "team/repo",
            "ts": ts,
            "host": "test",
            "unit": {"key": event_id, "stage": "implement"},
            "tickets": [2398],
            "wall_s": wall_s,
            "models": [{"tokens": 25}],
        }

    def write_shard(self, month, events):
        path = self.metrics / f"units-{month}.jsonl"
        path.write_text("".join(json.dumps(event) + "\n" for event in events), encoding="utf-8")
        return path

    def batch_rows(self):
        return [event for _, _, batch in roi_ledger.read_event_batches(self.home) for event in batch]

    def test_compaction_preserves_rows_and_order_across_mixed_shards(self):
        old_rows = [
            self.event("august-one", "2020-08-03T12:00:00Z", 10),
            self.event("august-two", "2020-08-04T12:00:00Z", 20),
        ]
        newer_rows = [self.event("october-one", "2099-10-03T12:00:00Z", 30)]
        old_path = self.write_shard("2020-08", old_rows)
        newer_path = self.write_shard("2099-10", newer_rows)
        before_events = roi_ledger.read_events(self.home)
        before_batches = self.batch_rows()

        roi_ledger.append_rows(self.home, [])

        self.assertFalse(old_path.exists())
        self.assertTrue(Path(str(old_path) + ".gz").exists())
        self.assertTrue(newer_path.exists())
        self.assertEqual(roi_ledger.read_events(self.home), before_events)
        self.assertEqual(self.batch_rows(), before_batches)

    def test_reemitted_event_updates_the_compacted_shard(self):
        original = self.event("same-event", "2026-08-03T12:00:00Z", 10)
        path = self.write_shard("2026-08", [original])
        roi_ledger.compact_finalized_shards(self.home, datetime(2026, 12, 3, tzinfo=timezone.utc))
        reemitted = {**original, "wall_s": 99}

        result = roi_ledger.append_rows(self.home, [reemitted])

        self.assertEqual((result["appended"], result["unchanged"]), (1, 0))
        self.assertTrue(path.exists())
        self.assertTrue(Path(str(path) + ".gz").exists())
        self.assertEqual(roi_ledger.read_events(self.home), [reemitted])
        self.assertEqual(self.batch_rows(), [original, reemitted])

    def test_interrupted_publish_keeps_the_source_rows_readable(self):
        original = self.event("same-event", "2026-08-03T12:00:00Z", 10)
        path = self.write_shard("2026-08", [original])
        source = path.read_bytes()

        with patch.object(roi_ledger.os, "replace", side_effect=OSError("interrupted")):
            with self.assertRaisesRegex(OSError, "interrupted"):
                roi_ledger.compact_finalized_shards(self.home, datetime(2026, 12, 3, tzinfo=timezone.utc))

        self.assertTrue(path.exists())
        self.assertEqual(path.read_bytes(), source)
        self.assertFalse(Path(str(path) + ".gz").exists())
        self.assertEqual(roi_ledger.read_events(self.home), [original])


if __name__ == "__main__":
    unittest.main()
