import json
import os
import re
import subprocess
import sys
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path
import gh_caller

PAUSED_STATION_CPU = "scheduler.paused_station_cpu_max"
ENGINE_SYNC = "engine.sync_stalls"
DISPATCH_STARVATION = "dispatch.starved_oldest_hours"
DOUBLE_HARVEST = "supervisor.arbiter_double_harvests"
PARK_LOOP = "supervisor.dead_park_loops_24h"
BREAKER_REPAIR = "supervisor.breaker_repair_without_evidence"
PIN_PARK = "supervisor.environment_pin_parked_after_change"
STATION_CPU = re.compile(r"station-cpu mode=\S+ secs=\d+ cpu=(\d+\.\d{3})$")
STAMP = re.compile(r"^\[(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)\]")
SYNC_FAIL = re.compile(r"\bSYNC-FAIL\b.*\bkey=(\S+)")
DISPATCH = re.compile(r"\bdispatch\b.*\btype=(?:implement|repair|review|rereview)\b.*\bunit=(\S+)")
ARBITER_DISPATCH = re.compile(r"supervisor arbitration dispatched .* unit=(\S+)(?: .*?\breport=(\S+))?(?:\s|$)")
ARBITER_DISPATCH_REPORT = re.compile(r"supervisor arbitration dispatch-report unit=(\S+) report=(\S+)(?:\s|$)")
ARBITER_ACTION = re.compile(r"supervisor arbitration unit=(\S+) action=(\S+)(?: .*?\breport=(\S+))?(?:\s|$)")
ARBITER_APPLIED_ACTION = re.compile(r"supervisor arbitration applied unit=(\S+) action=(\S+) report=(\S+) applied=(true|false)(?:\s|$)")
ARBITER_CAP_ACTION = re.compile(r"supervisor cap triage unit=(\S+) verdict=(\S+)(?:\s+report=(\S+))?(?:\s+applied=(\S+))?(?:\s|$)")
PENDING = {"implement-pending", "review-pending", "rereview-pending", "repair-pending"}
PARK_ENTRY = re.compile(r"(?:^|-)park$")
RECUT_ENTRY = re.compile(r"(?:^|-)recut(?:-(?:completed|blocked-on|held|reconcile))?$")
PARK_STAGES = {"supervisor-cap-exhausted", "supervisor-cap-founder", "supervisor-cap-triage-reask"}

CRITERIA = {
    PAUSED_STATION_CPU: ("scheduler", "maximum station CPU seconds per pass while PAUSE exists", 0.5, 0.5, False),
    ENGINE_SYNC: ("engine", "stale engine builds or repeated sync-failure keys", 0, 1, False),
    DISPATCH_STARVATION: ("dispatch", "oldest dispatch-eligible unit age while younger same-tier units are dispatched", 0.5, 1, False),
    DOUBLE_HARVEST: ("supervisor", "arbiter actions in excess of dispatched reports in 24 h", 0, 1, False),
    PARK_LOOP: ("supervisor", "maximum park or recut entries for one unit in 24 h", 3, 4, False),
    BREAKER_REPAIR: ("supervisor", "repairs started while the same-head repair breaker has no new evidence", 0, 1, False),
    PIN_PARK: ("supervisor", "environment-class parks with a stored engine pin mismatch after two passes", 0, 1, False),
}
MEANING = {
    PAUSED_STATION_CPU: "PAUSE 存在时，最近一小时 station-cpu 行中的单拍最高 CPU 秒数。",
    ENGINE_SYNC: "超过一小时的 engine-versions/.build.* 暂存目录数，加上最近 24 小时重复 SYNC-FAIL key 的额外行数。",
    DISPATCH_STARVATION: "过去 24 小时内，较年轻的同分诊层级单元获派工时，最老仍在 pending 单元的排队小时数；超过一小时不健康。",
    DOUBLE_HARVEST: "过去 24 小时内，同一裁决报告的 action 行数超过派发数的部分；重复应用会增加该值。",
    PARK_LOOP: "过去 24 小时内，同一单元进入 park 或 recut 的最多次数；超过三次不健康。",
    BREAKER_REPAIR: "修复熔断器仍挂起且自最近一次熔断以来没有新证据时，同一单元已经开始 repair worker 的数量。",
    PIN_PARK: "环境类停车记录的 engine pin 与 live pin 不一致，且 live pin 切换后已完成至少两拍的单元数。",
}
SOURCE = {
    PAUSED_STATION_CPU: "scheduler.log 的 station-cpu 行；PAUSE 文件是否存在。",
    ENGINE_SYNC: "engine-versions/.build.* 目录修改时间和 scheduler.log 的 SYNC-FAIL key。",
    DISPATCH_STARVATION: "scheduler.log 的 dispatch 行、units.json 中 pending 单元的 factory_eligible_at 与阻塞字段、node health 已读取的 open-PR author census，以及共享分诊策略。",
    DOUBLE_HARVEST: "scheduler.log 的 regular 与 cap-triage arbiter report dispatch 和 action 行，按 unit 与 report basename 配对。",
    PARK_LOOP: "units.json 与 units-archive.json 中每个单元的 park 和 recut 历史事件时间。",
    BREAKER_REPAIR: "units.json 与 units-archive.json 中最近一次 repair-breaker 之后的 repair-breaker-evidence 和同 head repair write-start 历史。",
    PIN_PARK: "units.json 与 units-archive.json 的环境停车记录、engine-live 指针修改时间和 scheduler.log 的 tick done 行。",
}


def _time(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed.replace(tzinfo=timezone.utc) if parsed.tzinfo is None else parsed.astimezone(timezone.utc)


def _recent_history(history, since, now):
    if not isinstance(history, list):
        return []
    recent = []
    for index in range(len(history) - 1, -1, -1):
        event = history[index]
        if not isinstance(event, dict):
            recent.append((index, None))
            continue
        at = _time(event.get("at"))
        if not at:
            recent.append((index, None))
            continue
        if at < since:
            break
        recent.append((index, event if at <= now else None))
    recent.reverse()
    return recent


def _breaker_violations(unit, now):
    if not isinstance(unit, dict):
        return 0
    if unit.get("repair_breaker_pending") is not True:
        return 0
    head = unit.get("repair_breaker_head") or unit.get("stop_loss_park_head")
    if not head:
        return 0
    violations = 0
    history = unit.get("history")
    for event in reversed(history if isinstance(history, list) else []):
        if not isinstance(event, dict):
            continue
        stage = event.get("stage")
        if not isinstance(stage, str):
            continue
        at = _time(event.get("at"))
        if not at or at > now:
            continue
        if stage == "repair-breaker-evidence":
            return 0
        if stage.startswith("repair-breaker"):
            result = str(event.get("result") or "")
            if stage == "repair-breaker" and result and str(head) not in result:
                return 0
            return violations
        if (stage == "write-start" and event.get("work_type") == "repair"
                and event.get("pr_head") == head):
            violations += 1
    return violations


def pause_started_at(path, marker_timestamp):
    started = _time(marker_timestamp)
    if started:
        return started
    try:
        return datetime.fromtimestamp(os.stat(path).st_mtime, timezone.utc)
    except OSError:
        return None


def _engine_live_pin(live_path):
    target = os.path.realpath(live_path)
    match = re.search(r"(?:^|/)engine-versions/([0-9a-f]{7,40})(?:-[0-9a-f]{7,40}(?:-[0-9a-f]{7,40}){2})?/engine/?$", target)
    if match:
        return match.group(1)
    version = os.path.basename(os.path.dirname(target))
    return version if re.fullmatch(r"[0-9a-f]{7,40}", version) else None


def _dispatch_tiers(units, config):
    payload = json.dumps({"units": units, "config": config})
    query = 'import "intake-priority-policy" as p; . as $payload | ($payload.config) as $cfg | ($cfg.refreshed_prs | p::intake_dispatch_prs) as $prs | $payload.units | map({id, tier:p::intake_dispatch_tier(p::intake_dispatch_current(.; $prs; {}; $cfg); $cfg)})'
    try:
        result = subprocess.run(
            ["jq", "-L", str(Path(__file__).resolve().parents[1]), "-c", query],
            input=payload, check=True, capture_output=True, text=True,
        )
        return {row["id"]: row["tier"] for row in json.loads(result.stdout)}
    except (OSError, subprocess.CalledProcessError, TypeError, ValueError, KeyError):
        return None


def _dispatch_eligible(unit):
    if not isinstance(unit, dict):
        return False
    stage = unit.get("stage")
    if not isinstance(stage, str) or stage not in PENDING:
        return False
    if stage in {"repair-pending", "review-pending", "rereview-pending"} and not unit.get("pr"):
        return False
    if stage == "implement-pending" and (not unit.get("task") or not unit.get("branch")):
        return False
    if any(unit.get(field) for field in ("blocked_on", "dep_wait_delivery", "stacked_on", "hold_handoff_waiting",
                                         "supervisor_owned", "advisor_pid", "self_fix_pending")):
        return False
    if (unit.get("handoff_worktree_sha") and unit.get("handoff_worktree_applied") is not True) \
            or (unit.get("handoff_start_ref") and unit.get("handoff_start_applied") is not True):
        return False
    return True


def _double_harvests(log_rows, since, now):
    dispatches, actions = [], []
    rows = log_rows or []
    start = 0
    for index in range(len(rows) - 1, -1, -1):
        stamp = STAMP.match(rows[index])
        at = _time(stamp.group(1)) if stamp else None
        if at and at < since:
            start = index + 1
            break
    for line in rows[start:]:
        stamp = STAMP.match(line)
        at = _time(stamp.group(1)) if stamp else None
        if not at or not since <= at <= now:
            continue
        if match := ARBITER_DISPATCH.search(line):
            unit, report = match.groups()
            dispatches.append({"unit": unit, "report": report})
            continue
        if match := ARBITER_DISPATCH_REPORT.search(line):
            unit, report = match.groups()
            previous = next((event for event in reversed(dispatches)
                             if event["unit"] == unit and event["report"] is None), None)
            if previous is None:
                dispatches.append({"unit": unit, "report": report})
            else:
                previous["report"] = report
            continue
        if match := ARBITER_ACTION.search(line):
            unit, action, report = match.groups()
            actions.append({"unit": unit, "action": action, "report": report, "applied": None})
            continue
        match = ARBITER_APPLIED_ACTION.search(line)
        if match:
            unit, action, report, applied = match.groups()
        else:
            cap_match = ARBITER_CAP_ACTION.search(line)
            if not cap_match:
                continue
            unit, action, report, applied = cap_match.groups()
            if applied is None:
                actions.append({"unit": unit, "action": action, "report": report, "applied": None})
                continue
        previous = next((event for event in reversed(actions)
                         if event["unit"] == unit and event["action"] == action
                         and event["report"] is None and event["applied"] is None), None)
        if previous is None:
            if applied == "true":
                actions.append({"unit": unit, "action": action, "report": report, "applied": True})
        else:
            previous.update(report=report, applied=(applied == "true"))
    dispatched = Counter((event["unit"], event["report"]) for event in dispatches)
    used = Counter()
    duplicates = 0
    for event in actions:
        if event["applied"] is False:
            continue
        key = (event["unit"], event["report"])
        if used[key] < dispatched[key]:
            used[key] += 1
        elif dispatched[key] > 0:
            duplicates += 1
    return duplicates


def collect(runtime, agent_home, units, log_rows, now, paused, paused_since, dispatch_priority, tick_times):
    cutoff = now - timedelta(hours=1)
    since = now - timedelta(hours=24)
    pending_units = [unit for unit in units or [] if _dispatch_eligible(unit)]
    pending_ids = {str(unit.get("id")) for unit in pending_units}
    dispatched_ids = set()
    for line in reversed(log_rows or []):
        stamp = STAMP.match(line)
        at = _time(stamp.group(1)) if stamp else None
        if at and at < since:
            break
        match = DISPATCH.search(line)
        if at and since <= at <= now and match:
            dispatched_ids.add(match.group(1))
    tier_ids = pending_ids | dispatched_ids
    by_id = {str(unit.get("id")): unit for unit in units or []
             if isinstance(unit, dict) and unit.get("id") is not None and str(unit.get("id")) in tier_ids}
    census_rows = dispatch_priority.get("refreshed_prs") if isinstance(dispatch_priority, dict) else None
    tiers = (_dispatch_tiers(list(by_id.values()), dispatch_priority)
             if units is not None and isinstance(census_rows, list) else None)
    oldest_by_tier = {}
    max_park_count = 0
    pin_park_count = 0
    breaker_violations = 0
    live_path = os.environ.get("ZF_ENGINE_LIVE") or os.path.join(agent_home, "engine-live")
    try:
        changed_at = os.lstat(live_path).st_mtime
        live_pin = _engine_live_pin(live_path)
    except OSError:
        changed_at = live_pin = None
    for unit in units or []:
        if not isinstance(unit, dict):
            continue
        unit_id = unit.get("id")
        if str(unit_id) in pending_ids and tiers is not None:
            eligible_at = _time(unit.get("factory_eligible_at"))
            if eligible_at and eligible_at <= now:
                tier = tiers.get(unit_id)
                if tier is None:
                    continue
                if tier not in oldest_by_tier or eligible_at < oldest_by_tier[tier]:
                    oldest_by_tier[tier] = eligible_at
        unit_stage = unit.get("stage")
        if (isinstance(unit_stage, str) and unit_stage == "parked" and live_pin
                and str(unit.get("parked_reason") or "").startswith("self-check environment failure:")
                and unit.get("stop_loss_environment_pin") != live_pin):
            pin_park_count += 1
        original_history = unit.get("history")
        if not isinstance(original_history, list):
            original_history = []
        history = _recent_history(original_history, since, now)
        parks = 0
        for history_index, event in history:
            if not isinstance(event, dict):
                continue
            at = _time(event.get("at"))
            stage = event.get("stage")
            if not isinstance(stage, str):
                continue
            next_event = original_history[history_index + 1] if history_index + 1 < len(original_history) else None
            next_stage = next_event.get("stage") if isinstance(next_event, dict) else ""
            if not isinstance(next_stage, str):
                next_stage = ""
            park_entry = bool(PARK_ENTRY.search(stage)) or stage in PARK_STAGES or stage == "repair-breaker"
            if stage == "supervisor-recut-refused" and next_stage != "supervisor-recut-resume":
                park_entry = True
            recut_entry = bool(RECUT_ENTRY.search(stage))
            token_hard_park = stage == "token-park" and str(event.get("result") or "").startswith("hard")
            if (park_entry or recut_entry or token_hard_park) and at and at <= now:
                parks += 1
        max_park_count = max(max_park_count, parks)
        breaker_violations += _breaker_violations(unit, now)

    station_cpu = None
    sync_keys = Counter()
    oldest_wait = 0.0
    log_available = log_rows is not None
    for line in reversed(log_rows or []):
        stamp = STAMP.match(line)
        at = _time(stamp.group(1)) if stamp else None
        if at and at < since:
            break
        if (at and cutoff <= at <= now and (paused_since is None or at >= paused_since)
                and paused and (row := STATION_CPU.search(line))):
            cpu = float(row.group(1))
            station_cpu = cpu if station_cpu is None else max(station_cpu, cpu)
        if at and since <= at <= now and (match := SYNC_FAIL.search(line)):
            sync_keys[match.group(1)] += 1
        if match := DISPATCH.search(line):
            younger = by_id.get(match.group(1))
            younger_at = _time(younger.get("factory_eligible_at")) if younger else None
            if at and since <= at <= now and younger_at and at >= younger_at:
                tier = tiers.get(younger.get("id")) if tiers is not None else None
                oldest_at = oldest_by_tier.get(tier)
                if tier is not None and oldest_at and oldest_at < younger_at:
                    oldest_wait = max(oldest_wait, (now - oldest_at).total_seconds() / 3600)

    stale = None
    versions = Path(agent_home, "engine-versions")
    if versions.is_dir():
        stale = 0
        for path in versions.glob(".build.*"):
            try:
                stale += path.is_dir() and now.timestamp() - path.stat().st_mtime > 3600
            except OSError:
                continue
    repeated = sum(count - 1 for count in sync_keys.values() if count > 1) if log_available else None
    known_sync_parts = (stale or 0) + (repeated or 0)
    if stale is not None and repeated is not None:
        sync_metric = stale + repeated
    else:
        sync_metric = known_sync_parts or None
    pin_metric = None
    if units is not None and log_available and live_pin:
        passes = sum(changed_at < at.timestamp() <= now.timestamp() for at in tick_times) if changed_at is not None else 0
        pin_metric = pin_park_count if passes >= 2 else 0
    starvation = round(oldest_wait, 1) if units is not None and tiers is not None and log_available else None
    double_harvests = _double_harvests(log_rows, since, now) if log_available else None
    return {
        PAUSED_STATION_CPU: station_cpu if paused and log_available and station_cpu is not None else 0 if not paused else None,
        ENGINE_SYNC: sync_metric,
        DISPATCH_STARVATION: starvation,
        DOUBLE_HARVEST: double_harvests,
        PARK_LOOP: max_park_count if units is not None else None,
        BREAKER_REPAIR: breaker_violations if units is not None else None,
        PIN_PARK: pin_metric,
    }


def recent_ticks(log_rows, since):
    ticks, times = [], []
    for line in reversed(log_rows or []):
        stamp = STAMP.match(line)
        at = _time(stamp.group(1)) if stamp and " tick done" in line else None
        if at:
            if len(times) < 2:
                times.append(at)
            if at < since:
                break
            ticks.append(at)
    return list(reversed(ticks)), list(reversed(times))


def gated_agent_pr_census(repo):
    try:
        result = gh_caller.run_gh(
            ["gh", "api", f"repos/{repo}/pulls?state=open&per_page=100", "--paginate",
             "--jq", ".[] | {number, ref: .head.ref, author: {login: .user.login}, labels: [.labels[].name]}"],
            capture_output=True, text=True)
        prs = [json.loads(line) for line in result.stdout.splitlines() if line.strip()] if result.returncode == 0 else None
        reason = None if prs is not None else f"gh exited rc={result.returncode}"
    except (OSError, ValueError, TypeError, AttributeError) as error:
        prs, reason = None, type(error).__name__
    if prs is None:
        print(f"node_health: dispatch PR census unavailable: {reason}", file=sys.stderr)
        return None, None
    active = [pr for pr in prs if isinstance(pr, dict) and str(pr.get("ref") or "").startswith("agent/issue-")]
    gated = sum("agent/ci-gated" in (pr.get("labels") or []) for pr in active)
    return (100 * gated / len(active) if active else None), prs


def priority_config(scheduler_config, priority_file):
    base = scheduler_config.get("intake_priority") if isinstance(scheduler_config, dict) else None
    priority = dict(base) if isinstance(base, dict) else {}
    try:
        with open(priority_file, encoding="utf-8") as source:
            hand = json.load(source)
    except (OSError, TypeError, ValueError):
        hand = {}
    if not isinstance(hand, dict):
        hand = {}
    authors = hand.get("teammate_pr_authors")
    reporter = hand.get("reporter_label")
    priority["teammate_pr_authors"] = authors if isinstance(authors, list) else []
    priority["reporter_label"] = reporter if isinstance(reporter, str) else ""
    return priority


def engine_follow_lag_hours(agent_home, now):
    try:
        since = int(open(os.path.join(agent_home, "engine-versions", ".lag-since")).read().strip())
    except (OSError, ValueError):
        return 0.0
    return round(max(0.0, now.timestamp() - since) / 3600, 2)
