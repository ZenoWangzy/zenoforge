#!/usr/bin/env bash
# node_health.py：按 NODE-HEALTH.md 的标准给每个环节打分；正常结束的 worker 计时、无报告率、首评通过率、
# 返工轮数、仍在等待的单元计入等待时长、supervisor 响应时延、--alert 每小时每指标只报一次。
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/../.." && pwd -P)"
fail() { echo "node_health.test.sh: $*" >&2; exit 1; }
park_health_test() {
  python3 - "$script_dir" "$test_env_root" <<'CHECK'
import datetime as dt, json, pathlib, sys
sys.path.insert(0, sys.argv[1])
import node_health, park_health
root = pathlib.Path(sys.argv[2]) / "park-health"
root.mkdir()
now = dt.datetime(2026, 12, 15, 12, tzinfo=dt.timezone.utc)
limits = {category: 24 + index for index, category in enumerate(park_health.CATEGORIES)}
at = lambda hours: (now - dt.timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ")
park_stages = {
    "session-owned": "session-owned-release",
    "issue-held": "supervisor-issue-held",
    "on-hold": "size-recut-held",
    "ticket-stop-loss": "supervisor-budget-park",
    "recut-children": "supervisor-budget-park",
    "dep-dead-repeat": "supervisor-park",
}
live, archive = [], []
for index, category in enumerate(park_health.CATEGORIES):
    live.extend([
        {"id": f"old-{index}", "stage": "parked", "parked_reason": category, "history": [
            {"stage": park_stages[category], "at": at(limits[category] + 2)},
            {"stage": "post-park-observation", "at": at(1)},
        ]},
        {"id": f"fresh-{index}", "stage": "parked", "parked_reason": category,
         "history": [{"stage": park_stages[category], "at": at(1)}]},
    ])
    archive.append({"id": f"exit-{index}", "stage": "closed", "history": [
        {"stage": "park-expiry-exit", "result": f"category={category} action=arbiter", "at": at(1)}
    ]})
(root / "units.json").write_text(json.dumps({"units": live}))
(root / "units-archive.json").write_text(json.dumps({"units": archive}))
metrics = park_health.collect(root, now)
for category in park_health.CATEGORIES:
    assert metrics[park_health.metric_id(category, "count")] == 2, category
    assert metrics[park_health.metric_id(category, "oldest_hours")] == limits[category] + 2, category
    assert metrics[park_health.metric_id(category, "exits_24h")] == 1, category
criteria = dict(node_health.CRITERIA)
park_health.install_limits(criteria, limits)
for category in park_health.CATEGORIES:
    row = criteria[park_health.metric_id(category, "oldest_hours")]
    assert row[2:4] == (limits[category], limits[category]), (category, row)
    assert node_health.status_of(limits[category], row[2], row[3], row[4]) == "OK", category
    assert node_health.status_of(limits[category] + 0.1, row[2], row[3], row[4]) == "UNHEALTHY", category
    assert park_health.metric_id(category, "count") in node_health.MEANING
    assert f"`{park_health.metric_id(category, 'exits_24h')}`" in pathlib.Path(sys.argv[1], "NODE-HEALTH.md").read_text()
assert park_health.limits_from_config({"park_expiry_hours": limits}) == limits
template = json.loads(pathlib.Path(sys.argv[1], "config.template.json").read_text())
assert park_health.DEFAULT_LIMITS == template["park_expiry_hours"]
malformed = [
    {"id": "null-history", "stage": "parked", "parked_reason": "issue-held", "history": None},
    {"id": "object-history", "stage": "parked", "parked_reason": "on-hold", "history": {"at": at(8)}},
]
(root / "units.json").write_text(json.dumps({"units": malformed}))
(root / "units-archive.json").write_text(json.dumps({"units": [
    {"id": "null-archive", "history": None},
    {"id": "non-list-archive", "history": "invalid"},
]}))
metrics = park_health.collect(root, now)
assert metrics[park_health.metric_id("issue-held", "count")] == 1
assert metrics[park_health.metric_id("on-hold", "count")] == 1
assert metrics[park_health.metric_id("issue-held", "oldest_hours")] is None
assert metrics[park_health.metric_id("on-hold", "oldest_hours")] is None
assert all(metrics[park_health.metric_id(category, "exits_24h")] == 0 for category in park_health.CATEGORIES)
fallback_units = [
    {"id": "parked-at-fallback", "stage": "parked", "parked_reason": "ticket-stop-loss",
     "parked_at": at(limits["ticket-stop-loss"] + 2), "history": [{"stage": "unit-created", "at": at(1)}]},
    {"id": "first-history-fallback", "stage": "parked", "parked_reason": "recut-children", "history": [
        {"stage": "unit-created", "at": at(limits["recut-children"] + 3)},
        {"stage": "post-park-observation", "at": at(1)}]},
    {"id": "missing-park-date", "stage": "parked", "parked_reason": "dep-dead-repeat", "history": []},
]
(root / "units.json").write_text(json.dumps({"units": fallback_units}))
(root / "units-archive.json").write_text(json.dumps({"units": []}))
metrics = park_health.collect(root, now)
assert metrics[park_health.metric_id("ticket-stop-loss", "oldest_hours")] == limits["ticket-stop-loss"] + 2
assert metrics[park_health.metric_id("recut-children", "oldest_hours")] == limits["recut-children"] + 3
assert metrics[park_health.metric_id("dep-dead-repeat", "count")] == 1
assert metrics[park_health.metric_id("dep-dead-repeat", "oldest_hours")] is None
criteria = dict(node_health.CRITERIA)
park_health.install_limits(criteria, limits)
rows = node_health.score(metrics, criteria)
missing_age_metric = park_health.metric_id("dep-dead-repeat", "oldest_hours")
missing_age_row = next(row for row in rows if row[1] == missing_age_metric)
assert missing_age_row[7] == "UNHEALTHY", missing_age_row
runtime = root / "runtime"
node_health.health_standards.write_health_alerts(
    str(runtime), str(root / "agent"), rows, now, node_health.live_delivery.display_value,
    lambda: "NODE-HEALTH.md")
alert = (runtime / "alerts" / "node-health.md").read_text()
assert f"NODE-UNHEALTHY metric={missing_age_metric}" in alert, alert
print("node_health park category metrics and limits: PASS")
CHECK
}
if [[ "${NODE_HEALTH_TEST_RELEASE_QUEUE_ONLY:-}" == 1 ]]; then
  python3 - "$script_dir" "$repo_root" <<'CHECK'
import datetime as dt, json, pathlib, subprocess, sys, tempfile
import os
sys.path.insert(0, sys.argv[1])
import node_health, release_batch, release_queue
now = dt.datetime(2026, 10, 19, 12, tzinfo=dt.timezone.utc)
with tempfile.TemporaryDirectory() as root:
    runtime, home = pathlib.Path(root, "runtime"), pathlib.Path(root, "agent")
    state = home / "state"
    runtime.mkdir()
    state.mkdir(parents=True)
    bin_dir = pathlib.Path(root, "bin")
    bin_dir.mkdir()
    for command, status in (("journalctl", 0), ("systemctl", 1)):
        path = bin_dir / command
        path.write_text(f"#!/bin/sh\nexit {status}\n")
        path.chmod(0o755)
    os.environ["PATH"] = str(bin_dir) + os.pathsep + os.environ["PATH"]
    (runtime / "alerts").mkdir()
    (runtime / "alerts" / "events.md").write_text("")
    (runtime / "awaiting-release-census.json").write_text(json.dumps({
        "schema": 1, "created_at": now.timestamp(), "complete": True,
        "issues": [{"number": 9001, "state": "OPEN"}],
    }))
    (state / "9001.json").write_text(json.dumps({
        "state": "awaiting-release", "deploy_state": "pending",
        "state_changed_at": "2026-10-16T12:00:00Z",
        "run": {"evidence": {"merged_pr": {"merge_sha": "f" * 40}}},
    }))
    live_sha = subprocess.run(
        ["git", "-C", sys.argv[2], "rev-parse", "HEAD"],
        text=True, capture_output=True, check=True).stdout.strip()
    (state / "live-sha.json").write_text(json.dumps({
        "sha": live_sha, "at": "2026-10-19T12:00:00Z", "source": "test",
    }))
    queue = release_queue.summarize(release_queue.read_states(str(home)), {9001}, str(home), sys.argv[2], now)
    assert queue["waiting"] == 1 and queue["oldest_wait_hours"] == 72, queue
    assert release_queue.report_line(queue) == (
        "release queue: waiting=1 oldest=72h merged-not-deployed=1/72h deployed-not-closed=0/none")
    (runtime / "release-train.json").write_text('{"status":"released"}')
    metrics = {}
    release_batch.collect_train_metrics(metrics, str(runtime), now, node_health.ts)
    assert metrics["release.hours_waiting"] == 0, metrics
print("node_health release queue with zero batch wait: PASS")
CHECK
  exit 0
fi
if [[ "${NODE_HEALTH_TEST_PARK_HEALTH_ONLY:-}" == 1 ]]; then
  park_health_test || fail 'park category metrics or configured alert limits wrong'
  exit 0
fi
python3 - "$script_dir" <<'TRAFFIC' || fail 'daily network traffic scoring or alert failed'
import datetime as dt, json, os, sys, tempfile
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import health_standards, node_health, traffic_health
metric = traffic_health.METRIC_ID
assert metric in node_health.CRITERIA and metric in node_health.MEANING and metric in node_health.SOURCE
assert f"`{metric}`" in Path(sys.argv[1], "NODE-HEALTH.md").read_text()
def write_day(home, day, rx, tx, categories, partial=False):
    path = Path(home, "metrics", f"traffic-{day:%Y-%m-%d}.jsonl")
    path.parent.mkdir(parents=True, exist_ok=True)
    coverage = {"partial": True} if partial else {"complete": True}
    path.write_text(json.dumps({"daily": {"rx_bytes": rx, "tx_bytes": tx,
        "category_rx_bytes": categories, "coverage": coverage}}) + "\n")
    return path
def scored(value, bounds):
    criteria = {metric: ("host", "daily wire traffic", *bounds)}
    if len(bounds) == 2:
        criteria[metric] += (False,)
    return node_health.score({metric: value}, criteria)[0]
def no_alert(home, runtime, value, detail, now):
    row = scored(value, node_health.CRITERIA[metric][2:])
    health_standards.write_health_alerts(runtime, home, [row], now, str, lambda: "NODE-HEALTH.md",
        {metric: detail} if detail else {})
    assert not Path(runtime, "alerts", "node-health.md").exists()
with tempfile.TemporaryDirectory() as root:
    home, runtime = Path(root, "home"), Path(root, "breach")
    now = dt.datetime.now(dt.timezone.utc)
    today = now.date()
    complete = write_day(home, today - dt.timedelta(days=1), 24_000_000_000, 1_000_000_000,
        {"github": 20_000_000_000, "other": 4_000_000_000})
    partial = write_day(home, today, 90_000_000_000, 0, {"ignored": 90_000_000_000}, True)
    value, detail = traffic_health.collect(home)
    assert value == 25 and detail == "largest-category=github", (value, detail)
    assert traffic_health.baseline(home) is None
    assert scored(value, node_health.CRITERIA[metric][2:])[-1] == "OK"
    no_alert(str(home), str(Path(root, "measured-only")), value, detail, now)
    row = scored(value, (10, 20))
    assert row[-1] == "UNHEALTHY", row
    health_standards.write_health_alerts(str(runtime), str(home), [row], now, str,
        lambda: "NODE-HEALTH.md", {metric: detail})
    alert = Path(runtime, "alerts", "node-health.md").read_text()
    assert f"metric={metric}" in alert and "largest-category=github" in alert, alert
    write_day(home, today - dt.timedelta(days=1), 9_000_000_000, 1_000_000_000, {"github": 8_000_000_000})
    value, detail = traffic_health.collect(home)
    assert value == 10 and scored(value, (10, 20))[-1] == "OK", value
    complete.unlink()
    value, detail = traffic_health.collect(home)
    assert value is None and detail is None
    no_alert(str(home), str(Path(root, "partial-only")), value, detail, now)
    partial.unlink()
    value, detail = traffic_health.collect(home)
    assert value is None and detail is None
    no_alert(str(home), str(Path(root, "empty")), value, detail, now)
with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    today = dt.datetime.now(dt.timezone.utc).date()
    for days_ago, tenths in ((15, 10), (6, 20), (5, 30), (4, 41), (3, 50), (2, 62), (1, 122)):
        write_day(home, today - dt.timedelta(days=days_ago), tenths * 80_000_000,
            tenths * 20_000_000, {"largest": tenths * 70_000_000})
    write_day(home, today, 99_000_000_000, 0, {"partial": 99_000_000_000}, True)
    value, detail = traffic_health.collect(home)
    baseline = traffic_health.baseline(home)
    assert value == 12.2 and detail == "largest-category=largest", (value, detail)
    assert baseline == {"healthy": 5, "unhealthy": 7, "samples": 7,
        "start": (today - dt.timedelta(days=15)).isoformat(), "end": (today - dt.timedelta(days=1)).isoformat()}, baseline
    criteria, bases, counts = {metric: node_health.CRITERIA[metric]}, {}, {}
    traffic_health.collect(home, criteria, bases, counts)
    assert criteria[metric][2:] == (5, 7, False) and counts[metric] == 7, (criteria, counts)
    assert bases[metric] == f"7 complete UTC days {baseline['start']} through {baseline['end']}; median=5 GB, p90=7 GB, rounded up", bases
    row = scored(value, (baseline["healthy"], baseline["unhealthy"], False))
    assert row[-1] == "UNHEALTHY"
    runtime = Path(root, "baseline-breach")
    health_standards.write_health_alerts(str(runtime), str(home), [row], dt.datetime.now(dt.timezone.utc), str,
        lambda: "NODE-HEALTH.md", {metric: detail})
    alert = Path(runtime, "alerts", "node-health.md").read_text()
    assert "unhealthy-bound=7" in alert and "largest-category=largest" in alert, alert
    assert "median" in Path(sys.argv[1], "NODE-HEALTH.md").read_text()
with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    today = dt.datetime.now(dt.timezone.utc).date()
    for days_ago, tenths in ((31, 10), (6, 20), (5, 30), (4, 41), (3, 50), (2, 62), (1, 122)):
        write_day(home, today - dt.timedelta(days=days_ago), tenths * 80_000_000,
            tenths * 20_000_000, {"largest": tenths * 70_000_000})
    write_day(home, today, 99_000_000_000, 0, {"partial": 99_000_000_000}, True)
    assert traffic_health.baseline(home) is None
    value, detail = traffic_health.collect(home)
    assert value == 12.2 and detail == "largest-category=largest", (value, detail)
    assert scored(value, node_health.CRITERIA[metric][2:])[-1] == "OK"
    no_alert(str(home), str(Path(root, "stale-baseline")), value, detail, dt.datetime.now(dt.timezone.utc))
TRAFFIC
config_root="$test_env_root/config/.zenoforge"
mkdir -p "$config_root/state" "$config_root/mac-autopilot"
cp "$script_dir/NODE-HEALTH.md" "$config_root/mac-autopilot/NODE-HEALTH.md"
health_doc="$(PYTHONPATH="$script_dir" ZF_CONFIG_ROOT="$config_root" python3 -c 'import node_health; print(node_health.health_doc_reference())')"
[[ "$health_doc" == "$config_root/mac-autopilot/NODE-HEALTH.md" ]] || fail 'health documentation did not resolve from target config'
sup="$test_env_root/sup"; a="$sup/autopi"; mkdir -p "$a/alerts"
audit="$test_env_root/actions-run-cancellations.jsonl"
cat > "$audit" <<'JSON'
{"when":"2026-10-19T10:00:00Z","run_id":"deferred-1","repo":"example-maintainer/example-repo","reason":"ci deferred"}
{"when":"2026-10-19T10:01:00Z","run_id":"deferred-1","repo":"example-maintainer/example-repo"}
{"when":"2026-10-19T10:05:00Z","run_id":"repair-1","repo":"example-maintainer/example-repo","reason":"repair dispatched"}
{"when":"2026-10-19T10:06:00Z","run_id":"repair-1","repo":"example-maintainer/example-repo"}
{"when":"2026-10-19T10:07:00Z","run_id":"superseded-1","repo":"example-maintainer/example-repo","reason":"superseded by newer main head"}
{"when":"2026-10-19T04:00:00Z","run_id":"parked-1","repo":"example-maintainer/example-repo","reason":"parked"}
{"when":"2026-10-19T11:00:00Z","run_id":"hold-1","repo":"example-maintainer/example-repo","reason":"ci hold"}
{"when":"2026-10-18T10:00:00Z","run_id":"hold-2","repo":"example-maintainer/example-repo","reason":"ci hold"}
{"when":"2026-10-17T10:00:00Z","run_id":"hold-old","repo":"example-maintainer/example-repo","reason":"ci hold"}
{"when":"2026-10-19T10:00:00Z","run_id":"other-repo","repo":"other/repo","reason":"ci deferred"}
JSON
prs="$test_env_root/open-prs.json"
cat > "$prs" <<'JSON'
[{"number":111,"head":{"ref":"agent/issue-111"},"labels":[{"name":"agent/ci-gated"}]},
 {"number":112,"head":{"ref":"agent/issue-112"},"labels":[]},
 {"number":113,"head":{"ref":"hand/x"},"labels":[{"name":"agent/ci-gated"}]}]
JSON
mkdir -p "$test_env_root/bin"
cat > "$test_env_root/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == api && "${2:-}" == repos/*/pulls\?state=open* ]]; then jq -c "${@: -1}" "$NODE_HEALTH_PRS"; exit 0; fi
if [[ "${1:-}" == issue && "${2:-}" == list && "$*" == *"--state closed"* ]]; then printf '[]\n'; exit 0; fi
if [[ "${1:-}" == api && "${2:-}" == graphql && "$*" == *"search(query"* ]]; then
  printf '%s\n' '{"data":{"search":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}'
  exit 0
fi
echo "unexpected fake gh call: $*" >&2
exit 43
GH
chmod +x "$test_env_root/bin/gh"
export PATH="$test_env_root/bin:$PATH" NODE_HEALTH_PRS="$prs"
run() { # name minutes-long tokens with-report
  local start="2026-10-19T${2}:00Z" log="$sup/$1.worker.log"
  printf 'codex\ntokens used\n%s\ndone\n' "$4" > "$log"
  touch -d "$(date -u -d "$start + $3 minutes" +%Y-%m-%dT%H:%M:%SZ)" "$log"
  [[ "$5" == 1 ]] && echo report > "$sup/$1.md"
  return 0
}
run impl-issue-1-20261019T100000Z 10:00 20 100000 1
run impl-issue-2-20261019T100500Z 10:05 40 100000 0
run review-11-20261019T103000Z 10:30 6 50000 1
run impl-11-fix-20261019T104000Z 10:40 12 300000 1
run review-11-r-20261019T110000Z 11:00 4 50000 1
run review-11-r-20261019T111500Z 11:15 3 1000 1   # arbiter rereview without a repair before it: must not push the share past 100
run review-11-20260101T100000Z 10:00 6 999999 1   # outside the window
run impl-issue-3-20261019T114000Z 11:40 15 1000 0   # still running at 12:00 (log touched 11:55): not a no-report run
for n in {1..9}; do run "impl-fixture-$n-20261019T061000Z" 06:10 20 0 1; done
cat > "$a/units.json" <<'JSON'
{"units":[
 {"id":"pr-11","stage":"merged","review_findings":[
   {"round":1,"at":"2026-10-19T10:36:00Z","report":"review-11.md","block":"ok","findings":[]},
   {"round":2,"at":"2026-10-19T10:50:00Z","report":"review-11-r.md","block":"missing","findings":[]},
   {"round":3,"at":"2026-10-19T11:20:00Z","report":"review-11-r2.md","block":"missing","findings":[]},
   {"round":4,"at":"2026-10-18T09:00:00Z","report":"old.md","block":"missing","findings":[]}],"history":[
   {"stage":"review-request-changes","at":"2026-10-19T10:36:00Z"},
   {"stage":"repair-delivered","at":"2026-10-19T10:52:00Z"},
   {"stage":"review-approve","at":"2026-10-19T11:04:00Z"},
   {"stage":"merged","at":"2026-10-19T11:34:00Z"}]},
 {"id":"pr-12","stage":"ready-to-merge","history":[
   {"stage":"review-approve","at":"2026-10-19T10:00:00Z"},
   {"stage":"ci-red","result":"Required CI gates","at":"2026-10-19T10:30:00Z"},
   {"stage":"supervisor-arbiter","at":"2026-10-17T10:00:00Z"}]},
 {"id":"pr-14","stage":"ready-to-merge","history":[{"stage":"review-approve","at":"2026-10-19T09:30:00Z"},
   {"stage":"precheck","result":"PRECHECK: SKIP workspace package selection failed","at":"2026-10-19T09:35:00Z"},
   {"stage":"ci-test-red","tests":["a.test.ts"],"at":"2026-10-19T09:40:00Z"},
   {"stage":"supervisor-cap-default","at":"2026-10-17T09:00:00Z"}]},
 {"id":"pr-11b","stage":"closed","history":[{"stage":"supervisor-arbiter","at":"2026-10-19T10:40:00Z"}]},
 {"id":"pr-13","stage":"supervisor-review","history":[
   {"stage":"supervisor-arbiter","at":"2026-10-19T06:30:00Z"},
   {"stage":"supervisor-escalated","at":"2026-10-19T09:00:00Z"},
   {"stage":"supervisor-requeue","at":"2026-10-19T11:00:00Z"},
   {"stage":"supervisor-arbiter","at":"2026-10-19T08:00:00Z"},
   {"stage":"advisor-ruling","at":"2026-10-19T11:01:00Z"},{"stage":"advisor-unavailable","at":"2026-10-19T11:02:00Z"},
   {"stage":"worker-no-output","at":"2026-10-19T11:10:00Z"},
   {"stage":"supervisor-cap-default","at":"2026-10-19T10:45:00Z"}]},
 {"id":"pr-cap-park","stage":"parked","parked_reason":"supervisor-budget","history":[
   {"stage":"supervisor-budget-park","result":"arbitration budget exhausted for pr-cap-park (runs=4 entries=4)","at":"2026-10-19T08:00:00Z"}]}
]}
JSON
printf '[2026-10-19T11:00:00Z] tick done units=3 live=1\n[2026-10-19T11:05:00Z] tick done units=3 live=1\n[2026-10-19T11:12:00Z] tick done units=3 live=1\n[2026-10-19T11:00:00Z] harvest-station done secs=9 gh_calls=2 lock_wait=0 lock_hold=7 workers=1 harvested=1 deferred=0 limit=240s ended=11:00:09Z phases=harvest_workers:7s/2gh\n[2026-10-19T11:02:00Z] harvest-station done secs=3 gh_calls=0 lock_wait=0 lock_hold=0 workers=0 harvested=0 deferred=0 limit=240s ended=11:02:03Z phases=none\n[2026-10-19T11:04:00Z] harvest-station done secs=3 gh_calls=0 lock_wait=0 lock_hold=0 workers=0 harvested=0 deferred=0 limit=240s ended=11:04:03Z phases=none\n[2026-10-19T11:10:00Z] harvest-station done secs=3 gh_calls=0 lock_wait=0 lock_hold=0 workers=0 harvested=0 deferred=0 limit=240s ended=11:10:03Z phases=none\n[2026-10-19T11:01:00Z] existing-walk done secs=40 rows=38 lock_wait=0.0 lock_hold=0.3 lap_done=true walked=38 gh_calls=3 rc=0 limit=240s ended=11:01:40Z\n[2026-10-19T11:02:30Z] existing-walk done secs=40 rows=38 lock_wait=0.0 lock_hold=0.3 lap_done=true walked=38 gh_calls=3 rc=0 limit=240s ended=11:02:40Z\n[2026-10-19T11:04:00Z] existing-walk done secs=40 rows=38 lock_wait=0.0 lock_hold=0.3 lap_done=true walked=38 gh_calls=3 rc=0 limit=240s ended=11:04:40Z\n[2026-10-19T11:09:00Z] existing-walk done secs=40 rows=38 lock_wait=0.0 lock_hold=0.3 lap_done=true walked=38 gh_calls=3 rc=0 limit=240s ended=11:09:40Z\n' > "$a/scheduler.log"
printf '%s\n' '{"review.first_pass_pct":{"healthy":40,"unhealthy":10,"basis":"fixture bound used to verify configured scoring"}}' > "$config_root/mac-autopilot/health-standards.json"

python3 - "$a/units.json" <<'PY'
import json, sys
path=sys.argv[1]; doc=json.load(open(path))
for i in range(20,29):
    events=[{"stage":"created","at":"2026-10-19T07:00:00Z"},{"stage":"supervisor-escalated","at":"2026-10-19T08:00:00Z"},
            {"stage":"supervisor-decision","at":"2026-10-19T10:00:00Z"},{"stage":"review-approve","at":"2026-10-19T10:00:00Z"}]
    if i < 26: events.append({"stage":"ci-red","result":"Required CI gates","at":"2026-10-19T10:10:00Z"})
    doc["units"].append({"id":f"pr-{i}","stage":"ready-to-merge","history":events})
json.dump(doc,open(path,"w"))
PY
for minute in 17 22 27 32 37 42 47 52; do printf '[2026-10-19T11:%s:00Z] tick done units=3 live=1\n' "$minute"; done >> "$a/scheduler.log"
for minute in 12 14 16 18 20 22 24; do printf '[2026-10-19T11:%s:00Z] harvest-station done\n' "$minute"; done >> "$a/scheduler.log"
for stamp in 11:10:30 11:12:00 11:13:30 11:15:00 11:16:30 11:18:00 11:19:30; do printf '[2026-10-19T%sZ] existing-walk done\n' "$stamp"; done >> "$a/scheduler.log"
cat > "$a/ci-spend.json" <<'JSON'
{"sampled_at":"2026-10-19T11:30:00Z","pr_failed_cancelled_pct":20.004}
JSON
pause_since="2026-10-19T11:50:00Z"
mkdir -p "$AGENT_HOME"
printf '%s\n' '{"daily_token_budget":10000000}' > "$a/config.json"
printf '%s\n' '{"status":"released"}' > "$a/release-train.json"
jq -n --argjson created_at "$(date -u -d '2026-10-19T12:00:00Z' +%s)" \
  '{schema:1,created_at:$created_at,complete:true,issues:[{number:9001,state:"OPEN"}]}' \
  > "$a/awaiting-release-census.json"
mkdir -p "$AGENT_HOME/state"
jq -n --arg sha "$(git -C "$repo_root" rev-parse HEAD)" \
  '{state:"awaiting-release",deploy_state:"pending",state_changed_at:"2026-10-16T12:00:00Z",run:{evidence:{merged_pr:{merge_sha:("f" * 40)}}}}' \
  > "$AGENT_HOME/state/9001.json"
jq -n --arg sha "$(git -C "$repo_root" rev-parse HEAD)" \
  '{sha:$sha,at:"2026-10-19T12:00:00Z",source:"test"}' > "$AGENT_HOME/state/live-sha.json"
# owner + future expires_at: this PAUSE is a held line WITH hold metadata, so it must not count as a violation
jq -n --arg timestamp "$pause_since" --arg expires "2026-10-26T00:00:00Z" \
  '{reason:"refactor",caller:"operator",issue:"none",provider:"none",model:"none",timestamp:$timestamp,owner:"founder",expires_at:$expires}' > "$AGENT_HOME/PAUSE"
printf '[2026-10-19T11:40:00Z] tick-phases kind=full phases=dispatch_pending:10s/2gh/cpu=3.250s,cleanup_tick:5s/0gh/cpu=1.250s\n' >> "$a/scheduler.log"
out="$(ZF_CONFIG_ROOT="$config_root" python3 "$script_dir/health-live-fixture.py" quota_spend --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-19T12:00:00Z --json "$a/node-health.json")"
jq -e '.scheduler_cpu.top_phases == [{"name":"dispatch_pending","cpu_seconds":3.25},{"name":"cleanup_tick","cpu_seconds":1.25}]' "$a/node-health.json" >/dev/null || fail 'scheduler CPU phases missing from the scorecard'
grep -Fq 'scheduler control-plane CPU' <<< "$out" || fail 'scheduler CPU missing from scorecard text'
jq -se --slurpfile live "$a/node-health.json" 'length == 1 and .[0].source == "node_health.py" and .[0].at == "2026-10-19T12:00:00Z" and .[0].sample == $live[0]' \
  "$a/health-history/node-2026-10.jsonl" >/dev/null || fail 'node history does not match the live sample'
source_commit="$(git -C "$repo_root" rev-parse HEAD)"
jq -e --arg sampled_at '2026-10-19T12:00:00Z' --arg source_commit "$source_commit" --arg pause_since "$pause_since" \
  '.generated == $sampled_at and .generated_at == $sampled_at and .source_commit == $source_commit
   and .paused == {since:$pause_since,reason:"refactor"} and (.quota_spend | type == "object")' \
  "$a/node-health.json" >/dev/null || fail 'scorecard JSON lacks its sample time, source commit or PAUSE details'
jq -e '.metrics[] | select(.id == "tokens.worker_per_day")
  | .value == 602000 and .healthy == 10000000 and .unhealthy == 10000001 and .source != ""' \
  "$a/node-health.json" >/dev/null || fail 'daily worker token metric did not report the fixture total and configured budget'
jq -e 'any(.metrics[]; .id == "release.hours_waiting" and .value == 0)
  and .release_queue.waiting == 1 and .release_queue.oldest_wait_hours == 72' \
  "$a/node-health.json" >/dev/null || fail 'release queue length and oldest age must remain visible when batch wait is zero'
grep -Fq 'release queue: waiting=1 oldest=72h' <<<"$out" || fail 'node-health text omitted the release queue while batch wait was zero'
python3 - "$script_dir" <<'CHECK'
import sys
sys.path.insert(0, sys.argv[1]); import node_health as n
assert n.worker_tokens_per_day([]) is None
assert n.worker_tokens_per_day([{"tokens": 125}, {"tokens": 375}]) == 500
CHECK
# 11-20: while PAUSE stands an idle station reads PAUSED, not UNHEALTHY; the rest of the suite scores an unpaused line.
grep -Eq ' 50 .*PAUSED$' <<<"$(grep -F 'implement runs with no report' <<<"$out")" || fail "paused station must read PAUSED: $out"
mv "$AGENT_HOME/PAUSE" "$AGENT_HOME/PAUSE.suite"
rm "$AGENT_HOME/state/live-sha.json"
out="$(ZF_CONFIG_ROOT="$config_root" python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-19T12:00:00Z --alert --json "$a/node-health.json")"
row() { grep -F "$1" <<<"$out" | head -1; }
grep -Eq ' 20 .*OK$' <<<"$(row 'implement run minutes p50')" || fail "implement wall time status wrong: $(row 'implement run minutes')"
grep -Eq ' 50 .*UNHEALTHY$' <<<"$(row 'implement runs with no report')" || fail "no-report rate wrong: $(row 'no report')"
grep -Eq ' 92 +>=40 .*OK$' <<<"$(row 'approved on their first review')" || fail "first-pass yield or override wrong: $(row 'first review %')"
grep -Eq ' 0 .*OK$' <<<"$(row 'rounds before approve')" || fail "rounds p90 status wrong: $(row 'rounds')"
grep -Eq ' 58 .*UNHEALTHY$' <<<"$(row 'share of worker tokens')" || fail "rework token share wrong: $(row 'share of worker tokens')"
grep -Eq ' 100 .*OK$' <<<"$(row 'followed by an incremental rereview')" || fail "incremental rereview share wrong: $(row 'incremental rereview')"
grep -Eq ' 120 .*WARN$' <<<"$(row 'approve -> merged')" || fail "approve-to-merge status wrong: $(row 'approve -> merged')"
# ci-test-red（L75 起 CI 红的主类）也算批准后 CI 红：漏掉它看板曾报 2%，实际 24h 内 74 单
grep -Eq ' 67 .*UNHEALTHY$' <<<"$(row 'then saw CI red')" || fail "red-after-approve wrong (ci-test-red must count): $(row 'CI red')"
grep -Eq ' 1 .*UNHEALTHY$' <<<"$(row 'local prechecks skipped by package selector')" || fail "precheck package-selection failure not guarded: $(row 'local prechecks skipped by package selector')"
grep -Eq ' 120 .*WARN$' <<<"$(row 'escalation -> supervisor')" || fail "supervisor latency status wrong: $(row 'escalation')"
grep -Eq ' 1 .*OK$' <<<"$(row 'worker-no-output events')" || fail "deaths wrong: $(row 'worker-no-output')"
grep -Eq ' 50 .*UNHEALTHY$' <<<"$(row 'advisor asks that got no ruling')" || fail "advisor failure share wrong: $(row 'advisor asks')"
grep -Eq ' 300 .*WARN$' <<<"$(row 'between tick starts')" || fail "tick gap status wrong: $(row 'tick starts')"
# harvest station: the gaps of the four pass starts are 120, 120 and 360 s, so the median is 120 (the tick lines do not count)
grep -Eq ' 120 .*OK$' <<<"$(row 'between harvest station pass starts')" || fail "harvest gap status wrong: $(row 'harvest station pass starts')"
jq -e '.metrics[] | select(.id == "scheduler.harvest_gap_p50") | .value == 120 and .healthy == 120 and .unhealthy == 300 and .source != ""' \
  "$a/node-health.json" >/dev/null || fail 'harvest gap row lacks its bounds or source'
# harvest_health.py: no scheduler.log gives no value, never 0
python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import harvest_health as h; assert h.metrics("/nonexistent/scheduler.log", None, None, None, None) == {h.ID: None}' "$script_dir" || fail 'harvest_health with no log wrong'
# existing-walk station: pass starts 90, 90 and 300 s apart, so the median is 90 (the harvest and tick lines do not count)
grep -Eq ' 90 .*OK$' <<<"$(row 'between existing-walk station pass starts')" || fail "existing-walk gap status wrong: $(row 'existing-walk station pass starts')"
jq -e '.metrics[] | select(.id == "scheduler.existing_walk_gap_p50") | .value == 90 and .healthy == 120 and .unhealthy == 300 and .source != ""' \
  "$a/node-health.json" >/dev/null || fail 'existing-walk gap row lacks its bounds or source'
# existing_walk_health.py: no scheduler.log gives no value, never 0
python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import existing_walk_health as h; assert h.metrics("/nonexistent/scheduler.log", None, None, None, None) == {h.ID: None}' "$script_dir" || fail 'existing_walk_health with no log wrong'
# 打回报告缺发现块的比例：窗口内 3 次打回记录里 2 次 missing（窗口外那条不算）；窗口内没有记录时为空，不算 0
grep -Eq ' 67 .*UNHEALTHY$' <<<"$(row 'without a findings block')" || fail "findings-block gap wrong: $(row 'findings block')"
# 仲裁调度与触顶默认决定：固定滚动 24h（pr-12/pr-14 的 10-17 事件在窗外，pr-13 的 06:30 在 5h 窗外仍在 24h 内）
grep -Eq ' 3 .*OK$' <<<"$(row 'arbiter dispatches in 24')" || fail "arbiter dispatches in 24h wrong: $(row 'arbiter dispatches in 24')"
grep -Eq ' 1 .*OK$' <<<"$(row 'supervisor-cap-default decisions in 24')" || fail "cap-default count wrong: $(row 'supervisor-cap-default decisions in 24')"
jq -e '.metrics[] | select(.id == "supervisor.arbiter_dispatches_24h")
  | .value == 3 and .status == "OK" and .healthy == 48 and .unhealthy == 120 and .source != ""' \
  "$a/node-health.json" >/dev/null || fail 'arbiter dispatch metric lacks its value, bounds or source'
jq -e '.metrics[] | select(.id == "supervisor.cap_default_24h")
  | .value == 1 and .status == "OK" and .source != ""' \
  "$a/node-health.json" >/dev/null || fail 'cap-default metric lacks its value or source (measured, no bound)'
jq -e '([.metrics[] | select(.id == "supervisor.over_cap_parked")][0]
    | .value == 1 and .short_window == "now" and .source != "")
  and ([.metrics[] | select(.id == "supervisor.oldest_over_cap_park_hours")][0]
    | .value == 4 and .short_window == "now" and .source != "")' \
  "$a/node-health.json" >/dev/null || fail 'over-cap park count or age missing from the current scorecard'
python3 - "$script_dir" <<'CHECK' || fail 'supervisor arbitration metrics wrong at the seam'
import datetime as dt, sys; sys.path.insert(0, sys.argv[1]); import node_health as n
now = n.ts("2026-10-19T12:00:00Z")
units = [
  {"id": "a", "history": [{"stage": "supervisor-arbiter", "at": "2026-10-18T12:00:01Z"}]},
  {"id": "b", "history": [{"stage": "supervisor-arbiter", "at": "2026-10-18T11:59:59Z"},
                          {"stage": "supervisor-arbiter-round", "at": "2026-10-19T10:00:00Z"},
                          {"stage": "supervisor-cap-default", "at": "2026-10-19T10:30:00Z"}]},
  {"id": "c", "history": [{"stage": "supervisor-arbiter", "at": "2026-10-19T11:00:00Z"}]},
  # The guard adds no stage: its route events (recut, park, obsolete) carry the prefix in result.
  {"id": "d", "history": [{"stage": "supervisor-cap-triage-park", "result": "supervisor repeat guard: same reason", "at": "2026-10-19T09:00:00Z"},
                          {"stage": "supervisor-cap-triage-recut", "result": "supervisor repeat guard: same reason", "at": "2026-10-18T11:59:59Z"},
                          {"stage": "supervisor-cap-triage-park", "result": "supervisor cap default: cap", "at": "2026-10-19T09:30:00Z"}]},
]
metrics = n.ledger_metrics(units, now - dt.timedelta(hours=5), now)
assert metrics["supervisor.arbiter_dispatches_24h"] == 2, metrics   # the round marker never counts
assert metrics["supervisor.cap_default_24h"] == 1, metrics
assert metrics["supervisor.repeat_guard_24h"] == 1, metrics   # in the window, prefix only: not the 24 h edge, not a cap-default park
guard = n.CRITERIA["supervisor.repeat_guard_24h"]
assert [n.status_of(v, guard[2], guard[3], guard[4]) for v in (0, 8, 9, 24)] == ["OK", "OK", "WARN", "UNHEALTHY"]
assert n.MEANING["supervisor.repeat_guard_24h"] and n.SOURCE["supervisor.repeat_guard_24h"]
dispatches = n.CRITERIA["supervisor.arbiter_dispatches_24h"]
assert n.status_of(48, dispatches[2], dispatches[3], dispatches[4]) == "OK"
assert n.status_of(120, dispatches[2], dispatches[3], dispatches[4]) == "UNHEALTHY"
cap_default = n.CRITERIA["supervisor.cap_default_24h"]  # measured, no bound: any value stays OK
assert all(n.status_of(v, cap_default[2], cap_default[3], cap_default[4]) == "OK" for v in (0, 1, 9, 999))
# Parked-by-same-failure stop-loss units are a current count: only a parked unit with the exact reason prefix, archived rows included.
parked_units = [
  {"id": "p1", "stage": "parked", "parked_reason": "stop-loss same failure: Pipeline suites", "history": []},
  {"id": "p2", "stage": "parked", "parked_reason": "stop-loss same failure: self-check failed", "history": []},
  {"id": "p3", "stage": "parked", "parked_reason": "main-red", "history": []},
  {"id": "p4", "stage": "repair-pending", "parked_reason": "stop-loss same failure: Pipeline suites", "history": []},
]
assert n.ledger_metrics(parked_units, now - dt.timedelta(hours=5), now)["supervisor.stop_loss_same_failure_parked"] == 2
assert n.ledger_metrics([], now - dt.timedelta(hours=5), now)["supervisor.stop_loss_same_failure_parked"] == 0
cap_units = [
  {"id":"cap-park","stage":"parked","parked_reason":"supervisor-budget","history":[{"stage":"supervisor-budget-park","result":"arbitration budget exhausted for issue-1","at":"2026-10-19T07:00:00Z"}]},
  {"id":"not-parked","stage":"repair-pending","history":[{"stage":"supervisor-cap-default","result":"branch=park: cap","at":"2026-10-19T01:00:00Z"}]},
  {"id":"other-park","stage":"parked","parked_reason":"supervisor-budget","history":[{"stage":"supervisor-budget-park","result":"ticket stop-loss reached","at":"2026-10-19T01:00:00Z"}]},
  {"id":"stale-cap","stage":"parked","parked_reason":"token-hard-park","history":[{"stage":"supervisor-cap-default","result":"branch=park: cap","at":"2026-10-19T01:00:00Z"}]},
]
cap_metrics = n.ledger_metrics(cap_units, now - dt.timedelta(hours=5), now)
assert cap_metrics["supervisor.over_cap_parked"] == 1 and cap_metrics["supervisor.oldest_over_cap_park_hours"] == 5.0, cap_metrics
empty_cap_metrics = n.ledger_metrics([], now - dt.timedelta(hours=5), now)
assert empty_cap_metrics["supervisor.over_cap_parked"] == 0 and empty_cap_metrics["supervisor.oldest_over_cap_park_hours"] == 0.0, empty_cap_metrics
unknown_cap = n.ledger_metrics([{"stage":"parked","parked_reason":"supervisor-cap-founder","history":[{"stage":"supervisor-cap-founder"}]}], now - dt.timedelta(hours=5), now)
assert unknown_cap["supervisor.over_cap_parked"] == 1 and unknown_cap["supervisor.oldest_over_cap_park_hours"] is None, unknown_cap
same_failure = n.CRITERIA["supervisor.stop_loss_same_failure_parked"]
assert all(n.status_of(v, same_failure[2], same_failure[3], same_failure[4]) == "OK" for v in (0, 1, 99))
assert n.MEANING["supervisor.stop_loss_same_failure_parked"] and n.SOURCE["supervisor.stop_loss_same_failure_parked"]
assert "supervisor.stop_loss_same_failure_parked" in open(sys.argv[1] + "/NODE-HEALTH.md").read()
assert n.MEANING["supervisor.over_cap_parked"] and n.SOURCE["supervisor.over_cap_parked"]
assert n.MEANING["supervisor.oldest_over_cap_park_hours"] and n.SOURCE["supervisor.oldest_over_cap_park_hours"]
assert "supervisor.over_cap_parked" in open(sys.argv[1] + "/NODE-HEALTH.md").read()
print("node_health supervisor arbitration metrics: PASS")
CHECK
python3 - "$script_dir" <<'CHECK' || fail 'fresh-signal requeue delivery metric wrong at the seam'
import datetime as dt, sys; sys.path.insert(0, sys.argv[1]); import node_health as n
now = n.ts("2026-11-08T12:00:00Z")
P = "scheduler fresh-signal requeue: "
def rq(at, signal="review-request-changes"): return {"stage": "supervisor-requeue", "result": P + signal, "at": at}
def unit(*events): return {"id": "u", "history": list(events)}
def ev(stage, at): return {"stage": stage, "at": at}
def metric(units): return n.ledger_metrics(units, now - dt.timedelta(hours=5), now)["supervisor.fresh_requeue_delivery_24h"]
delivered = [unit(rq("2026-11-08T01:00:00Z"), ev(s, "2026-11-08T02:00:00Z")) for s in ("review-approve", "ci-ready", "merged")]
failed = [unit(rq("2026-11-08T01:00:00Z"), ev(s, "2026-11-08T02:00:00Z")) for s in ("supervisor-review", "supervisor-budget-park", "closed")]
assert metric(delivered + failed[:2]) is None            # 5 outcomes: not enough to judge
assert metric(delivered + failed) == 50.0, metric(delivered + failed)
# only the last 6 decided count, newest requeue first: an older delivery drops out
older = [unit(rq("2026-11-08T00:00:00Z"), ev("merged", "2026-11-08T00:30:00Z"))]
assert metric(older + delivered[:2] + failed + failed[:1]) == 33.3   # 7 decided, the last 6 count: 2 of 6
# not counted: still waiting, an arbiter requeue (no prefix), a requeue older than 7 days
noise = [unit(rq("2026-11-08T11:00:00Z")), unit({"stage": "supervisor-requeue", "result": "arbiter", "at": "2026-11-08T01:00:00Z"}, ev("supervisor-review", "2026-11-08T02:00:00Z")),
         unit(rq("2026-11-01T11:59:00Z"), ev("merged", "2026-11-01T13:00:00Z"))]
assert metric(delivered + failed + noise) == 50.0
# a second fresh requeue without a delivery ends the first as failed; the second then waits (not counted), or delivers
twice = unit(rq("2026-11-08T01:00:00Z"), rq("2026-11-08T02:00:00Z", "merge-conflict"), ev("review-approve", "2026-11-08T03:00:00Z"))
assert metric(delivered[:2] + failed[:2] + [twice]) == 50.0   # twice adds one failed (the first) and one delivered: 3 of 6
live = [unit(rq(f"2026-11-0{d}T10:00:00Z", "merge-conflict"), ev(s, f"2026-11-0{d}T11:00:00Z")) for d, s in
        ((5, "supervisor-review"), (5, "merged"), (6, "supervisor-escalated"), (6, "closed"), (7, "size-recut"), (7, "supervisor-park"))]
shown = n.ledger_metrics(live, now - dt.timedelta(hours=5), now)["supervisor.fresh_requeue_delivery_24h"]
assert shown == 16.7 and n.status_of(shown, 50, 49.9, True) == "UNHEALTHY", shown   # 1 of 6 closes the gate
assert metric(live[:5]) is None   # 5 decided in 7 days: below 6 the value stays null and stop-loss.sh fails open
crit = n.CRITERIA["supervisor.fresh_requeue_delivery_24h"]
assert [n.status_of(v, crit[2], crit[3], crit[4]) for v in (None, 100, 50.0, 49.9, 0)] == ["NO-DATA", "OK", "OK", "UNHEALTHY", "UNHEALTHY"]
assert n.MEANING["supervisor.fresh_requeue_delivery_24h"] and n.SOURCE["supervisor.fresh_requeue_delivery_24h"]
print("node_health fresh-signal requeue delivery metric: PASS")
CHECK
python3 - "$script_dir" <<'CHECK' || fail 'parked-cancel bound stays healthy 3, bug 6 (2026-11-07 baseline, now in parks)'
import sys; sys.path.insert(0, sys.argv[1]); import node_health as n
parked = n.CRITERIA["ci.cancel_parked_per_day"]
assert parked[2:4] == (3, 6), parked
assert [n.status_of(v, parked[2], parked[3], parked[4]) for v in (0, 3, 5, 6)] == ["OK", "OK", "WARN", "UNHEALTHY"]
CHECK
python3 - "$script_dir" <<'CHECK' || fail 'six cancels of one park plus one cancel of another must read 2 parks, not 7 runs'
import sys, datetime as dt; sys.path.insert(0, sys.argv[1]); import node_health as n
now = dt.datetime(2026, 10, 19, 12, 0, tzinfo=dt.timezone.utc)
at = lambda s: (dt.datetime(2026, 10, 19, 10, 0, tzinfo=dt.timezone.utc) + dt.timedelta(seconds=s)).strftime("%Y-%m-%dT%H:%M:%SZ")
repo = "example-maintainer/example-repo"
rows = [{"when": at(3 * i), "run_id": f"head-a-{i}", "repo": repo, "reason": "parked for the supervisor"} for i in range(6)]
rows.append({"when": at(1800), "run_id": "head-b-0", "repo": repo, "reason": "parked at the hard token line"})
per_day = n.cancel_metrics(rows, now - dt.timedelta(hours=24), now)[0]["ci.cancel_parked_per_day"]
assert per_day == 2.0, per_day
CHECK
quiet="$(python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 0.2 --now 2026-10-19T12:00:00Z)"
grep -Eq 'findings block % +0 +<=5' <<<"$quiet" || fail "no rejection records in the window must show 0, not NO-DATA: $(grep -F 'findings block' <<<"$quiet")"
grep -Eq ' 1 .*WARN$' <<<"$(row 'M1 audited cancelled runs/day: ci deferred')" || fail "M1 did not count one unique audited deferred run: $(row 'ci deferred')"
grep -Eq ' 1 .*OK$' <<<"$(row 'M1 audited cancelled runs/day: repair dispatched')" || fail "M1 did not retain the cause for a duplicate no-reason audit: $(row 'repair dispatched')"
grep -Eq ' 1 .*OK$' <<<"$(row 'M1 audited cancelled runs/day: superseded main run')" || fail "superseded main run not classed as a known cause: $(row 'superseded main run')"
grep -Eq ' 0 .*OK$' <<<"$(row 'M1 audited cancelled runs/day: other or unclassified')" || fail "superseded run leaked into other: $(row 'other or unclassified')"
grep -Eq ' 50 .*UNHEALTHY$' <<<"$(row 'active agent PRs with the agent/ci-gated label')" || fail "M12 did not read the provider label census: $(row 'agent/ci-gated')"
grep -Eq ' 2 .*UNHEALTHY$' <<<"$(row 'unique PR runs cancelled for priority hold in 48 h')" || fail "M13 48-hour priority activity wrong: $(row 'priority hold in 48 h')"
jq -e '.metrics[] | select(.id == "ci.cancel_deferred_per_day") | .value == 1 and .source != "" and .healthy == 0 and .unhealthy == 261' "$a/node-health.json" >/dev/null || fail 'M1 values, bounds or source missing from scorecard JSON'
jq -e '.metrics[] | select(.id == "ci.pr_failed_cancelled_runner_pct") | .value > 20 and .value < 20.02 and .status == "WARN" and .source != "" and .healthy == 20 and .unhealthy == 100' "$a/node-health.json" >/dev/null || fail 'failed and cancelled PR runner share or its bounds missing from scorecard JSON'
grep -Eq '20\.004 .*<=20.*>=100.*WARN$' <<<"$(row 'PR CI runner minutes on failed + cancelled jobs %')" || fail 'PR runner share is missing from the node health table'
# A parked cancel 8 h ago is outside the 5 h window but inside the day: one event reads 1 per day, not 4.8 (5 h scaled) or 0.
jq -e '.metrics[] | select(.id == "ci.cancel_parked_per_day") | .value == 1' "$a/node-health.json" >/dev/null || fail "M1 per-day rows must read a 24 h window: $(jq -c '.metrics[] | select(.id == "ci.cancel_parked_per_day")' "$a/node-health.json")"
jq -e '.metrics[] | select(.id == "ci.gated_pr_pct") | .value == 50 and .source != "" and .healthy == 80 and .unhealthy == 50' "$a/node-health.json" >/dev/null || fail 'M12 values, bounds or provider source missing from scorecard JSON'
jq -e '.metrics[] | select(.id == "ci.priority_hold_runs_48h") | .value == 2 and .source != "" and .healthy == 0 and .unhealthy == 1' "$a/node-health.json" >/dev/null || fail 'M13 values, bounds or source missing from scorecard JSON'
! grep -Fq 'tokens=1649999' <<<"$out" || fail 'run outside the window counted'
python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-19T12:20:00Z --alert >/dev/null
[[ "$(grep -c 'metric=loop.rework_token_pct' "$a/alerts/node-health.md")" == 1 ]] || fail "unhealthy metric alerted more than once per hour: $(cat "$a/alerts/node-health.md")"
# A review with no readable usage is not measured: the rework share reads the measured runs and says how many were measured.
unknown_review="$sup/review-99-20261019T112000Z.worker.log"
printf '{"type":"assistant"}\n' > "$unknown_review"
touch -d '2026-10-19T11:30:00Z' "$unknown_review"
python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-19T12:00:00Z \
  --json "$a/node-health-unknown-review.json" >/dev/null
jq -e '([.metrics[] | select(.id == "loop.rework_token_pct")][0] | .value != null and .status != "NO-DATA")
  and .rework_token_measured[0] + 1 == .rework_token_measured[1]' \
  "$a/node-health-unknown-review.json" >/dev/null || fail "one unmeasured review must not void the rework share: $(jq -c '.rework_token_measured' "$a/node-health-unknown-review.json")"
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'measured review usage did not enter the rework metric denominator'
import json, os, pathlib, re, sys
from datetime import datetime, timezone
sys.path.insert(0, sys.argv[1])
import node_health as n
import worker_cost

root = pathlib.Path(sys.argv[2]) / "review-token-spend"
sup = root / "sup"
projects = root / "claude-projects"
clone = root / "clone"
sup.mkdir(parents=True)
now = n.ts("2026-10-24T12:00:00Z")

def write_worker(name, lines, end):
    path = sup / name
    path.write_text("\n".join(lines) + "\n")
    stamp = datetime.fromisoformat(end.replace("Z", "+00:00")).timestamp()
    os.utime(path, (stamp, stamp))

write_worker("impl-1-20261024T100000Z.worker.log", ["codex", "tokens used", "100"], "2026-10-24T10:30:00Z")
write_worker("impl-1-fix-20261024T100500Z.worker.log", ["codex", "tokens used", "20"], "2026-10-24T10:15:00Z")
write_worker("review-1-20261024T101000Z.worker.log", ['{"type":"assistant"}'], "2026-10-24T10:20:00Z")
write_worker("review-1-r-20261024T102000Z.worker.log", ['{"type":"assistant"}'], "2026-10-24T10:30:00Z")

def claude_event(message_id, plain, cache_read, cache_creation, output, at):
    return json.dumps({"type": "assistant", "timestamp": at, "sessionId": message_id,
        "message": {"id": message_id, "model": "claude-sonnet-5-5", "role": "assistant", "usage": {
            "input_tokens": plain, "cache_read_input_tokens": cache_read,
            "cache_creation_input_tokens": cache_creation, "output_tokens": output}}})

project_name = re.sub(r"[^A-Za-z0-9]", "-", str(clone) + "/wt-1")
project_dir = projects / project_name
project_dir.mkdir(parents=True)
(project_dir / "review.jsonl").write_text("\n".join([
    claude_event("review", 10, 20, 30, 40, "2026-10-24T10:12:00.000Z"),
    claude_event("rereview", 10, 5, 0, 5, "2026-10-24T10:22:00.000Z"),
]) + "\n")

rows = worker_cost.run_rows(str(sup))
worker_cost.attach_provider_usage(rows, [], str(projects), str(clone))
runs = n.worker_runs(rows, now-n.timedelta(hours=5), now)
assert {r["node"]: r["tokens"] for r in runs} == {
    "implement": 100, "repair": 20, "review": 80, "rereview": 15
}, runs
assert n.rework_token_pct(runs) == 100 * 35 / 215
print("node_health measured review usage in denominator: PASS")
CHECK
# 发布节点：有当前批次在等时算距批次开始的小时数；热修阻断与孤儿 PR 计数
echo '{"status":"held","released_at":"2026-10-19T02:00:00Z","started_at":"2026-10-19T02:00:00Z"}' > "$a/release-train.json"
echo '{"blockers":[3572,3588]}' > "$a/release-blockers.json"; echo 'agent=12 foreign=3' > "$a/orphan-prs.count"
out="$(python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-19T12:00:00Z)"
grep -Eq ' 10 .*WARN$' <<<"$(row 'hours current release batch has waited')" || fail "release wait age wrong: $(row 'hours current release batch has waited')"
grep -Eq ' 2 .*UNHEALTHY$' <<<"$(row 'hot patches whose PR')" || fail "hot-patch blockers wrong: $(row 'hot patches')"
grep -Eq ' 12 .*UNHEALTHY$' <<<"$(row 'agent PRs outside the ledger')" || fail "orphan PRs wrong: $(row 'outside the ledger')"
# The current batch start, not an older accepted batch, is the wait clock.
echo '{"status":"delegated","started_at":"2026-10-28T17:05:00Z"}' > "$a/release-train.json"
printf '[2026-10-23T02:12:00Z] release-closer: deployed=%040d closed=[101] awaiting-release=[]\n' 0 > "$a/alerts/events.md"
out="$(python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-28T20:12:00Z --json "$a/node-health.json")"
grep -Eq ' 3 .*OK$' <<<"$(row 'hours current release batch has waited')" || fail "old batch acceptance inflated the current wait: $(row 'hours current release batch has waited')"
jq -e '((([.metrics[] | select(.id=="release.hours_waiting")][0].value * 60) | round) == 187)' "$a/node-health.json" >/dev/null \
  || fail 'release wait metric did not use the active batch start'
# Missing start evidence is unknown; never fall back to a historical acceptance.
echo '{"status":"delegated"}' > "$a/release-train.json"
python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-28T20:12:00Z --json "$a/node-health.json" >/dev/null
jq -e '[.metrics[] | select(.id=="release.hours_waiting")][0].value == null' "$a/node-health.json" >/dev/null \
  || fail 'missing active batch start reused historical release acceptance'
# release.batch_minutes: start to verdict of the latest batch; a running batch reads its age; a batch that ended with no
# verdict is not counted; the verdict belongs to the latest start at or before it. release.batch_failed_no_verdict scores
# the failed no-verdict runs that started after the latest verdict (fixed history drops out); the 14-day count is info only.
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'release batch duration wrong'
import os, sys, tempfile; sys.path.insert(0, sys.argv[1]); import release_batch as RB
from datetime import datetime
at = lambda s: datetime.fromisoformat(s)
now = at("2026-11-09T04:00:00+00:00")
start = lambda s: (at(s), "start")
done = lambda s, k: (at(s), k)
# finished batch 23:56Z -> verdict 03:40:44Z is 224.6 min; nothing running
assert round(RB.batch_minutes([at("2026-11-08T23:56:06+00:00")], [at("2026-11-09T03:40:44+00:00")], now, False), 1) == 224.6
# finished batch plus a running one: the running batch reads its age (120 min), not a duration
assert RB.batch_minutes([at("2026-11-08T15:00:00+00:00"), at("2026-11-08T23:00:00+00:00")],
                        [at("2026-11-08T16:10:00+00:00")], at("2026-11-09T01:00:00+00:00"), True) == 120.0
# batches 10:00, 14:00, 18:00 with one verdict at 11:00: that verdict belongs to 10:00; the others ended with no release
assert RB.batch_minutes([at("2026-11-08T10:00:00+00:00"), at("2026-11-08T14:00:00+00:00"), at("2026-11-08T18:00:00+00:00")],
                        [at("2026-11-08T11:00:00+00:00")], now, False) == 60.0
# no verdict and not running: nothing to score
assert RB.batch_minutes([at("2026-11-08T23:56:06+00:00")], [], now, False) is None
# several failed no-verdict runs (10-27..10-29), then a good batch with a verdict on 11-08 12:00: scored 0, 14-day info 3
old_fails = [start("2026-10-27T10:00:00+00:00"), done("2026-10-27T10:05:00+00:00", "failed"),
             start("2026-10-28T10:00:00+00:00"), done("2026-10-28T10:05:00+00:00", "failed"),
             start("2026-10-29T10:00:00+00:00"), done("2026-10-29T10:05:00+00:00", "failed")]
good = [start("2026-11-08T06:00:00+00:00"), done("2026-11-08T06:30:00+00:00", "ok")]
verdict = [at("2026-11-08T12:00:00+00:00")]
assert RB.failed_no_verdict(old_fails + good, verdict, now - __import__("datetime").timedelta(days=14)) == (0, 3)
# a failed no-verdict run after the last verdict reads 1 (and the 14-day count is 4)
crash = [start("2026-11-08T20:00:00+00:00"), done("2026-11-08T20:03:00+00:00", "failed")]
assert RB.failed_no_verdict(old_fails + good + crash, verdict, now - __import__("datetime").timedelta(days=14)) == (1, 4)
# no verdict in the window: the whole window counts
assert RB.failed_no_verdict(old_fails, [at("2026-09-01T00:00:00+00:00")], now - __import__("datetime").timedelta(days=14)) == (3, 3)
# one no-verdict run that failed and one that deactivated successfully, no verdict at all: 1
pair = [start("2026-11-08T10:00:00+00:00"), done("2026-11-08T10:30:00+00:00", "failed"),
        start("2026-11-08T14:00:00+00:00"), done("2026-11-08T14:20:00+00:00", "ok")]
assert RB.failed_no_verdict(pair, [], None) == (1, 1)
# collect: events.md verdict and injected runs; the info field keeps the 14-day count
R = tempfile.mkdtemp(); os.makedirs(os.path.join(R, "alerts"))
open(os.path.join(R, "alerts", "events.md"), "w").write("[2026-11-08T12:00:00Z] release-retained: deployed=%040d tracker=#5955 held=[1]\n" % 0)
m = {}; RB.collect(m, R, now, runs=[start("2026-11-08T06:00:00+00:00")], active=False)
assert m[RB.FAILED] == 0 and m[RB.FAILED_14D] == 0, m
m = {}; RB.collect(m, R, now, runs=old_fails + good, active=False)
assert m[RB.FAILED] == 0 and m[RB.FAILED_14D] == 3, m
m = {}; RB.collect(m, R, now, runs=old_fails + good + crash, active=False)
assert m[RB.FAILED] == 1 and m[RB.FAILED_14D] == 4, m
m = {}; RB.collect(m, tempfile.mkdtemp(), now, runs=[], active=False)
assert m[RB.METRIC] is None and m[RB.FAILED] is None, "missing events.md is no data, never 0"
assert RB.CRITERIA[RB.FAILED][2:4] == (0, 1) and RB.FAILED_14D not in RB.CRITERIA
CHECK
# 持续 3 小时 UNHEALTHY 才开 issue；同一指标 6 小时内不重复；恢复后清掉记录
mkdir -p "$test_env_root/bin"; : > "$test_env_root/gh.calls"
legacy_bot_comment_marker='<!-- v''ecta-agent-comment -->'
cat > "$test_env_root/roadmap-tree.json" <<'JSON'
{"roots":[{"number":900,"title":"the product Roadmap","state":"OPEN","labels":["roadmap"],"children":[{"number":3279,"title":"开发流水线与运行稳定","state":"OPEN","milestone":"开发流水线与运行稳定","labels":["roadmap-theme"],"children":[{"number":3309,"title":"自动派发与规则校验持续可靠","state":"OPEN","labels":["roadmap-epic"],"children":[]}]}]}]}
JSON
export MAC_AUTOPILOT_ROOT="$repo_root" ZF_REPO_DIR="$repo_root" ZF_REPO=example-maintainer/example-repo
export ZF_ROADMAP_TREE_CACHE_FILE="$test_env_root/roadmap-tree.json"
cat > "$test_env_root/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$GH_CALLS"
case "${1:-}:${2:-}:${3:-}" in
  issue:list:*) echo "${FAKE_ISSUE_LIST:-[]}" ;;
  api:repos/*/pulls\?state=open*) jq -c "${@: -1}" "$NODE_HEALTH_PRS" ;;
  issue:create:*)
    body_next=0
    for arg in "$@"; do
      if (( body_next )); then cp "$arg" "$ISSUE_CREATE_BODY"; break; fi
      [[ "$arg" == --body-file ]] && body_next=1
    done
    echo "https://github.com/example-maintainer/example-repo/issues/${FAKE_NEXT_ISSUE:?}" ;;
  issue:view:*) jq -cn --argjson number "$3" --arg title "$FAKE_ISSUE_TITLE" \
    --arg body "$FAKE_ISSUE_BODY" '{number:$number,title:$title,body:$body,state:"OPEN",labels:[{name:"pipeline-system"},{name:"priority:top"},{name:"needs-triage"}]}' ;;
  issue:edit:*) echo '{}' ;;
  api:repos/*/issues/*/sub_issues:*) echo '{}' ;;
  api:repos/*/issues/*:*) echo 99001 ;;
  *) echo "unexpected fake gh call: $*" >&2; exit 43 ;;
esac
GH
chmod +x "$test_env_root/bin/gh"
export GH_CALLS="$test_env_root/gh.calls" FAKE_NEXT_ISSUE=99000 ISSUE_CREATE_BODY="$test_env_root/issue-create-body.md"
export FAKE_ISSUE_TITLE='pipeline health: release.hotpatch_blockers unhealthy'
export FAKE_ISSUE_BODY='Node health metric stayed unhealthy.'
cat > "$audit" <<'JSON'
{"when":"2026-10-19T10:00:00Z","run_id":"deferred-1","repo":"example-maintainer/example-repo","reason":"ci deferred"}
JSON
cat > "$prs" <<'JSON'
[{"number":111,"head":{"ref":"agent/issue-111"},"labels":[{"name":"agent/ci-gated"}]},
 {"number":112,"head":{"ref":"agent/issue-112"},"labels":[{"name":"agent/ci-gated"}]}]
JSON
nh() { PATH="$test_env_root/bin:$PATH" python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now "$1" --file-issues >/dev/null; }
rm -f "$a/node-health-state.json"; nh 2026-10-19T12:00:00Z
! grep -q 'issue create' "$test_env_root/gh.calls" || fail 'issue filed before the metric was unhealthy for 3 hours'
nh 2026-10-19T15:10:00Z
[[ "$(grep -c 'issue create --repo example-maintainer/example-repo --title pipeline health: release.hotpatch_blockers unhealthy' "$test_env_root/gh.calls")" == 1 ]] || fail "persistent unhealthy metric not filed once through roadmap helper: $(cat "$test_env_root/gh.calls")"
grep -q -- '--label pipeline-system --label priority:top' "$test_env_root/gh.calls" || fail 'filed issue lacks pipeline-system/priority:top'
# #4487：健康 issue 的正文必须把修复者引向行为根因，改口径/阈值要先证明指标错了
grep -qF 'Fix the behaviour, not the metric (#4487)' "$ISSUE_CREATE_BODY" || fail "health issue body lacks the behaviour-first rule: $(cat "$ISSUE_CREATE_BODY")"
grep -qF 'If a root-cause ticket already covers it, link this issue there and close it here' "$ISSUE_CREATE_BODY" || fail "health issue body lacks the root-cause ticket routing rule"
grep -qF "metric's definition or bounds is a fix only when the metric itself is proven wrong, with that evidence in the PR" "$ISSUE_CREATE_BODY" || fail "health issue body lacks the metric-change evidence rule"
grep -qF '<!-- zf-agent-comment -->' "$ISSUE_CREATE_BODY" || fail 'health issue lacks the neutral bot-comment marker'
! grep -qF "$legacy_bot_comment_marker" "$ISSUE_CREATE_BODY" || fail 'health issue retains the legacy bot-comment marker'
grep -qF 'api repos/example-maintainer/example-repo/issues/3309/sub_issues' "$test_env_root/gh.calls" || fail 'pipeline-health issue was not placed under the pipeline-system epic'
nh 2026-10-19T17:00:00Z
[[ "$(grep -c 'issue create.*release.hotpatch_blockers' "$test_env_root/gh.calls"):$(grep -c 'issue comment' "$test_env_root/gh.calls")" == 1:0 ]] || fail 'metric re-filed inside 6 hours'
echo '{"blockers":[]}' > "$a/release-blockers.json"; nh 2026-10-19T17:10:00Z
! jq -e 'has("release.hotpatch_blockers")' "$a/node-health-state.json" >/dev/null || fail 'recovered metric still tracked'
# #4487：健康 issue 归因关闭后，同一 unhealthy 时段不再重开；恢复后再次恶化（新时段）才重新开票
unset FAKE_ISSUE_LIST
echo '{"blockers":[3572,3588]}' > "$a/release-blockers.json"
nh 2026-10-19T18:00:00Z   # new episode starts; under 3h -> nothing filed
[[ "$(grep -c 'issue create.*release.hotpatch_blockers' "$test_env_root/gh.calls")" == 1 ]] || fail 'filed before the new episode was 3 hours old'
export FAKE_ISSUE_LIST='[{"number":99000,"title":"pipeline health: release.hotpatch_blockers unhealthy","state":"CLOSED","closedAt":"2026-10-19T15:30:00Z"}]'
nh 2026-10-19T21:10:00Z   # closed during the previous episode (15:30 < since 18:00) -> new issue for the new episode
[[ "$(grep -c 'issue create.*release.hotpatch_blockers' "$test_env_root/gh.calls")" == 2 ]] || fail "fresh unhealthy episode after recovery did not file: $(cat "$test_env_root/gh.calls")"
export FAKE_ISSUE_LIST='[{"number":99001,"title":"pipeline health: release.hotpatch_blockers unhealthy","state":"CLOSED","closedAt":"2026-10-19T21:30:00Z"}]'
nh 2026-10-20T03:40:00Z   # refile window open again, but the issue was closed inside this episode (triaged) -> no re-file
[[ "$(grep -c 'issue create.*release.hotpatch_blockers' "$test_env_root/gh.calls")" == 2 ]] || fail "closed (triaged) health issue was re-filed in the same unhealthy episode"
# 每个数字都有标准：指标、含义、NODE-HEALTH.md 一一对应（看板与体检读同一份）
python3 - "$script_dir" "$health_doc" <<'CHECK' || fail 'metric standards out of alignment'
import sys; sys.path.insert(0, sys.argv[1]); import node_health as n
doc = open(sys.argv[2]).read()
gaps = [m for m in n.CRITERIA if m not in n.MEANING or f"`{m}`" not in doc] + [m for m in n.MEANING if m not in n.CRITERIA]
gaps += [k for k in n.UNIT_STANDARDS if f"`unit.{k}`" not in doc]
gaps += [f"source:{m}" for m in n.CRITERIA if not n.SOURCE.get(m)] + [f"source:{m}" for m in n.SOURCE if m not in n.CRITERIA]
gaps += [k for k in list(n.TIME_SINKS) + list(n.CI_STANDARDS) if f"`{k}`" not in doc]
sys.exit(print("missing:", gaps) or 1 if gaps else 0)
CHECK
mkdir -p "$test_env_root/laneless-runtime/state"
PYTHONPATH="$script_dir" python3 - "$test_env_root/laneless-runtime" "$script_dir" <<'CHECK_LANELESS' || fail 'laneless intake health metric failed'
import contextlib, io, json, os, sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
sys.path.insert(0, sys.argv[2])
import intake_laneless_health as laneless
import node_health
runtime = sys.argv[1]
now = datetime(2026, 10, 19, 12, 0, tzinfo=timezone.utc)
metric = "intake.laneless_open_issues"
criteria = laneless.CRITERIA[metric]
assert node_health.CRITERIA[metric] == criteria
assert node_health.MEANING.get(metric) and node_health.SOURCE.get(metric)
ready = {"number": 10, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": [{"name": "ready-for-agent"}]}
recent = {"number": 11, "state": "open", "created_at": "2026-10-19T11:30:00Z", "labels": []}
pull = {"number": 12, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": [], "pull_request": {}}
finish_first = {"number": 13, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": [{"name": "finish-first"}]}
tracker_open = {"number": 14, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": [{"name": "tracker"}]}
open_child = {"number": 15, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": [{"name": "ready-for-agent"}]}
tracker_closed = {"number": 16, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": [{"name": "tracker"}]}
unlabelled = {"number": 20, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": []}
theme = {"number": 19, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": [{"name": "roadmap-theme"}]}
epic_tracker = {"number": 21, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": [{"name": "roadmap-epic"}, {"name": "tracker"}]}
Path(runtime, "state", "14.json").write_text(json.dumps({"state": "tracker", "recut_children": [15]}))
Path(runtime, "state", "16.json").write_text(json.dumps({"state": "tracker", "recut_children": [17, 18]}))
Path(runtime, "state", "21.json").write_text(json.dumps({"state": "tracker"}))
responses = [
    [[ready, recent, pull, finish_first]],
    [[tracker_open, open_child]],
    [[tracker_open, tracker_closed, open_child]],
    [[epic_tracker]],
    [[ready], [unlabelled]],
    [[theme]],
    None,
]
calls = []
native_calls = []
def fake_gh(command, timeout):
    if "sub_issues" in command[-1]:
        native_calls.append(command)
        return []
    calls.append((command, timeout))
    return responses.pop(0)
os.environ["DEP_CHECK_SECONDS"] = "600"
count = laneless.open_laneless_count(runtime, "test/repo", now, fake_gh, runtime)
assert count == 0 and node_health.status_of(count, *criteria[2:]) == "OK", "finish-first is a lane label"
assert laneless.open_laneless_count(runtime, "test/repo", now + timedelta(minutes=5), fake_gh, runtime) == 0
assert len(calls) == 1, "cached count made another request before DEP_CHECK_SECONDS"
count = laneless.open_laneless_count(runtime, "test/repo", now + timedelta(minutes=10), fake_gh, runtime)
assert count == 0, "a tracker with an open recut child must be excluded"
count = laneless.open_laneless_count(runtime, "test/repo", now + timedelta(minutes=20), fake_gh, runtime)
assert count == 1, "only the tracker whose recut children are closed should count beside a tracker with an open child"
count = laneless.open_laneless_count(runtime, "test/repo", now + timedelta(minutes=30), fake_gh, runtime)
assert count == 0, "a roadmap epic stays a container when it also has tracker but no recut_children"
count = laneless.open_laneless_count(runtime, "test/repo", now + timedelta(minutes=40), fake_gh, runtime)
assert count == 1 and node_health.status_of(count, *criteria[2:]) == "UNHEALTHY"
assert len(calls) == 5, "an older unlabeled issue on a later page was missed"
count = laneless.open_laneless_count(runtime, "test/repo", now + timedelta(minutes=50), fake_gh, runtime)
assert count == 0, "a roadmap-theme container must be excluded"
count = laneless.open_laneless_count(runtime, "test/repo", now + timedelta(minutes=60), fake_gh, runtime)
assert count is None and node_health.status_of(count, *criteria[2:]) == "NO-DATA"
assert laneless.open_laneless_count(runtime, "test/repo", now + timedelta(minutes=61), fake_gh, runtime) is None
assert len(calls) == 7, "failed reads must be NO-DATA and stay cached for the dependency interval"
command = calls[0][0]
assert command[0] == "api" and "--paginate" in command and "--slurp" in command
assert command[-1] == "repos/test/repo/issues?state=open&per_page=100" and "graphql" not in command
assert f"`{metric}`" in open(os.path.join(sys.argv[2], "NODE-HEALTH.md")).read()
dashboard = open(os.path.join(sys.argv[2], "dashboard.html")).read()
assert '"intake.laneless_open_issues":["超时未分流工单","个"]' in dashboard
assert '"intake.priority_route_missing"' in dashboard and "Issues without priority" in dashboard
# Real shape: a tracker with no recut_children key but GitHub native sub-issues is laneless only when none is open.
native_runtime = Path(runtime, "native-runtime")
Path(native_runtime, "state").mkdir(parents=True)
for number in (40, 41, 43):
    Path(native_runtime, "state", f"{number}.json").write_text(json.dumps({"state": "tracker", "tracker_parent": True, "native_subissue_parent": True}))
native_issues = [{"number": number, "state": "open", "created_at": "2026-10-19T10:00:00Z", "labels": [{"name": "tracker"}]} for number in (40, 41, 43)]
native_subs = {40: [{"number": 4281, "state": "open", "closed_at": None, "labels": []}],
               41: [{"number": 4282, "state": "closed", "closed_at": "2026-10-20T10:00:00Z", "labels": []}]}
native_cache_calls = []
def native_gh(command, timeout):
    if command[-1].endswith("/sub_issues?per_page=100"):
        number = int(command[-1].split("/")[4])
        return None if number == 43 else [native_subs[number]]
    return [native_issues]
def cached_native_subs(repo, issue_number):
    native_cache_calls.append((repo, issue_number))
    return None if issue_number == 43 else native_subs[issue_number]
native_err = io.StringIO()
with contextlib.redirect_stderr(native_err):
    native_count = laneless.open_laneless_count(str(native_runtime), "test/repo", now, native_gh, str(native_runtime), cached_native_subs)
assert native_count == 1, "only the tracker with no open native sub-issue is laneless"
assert "#43" in native_err.getvalue(), "an unreadable sub-issue read must be logged"
assert native_cache_calls == [("test/repo", 40), ("test/repo", 41), ("test/repo", 43)], native_cache_calls
priority_now = datetime(2026, 11, 13, 12, 0, tzinfo=timezone.utc)
priority_config = {"intake_priority": {"live_at": "2026-11-12T00:00:00Z", "labels": {"priority": "p:", "route": "r:"}}}
before_hook = {"number": 30, "state": "open", "created_at": "2026-11-11T23:59:59Z", "labels": []}
missing_priority = {"number": 31, "state": "open", "created_at": "2026-11-12T00:01:00Z", "labels": [{"name": "r:roadmap"}]}
missing_route = {"number": 32, "state": "open", "created_at": "2026-11-12T00:02:00Z", "labels": [{"name": "p:high"}]}
complete = {"number": 33, "state": "open", "created_at": "2026-11-12T00:03:00Z", "labels": [{"name": "p:normal"}, {"name": "r:roadmap"}]}
def dashboard_row(name, issues, row_config=priority_config):
    row_runtime = Path(runtime, name)
    row_runtime.mkdir(parents=True)
    if row_config is not None:
        Path(row_runtime, "config.json").write_text(json.dumps(row_config))
    calls, front, values, standards = [], {"errors": {}}, {}, {}
    def run(argv, timeout, **kwargs):
        calls.append((argv, timeout))
        return json.dumps([issues])
    def gh_json(command, timeout):
        return json.loads(run(["gh", *command], timeout, cwd="/"))
    def standard(key, desc, healthy, unhealthy, higher, unit, meaning, source):
        standards[key] = (healthy, unhealthy, higher)
    laneless_count = laneless.open_laneless_count(str(row_runtime), "test/repo", priority_now, gh_json, str(row_runtime))
    laneless.add_front_priority_data(front, priority_now.timestamp(), str(row_runtime), "test/repo", run, "/", str(row_runtime), standard, values)
    return front, values, standards, calls, laneless_count
red_front, red_values, row_standards, row_calls, red_laneless = dashboard_row("priority-red", [before_hook, missing_priority, missing_route, complete])
row_id = laneless.PRIORITY_ROUTE_ID
assert red_front["priority_route"]["active"] == {"priority": 1, "route": 1}
assert red_front["priority_route"]["backlog"] == {"priority": 1, "route": 1}
assert red_laneless == 4
assert node_health.status_of(red_values[row_id], *row_standards[row_id]) == "UNHEALTHY", "post-hook label gaps must be red"
assert len(row_calls) == 1 and "--paginate" in row_calls[0][0] and "per_page=100" in row_calls[0][0][-1], "priority and route counts must share one paginated issue read"
green_front, green_values, green_standards, green_calls, green_laneless = dashboard_row("priority-green", [before_hook, complete])
assert green_front["priority_route"]["active"] == {"priority": 0, "route": 0}
assert green_front["priority_route"]["backlog"] == {"priority": 1, "route": 1}
assert green_laneless == 2
assert node_health.status_of(green_values[row_id], *green_standards[row_id]) == "OK", "backlog gaps must not turn the row red"
assert len(green_calls) == 1
default_good = {"number": 40, "state": "open", "created_at": "2026-11-12T00:01:00Z", "labels": [{"name": "priority:high"}, {"name": "route:roadmap"}]}
default_missing_route = {"number": 41, "state": "open", "created_at": "2026-11-12T00:02:00Z", "labels": [{"name": "priority:normal"}]}
default_front, default_values, default_standards, default_calls, _ = dashboard_row("priority-default", [default_good, default_missing_route], None)
assert default_front["priority_route"]["active"] == {"priority": 0, "route": 0}
assert default_front["priority_route"]["backlog"] == {"priority": 0, "route": 1}
assert node_health.status_of(default_values[row_id], *default_standards[row_id]) == "OK", "without live_at every issue is backlog and the row must not be red"
assert len(default_calls) == 1
today_missing = {"number": 42, "state": "open", "created_at": "2026-11-13T09:00:00Z", "labels": []}
today_front, today_values, today_standards, _, _ = dashboard_row("priority-no-live-at-today", [today_missing], None)
assert today_front["priority_route"]["active"] == {"priority": 0, "route": 0}
assert today_front["priority_route"]["backlog"] == {"priority": 1, "route": 1}
assert node_health.status_of(today_values[row_id], *today_standards[row_id]) == "OK", "an issue created today without live_at must not turn the row red"
CHECK_LANELESS
# 工作单标准：在途单超过 bug 线计入 workorders.over_standard；已合并的不算；--json 给看板
# 29 M 有缓存拆分（无缓存读）的 review 轮：未缓存 token 计入工单；只有页脚的轮不计 token
rjs="$sup/review-15-20261019T113000Z.worker.log"
printf '{"type":"pipeline.execution","mode":"fresh"}\n{"type":"thread.started","thread_id":"aaaaaaaa-0000-0000-0000-000000000001"}\n{"type":"turn.completed","usage":{"input_tokens":29000000,"cached_input_tokens":0,"output_tokens":0}}\n' > "$rjs"
touch -d "$(date -u -d "2026-10-19T11:30:00Z + 20 minutes" +%Y-%m-%dT%H:%M:%SZ)" "$rjs"; echo report > "$sup/review-15-20261019T113000Z.md"
jq '.units += [{"id":"pr-15","pr":15,"stage":"review-pending","history":[{"stage":"review-request-changes","at":"2026-10-19T11:50:00Z"}]},
               {"id":"pr-16","pr":16,"stage":"merged","history":[{"stage":"pr-opened","at":"2026-09-01T00:00:00Z"},{"stage":"merged","at":"2026-09-02T00:00:00Z"}]}]' "$a/units.json" > "$a/u.tmp" && mv "$a/u.tmp" "$a/units.json"
# 时间都花在哪：返工触发→派出（排队）、返工干活、交付→复检派出、复检干活、批准→CI 判红，取自台账事件 + dispatch 行
# The first line has the live shape (claim, issue, reason), the second the older one; both must count.
printf '[2026-10-19T10:40:00Z] dispatch claim=owned issue=11 mode=fresh reason=initial pid=1 type=repair unit=pr-11\n[2026-10-19T11:00:00Z] dispatch mode=resume pid=2 type=rereview unit=pr-11\n' >> "$a/scheduler.log"
echo '{"lines":{"15":900,"16":2000},"nontest_added":{"15":900,"16":2000}}' > "$a/pr-sizes.json"
out="$(python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-19T12:00:00Z --json "$a/node-health.json")"
[[ "$(jq -c '[.time_sinks[] | [.id, (.value | if . == null then null else round end)]]' "$a/node-health.json")" == '[["repair_queue",4],["repair_work",12],["rereview_queue",8],["rereview_work",4],["approve_to_ci_red",10],["approve_to_merge",null]]' ]] \
  || fail "time sinks wrong: $(jq -c '[.time_sinks[] | [.id, .value]]' "$a/node-health.json")"
# 本机测试库：可达 = 1 OK，不可达或未配置 = 0 UNHEALTHY（重装后静默丢失过 4 天）
port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
db_row() { PGTEST_URL="$1" python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-19T12:00:00Z | grep -F 'PGTEST_URL'; }
grep -Eq ' 0 .*UNHEALTHY$' <<<"$(db_row "postgresql://example@127.0.0.1:$port/postgres")" || fail "closed test DB port not unhealthy: $(db_row "postgresql://example@127.0.0.1:$port/postgres")"
grep -Eq ' 0 .*UNHEALTHY$' <<<"$(db_row '')" || fail 'missing PGTEST_URL not unhealthy'
# 监听端口由同一进程持有，体检在它活着时运行：无需轮询等待就绪
up="$(python3 -c 'import os,socket,subprocess,sys; s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen()
env=dict(os.environ, PGTEST_URL="postgresql://example@127.0.0.1:%d/postgres" % s.getsockname()[1])
sys.exit(subprocess.run(sys.argv[1:], env=env).returncode)' python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-19T12:00:00Z | grep -F 'PGTEST_URL')"
grep -Eq ' 1 .*OK$' <<<"$up" || fail "reachable test DB not OK: $up"
# 主机依赖：host-prereqs.json 每项探测，不响应的计数并列出名字（10-17 重装静默丢了 3 项）
cat > "$a/prereqs.json" <<JSON
{"prereqs": [{"name": "dead tcp", "tcp": "127.0.0.1:$port"}, {"name": "dead http", "http": "http://127.0.0.1:$port/json/version"}]}
JSON
host="$(HOST_PREREQS_FILE="$a/prereqs.json" python3 "$script_dir/health-live-fixture.py" node_health --runtime "$a" --audit "$audit" --hours 5 --now 2026-10-19T12:00:00Z)"
grep -Eq 'host services .* 2 .*UNHEALTHY$' <<<"$host" || fail "missing host services not unhealthy: $(grep -F 'host services' <<<"$host")"
grep -qF 'host missing: dead tcp; dead http' <<<"$host" || fail 'missing host service names not printed'
# GitHub 网络失败每小时数：只数最终失败行（重试行不算）；没有 journal 时为空，不算 0
cat > "$a/journalctl" <<'STUB'
#!/usr/bin/env bash
for i in 1 2 3 4; do echo 'worktree-lifecycle: origin fetch timed out (exit 124); retrying once'; echo 'worktree-lifecycle: origin fetch failed after 2 attempt(s) (exit 124)'; done
echo 'git fetch: timed out after 60s: git -C /x fetch origin main -- treated as an environment fault, not a verdict'
echo 'Post "https://api.github.com/graphql": net/http: TLS handshake timeout'
echo 'unrelated: Post "https://example.com/x": net/http: TLS handshake timeout'
printf '\377\n'
STUB
chmod +x "$a/journalctl"
python3 - "$script_dir" "$a" <<'CHECK' || fail 'GitHub network failures per hour miscounted'
import os, sys, datetime as dt; sys.path.insert(0, sys.argv[1]); import node_health as n
now = dt.datetime(2026, 10, 22, 15, tzinfo=dt.timezone.utc); since = now - dt.timedelta(hours=2)
os.environ["NODE_HEALTH_JOURNALCTL"] = sys.argv[2] + "/journalctl"
got = n.github_net_failures_per_hour(since, now)
os.environ["NODE_HEALTH_JOURNALCTL"] = sys.argv[2] + "/no-such-journalctl"
missing = n.github_net_failures_per_hour(since, now)
sys.exit(0 if (got, missing) == (3.0, None) else print(got, missing) or 1)
CHECK
# live 引擎跟随落后：.lag-since 存在按小时计，没有记 0
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'engine follow lag wrong'
import os, sys, datetime as dt; sys.path.insert(0, sys.argv[1]); import node_health as n
now = dt.datetime(2026, 10, 30, 16, tzinfo=dt.timezone.utc); h = os.path.join(sys.argv[2], "lag-home")
os.makedirs(os.path.join(h, "engine-versions"), exist_ok=True); zero = n.engine_follow_lag_hours(h, now)
open(os.path.join(h, "engine-versions", ".lag-since"), "w").write(str(int(now.timestamp()) - 5400))
got = (zero, n.engine_follow_lag_hours(h, now), n.CRITERIA["engine.follow_lag_hours"][2:4])
sys.exit(0 if got == (0.0, 1.5, (0.5, 2)) else print(got) or 1)
CHECK
# ~/wt 下超过 2 小时的工作目录：按 .git 链接文件的建立时间数；没有 .git 的目录不算；没有 ~/wt（Mac）为空
wt="$test_env_root/wt"; mkdir -p "$wt/old-a" "$wt/old-b" "$wt/fresh" "$wt/node-auto-owner"
for d in old-a old-b fresh; do echo "gitdir: /x/$d" > "$wt/$d/.git"; done
touch -d 2026-10-22T12:00:00Z "$wt/old-a/.git" "$wt/old-b/.git"; touch -d 2026-10-22T14:30:00Z "$wt/fresh/.git"
python3 - "$script_dir" "$wt" <<'CHECK' || fail 'stale worktree count wrong'
import sys, datetime as dt; sys.path.insert(0, sys.argv[1]); import node_health as n
now = dt.datetime(2026, 10, 22, 15, tzinfo=dt.timezone.utc)
got = (n.stale_worktrees(now, sys.argv[2]), n.stale_worktrees(now, sys.argv[2] + "/missing"), n.CRITERIA["host.stale_worktrees"][2:4])
sys.exit(0 if got == (2, None, (10, 40)) else print(got) or 1)
CHECK
# intake 的 terminal 跳过藏起来的票：单元全部结束且 episode 已消费才算；episode 未消费的还在走交接
closed_dir="$a/closed-open"; mkdir -p "$closed_dir/state"
printf '%s\n' '{"rows":"501\tpr\tt\t[]\tx\n502\tpr\tt\t[]\tx\n503\tpr\tt\t[]\tx\n504\tpr\tt\t[]\tx\n505\tpr\tt\t[]\tx"}' > "$closed_dir/intake-candidates.json"
printf '%s\n' '{"state":"ready-for-agent","scheduler_handoff":{"episode":"e"}}' > "$closed_dir/state/502.json"
printf '%s\n' '{"state":"awaiting-release"}' > "$closed_dir/state/505.json" # merged after the census: not hidden
python3 - "$script_dir" "$closed_dir" <<'CHECK' || fail 'closed units under open issues count wrong'
import sys; sys.path.insert(0, sys.argv[1]); import ledger_history as n
d = sys.argv[2]
units = [{"issue": 501, "stage": "closed"}, {"issue": 502, "stage": "closed", "hold_handoff_episode": "old"},
         {"issue": 503, "stage": "closed"}, {"issue": 503, "stage": "implement"}, {"issue": 505, "stage": "merged"}]
got = (n.closed_units_open_issues(d, d, units), n.closed_units_open_issues(d + "/missing", d, units))
sys.exit(0 if got == ([501], None) else print(got) or 1)
CHECK
# 被后一个触发取代的触发（CI 红→重跑绿→评审要改）不是"等返工 worker"：只配对返工前最后一个触发
python3 - "$script_dir" "$a" <<'CHECK' || fail 'a superseded trigger was paired with a later repair'
import sys, datetime as dt; sys.path.insert(0, sys.argv[1]); import node_health as n
open(sys.argv[2] + "/sinks.log", "w").write("[2026-10-19T11:05:00Z] dispatch mode=fresh pid=9 type=repair unit=pr-31\n")
h = [("ci-red", "10:00"), ("review-request-changes", "11:00"), ("repair-delivered", "11:20")]
u = {"id": "pr-31", "history": [{"stage": k, "at": f"2026-10-19T{t}:00Z"} for k, t in h]}
rows = {r["id"]: r for r in n.time_sinks([u], sys.argv[2] + "/sinks.log", dt.datetime(2026, 10, 19, 9, tzinfo=dt.timezone.utc), dt.datetime(2026, 10, 19, 12, tzinfo=dt.timezone.utc))[0]}
sys.exit(0 if (rows["repair_queue"]["n"], rows["repair_queue"]["value"]) == (1, 5) else print(rows["repair_queue"]) or 1)
CHECK
jq -e '.time_sinks[] | select(.id == "approve_to_ci_red") | .status == "OK" and .source != "" and .meaning != ""' "$a/node-health.json" >/dev/null || fail 'time sink lacks a standard, meaning or source'
grep -Eq ' 100 .*UNHEALTHY$' <<<"$(row 'over 800 non-test added lines')" || fail "large-PR share wrong: $(row 'over 800 non-test added lines')"
# #4482：窗口只保留最近 30 天有台账活动的 PR——pr-16（2000 行，9 月已合并）不计入；全量口径下一次性的大 PR 永久计入
[[ "$(jq -c '[.rework_by_size[] | .units]' "$a/node-health.json")" == '[0,0,1,0]' ]] || fail "rework by size wrong: $(jq -c .rework_by_size "$a/node-health.json")"
# Check the public scorecard at both window boundaries, including future and missing dates.
window="$test_env_root/size-window"; mkdir -p "$window"
cat > "$window/units.json" <<'JSON'
{"units":[
 {"id":"old","pr":1,"history":[{"stage":"merged","at":"2026-09-19T11:59:59Z"}]},
 {"id":"boundary","pr":2,"history":[{"stage":"pr-opened","at":"2026-09-19T12:00:00Z"}]},
 {"id":"exactly-800","pr":3,"history":[{"stage":"pr-opened","at":"2026-10-19T12:00:00Z"}]},
 {"id":"future-only","pr":4,"history":[{"stage":"pr-opened","at":"2026-10-19T12:00:01Z"}]},
 {"id":"no-date","pr":5,"stage":"review-pending","history":[]},
 {"id":"recent-and-future","pr":6,"history":[{"stage":"pr-opened","at":"2026-10-18T12:00:00Z"},{"stage":"merged","at":"2026-10-19T12:00:01Z"}]}
]}
JSON
echo '{"lines":{"1":2000,"2":801,"3":800,"4":2000,"5":2000,"6":100},"nontest_added":{"1":2000,"2":900,"3":800,"4":2000,"5":900,"6":100}}' > "$window/pr-sizes.json"
python3 "$script_dir/health-live-fixture.py" node_health --runtime "$window" --audit "$audit" --now 2026-10-19T12:00:00Z --json "$window/result.json" >/dev/null
jq -e '[.metrics[] | select(.id == "review.large_pr_pct")][0] | .value == 50 and .healthy == 10 and .unhealthy == 25 and .status == "UNHEALTHY"' "$window/result.json" >/dev/null \
  || fail 'large-PR share did not honor the 30-day window and 800-line boundary'
# A window PR with no size row is left out of the share: 1 of the 3 PRs with data is over 800 lines, so 33.3 (not N/A).
# A temporary failed size fetch must not reset an existing unhealthy episode.
export FAKE_ISSUE_LIST='[]' FAKE_ISSUE_TITLE='pipeline health: review.large_pr_pct unhealthy'
size_alert() { python3 "$script_dir/health-live-fixture.py" node_health --runtime "$window" --audit "$audit" --now "$1" --file-issues >/dev/null; }
size_alert 2026-10-19T12:00:00Z
jq 'del(.nontest_added["5"])' "$window/pr-sizes.json" > "$window/sizes.tmp"; mv "$window/sizes.tmp" "$window/pr-sizes.json"
python3 "$script_dir/health-live-fixture.py" node_health --runtime "$window" --audit "$audit" --now 2026-10-19T12:00:00Z --json "$window/result.json" >/dev/null
jq -e '[.metrics[] | select(.id == "review.large_pr_pct")][0] | .value > 33.3 and .value < 33.4 and .status == "UNHEALTHY"' "$window/result.json" >/dev/null \
  || fail "a window PR without a size row must be left out of the share, not void it: $(jq -c '[.metrics[] | select(.id == "review.large_pr_pct")][0]' "$window/result.json")"
size_alert 2026-10-19T13:00:00Z
jq -e '.["review.large_pr_pct"].since == "2026-10-19T12:00:00Z"' "$window/node-health-state.json" >/dev/null \
  || fail 'missing size reset the unhealthy episode'
jq '.nontest_added["5"] = 900' "$window/pr-sizes.json" > "$window/sizes.tmp"; mv "$window/sizes.tmp" "$window/pr-sizes.json"
size_alert 2026-10-19T15:10:00Z
grep -q 'issue create.*pipeline health: review.large_pr_pct unhealthy' "$test_env_root/gh.calls" \
  || fail 'persistent large-PR episode was not filed after data returned'
jq '.nontest_added |= with_entries(.value = 100)' "$window/pr-sizes.json" > "$window/sizes.tmp"; mv "$window/sizes.tmp" "$window/pr-sizes.json"
size_alert 2026-10-19T15:20:00Z
! jq -e 'has("review.large_pr_pct")' "$window/node-health-state.json" >/dev/null || fail 'healthy large-PR sample did not clear the episode'
jq '(.units[] | select(.id == "no-date").stage) = "closed"' "$window/units.json" > "$window/units.tmp"; mv "$window/units.tmp" "$window/units.json"
python3 "$script_dir/health-live-fixture.py" node_health --runtime "$window" --audit "$audit" --now 2026-12-20T12:00:00Z --json "$window/result.json" >/dev/null
jq -e '[.metrics[] | select(.id == "review.large_pr_pct")][0] | .value == null and .status == "NO-DATA"' "$window/result.json" >/dev/null \
  || fail 'an empty 30-day sample must report NO-DATA'
jq -e '(.metrics | all(.source != "")) and (.ci_standards.queued_runs.unhealthy == 100)' "$a/node-health.json" >/dev/null || fail 'metric sources or CI standards missing from the dashboard JSON'
grep -Eq ' 1 .*WARN$' <<<"$(row 'past a spend bug bound')" || fail "over-standard work orders wrong: $(row 'past a spend bug bound')"
[[ "$(jq -c '[.work_orders[] | select(.over != []) | [.id, .over]]' "$a/node-health.json")" == '[["pr-15",["tokens"]]]' ]] || fail "work-order bug bounds wrong: $(jq -c .work_orders "$a/node-health.json")"
jq -e '.metrics[] | select(.id == "loop.rounds_p90") | .meaning != "" and .healthy == 3 and .unhealthy == 5' "$a/node-health.json" >/dev/null || fail 'scorecard JSON lacks meaning or bounds'
jq -e '.metrics[] | select(.id == "review.rounds_per_merged") | .source != "" and .healthy == 1.32 and .unhealthy == 2.28' "$a/node-health.json" >/dev/null || fail 'merged review rounds missing from scorecard JSON'
jq -e '.metrics[] | select(.id == "review.first_round_rejections") | .detail | keys == ["defect","evidence","format","scope","unknown"] and all(.[]; type == "number")' "$a/node-health.json" >/dev/null || fail 'first-round rejection cause breakdown missing from scorecard JSON'
jq -e '.metrics[] | select(.id == "delivery.cycles_to_pass_30d") | .value == 2 and .source != "" and .healthy == 1.32 and .unhealthy == 2.28' "$a/node-health.json" >/dev/null || fail 'delivery review cycles missing from scorecard JSON'
jq -e '.metrics[] | select(.id == "delivery.issue_to_accept_p50_30d_hours") | .value == null and .source != "" and .healthy == 24 and .unhealthy == 72' "$a/node-health.json" >/dev/null || fail 'delivery lead-time standard missing when there are no acceptance records'
jq -e '[.metrics[].id | select(test("^delivery[.]human_actions"))] == []' "$a/node-health.json" >/dev/null || fail 'removed human-action rows are still published'
jq -e '.metrics[] | select(.id == "delivery.issue_to_accept_p95_7d_hours") | .value == null and .status == "NO-DATA" and .healthy == 72 and .unhealthy == 168' "$a/node-health.json" >/dev/null || fail 'the 7 d lead-time row must stay published as NO-DATA without acceptances'
jq -e '.metrics[] | select(.id == "delivery.merged_not_live") | .value == null and .status == "UNHEALTHY" and .healthy == 6 and .unhealthy == 12 and .source != ""' "$a/node-health.json" >/dev/null || fail 'missing live SHA must be unhealthy NO-DATA for merged-not-live count'
jq -e '.metrics[] | select(.id == "delivery.oldest_merged_not_live_hours") | .value == null and .status == "NO-DATA" and .healthy == 24 and .unhealthy == 72 and .source != ""' "$a/node-health.json" >/dev/null || fail 'oldest merged-not-live age must publish the delivery bounds'
grep -Fq 'NODE-UNHEALTHY metric=delivery.merged_not_live node=delivery value=NO-DATA' "$a/alerts/node-health.md" || fail 'missing live SHA did not write an unhealthy alert'
echo 'node_health.test.sh: PASS'

# Overlapping writers are expected now (footprint only orders): the scorecard has no collision row, only the repair cost.
python3 - "$script_dir" <<'CHECK'
import sys
sys.path.insert(0, sys.argv[1])
import node_health as n
assert not hasattr(n, "dispatch_collisions")
assert "dispatch.collisions_per_day" not in n.CRITERIA and "dispatch.conflict_repairs_per_day" not in n.CRITERIA
assert n.CRITERIA["merge.conflict_repairs_per_day"] == ("ci+merge", "merge conflicts that a repair run followed, in 24 h", 20, 27, False)
print("node_health conflict repair standard: PASS")
CHECK
# A merge conflict counts only when a repair run followed it in the same unit, within 24 h.
rep="$test_env_root/repairs"; mkdir -p "$rep"
echo '{"units":[{"id":"r1","stage":"merged","history":[{"stage":"merge-conflict","at":"2026-10-24T10:00:00Z"},{"stage":"write-start","at":"2026-10-24T10:05:00Z"}]},{"id":"r2","stage":"merged","history":[{"stage":"merge-conflict","at":"2026-10-24T10:00:00Z"}]},{"id":"r3","stage":"merged","history":[{"stage":"merge-conflict","at":"2026-10-22T10:00:00Z"},{"stage":"write-start","at":"2026-10-22T10:05:00Z"}]}]}' > "$rep/units.json"
python3 "$script_dir/health-live-fixture.py" node_health --runtime "$rep" --audit "$audit" --now 2026-10-24T12:00:00Z --json "$rep/result.json" >/dev/null
jq -e '[.metrics[] | select(.id == "merge.conflict_repairs_per_day")][0].value == 1' "$rep/result.json" >/dev/null \
  || fail "conflict repairs must count only the repaired conflict in the window: $(jq -c '[.metrics[] | select(.id == "merge.conflict_repairs_per_day")]' "$rep/result.json")"
# Standard 20 / 27: twenty repaired conflicts in the day are OK, twenty-seven are UNHEALTHY, in between WARN.
rep_status() { # n -> status of merge.conflict_repairs_per_day with n repaired conflicts in the window
  local n="$1" d="$test_env_root/repairs-$1"; mkdir -p "$d"
  jq -n --argjson n "$n" '{units:[range(0;$n) | {id:("r"+tostring),stage:"merged",history:[{stage:"merge-conflict",at:"2026-10-24T10:00:00Z"},{stage:"write-start",at:"2026-10-24T10:05:00Z"}]}]}' > "$d/units.json"
  python3 "$script_dir/health-live-fixture.py" node_health --runtime "$d" --audit "$audit" --now 2026-10-24T12:00:00Z --json "$d/result.json" >/dev/null
  jq -r '[.metrics[] | select(.id == "merge.conflict_repairs_per_day")][0].status' "$d/result.json"
}
[[ "$(rep_status 20)" == OK && "$(rep_status 23)" == WARN && "$(rep_status 27)" == UNHEALTHY ]] \
  || fail "conflict repair bounds are not 20/27: $(rep_status 20) $(rep_status 23) $(rep_status 27)"
# The merge rate is a 24 h window: one merge 10 h ago reads 1/24 h, not a starved 5 h queue.
mr="$test_env_root/mergerate"; mkdir -p "$mr"
echo '{"units":[{"id":"m1","stage":"merged","history":[{"stage":"implement","at":"2026-10-23T20:00:00Z"},{"stage":"merged","at":"2026-10-24T02:00:00Z"}]}]}' > "$mr/units.json"
python3 "$script_dir/health-live-fixture.py" node_health --runtime "$mr" --audit "$audit" --now 2026-10-24T12:00:00Z --json "$mr/result.json" >/dev/null
jq -e '[.metrics[] | select(.id == "flow.merge_rate_per_hour")][0].value | . > 0.041 and . < 0.042' "$mr/result.json" >/dev/null \
  || fail "merge rate must use a 24 h window: $(jq -c '[.metrics[] | select(.id == "flow.merge_rate_per_hour")]' "$mr/result.json")"

# PR opened -> first verdict, 7 d: the first verdict of each PR only, a PR still in review-pending counts its age,
# a verdict older than 7 d does not count; the 5 h window of the other ledger rows does not shorten it.
python3 - "$script_dir" <<'CHECK' || fail 'open to first review wait wrong'
import sys; sys.path.insert(0, sys.argv[1]); import node_health as n
now = n.ts("2026-11-07T12:00:00Z")
def u(i, stage, *ev): return {"id": i, "stage": stage, "history": [{"stage": k, "at": a} for k, a in ev]}
units = [
 u("a", "merged", ("pr-opened", "2026-11-07T08:00:00Z"), ("review-request-changes", "2026-11-07T08:30:00Z"), ("review-approve", "2026-11-07T09:00:00Z")),
 u("b", "merged", ("pr-opened", "2026-11-06T08:00:00Z"), ("review-approve", "2026-11-06T08:10:00Z")),
 u("old", "merged", ("pr-opened", "2026-10-01T08:00:00Z"), ("review-approve", "2026-10-02T08:00:00Z")),
 u("waiting", "review-pending", ("pr-opened", "2026-11-07T06:00:00Z")),
 u("parked", "parked", ("pr-opened", "2026-11-07T06:00:00Z")),
]
waits = sorted(n.ledger_history.first_review_waits(units, now, n.ts))
assert waits == [10, 30, 360], waits
assert n.ledger_metrics(units, now - n.timedelta(hours=5), now)["review.open_to_first_review_p90_min"] == 360
CHECK
# repair.unchanged_head_token_pct: fresh tokens of classified repair runs that left the head unchanged, rolling 24 h.
# Unclassified runs and events from before the detector are left out, and an empty window is NO-DATA, never 0.
python3 - "$script_dir" <<'CHECK'
import sys; sys.path.insert(0, sys.argv[1]); import node_health as n
now = n.ts("2026-11-07T12:00:00Z"); ID = "repair.unchanged_head_token_pct"
def ev(stage, at, cls=None, tokens=None):
    e = {"stage": stage, "at": at}
    if cls: e["head_class"] = cls
    if tokens is not None: e["fresh_tokens"] = tokens
    return e
def row(*events): return n.ledger_metrics([{"id": "x", "history": list(events)}], now, now)[ID]
assert n.CRITERIA[ID] == ("review-loop", "fresh tokens of repair runs that left the PR head unchanged, % of classified repair runs, 24 h", 5, 15, False)
assert ID in n.MEANING and ID in n.SOURCE
assert row(ev("repair-delivered", "2026-11-07T10:00:00Z", "changed", 300), ev("repair-no-push", "2026-11-07T11:00:00Z", "unchanged", 100)) == 25
assert row(ev("repair-delivered", "2026-11-07T10:00:00Z", "unchanged-expected", 100), ev("repair-no-push", "2026-11-07T11:00:00Z", "unchanged", 100)) == 50
assert row(ev("repair-delivered", "2026-11-07T10:00:00Z", "changed", 300)) == 0
assert row(ev("repair-no-push", "2026-11-06T11:00:00Z", "unchanged", 100), ev("repair-delivered", "2026-11-07T10:00:00Z", "changed", 100)) == 0, "outside 24 h"
assert row() is None
assert row(ev("repair-delivered", "2026-11-07T10:00:00Z"), ev("repair-no-push", "2026-11-07T11:00:00Z")) is None, "legacy events carry no class"
assert row(ev("repair-delivered", "2026-11-07T10:00:00Z", "unknown", 500)) is None, "an unclassified run must read NO-DATA, not 0"
assert row(ev("repair-no-push", "2026-11-07T11:00:00Z", "unchanged")) is None, "no token reading means no figure"
CHECK
# Approved-then-red counts a unit once however many approves it had, and names the failed checks and tests.
python3 - "$script_dir" <<'CHECK'
import sys
sys.path.insert(0, sys.argv[1]); import node_health as n
now = n.ts("2026-10-24T12:00:00Z")
ap = lambda m: {"stage":"review-approve","at":f"2026-10-24T11:{m}:00Z"}
red = {"stage":"ci-test-red","result":"Touched packages PR gate","tests":["a.test.ts","does x"],"at":"2026-10-24T11:05:00Z"}
# The gate label alone can accompany a cancelled run; it has no recorded failing test.
cancelled = {"stage":"ci-test-red","result":"Touched packages PR gate","tests":[],"at":"2026-10-24T11:05:00Z"}
check_red = {"stage":"ci-red-rerun","result":"Required CI gates","at":"2026-10-24T11:05:00Z"}
units = [{"id":"twice", "history":[ap("00"), red, ap("10"), {**red, "at":"2026-10-24T11:15:00Z"}]},
         {"id":"cancelled", "history":[ap("00"), cancelled]}, {"id":"check-red", "history":[ap("00"), check_red]},
         {"id":"clean", "history":[ap("00")]}, {"id":"clean-twice", "history":[ap("00"), ap("10")]}]
assert n.ledger_metrics(units, now-n.timedelta(hours=5), now)["ci.red_after_approve_pct"] == 40
# No request-changes in the window is 0 with n=0 when units.json was read; no units at all is NO-DATA.
findings_counts = {}
assert n.ledger_metrics([{"id":"quiet", "history":[ap("00")]}], now-n.timedelta(hours=5), now, sample_counts=findings_counts)["review.findings_missing_pct"] == 0
assert findings_counts["review.findings_missing_pct"] == 0
assert n.ledger_metrics([], now-n.timedelta(hours=5), now)["review.findings_missing_pct"] is None
assert n.ledger_metrics([{"id":"f", "history":[ap("00")], "review_findings":[{"at":"2026-10-24T11:05:00Z","block":"missing"},{"at":"2026-10-24T11:06:00Z","block":"ok"}]}], now-n.timedelta(hours=5), now)["review.findings_missing_pct"] == 50
approved, rows = n.red_after_approve(units, now-n.timedelta(hours=5))
assert approved == 5 and rows == [
    {"unit":"twice", "reds":2, "stage":"ci-test-red", "checks":"Touched packages PR gate", "tests":["a.test.ts","does x"]},
    {"unit":"check-red", "reds":1, "stage":"ci-red-rerun", "checks":"Required CI gates", "tests":[]},
], rows
CHECK
# A metric that reads None only because no event happened shows N/A, not NO-DATA; other None rows stay NO-DATA.
python3 - "$script_dir" <<'CHECK'
import sys
sys.path.insert(0, sys.argv[1]); import node_health as n
status = {r[1]: r[7] for r in n.score({}, n.CRITERIA)}
assert status["ci.shared_append_rebase_conflict_pct"] == "N/A" and status["review.wall_p50"] == "NO-DATA", status
assert {r[1]: r[7] for r in n.score({"ci.shared_append_rebase_conflict_pct": 60}, n.CRITERIA)}["ci.shared_append_rebase_conflict_pct"] == "UNHEALTHY"
CHECK
# landing.post_land_runs_ratio: post-land suite runs per direct-main landing; 0 runs with landings is UNHEALTHY, no landings is N/A.
python3 - "$script_dir" "$test_env_root" <<'CHECK'
import sys, os, json
sys.path.insert(0, sys.argv[1]); import node_health as n
reqs = os.path.join(sys.argv[2], "plr-requests"); os.makedirs(reqs, exist_ok=True)
now = n.datetime(2026, 11, 8, 12, 0, tzinfo=n.timezone.utc); since = now - n.timedelta(hours=24)
def land(name, at, **kw):
    json.dump({"direct_landing": True, "state": "landed", "finished_epoch": at.timestamp(), **kw}, open(os.path.join(reqs, name + ".json"), "w"))
def runs(*titles): return lambda cmd, timeout: {"workflow_runs": [{"display_title": t} for t in titles]}
ratio = lambda gh: n.post_land_runs_ratio(reqs, "o/r", since, now, gh)
assert ratio(runs()) is None  # nothing landed: no observation
land("a", now - n.timedelta(hours=2)); land("b", now - n.timedelta(hours=3))
land("old", now - n.timedelta(hours=30)); land("pending", now - n.timedelta(hours=1), state="direct-pending-push")
assert ratio(runs()) == 0, ratio(runs())  # two landings in the window, no run
assert ratio(runs("Pipeline suites post-land abc def", "Pipeline suites", "Pipeline suites post-land 123 456")) == 1.0
assert ratio(lambda cmd, timeout: None) is None  # gh unreadable: no observation
status = lambda v: {r[1]: r[7] for r in n.score({"landing.post_land_runs_ratio": v}, n.CRITERIA)}["landing.post_land_runs_ratio"]
assert status(0) == "UNHEALTHY" and status(1.0) == "OK" and status(None) == "N/A", (status(0), status(1.0), status(None))
CHECK
# First-pass BLOCK is a failed first review; native resumed workers count only
# the new turn's fresh tokens, so pre-review repair cannot disappear from spend.
python3 - "$script_dir" "$test_env_root" <<'CHECK'
import json, pathlib, sys
sys.path.insert(0, sys.argv[1]); import node_health as n
now = n.ts("2026-10-24T12:00:00Z")
u = [{"id":"blocked-first", "history":[
 {"stage":"review-block","at":"2026-10-24T10:00:00Z"},
 {"stage":"review-approve","at":"2026-10-24T11:00:00Z"}]}]
assert n.ledger_metrics(u, now-n.timedelta(hours=5), now)["review.first_pass_pct"] == 0
sup=pathlib.Path(sys.argv[2])/"native-spend"; (sup/"autopi").mkdir(parents=True)
name="impl-1-selfcheck1-fix-20261024T100000Z.worker.log"
(sup/name).write_text(json.dumps({"type":"turn.completed", "usage":{"input_tokens":1300,"cached_input_tokens":500,"output_tokens":200}})+"\n")
(sup/"autopi"/"workers.json").write_text(json.dumps({"workers":[{"log":name,"mode":"resume","token_usage_start":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}]}))
(sup/name.replace(".worker.log",".md")).write_text("self-fix delivered")
r=n.worker_runs(n.worker_cost.run_rows(str(sup)),now-n.timedelta(hours=5),now)
assert len(r)==1 and r[0]["tokens"]==300 and r[0]["node"]=="repair" and r[0]["unit"]=="1" and r[0]["self_fix"],r
(sup/"autopi"/"workers.json").write_text('{"workers":[]}')
assert n.worker_runs(n.worker_cost.run_rows(str(sup)),now-n.timedelta(hours=5),now)[0]["tokens"] is None
print("node_health native self-fix spend: PASS")
CHECK

# First-pass counts each unit by its first verdict in a fixed 24 h window ending now, over units.json plus the archive.
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'first-pass 24 h window misses archived units or counts a late first verdict'
import json, os, sys
sys.path.insert(0, sys.argv[1]); import node_health as n, ledger_history as lh
d = os.path.join(sys.argv[2], "first-pass-window"); os.makedirs(d, exist_ok=True)
now = n.ts("2026-11-08T12:00:00Z")
ev = lambda *pairs: [{"stage": k, "at": (now - n.timedelta(hours=h)).strftime("%Y-%m-%dT%H:%M:%SZ")} for k, h in pairs]
live = [{"id": "live-approve", "history": ev(("review-approve", 2))},
        {"id": "live-late", "history": ev(("review-block", 30), ("review-approve", 1))}]
archived = [{"id": "archived-approve", "history": ev(("review-approve", 10))},
            {"id": "archived-block-first", "history": ev(("review-block", 20), ("review-approve", 1))},
            {"id": "archived-old", "history": ev(("review-approve", 40))}]
json.dump({"units": live}, open(os.path.join(d, "units.json"), "w"))
json.dump({"units": archived}, open(os.path.join(d, "units-archive.json"), "w"))
m = n.ledger_metrics(lh.load_units(d), now - n.timedelta(hours=5), now)
# Counted: live-approve, archived-approve, archived-block-first (2 approved of 3). Excluded: live-late and archived-old.
assert abs(m["review.first_pass_pct"] - 100 * 2 / 3) < 1e-9, m["review.first_pass_pct"]
print("node_health first-pass 24 h window: PASS")
CHECK

# Delivery metrics recognize the Git revert marker written by scheduler revert paths.
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'delivery revert marker is not reflected in the accepted-unit rate'
import json, os, pathlib, subprocess, sys
sys.path.insert(0, sys.argv[1]); import node_health as n
root = pathlib.Path(sys.argv[2]) / "delivery-revert-git"
root.mkdir()
def git(*args, env=None):
    return subprocess.run(["git", *args], cwd=root, check=True, text=True, capture_output=True, env=env)
git("init", "-b", "main")
git("config", "user.name", "fixture")
git("config", "user.email", "fixture@example.test")
(root / "change.txt").write_text("accepted change\n")
git("add", "change.txt")
commit_env = dict(os.environ, GIT_AUTHOR_DATE="2026-10-24T12:00:00Z", GIT_COMMITTER_DATE="2026-10-24T12:00:00Z")
git("commit", "-m", "accepted change", env=commit_env)
merge_sha = git("rev-parse", "HEAD").stdout.strip()
revert_env = dict(os.environ, GIT_AUTHOR_DATE="2026-10-25T12:00:00Z", GIT_COMMITTER_DATE="2026-10-25T12:00:00Z")
git("revert", "--no-edit", merge_sha, env=revert_env)
git("update-ref", "refs/remotes/origin/main", "HEAD")
now = n.ts("2026-10-26T12:00:00Z")
metrics = n.delivery_metrics(
    [{"id":"pr-201", "issue":101, "pr":201, "merge_sha":merge_sha,
      "history":[{"stage":"merged", "at":"2026-10-24T12:30:00Z"}]}],
    [{"number":101, "createdAt":"2026-10-20T00:00:00Z"}],
    [{"number":201, "mergedAt":"2026-10-24T12:30:00Z", "mergeCommit":{"oid":merge_sha}, "reviews":[]}],
    [{"issue":101, "sha":"b"*40, "at":"2026-10-24T13:00:00Z"}], [], now,
    reverted_merge_times=n.git_revert_times(str(root), "refs/remotes/origin/main"))
assert metrics["values"]["delivery.revert_rate_30d_pct"] == 100, metrics
print("node_health Git revert markers: PASS")
CHECK

# Without MAC_AUTOPILOT_ROOT, the revert root comes from the runtime dir, so the live engine-live layout still reads markers.
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'revert markers unread when MAC_AUTOPILOT_ROOT is unset'
import os, pathlib, subprocess, sys
sys.path.insert(0, sys.argv[1]); import node_health as n
os.environ.pop("MAC_AUTOPILOT_ROOT", None)
base = pathlib.Path(sys.argv[2]) / "revert-root-fallback"
root = base / "checkout"; runtime = root / ".scratch-supervisor" / "autopi"; runtime.mkdir(parents=True)
here = base / "engine-live" / "mac-autopilot"
def git(*args, env=None):
    return subprocess.run(["git", *args], cwd=root, check=True, text=True, capture_output=True, env=env)
git("init", "-b", "main")
git("config", "user.name", "fixture")
git("config", "user.email", "fixture@example.test")
(root / "change.txt").write_text("accepted change\n")
git("add", "change.txt")
commit_env = dict(os.environ, GIT_AUTHOR_DATE="2026-10-24T12:00:00Z", GIT_COMMITTER_DATE="2026-10-24T12:00:00Z")
git("commit", "-m", "accepted change", env=commit_env)
merge_sha = git("rev-parse", "HEAD").stdout.strip()
revert_env = dict(os.environ, GIT_AUTHOR_DATE="2026-10-25T12:00:00Z", GIT_COMMITTER_DATE="2026-10-25T12:00:00Z")
git("revert", "--no-edit", merge_sha, env=revert_env)
git("update-ref", "refs/remotes/origin/main", "HEAD")
found = n.revert_root(str(runtime), str(here))
assert pathlib.Path(found) == root, found
reverted = n.git_revert_times(found, "refs/remotes/origin/main")
assert reverted and merge_sha in reverted, reverted
print("node_health revert root without MAC_AUTOPILOT_ROOT: PASS")
CHECK

# The release-closer log writes a 9- or 12-character sha: the acceptance regex must read it, or 30 d delivery stays empty.
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'short release-closer sha not read as an acceptance'
import pathlib, sys
sys.path.insert(0, sys.argv[1]); import ledger_history as lh
runtime = pathlib.Path(sys.argv[2]) / "short-sha-events"
(runtime / "alerts").mkdir(parents=True)
(runtime / "alerts" / "events.md").write_text(
    "[2026-10-26T11:59:00Z] release-closer: deployed=abc123def closed=[101]\n"
    "[2026-10-26T12:00:00Z] release-closer: deployed=abc123def456 closed=[102]\n")
assert lh.release_acceptances(str(runtime)) == [
    {"issue":101,"sha":"abc123def","at":"2026-10-26T11:59:00Z"},
    {"issue":102,"sha":"abc123def456","at":"2026-10-26T12:00:00Z"}], lh.release_acceptances(str(runtime))
print("node_health short release-closer sha: PASS")
CHECK

# The PR census pages GraphQL search results and reads only merge time and merge commit, so a PR with over 100
# reviews or commits no longer blanks the whole window.
python3 - "$script_dir" <<'CHECK' || fail 'PR census paging or big-PR handling wrong'
import sys
sys.path.insert(0, sys.argv[1]); import pr_census
def pr(number, reviews=0, commits=0):
    return {"number":number,"mergedAt":"2026-10-24T00:00:00Z","mergeCommit":{"oid":"a"*40},
            "reviews":{"totalCount":reviews,"nodes":[]},"commits":{"totalCount":commits,"nodes":[]}}
pages = [{"data":{"search":{"pageInfo":{"hasNextPage":True,"endCursor":"c1"},"nodes":[pr(1, 1, 1)]}}},
         {"data":{"search":{"pageInfo":{"hasNextPage":False,"endCursor":None},"nodes":[pr(2, reviews=101, commits=101)]}}}]
calls = []
def fake(args, timeout):
    calls.append(args)
    return pages[len(calls) - 1]
rows = pr_census.fetch("example-maintainer/example-repo", "2026-10-01", fake, 30)
assert [r["number"] for r in rows] == [1, 2], rows
assert rows[1] == {"number": 2, "mergedAt": "2026-10-24T00:00:00Z", "mergeCommit": {"oid": "a" * 40}}, rows
assert calls[0][:2] == ["api", "graphql"] and calls[1][-1] == "after=c1", calls
assert "merged:>=2026-10-01" in calls[0][-1], calls[0]
assert "reviews" not in pr_census.PR_CENSUS_QUERY and "commits" not in pr_census.PR_CENSUS_QUERY
print("node_health PR census pages and keeps a big PR: PASS")
CHECK

# Merge wait (merge_wait.py): minutes from the last required check to merge, max over both lanes, 24 h only; a PR without check data is counted apart, never as zero.
python3 - "$script_dir" <<'CHECK' || fail 'green-to-merge wait wrong'
import sys; sys.path.insert(0, sys.argv[1]); import node_health as n, merge_wait as m
req = ["Enforce branch delivery policy", "Required CI gates", "Required contract gates"]
now = n.ts("2026-11-07T12:00:00Z")
def pr(number, merged, checks, labels=()):
    return {"number": number, "mergedAt": merged, "labels": list(labels),
            "checks": [{"name": name, "completedAt": at} for name, at in checks]}
def done(at): return [(name, at) for name in req]
rows = [pr(1, "2026-11-07T11:00:00Z", done("2026-11-07T10:30:00Z")),
        pr(2, "2026-11-07T11:30:00Z", [(req[0], "2026-11-07T11:00:00Z"), (req[1], "2026-11-07T11:10:00Z"), (req[2], "2026-11-07T10:00:00Z")]),
        pr(3, "2026-11-07T11:00:00Z", done("2026-11-07T07:00:00Z"), labels=["session-owned"]),
        pr(4, "2026-11-07T11:50:00Z", done("2026-11-07T11:40:00Z")[:2]),
        pr(5, "2026-11-05T10:00:00Z", done("2026-11-05T00:00:00Z"))]
value, details = m.green_to_merge(rows, req, now)
assert value == 240, (value, details)  # the row is the max over both lanes
assert details["factory_max_pr"] == 1 and details["factory_n"] == 2, details
assert details["session_owned_max_min"] == 240 and details["session_owned_max_pr"] == 3, details
assert details["no_check_data"] == 1, details
slow_only, _ = m.green_to_merge([rows[2]], req, now)  # only the session-owned PR is slow: the row must still go over the bound
healthy, unhealthy = n.CRITERIA["merge.green_to_merge_max_min"][2:4]
assert n.status_of(slow_only, healthy, unhealthy, False) == "UNHEALTHY", slow_only
assert m.green_to_merge(None, req, now)[0] is None
print("node_health green-to-merge wait splits lanes and counts missing check data: PASS")

# A failed or truncated read is NO-DATA, never 0: a failed page, and pages that never end.
def node(number):
    return {"number": number, "mergedAt": "2026-11-07T11:00:00Z", "labels": {"nodes": []}, "head": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {
        "totalCount": 3, "nodes": [{"name": name, "completedAt": "2026-11-07T10:50:00Z"} for name in req]}}}}]}}
def gh_pages(more, fail_at=()):
    seen = []
    def gh(args, timeout):
        seen.append(args)
        if len(seen) in fail_at:
            return None
        return {"data": {"search": {"nodes": [node(len(seen))], "pageInfo": {"hasNextPage": more, "endCursor": f"c{len(seen)}"}}}}
    return gh, seen
gh, seen = gh_pages(False)
assert [r["number"] for r in m.fetch("o/r", "2026-11-06", gh)] == [1] and len(seen) == 1
gh, seen = gh_pages(True)
assert m.fetch("o/r", "2026-11-06", gh) is None and len(seen) == m.PAGES  # truncated
gh, seen = gh_pages(True, fail_at=(2, 3))
assert m.fetch("o/r", "2026-11-06", gh) is None and len(seen) == 3  # second page failed twice: NO-DATA
gh, seen = gh_pages(False, fail_at=(1,))
value = m.green_to_merge(m.fetch("o/r", "2026-11-06", gh), req, now)[0]
assert value == 10 and len(seen) == 2, (value, seen)  # first page failed once: one retry keeps the row a number
spent = []
def gh_timeout(args, timeout):
    spent.append(timeout)
    return None
assert m.fetch("o/r", "2026-11-06", gh_timeout, timeout=5) is None and len(spent) == 2 and max(spent) <= 5  # retries share the caller's budget
assert "reviews" not in m.QUERY and "first:25" in m.QUERY and "contexts(first:100)" in m.QUERY and m.TIMEOUT >= 90
gh, seen = gh_pages(True)
assert m.collect("o/r", now, sys.argv[1], gh)[0] == {"merge.green_to_merge_max_min": None}  # row value None -> NO-DATA, not 0
assert n.status_of(None, healthy, unhealthy, False) == "NO-DATA"
print("node_health green-to-merge truncated read is NO-DATA: PASS")
CHECK
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'green-to-merge failure kind or last-good wrong'
import json, os, sys
sys.path.insert(0, sys.argv[1]); import node_health as n, merge_wait as m
req = ["Enforce branch delivery policy", "Required CI gates", "Required contract gates"]
now = n.ts("2026-11-13T03:40:00Z")
here = os.path.join(sys.argv[2], "mw-here"); os.makedirs(here, exist_ok=True)
json.dump({"required": req}, open(os.path.join(here, "required-pr-checks.json"), "w"))
cache = os.path.join(here, m.LAST_GOOD)
def node(): return {"number": 7, "mergedAt": "2026-11-13T03:00:00Z", "labels": {"nodes": []}, "head": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {
    "totalCount": 3, "nodes": [{"name": x, "completedAt": "2026-11-13T02:50:00Z"} for x in req]}}}}]}}
good = lambda args, t: {"data": {"search": {"nodes": [node()], "pageInfo": {"hasNextPage": False}}}}
def failing(kind): return lambda args, t: {"gh_failure": kind}
assert m.collect("o/r", now, here, failing("504"), cache)[1]["failure"] == "504"  # no good read saved yet: NO-DATA, with the kind
assert m.collect("o/r", now, here, failing("504"), cache)[0] == {"merge.green_to_merge_max_min": None}
assert not os.path.exists(cache)
assert m.collect("o/r", now, here, lambda a, t: {"errors": [{"type": "RATE_LIMITED", "message": "API rate limit exceeded"}]}, cache)[1]["failure"] == "rate-limit"
assert m.collect("o/r", now, here, lambda a, t: None, cache)[1]["failure"] == "error"
assert m.failure_kind("gh: HTTP 504: Gateway Timeout") == "504" and m.failure_kind("HTTP 403: API rate limit exceeded") == "rate-limit"
fail = {}; assert m.fetch("o/r", "2026-11-12", good, timeout=0, fail=fail) is None and fail == {"kind": "timeout"}  # the budget was spent
# a good read is saved, and a later failed read keeps it with its age and the failure kind
value, details = m.collect("o/r", now, here, good, cache)
assert value == {"merge.green_to_merge_max_min": 10.0} and "stale" not in details, (value, details)
later = now + n.timedelta(minutes=35)
value, details = m.collect("o/r", later, here, failing("504"), cache)
assert value == {"merge.green_to_merge_max_min": 10.0} and details["stale"] is True and details["stale_age_min"] == 35.0 and details["failure"] == "504", (value, details)
# past the 24 h window the saved value no longer describes it: NO-DATA again
value, details = m.collect("o/r", now + n.timedelta(hours=25), here, failing("timeout"), cache)
assert value == {"merge.green_to_merge_max_min": None} and details["failure"] == "timeout" and "stale" not in details, (value, details)
print("node_health green-to-merge names the failure and keeps the last good value with its age: PASS")
CHECK

# ci.held_ready_pct: no ready units reads 0 when units.json was read, NO-DATA when it was missing or unreadable.
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'held ready percent wrong'
import json, os, sys
sys.path.insert(0, sys.argv[1]); import node_health as n, ledger_history as lh
root = os.path.join(sys.argv[2], "held-ready")
def ledger(name, body):
    d = os.path.join(root, name); os.makedirs(d, exist_ok=True)
    if body is not None:
        open(os.path.join(d, "units.json"), "w").write(body)
    return d
empty = ledger("empty", json.dumps({"units": []}))
missing = ledger("missing", None)
corrupt = ledger("corrupt", "{")
ready = [{"id": "a", "stage": "ready-to-merge", "ci_held_sha": "x"}, {"id": "b", "stage": "ready-to-merge"}]
assert n.held_ready_pct([], lh.live_ledger_readable(empty)) == 0
assert n.status_of(n.held_ready_pct([], lh.live_ledger_readable(empty)), 20, 50, False) == "OK"
assert n.held_ready_pct(ready, lh.live_ledger_readable(empty)) == 50
for d in (missing, corrupt):
    assert n.held_ready_pct(lh.load_units(d), lh.live_ledger_readable(d)) is None, d
print("node_health held-ready percent: empty ready list is 0, unreadable ledger is NO-DATA: PASS")
CHECK

# scheduler.merge_pass_gap_min: minutes since the last merge pass, only while a unit the lane would take waits.
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'merge pass gap wrong'
import json, os, sys
from datetime import datetime, timezone
sys.path.insert(0, sys.argv[1]); import node_health as n
d = os.path.join(sys.argv[2], "merge-pass-gap"); os.makedirs(d, exist_ok=True)
now = datetime(2026, 10, 19, 12, 0, tzinfo=timezone.utc)
ep = lambda hhmm: str(int(datetime(2026, 10, 19, int(hhmm[:2]), int(hhmm[2:]), tzinfo=timezone.utc).timestamp()))
ready = {"id": "a", "stage": "ready-to-merge", "pr": 7, "lane": "pr"}
assert n.merge_pass_gap_min([], True, d, now) == 0          # nothing waits: no gap
assert n.merge_pass_gap_min([], False, d, now) is None      # ledger unreadable: NO-DATA
assert n.merge_pass_gap_min([ready], True, d, now) is None  # no pass recorded yet: NO-DATA, not a gap
open(os.path.join(d, ".merge-pass-epoch"), "w").write(ep("1135") + "\n")
assert n.merge_pass_gap_min([ready], True, d, now) == 25.0
assert n.status_of(25.0, 10, 30, False) == "WARN" and n.status_of(31, 10, 30, False) == "UNHEALTHY" and n.status_of(9.5, 10, 30, False) == "OK"
for skipped in ({"hold_handoff_waiting": True}, {"supervisor_owned": True}, {"lane": "direct-main"}, {"pr": None}):
    assert n.merge_pass_gap_min([{**ready, **skipped}], True, d, now) == 0, skipped   # the lane does not take these
assert n.merge_pass_gap_min([ready], True, d, datetime(2026, 10, 19, 11, 0, tzinfo=timezone.utc)) == 0.0  # a pass after the sample time never reads negative
print("node_health merge pass gap: waiting unit, skipped units, NO-DATA and bounds: PASS")
CHECK
jq -e '.metrics[] | select(.id == "scheduler.merge_pass_gap_min") | .healthy == 10 and .unhealthy == 30 and .source != ""' "$a/node-health.json" >/dev/null \
  || fail 'merge pass gap row lacks its bounds or source'

python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'review round or first-round rejection metrics are wrong'
import json, pathlib, sys
sys.path.insert(0, sys.argv[1]); import node_health as n, ledger_history as lh
now = n.ts("2026-11-28T12:00:00Z")
runtime = pathlib.Path(sys.argv[2]) / "review-rounds"
runtime.mkdir()
live = [
    {"id":"merged-reviewed", "history":[
        {"stage":"review-request-changes", "reason":"Evidence", "at":"2026-11-22T10:00:00Z"},
        {"stage":"review-approve", "at":"2026-11-22T11:00:00Z"},
        {"stage":"merged", "at":"2026-11-23T12:00:00Z"},
        {"stage":"review-request-changes", "reason":"Defect", "at":"2026-11-27T12:00:00Z"}]},
    {"id":"merged-unreviewed", "history":[{"stage":"merged", "at":"2026-11-26T12:00:00Z"}]},
    {"id":"first-format", "history":[{"stage":"review-request-changes", "reason":"Format", "at":"2026-11-27T10:00:00Z"}]},
    {"id":"first-scope", "history":[{"stage":"review-block", "reason":"Spec", "at":"2026-11-26T10:00:00Z"},
                                        {"stage":"review-request-changes", "reason":"Defect", "at":"2026-11-27T10:00:00Z"}]},
    {"id":"first-defect", "history":[{"stage":"review-request-changes", "reason":"Defect", "at":"2026-11-25T10:00:00Z"}]},
    {"id":"first-unknown", "history":[{"stage":"review-request-changes", "reason":"unknown", "at":"2026-11-24T10:00:00Z"}]},
    {"id":"first-legacy-unknown", "history":[{"stage":"review-request-changes", "at":"2026-11-23T10:00:00Z"}]},
    {"id":"first-approve", "history":[{"stage":"review-approve", "at":"2026-11-23T10:00:00Z"},
                                           {"stage":"review-request-changes", "reason":"Scope", "at":"2026-11-27T10:00:00Z"}]}
]
archived = [
    {"id":"merged-reviewed", "history":[{"stage":"merged", "at":"2026-11-22T12:00:00Z"}]},
    {"id":"merged-archived", "history":[{"stage":"review-approve", "at":"2026-11-24T10:00:00Z"},
                                            {"stage":"merged", "at":"2026-11-25T12:00:00Z"}]},
    {"id":"merged-old", "history":[{"stage":"review-request-changes", "reason":"Scope", "at":"2026-11-20T10:00:00Z"},
                                       {"stage":"merged", "at":"2026-11-20T12:00:00Z"}]}
]
(runtime / "units.json").write_text(json.dumps({"units":live}))
(runtime / "units-archive.json").write_text(json.dumps({"units":archived}))
units = lh.load_units(str(runtime))
result = n.delivery_metrics(units, [], [], [], [], now)
values, details = result["values"], result["details"]
assert values["review.rounds_per_merged"] == 1, values
assert values["review.first_round_rejections"] == 6, values
assert details["first_round_rejections"] == {"evidence":1, "format":1, "scope":1, "defect":1, "unknown":2}, details
print("node_health merged review rounds and first-round rejection causes: PASS")
CHECK

# Delivery metrics join only recorded issue -> unit -> PR -> merge -> release links.
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'delivery metrics join or percentiles are wrong'
import datetime as dt, json, os, pathlib, sys
sys.path.insert(0, sys.argv[1]); import node_health as n, ledger_history as lh
now = n.ts("2026-10-26T12:00:00Z")
runtime = pathlib.Path(sys.argv[2]) / "release-events"
(runtime / "alerts").mkdir(parents=True)
line = "[2026-10-26T11:59:00Z] release-closer: deployed=" + "a"*40 + " closed=[101, 102] awaiting-release=[]\n"
(runtime / "alerts" / "events.md").write_text(line)
(runtime / "scheduler.log").write_text(line)
assert lh.release_acceptances(str(runtime)) == [
    {"issue":101,"sha":"a"*40,"at":"2026-10-26T11:59:00Z"},
    {"issue":102,"sha":"a"*40,"at":"2026-10-26T11:59:00Z"}]
issues, prs, units, releases = [], [], [], []
latencies = [24, 48, 72, 96, 120, 240]
for offset, hours in enumerate(latencies, start=1):
    number, pr_number = 100 + offset, 200 + offset
    closed = now - dt.timedelta(days=2 + (offset % 4)) if offset < 6 else now - dt.timedelta(days=8)
    created = closed - dt.timedelta(hours=hours)
    approved_at = closed - dt.timedelta(hours=2)
    request_at = approved_at - dt.timedelta(days=1)
    merge_at = closed - dt.timedelta(hours=1)
    issues.append({"number": number, "createdAt": created.strftime("%Y-%m-%dT%H:%M:%SZ"),
                   "closedAt": closed.strftime("%Y-%m-%dT%H:%M:%SZ")})
    reviews = ([{"author":{"login":"example-maintainer"}, "state":"APPROVED",
                "submittedAt":approved_at.strftime("%Y-%m-%dT%H:%M:%SZ"), "body":""}] if offset == 1 else [])
    body, commits = "", []
    if offset == 2:
        commits = [{"commit":{"messageBody":"Co-Authored-By: Codex gpt-6-luna <noreply@openai.com>"}}]
        reviews = [{"author":{"login":"example-maintainer"}, "state":"APPROVED",
                    "submittedAt":(approved_at + dt.timedelta(minutes=20)).strftime("%Y-%m-%dT%H:%M:%SZ"), "body":""}]
    if offset == 3:
        reviews = [{"author":{"login":"example-maintainer"}, "state":"CHANGES_REQUESTED",
                    "submittedAt":(approved_at + dt.timedelta(minutes=20)).strftime("%Y-%m-%dT%H:%M:%SZ"), "body":"manual review"}]
    if offset == 4:
        reviews = [{"author":{"login":"reviewer"}, "state":"COMMENTED",
                    "submittedAt":approved_at.strftime("%Y-%m-%dT%H:%M:%SZ"), "body":"reviewed"}]
    if offset == 5:
        reviews = [{"author":{"login":"example-maintainer"}, "state":"APPROVED",
                    "submittedAt":approved_at.strftime("%Y-%m-%dT%H:%M:%SZ"), "body":"<!-- zf-agent-comment -->"}]
    merge_sha = f"{1000 + offset:040x}"
    prs.append({"number":pr_number, "mergedAt":merge_at.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "mergeCommit":{"oid":merge_sha}, "body":body, "commits":commits, "reviews":reviews})
    review_history = ([{"stage":"review-request-changes", "at":request_at.strftime("%Y-%m-%dT%H:%M:%SZ")},
                       {"stage":"review-approve", "at":approved_at.strftime("%Y-%m-%dT%H:%M:%SZ")}] if offset in (1, 3) else
                      [{"stage":"review-approve", "at":approved_at.strftime("%Y-%m-%dT%H:%M:%SZ")}])
    history = review_history + [{"stage":"merged", "at":merge_at.strftime("%Y-%m-%dT%H:%M:%SZ")}]
    unit = {"id":f"pr-{pr_number}", "issue":number, "pr":pr_number, "merge_sha":merge_sha,
            "stage":"merged", "history":history}
    if offset <= 3: unit["verified_by"] = ("evidence", "ci", "none")[offset - 1]
    units.append(unit)
    releases.append({"issue":number, "sha":f"{offset:040x}", "at":closed.strftime("%Y-%m-%dT%H:%M:%SZ")})
units.append({"id":"partial-land", "verified_by":"none", "history":[{"stage":"land-head-moved", "at":(now - dt.timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ")}]})
issues.append({"number":199, "createdAt":"2026-10-20T00:00:00Z", "closedAt":"2026-10-25T00:00:00Z"})
releases.append({"issue":199, "sha":"f"*40, "at":"2026-10-25T00:00:00Z"})
# A recorded PR number does not establish the merge edge if GitHub has a different merge commit.
issues.append({"number":198, "createdAt":"2026-10-20T00:00:00Z", "closedAt":"2026-10-25T00:00:00Z"})
units.append({"id":"pr-298", "issue":198, "pr":298, "merge_sha":"b"*40, "stage":"merged",
              "history":[{"stage":"review-approve", "at":"2026-10-24T22:00:00Z"},
                         {"stage":"merged", "at":"2026-10-24T23:00:00Z"}]})
prs.append({"number":298, "mergedAt":"2026-10-24T23:00:00Z", "mergeCommit":{"oid":"c"*40}, "reviews":[]})
releases.append({"issue":198, "sha":"f"*40, "at":"2026-10-25T00:00:00Z"})
incidents = [{"id":"incident-1", "date":"2026-10-25", "issue":101},
             {"id":"incident-2", "date":"2026-10-25", "issue":199},
             {"id":"incident-3", "date":"2026-10-25", "issue":777},
             {"id":"incident-old", "date":"2026-08-01"}]
result = n.delivery_metrics(units, issues, prs, releases, incidents, now, repo="example-maintainer/example-repo",
                            reverted_merge_times={f"{1001:040x}": n.ts("2026-10-25T10:00:00Z")})
values, details = result["values"], result["details"]
delivery_windows = n.metric_windows.delivery(n.delivery_metrics,
    (units, issues, prs, releases, incidents, now, "example-maintainer/example-repo",
     {f"{1001:040x}": n.ts("2026-10-25T10:00:00Z")}))
assert delivery_windows["delivery.issue_to_accept_p50_30d_hours"]["value_1h"] == 96, delivery_windows
assert delivery_windows["delivery.issue_to_accept_p50_30d_hours"]["short_window"] == "7d", delivery_windows
assert delivery_windows["delivery.issue_to_accept_p50_30d_hours"]["trend_1h"] is None, delivery_windows
# Lead time counts all 8 accepted issues, including the 2 whose join is broken: 24 48 72 96 120 120 120 240.
assert values["delivery.issue_to_accept_p50_30d_hours"] == 120, values
assert values["delivery.issue_to_accept_p95_30d_hours"] == 240, values
# 7 d window: 7 of the 8 accepted issues (the 240 h one was accepted 8 days ago): 24 48 72 96 120 120 120.
assert values["delivery.issue_to_accept_p50_7d_hours"] == 96 and values["delivery.issue_to_accept_p95_7d_hours"] == 120, values
assert details["accepted_units_7d"] == 7, details
assert values["delivery.revert_rate_30d_pct"] == 100 / 6, values
assert values["delivery.unverified_merge_30d_pct"] == 50 and details["stamped_merged_units_30d"] == 4 and details["unverified_merged_units_30d"] == 2, (values, details)
stamp_criteria = n.CRITERIA["delivery.unverified_merge_30d_pct"]
assert stamp_criteria[2:4] == (5, 20) and n.MEANING["delivery.unverified_merge_30d_pct"] and n.SOURCE["delivery.unverified_merge_30d_pct"]
assert values["delivery.incident_rate_30d_pct"] == 200 / 8, values
assert values["delivery.cycles_to_pass_30d"] == 9 / 7, values
assert values["delivery.approvals_per_merge_30d"] == 1, values
assert values["delivery.unlinked_units_30d"] == 2, values
assert values["delivery.unlinked_incidents_30d"] == 1, values
assert details["unlinked_incidents_30d"] == 1, details
assert details["accepted_units_30d"] == 8, details
acceptance = n.delivery_metrics(
    [{"id":"pr-201", "issue":101, "pr":201, "merge_sha":"a"*40,
      "history":[{"stage":"merged", "at":"2026-10-24T20:00:00Z"}]}],
    [{"number":101, "createdAt":"2026-10-20T00:00:00Z", "closedAt":"2026-10-24T21:00:00Z"}],
    [{"number":201, "mergedAt":"2026-10-24T20:00:00Z", "mergeCommit":{"oid":"a"*40}, "reviews":[]}],
    [{"issue":101, "sha":"b"*40, "at":"2026-10-25T00:00:00Z"}], [], now)
assert acceptance["values"]["delivery.issue_to_accept_p50_30d_hours"] == 120, acceptance
assert acceptance["values"]["delivery.unverified_merge_30d_pct"] is None and acceptance["details"]["stamped_merged_units_30d"] == 0, acceptance
# Merge-based rate: a merged unit reverted on main with no release acceptance counts; the acceptance rate stays NO-DATA.
merge_units = [{"id":f"m-{i}", "merge_sha":f"{2000+i:040x}", "history":[{"stage":"merged", "at":"2026-10-24T20:00:00Z"}]} for i in range(3)]
merge_revert = n.delivery_metrics(merge_units, [], [], [], [], now, repo="example-maintainer/example-repo",
    reverted_merge_times={f"{2001:040x}": n.ts("2026-10-24T22:00:00Z")}, reverted_revert_shas={f"{2001:040x}": "e"*40})
assert round(merge_revert["values"]["delivery.merge_revert_rate_30d_pct"], 1) == 33.3, merge_revert
assert merge_revert["details"]["merge_reverted_units_30d"] == [{"unit":"m-1", "merge_sha":f"{2001:040x}", "revert_sha":"e"*40}], merge_revert
assert merge_revert["values"]["delivery.revert_rate_30d_pct"] is None, merge_revert
# An older unit with no issue field joins by its branch agent/issue-N.
by_branch = n.delivery_metrics(
    [{"id":"pr-201", "pr":201, "branch":"agent/issue-101", "merge_sha":"a"*40,
      "history":[{"stage":"merged", "at":"2026-10-24T20:00:00Z"}]}],
    [{"number":101, "createdAt":"2026-10-20T00:00:00Z", "closedAt":"2026-10-24T21:00:00Z"}],
    [{"number":201, "mergedAt":"2026-10-24T20:00:00Z", "mergeCommit":{"oid":"a"*40}, "reviews":[]}],
    [{"issue":101, "sha":"b"*40, "at":"2026-10-25T00:00:00Z"}], [], now)
assert by_branch["values"]["delivery.unlinked_units_30d"] == 0, by_branch
# A missing terminal history event must not defeat the exact PR merge timestamp and SHA.
recovered = n.delivery_metrics(
    [{"id":"issue-197", "issue":197, "pr":297, "merge_sha":"d"*40, "stage":"merged",
      "history":[{"stage":"merge-issued", "at":"2026-10-24T20:00:00Z"}]}],
    [{"number":197, "createdAt":"2026-10-20T00:00:00Z"}],
    [{"number":297, "mergedAt":"2026-10-24T20:00:00Z", "mergeCommit":{"oid":"d"*40}}],
    [{"issue":197, "sha":"e"*40, "at":"2026-10-25T00:00:00Z"}], [], now)
assert recovered["values"]["delivery.unlinked_units_30d"] == 0, recovered
# An accepted issue whose unit left the ledger still counts for lead time; it only raises unlinked_units.
unitless = n.delivery_metrics(
    [{"id":"pr-201", "issue":101, "pr":201, "merge_sha":"a"*40,
      "history":[{"stage":"merged", "at":"2026-10-24T20:00:00Z"}]}],
    [{"number":101, "createdAt":"2026-10-20T00:00:00Z"}, {"number":102, "createdAt":"2026-10-24T00:00:00Z"}],
    [{"number":201, "mergedAt":"2026-10-24T20:00:00Z", "mergeCommit":{"oid":"a"*40}}],
    [{"issue":101, "sha":"b"*40, "at":"2026-10-25T00:00:00Z"}, {"issue":102, "sha":"b"*40, "at":"2026-10-25T00:00:00Z"}], [], now)
assert unitless["values"]["delivery.issue_to_accept_p50_30d_hours"] == 24, unitless
assert unitless["values"]["delivery.issue_to_accept_p95_30d_hours"] == 120 and unitless["values"]["delivery.unlinked_units_30d"] == 1, unitless
gh_bin = pathlib.Path(sys.argv[2]) / "delivery-gh"
gh_bin.mkdir()
gh = gh_bin / "gh"
gh.write_text("""#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
if args[:2] == ["api", "graphql"]:
    print(json.dumps({"data":{"search":{"pageInfo":{"hasNextPage":False,"endCursor":None},"nodes":[]}}}))
elif args[:2] in (["issue", "list"], ["pr", "list"]):
    print("[]")
elif args[:3] == ["issue", "view", "101"]:
    print(json.dumps({"number":101,"createdAt":"2026-09-01T00:00:00Z","closedAt":"2026-09-02T00:00:00Z"}))
elif args[:3] == ["pr", "view", "201"]:
    print(json.dumps({"number":201,"mergedAt":"2026-10-24T20:00:00Z","mergeCommit":{"oid":"a"*40},"reviews":[],"body":"","commits":[]}))
else:
    raise SystemExit("unexpected fake gh command: " + " ".join(args))
""")
gh.chmod(0o755)
os.environ["PATH"] = str(gh_bin) + os.pathsep + os.environ["PATH"]
old_closed_issue = [{"id":"pr-201", "issue":101, "pr":201, "merge_sha":"a"*40,
                     "history":[{"stage":"merged", "at":"2026-10-24T20:00:00Z"}]}]
release = [{"issue":101, "sha":"b"*40, "at":"2026-10-25T00:00:00Z"}]
issue_rows, pr_rows = n.gh_delivery_rows("example-maintainer/example-repo", now, old_closed_issue, release)
fetched = n.delivery_metrics(old_closed_issue, issue_rows, pr_rows, release, [], now)
assert fetched["values"]["delivery.issue_to_accept_p50_30d_hours"] == 1296, fetched
# The join already recognizes an older unit by its issue branch; its PR fetch must use that same exact issue edge.
branch_only_unit = [{"id":"pr-201", "pr":201, "branch":"agent/issue-101", "merge_sha":"a"*40,
                    "history":[{"stage":"merged", "at":"2026-10-24T20:00:00Z"}]}]
issue_rows, pr_rows = n.gh_delivery_rows("example-maintainer/example-repo", now, branch_only_unit, release)
branch_fetched = n.delivery_metrics(branch_only_unit, issue_rows, pr_rows, release, [], now)
assert branch_fetched["values"]["delivery.unlinked_units_30d"] == 0, branch_fetched
concurrent_bin = pathlib.Path(sys.argv[2]) / "delivery-concurrency-gh"
concurrent_bin.mkdir()
concurrency_state = pathlib.Path(sys.argv[2]) / "delivery-concurrency.json"
concurrency_state.write_text('{"active":0,"peak":0}')
gh = concurrent_bin / "gh"
gh.write_text("""#!/usr/bin/env python3
import fcntl, json, os, sys, time
state_path = os.environ["DELIVERY_CONCURRENCY_STATE"]
def change_active(delta):
    with open(state_path, "r+") as state_file:
        fcntl.flock(state_file, fcntl.LOCK_EX)
        state = json.load(state_file)
        state["active"] += delta
        state["peak"] = max(state["peak"], state["active"])
        state_file.seek(0); state_file.truncate(); json.dump(state, state_file); state_file.flush()
        fcntl.flock(state_file, fcntl.LOCK_UN)
args = sys.argv[1:]
change_active(1)
try:
    time.sleep(0.1)
    if args[:2] == ["api", "graphql"]:
        print(json.dumps({"data":{"search":{"pageInfo":{"hasNextPage":False,"endCursor":None},"nodes":[]}}}))
    elif args[:2] in (["issue", "list"], ["pr", "list"]):
        print("[]")
    elif args[:2] == ["issue", "view"]:
        number = int(args[2])
        print(json.dumps({"number":number,"createdAt":"2026-09-01T00:00:00Z"}))
    elif args[:2] == ["pr", "view"]:
        number = int(args[2])
        print(json.dumps({"number":number,"mergedAt":"2026-10-24T20:00:00Z",
                          "mergeCommit":{"oid":f"{number:040x}"},"reviews":[],"body":"","commits":[]}))
    else:
        raise SystemExit("unexpected fake gh command: " + " ".join(args))
finally:
    change_active(-1)
""")
gh.chmod(0o755)
os.environ["PATH"] = str(concurrent_bin) + os.pathsep + os.environ["PATH"]
os.environ["DELIVERY_CONCURRENCY_STATE"] = str(concurrency_state)
accepted_at = "2026-10-25T00:00:00Z"
parallel_units = [{"issue":number,"pr":number + 100,"merge_sha":f"{number + 100:040x}"}
                  for number in range(301, 311)]
parallel_releases = [{"issue":unit["issue"],"at":accepted_at} for unit in parallel_units]
issue_rows, pr_rows = n.gh_delivery_rows("example-maintainer/example-repo", now, parallel_units, parallel_releases)
peak = json.loads(concurrency_state.read_text())["peak"]
assert len(issue_rows) == len(pr_rows) == 10, (issue_rows, pr_rows)
assert 2 <= peak <= 8, peak
print("node_health bounded GitHub lookup fan-out: PASS")
unavailable_bin = pathlib.Path(sys.argv[2]) / "delivery-unavailable-gh"
unavailable_bin.mkdir()
gh = unavailable_bin / "gh"
gh.write_text("""#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
if args[:2] == ["api", "graphql"]:
    print(json.dumps({"data":{"search":{"pageInfo":{"hasNextPage":False,"endCursor":None},"nodes":[]}}}))
elif args[:2] in (["issue", "list"], ["pr", "list"]):
    print("[]")
elif args[:2] == ["issue", "view"]:
    raise SystemExit(1)
elif args[:2] == ["pr", "view"]:
    number = int(args[2])
    print(json.dumps({"number":number,"mergedAt":"2026-10-24T20:00:00Z",
                      "mergeCommit":{"oid":f"{number:040x}"},"reviews":[],"body":"","commits":[]}))
else:
    raise SystemExit("unexpected fake gh command: " + " ".join(args))
""")
gh.chmod(0o755)
os.environ["PATH"] = str(unavailable_bin) + os.pathsep + os.environ["PATH"]
unknown_issues, available_prs = n.gh_delivery_rows(
    "example-maintainer/example-repo", now, [{"issue":999,"pr":299}], [{"issue":999,"at":accepted_at}])
assert unknown_issues is None and [row["number"] for row in available_prs] == [299], (unknown_issues, available_prs)
print("node_health unavailable GitHub source stays unknown: PASS")
print("node_health delivery joins and percentiles: PASS")
CHECK

# 空接受集：30 天内没有观察到任何发布验收时，具名事故是否未关联是未知（NO-DATA），
# 不能把每条具名事故都算成未关联。
python3 - "$script_dir" <<'CHECK' || fail 'empty accepted set must report unlinked incidents as unknown, not a count'
import sys
sys.path.insert(0, sys.argv[1]); import node_health as n
now = n.ts("2026-10-26T12:00:00Z")
incidents = [{"id":"incident-1", "date":"2026-10-25", "issue":101},
             {"id":"incident-2", "date":"2026-10-25", "what_happened":"incident named Issues #102"}]
unknown = n.delivery_metrics([], [], [], [], incidents, now)
assert unknown["values"]["delivery.unlinked_incidents_30d"] is None, unknown["values"]
assert unknown["details"]["unlinked_incidents_30d"] is None, unknown["details"]
assert unknown["details"]["incident_records_30d"] == 2, unknown["details"]
assert unknown["details"]["incident_unreferenced_30d"] == 0, unknown["details"]
known = n.delivery_metrics([], [], [], [{"issue":101, "sha":"a"*40, "at":"2026-10-25T00:00:00Z"}],
                           incidents, now)
assert known["values"]["delivery.unlinked_incidents_30d"] == 1, known["values"]
print("node_health empty accepted set reports unknown unlinked incidents: PASS")
CHECK

# 事故率分子是被事故点名的接受单元数（上限 100%），而不是事故记录数；线上事故读负责人邮件账本。
python3 - "$script_dir" <<'CHECK' || fail 'incident rate must count accepted issues named by a production incident, from the owner ledger'
import json, os, sys, tempfile
sys.path.insert(0, sys.argv[1]); import node_health as n
now = n.ts("2026-10-26T12:00:00Z")
incidents = [{"id":f"i{k}", "date":"2026-10-25", "issue":101} for k in range(5)]
rows = n.delivery_metrics([], [], [], [{"issue":101, "sha":"a"*40, "at":"2026-10-25T00:00:00Z"}], incidents, now)
assert rows["values"]["delivery.incident_rate_30d_pct"] == 100, rows["values"]
assert rows["values"]["delivery.unlinked_incidents_30d"] == 0, rows["values"]
home = tempfile.mkdtemp(); os.makedirs(os.path.join(home, "night"))
assert n.load_prod_incidents(home) is None
json.dump({"incidents":[{"issue":"4061", "opened_at":"1793000000"}, {"opened_at":1793000000}]},
          open(os.path.join(home, "night", "founder-health-mail.json"), "w"))
assert n.load_prod_incidents(home) is None  # alert log missing: unknown, not a partial count
os.makedirs(os.path.join(home, "logs"))
open(os.path.join(home, "logs", "head-watch.alerts"), "w").write(
    "2026-10-25T01:00:00Z PROD-DB-TIMEOUT postgres-statement-time\n2026-10-25T01:10:00Z PROD-DB-TIMEOUT postgres-statement-time\n"
    "2026-10-25T01:50:00Z MAIN-CI-RED other\n2026-10-25T03:00:00Z PROD-DB-TIMEOUT x\n")
got = n.load_prod_incidents(home)
assert [row["issue"] for row in got[:2]] == ["4061", None] and got[0]["date"] == "2026-10-26", got
assert [row.get("date") for row in got[2:]] == ["2026-10-25", "2026-10-25"], got  # 3 alerts, 2 episodes
# Alerts name no issue: they are unlinked and never part of the rate (only 4061, accepted, is); no-issue ledger row + 2 episodes = 3.
mixed = n.delivery_metrics([], [], [], [{"issue":4061, "sha":"a"*40, "at":"2026-10-25T00:00:00Z"}], got, now)
assert mixed["values"]["delivery.incident_rate_30d_pct"] == 100 and mixed["values"]["delivery.unlinked_incidents_30d"] == 3, mixed["values"]
print("node_health incident rate counts named accepted issues: PASS")
CHECK

# --- 流动指标（#4366）：fixture 账本算数值；阈值内不发事件，越限每个指标只发一次 ---
fsup="$test_env_root/flow-sup"; fa="$fsup/autopi"; mkdir -p "$fa" "$fsup"
noaudit="$test_env_root/no-audit.jsonl"
cat > "$fa/units.json" <<'JSON'
{"units":[
 {"id":"pr-21","stage":"landed","history":[{"stage":"created","at":"2026-10-19T07:30:00Z"},{"stage":"landed","at":"2026-10-19T08:00:00Z"}]},
 {"id":"pr-22","stage":"merged","history":[{"stage":"created","at":"2026-10-19T09:00:00Z"},{"stage":"merged","at":"2026-10-19T11:00:00Z"}]},
 {"id":"pr-25","stage":"merged","history":[{"stage":"created","at":"2026-10-19T06:00:00Z"},{"stage":"merged","at":"2026-10-19T07:30:00Z"}]},
 {"id":"pr-23","stage":"ready-to-merge","history":[{"stage":"created","at":"2026-10-19T06:30:00Z"},{"stage":"review-approve","at":"2026-10-19T11:50:00Z"}]},
 {"id":"pr-24","stage":"implement","history":[{"stage":"created","at":"2026-10-18T22:00:00Z"},{"stage":"implement-started","at":"2026-10-18T23:00:00Z"}]},
 {"id":"pr-26","stage":"repair-pending","history":[{"stage":"created","at":"2026-10-19T06:00:00Z"},{"stage":"review-request-changes","at":"2026-10-19T07:50:00Z"}]},
 {"id":"pr-27","stage":"repair-pending","history":[{"stage":"created","at":"2026-10-19T06:00:00Z"},{"stage":"review-request-changes","at":"2026-10-19T10:00:00Z"}]},
 {"id":"pr-28","stage":"blocked-external","blocked_on":25,"history":[{"stage":"blocked-on","at":"2026-10-10T00:00:00Z"}]},
 {"id":"pr-29","stage":"parked","history":[{"stage":"supervisor-budget-park","at":"2026-10-11T00:00:00Z"}]}
]}
JSON
python3 - "$fa/units.json" <<'PY'
import json, sys
path=sys.argv[1]; doc=json.load(open(path))
doc["units"].extend({"id":f"wait-{i}","stage":"blocked-external","blocked_on":25,"history":[{"stage":"blocked-on","at":"2026-10-10T18:00:00Z"}]} for i in range(8))
doc["units"].append({"id":"recut-30","stage":"blocked-external","size_recut_pending":True,"history":[{"stage":"size-recut","at":"2026-10-16T12:00:00Z"}]})
json.dump(doc,open(path,"w"))
PY
printf '[2026-10-19T09:00:00Z] dispatch mode=fresh pid=1 type=repair unit=pr-26\n[2026-10-19T11:00:00Z] dispatch mode=fresh pid=2 type=repair unit=pr-27\n' > "$fa/scheduler.log"
flowrun() { # <runtime-dir> <extra-args...> —— 统一窗口与固定 now
  local rt="$1"; shift
  PATH="$test_env_root/bin:$PATH" python3 "$script_dir/health-live-fixture.py" node_health --runtime "$rt" --audit "$noaudit" \
    --main-red-dir "$rt/main-red" --hours 5 --now 2026-10-19T12:00:00Z "$@"
}
# 返工等待：pr-26 07:50→09:00 派出，全程无 repair worker 在跑 = 70 min 空转；
# pr-27 10:00→11:00 派出，其中 10:20–10:40 有 repair 在跑 = 40 min 空转；合计 110 min。
wrun() { local start="2026-10-19T${2}:00Z" log="$fsup/$1.worker.log"; printf 'codex\ntokens used\n1000\ndone\n' > "$log"
  touch -d "$(date -u -d "$start + $3 minutes" +%Y-%m-%dT%H:%M:%SZ)" "$log"; }
wrun impl-pr-26-fix-20261019T090000Z 09:00 30
wrun impl-pr-27-fix-20261019T102000Z 10:20 20
mkdir -p "$fa/main-red"
printf '{"red_sha":"%s","status":"flaky","created_at":"2026-10-19T08:00:00Z","updated_at":"2026-10-19T08:40:00Z"}' "$(printf 'a%.0s' {1..40})" > "$fa/main-red/$(printf 'a%.0s' {1..40}).json"
printf '{"red_sha":"%s","status":"bisecting","created_at":"2026-10-19T09:00:00Z","updated_at":"2026-10-19T09:30:00Z"}' "$(printf 'b%.0s' {1..40})" > "$fa/main-red/$(printf 'b%.0s' {1..40}).json"
printf '{"red_sha":"%s","status":"reverted","created_at":"2026-10-18T20:00:00Z","updated_at":"2026-10-18T21:00:00Z"}' "$(printf 'c%.0s' {1..40})" > "$fa/main-red/$(printf 'c%.0s' {1..40}).json"
printf '{"red_sha":"%s","status":"flaky","created_at":"2026-10-19T09:30:00Z","updated_at":"2026-10-19T10:30:00Z"}' "$(printf 'd%.0s' {1..40})" > "$fa/main-red/$(printf 'd%.0s' {1..40}).json" # overlaps the open bisecting session: counts once
printf '{"red_sha":"%s","status":"rerun-requested","created_at":"2026-10-19T05:00:00Z","updated_at":"2026-10-19T05:30:00Z"}' "$(printf 'e%.0s' {1..40})" > "$fa/main-red/$(printf 'e%.0s' {1..40}).json" # open and idle over 6 h: ends at its last transition, never counts to now
printf '{"red_sha":"%s","status":"recovered","created_at":"2026-10-19T06:30:00Z","updated_at":"2026-10-19T07:30:00Z"}' "$(printf 'f%.0s' {1..40})" > "$fa/main-red/$(printf 'f%.0s' {1..40}).json" # closed on green: counts only 07:00-07:30 of the window
printf 'not json' > "$fa/main-red/stale.json.tmp"
flowrun "$fa" --json "$fa/node-health.json" >/dev/null
flowval() { jq -r --arg id "$1" '.metrics[] | select(.id == $id) | "\(.value) \(.status)"' "$fa/node-health.json"; }
[[ "$(flowval flow.merge_rate_per_hour)" == "0.125 UNHEALTHY" ]] || fail "merge rate wrong: $(flowval flow.merge_rate_per_hour)（3 merged / 24h，有积压）"
[[ "$(flowval flow.in_out_imbalance)" == "1 OK" ]] || fail "in/out imbalance wrong: $(flowval flow.in_out_imbalance)（entered 2, merged 3）"
[[ "$(flowval flow.wip_age_stage_p90_hours)" == "13.0 UNHEALTHY" ]] || fail "wip stage age/sample guard wrong: $(flowval flow.wip_age_stage_p90_hours)"
[[ "$(flowval flow.slot_idle_hours)" == "1.83 UNHEALTHY" ]] || fail "slot idle wrong: $(flowval flow.slot_idle_hours)"
[[ "$(flowval flow.main_red_hours)" == "4.17 UNHEALTHY" ]] || fail "main-red hours wrong: $(flowval flow.main_red_hours)（flaky 0.67 + recovered 0.5 + 未终结 3.0，与未终结重叠的 flaky 只算一次，窗口外 reverted 不算，空闲超 6 小时的未终结只算到最后一次转移）"
jq -e '.flow.entered == 2 and .flow.merged == 3
  and (.flow.wip_age[] | select(.stage == "implement") | .count == 1 and .p90_hours == 13)
  and (.flow.wip_age[] | select(.stage == "ready-to-merge") | .p90_hours == 0.2)
  and (.flow.wip_age[] | select(.stage == "blocked-external") | .waiting == true and .p90_hours == 210)
  and (.flow.wip_age[] | select(.stage == "parked") | .waiting == true and .p90_hours == 204)
  and .flow.wait_by_cause.predecessor.stage == "blocked-external"
  and .flow.wait_by_cause.predecessor.count == 9
  and .flow.wait_by_cause.predecessor.p90_hours == 210
  and .flow.wait_by_cause.park.stage == "parked"
  and .flow.wait_by_cause.park.count == 1
  and .flow.wait_by_cause.park.p90_hours == 204
  and (.flow.wip_age[] | select(.stage == "implement") | .waiting == false)' \
  "$fa/node-health.json" >/dev/null || fail "flow details wrong: $(jq -c .flow "$fa/node-health.json")"
# 等待阶段单独成行：计数 = blocked-external + parked 的单数，p90 落在两阶段最老的单之间（指标行不进最差阶段）。
[[ "$(flowval flow.wait_stage_units)" == "$(jq -r '[.flow.wip_age[] | select(.waiting) | .count] | add' "$fa/node-health.json") OK" ]] \
  || fail "waiting unit count wrong: $(flowval flow.wait_stage_units) vs $(jq -c '[.flow.wip_age[] | select(.waiting)]' "$fa/node-health.json")"
[[ "$(flowval flow.wait_stage_p90_hours)" == "210.0 UNHEALTHY" ]] \
  || fail "waiting age p90/sample guard wrong: $(flowval flow.wait_stage_p90_hours)"
# Queue row 78: score the oldest open ready-for-agent issue not yet started and the oldest current supervisor-review unit.
ages="$test_env_root/oldest-ages"; mkdir -p "$ages"
cache_at="$(date -u -d '2026-10-19T12:00:00Z' +%s)"
age_candidate() { # number createdAt label state -> intake cache row
  local number="$1" created="$2" label="$3" state="${4:-OPEN}" issue labels
  issue="$(jq -cn --argjson number "$number" --arg createdAt "$created" --arg label "$label" --arg state "$state" \
    '{number:$number,createdAt:$createdAt,state:$state,labels:[{name:$label}]}')"
  labels="$(jq -cn --arg label "$label" '[$label]')"
  printf '%s\tpr\tfixture\t%s\t%s\n' "$number" "$labels" "$(printf '%s' "$issue" | base64 -w0)"
}
write_age_fixture() { # ready-createdAt review-entered-at
  local ready_at="$1" review_at="$2"
  printf '{"units":[{"id":"issue-5302","issue":5302,"stage":"implement-pending","history":[{"stage":"write-start","work_type":"implement","at":"2026-10-18T00:00:00Z"}]},{"id":"issue-5389","issue":5389,"stage":"supervisor-review","history":[{"stage":"review-request-changes","at":"2026-10-18T20:00:00Z"},{"stage":"supervisor-escalated","at":"%s"}]}]}\n' "$review_at" > "$ages/units.json"
  jq -cn --argjson at "$cache_at" --arg rows "$(
    age_candidate 5301 "$ready_at" ready-for-agent
    age_candidate 5302 2026-10-16T00:00:00Z ready-for-agent
    age_candidate 5303 2026-10-15T00:00:00Z bug
    age_candidate 5304 2026-10-14T00:00:00Z ready-for-agent CLOSED
  )" '{schema:4,created_at:$at,rows:$rows}' > "$ages/intake-candidates.json"
}
write_age_fixture 2026-10-18T06:00:00Z 2026-10-18T21:30:00Z
flowrun "$ages" --json "$ages/node-health.json" >/dev/null
ageval() { jq -r --arg id "$1" '.metrics[] | select(.id == $id) | "\(.value) \(.status)"' "$ages/node-health.json"; }
[[ "$(ageval intake.oldest_never_started_rfa_hours)" == "30.0 UNHEALTHY" ]] \
  || fail "stale never-started ready-for-agent age wrong: $(ageval intake.oldest_never_started_rfa_hours)"
[[ "$(ageval supervisor.oldest_review_hours)" == "14.5 UNHEALTHY" ]] \
  || fail "stale supervisor-review age wrong: $(ageval supervisor.oldest_review_hours)"
jq -e '[.metrics[] | select(.id == "intake.oldest_never_started_rfa_hours")][0].node == "intake"
  and [.metrics[] | select(.id == "supervisor.oldest_review_hours")][0].node == "supervisor"' "$ages/node-health.json" >/dev/null \
  || fail 'new age metrics did not name their owners'
write_age_fixture 2026-10-19T02:00:00Z 2026-10-19T09:00:00Z
flowrun "$ages" --json "$ages/node-health.json" >/dev/null
[[ "$(ageval intake.oldest_never_started_rfa_hours)" == "10.0 OK" ]] \
  || fail "fresh never-started ready-for-agent age wrong: $(ageval intake.oldest_never_started_rfa_hours)"
[[ "$(ageval supervisor.oldest_review_hours)" == "3.0 OK" ]] \
  || fail "fresh supervisor-review age wrong: $(ageval supervisor.oldest_review_hours)"
missing="$test_env_root/missing-ages"; mkdir -p "$missing"
flowrun "$missing" --json "$missing/node-health.json" >/dev/null
jq -e '([.metrics[] | select(.id == "intake.oldest_never_started_rfa_hours")][0] | .value == null and .status == "NO-DATA")
  and ([.metrics[] | select(.id == "supervisor.oldest_review_hours")][0] | .value == null and .status == "NO-DATA")' "$missing/node-health.json" >/dev/null \
  || fail "missing age inputs must be NO-DATA, not zero: $(jq -c '[.metrics[] | select(.id | endswith("oldest_review_hours") or endswith("oldest_never_started_rfa_hours"))]' "$missing/node-health.json")"
python3 - "$script_dir" "$ages" "$cache_at" <<'PY'
import datetime, json, os, sys
sys.path.insert(0, sys.argv[1])
import flow_unstarted_health as health
runtime = sys.argv[2]
now = datetime.datetime.fromtimestamp(int(sys.argv[3]), datetime.timezone.utc)
json.dump({"schema": 4, "created_at": int(sys.argv[3]), "rows": ""}, open(os.path.join(runtime, "intake-candidates.json"), "w"))
json.dump({"units": []}, open(os.path.join(runtime, "units.json"), "w"))
assert health.oldest_ready_age(runtime, [], now, True) == 0.0
assert health.oldest_review_age([], now, True) == 0.0
PY
# 无积压（全部终态且在窗口前）：合入速率不计值，不读成 0
ssup="$test_env_root/starve-sup"; sa="$ssup/autopi"; mkdir -p "$sa" "$ssup"
printf '{"units":[{"id":"pr-31","stage":"merged","history":[{"stage":"created","at":"2026-10-18T10:00:00Z"},{"stage":"merged","at":"2026-10-18T11:00:00Z"}]}]}' > "$sa/units.json"
out="$(flowrun "$sa")"
grep -F 'measured 3/h healthy standard' <<<"$out" | grep -Eq ' - +>=3\.0 .*NO-DATA$' || fail "starved queue must show no value, not 0: $(grep -F 'measured 3/h healthy standard' <<<"$out")"
# 阈值内（157 单 / 24h = 6.54/h，超过配置的 3/h 健康线）：全 OK，且不发事件
rsup="$test_env_root/rate-sup"; ra="$rsup/autopi"; mkdir -p "$ra" "$rsup"
python3 - "$ra" <<'PY'
import json, sys
units = [{"id": f"pr-{i}", "stage": "merged",
          "history": [{"stage": "created", "at": "2026-10-19T08:00:00Z"},
                      {"stage": "merged", "at": "2026-10-19T09:00:00Z"}]} for i in range(100, 257)]
json.dump({"units": units}, open(sys.argv[1] + "/units.json", "w"))
PY
flowrun "$ra" --json "$ra/node-health.json" >/dev/null
jq -e '.metrics[] | select(.id == "flow.merge_rate_per_hour") | .value > 3 and .status == "OK"' "$ra/node-health.json" >/dev/null \
  || fail "healthy merge rate wrong: $(jq '.metrics[] | select(.id == "flow.merge_rate_per_hour")' "$ra/node-health.json")"
# 事件：越限每个 flow 指标只发一条；同一越限期内重跑不再发；恢复清记录；再越限重新可发
inbox="$AGENT_HOME/supervisor-inbox"
state_file="$fa/flow-inbox-state.json"
rm -f "$inbox" "$state_file" "$AGENT_HOME"/logs/supervisor-alert-seen-*.tsv
flowrun "$fa" --inbox >/dev/null
flowlines() { grep -c 'flow metric=flow\.' "$inbox" 2>/dev/null || printf '0\n'; }
# Three flow rows plus both over-bound p90 ages are unhealthy, including the low-sample non-waiting row.
[[ "$(flowlines)" == 5 ]] || fail "expected one inbox event per unhealthy flow metric, got $(flowlines): $(cat "$inbox" 2>/dev/null)"
grep -Fq 'flow metric=flow.merge_rate_per_hour status=UNHEALTHY value=0.1' "$inbox" || fail "inbox event lacks metric id and value: $(cat "$inbox")"
grep -Fq 'flow metric=flow.wip_age_stage_p90_hours status=UNHEALTHY value=13.0' "$inbox" || fail "low-sample flow breach did not reach inbox: $(cat "$inbox")"
flowrun "$fa" --inbox >/dev/null
[[ "$(flowlines)" == 5 ]] || fail "same unhealthy episode emitted again: $(flowlines)"
# 恢复：同一 runtime 换回健康账本（无越限 flow 指标）→ 越限记录清空，不再发事件
mv "$fa/units.json" "$fa/units.busy.json"
mv "$fa/main-red" "$fa/main-red.busy"
cp "$ra/units.json" "$fa/units.json"
flowrun "$fa" --inbox >/dev/null
jq -e 'length == 0' "$state_file" >/dev/null || fail "recovered metrics still recorded as alerted: $(cat "$state_file")"
[[ "$(flowlines)" == 5 ]] || fail "healthy run emitted events: $(flowlines)"
# 再越限：恢复后状态已重新武装；lib.sh 的同文去重按天滚动（supervisor-alert-seen-<day>.tsv），跨天后可重发
rm -f "$fa/units.json"; mv "$fa/units.busy.json" "$fa/units.json"; mv "$fa/main-red.busy" "$fa/main-red"
rm -f "$AGENT_HOME"/logs/supervisor-alert-seen-*.tsv
flowrun "$fa" --inbox >/dev/null
[[ "$(flowlines)" == 10 ]] || fail "re-armed crossing did not emit again after recovery: $(flowlines)"

# --- 线级 hold：release_train.enabled=false 或有效 PAUSE 是把整条线停住的 hold，和 issue 级 hold
# （hold_issue 的 --holder/--release/--expires）欠同样的元数据。缺 owner、缺到期或已过期计入
# holds.line_violations（健康 0，异常 ≥1）；过期不自动恢复，只每天告警一次（events.md + supervisor inbox）。 ---
lhsup="$test_env_root/line-hold-sup"; lha="$lhsup/autopi"; mkdir -p "$lha/alerts" "$lhsup"
mv "$AGENT_HOME/PAUSE.suite" "$AGENT_HOME/PAUSE"
lhval() { # <config-json> → metric value and status（固定 now，PAUSE 用套件级 fixture）
  printf '%s' "$1" > "$lha/config.json"
  PATH="$test_env_root/bin:$PATH" python3 "$script_dir/health-live-fixture.py" node_health --runtime "$lha" --audit "$noaudit" \
    --hours 5 --now 2026-10-19T12:00:00Z --json "$lha/node-health.json" >/dev/null
  jq -r --arg id holds.line_violations '.metrics[] | select(.id == $id) | "\(.value) \(.status)"' "$lha/node-health.json"
}
[[ "$(lhval '{"release_train":{"enabled":true}}')" == "0 OK" ]] || fail "enabled train is not a hold: $(lhval '{"release_train":{"enabled":true}}')"
[[ "$(lhval '{"release_train":{"enabled":false}}')" == "1 UNHEALTHY" ]] \
  || fail "disabled train without hold metadata must be one violation: $(lhval '{"release_train":{"enabled":false}}')"
[[ "$(lhval '{"release_train":{"enabled":false,"hold":{"owner":"ops","reason":"demo","expires_at":"2026-10-20T12:00:00Z"}}}')" == "0 OK" ]] \
  || fail "disabled train with owner and future expiry is held on purpose: $(lhval '{"release_train":{"enabled":false,"hold":{"owner":"ops","reason":"demo","expires_at":"2026-10-20T12:00:00Z"}}}')"
[[ "$(lhval '{"release_train":{"enabled":false,"hold":{"owner":"ops","reason":"demo","expires_at":"2026-10-19T06:00:00Z"}}}')" == "1 UNHEALTHY" ]] \
  || fail "expired hold metadata is a violation: $(lhval '{"release_train":{"enabled":false,"hold":{"owner":"ops","reason":"demo","expires_at":"2026-10-19T06:00:00Z"}}}')"
[[ "$(lhval '{"release_train":{"enabled":false,"hold":{"reason":"demo","expires_at":"2026-10-20T12:00:00Z"}}}')" == "1 UNHEALTHY" ]] \
  || fail "hold without owner is a violation: $(lhval '{"release_train":{"enabled":false,"hold":{"reason":"demo","expires_at":"2026-10-20T12:00:00Z"}}}')"
# PAUSE：纯文本 = 没有 owner，算违规；JSON 的 owner/expires_at 可选，缺了或过期算违规；
# 空/坏 JSON 的 PAUSE 两条流水线都不理会（manual_pause_is_valid 拒绝），不算 hold
lhpause() { # <pause-contents|-> → metric value and status（config 不停线）
  local pause_home="$lhsup/agent-home"; mkdir -p "$pause_home"
  if [[ "$1" == - ]]; then rm -f "$pause_home/PAUSE"; else printf '%s\n' "$1" > "$pause_home/PAUSE"; fi
  printf '%s' '{"release_train":{"enabled":true}}' > "$lha/config.json"
  AGENT_HOME="$pause_home" PATH="$test_env_root/bin:$PATH" \
    python3 "$script_dir/health-live-fixture.py" node_health --runtime "$lha" --audit "$noaudit" \
    --hours 5 --now 2026-10-19T12:00:00Z --json "$lha/node-health.json" >/dev/null
  jq -r --arg id holds.line_violations '.metrics[] | select(.id == $id) | "\(.value) \(.status)"' "$lha/node-health.json"
}
[[ "$(lhpause 'head: prod import window')" == "1 UNHEALTHY" ]] || fail "plain-text PAUSE has no owner and must violate: $(lhpause 'head: prod import window')"
[[ "$(lhpause '{"caller":"operator","reason":"stop","issue":"1","provider":"manual","model":"manual","timestamp":"2026-10-19T11:00:00Z"}')" == "1 UNHEALTHY" ]] \
  || fail "operator PAUSE without owner/expiry must violate: $(lhpause '{"caller":"operator","reason":"stop","issue":"1","provider":"manual","model":"manual","timestamp":"2026-10-19T11:00:00Z"}')"
[[ "$(lhpause '{"caller":"operator","reason":"stop","issue":"1","provider":"manual","model":"manual","timestamp":"2026-10-19T11:00:00Z","owner":"founder","expires_at":"2026-10-20T00:00:00Z"}')" == "0 OK" ]] \
  || fail "operator PAUSE with owner and future expiry is held on purpose"
[[ "$(lhpause '{"caller":"operator","reason":"stop","issue":"1","provider":"manual","model":"manual","timestamp":"2026-10-19T11:00:00Z","owner":"founder","expires_at":"2026-10-19T09:00:00Z"}')" == "1 UNHEALTHY" ]] \
  || fail "expired PAUSE hold must violate and stay held"
[[ "$(lhpause '{')" == "1 UNHEALTHY" ]] || fail "unparseable PAUSE reads as plain text (a pause, no owner): $(lhpause '{')"
[[ "$(lhpause '{"caller":"automation","reason":"x"}')" == "0 OK" ]] \
  || fail "JSON PAUSE without the operator contract is ignored by the pipelines and is not a hold: $(lhpause '{"caller":"automation","reason":"x"}')"
[[ "$(lhpause -)" == "0 OK" ]] || fail "no PAUSE file is not a hold"
rm "$AGENT_HOME/PAUSE" # the suite-level PAUSE serves only the line-hold checks above
# 告警：违规每个 hold 每天一条 events.md + 一条 supervisor inbox（once helper，key 带天），点名 owner、reason、过期多久
printf '%s' '{"release_train":{"enabled":false,"hold":{"owner":"ops","reason":"demo revert after 11-03","expires_at":"2026-10-19T06:00:00Z"}}}' > "$lha/config.json"
lhpause_home="$lhsup/agent-home"
echo '{"caller":"operator","reason":"stop","issue":"1","provider":"manual","model":"manual","timestamp":"2026-10-19T11:00:00Z"}' > "$lhpause_home/PAUSE"
lhinbox="$lhpause_home/supervisor-inbox"
lhrun() { AGENT_HOME="$lhpause_home" PATH="$test_env_root/bin:$PATH" \
  python3 "$script_dir/health-live-fixture.py" node_health --runtime "$lha" --audit "$noaudit" --hours 5 --now "$1" --inbox >/dev/null; }
lhrun 2026-10-19T12:00:00Z
lhlines() { grep -c 'line-hold hold=' "$lhinbox" 2>/dev/null || printf '0\n'; }
lhevents() { grep -c 'LINE-HOLD-VIOLATION hold=' "$lha/alerts/events.md" 2>/dev/null || printf '0\n'; }
[[ "$(lhlines)" == 2 && "$(lhevents)" == 2 ]] || fail "expected one alert per violating hold: inbox=$(lhlines) events=$(lhevents)"
grep -Fq 'line-hold hold=release_train.enabled owner=ops reason=demo revert after 11-03 problem=expired expired_ago=6h' "$lhinbox" \
  || fail "config-hold alert must name owner, reason and hours since expiry: $(cat "$lhinbox")"
grep -Fq 'line-hold hold=PAUSE owner=missing' "$lhinbox" || fail "PAUSE alert must name the hold and its missing owner: $(cat "$lhinbox")"
grep -Fq 'LINE-HOLD-VIOLATION hold=release_train.enabled owner=ops' "$lha/alerts/events.md" \
  || fail "events.md line missing: $(cat "$lha/alerts/events.md")"
lhrun 2026-10-19T15:00:00Z
[[ "$(lhlines)" == 2 && "$(lhevents)" == 2 ]] || fail "same hold on the same day alerted again: inbox=$(lhlines) events=$(lhevents)"
# lib.sh 的同文去重按真实日滚动（supervisor-alert-seen-<day>.tsv）：跨“天”重发要像 flow 测试一样清掉当天记录
rm -f "$lhpause_home"/logs/supervisor-alert-seen-*.tsv
lhrun 2026-10-20T12:00:00Z
[[ "$(lhlines)" == 4 && "$(lhevents)" == 4 ]] || fail "a new day must alert once per hold again: inbox=$(lhlines) events=$(lhevents)"
grep -Fq 'line-hold hold=release_train.enabled owner=ops reason=demo revert after 11-03 problem=expired expired_ago=30h' "$lhinbox" \
  || fail "next-day alert must recompute the expiry age: $(grep 'release_train.enabled' "$lhinbox" | tail -1)"
rm -f "$lhpause_home/PAUSE"
printf '%s' '{"release_train":{"enabled":false,"hold":{"reason":"missing owner after expiry","expires_at":"2026-10-19T06:00:00Z"}}}' > "$lha/config.json"
rm -f "$lhpause_home"/logs/supervisor-alert-seen-*.tsv
lhrun 2026-10-21T12:00:00Z
[[ "$(lhlines)" == 5 && "$(lhevents)" == 5 ]] || fail "combined missing-owner and expired hold did not alert: inbox=$(lhlines) events=$(lhevents)"
grep -Fq 'line-hold hold=release_train.enabled owner=missing reason=missing owner after expiry problem=no-owner expired_ago=54h' "$lhinbox" \
  || fail "a missing owner must not hide how long the hold has been expired: $(grep 'release_train.enabled' "$lhinbox" | tail -1)"

# --- 机制心跳（#4495 M2/#4498 登记接缝；#4500 STPA 全量登记）：登记表机制超过沉默上限计入
# mechanism.silent，expected_idle 不计。fixture 覆盖全量登记：非 idle 项每项一条新鲜事件
# （11:55，两小时内的上限都过），只有 f3 过期（26h > 6h）；f1 过期（35h > 24h）但 expected_idle 不计。 ---
registry_file="$(python3 - "$script_dir" <<'REGPATH'
import sys
sys.path.insert(0, sys.argv[1])
from config_paths import zf_config_file
path = zf_config_file("state/mechanism-registry.json")
if path:
    print(path)
REGPATH
)"
python3 - "$registry_file" <<'REGCHK' || fail 'mechanism-registry.json schema invalid'
import json, re, sys
reg = json.load(open(sys.argv[1]))
ids = [m["id"] for m in reg["mechanisms"]]
assert len(ids) == len(set(ids)), "duplicate ids: %s" % ids
for m in reg["mechanisms"]:
    for k in ("id", "desc", "supervisor", "silence_hours", "events"):
        assert m.get(k), (m.get("id"), k)
    assert isinstance(m["silence_hours"], int) and m["silence_hours"] > 0, m["id"]
    assert isinstance(m.get("expected_idle"), bool), m["id"]
    for e in m["events"]:
        assert e.get("base") in ("runtime", "agent_home") and e.get("file"), (m["id"], e)
        re.compile(e["pattern"])  # 坏 pattern 会让 node_health 的心跳循环抛 re.error
missing = {"factory-f%d" % i for i in range(1, 17)}
missing = {p for p in missing if not any(i == p or i.startswith(p + "-") for i in ids)}
assert not missing, "f1-f16 not all registered: %s" % missing
print("mechanism registry schema: PASS")
REGCHK
# f4 登记的 pattern 必须匹配 merge-lane.sh 现在写的门禁行：held 行是
# "GATE class=$CI_CLASS main=..."（merge-lane.sh），旧的 "GATE main=" 只覆盖另两个状态。
grep -Fq 'GATE class=$CI_CLASS main=' "$script_dir/scheduler.d/merge-lane.sh" \
  || fail 'merge-lane.sh no longer writes the GATE class= held line; update the f4 registry pattern here'
python3 - "$script_dir" "$registry_file" "$test_env_root" <<'CHECK' || fail 'f4 registry pattern does not match the gate lines merge-lane.sh writes'
import json, pathlib, sys
sys.path.insert(0, sys.argv[1]); import node_health as n
f4 = [m for m in json.load(open(sys.argv[2]))["mechanisms"] if m["id"] == "factory-f4-main-suites-gate"]
assert len(f4) == 1, f4
held = "[2026-11-04T11:00:00Z] GATE class=code main=0123456789abcdef run=2; checks failed; merge lane held for pipeline PRs; product PRs still merge\n"
runtime = pathlib.Path(sys.argv[3]) / "gate-writer-f4"
(runtime / "alerts").mkdir(parents=True, exist_ok=True)
# 全部三种 gate_note 形态都要命中；held-only（合并门被扣住、最需要看到事件的状态）也必须命中
(runtime / "alerts" / "gate.md").write_text(
    "[2026-11-04T10:00:00Z] GATE main=0123456789abcdef run=1 status=pending — pipeline PRs merge on their own checks; main CI verifies after merge\n"
    + held +
    "[2026-11-04T12:00:00Z] GATE main=0123456789abcdef suites=success — merge lane open\n")
rows, silent = n.mechanism_heartbeat(f4, str(runtime), str(runtime), n.ts("2026-11-04T12:30:00Z"))
assert silent == 0 and rows[0]["last_event_at"] == "2026-11-04T12:00:00Z", rows
(runtime / "alerts" / "gate.md").write_text(held)
rows, silent = n.mechanism_heartbeat(f4, str(runtime), str(runtime), n.ts("2026-11-04T12:30:00Z"))
assert silent == 0 and rows[0]["last_event_at"] == "2026-11-04T11:00:00Z", rows
print("node_health f4 gate pattern matches current merge-lane lines: PASS")
CHECK
# ci-admission's heartbeat is the line a completed pass writes every tick; the skip line shares its prefix and must not count.
grep -Fq 'say "ci wip: $wip free PR runner slot(s);' "$script_dir/scheduler.d/ci-admission.sh" \
  || fail 'ci-admission.sh no longer writes the completed-pass line; update the ci-admission registry pattern here'
grep -Fq 'say "ci wip: PR runner capacity unavailable; admission skipped"' "$script_dir/scheduler.d/ci-admission.sh" \
  || fail 'ci-admission.sh no longer writes the skip line; update its fixture here'
python3 - "$script_dir" "$registry_file" "$test_env_root" <<'CHECK' || fail 'ci-admission registry pattern does not separate a completed pass from a skipped one'
import json, pathlib, sys
sys.path.insert(0, sys.argv[1]); import node_health as n
reg = [m for m in json.load(open(sys.argv[2]))["mechanisms"] if m["id"] == "ci-admission"]
assert len(reg) == 1, reg
runtime = pathlib.Path(sys.argv[3]) / "ci-admission-heartbeat"
runtime.mkdir(parents=True, exist_ok=True)
now = n.ts("2026-11-06T20:30:00Z")
(runtime / "scheduler.log").write_text("[2026-11-06T20:17:58Z] ci wip: PR runner capacity unavailable; admission skipped\n")
rows, silent = n.mechanism_heartbeat(reg, str(runtime), str(runtime), now)
assert silent == 1 and rows[0]["last_event_at"] is None, rows
(runtime / "scheduler.log").write_text("[2026-11-06T20:17:58Z] ci wip: 8 free PR runner slot(s); 0 ready unit(s) wait for a CI slot (cancelled 0 queued run(s)); started 0; gated ready 0\n")
rows, silent = n.mechanism_heartbeat(reg, str(runtime), str(runtime), now)
assert silent == 0 and rows[0]["last_event_at"] == "2026-11-06T20:17:58Z", rows
print("node_health ci-admission pattern counts a completed pass, not a skip: PASS")
CHECK
# A target overlay holds only what it overrides: an engine edit to anything else must stay live, through both readers.
overlay_root="$test_env_root/registry-overlay"; mkdir -p "$overlay_root/engine/state" "$overlay_root/target/state"
ZF_ENGINE_DIR="$overlay_root/engine" ZF_CONFIG_ROOT="$overlay_root/target" python3 - "$script_dir" "$overlay_root" <<'CHECK' || fail 'mechanism registry overlay did not merge by id over the engine rows'
import json, pathlib, subprocess, sys
sys.path.insert(0, sys.argv[1]); import config_paths as c
root = pathlib.Path(sys.argv[2])
def row(mid, pattern, idle=False):
    return {"id": mid, "desc": mid, "supervisor": "s", "silence_hours": 24, "expected_idle": idle,
            "events": [{"base": "runtime", "file": "scheduler.log", "pattern": pattern}]}
(root / "engine/state/mechanism-registry.json").write_text(json.dumps(
    {"_doc": "engine", "mechanisms": [row("a", "engine-a"), row("b", "engine-b"), row("c", "engine-c")]}))
overlay = root / "target/state/mechanism-registry.json"
overlay.write_text(json.dumps({"mechanisms": [
    {"id": "a", "expected_idle": True},
    {"id": "b", "events": row("b", "target-b")["events"]},
    {"id": "gone", "expected_idle": True},
    {"expected_idle": True},
    row("target-only", "target-only"),
]}))
doc = c.zf_mechanism_registry()
rows = {m["id"]: m for m in doc["mechanisms"]}
assert [m["id"] for m in doc["mechanisms"]] == ["a", "b", "c", "target-only"], doc
assert rows["a"]["expected_idle"] is True and rows["a"]["events"][0]["pattern"] == "engine-a", rows["a"]
assert rows["b"]["events"][0]["pattern"] == "target-b" and rows["b"]["expected_idle"] is False, rows["b"]
assert rows["c"]["events"][0]["pattern"] == "engine-c", rows["c"]
cli = subprocess.run([sys.executable, c.__file__, str(overlay)], capture_output=True, text=True, check=True)
assert json.loads(cli.stdout) == doc, cli.stdout
engine_only = [row("a", "engine-a"), row("b", "engine-b"), row("c", "engine-c")]
overlay.write_text("not json")  # A broken overlay must leave the engine rows reporting, not an empty scorecard.
assert c.zf_mechanism_registry()["mechanisms"] == engine_only
cli = subprocess.run([sys.executable, c.__file__, str(overlay)], capture_output=True, text=True, check=True)
assert json.loads(cli.stdout)["mechanisms"] == engine_only and "ignored" in cli.stderr, cli
overlay.write_text(json.dumps({"mechanisms": [{"id": "a", "expected_idle": True}, 5]}))  # Valid row first: no half-applied overlay.
assert c.zf_mechanism_registry()["mechanisms"] == engine_only
overlay.unlink()
assert c.zf_mechanism_registry()["mechanisms"] == engine_only
print("node_health mechanism registry overlay merges by id: PASS")
CHECK
# Reports see engine incident records the target lacks, target wins by id, and python and node agree.
guards_root="$test_env_root/incident-guards"; mkdir -p "$guards_root/engine/state" "$guards_root/target/state"
printf '{"incidents":[{"id":"both","class":"engine"},{"id":"engine-only","class":"engine"}]}' > "$guards_root/engine/state/incident-guards.json"
printf '{"schema":"t","incidents":[{"id":"both","class":"target"},{"id":"target-only","class":"target"}]}' > "$guards_root/target/state/incident-guards.json"
guards_expected='{"schema":"t","incidents":[{"id":"both","class":"target"},{"id":"target-only","class":"target"},{"id":"engine-only","class":"engine"}]}'
guards_py="$(ZF_ENGINE_DIR="$guards_root/engine" python3 -B "$script_dir/config_paths.py" --incident-guards "$guards_root/target/state/incident-guards.json")" \
  || fail 'python incident merge failed'
[[ "$(jq -cS . <<<"$guards_py")" == "$(jq -cS . <<<"$guards_expected")" ]] || fail "python incident merge: $guards_py"
guards_node="$(ZF_ENGINE_DIR="$guards_root/engine" ZF_CONFIG_ROOT="$guards_root/target" node --input-type=module -e \
  "import {zfIncidentGuards} from '$script_dir/../pack-dir.mjs'; console.log(JSON.stringify(zfIncidentGuards('$guards_root')))")" \
  || fail 'node incident merge failed'
[[ "$(jq -cS . <<<"$guards_node")" == "$(jq -cS . <<<"$guards_py")" ]] || fail "node and python incident merges differ: $guards_node"
printf 'not json' > "$guards_root/engine/state/incident-guards.json"
[[ "$(ZF_ENGINE_DIR="$guards_root/engine" python3 -B "$script_dir/config_paths.py" --incident-guards "$guards_root/target/state/incident-guards.json" 2>/dev/null | jq -c '.incidents | length')" == 2 ]] \
  || fail 'a broken engine registry must leave the target records'
# Rows without a usable id: the merge never adds them from the engine, and both languages agree.
printf '{"incidents":[{"id":null},{},null,{"id":7},{"id":"kept"}]}' > "$guards_root/engine/state/incident-guards.json"
printf '{"incidents":[{},null,{"id":null},{"id":"target-only"}]}' > "$guards_root/target/state/incident-guards.json"
guards_py="$(ZF_ENGINE_DIR="$guards_root/engine" python3 -B "$script_dir/config_paths.py" --incident-guards "$guards_root/target/state/incident-guards.json")" \
  || fail 'python incident merge failed on rows without an id'
guards_node="$(ZF_ENGINE_DIR="$guards_root/engine" ZF_CONFIG_ROOT="$guards_root/target" node --input-type=module -e \
  "import {zfIncidentGuards} from '$script_dir/../pack-dir.mjs'; console.log(JSON.stringify(zfIncidentGuards('$guards_root')))")" \
  || fail 'node incident merge failed on rows without an id'
[[ "$(jq -c '.incidents' <<<"$guards_py")" == '[{},null,{"id":null},{"id":"target-only"},{"id":"kept"}]' ]] || fail "python merge of rows without an id: $guards_py"
[[ "$(jq -cS . <<<"$guards_node")" == "$(jq -cS . <<<"$guards_py")" ]] || fail "node and python differ on rows without an id: $guards_node"
echo "node_health incident records merge by id: PASS"
overlay_runtime="$overlay_root/runtime"; mkdir -p "$overlay_runtime"
printf '{"mechanisms":[{"id":"a","expected_idle":true}]}' > "$overlay_root/target/state/mechanism-registry.json"
merged_file="$(ZF_ENGINE_DIR="$overlay_root/engine" ZF_CONFIG_ROOT="$overlay_root/target" HERE="$script_dir" A="$overlay_runtime" \
  bash -c 'source "$HERE/scheduler.d/core.sh"; sched_mechanism_registry')" || fail 'sched_mechanism_registry failed'
[[ "$merged_file" == "$overlay_runtime/mechanism-registry.merged.json" ]] || fail "merged registry path: $merged_file"
[[ "$(jq -c '[.mechanisms[] | [.id, .expected_idle]]' "$merged_file")" == '[["a",true],["b",false],["c",false]]' ]] \
  || fail "bash readers did not get the merged registry: $(cat "$merged_file")"
[[ "$(find "$overlay_runtime" -type f | wc -l)" == 1 ]] || fail 'sched_mechanism_registry left a temp file behind'
echo "node_health scheduler merged registry path: PASS"
msup="$test_env_root/mech-sup"; ma="$msup/autopi"; mkdir -p "$ma/alerts" "$AGENT_HOME/logs"
printf '{"units":[]}' > "$ma/units.json"
{
  printf '[2026-10-29T01:00:00Z] footprint wait unit=pr-9 owner=pr-8\n'
  printf '[2026-10-29T11:55:00Z] tick done units=0\n'
  printf '[2026-10-29T11:55:00Z] issue-pipeline: blocker-root sweep read ok tick=fixture\n'
  printf '[2026-10-29T11:55:00Z] issue-pipeline: main-red read ok tick=fixture\n'
  printf '[2026-10-29T11:55:00Z] dispatch mode=fresh reason=initial pid=99 type=implement unit=issue-1\n'
  printf '[2026-10-29T11:55:00Z] self-check pid=99 unit=issue-1 head=0123456789abcdef (before review)\n'
  printf '[2026-10-29T11:55:00Z] merged PR#7 merge=0123456789abcdef (own checks green; main CI verifies)\n'
  printf '[2026-10-29T11:55:00Z] dispatch land pid=98 unit=issue-2 PR#8 sha=0123456789abcdef\n'
  printf '[2026-10-29T11:55:00Z] ci wip: 8 free PR runner slot(s); 9 ready unit(s) wait for a CI slot (cancelled 1 queued run(s)); started 0; gated ready 0\n'
  printf '[2026-10-29T11:55:00Z] ci deferred: cancelled 1 PR run(s) on heads still in review (CI starts on approval)\n'
  printf '[2026-10-29T11:55:00Z] intake issue #9 -> implement-pending (product)\n'
  printf '[2026-10-29T11:55:00Z] intake held: 30 units wait to merge (max_ready 30); the merge lane is the constraint; predecessors still admitted\n'
  printf '[2026-10-29T11:55:00Z] supervisor budget-park unit=issue-3: ticket stop-loss budget: wall 300min of 240min after 3 rounds\n'
  printf '[2026-10-29T11:55:00Z] supervisor arbitration unit=pr-7: requeue -> repair-pending\n'
  printf '[2026-10-29T11:55:00Z] test evidence not persisted tree=0123456789abcdef target=test:p source=self-check\n'
  printf '[2026-10-29T11:55:00Z] cihost admission decision MemAvailable_mb=13000 threshold_mb=12000 outcome=admit\n'
  printf '[2026-10-29T11:55:00Z] execution admission decision mode=run outcome=admit MemAvailable_mb=12288 load1=0.5 ceiling=10 held=0 decision_cap=10 reason=capacity-and-resources-approved\n'
} > "$ma/scheduler.log"
{
  printf '[2026-10-28T10:00:00Z] release-closer: deployed=%040d closed=[101] awaiting-release=[]\n' 0
  printf '[2026-10-29T11:55:00Z] IMPL-DELIVERED unit=issue-1 report=impl-issue-1-x.md\n'
} > "$ma/alerts/events.md"
printf '[2026-10-29T11:55:00Z] GATE main=0123456789abcdef run=1 status=pending — pipeline PRs merge on their own checks; main CI verifies after merge\n' > "$ma/alerts/gate.md"
printf '[2026-10-29T11:55:00Z] medium sig=abc event_id=1-1-1 action=queue=append,notify=off,supervisor=not-required\n' > "$ma/bell.log"
printf '2026-10-29T11:55:00Z test-kind supervisor inbox fixture line\n' > "$AGENT_HOME/supervisor-inbox"
printf '2026-10-28T01:00:00Z red abc: bisect named culprit abc\n' > "$AGENT_HOME/logs/main-red.log"
out="$(PATH="$test_env_root/bin:$PATH" python3 "$script_dir/health-live-fixture.py" node_health --runtime "$ma" --audit "$noaudit" \
  --hours 1 --now 2026-10-29T12:00:00Z --alert --json "$ma/node-health.json")"
row() { grep -F "$1" <<<"$out" | head -1; }
grep -Eq ' 1 .*UNHEALTHY$' <<<"$(row 'registered mechanisms past their silence bound')" \
  || fail "mechanism.silent wrong (only f3 over bound, f1 expected_idle): $(row 'past their silence bound')"
reg_n="$(jq '.mechanisms | length' "$registry_file")"
jq -e --argjson n "$reg_n" '(.mechanisms | length) == $n' "$ma/node-health.json" >/dev/null \
  || fail "scorecard mechanisms block does not cover the full registry: $(jq '.mechanisms | length' "$ma/node-health.json") of $reg_n"
jq -e '[.mechanisms[] | select(.silent) | .id] | length == 1 and .[0] == "factory-f3-release-train"' \
  "$ma/node-health.json" >/dev/null \
  || fail "only f3 should be silent (fixture must give every non-idle registry entry a fresh event): $(jq -c '[.mechanisms[] | select(.silent) | .id]' "$ma/node-health.json")"
jq -e '.metrics[] | select(.id == "mechanism.silent") | .value == 1 and .status == "UNHEALTHY" and .source != ""' \
  "$ma/node-health.json" >/dev/null || fail 'mechanism.silent missing bounds or source in scorecard JSON'
jq -e '.mechanisms[] | select(.id == "factory-f1-main-red-bisect") | .silent == false and .expected_idle == true and .silent_hours == 35 and .last_event_at == "2026-10-28T01:00:00Z"' \
  "$ma/node-health.json" >/dev/null || fail "f1 row wrong: $(jq -c '.mechanisms[] | select(.id == "factory-f1-main-red-bisect")' "$ma/node-health.json")"
jq -e '.mechanisms[] | select(.id == "factory-f13-prompt-eval-gate") | .silent == false and (.not_operating | contains("#531"))' \
  "$ma/node-health.json" >/dev/null || fail "the parked eval gate must show why it is not operating: $(jq -c '.mechanisms[] | select(.id == "factory-f13-prompt-eval-gate")' "$ma/node-health.json")"
jq -e '.mechanisms[] | select(.id == "factory-f3-release-train") | .silent == true and .silent_hours == 26' \
  "$ma/node-health.json" >/dev/null || fail "f3 row wrong: $(jq -c '.mechanisms[] | select(.id == "factory-f3-release-train")' "$ma/node-health.json")"
jq -e '.mechanisms[] | select(.id == "factory-f9-footprint-wait") | .silent == false and .silent_hours == 11' \
  "$ma/node-health.json" >/dev/null || fail "f9 row wrong: $(jq -c '.mechanisms[] | select(.id == "factory-f9-footprint-wait")' "$ma/node-health.json")"
grep -Fq 'NODE-UNHEALTHY metric=mechanism.silent node=mechanisms value=1 unhealthy-bound=1' "$ma/alerts/node-health.md" \
  || fail "silent mechanism was not written to the health alert: $(cat "$ma/alerts/node-health.md" 2>/dev/null)"
# scheduler.test.sh proves disabling f9 suppresses new footprint-wait lines.
# Two hours later (14:00): f9's last event is 13h (>12h) and the 1h-bound loop mechanisms
# (scheduler-tick, bell-triage) and blocker-root-sweep and main-red-read are past 2h quiet; f3 is 28h. Exactly those six must be silent.
out="$(PATH="$test_env_root/bin:$PATH" python3 "$script_dir/health-live-fixture.py" node_health --runtime "$ma" --audit "$noaudit" \
  --hours 1 --now 2026-10-29T14:00:00Z --alert --json "$ma/node-health.json")"
jq -e '.metrics[] | select(.id == "mechanism.silent") | .value == 6 and .status == "UNHEALTHY"' \
  "$ma/node-health.json" >/dev/null || fail 'f9/tick/bell/blocker-root did not become silent after their bounds'
jq -e '[.mechanisms[] | select(.silent) | .id] | sort == (["factory-f3-release-train", "factory-f9-footprint-wait", "scheduler-tick", "bell-triage", "blocker-root-sweep", "main-red-read"] | sort)' \
  "$ma/node-health.json" >/dev/null \
  || fail "wrong silent set at 14:00: $(jq -c '[.mechanisms[] | select(.silent) | .id]' "$ma/node-health.json")"
jq -e '.mechanisms[] | select(.id == "factory-f9-footprint-wait") | .silent == true and .silent_hours == 13' \
  "$ma/node-health.json" >/dev/null || fail "f9 silence was not reported: $(jq -c '.mechanisms[] | select(.id == "factory-f9-footprint-wait")' "$ma/node-health.json")"
grep -Fq '[2026-10-29T14:00:00Z] NODE-UNHEALTHY metric=mechanism.silent node=mechanisms value=6 unhealthy-bound=1' "$ma/alerts/node-health.md" \
  || fail "post-bound f9 health alert missing: $(cat "$ma/alerts/node-health.md")"
python3 - "$script_dir" "$ma" <<'CHECK' || fail 'mechanism heartbeat semantics wrong'
import datetime as dt, json, os, sys
sys.path.insert(0, sys.argv[1]); import node_health as n
now = n.ts("2026-10-29T12:00:00Z")
rt, ah = sys.argv[2], os.environ.get("AGENT_HOME")
def reg(idle, hours, pattern="hit"):
    return [{"id": "m", "desc": "d", "supervisor": "s", "silence_hours": hours, "expected_idle": idle,
             "events": [{"base": "runtime", "file": "scheduler.log", "pattern": pattern}]}]
rows, silent = n.mechanism_heartbeat(reg(False, 6), rt, ah, now)
assert silent == 1 and rows[0]["last_event_at"] is None, (rows, silent)  # 从未有过事件 = 沉默
rows, silent = n.mechanism_heartbeat(reg(True, 6), rt, ah, now)
assert silent == 0 and rows[0]["expected_idle"] and rows[0]["silent_hours"] is None, rows  # expected_idle 不计
os.rename(rt + "/scheduler.log", rt + "/scheduler.log.1")  # rotate_logs 只留一代 .1，也要读到
rows, silent = n.mechanism_heartbeat(reg(False, 12, "footprint wait"), rt, ah, now)
assert silent == 0 and rows[0]["silent_hours"] == 11.0, rows
rows, silent = n.mechanism_heartbeat(reg(False, 6, "no such event"), rt, ah, now)
assert silent == 1, rows  # 没有匹配行的机制照样沉默
# held_when_false：配置键恰为 false = 有意关停，按 expected_idle 不计并标 held；true 或缺失仍查沉默
held = reg(False, 6, "no such event"); held[0]["held_when_false"] = "release_train.enabled"
for cfg, want_silent in (({"release_train": {"enabled": False}}, 0), ({"release_train": {"enabled": True}}, 1), ({}, 1)):
    json.dump(cfg, open(rt + "/config.json", "w"))
    rows, silent = n.mechanism_heartbeat(held, rt, ah, now)
    assert silent == want_silent and rows[0]["held"] == (want_silent == 0) and rows[0]["expected_idle"] == (want_silent == 0), (cfg, rows)
os.remove(rt + "/config.json")
print("node_health mechanism heartbeat units: PASS")
CHECK

python3 - "$script_dir" <<'CHECK2'
import json, os, sys, tempfile, datetime; sys.path.insert(0, sys.argv[1]); import node_health as n
home = tempfile.mkdtemp(); os.makedirs(home + "/logs"); os.makedirs(home + "/web-advisor-provider-jobs/j1")
open(home + "/web-advisor-provider-jobs/j1/answer.err", "w").write("model_policy: boom\n")  # failed early, no FAIL: line, no answer.txt
# fake gh on PATH: prints $FAKE_GH_JSON (exit 1 when FAKE_GH_FAIL is set) and logs its args
fake_bin = tempfile.mkdtemp(); fake_gh = fake_bin + "/gh"; calls = home + "/gh.calls"
open(fake_gh, "w").write('#!/bin/sh\necho "$@" >> "$FAKE_GH_CALLS"\n[ -n "$FAKE_GH_FAIL" ] && exit 1\nprintf "%s" "$FAKE_GH_JSON"\n')
os.chmod(fake_gh, 0o755); os.environ["PATH"] = fake_bin + os.pathsep + os.environ["PATH"]; os.environ["FAKE_GH_CALLS"] = calls
now = datetime.datetime.now(datetime.timezone.utc)
os.environ["FAKE_GH_JSON"] = '[{"number": 1}]'  # non-empty queue, but no completed batch yet
assert n.advisor_answer_age_hours(home, "r", now) == 9999.0
assert "api repos/r/issues?labels=needs-advisor&state=open" in open(calls).read()
json.dump({"outcome": "completed"}, open(home + "/logs/advisor-batch-x.result.json", "w"))
assert n.advisor_answer_age_hours(home, "r", now) < 1
os.environ["FAKE_GH_JSON"] = '[{"number": 2, "pull_request": {"url": "x"}}]'  # queue holds only a PR: count 0 -> 0.0
assert n.advisor_answer_age_hours(home, "r", now) == 0.0
os.environ["FAKE_GH_JSON"] = "[]"
assert n.advisor_answer_age_hours(home, "r", now) == 0.0
os.environ["FAKE_GH_FAIL"] = "1"  # read error -> None (NO-DATA)
assert n.advisor_answer_age_hours(home, "r", now) is None
print("node_health advisor answer age: PASS")
CHECK2
# 实施/返工耗时看 24 h：一张 13 h 前交报告的开发轮（5 h 窗口外）必须进 implement.wall_p50
w24="$test_env_root/wall24"; mkdir -p "$w24/autopi"
printf 'codex\ntokens used\n1000\ndone\n' > "$w24/impl-pr-40-20261018T230000Z.worker.log"
printf 'report\n' > "$w24/impl-pr-40-20261018T230000Z.md"
touch -d "2026-10-19T00:30:00Z" "$w24/impl-pr-40-20261018T230000Z.worker.log"
PATH="$test_env_root/bin:$PATH" python3 "$script_dir/health-live-fixture.py" node_health --runtime "$w24/autopi" --audit "$noaudit" \
  --main-red-dir "$w24/autopi/main-red" --hours 5 --now 2026-10-19T12:00:00Z --json "$w24/node-health.json" >/dev/null
jq -e '.metrics[] | select(.id == "implement.wall_p50") | .value == 90' "$w24/node-health.json" >/dev/null \
  || fail "implement wall p50 ignored a run inside the 24 h window: $(jq -c '.metrics[] | select(.id == "implement.wall_p50")' "$w24/node-health.json")"
# A unit on a supervisor hold is waiting, not the worst stage: the 88 h hold must not set the WIP age p90.
python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'held unit still sets the WIP age p90'
import datetime as dt, json, os, sys
sys.path.insert(0, sys.argv[1]); import node_health as n
home = os.path.join(sys.argv[2], "wip-home"); os.makedirs(os.path.join(home, "state"), exist_ok=True)
now = dt.datetime(2026, 11, 14, 13, 0, tzinfo=dt.timezone.utc)
at = lambda hours: (now - dt.timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ")
state = os.path.join(home, "state", "4354.json")
units = [{"id": "held", "issue": 4354, "stage": "supervisor-review", "history": [{"at": at(88)}]},
         {"id": "fresh", "issue": 4400, "stage": "supervisor-review", "history": [{"at": at(0.3)}]}]
json.dump({"hold": {"holder": "nexus"}}, open(state, "w"))
rows, worst, *_ = n.wip_stage_ages(units, now, home)
held = [r for r in rows if r["stage"] == "supervisor-review(on-hold)"]
assert held and held[0]["waiting"] is True and held[0]["count"] == 1, rows
assert abs(worst - 0.3) < 0.05, worst
json.dump({"state": "on-hold"}, open(state, "w"))
assert abs(n.wip_stage_ages(units, now, home)[1] - 0.3) < 0.05
open(state, "w").write("{not json")  # unreadable state: not on hold
assert n.wip_stage_ages(units, now, home)[1] > 80
os.remove(state)
rows, worst, *_ = n.wip_stage_ages(units, now, home)
assert worst > 80 and not [r for r in rows if r["stage"].endswith("(on-hold)")], rows
print("node_health wip age on hold: PASS")
CHECK
# 11-20: engine.zcode_bin declared but not runnable is a host gap; undeclared means zcode is absent on purpose.
zroot="$test_env_root/zcode-bin"; mkdir -p "$zroot/cfg"; printf '#!/bin/sh\n' > "$zroot/zcode"; chmod +x "$zroot/zcode"
ZF_CONFIG_ROOT="$zroot/cfg" python3 - "$script_dir" "$zroot" <<'CHECK' || fail 'zcode_bin_missing did not flag a declared, missing zcode'
import json, sys; sys.path.insert(0, sys.argv[1]); import config_paths as c
cfg = f"{sys.argv[2]}/cfg/config.json"
assert c.zcode_bin_missing() == [], "no config: nothing declared"
for zbin, want in ((None, []), (f"{sys.argv[2]}/zcode", []), (f"{sys.argv[2]}/gone", [f"zcode (engine.zcode_bin={sys.argv[2]}/gone)"])):
    json.dump({"engine": {"zcode_bin": zbin}}, open(cfg, "w"))
    assert c.zcode_bin_missing() == want, (zbin, c.zcode_bin_missing())
print("node_health zcode_bin declared check: PASS")
CHECK
python3 - "$script_dir" <<'CHECK' || fail 'PR CI wall metric bounds or freshness changed'
import datetime as dt, sys
sys.path.insert(0, sys.argv[1])
import ci_wall_health as wall
import node_health as health
now = dt.datetime(2026, 10, 21, 12, tzinfo=dt.timezone.utc)
fresh = {"sampled_at": "2026-10-21T11:00:00Z", "pr_wall_p50_min": 12, "pr_wall_p90_min": 28}
for value, expected in ((12, "OK"), (20, "WARN"), (35, "UNHEALTHY")):
    sample = {**fresh, "pr_wall_p50_min": value}
    p50, p90 = wall.score_values(sample, now, health.ts)
    row = next(row for row in health.score({wall.METRIC_ID: p50}, health.CRITERIA) if row[1] == wall.METRIC_ID)
    assert row[7] == expected, (value, row)
    assert wall.detail_text(p90) == "p90=28.0 min"
stale = {**fresh, "sampled_at": "2026-10-21T09:00:00Z"}
p50, p90 = wall.score_values(stale, now, health.ts)
row = next(row for row in health.score({wall.METRIC_ID: p50}, health.CRITERIA) if row[1] == wall.METRIC_ID)
assert p50 is None and p90 is None and row[7] == "NO-DATA", (p50, p90, row)
print("node_health PR CI wall score and freshness: PASS")
CHECK

python3 - "$script_dir" "$test_env_root" <<'CHECK' || fail 'explore unconfirmed share wrong'
import json, pathlib, sys
from datetime import datetime, timedelta, timezone
sys.path.insert(0, sys.argv[1])
import explore_health as e
root = pathlib.Path(sys.argv[2]) / "explore-health"
now = datetime(2026, 10, 24, 12, tzinfo=timezone.utc)
UN = ["driver-error", "unconfirmed-budget-time", "unconfirmed-budget-tokens", "invalid-evidence"]
def run(home, sha, outcomes, age_days=1):
    d = home / "state" / "explore" / sha
    d.mkdir(parents=True)
    (d / "state.json").write_text(json.dumps({"started_epoch": (now - timedelta(days=age_days)).timestamp()}))
    (d / "progress.jsonl").write_text("".join(json.dumps({"feature": f"f{i}", "outcome": o}) + "\n" for i, o in enumerate(outcomes)))
def collect(home):
    counts = {}
    return e.collect(str(home), now, counts)[e.ID], counts.get(e.ID)
home = root / "twenty"
run(home, "a" * 40, UN[:4] + ["checked"] * 16)
assert collect(home) == (20.0, 20), collect(home)
home = root / "nineteen"
run(home, "b" * 40, ["checked"] * 15 + UN[:4])
value, n = collect(home)
assert n == 19 and round(value, 2) == 21.05, (value, n)
home = root / "old"
run(home, "c" * 40, UN, age_days=8)
assert collect(home) == (None, 0), collect(home)
assert collect(root / "absent") == (None, 0), collect(root / "absent")
assert f"`{e.ID}`" in open(sys.argv[1] + "/NODE-HEALTH.md").read()
print("explore unconfirmed share: PASS")
CHECK

park_health_test || fail 'park category metrics or configured alert limits wrong'
