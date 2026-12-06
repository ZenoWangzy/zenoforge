#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
python3 -I - "$script_dir" <<'PY'
import json, os, sys, tempfile
from datetime import datetime, timezone
sys.path.insert(0, sys.argv[1])
import dashboard_factory_live as live
import dashboard_repos

now = datetime(2026, 11, 27, 18, 0, tzinfo=timezone.utc).timestamp()
today = "2026-11-27"
with tempfile.TemporaryDirectory() as agent_home:
    luna = os.path.join(agent_home, "scratch", "luna")
    os.makedirs(luna)
    waiting = os.path.join(luna, "issue-2713-example")
    running = os.path.join(luna, "issue-2714-example")
    finished = os.path.join(luna, "issue-2715-example")
    for path in (waiting, running, finished):
        os.makedirs(path)
    for path, pid, age in ((waiting, 1234, 600), (running, 5678, 90), (finished, 9012, 1200)):
        pid_file = os.path.join(path, "wrapper.pid")
        with open(pid_file, "w", encoding="utf-8") as target:
            target.write(str(pid) + "\n")
        with open(os.path.join(path, "cwd"), "w", encoding="utf-8") as target:
            target.write(os.path.join(agent_home, "worktrees", os.path.basename(path)) + "\n")
        stamp = now - age
        os.utime(pid_file, (stamp, stamp))
    open(os.path.join(waiting, "gate-wait"), "w", encoding="utf-8").close()
    with open(os.path.join(finished, "rc"), "w", encoding="utf-8") as target:
        target.write("0\n")
    codex_only = os.path.join(luna, "issue-2718-codex-only")
    os.makedirs(codex_only)
    codex_pid = os.path.join(codex_only, "codex.pid")
    with open(codex_pid, "w", encoding="utf-8") as target:
        target.write("1122\n")
    os.utime(codex_pid, (now - 30, now - 30))
    ended_codex = os.path.join(luna, "issue-2719-ended-codex")
    os.makedirs(ended_codex)
    ended_codex_pid = os.path.join(ended_codex, "codex.pid")
    with open(ended_codex_pid, "w", encoding="utf-8") as target:
        target.write("1122\n")
    with open(os.path.join(ended_codex, "rc"), "w", encoding="utf-8") as target:
        target.write("0\n")
    log = os.path.join(agent_home, "zenoforge-dispatch.log")
    with open(log, "w", encoding="utf-8") as target:
        target.write("[2026-11-27T17:30:00Z] issue #2713 skipped: capacity detail\n")
        target.write("[2026-11-27T17:31:00Z] issue #2714 dispatched to worker\n")
    merge_log = os.path.join(agent_home, "scratch", "rl-merge-lane.log")
    os.makedirs(os.path.dirname(merge_log))
    with open(merge_log, "w", encoding="utf-8") as target:
        target.write("pass lane=1/3 2026-11-27T17:30:00Z: old lane one\n")
        target.write("pass lane=0/3 2026-11-27T17:39:00Z: lane zero\n")
        target.write("[2026-11-26T23:50:00Z] 403 MERGED direct main " + "x" * 70000 + "\n")
        target.write("[2026-11-27T17:40:00Z] 400 MERGED direct main\n")
        target.write("pass lane=1/3 2026-11-27T17:41:00Z: latest lane one\n")
        target.write("[2026-11-27T17:41:00Z] 401 MERGED direct main\n")
        target.write("pass lane=2/3 2026-11-27T17:41:30Z: lane two\n")
        target.write("[2026-11-27T17:42:00Z] 402 MERGED direct main\n")
    result = live.read_live(agent_home, now, today, lambda value: value[:10], lambda pid: int(pid) in {1234, 5678, 1122})
    version_engine = os.path.join(agent_home, "engine-versions", "6da8c7285e8b", "engine")
    os.makedirs(version_engine)
    os.symlink(version_engine, os.path.join(agent_home, "engine-live"))
    engine_pin = live.engine_live_pin(agent_home)
    composite_version = "93b119116077-4d98fad9ae9c-88271635b3c4-0c80b782d594"
    composite_engine = os.path.join(agent_home, "engine-versions", composite_version, "engine")
    os.makedirs(composite_engine)
    os.unlink(os.path.join(agent_home, "engine-live"))
    os.symlink(composite_engine, os.path.join(agent_home, "engine-live"))
    composite_engine_pin = live.engine_live_pin(agent_home)
    target_pause = os.path.join(agent_home, "target-pause")
    with open(target_pause, "w", encoding="utf-8") as target:
        json.dump({"timestamp": "2026-11-27T17:00:00Z", "reason": "line maintenance"}, target)
    pause_states = live.read_pause_states(target_pause, os.path.join(agent_home, "factory-home", "PAUSE"), now)
    factory_pause = os.path.join(agent_home, "factory-home", "PAUSE")
    os.makedirs(os.path.dirname(factory_pause))
    with open(factory_pause, "w", encoding="utf-8") as target:
        json.dump({"timestamp": "2026-11-27T17:30:00Z", "reason": "factory maintenance"}, target)
    reverse_pauses = live.read_pause_states(os.path.join(agent_home, "missing-target-pause"), factory_pause, now)

workers = {row["key"]: row for row in result["luna_workers"]}
assert set(workers) == {"issue-2713-example", "issue-2714-example", "issue-2718-codex-only"}, workers
assert workers["issue-2713-example"]["issue"] == 2713, workers
assert workers["issue-2713-example"]["age_s"] == 600, workers
assert workers["issue-2713-example"]["state"] == "gate-wait", workers
assert workers["issue-2713-example"]["rc"] is None, workers
assert workers["issue-2713-example"]["workdir"] == os.path.join(agent_home, "worktrees", "issue-2713-example"), workers
assert workers["issue-2714-example"]["state"] == "running", workers
assert workers["issue-2714-example"]["age_s"] == 90, workers
assert workers["issue-2714-example"]["started_at"] == "2026-11-27T17:58:30Z", workers
assert workers["issue-2718-codex-only"]["age_s"] == 30, workers
assert workers["issue-2718-codex-only"]["rc"] is None, workers
assert workers["issue-2718-codex-only"]["started_at"] == "2026-11-27T17:59:30Z", workers
assert "issue-2719-ended-codex" not in workers, workers
assert result["fetched_at"] == "2026-11-27T18:00:00Z", result
assert [row["decision"] for row in result["dispatch_decisions"]] == ["skipped", "dispatched"], result
assert result["dispatch_decisions"][0]["at"] == "2026-11-27T17:30:00Z", result
assert result["dispatch_decisions"][0]["issue"] == 2713, result
assert "capacity detail" not in json.dumps(result), result
assert result["merge_lane_today"] == [400, 401, 402], result
assert result["merge_lane_stations"] == [
    {"lane": 0, "total": 3, "at": "2026-11-27T17:39:00Z", "detail": "lane zero"},
    {"lane": 1, "total": 3, "at": "2026-11-27T17:41:00Z", "detail": "latest lane one"},
    {"lane": 2, "total": 3, "at": "2026-11-27T17:41:30Z", "detail": "lane two"},
], result
assert engine_pin == "6da8c7285e8b"
assert composite_engine_pin == "93b119116077"
assert set(pause_states) == {"fetched_at", "target_line", "zenoforge_factory"}, pause_states
assert pause_states["target_line"]["paused"] is True, pause_states
assert pause_states["target_line"]["since"] == "2026-11-27T17:00:00Z", pause_states
assert pause_states["target_line"]["reason"] == "line maintenance", pause_states
assert pause_states["zenoforge_factory"]["paused"] is False, pause_states
assert pause_states["zenoforge_factory"]["reason"] is None, pause_states
assert set(reverse_pauses) == {"fetched_at", "target_line", "zenoforge_factory"}, reverse_pauses
assert reverse_pauses["target_line"]["paused"] is False, reverse_pauses
assert reverse_pauses["zenoforge_factory"]["paused"] is True, reverse_pauses
assert reverse_pauses["zenoforge_factory"]["since"] == "2026-11-27T17:30:00Z", reverse_pauses
assert reverse_pauses["zenoforge_factory"]["reason"] == "factory maintenance", reverse_pauses
front = {"search_counts": {"issues_open": 1, "stages": {"ready-for-agent": 1}, "prs_open": 1, "prs_merged_24h": 1}, "github": {"fetched_at": "2026-11-27T17:59:00Z"}}
sections = dashboard_repos.sections("public/example", "public/example", "public/example", [], front, lambda repo: ({}, {}, {}), result)
assert sections[0]["factory_live"] == result, sections
assert sections[0]["fetched_at"] == "2026-11-27T17:59:00Z", sections
print("dashboard_factory_live.test.sh: PASS")
PY
