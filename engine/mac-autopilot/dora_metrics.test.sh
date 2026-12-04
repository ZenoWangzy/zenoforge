#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "$0")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "$0")" && pwd -P)"
python3 -I - "$script_dir" <<'PY'
import os, sys, tempfile
from datetime import datetime, timezone
sys.path.insert(0, sys.argv[1])
import dora_metrics as D

now = datetime(2026, 12, 3, 12, 30, tzinfo=timezone.utc).timestamp()
runs = [
    {"id": 7, "conclusion": "success", "updatedAt": "2026-12-02T11:00:00Z", "included_commits": ["m0"], "log": "release completed"},
    {"id": 8, "conclusion": "failure", "updatedAt": "2026-12-03T10:00:00Z", "log": "RELEASE-FAIL-CAUSE: release hook rejected\nfailure details"},
    {"id": 9, "conclusion": "success", "updatedAt": "2026-12-03T11:00:00Z", "included_commits": ["m1"], "log": "release completed"},
    {"id": 10, "conclusion": "failure", "updatedAt": "2026-12-03T11:30:00Z", "log": "step failed\ncommon successful terminal"},
    {"id": 11, "conclusion": "failure", "updatedAt": "2026-12-03T11:40:00Z", "log": "step failed\nconnection dropped"},
    {"id": 12, "conclusion": "success", "updatedAt": "2026-12-03T12:00:00Z", "included_commits": ["m2"], "log": "common successful terminal\nrelease completed"},
]
prs = [
    {"mergedAt": "2026-12-02T10:00:00Z", "mergeCommit": {"oid": "m0"}},
    {"mergedAt": "2026-12-03T10:30:00Z", "mergeCommit": {"oid": "m1"}},
    {"mergedAt": "2026-12-03T11:20:00Z", "mergeCommit": {"oid": "m2"}},
]
metrics = D.compute(runs, prs, now)
fourteen = metrics["14d"]
assert fourteen["deployment_frequency"] == 3, fourteen
assert fourteen["change_lead_time_p50_hours"] == 0.67, fourteen
assert fourteen["change_lead_time_p90_hours"] == 0.93, fourteen
assert fourteen["change_failure_rate_pct"] == 50.0, fourteen
assert fourteen["recovery_time_p50_hours"] == 0.5, fourteen
assert fourteen["recovery_time_p90_hours"] == 0.9, fourteen
assert fourteen["failure_causes"] == {"connection dropped": 1, "release hook rejected": 1}, fourteen
one = metrics["1h"]
assert one["deployment_frequency"] == 1, one
assert one["change_lead_time_p50_hours"] == 0.67, one
assert one["change_failure_rate_pct"] == 66.67, one
assert one["recovery_time_p50_hours"] == 0.42, one
assert one["recovery_time_p90_hours"] == 0.48, one
assert one["failure_causes"] == {"connection dropped": 1}, one

standard = {"healthy": 10, "unhealthy": 20, "basis": "fixture measured release baseline"}
target = {"release_workflow": "Release", "standards": {"change_failure_rate_pct": standard}}
snapshot = {"runs": runs, "prs": prs, "cache": {"logs": {}, "comparisons": {}}}
calls = []
def collect(repo, workflow, cached, fetched):
    calls.append((repo, workflow))
    return snapshot

with tempfile.TemporaryDirectory() as directory:
    result = D.load_target("example/project", target, directory + "/metrics.json", now,
                           directory + "/agent", collect)
    again = D.load_target("example/project", target, directory + "/metrics.json", now + 300,
                          directory + "/agent", collect)
    alert_path = directory + "/agent/logs/head-watch.alerts"
    with open(alert_path, encoding="utf-8") as stream:
        alerts = stream.read().splitlines()
    assert result["standards"]["change_failure_rate_pct"]["status"] == "UNHEALTHY", result
    assert again["standards"]["change_failure_rate_pct"]["status"] == "UNHEALTHY", again
    assert len(alerts) == 1 and "DORA-UNHEALTHY" in alerts[0], alerts
    assert calls == [("example/project", "Release")], calls
    D.load_target("example/project", target, directory + "/metrics.json", now + 3600,
                  directory + "/agent", collect)
    assert calls == [("example/project", "Release"), ("example/project", "Release")], calls

invalid = D.evaluate_standards(metrics, {"change_failure_rate_pct": {"healthy": 0, "unhealthy": 1, "basis": "short"}})
assert invalid["change_failure_rate_pct"]["status"] == "STANDARD-INVALID", invalid
with tempfile.TemporaryDirectory() as directory:
    D.load_target("example/unmeasured", {"release_workflow": "Release", "standards": {}},
                  directory + "/metrics.json", now, directory + "/agent", collect)
    assert not os.path.exists(directory + "/agent/logs/head-watch.alerts")
print("dora_metrics.test.sh: fixture metrics, cause filtering, hourly cache and alert pass")
PY
