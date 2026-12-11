import json
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import node_health


class PostLandRunsPageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.requests_dir = Path(self.temp.name)
        self.now = datetime(2026, 11, 8, 12, 0, tzinfo=timezone.utc)
        self.since = self.now - timedelta(hours=24)

    def tearDown(self):
        self.temp.cleanup()

    def add_landings(self, count):
        for index in range(count):
            path = self.requests_dir / f"landing-{index}.json"
            path.write_text(json.dumps({
                "direct_landing": True,
                "state": "landed",
                "finished_epoch": (self.now - timedelta(hours=1)).timestamp(),
            }), encoding="utf-8")

    def reader(self, pages):
        requested = []

        def read(command, timeout):
            query = parse_qs(urlsplit(command[1]).query)
            page = int(query.get("page", ["1"])[0])
            requested.append(page)
            self.assertEqual(page, len(requested))
            self.assertEqual(query.get("per_page"), ["100"])
            return pages.get(page)

        return read, requested

    def ratio(self, read):
        return node_health.post_land_runs_ratio(
            str(self.requests_dir), "owner/repo", self.since, self.now, read)

    def test_counts_a_matching_run_on_page_two(self):
        self.add_landings(2)
        pages = {
            1: {"workflow_runs": [{"display_title": "Pipeline suites"} for _ in range(100)]},
            2: {"workflow_runs": [{"display_title": "Pipeline suites post-land second-page"}]},
        }
        read, requested = self.reader(pages)

        self.assertEqual(self.ratio(read), 0.5)
        self.assertEqual(requested, [1, 2])

    def test_later_unreadable_page_discards_partial_count(self):
        self.add_landings(2)
        pages = {
            1: {"workflow_runs": [
                {"display_title": "Pipeline suites post-land first-page"},
                *({"display_title": "Pipeline suites"} for _ in range(99)),
            ]},
            2: None,
        }
        read, requested = self.reader(pages)

        self.assertIsNone(self.ratio(read))
        self.assertEqual(requested, [1, 2])

    def test_malformed_later_page_discards_partial_count(self):
        self.add_landings(1)
        pages = {
            1: {"workflow_runs": [{"display_title": "Pipeline suites"} for _ in range(100)]},
            2: {"workflow_runs": [{"id": 7}]},
        }
        read, requested = self.reader(pages)

        self.assertIsNone(self.ratio(read))
        self.assertEqual(requested, [1, 2])

    def test_zero_landings_do_not_read_workflow_runs(self):
        calls = []

        def read(command, timeout):
            calls.append(command)

        self.assertIsNone(self.ratio(read))
        self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
