import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dashboard_overview


class DashboardOverviewTest(unittest.TestCase):
    def fixture(self, **changes):
        data = {
            "generated": "2026-12-13T15:00:00Z",
            "partial": False,
            "standards": {"paused": None, "metrics": [
                {"id": "workorders.over_standard", "value": 15, "status": "UNHEALTHY",
                 "healthy": 0, "unhealthy": 3},
                {"id": "release.hours_since_release", "value": 85, "value_1h": 84,
                 "trend_1h": {"direction": "up", "delta": 1}, "status": "UNHEALTHY",
                 "short_window": "1h", "healthy": 2, "unhealthy": 4},
            ], "work_orders": [{"id": f"issue-{i}", "stage": "implement", "over": ["tokens"]} for i in range(15)]},
            "units": [{"id": f"issue-{i}", "journey": {"since_min": i * 10}} for i in range(15)],
            "totals": {"merged_today": [1, 2, 3, 4], "ci_runs": {"main": [
                {"conclusion": "failure" if i == 0 else "success", "status": "completed", "completed_at": f"2026-12-13T14:{i:02d}:00Z"}
                for i in range(10)
            ]}},
            "factory": {"trend": {"days": [f"2026-12-{i:02d}" for i in range(1, 16)],
                                   "series": [{"id": "merged", "values": list(range(1, 16))}]}},
            "repo_sections": [{"dora": {"configured": True, "windows": {
                "1h": {"deployment_frequency": 2}, "14d": {"deployment_frequency": 4}}}}],
            "live_workers": {"cpu_psi_avg60": 32.5},
            "summary": {"billable_daily_tokens": 690, "real_daily_tokens": 690},
            "cost": {"today": {"billable": 690}, "yesterday": {"billable": 500}},
            "config": {"daily_token_budget": 1000},
        }
        data.update(changes)
        return data

    def test_builds_six_contextual_signals_without_inventing_samples(self):
        overview = dashboard_overview.build_overview(self.fixture(), {}, now_epoch=1797180000)
        signals = {signal["id"]: signal for signal in overview["signals"]}
        self.assertEqual(set(signals), {"merged", "workorders", "ci", "release", "psi", "budget"})
        self.assertEqual(signals["merged"]["value"], 4)
        self.assertIn("每日中位数", signals["merged"]["reference"])
        self.assertEqual(signals["ci"]["display"], "9/10")
        self.assertEqual(signals["ci"]["reference"], "目标 10/10")
        self.assertEqual(signals["release"]["value"], 85)
        self.assertEqual(signals["release"]["trend"]["values"], [84, 85])
        self.assertEqual(signals["release"]["reference"], "标准 ≤4 小时")
        self.assertEqual(signals["release"]["supporting_reference"], "DORA 1小时 2 次 / 14天 4 次")
        self.assertEqual(signals["psi"]["display"], "32.5")
        self.assertEqual(signals["budget"]["display"], "69%")
        self.assertEqual(signals["budget"]["trend"]["values"], [50, 69])
        self.assertEqual(signals["budget"]["trend"]["window"], "昨天 / 今天 · 每日")
        self.assertEqual(signals["psi"]["trend"]["state"], "暂无")
        self.assertFalse(any("units" in signal or "workers" in signal for signal in overview["signals"]))

    def test_attention_sorts_severity_then_wait_and_caps_at_three(self):
        rows = dashboard_overview.prioritize_attention([
            {"severity": "warn", "wait_seconds": 999, "label": "old warning"},
            {"severity": "bad", "wait_seconds": 10, "label": "new error"},
            {"severity": "bad", "wait_seconds": 200, "label": "old error"},
            {"severity": "bad", "wait_seconds": 100, "label": "middle error"},
        ])
        self.assertEqual([row["label"] for row in rows], ["old error", "middle error", "new error"])
        rows = dashboard_overview.prioritize_attention([
            {"severity": "bad", "wait_seconds": None, "label": "unknown wait"},
            {"severity": "bad", "wait_seconds": 0, "label": "known wait"},
        ])
        self.assertEqual([row["label"] for row in rows], ["known wait", "unknown wait"])

    def test_missing_work_order_age_stays_unknown(self):
        data = self.fixture(units=[])
        overview = dashboard_overview.build_overview(data, {}, now_epoch=1797180000)
        work_order_alert = next(row for row in overview["attention"] if row["module"] == "orders")
        self.assertEqual(work_order_alert["wait_seconds"], None)
        self.assertIn("等待时长暂无", work_order_alert["detail"])

    def test_trend_store_only_receives_metrics_without_reusable_history(self):
        data = self.fixture()
        samples = dashboard_overview.trend_samples(data)
        self.assertEqual(samples, {"workorders": 15, "psi": 32.5})
        data["factory"]["trend"]["series"] = []
        data["standards"]["metrics"][1].pop("trend_1h")
        data["cost"]["yesterday"]["billable"] = None
        samples = dashboard_overview.trend_samples(data)
        self.assertEqual(samples, {"merged": 4, "workorders": 15, "release": 85, "psi": 32.5, "budget": 69})

    def test_paused_partial_no_data_and_anomaly_have_distinct_states(self):
        data = self.fixture()
        self.assertEqual(dashboard_overview.build_overview(data, {}, now_epoch=1797180000)["status"], "bad")
        data["standards"]["paused"] = {"since": "2026-12-13T14:00:00Z"}
        self.assertEqual(dashboard_overview.build_overview(data, {}, now_epoch=1797180000)["status"], "paused")
        data["standards"]["paused"] = None
        data["partial"] = True
        partial = dashboard_overview.build_overview(data, {}, now_epoch=1797180000)
        self.assertEqual(partial["status"], "partial")
        self.assertTrue(any(row["severity"] == "bad" for row in partial["attention"]))
        data["standards"]["metrics"] = []
        data["standards"]["work_orders"] = []
        data["totals"]["ci_runs"]["main"] = [{**row, "conclusion": "success"} for row in data["totals"]["ci_runs"]["main"]]
        data["partial"] = False
        data["standards"]["paused"] = {"since": "2026-12-13T14:00:00Z"}
        self.assertEqual(dashboard_overview.build_overview(data, {}, now_epoch=1797180000)["status"], "paused")
        data["standards"]["paused"] = None
        data["partial"] = True
        self.assertEqual(dashboard_overview.build_overview(data, {}, now_epoch=1797180000)["status"], "partial")
        data["partial"] = False
        data["standards"]["metrics"] = []
        data["totals"]["merged_today"] = None
        data["totals"]["ci_runs"]["main"] = []
        data["live_workers"]["cpu_psi_avg60"] = None
        data["summary"]["billable_daily_tokens"] = None
        data["cost"]["today"]["billable"] = None
        data["cost"]["yesterday"]["billable"] = None
        data["config"]["daily_token_budget"] = 0
        data["factory"]["trend"]["series"] = []
        self.assertEqual(dashboard_overview.build_overview(data, {}, now_epoch=1797180000)["status"], "none")


if __name__ == "__main__":
    unittest.main()
