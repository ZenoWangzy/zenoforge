import hashlib, json, math, os, re, subprocess, time
from datetime import datetime, timezone
from pathlib import Path

import health_standards

REPO = re.compile(r"^[\w.-]+/[\w.-]+$")
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
WINDOWS = (("1h", 3600), ("14d", 14 * 86400))
STANDARD_DIRECTIONS = {
    "deployment_frequency": True,
    "change_lead_time_p50_hours": False,
    "change_lead_time_p90_hours": False,
    "change_failure_rate_pct": False,
    "recovery_time_p50_hours": False,
    "recovery_time_p90_hours": False,
}


def _parse_time(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return parsed.timestamp() if parsed.tzinfo else None
    except (OverflowError, ValueError):
        return None


def _iso_time(epoch):
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _run_id(run):
    value = run.get("databaseId", run.get("id"))
    return str(value) if value is not None else ""


def _run_end(run):
    return _parse_time(run.get("updatedAt") or run.get("completedAt") or run.get("startedAt"))


def _lines(log):
    raw = log if isinstance(log, (list, tuple)) else str(log or "").splitlines()
    result = []
    for value in raw:
        line = ANSI.sub("", str(value))
        fields = line.split("\t")
        if len(fields) >= 3:
            line = " ".join(fields[2:])
        line = line.strip()
        if line:
            result.append(line)
    return result


def _cause(log):
    lines = _lines(log)
    for line in lines:
        match = re.search(r"RELEASE-FAIL-CAUSE\s*:\s*(.*)", line)
        if match and match.group(1).strip():
            return match.group(1).strip()
    return lines[-1] if lines else None


def _line_hash(value):
    return hashlib.sha256(value.strip().encode("utf-8", errors="replace")).hexdigest()


def _success_hashes(run):
    hashes = run.get("success_line_hashes")
    if isinstance(hashes, list):
        return set(hashes)
    lines = _lines(run.get("log", run.get("logs", "")))
    result = {_line_hash(line) for line in lines}
    for line in lines:
        match = re.search(r"RELEASE-FAIL-CAUSE\s*:\s*(.*)", line)
        if match and match.group(1).strip():
            result.add(_line_hash(match.group(1).strip()))
    return result


def _failure_cause(run):
    value = run.get("cause")
    return value.strip() if isinstance(value, str) and value.strip() else _cause(run.get("log", run.get("logs", "")))


def _percentile(values, p):
    if not values:
        return None
    ordered = sorted(values)
    pos = (len(ordered) - 1) * p
    lower = int(pos)
    upper = min(lower + 1, len(ordered) - 1)
    return round(ordered[lower] + (ordered[upper] - ordered[lower]) * (pos - lower), 2)


def _merge_sha(pr):
    value = pr.get("merge_commit") or pr.get("mergeCommit")
    if isinstance(value, dict):
        return value.get("oid") or value.get("sha")
    return value if isinstance(value, str) else None


def _window(runs, prs, now, seconds, successful_lines):
    cutoff = now - seconds
    concluded = [r for r in runs if r.get("conclusion") in ("success", "failure")
                 and (end := _run_end(r)) is not None and cutoff <= end <= now]
    successes = [r for r in concluded if r["conclusion"] == "success"]
    failures = [r for r in concluded if r["conclusion"] == "failure"]
    total = len(successes) + len(failures)
    lead_times = []
    by_commit = {}
    for run in sorted(successes, key=_run_end):
        release_end = _run_end(run)
        for commit in run.get("included_commits", []):
            by_commit.setdefault(commit, release_end)
    for pr in prs:
        merge_sha = _merge_sha(pr)
        merged_at = _parse_time(pr.get("mergedAt") or pr.get("merged_at"))
        released_at = by_commit.get(merge_sha)
        if merged_at is not None and released_at is not None and cutoff <= released_at <= now and released_at >= merged_at:
            lead_times.append((released_at - merged_at) / 3600)
    recoveries = []
    all_successes = sorted((r for r in runs if r.get("conclusion") == "success" and _run_end(r) is not None), key=_run_end)
    for failure in failures:
        failed_at = _run_end(failure)
        recovered = next((s for s in all_successes if _run_end(s) > failed_at), None)
        if recovered:
            recoveries.append((_run_end(recovered) - failed_at) / 3600)
    causes = {}
    for failure in failures:
        cause = _failure_cause(failure)
        if cause and _line_hash(cause) not in successful_lines:
            causes[cause] = causes.get(cause, 0) + 1
    causes = dict(sorted(causes.items(), key=lambda item: (-item[1], item[0])))
    return {
        "deployment_frequency": len(successes),
        "change_lead_time_p50_hours": _percentile(lead_times, 0.5),
        "change_lead_time_p90_hours": _percentile(lead_times, 0.9),
        "change_failure_rate_pct": round(100 * len(failures) / total, 2) if total else None,
        "recovery_time_p50_hours": _percentile(recoveries, 0.5),
        "recovery_time_p90_hours": _percentile(recoveries, 0.9),
        "release_count": total,
        "success_count": len(successes),
        "failure_count": len(failures),
        "lead_time_sample_n": len(lead_times),
        "recovery_time_sample_n": len(recoveries),
        "failure_causes": causes,
    }


def compute(runs, prs, now):
    successful_lines = set()
    for run in runs:
        if run.get("conclusion") == "success":
            successful_lines.update(_success_hashes(run))
    return {name: _window(runs, prs, now, seconds, successful_lines) for name, seconds in WINDOWS}


def evaluate_standards(windows, standards):
    values = windows.get("14d") or {}
    result = {}
    for metric, higher in STANDARD_DIRECTIONS.items():
        entry = standards.get(metric) if isinstance(standards, dict) else None
        if not isinstance(entry, dict):
            continue
        healthy, unhealthy = entry.get("healthy"), entry.get("unhealthy")
        basis = entry.get("basis")
        valid = (isinstance(basis, str) and len(basis.strip()) >= 20
                 and all(isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)
                         for v in (healthy, unhealthy)))
        valid = valid and (unhealthy <= healthy if higher else healthy <= unhealthy)
        value = values.get(metric)
        if not valid:
            result[metric] = {"status": "STANDARD-INVALID"}
        elif value is None:
            result[metric] = {"status": "NO-DATA", "healthy": healthy, "unhealthy": unhealthy}
        else:
            status = ("UNHEALTHY" if value < unhealthy else "WARN" if value < healthy else "OK") if higher else \
                     ("UNHEALTHY" if value > unhealthy else "WARN" if value > healthy else "OK")
            result[metric] = {"status": status, "value": value, "healthy": healthy, "unhealthy": unhealthy}
    return result


def _write_alerts(repo, standards, agent_home, now, stale):
    if stale:
        return
    path = os.path.join(agent_home, "logs", "head-watch.alerts")
    hour = datetime.fromtimestamp(now, timezone.utc).strftime("%Y-%m-%dT%H")
    stamp = _iso_time(now)
    for metric, entry in standards.items():
        if entry.get("status") != "UNHEALTHY":
            continue
        key = f"DORA-UNHEALTHY repo={repo} metric={metric} "
        line = f"[{stamp}] {key} value={entry['value']:g} unhealthy-bound={entry['unhealthy']:g} window=14d\n"
        health_standards.append_hourly_alert(path, hour, key, line)


def _alert_error(repo, standards, agent_home, now, stale):
    try:
        _write_alerts(repo, standards, agent_home, now, stale)
        return None
    except OSError:
        return "head-watch alert write failed"


def _read_json(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError, TypeError):
        return {}


def _write_json(path, value):
    if not path:
        return
    target = Path(path)
    temporary = target.with_name(target.name + ".tmp")
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        temporary.write_text(json.dumps(value, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(temporary, target)
    except OSError:
        try:
            temporary.unlink()
        except OSError:
            pass


def _gh(args, timeout=120):
    error = "GitHub command failed"
    env = os.environ.copy()
    env.pop("GH_TOKEN", None)
    for attempt in range(3):
        try:
            done = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=timeout, check=False, env=env)
            if done.returncode == 0:
                return done.stdout
            error = done.stderr.strip() or error
        except (OSError, subprocess.TimeoutExpired) as exc:
            error = str(exc)
        if attempt < 2:
            time.sleep(5 * (attempt + 1))
    raise RuntimeError(error[-600:])


def _gh_json(args):
    value = json.loads(_gh(args))
    if not isinstance(value, list):
        raise ValueError("GitHub returned an unexpected list response")
    return value


def _hashes(log):
    lines = _lines(log)
    result = {_line_hash(line) for line in lines}
    for line in lines:
        match = re.search(r"RELEASE-FAIL-CAUSE\s*:\s*(.*)", line)
        if match and match.group(1).strip():
            result.add(_line_hash(match.group(1).strip()))
    return sorted(result)


def _compare_commits(repo, base, head):
    endpoint = f"repos/{repo}/compare/{base}...{head}"
    return [line.strip() for line in _gh(["api", "--paginate", "--jq", ".commits[].sha", endpoint]).splitlines() if line.strip()]


def collect_snapshot(repo, workflow, cached, now):
    rows = _gh_json(["run", "list", "-R", repo, "-w", workflow, "--limit", "1000",
                     "--json", "databaseId,headSha,startedAt,updatedAt,conclusion,attempt"])
    cutoff = now - WINDOWS[-1][1]
    parsed = []
    for row in rows:
        if not isinstance(row, dict) or row.get("conclusion") not in ("success", "failure"):
            continue
        end = _run_end(row)
        if end is not None and end <= now:
            parsed.append({**row, "_end": end})
    parsed.sort(key=lambda run: run["_end"])
    recent = [run for run in parsed if run["_end"] >= cutoff]
    previous = next((run for run in reversed(parsed) if run["_end"] < cutoff and run.get("conclusion") == "success"), None)
    runs = ([previous] if previous else []) + recent
    recent_ids = {_run_id(run) for run in recent}
    old_logs = cached.get("logs")
    if not isinstance(old_logs, dict): old_logs = {}
    logs = {key: value for key, value in old_logs.items() if key in recent_ids}
    for run in recent:
        run_id = _run_id(run)
        if not run_id:
            continue
        cached_log = logs.get(run_id)
        if not isinstance(cached_log, dict) or cached_log.get("attempt") != run.get("attempt") or cached_log.get("conclusion") != run.get("conclusion"):
            log = _gh(["run", "view", run_id, "-R", repo, "--log"], timeout=180)
            details = {"success_line_hashes": _hashes(log)} if run["conclusion"] == "success" else {"cause": _cause(log)}
            logs[run_id] = {**details, "attempt": run.get("attempt"), "conclusion": run.get("conclusion")}
        run.update(logs[run_id])
    prs = _gh_json(["pr", "list", "-R", repo, "--state", "merged", "--limit", "1000", "--json", "mergedAt,mergeCommit"])
    comparisons = {}
    old_comparisons = cached.get("comparisons")
    if not isinstance(old_comparisons, dict): old_comparisons = {}
    all_successes = [run for run in runs if run.get("conclusion") == "success"]
    recent_successes = [run for run in recent if run.get("conclusion") == "success"]
    for run in recent_successes:
        index = all_successes.index(run)
        if index == 0:
            continue
        base, head = all_successes[index - 1].get("headSha"), run.get("headSha")
        if not isinstance(base, str) or not isinstance(head, str):
            continue
        key = f"{base}...{head}"
        if key not in comparisons:
            old = old_comparisons.get(key)
            comparisons[key] = old if isinstance(old, list) and all(isinstance(commit, str) for commit in old) else None
        if comparisons[key] is None:
            comparisons[key] = _compare_commits(repo, base, head)
        run["included_commits"] = comparisons[key]
    return {"runs": runs, "prs": prs, "cache": {"logs": logs, "comparisons": comparisons}}


def _empty_windows():
    return {name: {"deployment_frequency": None, "change_lead_time_p50_hours": None,
                   "change_lead_time_p90_hours": None, "change_failure_rate_pct": None,
                   "recovery_time_p50_hours": None, "recovery_time_p90_hours": None,
                   "release_count": 0, "success_count": 0, "failure_count": 0,
                   "lead_time_sample_n": 0, "recovery_time_sample_n": 0, "failure_causes": {}}
            for name, _ in WINDOWS}


def load_target(repo, target, cache_path, now=None, agent_home=None, collector=None):
    now = time.time() if now is None else float(now)
    agent_home = agent_home or os.environ.get("AGENT_HOME") or os.environ.get("ZF_HOME") or str(Path.home() / ".zenoforge")
    if not isinstance(repo, str) or not REPO.fullmatch(repo):
        return {"configured": False, "error": "invalid target repository", "windows": _empty_windows(), "standards": {}}
    workflow = target.get("release_workflow") if isinstance(target, dict) else None
    if not isinstance(workflow, str) or not workflow.strip():
        return {"configured": False, "error": "release_workflow is not configured", "windows": _empty_windows(), "standards": {}}
    workflow = workflow.strip()
    cache = _read_json(cache_path) if cache_path else {}
    if not isinstance(cache, dict):
        cache = {}
    repos = cache.get("repos") if isinstance(cache.get("repos"), dict) else {}
    previous = repos.get(repo) if isinstance(repos.get(repo), dict) else {}
    data = previous.get("data") if isinstance(previous.get("data"), dict) and previous["data"].get("workflow") == workflow else None
    fetched_epoch = previous.get("fetched_epoch")
    fresh = isinstance(fetched_epoch, (int, float)) and not isinstance(fetched_epoch, bool) and 0 <= now - fetched_epoch < 3600 and data is not None
    if fresh and data:
        result = dict(data)
        result["stale"] = False
        result["standards"] = evaluate_standards(result.get("windows", {}), target.get("standards", {}))
        alert_error = _alert_error(repo, result.get("standards", {}), agent_home, now, False)
        if alert_error: result["error"] = alert_error
        return result
    try:
        snapshot = (collector or collect_snapshot)(repo, workflow, previous, now)
        windows = compute(snapshot.get("runs", []), snapshot.get("prs", []), now)
        standards = evaluate_standards(windows, target.get("standards", {}))
        result = {"configured": True, "workflow": workflow, "fetched_at": _iso_time(now),
                  "freshness_window_s": 3600, "stale": False, "error": None,
                  "windows": windows, "standards": standards}
        repos[repo] = {"fetched_epoch": now, "data": result, **(snapshot.get("cache") or {})}
        cache["repos"] = repos
        _write_json(cache_path, cache)
        alert_error = _alert_error(repo, standards, agent_home, now, False)
        if alert_error: result["error"] = alert_error
        return result
    except Exception as exc:
        if data:
            result = dict(data)
            result["standards"] = evaluate_standards(result.get("windows", {}), target.get("standards", {}))
        else:
            result = {"configured": True, "workflow": workflow, "fetched_at": None,
                      "freshness_window_s": 3600, "windows": _empty_windows(),
                      "standards": {}, "stale": True}
        result["stale"] = True
        result["error"] = (str(exc).strip().splitlines() or [type(exc).__name__])[-1][:240]
        return result
