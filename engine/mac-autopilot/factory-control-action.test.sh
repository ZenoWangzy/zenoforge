#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/factory-control-action"
runtime="$fixture/runtime"
export AGENT_HOME="$fixture/home" ZF_REPO="example-owner/engine-fixture"
mkdir -p "$runtime/alerts" "$AGENT_HOME"

PYTHONPATH="$script_dir${PYTHONPATH:+:$PYTHONPATH}" python3 - "$runtime" <<'PY'
import json, os, sys
from datetime import datetime, timezone

import factory_control_action as control
import station_health
import station_standards

runtime = sys.argv[1]
home = os.environ["AGENT_HOME"]
repo = os.environ["ZF_REPO"]
events = os.path.join(home, "metrics", "efficiency-2026-12.jsonl")
fired = datetime(2026, 12, 3, 1, 0, tzinfo=timezone.utc)
fired_at = "2026-12-03T01:00:00Z"
stations = {"review": {"status": "STALLED", "waiting": 1, "stall_min": 90, "stall_bound_min": 60,
                        "last_out": "2026-12-03T00:00:00Z"}}
station_health.alert(runtime, {"stations": stations, "paused": False}, fired)
rows = [json.loads(line) for line in open(events)]
stalled = [row for row in rows if row["alert"] == "STATION-STALLED station=review"]
assert len(stalled) == 1 and stalled[0]["action"] == "no actuator" and stalled[0]["result"] == "no actuator", stalled
assert all(key in stalled[0] for key in ("observed_at", "started_at", "ended_at", "attempt", "resulting_state")), stalled
assert stalled[0]["observed_at"] == fired_at and stalled[0]["resulting_state"].startswith("STALLED "), stalled
assert "STATION-STALLED station=review" in json.load(open(control.alert_state_path(runtime)))["alerts"]
station_standards.over_bound(runtime, fired, {"merge.wait_p50_min": 70},
                              {"merge.wait_p50_min": ["issue-101"]}, home)
rows = [json.loads(line) for line in open(events)]
over = [row for row in rows if row["alert"] == "STATION-OVER metric=merge.wait_p50_min"]
assert len(over) == 1 and over[0]["action"] == "no actuator" \
    and over[0]["resulting_state"] == "UNHEALTHY value=70 bound=41", over

alert = "NODE-UNHEALTHY metric=flow.wip_age_stage_p90_hours"
control.observe_alert(runtime, home, repo, alert, "UNHEALTHY", fired_at, active=True)
control.record_control_action(runtime, home, repo, alert, fired_at, "STUCK-KILL", fired_at,
                              "2026-12-03T01:01:00Z", "succeeded", 1, "worker=stopped unit=review-pending")
control.record_control_action(runtime, home, repo, alert, fired_at, "STUCK-STOPLOSS", fired_at,
                              "2026-12-03T01:02:00Z", "failed", 2, "issue_hold=failed")
control.observe_alert(runtime, home, repo, alert, "WARN", "2026-12-03T01:03:00Z", active=True)
assert alert in json.load(open(control.alert_state_path(runtime)))["alerts"]
control.observe_alert(runtime, home, repo, alert, "OK", "2026-12-03T01:04:00Z", active=False)
state = json.load(open(control.alert_state_path(runtime)))
assert alert not in state["alerts"], state
rows = [json.loads(line) for line in open(events)]
actions = [row for row in rows if row["alert"] == alert]
assert [row["result"] for row in actions] == ["succeeded", "failed", "observed"], actions
assert actions[0]["attempt"] == 1 and actions[0]["started_at"] == fired_at \
    and actions[0]["ended_at"] == "2026-12-03T01:01:00Z", actions
assert actions[1]["attempt"] == 2 and actions[1]["resulting_state"] == "issue_hold=failed", actions
assert actions[2]["resulting_state"] == "OK", actions
assert all(row["schema_version"] == 1 and row["record_type"] == "event"
           and row["event_type"] == "factory.control.action" and row["repo"] == repo for row in rows), rows

station_health.alert(runtime, {"stations": {"review": {"status": "OK", "waiting": 0, "stall_min": 0}}, "paused": False},
                     datetime(2026, 12, 3, 1, 5, tzinfo=timezone.utc))
station_standards.over_bound(runtime, datetime(2026, 12, 3, 1, 6, tzinfo=timezone.utc),
                              {"merge.wait_p50_min": 30}, {"merge.wait_p50_min": ["issue-101"]}, home)
rows = [json.loads(line) for line in open(events)]
recovered = [row for row in rows if row["alert"] == "STATION-STALLED station=review"]
assert len(recovered) == 2 and recovered[-1]["resulting_state"].startswith("OK ") \
    and recovered[-1]["result"] == "observed", recovered
over = [row for row in rows if row["alert"] == "STATION-OVER metric=merge.wait_p50_min"]
assert len(over) == 2 and over[-1]["resulting_state"] == "OK value=30 healthy-bound=31" \
    and over[-1]["result"] == "observed", over
print("factory-control-action.test.sh: pass")
PY
