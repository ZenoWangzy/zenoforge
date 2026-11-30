#!/usr/bin/env python3
"""Collect finished unit-loop worker logs into the shared append-only ROI ledger."""
import argparse
import json
import os
import re
import sys
import tempfile
import uuid
from datetime import datetime, timezone
from pathlib import Path

import ledger_history
import repo_identity
import roi_ledger
import usage_reader
import worker_cost


PROVIDERS = {"codex": "openai", "claude": "anthropic", "zcode": "z.ai"}


def _iso(value):
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _claude_usage(row, responses):
    start = row["start"]
    end = row.get("finished_at") or row["end"]
    total = usage_reader.Usage(0, 0, 0)
    for stamp, usage in responses:
        try:
            at = datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone(timezone.utc)
        except (AttributeError, ValueError):
            continue
        if start <= at <= end:
            total += usage
    return total if total.raw else None


def _units(runtime):
    # 事件历史跨活台账与退休归档：终态单元的 cost 归因不能因退休丢失。
    return {row.get("id"): row for row in ledger_history.load_units(runtime)}


def _worker_event(row, units_by_id, host, repo):
    ticket = worker_cost.ticket_of(row["unit"], units_by_id)
    tickets = [ticket] if isinstance(ticket, int) and ticket > 0 else []
    usage = row["usage"]
    footer = row["footer_tokens"]
    end = row["end"]  # the log mtime is the real end; finished_at is the later harvest time
    model = row["model"] or None
    model_row = {
        "model": model,
        "provider": PROVIDERS.get(row["backend"]),
        "calls": 1,
        "input": usage.input if usage is not None else None,
        "cached": usage.cached if usage is not None else None,
        "cache_write": usage.cache_write if usage is not None else None,
        "output": usage.output if usage is not None else None,
        "reasoning": usage.reasoning if usage is not None else None,
        "tokens": usage.raw if usage is not None else footer,
        "source": row.get("usage_source") or (
            "worker-log" if usage is not None else ("codex-footer" if footer is not None else "missing")
        ),
        "complete": usage is not None and usage.cached is not None,
    }
    unit = {"family": "unit-loop", "stage": row["phase"], "key": row["unit"]}
    if row["phase"] == "repair":
        history = (units_by_id.get(row["unit"]) or {}).get("history") or []
        repair_start = next((entry for entry in reversed(history)
                             if entry.get("stage") == "write-start"
                             and entry.get("work_type") == "repair"
                             and entry.get("attempt") == row["log"]), {})
        unit["trigger"] = repair_start.get("trigger") or "unknown"
    if row["backend"]:
        unit["backend"] = row["backend"]
    event_id = f"{host}:unit-loop:{row['log']}:unit-end"
    return {
        "schema_version": 1,
        "record_type": "event",
        "event_type": "unit-end",
        "event_id": event_id,
        "ts": _iso(end),
        "start_ts": _iso(row["start"]),
        "wall_s": round(max(0, (end - row["start"]).total_seconds()), 3),
        "host": host,
        "repo": repo,
        "unit": unit,
        "tickets": tickets,
        "models": [model_row],
    }


def collect(home, supervisor=None, runtime=None):
    home = os.path.abspath(home)
    supervisor = supervisor or os.environ.get("MAC_AUTOPILOT_SUPERVISOR_DIR") \
        or os.path.join(home, "checkout", ".scratch-supervisor")
    runtime = runtime or os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR") or os.path.join(supervisor, "autopi")
    host = os.environ.get("ZF_HOST_ID") or "origin-wsl"
    units_by_id = _units(runtime)
    rows = worker_cost.run_rows(supervisor, finished_only=True)
    projects_root = os.environ.get("CLAUDE_PROJECTS_DIR") or os.path.expanduser("~/.claude/projects")
    clone_root = os.environ.get("MAC_AUTOPILOT_WT_ROOT") or os.path.join(home, "autopilot-wt")
    claude_responses = {}
    if os.path.isdir(projects_root):
        for row in rows:
            if row["backend"] != "claude" or row["usage"] is not None:
                continue
            unit = row["unit"]
            if unit not in claude_responses:
                try:
                    claude_responses[unit] = usage_reader.claude_unit_responses(projects_root, clone_root, unit)
                except usage_reader.Unavailable:
                    claude_responses[unit] = []
            row["usage"] = _claude_usage(row, claude_responses[unit])
            if row["usage"] is not None:
                row["usage_source"] = "claude-project"
    events, missing_repo = [], 0
    for row in rows:
        try:
            repo = Path(row["path"] + ".pipeline-repo").read_text(encoding="utf-8").strip()
        except OSError:
            repo = ""
        if not re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
            missing_repo += 1
            continue
        events.append(_worker_event(row, units_by_id, host, repo))
    result = roi_ledger.append_rows(home, events)
    return {"source_rows": len(rows), "missing_repo": missing_repo, **result}


def _save(path, value):
    fd, temp = tempfile.mkstemp(dir=path.parent, prefix=".roi-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            json.dump(value, output, ensure_ascii=False)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def begin_run(home, cwd, key, prompt):
    repo = repo_identity.origin_repo(cwd)
    if not repo:
        raise ValueError("worker checkout requires a GitHub origin repository")
    pending = Path(home) / "metrics" / "pending-units"
    pending.mkdir(parents=True, exist_ok=True, mode=0o700)
    run_id = str(uuid.uuid4())
    text = Path(prompt).read_text(encoding="utf-8", errors="replace")
    tickets = {int(number) for number in re.findall(
        r"(?im)^(?:issue|ticket|refs)\s*:?\s*(?:[\w.-]+/[\w.-]+)?#([1-9]\d*)\b", text)}
    match = re.search(r"(?:^|-)issue-n?([1-9]\d*)(?:-|$)", key, re.IGNORECASE)
    if match:
        tickets.add(int(match[1]))
    state = {"run_id": run_id, "repo": repo, "key": key,
             "tickets": sorted(tickets), "start_ts": _iso(datetime.now(timezone.utc)),
             "host": os.environ.get("ZF_HOST_ID") or "origin-wsl"}
    path = pending / (run_id + ".json")
    _save(path, state)
    return path


def finish_run(path, scratch, attempts, backend, model, exit_code):
    path = Path(path)
    state = json.loads(path.read_text(encoding="utf-8"))
    if "event" not in state:
        end = datetime.now(timezone.utc)
        start = datetime.fromisoformat(state["start_ts"].replace("Z", "+00:00"))
        usage = None
        if attempts == 1:
            stream = os.path.join(scratch, "events.jsonl")
            try:
                if backend == "luna":
                    snapshots = usage_reader.codex_stream_facts(stream)["snapshots"]
                    usage = snapshots[-1] if snapshots else None
                elif backend == "zc":
                    usage = usage_reader.zcode_stream_usage(stream)
            except (OSError, usage_reader.Unavailable):
                pass
        model_row = {"model": model if attempts == 1 else None,
                     "provider": {"luna": "openai", "zc": "z.ai"}.get(backend) if attempts == 1 else None,
                     "calls": None,
                     "input": usage.input if usage is not None else None,
                     "cached": usage.cached if usage is not None else None,
                     "cache_write": usage.cache_write if usage is not None else None,
                     "output": usage.output if usage is not None else None,
                     "reasoning": usage.reasoning if usage is not None else None,
                     "tokens": usage.raw if usage is not None else None,
                     "source": "worker-log" if usage is not None else "missing",
                     "complete": usage is not None and usage.cached is not None}
        state["event"] = {
            "schema_version": 1, "record_type": "event", "event_type": "unit-end",
            "event_id": f"{state['host']}:worker:{state['run_id']}:unit-end",
            "repo": state["repo"], "host": state["host"], "ts": _iso(end),
            "start_ts": state["start_ts"], "wall_s": round(max(0, (end - start).total_seconds()), 3),
            "unit": {"family": "worker", "key": state["key"], "stage": "unknown", "exit_code": exit_code},
            "tickets": state["tickets"], "models": [model_row],
        }
        _save(path, state)
    replay_run(path)


def replay_run(path):
    state = json.loads(path.read_text(encoding="utf-8"))
    if "event" not in state:
        return False
    roi_ledger.append_rows(path.parent.parent.parent, [state["event"]])
    path.unlink(missing_ok=True)
    return True


def replay(home):
    pending = Path(home) / "metrics" / "pending-units"
    count, errors = 0, []
    for path in sorted(pending.glob("*.json")):
        try:
            count += replay_run(path)
        except FileNotFoundError:
            continue
        except (OSError, ValueError, TypeError) as error:
            errors.append(f"{path.name}: {error}")
    if errors:
        raise ValueError("; ".join(errors))
    return count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", default=os.environ.get("AGENT_HOME") or os.environ.get("ZF_HOME")
                        or os.path.expanduser("~/.zenoforge"))
    parser.add_argument("--supervisor")
    parser.add_argument("--runtime")
    parser.add_argument("--begin", action="store_true")
    parser.add_argument("--finish")
    parser.add_argument("--replay", action="store_true")
    parser.add_argument("--cwd")
    parser.add_argument("--key")
    parser.add_argument("--prompt")
    parser.add_argument("--scratch")
    parser.add_argument("--attempts", type=int, default=0)
    parser.add_argument("--backend", default="")
    parser.add_argument("--model", default="")
    parser.add_argument("--exit-code", type=int, default=0)
    args = parser.parse_args()
    try:
        if args.begin:
            print(begin_run(args.home, args.cwd, args.key, args.prompt))
            return 0
        if args.finish:
            finish_run(args.finish, args.scratch, args.attempts, args.backend, args.model, args.exit_code)
            return 0
        replayed = replay(args.home)
        if args.replay:
            print(f"roi_collect: replayed={replayed}")
            return 0
        result = collect(args.home, args.supervisor, args.runtime)
    except (OSError, ValueError, TypeError) as error:
        print(f"roi_collect: {error}", file=sys.stderr)
        return 1
    print("roi_collect: " + " ".join(f"{key}={value}" for key, value in result.items()))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
