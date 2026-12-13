import builtins
import copy
import json
import os
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dashboard_payload
import dashboard_rollouts
import traffic_trend


def fixture_data():
    data = json.loads((Path(__file__).parent / "fixtures/dashboard-payload.json").read_text())
    for worker in data["workers"]:
        worker.update(started=1765040400, model="gpt-6-luna",
                      activity={"say": "running", "cmd": "python test.py", "unused": "drop"})
    data["issue_flow"]["raw_events"] = "i" * 5_100_000
    data["issue_flow_html"] = "<div>visible issue flow</div>" + "p" * 1_200_000
    data["overview"] = {"status": "ok", "status_label": "正常", "attention": [], "signals": []}
    return data


def visible_target_panels(data):
    panels = []
    for target in data["target_sections"]:
        delivery = target.get("delivery") or {}
        panels.append({"repo": target.get("repo"),
            "health": [(r.get("id"), r.get("value"), r.get("value_1h"), r.get("status")) for r in (target.get("health") or {}).get("metrics", [])],
            "units": [r.get("title") or r.get("id") for r in target.get("units", [])],
            "workers": [(r.get("key") or r.get("unit") or r.get("id"), r.get("cwd_repo") or r.get("repo")) for r in target.get("workers", [])],
            "pause": {key: (target.get("pause") or {}).get(key) for key in ("paused", "since")},
            "delivery": (delivery.get("engine_pin"), delivery.get("merged_today"),
                         [(r.get("lane"), r.get("total"), r.get("at"), r.get("detail")) for r in delivery.get("merge_lanes", [])]),
            "release": list((target.get("release") or {}).items())[:8]})
    return panels


class DashboardPayloadTest(unittest.TestCase):
    def setUp(self):
        self.data = fixture_data()
        self.before = copy.deepcopy(self.data)
        self.compact = dashboard_payload.compact_dashboard(self.data)

    def test_fixture_payload_is_under_five_megabytes(self):
        before = len(json.dumps(self.before, ensure_ascii=False, separators=(",", ":")).encode())
        after = len(json.dumps(self.compact, ensure_ascii=False, separators=(",", ":")).encode())
        self.assertGreater(before, 5_000_000)
        self.assertLess(after, 5_000_000)

    def test_every_dashboard_html_key_is_present(self):
        keys = set(re.findall(r"\bD\.([A-Za-z_$][\w$]*)", Path(__file__).with_name("dashboard.html").read_text()))
        self.assertTrue(keys.issubset(self.compact))
        self.assertFalse(self.compact["partial"])

    def test_work_orders_panel_values_are_unchanged(self):
        visible = lambda r: (r["id"], r["title"], r["issue"], r["pr"], r["lane"], r["stage"], r["critical"], r["tokens"],
                             tuple(r["journey"][k] for k in ("status", "age_min", "since_min", "split_min", "rounds")))
        self.assertEqual([visible(r) for r in self.compact["units"]], [visible(r) for r in self.before["units"]])
        self.assertEqual(sum(r["tokens"] for r in self.compact["units"]), sum(range(500, 502)))
        self.assertNotIn("task", self.compact["units"][0])

    def test_target_health_panel_values_are_unchanged(self):
        before, after = visible_target_panels(self.before), visible_target_panels(self.compact)
        self.assertEqual([r["health"] for r in after], [r["health"] for r in before])
        self.assertEqual(after[0]["health"][0][1:3], (91, 90))

    def test_target_units_panel_values_are_unchanged(self):
        before, after = visible_target_panels(self.before), visible_target_panels(self.compact)
        self.assertEqual([r["units"] for r in after], [r["units"] for r in before])
        self.assertEqual(len(after[0]["units"]), 2)

    def test_target_workers_panel_values_are_unchanged(self):
        before, after = visible_target_panels(self.before), visible_target_panels(self.compact)
        self.assertEqual([r["workers"] for r in after], [r["workers"] for r in before])
        self.assertEqual(len(after[0]["workers"]), 3)

    def test_target_delivery_panel_values_are_unchanged(self):
        before, after = visible_target_panels(self.before), visible_target_panels(self.compact)
        self.assertEqual([(r["pause"], r["delivery"], r["release"]) for r in after],
                         [(r["pause"], r["delivery"], r["release"]) for r in before])
        self.assertEqual(after[0]["delivery"][1], 4)

    def test_daily_cost_panel_values_are_unchanged(self):
        self.assertEqual(self.compact["cost"]["today"], self.before["cost"]["today"])
        self.assertEqual(self.compact["cost"]["per_unit"], [{k: r[k] for k in ("unit", "dollars", "unestimated_sessions")}
                                                              for r in self.before["cost"]["per_unit"]])

    def test_cost_panel_values_are_unchanged(self):
        fields, before, after = ("unit", "ticket", "raw", "in", "uncached", "out", "wall_min", "failovers", "runs", "unknown_runs"), self.before["cost_ledger"], self.compact["cost_ledger"]
        for key in ("last_24h", "by_phase", "by_backend"):
            self.assertEqual(after[key], before[key])
        for key in ("by_unit", "by_ticket"):
            self.assertEqual([{f: r.get(f) for f in fields} for r in after[key]],
                             [{f: r.get(f) for f in fields} for r in before[key][:12]])
        self.assertEqual(after["eval"]["last_24h"], before["eval"]["last_24h"])
        self.assertEqual(len(after["eval"]["labels"]), 8)

    def test_health_and_trend_panels_keep_standard_windows_and_thirty_daily_points(self):
        before, after = self.before["standards"], self.compact["standards"]
        visible = lambda r: (r["id"], r["value"], r["value_1h"], r["trend_1h"]["direction"])
        for key in ("metrics", "trend_metrics"):
            self.assertEqual([visible(r) for r in after[key]], [visible(r) for r in before[key]])
        self.assertEqual(after["work_orders"], [{"id": "issue-1", "stage": "implement-pending", "over": ["bug"], "bug": 21}])
        self.assertEqual(after["time_sinks"][0]["total_hours"], before["time_sinks"][0]["total_hours"])
        fields = ("id", "desc", "silent_hours", "not_operating", "held", "bound_hours", "silent", "last_event_at", "supervisor", "expected_idle")
        self.assertEqual([{k: r[k] for k in fields} for r in after["mechanisms"]], [{k: r[k] for k in fields} for r in before["mechanisms"]])
        fields = ("desc", "healthy", "unhealthy", "higher_is_better", "meaning", "source")
        self.assertEqual(after["ci_standards"], {"queue": {k: before["ci_standards"]["queue"][k] for k in fields}})
        fields = ("band", "units", "median_repairs", "share_4plus")
        self.assertEqual(after["rework_by_size"], [{k: before["rework_by_size"][0][k] for k in fields}])
        self.assertEqual(after["host_missing"], before["host_missing"])
        trend = self.compact["factory"]["trend"]
        self.assertEqual(trend["days"], self.before["factory"]["trend"]["days"])
        self.assertEqual(trend["series"][0]["values"], list(range(30)))
        self.assertFalse({"ticket_spend", "ticket_bounds", "ci_spend", "red_after_approve", "merge_wait"} & set(after))

    def test_issue_flow_panel_status_and_html_are_unchanged(self):
        self.assertEqual(self.compact["issue_flow"], {"fetched_at": "2026-12-06T00:00:00Z", "source_error": None})
        self.assertEqual(self.compact["issue_flow_html"], self.before["issue_flow_html"])

    def test_efficiency_panel_counts_are_unchanged(self):
        self.assertEqual(self.compact["efficiency"], {"delivered_reports": 31, "wasted_workers": 7})

    def test_release_panels_keep_visible_steps_and_train_values(self):
        visible_steps = lambda rows: [{k: r[k] for k in ("step", "status", "note")} for r in rows]
        self.assertEqual(visible_steps(self.compact["release"]["steps"]), visible_steps(self.before["release"]["steps"]))
        visible = ("status", "reason", "candidate", "released_sha", "released_at", "images", "consecutive_failures")
        self.assertEqual({k: self.compact["release_train"][k] for k in visible},
                         {k: self.before["release_train"][k] for k in visible})

    def test_traffic_panel_values_are_unchanged(self):
        fields, before, after = ("status", "gb_per_hour", "budget", "category_gb_per_hour", "today_gb", "today_category_gb"), self.before["traffic"], self.compact["traffic"]
        self.assertEqual({k: after.get(k) for k in fields}, {k: before.get(k) for k in fields})
        self.assertEqual(after["history"], [{"t": r["t"], "gbh": r["gbh"]} for r in before["history"]])
        self.assertEqual(after["days"], before["days"])

    def test_worker_panel_numbers_are_unchanged(self):
        page = Path(__file__).with_name("dashboard.html").read_text()
        start = page.index("const liveWorkers =")
        end = page.index("// 4. 工作单", start)
        fields = set(re.findall(r"\bw\.([A-Za-z_$][\w$]*)", page[start:end]))
        self.assertTrue(fields)
        self.assertTrue(all(fields <= worker.keys() for worker in self.compact["workers"]))
        row_fields = fields - {"activity"}
        self.assertEqual([{key: worker[key] for key in row_fields} for worker in self.compact["workers"]],
                         [{key: worker[key] for key in row_fields} for worker in self.before["workers"]])
        self.assertEqual([{key: worker["activity"][key] for key in ("say", "cmd")} for worker in self.compact["workers"]],
                         [{key: worker["activity"][key] for key in ("say", "cmd")} for worker in self.before["workers"]])
        self.assertEqual(self.compact["workers"][0]["activity"], {"say": "running", "cmd": "python test.py"})


class DashboardPublicationTest(unittest.TestCase):
    def large_fixture(self):
        data = fixture_data()
        data["units"] = [{"id": f"issue-{i}", "title": f"Fixture unit {i}", "issue": i,
                          "stage": "implement-pending", "history": []} for i in range(1, 2058)]
        data["workers"] = [{"alive": True, "unit": f"issue-{i}", "type": "implement",
                            "activity": {"say": "working", "cmd": "run"}} for i in range(1, 79)]
        data["repo_sections"] = [{"repo": f"owner/repo-{i}", "workers": data["workers"]} for i in range(4)]
        data["target_sections"] = [{"repo": f"owner/repo-{i}", "units": data["units"], "workers": data["workers"]}
                                   for i in range(4)]
        data["overview"] = {"status": "bad", "status_label": "异常", "attention": [], "signals": []}
        return data

    def test_manifest_excludes_records_and_stays_below_ten_percent(self):
        with tempfile.TemporaryDirectory() as root:
            output = Path(root) / "dashboard.data.js"
            manifest = dashboard_payload.publish_dashboard(self.large_fixture(), str(output))
            detail = dashboard_payload.read_dashboard_details(str(output))
            manifest_bytes = len(json.dumps(manifest, ensure_ascii=False, separators=(",", ":")).encode())
            detail_bytes = len(json.dumps(detail, ensure_ascii=False, separators=(",", ":")).encode())
            self.assertFalse({"units", "workers", "target_sections", "repo_sections"} & set(manifest))
            self.assertLessEqual(manifest_bytes, detail_bytes * 0.1)
            self.assertEqual((len(detail["units"]), len(detail["workers"])), (2057, 78))
            self.assertEqual(len(detail["target_sections"][0]["units"]), 2057)

    def test_cached_assets_require_every_referenced_detail(self):
        with tempfile.TemporaryDirectory() as root:
            output = Path(root) / "dashboard.data.js"
            manifest = dashboard_payload.publish_dashboard(self.large_fixture(), str(output))
            self.assertTrue(dashboard_payload.dashboard_assets_complete(str(output)))
            self.assertTrue(dashboard_payload.dashboard_assets_present(str(output)))
            (Path(root) / manifest["resources"]["work"]["url"]).unlink()
            self.assertFalse(dashboard_payload.dashboard_assets_complete(str(output)))
            self.assertFalse(dashboard_payload.dashboard_assets_present(str(output)))

    def test_manifest_copies_keep_content_addressed_detail_references(self):
        with tempfile.TemporaryDirectory() as root:
            output = Path(root) / "dashboard.data.js"
            copied = Path(root) / "partial-out.js"
            dashboard_payload.publish_dashboard(self.large_fixture(), str(output))
            copied.write_bytes(output.read_bytes())
            self.assertTrue(dashboard_payload.dashboard_assets_complete(str(copied)))
            self.assertEqual(len(dashboard_payload.read_dashboard_details(str(copied))["units"]), 2057)


class NoRead:
    def __init__(self, stream): self.stream = stream
    def __enter__(self): self.stream.__enter__(); return self
    def __exit__(self, *args): return self.stream.__exit__(*args)
    def __iter__(self): return iter(self.stream)
    def read(self, *args, **kwargs): raise AssertionError("stream reader attempted an unbounded read")


def guarded_open(path):
    real_open = builtins.open
    def open_stream(file, *args, **kwargs):
        source = real_open(file, *args, **kwargs)
        return NoRead(source) if os.fspath(file) == str(path) else source
    return patch("builtins.open", side_effect=open_stream)


class TrafficTrendStreamingTest(unittest.TestCase):
    def test_rollout_directories_cover_only_host_days_for_visible_sessions(self):
        session_tz, host_tz = traffic_trend.timezone(traffic_trend.timedelta(hours=-8)), traffic_trend.timezone(traffic_trend.timedelta(hours=8))
        days = dashboard_rollouts.directory_days(traffic_trend.datetime(2026, 12, 5).date(),
            traffic_trend.datetime(2026, 12, 6).date(), session_tz, host_tz)
        self.assertEqual(days, ["2026-12-05", "2026-12-06", "2026-12-07"])
        self.assertEqual(dashboard_rollouts.directory_days(traffic_trend.datetime(2026, 12, 7).date(),
            traffic_trend.datetime(2026, 12, 6).date(), session_tz, host_tz), [])

    def test_history_keeps_last_180_lines_without_reading_whole_file(self):
        with tempfile.TemporaryDirectory() as root:
            metrics = Path(root) / "metrics"; metrics.mkdir()
            today = traffic_trend.datetime.now(traffic_trend.timezone.utc).date()
            path = metrics / f"traffic-{today:%Y-%m-%d}.jsonl"
            path.write_text("".join(json.dumps({"sampled_epoch": i, "gb_per_hour": i/10}) + "\n" for i in range(250)))
            with guarded_open(path): rows = traffic_trend.history(root)
            self.assertEqual((len(rows), rows[0], rows[-1]), (180, {"t": 70, "gbh": 7.0}, {"t": 249, "gbh": 24.9}))

    def test_daily_totals_read_only_last_line_without_reading_file_whole(self):
        with tempfile.TemporaryDirectory() as root:
            metrics = Path(root) / "metrics"; metrics.mkdir()
            day = traffic_trend.datetime.now(traffic_trend.timezone.utc).date()
            path = metrics / f"traffic-{day:%Y-%m-%d}.jsonl"
            path.write_text(json.dumps({"daily": {"rx_bytes": 1, "tx_bytes": 2}}) + "\n" +
                            json.dumps({"daily": {"rx_bytes": 3_000_000_000, "tx_bytes": 4_000_000_000}}) + "\n")
            with guarded_open(path): row = traffic_trend._read_day(str(path), day)
            self.assertEqual((row["rx_gb"], row["tx_gb"]), (3.0, 4.0))


if __name__ == "__main__":
    unittest.main()
