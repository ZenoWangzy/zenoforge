#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT

python3 - "$script_dir" "$tmp" <<'PY'
import datetime as dt
import json
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
import health_standards
import metric_windows
import node_health

metric = "production.monitor_broken_streak"
assert metric in node_health.CRITERIA, f"NODE-HEALTH has no {metric} row"

import production_monitor_health


def write_result(home, verdict, streak, detail):
    path = Path(home, "night", "production-monitor-last-result.json")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"verdict": verdict, "broken_streak": streak, "detail": detail}))


def scored(home):
    streak, detail = production_monitor_health.collect(home)
    row = next(row for row in node_health.score({metric: streak}, {metric: node_health.CRITERIA[metric]})
               if row[1] == metric)
    return streak, detail, row


def test_three_broken_runs_make_one_hourly_unhealthy_alert():
    home, runtime = Path(sys.argv[2], "home"), Path(sys.argv[2], "runtime")
    detail = "production monitor failed (exit 3): production monitor verdict=UNKNOWN read failed"
    for streak in (1, 2, 3):
        write_result(home, "BROKEN", streak, detail)
    value, latest_detail, row = scored(home)
    assert value == 3 and row[0] == "production monitor" and row[-1] == "UNHEALTHY", row
    assert production_monitor_health.scorecard_detail(metric, latest_detail) == {"detail": detail}
    assert metric_windows.fill({metric: value}, {}, node_health.CRITERIA, node_health.SOURCE, 5)[metric]["short_window"] == "now"
    assert f"`{metric}`" in Path(sys.argv[1], "NODE-HEALTH.md").read_text()
    now = dt.datetime(2026, 12, 13, 14, 10, tzinfo=dt.timezone.utc)
    for sampled_at in (now, now + dt.timedelta(minutes=40)):
        health_standards.write_health_alerts(str(runtime), str(home), [row], sampled_at, str,
            lambda: "NODE-HEALTH.md", {})
    alerts = Path(runtime, "alerts", "node-health.md").read_text().splitlines()
    matching = [line for line in alerts if f"metric={metric} " in line]
    assert len(matching) == 1, matching
    print("ok - three BROKEN runs make one hourly NODE-HEALTH alert and retain the latest exit text")


def test_ok_between_broken_runs_resets_streak_and_emits_no_alert():
    home, runtime = Path(sys.argv[2], "reset-home"), Path(sys.argv[2], "reset-runtime")
    results = (("BROKEN", 1, "first failure"), ("OK", 0, "monitor recovered"),
               ("BROKEN", 1, "second failure"), ("BROKEN", 2, "third failure"))
    for verdict, streak, detail in results:
        write_result(home, verdict, streak, detail)
    value, _, row = scored(home)
    assert value == 2 and row[-1] == "OK", row
    health_standards.write_health_alerts(str(runtime), str(home), [row],
        dt.datetime(2026, 12, 13, 14, 10, tzinfo=dt.timezone.utc), str,
        lambda: "NODE-HEALTH.md", {})
    assert not Path(runtime, "alerts", "node-health.md").exists()
    print("ok - an OK between three BROKEN runs leaves NODE-HEALTH below the alert threshold")


test_three_broken_runs_make_one_hourly_unhealthy_alert()
test_ok_between_broken_runs_resets_streak_and_emits_no_alert()
PY
