import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dashboard_trends


class DashboardTrendsTest(unittest.TestCase):
    def test_repeated_hour_overwrites_its_sample(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "history.json"
            dashboard_trends.record(path, {"psi": 28.0}, now=1720000000, bucket_seconds=3600, retention_days=14)
            result = dashboard_trends.record(path, {"psi": 32.5}, now=1720000500, bucket_seconds=3600, retention_days=14)
            self.assertEqual(result["series"]["psi"], [{"t": 1719997200, "v": 32.5}])

    def test_out_of_order_retry_replaces_its_bucket_without_reordering_history(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "history.json"
            dashboard_trends.record(path, {"psi": 20}, now=1720000000, bucket_seconds=3600, retention_days=14)
            dashboard_trends.record(path, {"psi": 30}, now=1720007200, bucket_seconds=3600, retention_days=14)
            result = dashboard_trends.record(path, {"psi": 25}, now=1720000500, bucket_seconds=3600, retention_days=14)
            points = result["series"]["psi"]
            self.assertEqual([point["t"] for point in points], sorted(point["t"] for point in points))
            self.assertEqual(points[0], {"t": 1719997200, "v": 25})
            self.assertEqual(len(points), 2)

    def test_history_expires_after_fourteen_days(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "history.json"
            dashboard_trends.record(path, {"psi": 20}, now=1720000000, bucket_seconds=3600, retention_days=14)
            result = dashboard_trends.record(path, {"psi": 25}, now=1720000000 + 15 * 86400,
                                             bucket_seconds=3600, retention_days=14)
            points = result["series"]["psi"]
            self.assertEqual(len(points), 1)
            self.assertEqual(points[0]["t"], ((1720000000 + 15 * 86400) // 3600) * 3600)

    def test_missing_sample_stays_missing_and_does_not_count_as_a_trend_value(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "history.json"
            dashboard_trends.record(path, {"psi": 20}, now=1720000000, bucket_seconds=3600, retention_days=14)
            result = dashboard_trends.record(path, {"psi": None}, now=1720003600,
                                             bucket_seconds=3600, retention_days=14)
            points = result["series"]["psi"]
            self.assertEqual(points[-1]["v"], None)
            self.assertEqual(dashboard_trends.usable_points(points), [{"t": 1719997200, "v": 20}])


if __name__ == "__main__":
    unittest.main()
