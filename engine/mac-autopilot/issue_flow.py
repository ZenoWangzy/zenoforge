#!/usr/bin/env python3
import hashlib
import html
import json
import math
import os
import re
import sqlite3
import subprocess
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

import ledger_history
import issue_flow_index
import issue_flow_sources
from issue_flow_sources import issue_number


ZENOFORGE_REPO = "ZenoWangzy/zenoforge"
CACHE_TTL_SECONDS = 900
METRICS = (
    ("created_to_first_worker", "工单创建到首位 AI 员工", "seconds"),
    ("first_worker_to_pr", "首位 AI 员工到拉取请求创建", "seconds"),
    ("pr_to_merge", "拉取请求创建到合并", "seconds"),
    ("merge_to_closed", "合并到工单关闭", "seconds"),
    ("flow_efficiency", "流动效率", "percent"),
)
SEGMENTS = tuple((key, label) for key, label, _ in METRICS[:4])


def _configured_repo(repo=None):
    if repo is not None:
        return repo
    return os.environ.get("ZF_FACTORY_REPO") or os.environ.get("ZF_REPO") or ZENOFORGE_REPO


def parse_time(value):
    if isinstance(value, datetime):
        parsed = value
    elif isinstance(value, (int, float)) and not isinstance(value, bool):
        try:
            parsed = datetime.fromtimestamp(value, timezone.utc)
        except (OverflowError, OSError, ValueError):
            return None
    elif isinstance(value, str) and value.strip():
        try:
            parsed = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
        except ValueError:
            return None
    else:
        return None
    if parsed.tzinfo is None:
        return None
    return parsed.astimezone(timezone.utc)


def iso_time(value):
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if value else None


def _repo_matches(row, repo, api_scoped=False):
    value = row.get("repo")
    return value == repo if value is not None else api_scoped


def _source(label, url=None, detail=None):
    result = {"label": label}
    if isinstance(url, str) and url.startswith("https://"):
        result["url"] = url
    if isinstance(detail, str) and detail:
        result["detail"] = detail
    return result


def _point(at, source, reason):
    return {"at": at, "source": source, "reason": reason if at is None else None}


def _percentile(values, fraction):
    if not values:
        return None
    ordered = sorted(float(value) for value in values)
    position = (len(ordered) - 1) * fraction
    low = math.floor(position)
    high = math.ceil(position)
    value = ordered[low] if low == high else ordered[low] + (ordered[high] - ordered[low]) * (position - low)
    return round(value, 3)


def _duration(start, end):
    if start is None or end is None:
        return None
    if end < start:
        return None
    return round((end - start).total_seconds(), 3)


def _merge_intervals(intervals):
    if not intervals:
        return []
    ordered = sorted(intervals)
    start, end = ordered[0]
    merged = []
    for next_start, next_end in ordered[1:]:
        if next_start <= end:
            end = max(end, next_end)
        else:
            merged.append((start, end))
            start, end = next_start, next_end
    merged.append((start, end))
    return merged


def _ticket_numbers(values):
    if not isinstance(values, list):
        return set()
    return {number for value in values if (number := issue_number(value)) is not None}


def _unit_pr_history(units, repo):
    result = {}
    for unit in (units if isinstance(units, list) else []):
        if not isinstance(unit, dict) or not _repo_matches(unit, repo):
            continue
        number = issue_number(unit.get("issue"))
        if number is None:
            continue
        entries = result.setdefault(number, {})
        pr_number = issue_number(unit.get("pr"))
        if pr_number is not None:
            entries.setdefault(pr_number, {"number": pr_number, "url": None, "created": None,
                                           "merged": None, "created_source": None, "merged_source": None})
        for event in unit.get("history") or []:
            if not isinstance(event, dict):
                continue
            stage = event.get("stage")
            at = parse_time(event.get("at"))
            result_text = event.get("result") or ""
            match = re.search(r"\bPR#([1-9][0-9]*)\b", result_text) if isinstance(result_text, str) else None
            event_pr = issue_number(match.group(1)) if match else pr_number
            if event_pr is None:
                continue
            entry = entries.setdefault(event_pr, {"number": event_pr, "url": None, "created": None,
                                                   "merged": None, "created_source": None, "merged_source": None})
            if stage == "pr-opened" and at and (entry["created"] is None or at < entry["created"]):
                entry["created"] = at
                entry["created_source"] = _source("AI 员工单元历史中的拉取请求创建记录")
            if stage in ("merged", "pr-merged") and at and (entry["merged"] is None or at < entry["merged"]):
                entry["merged"] = at
                entry["merged_source"] = _source("AI 员工单元合并记录")
    return result


def _issue_records(issues, repo):
    closed_by_pulls = issue_flow_sources.closed_pull_references(issues, repo)
    result = {}
    for raw in (issues if isinstance(issues, list) else []):
        if not isinstance(raw, dict) or not _repo_matches(raw, repo, api_scoped=True):
            continue
        number = issue_number(raw.get("number"))
        if number is None:
            continue
        current = result.setdefault(number, {"number": number, "title": "", "url": None, "state": "UNKNOWN",
                                             "created": None, "closed": None, "closed_by_pulls": {}})
        for source_key, target_key in (("title", "title"), ("url", "url"), ("state", "state")):
            if isinstance(raw.get(source_key), str) and raw[source_key]:
                current[target_key] = raw[source_key]
        created = parse_time(raw.get("createdAt"))
        closed = parse_time(raw.get("closedAt"))
        if created:
            current["created"] = created
        if str(raw.get("state") or "").upper() == "OPEN":
            current["closed"] = None
        elif closed:
            current["closed"] = closed
            current["state"] = "CLOSED"
    for number, pulls in closed_by_pulls.items():
        if number in result:
            result[number]["closed_by_pulls"] = pulls
    return result


def _event_records(events, repo, now):
    workers = {}
    merges = {}
    closes = {}
    for row in (events if isinstance(events, list) else []):
        if not isinstance(row, dict) or row.get("repo") != repo:
            continue
        kind = row.get("event_type")
        if kind == "unit-end":
            numbers = _ticket_numbers(row.get("tickets"))
            at = parse_time(row.get("ts"))
            if at and at <= now:
                for number in numbers:
                    workers.setdefault(number, []).append(row)
        elif kind == "merged":
            number = issue_number(row.get("issue"))
            at = parse_time(row.get("ts"))
            if number is not None and at and at <= now:
                merges.setdefault(number, []).append({"at": at, "pr_number": issue_number(row.get("pr_number")),
                                                       "source": _source("合并事件账本")})
        elif kind in ("ticket-closed", "github-closed"):
            number = issue_number(row.get("issue"))
            at = parse_time(row.get("ts"))
            if number is not None and at and at <= now:
                closes.setdefault(number, []).append({"at": at, "source": _source("工单关闭事件账本")})
    return workers, merges, closes


def _pull_records(pulls, repo, unit_history, merge_events, issue_records):
    by_issue = {}
    by_number = {}
    for raw in (pulls if isinstance(pulls, list) else []):
        if not isinstance(raw, dict) or not _repo_matches(raw, repo, api_scoped=True):
            continue
        number = issue_number(raw.get("number"))
        if number is None:
            continue
        created = parse_time(raw.get("createdAt"))
        merged = parse_time(raw.get("mergedAt"))
        entry = {"number": number, "url": raw.get("url"), "created": created, "merged": merged,
                 "created_source": _source("拉取请求创建时间", raw.get("url")),
                 "merged_source": _source("拉取请求合并时间", raw.get("url"))}
        by_number[number] = entry
        for issue in issue_flow_sources.pull_issue_references(raw, repo):
            by_issue.setdefault(issue, {})[number] = entry.copy()
    for issue, entries in unit_history.items():
        for pr_number, entry in entries.items():
            by_issue.setdefault(issue, {}).setdefault(pr_number, entry.copy())
    for issue, rows in merge_events.items():
        for row in rows:
            pr_number = row.get("pr_number")
            if pr_number is not None:
                entry = by_issue.setdefault(issue, {}).setdefault(
                    pr_number, {"number": pr_number, "url": None, "created": None, "merged": None,
                                "created_source": None, "merged_source": None})
                if entry["merged"] is None or row["at"] < entry["merged"]:
                    entry["merged"] = row["at"]
                    entry["merged_source"] = row["source"]
    for issue, issue_row in issue_records.items():
        for pr_number, reference in issue_row.get("closed_by_pulls", {}).items():
            entries = by_issue.setdefault(issue, {})
            entry = entries.get(pr_number)
            pull = by_number.get(pr_number)
            if entry:
                entry = entry.copy()
                if pull:
                    for key in ("url", "created", "merged", "created_source", "merged_source"):
                        if pull.get(key) is not None:
                            entry[key] = pull[key]
                if not entry.get("url"):
                    entry["url"] = reference.get("url")
                entries[pr_number] = entry
            elif pull:
                entries[pr_number] = pull.copy()
            else:
                entries[pr_number] = {"number": pr_number, "url": reference.get("url"),
                                      "created": None, "merged": None,
                                      "created_source": None, "merged_source": None}
    return by_issue


def _select_pull(linked_pulls, is_closed, closed_at):
    created = [pull for pull in linked_pulls.values() if pull.get("created")]
    if not created:
        return None
    if not is_closed:
        return min(created, key=lambda pull: pull["created"])
    merged = [pull for pull in created if pull.get("merged")
              and (closed_at is None or pull["merged"] <= closed_at)]
    if merged:
        latest_merge = max(pull["merged"] for pull in merged)
        candidates = [pull for pull in merged if pull["merged"] == latest_merge]
        return candidates[0] if len(candidates) == 1 else None
    return created[0] if len(created) == 1 else None


def _event_merge_candidates(issue, pulls, merge_events):
    rows = []
    for pull in pulls.get(issue, {}).values():
        if pull.get("merged"):
            rows.append({"at": pull["merged"], "source": pull.get("merged_source"), "pr_number": pull["number"]})
    rows.extend(merge_events.get(issue, []))
    unique = {}
    for row in rows:
        unique[(row["at"], row.get("pr_number"))] = row
    return sorted(unique.values(), key=lambda row: row["at"])


def _worker_evidence(rows, issue, now, created, closed):
    intervals = []
    starts = []
    evidence = []
    uncertain = False
    for row in rows:
        numbers = _ticket_numbers(row.get("tickets"))
        if issue not in numbers:
            continue
        unit = row.get("unit") if isinstance(row.get("unit"), dict) else {}
        start, end = parse_time(row.get("start_ts")), parse_time(row.get("ts"))
        entry = {"event_id": row.get("event_id") if isinstance(row.get("event_id"), str) else None,
                 "unit_key": unit.get("key") if isinstance(unit.get("key"), str) else None,
                 "stage": unit.get("stage") if isinstance(unit.get("stage"), str) else None,
                 "start": iso_time(start), "end": iso_time(end), "status": "unknown", "reason": None}
        if len(numbers) != 1 or start is None or end is None or start > end or end > now:
            uncertain = True
            entry["reason"] = "工单关联不确定" if len(numbers) != 1 else "AI 员工起止时间缺失或顺序不一致"
            evidence.append(entry)
            continue
        if (created and start < created) or (closed and end > closed):
            uncertain = True
            entry["reason"] = "运行区间超出工单生命周期"
            evidence.append(entry)
            continue
        intervals.append((start, end))
        starts.append((start, row))
        entry["status"] = "known"
        evidence.append(entry)
    if not intervals or uncertain:
        first = _point(None, None, "AI 员工起止时间缺失或工单关联不确定")
        active = None
        active_reason = "AI 员工实际运行区间缺失或归属不确定"
        merged_intervals = None
    else:
        first_at, _first_event = min(starts, key=lambda value: value[0])
        first = _point(first_at, _source("AI 员工运行账中的 unit-end 起始时间", detail="运行区间"), None)
        merged_intervals = _merge_intervals(intervals)
        active = round(sum((end - start).total_seconds() for start, end in merged_intervals), 3)
        active_reason = None
    return first, active, active_reason, merged_intervals, evidence


def _segment(start, end, missing_start, missing_end):
    seconds = _duration(start.get("at"), end.get("at")) if start.get("at") and end.get("at") else None
    if seconds is not None:
        reason = None
    elif not start.get("at"):
        reason = start.get("reason") or missing_start
    elif not end.get("at"):
        reason = end.get("reason") or missing_end
    else:
        reason = "时间戳顺序不一致"
    return {"seconds": seconds, "status": "known" if seconds is not None else "unknown",
            "reason": reason, "start": {**start, "at": iso_time(start.get("at"))},
            "end": {**end, "at": iso_time(end.get("at"))}}


def _percent_coverage(count, total, complete):
    if not complete or total is None or total == 0:
        return None
    return round(count * 100 / total, 1)


def _weekly_summary(items, start, end, source_complete):
    cohort = [item for item in items if item.get("closed_at") and start <= parse_time(item["closed_at"]) < end]
    has_unknown_period = any(str(item.get("state") or "").upper() == "CLOSED" and not item.get("closed_at")
                             for item in items)
    total = len(cohort) if source_complete and not has_unknown_period else None
    metrics = {}
    for key, label, kind in METRICS:
        values = [item["flow_efficiency_pct"] if kind == "percent" else item["segments"][key]["seconds"]
                  for item in cohort]
        values = [value for value in values if value is not None]
        if kind == "percent":
            metrics[key] = {"label": label, "p50_pct": _percentile(values, 0.5),
                            "p90_pct": _percentile(values, 0.9), "sample_count": len(values),
                            "eligible_count": total, "coverage_pct": _percent_coverage(len(values), total, source_complete)}
        else:
            metrics[key] = {"label": label, "p50_seconds": _percentile(values, 0.5),
                            "p90_seconds": _percentile(values, 0.9), "sample_count": len(values),
                            "eligible_count": total, "coverage_pct": _percent_coverage(len(values), total, source_complete)}
    return {"start": iso_time(start), "end": iso_time(end), "closed_tickets": total,
            "observed_closed_tickets": len(cohort), "metrics": metrics}


def build_report(repo, issues, pulls, worker_events, efficiency_events, units=None, now=None,
                 source_complete=True, fetched_at=None, source_error=None):
    now = parse_time(now) or datetime.now(timezone.utc)
    if not isinstance(repo, str) or not re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
        raise ValueError("repo must be an owner/name pair")
    issue_rows = _issue_records(issues, repo)
    unit_history = _unit_pr_history(units or [], repo)
    worker_by_issue, merge_events, close_events = _event_records(
        [*(worker_events or []), *(efficiency_events or [])], repo, now)
    pull_by_issue = _pull_records(pulls, repo, unit_history, merge_events, issue_rows)
    related_issues = set(worker_by_issue) | set(merge_events) | set(close_events) | set(unit_history)
    for issue in related_issues:
        issue_rows.setdefault(issue, {"number": issue, "title": "", "url": f"https://github.com/{repo}/issues/{issue}",
                                      "state": "UNKNOWN", "created": None, "closed": None})
    current_start = now - timedelta(days=7)
    previous_start = now - timedelta(days=14)
    selected = {}
    for number, row in issue_rows.items():
        closed = row.get("closed")
        state = str(row.get("state") or "UNKNOWN").upper()
        if state in ("OPEN", "CLOSED") or (closed and previous_start <= closed <= now):
            selected[number] = row
    for number, events in close_events.items():
        at = max((row["at"] for row in events), default=None)
        if at and previous_start <= at <= now:
            selected.setdefault(number, issue_rows[number])
    items = []
    for number, issue in selected.items():
        issue_url = issue.get("url") or f"https://github.com/{repo}/issues/{number}"
        created = issue.get("created")
        closed = issue.get("closed")
        state = str(issue.get("state") or "UNKNOWN").upper()
        if state == "OPEN":
            closed = None
        closed_source = _source("GitHub 工单关闭时间", issue_url) if closed else None
        if closed is None and state != "OPEN":
            candidates = [row for row in close_events.get(number, []) if row["at"] <= now]
            closure = max(candidates, key=lambda row: row["at"], default=None)
            closed = closure["at"] if closure else None
            closed_source = closure["source"] if closure else None
        created_point = _point(created, _source("GitHub 工单创建时间", issue_url), "工单创建时间缺失")
        closed_point = _point(closed, closed_source,
                              "工单尚未关闭" if state == "OPEN" else "工单关闭时间缺失或状态未知")
        worker_rows = [row for row in worker_by_issue.get(number, [])]
        first_worker, active_seconds, active_reason, active_intervals, worker_evidence = _worker_evidence(
            worker_rows, number, now, created, closed)
        linked_pulls = {pr: row for pr, row in pull_by_issue.get(number, {}).items()
                        if row.get("created") and row["created"] <= now}
        selected_pull = _select_pull(linked_pulls, closed is not None or state == "CLOSED", closed)
        pr_point = _point(selected_pull["created"] if selected_pull else None,
                          selected_pull.get("created_source") if selected_pull else None,
                          "未关联到唯一且有创建时间的拉取请求")
        merges = _event_merge_candidates(number, pull_by_issue, merge_events)
        if selected_pull:
            merge = next((row for row in merges if row.get("pr_number") == selected_pull["number"]
                          and row["at"] >= selected_pull["created"]), None)
        else:
            merge = merges[0] if len(merges) == 1 else None
        merge_point = _point(merge["at"] if merge else None, merge.get("source") if merge else None,
                             "未找到与工单关联的合并时间")
        segments = {
            "created_to_first_worker": _segment(created_point, first_worker,
                                                  "工单创建时间缺失", first_worker.get("reason") or "首位 AI 员工时间未知"),
            "first_worker_to_pr": _segment(first_worker, pr_point,
                                             first_worker.get("reason") or "首位 AI 员工时间未知", pr_point.get("reason") or "拉取请求创建时间未知"),
            "pr_to_merge": _segment(pr_point, merge_point,
                                     pr_point.get("reason") or "拉取请求创建时间未知", merge_point.get("reason") or "合并时间未知"),
            "merge_to_closed": _segment(merge_point, closed_point,
                                         merge_point.get("reason") or "合并时间未知", closed_point.get("reason") or "工单关闭时间未知"),
        }
        total_seconds = _duration(created, closed) if closed else None
        flow_efficiency = round(active_seconds * 100 / total_seconds, 2) if (
            active_seconds is not None and total_seconds is not None and total_seconds > 0) else None
        if total_seconds == 0:
            total_seconds = None
        total_source = (_source("GitHub 工单创建与关闭时间", issue_url)
                        if closed_source and closed_source.get("url")
                        else _source("工单总时长来源", detail=(
                            "开始时间来自 GitHub 工单创建时间；结束时间来自 " + closed_source["label"]
                            if closed_source else "开始时间来自 GitHub 工单创建时间；关闭时间未知")))
        rendered_state = "CLOSED" if closed or state == "CLOSED" else ("OPEN" if state == "OPEN" else "UNKNOWN")
        items.append({"issue": number, "title": issue.get("title") or "", "url": issue_url,
                      "state": rendered_state,
                      "created_at": iso_time(created), "first_worker_at": first_worker.get("at") and iso_time(first_worker["at"]),
                      "pr_created_at": iso_time(pr_point.get("at")), "merged_at": iso_time(merge_point.get("at")),
                      "closed_at": iso_time(closed), "segments": segments,
                      "active_seconds": active_seconds, "active_reason": active_reason,
                      "worker_evidence": worker_evidence,
                      "active_intervals": [{"start": iso_time(start), "end": iso_time(end),
                                            "seconds": round((end - start).total_seconds(), 3)}
                                           for start, end in active_intervals] if active_intervals is not None else None,
                      "total_seconds": total_seconds,
                      "total_source": total_source,
                      "flow_efficiency_pct": flow_efficiency,
                      "efficiency_reason": None if flow_efficiency is not None else (
                          "工单未关闭" if state == "OPEN" else (
                              "工单关闭时间未知" if not closed else "活跃时间或创建到关闭总时间未知")),
                      "active_source": _source("AI 员工运行账中不重叠的 unit-end 起止区间",
                                                detail=f"合并后 {len(active_intervals)} 段")
                      if active_intervals is not None else None})
    items.sort(key=lambda row: (row.get("closed_at") or row.get("created_at") or "", row["issue"]), reverse=True)
    weeks = {"current": _weekly_summary(items, current_start, now + timedelta(microseconds=1), source_complete),
             "previous": _weekly_summary(items, previous_start, current_start, source_complete)}
    return {"schema": "zf-issue-flow/v2", "repo": repo, "as_of": iso_time(now), "fetched_at": fetched_at,
            "source_complete": bool(source_complete), "source_error": source_error,
            "period_labels": {"current": "本周（近七天）", "previous": "前一周（此前七天）"},
            "weeks": weeks, "items": items,
            "historical_proxy": {"value_pct": 10.76, "label": "历史代理值 10.76%",
                                 "source": "2026-11-15 至 2026-11-29 复盘；首个工作文件到合并的整段时间，含等待"},
            "sources": {"issue": "GitHub 工单创建和关闭时间", "pull_request": "GitHub 拉取请求创建和合并时间",
                        "worker": "带仓库身份的 unit-end 起止时间", "merge": "带仓库身份的合并事件账本"}}


def _cache_path(home, repo, kind):
    name = hashlib.sha256(repo.encode("utf-8")).hexdigest()[:20]
    return Path(home) / "metrics" / f"issue-flow-{kind}-{name}.json"


def _read_cache_record(path, repo):
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if value.get("repo") == repo else None
    except (OSError, ValueError, TypeError, AttributeError):
        return None


def _read_cache(path, repo, now):
    value = _read_cache_record(path, repo)
    if value is None:
        return None
    try:
        age = now.timestamp() - float(value.get("fetched_epoch"))
        return value if 0 <= age <= CACHE_TTL_SECONDS else None
    except (ValueError, TypeError, AttributeError):
        return None


def _load_cache(path, repo, now):
    value = _read_cache(path, repo, now)
    if (value and value.get("issue_history_version") == issue_flow_sources.ISSUE_HISTORY_VERSION
            and isinstance(value.get("issues"), list) and isinstance(value.get("pulls"), list)):
        return value
    return None


def _load_report_cache(path, repo, now):
    value = _read_cache(path, repo, now)
    report = value.get("report") if value else None
    if isinstance(report, dict) and report.get("schema") == "zf-issue-flow/v2" \
            and report.get("repo") == repo and isinstance(value.get("html"), str):
        return value
    return None


def _write_cache(path, value):
    if os.environ.get("MAC_AUTOPILOT_READ_ONLY") == "1":
        return
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(path.parent, 0o700)
    fd, temporary = tempfile.mkstemp(dir=path.parent, prefix=".issue-flow-", suffix=".tmp")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            json.dump(value, output, ensure_ascii=False, separators=(",", ":"))
            output.write("\n")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def _load_report_document(home, repo, now=None, units=None):
    now = parse_time(now) or datetime.now(timezone.utc)
    if not isinstance(repo, str) or not re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
        raise ValueError("repo must be an owner/name pair")
    report_path = _cache_path(home, repo, "report")
    document = _load_report_cache(report_path, repo, now)
    if document is not None:
        return document
    path = _cache_path(home, repo, "sources")
    stale_sources = _read_cache_record(path, repo)
    cached = _load_cache(path, repo, now)
    source_error = None
    if cached is None:
        try:
            cached = issue_flow_sources.fetch_sources(repo, now, stale_sources)
            cached["historical_pulls"] = (stale_sources or {}).get("historical_pulls", {})
            _write_cache(path, cached)
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired):
            cached = {"issues": [], "pulls": [], "limited": False, "fetched_at": None}
            source_error = "GitHub 工单或拉取请求时间戳不可用"
    try:
        issue_numbers = [row.get("number") for row in cached.get("issues", []) if isinstance(row, dict)]
        unit_events, efficiency_events = issue_flow_index.read_events(
            home, repo, issue_numbers, now)
    except (OSError, ValueError, sqlite3.Error):
        unit_events, efficiency_events = [], []
        source_error = source_error or "工单流动事件索引不可用"
    if units is None:
        supervisor = os.environ.get("MAC_AUTOPILOT_SUPERVISOR_DIR") or os.path.join(home, "checkout", ".scratch-supervisor")
        runtime = os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR") or os.path.join(supervisor, "autopi")
        units = ledger_history.load_units(runtime)
    pull_refs = issue_flow_sources.closed_pull_references(cached.get("issues", []), repo)
    recent_pull_numbers = {issue_number(row.get("number")) for row in cached.get("pulls", [])
                           if isinstance(row, dict)}
    wanted_pull_numbers = {number for refs in pull_refs.values() for number in refs}
    needed_pull_numbers = wanted_pull_numbers - recent_pull_numbers
    stored_pulls = cached.get("historical_pulls")
    stored_pulls = stored_pulls if isinstance(stored_pulls, dict) else {}
    historical_pulls = {number: stored_pulls.get(str(number)) for number in needed_pull_numbers
                        if isinstance(stored_pulls.get(str(number)), dict)}
    missing_pull_numbers = needed_pull_numbers - set(historical_pulls)
    if missing_pull_numbers:
        try:
            fetched_pulls = issue_flow_sources.fetch_pull_details(repo, missing_pull_numbers)
            historical_pulls.update({row["number"]: row for row in fetched_pulls})
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired):
            source_error = source_error or "工单关联的拉取请求时间戳不可用"
    cached["historical_pulls"] = {str(number): row for number, row in historical_pulls.items()}
    try:
        _write_cache(path, cached)
    except OSError:
        pass
    complete = not cached.get("limited") and source_error is None
    report = build_report(repo, cached.get("issues", []),
                          [*(cached.get("pulls", []) or []), *historical_pulls.values()], unit_events,
                          efficiency_events, units=units, now=now, source_complete=complete,
                          fetched_at=cached.get("fetched_at"), source_error=source_error or (
                              "GitHub 工单或拉取请求清单达到读取上限" if cached.get("limited") else None))
    document = {"repo": repo, "fetched_epoch": now.timestamp(), "report": report,
                "html": render_html(report)}
    try:
        _write_cache(report_path, document)
    except OSError:
        pass
    return document


def load_report(home, repo=None, now=None, units=None):
    return _load_report_document(home, _configured_repo(repo), now, units)["report"]


def load_dashboard_view(home, repo=None, now=None, units=None):
    document = _load_report_document(home, _configured_repo(repo), now, units)
    return dashboard_view(document["report"], document["html"])


def _format_seconds(value):
    if value is None:
        return "未知"
    seconds = float(value)
    if seconds >= 3600:
        return f"{seconds / 3600:.1f}小时".replace(".0小时", "小时")
    if seconds >= 60:
        return f"{seconds / 60:.1f}分钟".replace(".0分钟", "分钟")
    return f"{seconds:.0f}秒"


def _metric_value(metric, kind):
    if kind == "percent":
        p50, p90 = metric.get("p50_pct"), metric.get("p90_pct")
        return f"中位数{p50:.2f}%，九十分位{p90:.2f}%" if p50 is not None and p90 is not None else "无可计算样本"
    p50, p90 = metric.get("p50_seconds"), metric.get("p90_seconds")
    return (f"中位数{_format_seconds(p50)}，九十分位{_format_seconds(p90)}"
            if p50 is not None and p90 is not None else "无可计算样本")


def _coverage(metric, report):
    count = metric.get("sample_count", 0)
    total = metric.get("eligible_count")
    coverage = metric.get("coverage_pct")
    if total is None or not report.get("source_complete"):
        return f"{count}个样本，覆盖率未知"
    if total == 0:
        return "无已关闭样本，覆盖率未知"
    return f"{count}/{total}个样本，覆盖率{coverage:.1f}%" if coverage is not None else f"{count}/{total}个样本，覆盖率未知"


def render_summary(report):
    weeks = report.get("weeks") or {}
    lines = []
    for key, label, kind in METRICS:
        current = (weeks.get("current") or {}).get("metrics", {}).get(key, {})
        previous = (weeks.get("previous") or {}).get("metrics", {}).get(key, {})
        plain_label = label.replace("AI 员工", "智能员工")
        lines.append(f"{plain_label}：本周{_metric_value(current, kind)}，{_coverage(current, report)}；"
                     f"前一周{_metric_value(previous, kind)}，{_coverage(previous, report)}")
    if report.get("source_error"):
        lines.append("数据来源不完整，未能核实的时间均标为未知")
    lines.append("历史代理值 10.76% 取自含等待的首个工作文件到合并时长，不代表真实活跃效率")
    return "；".join(lines)


def _source_html(point):
    source = point.get("source") if isinstance(point, dict) else None
    if not isinstance(source, dict):
        return "来源未知"
    label = html.escape(source.get("label") or "来源未知", quote=True)
    url = source.get("url")
    if isinstance(url, str) and url.startswith("https://"):
        return f'<a href="{html.escape(url, quote=True)}" target="_blank" rel="noopener">{label}</a>'
    detail = source.get("detail")
    return label + ("（" + html.escape(detail, quote=True) + "）" if detail else "")


def _metric_table(report):
    body = []
    for key, label, kind in METRICS:
        for period, period_label in (("current", "本周（近七天）"), ("previous", "前一周（此前七天）")):
            period_row = (report.get("weeks") or {}).get(period) or {}
            metric = period_row.get("metrics", {}).get(key, {})
            if kind == "percent":
                p50 = "未知" if metric.get("p50_pct") is None else f'{metric["p50_pct"]:.2f}%'
                p90 = "未知" if metric.get("p90_pct") is None else f'{metric["p90_pct"]:.2f}%'
            else:
                p50 = _format_seconds(metric.get("p50_seconds"))
                p90 = _format_seconds(metric.get("p90_seconds"))
            cells = (html.escape(label), html.escape(period_label), html.escape(p50), html.escape(p90),
                     html.escape(_coverage(metric, report)))
            body.append("<tr>" + "".join(f"<td>{cell}</td>" for cell in cells) + "</tr>")
    return "<table><thead><tr><th>指标</th><th>时期</th><th>中位数</th><th>九十分位</th><th>样本与覆盖率</th></tr></thead><tbody>" + "".join(body) + "</tbody></table>"


def _segment_cell(segment):
    value = _format_seconds(segment.get("seconds"))
    sources = "；".join((_source_html(segment.get("start") or {}), _source_html(segment.get("end") or {})))
    reason = segment.get("reason")
    details = f"<small>来源：{sources}</small>"
    if reason:
        details += f"<small>{html.escape(reason)}</small>"
    return f"<td><strong>{html.escape(value)}</strong>{details}</td>"


def render_html(report):
    if not isinstance(report, dict):
        return ""
    headers = ("工单", "创建到首位 AI 员工", "首位 AI 员工到拉取请求", "拉取请求到合并", "合并到关闭", "活跃时间/总时间", "流动效率")
    header = "".join(f"<th>{html.escape(value)}</th>" for value in headers)
    tickets = []
    for item in report.get("items") or []:
        issue = item.get("issue")
        title = html.escape(item.get("title") or "", quote=True)
        link = html.escape(item.get("url") or "", quote=True)
        issue_cell = f'<td><a href="{link}" target="_blank" rel="noopener">#{issue}</a><small>{title}</small></td>'
        segment_cells = "".join(_segment_cell(item["segments"][key]) for key, _label in SEGMENTS)
        active = _format_seconds(item.get("active_seconds"))
        total = _format_seconds(item.get("total_seconds"))
        created_at = html.escape(item.get("created_at") or "未知", quote=True)
        closed_at = html.escape(item.get("closed_at") or "未知", quote=True)
        active_source = _source_html({"source": item.get("active_source")}) if item.get("active_source") else "来源未知"
        total_source = _source_html({"source": item.get("total_source")}) if item.get("total_source") else "来源未知"
        intervals = item.get("active_intervals")
        interval_details = ""
        if isinstance(intervals, list):
            interval_details = ("<details><summary>合并后活跃区间（" + str(len(intervals)) + "段）</summary><ul>"
                                + "".join("<li>" + html.escape(value["start"] + " 至 " + value["end"]
                                                                  + "（" + _format_seconds(value["seconds"]) + "）")
                                          + "</li>" for value in intervals) + "</ul></details>")
        evidence = [value for value in item.get("worker_evidence") or [] if isinstance(value, dict)]
        evidence_details = ""
        if evidence:
            evidence_details = ("<details><summary>unit-end 运行账证据（" + str(len(evidence)) + "个事件）</summary><ul>"
                                + "".join("<li>事件 " + html.escape(value.get("event_id") or "未知", quote=True)
                                         + "；单元 " + html.escape(value.get("unit_key") or "未知", quote=True)
                                         + "；阶段 " + html.escape(value.get("stage") or "未知", quote=True)
                                         + "；" + html.escape(value.get("start") or "未知", quote=True)
                                         + " 至 " + html.escape(value.get("end") or "未知", quote=True)
                                         + "；" + html.escape(value.get("status") or "unknown", quote=True)
                                         + ("；" + html.escape(value["reason"], quote=True) if value.get("reason") else "")
                                         + "</li>" for value in evidence) + "</ul></details>")
        efficiency = item.get("flow_efficiency_pct")
        efficiency_text = "未知" if efficiency is None else f"{efficiency:.2f}%"
        reason = html.escape(item.get("efficiency_reason") or item.get("active_reason") or "", quote=True)
        tickets.append("<tr>" + issue_cell + segment_cells
                       + f"<td><strong>{html.escape(active)} / {html.escape(total)}</strong><small>来源：{active_source}；{total_source}</small>"
                       + f"<small>总时长范围：{created_at} 至 {closed_at}</small>{interval_details}{evidence_details}</td>"
                       + f"<td><strong>{html.escape(efficiency_text)}</strong><small>{reason}</small></td></tr>")
    if not tickets:
        tickets.append(f'<tr><td colspan="{len(headers)}">没有可列出的 Zenoforge 工单；时间字段不以零代替未知。</td></tr>')
    error = report.get("source_error")
    freshness = f'<p>数据截至 {html.escape(report.get("fetched_at") or "未知")}；按工单关闭时间分组，比较近七天与此前七天。</p>'
    if error:
        freshness += f'<p>来源状态：{html.escape(error)}。覆盖率未知的项目不会显示为零。</p>'
    proxy = report.get("historical_proxy") or {}
    return ('<section class="issue-flow"><h2>工单流动时间与流动效率</h2>' + freshness
            + '<p>周样本仅包含该周关闭的工单；分位数只计算已知值，覆盖率以该周关闭工单数为分母。活跃时间按同一工单的 AI 员工运行区间取并集，重叠区间只计一次。</p>'
            + f'<p>{html.escape(proxy.get("label") or "历史代理值 10.76%")}；该值来自含等待的历史代理口径，不与真实活跃时间直接比较。</p>'
            + _metric_table(report)
            + '<div style="overflow-x:auto"><table><thead><tr>' + header + '</tr></thead><tbody>'
            + "".join(tickets) + '</tbody></table></div></section>')


def daily_view(report, rendered_html=None):
    return {"report": report, "summary": render_summary(report),
            "html": rendered_html if isinstance(rendered_html, str) else render_html(report)}


def dashboard_view(report, rendered_html=None):
    return {"report": report,
            "html": rendered_html if isinstance(rendered_html, str) else render_html(report)}


def main():
    import argparse

    parser = argparse.ArgumentParser()
    parser.add_argument("--home", default=os.environ.get("AGENT_HOME") or os.environ.get("ZF_HOME")
                        or os.path.expanduser("~/.zenoforge"))
    parser.add_argument("--repo")
    parser.add_argument("--now", type=float)
    args = parser.parse_args()
    now = datetime.fromtimestamp(args.now, timezone.utc) if args.now else datetime.now(timezone.utc)
    document = _load_report_document(args.home, _configured_repo(args.repo), now)
    view = daily_view(document["report"], document["html"])
    print(json.dumps({"report": view["report"], "summary": view["summary"], "html": view["html"]},
                     ensure_ascii=False, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
