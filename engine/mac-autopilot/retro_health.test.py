import os
import shutil
import sys
import tempfile
from contextlib import redirect_stderr
from datetime import datetime, timedelta, timezone
from io import StringIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import retro_health
import health_standards
import node_health

NOW = datetime(2026, 12, 15, 12, tzinfo=timezone.utc)
METRIC = "scheduler.paused_station_cpu_max"
SYNC_METRIC = "engine.sync_stalls"
STARVATION_METRIC = "dispatch.starved_oldest_hours"
DOUBLE_HARVEST_METRIC = "supervisor.arbiter_double_harvests"
PARK_LOOP_METRIC = "supervisor.dead_park_loops_24h"
BREAKER_REPAIR_METRIC = "supervisor.breaker_repair_without_evidence"
PIN_PARK_METRIC = "supervisor.environment_pin_parked_after_change"
EMPTY_PRIORITY = {"refreshed_prs": []}
DOC = Path(__file__).resolve().parent.joinpath("NODE-HEALTH.md").read_text()
assert all(metric in node_health.CRITERIA and metric in node_health.MEANING
           and metric in node_health.SOURCE and f"`{metric}`" in DOC for metric in retro_health.CRITERIA)
with patch.object(retro_health.gh_caller, "run_gh", return_value=SimpleNamespace(returncode=0, stdout=(
        '{"number":77,"ref":"agent/issue-77","author":{"login":"teammate-a"},"labels":["agent/ci-gated"]}\n'
        '{"number":88,"ref":"agent/issue-88","author":{"login":"factory"},"labels":[]}'
))):
    gated_share, refreshed_prs = retro_health.gated_agent_pr_census("owner/repo")
assert gated_share == 50
assert refreshed_prs[0]["author"]["login"] == "teammate-a" and refreshed_prs[0]["number"] == 77
failed_census_reason = StringIO()
with patch.object(retro_health.gh_caller, "run_gh", return_value=SimpleNamespace(returncode=1, stdout="")):
    with redirect_stderr(failed_census_reason):
        failed_gated_share, failed_refreshed_prs = retro_health.gated_agent_pr_census("owner/repo")
assert failed_gated_share is None and failed_refreshed_prs is None
assert "dispatch PR census unavailable" in failed_census_reason.getvalue()


def assert_status(metric, value, expected):
    row = node_health.score({metric: value}, {metric: node_health.CRITERIA[metric]})[0]
    assert row[7] == expected, (metric, value, row[7])

with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    runtime = Path(root, "autopi")
    home.mkdir()
    runtime.mkdir()
    (home / "PAUSE").write_text("fixture pause")
    paused_since = NOW - timedelta(minutes=3)
    os.utime(home / "PAUSE", (paused_since.timestamp(), paused_since.timestamp()))
    assert retro_health.pause_started_at(str(home / "PAUSE"), None) == paused_since
    before_pause = "[2026-12-15T11:56:00Z] station-cpu mode=intake-judge secs=1 cpu=3.200"
    symptoms = [before_pause, "[2026-12-15T11:58:00Z] station-cpu mode=intake-judge secs=1 cpu=3.200"]
    healthy = [before_pause, "[2026-12-15T11:58:00Z] station-cpu mode=intake-judge secs=1 cpu=0.075"]
    symptom_value = retro_health.collect(str(runtime), str(home), [], symptoms, NOW, True, paused_since, EMPTY_PRIORITY, [])[METRIC]
    healthy_value = retro_health.collect(str(runtime), str(home), [], healthy, NOW, True, paused_since, EMPTY_PRIORITY, [])[METRIC]
    assert symptom_value == 3.2 and healthy_value == 0.075
    assert_status(METRIC, symptom_value, "UNHEALTHY")
    assert_status(METRIC, healthy_value, "OK")
    assert retro_health.collect(str(runtime), str(home), [], symptoms, NOW, False, paused_since, EMPTY_PRIORITY, [])[METRIC] == 0
    row = node_health.score({METRIC: symptom_value}, {METRIC: node_health.CRITERIA[METRIC]})[0]
    row = health_standards.pause_idle([row], {"zenoforge_factory": {"paused": True}}, set(retro_health.CRITERIA))[0]
    assert row[7] == "UNHEALTHY"
    health_standards.write_health_alerts(str(runtime), str(home), [row], NOW, str, lambda: "NODE-HEALTH.md")
    assert f"metric={METRIC}" in Path(runtime, "alerts", "node-health.md").read_text()

with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    runtime = Path(root, "autopi")
    home.mkdir()
    runtime.mkdir()
    units = [{"id": "issue-malformed", "stage": ["implement-pending"], "history": [
        None,
        {"stage": ["supervisor-park"], "at": "2026-12-15T01:00:00Z"},
        {"stage": "supervisor-park", "at": "2026-12-15T02:00:00Z"},
    ]}]
    assert retro_health.collect(str(runtime), str(home), units, [], NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[PARK_LOOP_METRIC] == 1
    units[0]["history"] = [
        {"stage": "supervisor-recut-refused", "at": "2026-12-15T06:00:00Z"},
        {"stage": "supervisor-recut-resume"},
    ]
    assert retro_health.collect(str(runtime), str(home), units, [], NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[PARK_LOOP_METRIC] == 0

with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    runtime = Path(root, "autopi")
    home.mkdir()
    runtime.mkdir()
    units = [{"id": "issue-missing-final-time", "history": [
        {"stage": "supervisor-park", "at": "2026-12-15T10:00:00Z"},
        {"stage": "write-start"},
    ]}]
    assert retro_health.collect(str(runtime), str(home), units, [], NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[PARK_LOOP_METRIC] == 1

with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    runtime = Path(root, "autopi")
    versions = home / "engine-versions"
    versions.mkdir(parents=True)
    runtime.mkdir()
    stale = versions / ".build.stale"
    fresh = versions / ".build.fresh"
    stale.mkdir()
    fresh.mkdir()
    os.utime(stale, (NOW.timestamp() - 7200, NOW.timestamp() - 7200))
    os.utime(fresh, (NOW.timestamp(), NOW.timestamp()))
    failures = [
        "[2026-12-15T10:00:00Z] SYNC-FAIL runtime from main key=abc123 rc=1",
        "[2026-12-15T10:15:00Z] SYNC-FAIL runtime from main key=abc123 rc=1",
    ]
    ok = ["[2026-12-15T10:00:00Z] SYNC-FAIL runtime from main key=abc123 rc=1"]
    stale_only = retro_health.collect(str(runtime), str(home), [], None, NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[SYNC_METRIC]
    assert stale_only == 1
    assert_status(SYNC_METRIC, stale_only, "UNHEALTHY")
    os.utime(stale, (NOW.timestamp(), NOW.timestamp()))
    repeated_key = retro_health.collect(str(runtime), str(home), [], failures, NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[SYNC_METRIC]
    assert repeated_key == 1
    assert_status(SYNC_METRIC, repeated_key, "UNHEALTHY")
    healthy_value = retro_health.collect(str(runtime), str(home), [], ok, NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[SYNC_METRIC]
    assert healthy_value == 0
    assert_status(SYNC_METRIC, healthy_value, "OK")
    shutil.rmtree(versions)
    repeated_without_directory = retro_health.collect(str(runtime), str(home), [], failures, NOW, False,
                                                       NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[SYNC_METRIC]
    assert repeated_without_directory == 1
    assert retro_health.collect(str(runtime), str(home), [], None, NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[SYNC_METRIC] is None

with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    runtime = Path(root, "autopi")
    home.mkdir()
    runtime.mkdir()
    units = [
        {"id": "issue-old", "stage": "implement-pending", "labels": ["bug"],
         "task": "implement the fix", "branch": "agent/issue-old",
         "factory_eligible_at": "2026-12-15T04:00:00Z"},
        {"id": "issue-young", "stage": "implement", "labels": ["bug"],
         "factory_eligible_at": "2026-12-15T10:00:00Z"},
    ]
    dispatch = ["[2026-12-15T10:05:00Z] dispatch claim=owned issue=2 mode=fresh reason=initial pid=7 type=implement unit=issue-young"]
    value = retro_health.collect(str(runtime), str(home), units, dispatch, NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[STARVATION_METRIC]
    assert value == 8
    assert_status(STARVATION_METRIC, value, "UNHEALTHY")
    failed_census_value = retro_health.collect(
        str(runtime), str(home), units, dispatch, NOW, False, NOW - timedelta(minutes=3),
        {"refreshed_prs": failed_refreshed_prs}, [],
    )[STARVATION_METRIC]
    assert failed_census_value is None
    units[0]["labels"] = ["bug"]
    units[1]["labels"] = ["enhancement"]
    healthy_value = retro_health.collect(str(runtime), str(home), units, dispatch, NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[STARVATION_METRIC]
    assert healthy_value == 0
    units[1]["labels"] = ["bug"]
    (runtime / ".dispatch-why").write_text("issue-old\tcapacity\n")
    stale_gate_value = retro_health.collect(str(runtime), str(home), units, dispatch, NOW, False,
                                            NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[STARVATION_METRIC]
    assert stale_gate_value == 8
    (runtime / ".dispatch-why").unlink()
    assert_status(STARVATION_METRIC, healthy_value, "OK")
    units[1]["labels"] = ["bug"]
    units[0]["task"] = ""
    no_task_value = retro_health.collect(str(runtime), str(home), units, dispatch, NOW, False,
                                        NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[STARVATION_METRIC]
    assert no_task_value == 0
    units[0]["task"] = "implement the fix"
    units[0]["handoff_worktree_sha"] = "a" * 40
    handoff_value = retro_health.collect(str(runtime), str(home), units, dispatch, NOW, False,
                                         NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[STARVATION_METRIC]
    assert handoff_value == 0
    units[0].pop("handoff_worktree_sha")
    no_dispatch = retro_health.collect(str(runtime), str(home), units, [], NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[STARVATION_METRIC]
    assert no_dispatch == 0
    no_pr_units = [
        {"id": "review-old", "stage": "review-pending", "labels": ["bug"],
         "factory_eligible_at": "2026-12-15T04:00:00Z"},
        {"id": "review-young", "stage": "review", "labels": ["bug"], "pr": 87,
         "factory_eligible_at": "2026-12-15T10:00:00Z"},
    ]
    no_pr_dispatch = ["[2026-12-15T10:05:00Z] dispatch claim=owned issue=87 mode=fresh reason=initial pid=7 type=review unit=review-young"]
    no_pr_value = retro_health.collect(str(runtime), str(home), no_pr_units, no_pr_dispatch, NOW, False,
                                       NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[STARVATION_METRIC]
    assert no_pr_value == 0
    no_pr_repair_units = [
        {"id": "repair-old", "stage": "repair-pending", "labels": ["bug"],
         "factory_eligible_at": "2026-12-15T04:00:00Z"},
        {"id": "implement-young", "stage": "implement", "labels": ["bug"],
         "factory_eligible_at": "2026-12-15T10:00:00Z"},
    ]
    no_pr_repair_dispatch = ["[2026-12-15T10:05:00Z] dispatch claim=owned issue=2 mode=fresh reason=initial pid=7 type=implement unit=implement-young"]
    no_pr_repair_value = retro_health.collect(str(runtime), str(home), no_pr_repair_units, no_pr_repair_dispatch,
                                              NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[STARVATION_METRIC]
    assert no_pr_repair_value == 0
    teammate_units = [
        {"id": "teammate-old", "stage": "review-pending", "labels": ["bug"], "pr": 77,
         "author": {"login": "factory", "pr": 77}, "factory_eligible_at": "2026-12-15T04:00:00Z"},
        {"id": "factory-young", "stage": "review", "labels": ["bug"], "pr": 88,
         "author": {"login": "factory", "pr": 88}, "factory_eligible_at": "2026-12-15T10:00:00Z"},
    ]
    teammate_dispatch = ["[2026-12-15T10:05:00Z] dispatch claim=owned issue=88 mode=fresh reason=initial pid=7 type=review unit=factory-young"]
    teammate_value = retro_health.collect(
        str(runtime), str(home), teammate_units, teammate_dispatch, NOW, False,
        NOW - timedelta(minutes=3), {"teammate_pr_authors": ["teammate-a"], "reporter_label": "",
                                     "refreshed_prs": [{"number": 77, "author": {"login": "teammate-a"}}]}, [],
    )[STARVATION_METRIC]
    assert teammate_value == 0

with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    runtime = Path(root, "autopi")
    home.mkdir()
    runtime.mkdir()
    units = [{"id": "issue-1", "supervise_report": "report-old.md", "history": [
        {"stage": "supervisor-arbiter", "at": "2026-12-15T11:50:00Z"},
    ]}]
    duplicate = [
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra report=report-a.md",
        "[2026-12-15T11:55:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-a.md",
        "[2026-12-15T11:56:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-a.md",
    ]
    symptom_value = retro_health.collect(str(runtime), str(home), units, duplicate, NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC]
    assert symptom_value == 1
    assert_status(DOUBLE_HARVEST_METRIC, symptom_value, "UNHEALTHY")
    healthy = [
        "[2026-12-15T11:40:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra report=report-a.md",
        "[2026-12-15T11:45:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-a.md",
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatched pid=8 unit=issue-1 profile=terra report=report-b.md",
        "[2026-12-15T11:55:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-b.md",
    ]
    healthy_value = retro_health.collect(str(runtime), str(home), units, healthy, NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC]
    assert healthy_value == 0
    assert_status(DOUBLE_HARVEST_METRIC, healthy_value, "OK")
    cap_duplicate = [
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra report=report-c.md",
        "[2026-12-15T11:54:00Z] supervisor cap triage unit=issue-1 verdict=park",
        "[2026-12-15T11:55:00Z] supervisor cap triage unit=issue-1 verdict=park report=report-c.md applied=true",
        "[2026-12-15T11:56:00Z] supervisor cap triage unit=issue-1 verdict=park report=report-c.md applied=true",
    ]
    assert retro_health.collect(str(runtime), str(home), units, cap_duplicate, NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC] == 1
    cap_unapplied = [
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra report=report-d.md",
        "[2026-12-15T11:55:00Z] supervisor cap triage unit=issue-1 verdict=park report=report-d.md applied=false",
        "[2026-12-15T11:56:00Z] supervisor cap triage unit=issue-1 verdict=park report=report-d.md applied=true",
    ]
    assert retro_health.collect(str(runtime), str(home), units, cap_unapplied, NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC] == 0
    legacy_cap_duplicate = [
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra report=report-e.md",
        "[2026-12-15T11:55:00Z] supervisor cap triage unit=issue-1 verdict=park report=report-e.md",
        "[2026-12-15T11:56:00Z] supervisor cap triage unit=issue-1 verdict=park report=report-e.md",
    ]
    assert retro_health.collect(str(runtime), str(home), units, legacy_cap_duplicate, NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC] == 1
    legacy_dispatch = [
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra",
        "[2026-12-15T11:55:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-old.md",
        "[2026-12-15T11:56:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-old.md",
    ]
    legacy_value = retro_health.collect(str(runtime), str(home), units, legacy_dispatch, NOW, False,
                                        NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC]
    assert legacy_value == 0
    legacy_applied = [
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra",
        "[2026-12-15T11:55:00Z] supervisor arbitration unit=issue-1 action=requeue",
        "[2026-12-15T11:56:00Z] supervisor arbitration unit=issue-1 action=requeue",
    ]
    legacy_applied_value = retro_health.collect(str(runtime), str(home), units, legacy_applied, NOW, False,
                                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC]
    assert legacy_applied_value == 1
    reported_applied = [
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra",
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatch-report unit=issue-1 report=report-f.md",
        "[2026-12-15T11:55:00Z] supervisor arbitration unit=issue-1 action=requeue",
        "[2026-12-15T11:55:00Z] supervisor arbitration applied unit=issue-1 action=requeue report=report-f.md applied=true",
        "[2026-12-15T11:56:00Z] supervisor arbitration unit=issue-1 action=requeue",
        "[2026-12-15T11:56:00Z] supervisor arbitration applied unit=issue-1 action=requeue report=report-f.md applied=true",
    ]
    reported_applied_value = retro_health.collect(str(runtime), str(home), units, reported_applied, NOW, False,
                                                  NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC]
    assert reported_applied_value == 1
    wrong_legacy_pair = [
        "[2026-12-15T11:40:00Z] supervisor arbitration dispatched pid=6 unit=issue-1 profile=terra",
        "[2026-12-15T11:45:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra report=report-new.md",
        "[2026-12-15T11:50:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-new.md",
        "[2026-12-15T11:55:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-new.md",
    ]
    wrong_legacy_value = retro_health.collect(str(runtime), str(home), units, wrong_legacy_pair, NOW, False,
                                              NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC]
    assert wrong_legacy_value == 1
    late_duplicate = [
        "[2026-12-15T11:40:00Z] supervisor arbitration dispatched pid=6 unit=issue-1 profile=terra report=report-old.md",
        "[2026-12-15T11:45:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-old.md",
        "[2026-12-15T11:50:00Z] supervisor arbitration dispatched pid=7 unit=issue-1 profile=terra report=report-new.md",
        "[2026-12-15T11:55:00Z] supervisor arbitration unit=issue-1 action=requeue report=report-old.md",
    ]
    late_duplicate_value = retro_health.collect(str(runtime), str(home), units, late_duplicate, NOW, False,
                                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[DOUBLE_HARVEST_METRIC]
    assert late_duplicate_value == 1

with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    runtime = Path(root, "autopi")
    home.mkdir()
    runtime.mkdir()
    units = [{"id": "issue-1", "history": [
        {"stage": "supervisor-park", "at": "2026-12-15T01:00:00Z"},
        {"stage": "size-recut", "at": "2026-12-15T02:00:00Z"},
        {"stage": "supervisor-cap-triage-park", "at": "2026-12-15T03:00:00Z"},
        {"stage": "supervisor-budget-recut", "at": "2026-12-15T04:00:00Z"},
        {"stage": "supervisor-cap-exhausted", "at": "2026-12-15T05:00:00Z"},
        {"stage": "supervisor-cap-founder", "at": "2026-12-15T06:00:00Z"},
        {"stage": "supervisor-recut-refused", "at": "2026-12-15T07:00:00Z"},
        {"stage": "supervisor-cap-triage-reask", "at": "2026-12-15T08:00:00Z"},
    ]}]
    symptom_value = retro_health.collect(str(runtime), str(home), units, [], NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[PARK_LOOP_METRIC]
    assert symptom_value == 8
    assert_status(PARK_LOOP_METRIC, symptom_value, "UNHEALTHY")
    units[0]["history"] = [
        {"stage": "supervisor-park", "at": "2026-12-15T01:00:00Z"},
        {"stage": "size-recut", "at": "2026-12-15T02:00:00Z"},
        {"stage": "supervisor-cap-triage-park", "at": "2026-12-15T03:00:00Z"},
        {"stage": "dead-park-exit", "at": "2026-12-15T04:00:00Z"},
        {"stage": "supervisor-recut-refused", "at": "2026-12-15T06:00:00Z"},
        {"stage": "supervisor-recut-resume", "at": "2026-12-15T06:01:00Z"},
        {"stage": "park-sweep-children", "at": "2026-12-15T08:00:00Z"},
        {"stage": "size-recut-resumed", "at": "2026-12-15T09:00:00Z"},
    ]
    healthy_value = retro_health.collect(str(runtime), str(home), units, [], NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[PARK_LOOP_METRIC]
    assert healthy_value == 3
    assert_status(PARK_LOOP_METRIC, healthy_value, "OK")
    units[0]["history"] = [
        {"stage": "supervisor-recut-refused", "at": "2026-12-15T06:00:00Z"},
        None,
        {"stage": "supervisor-recut-resume", "at": "2026-12-15T06:01:00Z"},
    ]
    assert retro_health.collect(str(runtime), str(home), units, [], NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[PARK_LOOP_METRIC] == 1

with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    runtime = Path(root, "autopi")
    home.mkdir()
    runtime.mkdir()
    units = [{"id": "issue-1", "stage": "repair", "repair_breaker_pending": True,
        "repair_breaker_head": "a" * 40, "history": [
            {"stage": "repair-breaker", "result": "head " + "a" * 40 + ": repair limit", "at": "2026-12-01T10:00:00Z"},
            {"stage": "write-start", "work_type": "repair", "pr_head": "a" * 40, "at": "2026-12-15T10:30:00Z"},
        ]}]
    symptom_value = retro_health.collect(str(runtime), str(home), units, [], NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[BREAKER_REPAIR_METRIC]
    assert symptom_value == 1
    assert_status(BREAKER_REPAIR_METRIC, symptom_value, "UNHEALTHY")
    units[0]["history"].pop()
    healthy_value = retro_health.collect(str(runtime), str(home), units, [], NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[BREAKER_REPAIR_METRIC]
    assert healthy_value == 0
    assert_status(BREAKER_REPAIR_METRIC, healthy_value, "OK")
    units[0]["history"].extend([
        {"stage": "repair-breaker-evidence", "at": "2026-12-15T10:40:00Z"},
        {"stage": "write-start", "work_type": "repair", "pr_head": "a" * 40, "at": "2026-12-15T10:45:00Z"},
    ])
    assert retro_health.collect(str(runtime), str(home), units, [], NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[BREAKER_REPAIR_METRIC] == 0
    units[0]["history"].append({"stage": "write-start", "work_type": "repair", "pr_head": "b" * 40,
                                "at": "2026-12-15T10:45:00Z"})
    assert retro_health.collect(str(runtime), str(home), units, [], NOW, False, NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[BREAKER_REPAIR_METRIC] == 0
    units[0]["history"] = [
        {"stage": "repair-breaker", "result": "head " + "a" * 40 + ": repair limit", "at": "2026-12-15T10:00:00Z"},
        {"stage": "write-start", "work_type": "repair", "pr_head": "a" * 40, "at": "2026-12-15T10:30:00Z"},
        {"stage": "repair-breaker-requeue-blocked", "result": "same-head repair breaker fired", "at": "2026-12-15T10:40:00Z"},
    ]
    assert retro_health.collect(str(runtime), str(home), units, [], NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[BREAKER_REPAIR_METRIC] == 0
    units[0]["history"].append({"stage": "write-start", "work_type": "repair", "pr_head": "a" * 40,
                                "at": "2026-12-15T10:50:00Z"})
    assert retro_health.collect(str(runtime), str(home), units, [], NOW, False,
                                NOW - timedelta(minutes=3), EMPTY_PRIORITY, [])[BREAKER_REPAIR_METRIC] == 1

with tempfile.TemporaryDirectory() as root:
    home = Path(root, "home")
    runtime = Path(root, "autopi")
    live = "b" * 40
    versions = home / "engine-versions"
    (versions / live / "engine").mkdir(parents=True)
    runtime.mkdir()
    link = home / "live-current"
    os.symlink(f"engine-versions/{live}/engine", link)
    prior_engine_live = os.environ.get("ZF_ENGINE_LIVE")
    try:
        os.environ["ZF_ENGINE_LIVE"] = str(link)
        os.utime(link, (NOW.timestamp() - 7200, NOW.timestamp() - 7200), follow_symlinks=False)
        units = [{"id": "issue-1", "stage": "parked", "parked_reason": "self-check environment failure: compiler",
            "stop_loss_environment_pin": "a" * 40}]
        passes = [
            "[2026-12-15T10:01:00Z] tick done units=2 live=1",
            "[2026-12-15T10:30:00Z] tick done units=2 live=1",
            "[2026-12-15T11:00:00Z] tick done units=2 live=1",
        ]
        ticks, tick_times = retro_health.recent_ticks(passes, NOW - timedelta(hours=24))
        assert len(ticks) == 3
        assert tick_times == [datetime(2026, 12, 15, 10, 30, tzinfo=timezone.utc),
                              datetime(2026, 12, 15, 11, 0, tzinfo=timezone.utc)]
        symptom_value = retro_health.collect(str(runtime), str(home), units, passes, NOW, False,
                                             NOW - timedelta(minutes=3), EMPTY_PRIORITY, tick_times)[PIN_PARK_METRIC]
        healthy_value = retro_health.collect(str(runtime), str(home), units, passes[:1], NOW, False,
                                             NOW - timedelta(minutes=3), EMPTY_PRIORITY, tick_times[:1])[PIN_PARK_METRIC]
        assert symptom_value == 1 and healthy_value == 0
        assert_status(PIN_PARK_METRIC, symptom_value, "UNHEALTHY")
        assert_status(PIN_PARK_METRIC, healthy_value, "OK")
    finally:
        if prior_engine_live is None:
            os.environ.pop("ZF_ENGINE_LIVE", None)
        else:
            os.environ["ZF_ENGINE_LIVE"] = prior_engine_live
