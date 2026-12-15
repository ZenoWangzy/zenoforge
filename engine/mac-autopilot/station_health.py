#!/usr/bin/env python3
"""Per-station health: throughput, idle and stall time, from ledgers, logs, and production deployment records.

A station is stalled when work waits in its named input buffer and nothing has left it for longer than its
bound; a paused pipeline reports PAUSED and raises nothing. Intake that took nothing on purpose (target met, marker
`intake-held-since`) reports HELD, not STALLED, until the hold is 2 x its bound old. See "Stations" in NODE-HEALTH.md.
"""
import argparse, glob, json, os, re, subprocess, time
from datetime import datetime, timedelta, timezone

import health_history
import ledger_history
import release_queue
from node_health import pct, ts
from config_paths import zf_scheduler_config
from factory_control_action import observe_alerts

STATIONS = ("intake", "triage", "advisor", "implement", "review", "repair", "merge", "ci", "release")
LOG_EVENTS = (" dispatch ", " release-closer:", " release-retained:", " intake held:")
# Minutes without an out event, while work waits, before a station is STALLED: 2 x the p90 gap between out events,
# rounded up to 10 (NODE-HEALTH.md "Stations" has the measured gaps). Runtime config `station_health.stall_minutes` overrides.
DEFAULT_STALL_MINUTES = {"intake": 90, "triage": 360, "advisor": 810, "implement": 60, "review": 60, "repair": 90,
                         "merge": 150, "ci": 100, "release": 950}
UNIT_BUFFER = {"implement-pending": "implement", "review-pending": "review", "rereview-pending": "review",
               "repair-pending": "repair", "ready-to-merge": "merge"}
STATE_BUFFER = {"needs-triage": "triage", "needs-advisor": "advisor"}
UNIT_OUT = {"review-approve": "review", "review-request-changes": "review", "review-block": "review",
            "merged": "merge", "landed": "merge", "ci-ready": "ci", "ci-wip-start": "ci",
            "hold-handoff": "intake"}  # a handoff re-enters an existing unit: its first row was the original intake
# `release-closer: deployed=<sha, any length> closed=[issue, ...]`, one out per closed issue; an empty list is one deploy out.
RELEASE_RE = re.compile(r"^\[(\S+)\] release-closer: deployed=([0-9a-f]+) closed=\[([0-9,\s]*)\]")
# `release-retained: deployed=<sha> tracker=#<n> held=[...]`: a deploy whose acceptance failed. One deploy out, not an
# acceptance and not one out per held ticket (the later release-closer line counts those).
RETAINED_RE = re.compile(r"^\[(\S+)\] release-retained: deployed=([0-9a-f]+) tracker=#(?:\d+|none) held=\[")
DEPLOYMENT_READER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "production-deployment-read.sh")
RELEASE_OUT_PRIORITY = {"production-deployment": 0, "release-retained": 1,
                        "production-readback": 2, "release-closer": 3}
WORK_OUT = {"implement": "implement", "repair": "repair"}
# The live line is `dispatch claim=owned issue=N mode=.. reason=.. pid=P type=T unit=U`; older logs had no claim/issue/reason.
DISPATCH_RE = re.compile(r"^\[(\S+)\] dispatch .*?\btype=(review|rereview)\b.*?\bunit=(\S+)")
INTAKE_HOLD_RE = re.compile(r"^\[(\S+)\] intake held: (?:startable pending \d+ meets target \d+ \(live \d+ max \d+\)|"
                            r"\d+ total units upstream \(ceiling \d+\)|\d+ units upstream \(max_upstream \d+\)|"
                            r"could not count factory-clearable backlog|"
                            r"backlog \d+ >= \d+ \([a-z0-9-]+=\d+(?: [a-z0-9-]+=\d+)*\))$")


def production_deployments():
    repo = os.environ.get("RELEASE_TRAIN_REPO") or os.environ.get("ZF_REPO", "")
    if not repo:
        return []
    timeout = 660
    deadline = os.environ.get("AUTOPI_DASHBOARD_DEADLINE_MONOTONIC")
    if deadline:
        try:
            timeout = min(timeout, max(0, float(deadline) - time.monotonic()))
        except ValueError:
            return []
    if timeout <= 0:
        return []
    try:
        result = subprocess.run(["bash", DEPLOYMENT_READER, repo], capture_output=True, text=True, timeout=timeout)
        records = json.loads(result.stdout or "[]") if result.returncode == 0 else []
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return []
    return records if isinstance(records, list) else []


def release_run_valid(payload):
    run = payload.get("workflow_run")
    if not isinstance(run, dict):
        return False
    inputs = run.get("inputs")
    dry_run = inputs.get("dry_run") if isinstance(inputs, dict) else None
    workflow = str(run.get("path") or run.get("name") or "").lower()
    return (run.get("status") == "completed" and run.get("conclusion") == "success"
            and "release" in workflow and (dry_run is False or isinstance(dry_run, str) and dry_run.lower() == "false"))


def release_readback(payload):
    image_shas = payload.get("image_shas")
    return (payload.get("reconciled") is True and isinstance(image_shas, dict)
            and any(isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}", sha) for sha in image_shas.values()))


def add_release_event(events, at, sha, count, source):
    previous_sha = next((known for known in events if known.startswith(sha) or sha.startswith(known)), None)
    event = {"at": at, "count": count, "source": source, "sha": sha}
    if previous_sha is None:
        events[sha] = event
        return
    previous = events.pop(previous_sha)
    if RELEASE_OUT_PRIORITY[source] < RELEASE_OUT_PRIORITY[previous["source"]]:
        event = previous
    elif RELEASE_OUT_PRIORITY[source] == RELEASE_OUT_PRIORITY[previous["source"]]:
        event["at"] = max(at, previous["at"])
        event["count"] = max(count, previous["count"]) if source == "release-closer" else 1
        if source != "release-closer":
            event["source"] = previous["source"]
    event["sha"] = max((sha, previous["sha"]), key=len)
    events[event["sha"]] = event


def minutes(a, b):
    return (a - b).total_seconds() / 60


def history(unit):
    rows = [(ts(h.get("at")), h) for h in unit.get("history") or [] if isinstance(h, dict) and h.get("stage")]
    return sorted(((t, h) for t, h in rows if t), key=lambda r: r[0])


def read_states(agent_home):
    state_dir = os.environ.get("ZF_ISSUE_STATE_DIR") or os.path.join(agent_home, "state")
    for path in glob.glob(os.path.join(state_dir, "*.json")):
        try:
            with open(path) as source:
                state = json.load(source)
        except (OSError, ValueError):
            continue
        if isinstance(state, dict) and os.path.basename(path)[:-5].isdigit():
            yield int(os.path.basename(path)[:-5]), state


def intake_open(runtime, now, bound):
    """Issue numbers intake's last candidate walk kept (open, ready-for-agent, no skip label). None when the cache is
    absent or older than the intake stall bound (intake itself stopped writing it), so the count falls back to every
    ready-for-agent state file: a dead intake must still raise its stall."""
    try:
        doc = json.load(open(os.path.join(runtime, "intake-candidates.json")))
        written = datetime.fromtimestamp(float(doc["created_at"]), timezone.utc)
        rows = doc.get("rows") or ""
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return None
    if minutes(now, written) > bound:
        return None
    return {int(line.split("\t", 1)[0]) for line in rows.splitlines() if line.split("\t", 1)[0].isdigit()}


def waiting(units, states, candidates, release_issue_numbers):
    """station -> list of times each waiting item entered its buffer (None when unknown)."""
    out = {s: [] for s in STATIONS}
    has_unit = set()
    for u in units:
        m = re.fullmatch(r"issue-(\d+)", str(u.get("id")))
        has_unit |= {int(m.group(1))} if m else set()
        has_unit |= {u["issue"]} if isinstance(u.get("issue"), int) else set()
        rows = history(u)
        entered = rows[-1][0] if rows else None
        if u.get("ci_wip_wait") and u.get("stage") == "ready-to-merge":
            out["ci"].append(entered)  # a unit waiting for a CI slot is the CI buffer, not the merge buffer
        elif u.get("stage") in UNIT_BUFFER:
            out[UNIT_BUFFER[u["stage"]]].append(entered)
    for n, st in states:
        kind = st.get("state")
        if kind in STATE_BUFFER:
            out[STATE_BUFFER[kind]].append(ts(st.get("state_changed_at")))
        elif kind == "awaiting-release" and n in release_issue_numbers:
            out["release"].append(ts(st.get("state_changed_at")))
        elif kind == "ready-for-agent" and n not in has_unit and (candidates is None or n in candidates):
            out["intake"].append(ts(st.get("state_changed_at")))
    return out


def outs(units, runtime, agent_home, now=None, scheduler_lines=None, release_detail=None):
    """station -> sorted [(time, count)] of items that left the station."""
    now = now or datetime.now(timezone.utc)
    ev = {s: [] for s in STATIONS}
    for u in units:
        rows = [(t, h) for t, h in history(u) if t <= now]
        if rows:
            ev["intake"].append((rows[0][0], 1))
        started = None
        for t, h in rows:
            if h["stage"] == "write-start":
                started = h.get("work_type")
            elif h["stage"] == "write-end" and started in WORK_OUT:
                ev[WORK_OUT[started]].append((t, 1))
            elif h["stage"] in UNIT_OUT:
                ev[UNIT_OUT[h["stage"]]].append((t, 1))
    for path in glob.glob(os.path.join(agent_home, "logs", "triage-triage-batch-*.log")):
        try:
            applied = re.search(r"^applied_count=(\d+)$", open(path, errors="ignore").read(), re.M)
            when = datetime.fromtimestamp(os.path.getmtime(path), timezone.utc)
        except OSError:
            continue
        if when <= now and applied and int(applied.group(1)):
            ev["triage"].append((when, int(applied.group(1))))
    for path in glob.glob(os.path.join(agent_home, "logs", "advisor-batch-*.result.json")):
        try:
            with open(path) as source:
                r = json.load(source)
        except (OSError, ValueError):
            continue
        if isinstance(r, dict) and r.get("outcome") == "completed" and (ts(r.get("recorded_at")) and ts(r.get("recorded_at")) <= now and r.get("applied_count")):
            ev["advisor"].append((ts(r["recorded_at"]), int(r["applied_count"])))
    release_events = {}
    for name in ("alerts/events.md", "scheduler.log"):
        try:
            if name == "scheduler.log":
                if scheduler_lines is None:
                    scheduler_lines, _ = ledger_history.scheduler_log_lines(os.path.join(runtime, name), now, history=True, strict=True, contains=LOG_EVENTS)
                lines = scheduler_lines
            else:
                lines = open(os.path.join(runtime, name), errors="ignore")
            for raw in lines or []:
                m = RELEASE_RE.match(raw)
                if m and ts(m.group(1)) and ts(m.group(1)) <= now:
                    add_release_event(release_events, ts(m.group(1)), m.group(2),
                                      len(re.findall(r"\d+", m.group(3))) or 1, "release-closer")
                elif (m := RETAINED_RE.match(raw)) and ts(m.group(1)) and ts(m.group(1)) <= now:
                    add_release_event(release_events, ts(m.group(1)), m.group(2), 1, "release-retained")
        except OSError:
            continue
    for record in production_deployments():
        if not isinstance(record, dict):
            continue
        payload = record.get("payload") if isinstance(record.get("payload"), dict) else {}
        sha, at = record.get("sha"), ts(record.get("success_at") or record.get("created_at"))
        if not at or at > now or not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{40}", sha):
            continue
        if release_readback(payload):
            source = "production-readback"
        elif release_run_valid(payload):
            source = "production-deployment"
        else:
            continue
        add_release_event(release_events, at, sha, 1, source)
    for event in release_events.values():
        ev["release"].append((event["at"], event["count"]))
        if release_detail is not None:
            release_detail.append({"at": event["at"].strftime("%Y-%m-%dT%H:%M:%SZ"), "count": event["count"],
                                  "source": event["source"], "sha": event["sha"][:12]})
    return {s: sorted(v, key=lambda x: x[0]) for s, v in ev.items()}


def admission_gaps(units, runtime, since, now=None, scheduler_lines=None):
    """Minutes an item sat before a worker took it: the history entry before write-start / ci-ready, and for review
    the latest entry before the dispatch line in scheduler.log. Review had no start event before this."""
    now = now or datetime.now(timezone.utc)
    gaps = {"implement": [], "repair": [], "ci": [], "review": []}
    by_unit = {}
    for u in units:
        rows = history(u)
        by_unit[u.get("id")] = rows
        for i, (t, h) in enumerate(rows):
            if i and since <= t <= now and h["stage"] == "write-start" and h.get("work_type") in WORK_OUT:
                gaps[WORK_OUT[h["work_type"]]].append(minutes(t, rows[i - 1][0]))
            elif i and since <= t <= now and h["stage"] == "ci-ready":
                gaps["ci"].append(minutes(t, rows[i - 1][0]))
    if scheduler_lines is None:
        scheduler_lines, _ = ledger_history.scheduler_log_lines(os.path.join(runtime, "scheduler.log"), now, history=True, strict=True, contains=LOG_EVENTS)
    for raw in scheduler_lines or []:
        m = DISPATCH_RE.match(raw)
        t = m and ts(m.group(1))
        if not t or not since <= t <= now:
            continue
        before = [x for x, _ in by_unit.get(m.group(3), []) if x <= t]
        if before:
            gaps["review"].append(minutes(t, before[-1]))
    return {k: {"n": len(v), "p50": pct(v, .5), "p90": pct(v, .9)} for k, v in gaps.items()}


def station_rows(wait, ev, now, bounds, paused, held_since=None):
    rows = {}
    for s in STATIONS:
        times = wait[s]
        known = [t for t in times if t]
        oldest = max((minutes(now, t) for t in known), default=None)
        events = [(t, c) for t, c in ev[s] if t <= now]
        last = events[-1][0] if events else None
        count = lambda h: sum(c for t, c in events if t >= now - timedelta(hours=h))
        # Idle time before the oldest waiting item arrived is not a stall: cap by that item's wait.
        stall = 0.0
        if times:
            stall = min(minutes(now, last) if last else float("inf"), oldest if oldest is not None else float("inf"))
            stall = 0.0 if stall == float("inf") else max(stall, 0.0)
        status = "PAUSED" if paused else "STALLED" if times and stall > bounds[s] else "OK"
        # Held is measured from the hold's start, so a long hold cannot hide a real stop.
        if s == "intake" and status == "STALLED" and held_since and minutes(now, held_since) < 2 * bounds[s]:
            status = "HELD"
        rows[s] = {"waiting": len(times), "oldest_wait_min": None if oldest is None else round(oldest, 1),
                   "out_1h": count(1), "out_24h": count(24),
                   "last_out": last.strftime("%Y-%m-%dT%H:%M:%SZ") if last else None,
                   "stall_min": round(stall, 1), "stall_bound_min": bounds[s], "status": status}
    return rows


def add_intake_hold(rows, held_since, scheduler_lines, now):
    if not held_since:
        return
    candidates = (s for s in ("implement", "review", "repair", "merge", "ci", "release") if rows[s]["waiting"])
    held_by = min(candidates, key=lambda s: (-rows[s]["waiting"], rows[s]["last_out"] or ""), default=None)
    latest, reason = None, None
    for raw in scheduler_lines or []:
        line = raw.rstrip("\r\n")
        match = INTAKE_HOLD_RE.match(line)
        at = ts(match.group(1)) if match else None
        if at and held_since <= at <= now and (latest is None or at >= latest):
            latest, reason = at, line
    rows["intake"].update(held_by=held_by, held_by_last_out=rows[held_by]["last_out"] if held_by else None,
                          hold_reason=reason)


def hold_detail(row):
    if "held_by" not in row:
        return ""
    held_by = row["held_by"]
    last_out = (row["held_by_last_out"] or "never") if held_by else "unknown"
    return f" held-by={held_by or 'unknown'} held-by-last-out={last_out}"


def render(doc):
    head = f"STATIONS {doc['at']} {'PAUSED' if doc['paused'] else ''}".rstrip()
    lines = [head, f"{'station':<10}{'status':<9}{'wait':>5}{'oldest':>8}{'out1h':>6}{'out24h':>7}{'stall':>8}{'bound':>7}  last-out"]
    for s, r in doc["stations"].items():
        old = "-" if r["oldest_wait_min"] is None else f"{r['oldest_wait_min']:.0f}m"
        waiting_count = "-" if r["waiting"] is None else str(r["waiting"])
        stall = "-" if r["stall_min"] is None else f"{r['stall_min']:.0f}m"
        lines.append(f"{s:<10}{r['status']:<9}{waiting_count:>5}{old:>8}{r['out_1h']:>6}{r['out_24h']:>7}"
                     f"{stall:>8}{r['stall_bound_min']:>6}m  {r['last_out'] or '-'}")
        if "held_by" in r:
            lines[-1] += hold_detail(r) + f"  {r['hold_reason'] or 'hold reason unavailable'}"
    release_detail = doc["stations"]["release"].get("out_detail") or []
    lines.append(release_queue.report_line(doc.get("release_queue")))
    if release_detail:
        lines.append("release out detail: " + "; ".join(
            f"{e['at']} count={e['count']} source={e['source']} sha={e['sha']}" for e in release_detail))
    if doc.get("future_stamped"):
        lines.append(f"future_stamped={doc['future_stamped']}")
    lines.append("admission gap before a worker takes the item, minutes (24h): " + "; ".join(
        f"{k} n={g['n']} p50={'-' if g['p50'] is None else round(g['p50'], 1)} p90={'-' if g['p90'] is None else round(g['p90'], 1)}"
        for k, g in doc["admission_gaps"].items()))
    return "\n".join(lines) + "\n"


def alert(runtime, doc, now, agent_home=None):
    stalled = [s for s, r in doc["stations"].items() if r["status"] == "STALLED"]
    repo = os.environ.get("ZF_REPO") or os.environ.get("REPO", "")
    agent_home = agent_home or os.environ.get("AGENT_HOME") or os.path.expanduser("~/.zenoforge")
    observed_at = f"{now:%Y-%m-%dT%H:%M:%SZ}"
    observations = {}
    for station, row in doc["stations"].items():
        alert_id = f"STATION-STALLED station={station}"
        if row["status"] == "STALLED":
            observations[alert_id] = {"state": f"STALLED waiting={row['waiting']} stall-min={row['stall_min']}",
                                      "active": True, "no_actuator": True}
        elif row["status"] == "OK" and not doc["paused"]:
            observations[alert_id] = {"state": f"OK waiting={row['waiting']} stall-min={row['stall_min']}",
                                      "active": False}
    if observations:
        observe_alerts(runtime, agent_home, repo, observations, observed_at)
    path = os.path.join(runtime, "alerts", "node-health.md")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    hour = f"[{now:%Y-%m-%dT%H}"
    try:
        seen = [l for l in open(path, errors="ignore") if l.startswith(hour)]
    except OSError:
        seen = []
    with open(path, "a") as out:
        for s in stalled:
            if any(f"STATION-STALLED station={s} " in l for l in seen):
                continue
            r = doc["stations"][s]
            out.write(f"[{now:%Y-%m-%dT%H:%M:%SZ}] STATION-STALLED station={s} waiting={r['waiting']} stall-min={r['stall_min']:.0f} "
                      f"bound-min={r['stall_bound_min']} last-out={r['last_out'] or 'never'}{hold_detail(r)} (see NODE-HEALTH.md Stations)\n")


def main():
    agent_home = os.environ.get("AGENT_HOME") or os.environ.get("ZF_HOME") or os.path.expanduser("~/.zenoforge")
    ap = argparse.ArgumentParser()
    ap.add_argument("--runtime", required=True)
    ap.add_argument("--agent-home", default=agent_home)
    ap.add_argument("--pause-file", default=os.environ.get("AUTOPILOT_PAUSE_FILE") or os.path.join(agent_home, "PAUSE"))
    ap.add_argument("--now")
    ap.add_argument("--alert", action="store_true")
    args = ap.parse_args()
    now = ts(args.now) if args.now else datetime.now(timezone.utc)
    if args.now and (sample := health_history.at(args.runtime, "station", now)) is not None:
        print(json.dumps(sample, ensure_ascii=False))
        return
    try:
        cfg = zf_scheduler_config(args.runtime, args.agent_home).get("station_health") or {}
    except (OSError, ValueError, AttributeError):
        cfg = {}
    bounds = dict(DEFAULT_STALL_MINUTES)
    bounds.update({k: v for k, v in (cfg.get("stall_minutes") or {}).items() if k in bounds and isinstance(v, (int, float))})
    units = ledger_history.load_units(args.runtime)
    states = list(read_states(args.agent_home))
    release_issue_numbers = None if args.now else release_queue.read_open_issues(args.runtime, now)
    release_summary = release_queue.unavailable() if args.now else release_queue.summarize(
        states, release_issue_numbers, args.agent_home, release_queue.repository_root(), now)
    scheduler_lines, future_stamped = ledger_history.scheduler_log_lines(os.path.join(args.runtime, "scheduler.log"), now, history=True, strict=True, contains=LOG_EVENTS)
    try:
        held_since = ts(open(os.path.join(args.runtime, "intake-held-since")).read().strip())
    except OSError:
        held_since = None
    paused = None if args.now else os.path.exists(args.pause_file)
    release_detail = []
    wait = {s: [] for s in STATIONS} if args.now else waiting(
        units, states, intake_open(args.runtime, now, bounds["intake"]), release_issue_numbers or set())
    stations = station_rows(wait,
                            outs(units, args.runtime, args.agent_home, now, scheduler_lines, release_detail),
                            now, bounds, paused, held_since)
    if not release_summary["available"]:
        stations["release"].update(waiting=None, oldest_wait_min=None, stall_min=None, status="NO-DATA")
    if args.now:
        for row in stations.values():
            row.update(waiting=None, oldest_wait_min=None, stall_min=None, stall_bound_min=None, status=None)
    else:
        add_intake_hold(stations, held_since, scheduler_lines, now)
    release_detail.sort(key=lambda event: event["at"])
    if release_detail:
        stations["release"]["out_detail"] = release_detail
    doc = {"at": f"{now:%Y-%m-%dT%H:%M:%SZ}", "paused": paused, "release_queue": release_summary,
           "future_stamped": future_stamped,
           "stations": stations,
           "admission_gaps": admission_gaps(units, args.runtime, now - timedelta(hours=24), now, scheduler_lines)}
    if args.now:
        first = min((t for unit in units for t, _ in history(unit) if t <= now), default=None)
        for hours in (1, 24):
            if first is None or first > now - timedelta(hours=hours):
                for row in stations.values():
                    row[f"out_{hours}h"] = None
        if first is None or first > now - timedelta(hours=24):
            doc["admission_gaps"] = {key: {"n": None, "p50": None, "p90": None} for key in doc["admission_gaps"]}
        print(json.dumps(doc, ensure_ascii=False))
        return
    for name, body in (("station-health.json", json.dumps(doc, ensure_ascii=False)), ("station-health.txt", render(doc))):
        tmp = os.path.join(args.runtime, name + ".tmp")
        with open(tmp, "w") as out:
            out.write(body)
        os.replace(tmp, os.path.join(args.runtime, name))
    if args.alert and not paused:
        alert(args.runtime, doc, now, args.agent_home)
    health_history.append(args.runtime, "station", now, doc)


if __name__ == "__main__":
    main()
