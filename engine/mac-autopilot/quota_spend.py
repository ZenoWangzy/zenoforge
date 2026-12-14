import argparse
import json
import os
import signal
import sqlite3
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

import usage_reader
import health_history
import ledger_history
import worker_cost


def _time(value):
    value = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    if value.tzinfo is None:
        raise ValueError("timestamp has no timezone")
    return value.astimezone(timezone.utc)


def _hour(value):
    return value.astimezone(timezone.utc).replace(minute=0, second=0, microsecond=0)


def _iso(value):
    return value.isoformat().replace("+00:00", "Z")


def _family(row):
    backend = str(row.get("backend") or row.get("provider") or "").lower()
    model = str(row.get("model") or "").lower()
    if backend in ("zcode", "zc") or model.startswith(("zcode", "zc-", "glm")):
        return "zcode"
    if backend in ("claude", "cl") or model.startswith("claude-"):
        return "claude"
    if backend in ("codex", "cx") or model.startswith(("gpt-", "codex")):
        return "codex"
    return "unknown"


def _end(row):
    end = max(row["end"], row.get("finished_at") or row["end"])
    path = row.get("path") or ""
    if path.endswith(".worker.log"):
        try:
            report = path[:-len(".worker.log")] + ".md"
            end = max(end, datetime.fromtimestamp(os.path.getmtime(report), timezone.utc))
        except OSError:
            pass
    return end


def _read_scorecard(path):
    with open(path, encoding="utf-8") as source:
        scorecard = json.load(source)
    if not isinstance(scorecard, dict) or not isinstance(scorecard.get("metrics"), list):
        raise ValueError("node_health.py wrote an invalid scorecard")
    try:
        _time(scorecard["generated_at"])
    except (KeyError, TypeError, ValueError) as error:
        raise ValueError("node_health.py wrote an invalid scorecard") from error
    hours = scorecard.get("window_hours")
    if type(hours) not in (int, float) or hours < 0:
        raise ValueError("node_health.py wrote an invalid scorecard")
    return scorecard


class Table:
    def __init__(self, rows, now, hours):
        self.start = _hour(now - timedelta(hours=hours))
        self.end = now
        self.ends = {id(row): _end(row) for row in rows if row["start"] < now}
        self.workers = [row for row in rows if id(row) in self.ends and self.ends[id(row)] >= self.start]
        self.values, self.problems, self.covered = {}, set(), {}
        self.by_unit, self.by_session = {}, {}
        for row in self.workers:
            family = _family(row)
            self.by_unit.setdefault((family, row["unit"]), []).append(row)
            if row.get("session"):
                self.by_session.setdefault((family, row["session"]), []).append(row)

    def unavailable(self, family, kind, source, reason):
        self.problems.add((str(family or "unknown"), kind, str(source), str(reason)))

    def add(self, family, kind, source, at, usage):
        if not self.start <= at < self.end:
            return
        key = (_iso(_hour(at)), family, kind, str(source))
        raw, fresh = self.values.get(key, (0, 0))
        self.values[key] = (raw + usage.raw, None if fresh is None or usage.fresh is None else fresh + usage.fresh)

    def event(self, family, source, at, usage, worker_key=None, session_id=None):
        candidates = self.by_session.get((family, session_id), []) if session_id else self.by_unit.get((family, worker_key), [])
        matches = [row for row in candidates if row["start"] <= at <= self.ends[id(row)]]
        if len(matches) > 1:
            self.unavailable(family, "worker", worker_key or session_id, "usage matches multiple worker runs")
            return
        if matches:
            row = matches[0]
            kind, source = "worker", row["unit"]
            self.covered[id(row)] = self.covered.get(id(row), 0) + usage.raw
        else:
            kind = "worker" if worker_key else "session"
            source = worker_key or source
        self.add(family, kind, source, at, usage)

    def finish_workers(self):
        for row in self.workers:
            family, key, usage = _family(row), row["unit"], row.get("usage")
            observed = self.covered.get(id(row))
            if observed is not None:
                if usage is not None and row["start"] >= self.start and self.ends[id(row)] <= self.end and usage.raw != observed:
                    self.unavailable(family, "worker", key, "timestamped usage differs from the worker total")
                continue
            if usage is None and row.get("footer_tokens") is not None:
                usage = usage_reader.Usage(row["footer_tokens"], None, 0)
            if usage is None:
                self.unavailable(family, "worker", key, "worker usage is unavailable")
            elif _hour(row["start"]) != _hour(self.ends[id(row)]):
                self.unavailable(family, "worker", key, "worker usage spans multiple hours without timestamped records")
            else:
                self.add(family, "worker", key, row["start"], usage)

    def result(self):
        return {"window_start": _iso(self.start), "window_end": _iso(self.end),
                "rows": [{"hour": hour, "family": family, "source_type": kind, "source": source,
                          "raw_tokens": value[0], "fresh_tokens": value[1]}
                         for (hour, family, kind, source), value in sorted(self.values.items())],
                "unavailable": [{"family": family, "source_type": kind, "source": source, "reason": reason}
                                for family, kind, source, reason in sorted(self.problems)]}


class ScorerInterrupted(Exception):
    def __init__(self, signum):
        self.signum = signum


def _run_scorer(args):
    process = None

    def stop(signum, _frame):
        if process is not None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            if process.poll() is None:
                try:
                    process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    pass
        raise ScorerInterrupted(signum)

    previous_handler = signal.signal(signal.SIGTERM, stop)
    try:
        process = subprocess.Popen(args, start_new_session=True)
        return process.wait()
    finally:
        signal.signal(signal.SIGTERM, previous_handler)


def _codex(table, root):
    if not os.path.isdir(root):
        table.unavailable("codex", "session", "all", "Codex sessions directory is unavailable")
        return
    paths = []
    def scan_error(error):
        table.unavailable("codex", "session", os.path.basename(error.filename or root), error)
    for directory, children, files in os.walk(root, onerror=scan_error):
        depth = len(Path(directory).relative_to(root).parts)
        if depth >= 3:
            children.clear()
        if depth == 3:
            paths.extend(os.path.join(directory, name) for name in files if name.endswith(".jsonl"))
    for path in sorted(paths):
        session = usage_reader._rollout_session_id(path)
        if not session:
            continue
        try:
            if os.stat(path).st_mtime < table.start.timestamp():
                continue
            previous = usage_reader.Usage(0, 0, 0)
            for record in usage_reader._records(path):
                totals = usage_reader._codex_totals(record)
                if totals is None:
                    continue
                usage = usage_reader._codex_usage(totals)
                delta = usage_reader.Usage(usage.input - previous.input, usage.cached - previous.cached,
                                           usage.output - previous.output)
                if min(delta.input, delta.cached, delta.output) < 0 or delta.cached > delta.input:
                    raise ValueError("cumulative token counters reset")
                table.event("codex", session, _time(record["timestamp"]), delta, session_id=session)
                previous = usage
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
            table.unavailable("codex", "session", session, error)


def _claude(table, root, clone_root):
    prefix = usage_reader._claude_directory_name(os.path.join(clone_root, "wt-"))
    try:
        directories = sorted(os.listdir(root))
    except OSError as error:
        table.unavailable("claude", "session", "all", error)
        return
    for directory in directories:
        project = os.path.join(root, directory)
        if not os.path.isdir(project):
            continue
        worker = directory[len(prefix):] if directory.startswith(prefix) else None
        try:
            paths = [os.path.join(project, name) for name in os.listdir(project) if name.endswith(".jsonl")]
        except OSError as error:
            table.unavailable("claude", "worker" if worker else "session", worker or directory, error)
            continue
        for path in sorted(paths):
            session = os.path.basename(path)[:-len(".jsonl")]
            try:
                if os.stat(path).st_mtime < table.start.timestamp():
                    continue
                session = next((r["sessionId"] for r in usage_reader._records(path)
                                if isinstance(r.get("sessionId"), str) and r["sessionId"]), session)
                for stamp, usage in usage_reader._claude_responses(path):
                    table.event("claude", session, _time(stamp), usage, worker_key=worker)
            except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
                table.unavailable("claude", "worker" if worker else "session", worker or session, error)


def _zcode(table, db_path, clone_root):
    prefix = os.path.join(clone_root, "wt-")
    try:
        with sqlite3.connect(Path(db_path).resolve().as_uri() + "?mode=ro", uri=True) as db:
            query = ("select s.id, s.directory, t.started_at, t.input_tokens, t.cache_read_input_tokens, t.output_tokens "
                     "from turn_usage t join session s on s.id = t.session_id where t.started_at >= ? and t.started_at < ?")
            for session, directory, stamp, inp, cached, out in db.execute(
                    query, (int(table.start.timestamp() * 1000), int(table.end.timestamp() * 1000))):
                if not (usage_reader._is_count(inp) and usage_reader._is_count(out)) or (
                        cached is not None and (not usage_reader._is_count(cached) or cached > inp)):
                    table.unavailable("zcode", "session", session, "invalid token counters")
                    continue
                worker = directory[len(prefix):] if isinstance(directory, str) and directory.startswith(prefix) else None
                at = datetime.fromtimestamp(stamp / 1000, timezone.utc)
                table.event("zcode", session, at, usage_reader.Usage(inp, cached, out), worker_key=worker)
    except (OSError, sqlite3.Error, ValueError, TypeError, OverflowError) as error:
        table.unavailable("zcode", "session", "all", error)


def _gateway_usage(value):
    inp = value.get("input_tokens", value.get("prompt_tokens"))
    out = value.get("output_tokens", value.get("completion_tokens"))
    if not (usage_reader._is_count(inp) and usage_reader._is_count(out)):
        raise ValueError("invalid gateway token counters")
    cached = value.get("cached_input_tokens")
    if cached is None and isinstance(value.get("prompt_tokens_details"), dict):
        cached = value["prompt_tokens_details"].get("cached_tokens")
    read, write = value.get("cache_read_input_tokens"), value.get("cache_creation_input_tokens")
    if usage_reader._is_count(read) and usage_reader._is_count(write):
        inp, cached = inp + read + write, read
    if cached is not None and (not usage_reader._is_count(cached) or cached > inp):
        raise ValueError("invalid gateway cache counters")
    return usage_reader.Usage(inp, cached, out)


def _gateway(table, path):
    if not path:
        table.unavailable("unknown", "gateway", "all", "ZF_GATEWAY_USAGE_LOG is not configured")
        return
    try:
        with open(path, encoding="utf-8") as source:
            for number, line in enumerate(source, 1):
                family, route = "unknown", "all"
                try:
                    record = json.loads(line)
                    family, route = record.get("family"), record.get("route")
                    if family not in ("codex", "claude", "zcode") or not isinstance(route, str) or not route:
                        raise ValueError("missing or invalid family or route")
                    stamp = _time(record["timestamp"])
                    if table.start <= stamp < table.end:
                        table.add(family, "gateway", route, stamp, _gateway_usage(record["usage"]))
                except (ValueError, KeyError, TypeError, AttributeError) as error:
                    table.unavailable(family or "unknown", "gateway", route or "all", f"line {number}: {error}")
    except OSError as error:
        table.unavailable("unknown", "gateway", "all", error)


def collect(rows, now, hours, projects_root=None, clone_root=None, zcode_db=None, gateway_log=None, codex_root=None):
    agent_home = os.environ.get("AGENT_HOME") or os.environ.get("ZF_HOME") or os.path.expanduser("~/.zenoforge")
    projects_root = projects_root or os.environ.get("CLAUDE_PROJECTS_DIR") or os.path.expanduser("~/.claude/projects")
    clone_root = clone_root or os.environ.get("MAC_AUTOPILOT_WT_ROOT") or os.path.join(agent_home, "autopilot-wt")
    zcode_db = zcode_db or os.environ.get("ZCODE_DB") or os.path.expanduser("~/.zcode/cli/db/db.sqlite")
    codex_root = codex_root or os.environ.get("CODEX_SESSIONS_DIR") or os.path.join(
        os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex"), "sessions")
    gateway_log = gateway_log or os.environ.get("ZF_GATEWAY_USAGE_LOG")
    table = Table(rows, now, hours)
    _codex(table, codex_root)
    _claude(table, projects_root, clone_root)
    _zcode(table, zcode_db, clone_root)
    _gateway(table, gateway_log)
    table.finish_workers()
    return table.result()


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--runtime", required=True)
    parser.add_argument("--json", required=True)
    parser.add_argument("--now")
    args, _ = parser.parse_known_args()
    scorer = os.path.join(os.path.dirname(os.path.abspath(__file__)), "node_health.py")
    if args.now:
        return subprocess.run([sys.executable, scorer, *sys.argv[1:]], check=False).returncode
    stage = os.environ.get("ZF_NODE_HEALTH_STAGE") or f"{args.json}.quota-{os.getpid()}-{os.urandom(6).hex()}"
    quota_stage = f"{stage}.final"
    scorecard = None
    committed = False
    preserve_stage = False
    scorer_args = sys.argv[1:]
    scorer_args[scorer_args.index("--json") + 1] = stage
    scorer_args.append("--defer-history")
    try:
        try:
            scorer_rc = _run_scorer([sys.executable, scorer, *scorer_args])
        except ScorerInterrupted as error:
            preserve_stage = True
            return 128 + error.signum
        try:
            scorecard = _read_scorecard(stage)
        except (OSError, ValueError) as error:
            if scorer_rc:
                print(f"node_health.py exited with status {scorer_rc}: {error}", file=sys.stderr)
                return scorer_rc
            raise
        if scorer_rc:
            os.replace(stage, args.json)
            committed = True
            print(f"node_health.py exited with status {scorer_rc}", file=sys.stderr)
            return scorer_rc
        try:
            with open(os.path.join(args.runtime, "config.json"), encoding="utf-8") as source:
                config = json.load(source)
        except (OSError, ValueError):
            config = {}
        sup = os.path.dirname(os.path.abspath(args.runtime))
        now = _time(scorecard["generated_at"])
        start = _hour(now - timedelta(hours=scorecard["window_hours"]))
        rows = [row for row in worker_cost.run_rows(sup) if row["start"] < now and _end(row) >= start]
        worker_cost.attach_provider_usage(rows, ledger_history.load_units(args.runtime), clone_root=config.get("worktree_root"))
        scorecard["quota_spend"] = collect(rows, now, scorecard["window_hours"],
                                           clone_root=config.get("worktree_root"))
        with open(quota_stage, "w", encoding="utf-8") as output:
            json.dump(scorecard, output, ensure_ascii=False)
        os.replace(quota_stage, args.json)
        committed = True
        health_history.append(args.runtime, "node", now, scorecard)
        return 0
    except Exception as error:
        if scorecard is not None and not committed and os.path.isfile(stage):
            try:
                os.replace(stage, args.json)
                committed = True
            except OSError as replace_error:
                error = RuntimeError(f"{error}; scorecard replacement failed: {replace_error}")
        print(f"quota_spend failed: {error}", file=sys.stderr)
        return 1
    finally:
        for temporary in (stage, quota_stage):
            if preserve_stage and temporary == stage:
                continue
            try:
                os.unlink(temporary)
            except FileNotFoundError:
                pass


if __name__ == "__main__":
    sys.exit(main())
