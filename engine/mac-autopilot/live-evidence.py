#!/usr/bin/env python3
"""Check merged engine PR evidence and issue closure against live pins."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import gh_caller


PR_QUERY = (
    "query($q:String!,$after:String){search(query:$q,type:ISSUE,first:100,after:$after){"
    "pageInfo{hasNextPage endCursor} nodes{... on PullRequest{number body mergedAt mergeCommit{oid}}}}}"
)
LIVE_LINE = re.compile(r"^\s*(?:[-*]\s*)?Live evidence:\s*(\S.*)\s*$", re.IGNORECASE)
ISSUE_REFERENCE = re.compile(r"\b(?:refs?|references|closes?|fixes?|resolves?)\s+#([1-9][0-9]*)\b", re.IGNORECASE)
PIN_LINE = re.compile(r"\bPINNED\s+([0-9a-f]{12,40})(?=\s|$)")
LOG_TIME = re.compile(r"^\[?(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)\]?")
LEGACY_PATTERNS = {926: "intake-priority: applied"}
WINDOW_SECONDS = 24 * 60 * 60
ISSUE_OPEN_SECONDS = 30 * 60
BOOTSTRAP_SECONDS = 30 * 24 * 60 * 60
KEEP_DONE_SECONDS = 14 * 24 * 60 * 60


class EvidenceUnavailable(RuntimeError):
    pass


def epoch(value):
    if isinstance(value, (int, float)):
        return int(value)
    if isinstance(value, str):
        try:
            parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=timezone.utc)
            return int(parsed.timestamp())
        except ValueError:
            return None
    return None


def iso_time(value):
    return datetime.fromtimestamp(int(value), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_json(path, default):
    try:
        with open(path, encoding="utf-8") as stream:
            value = json.load(stream)
    except FileNotFoundError:
        return default
    except (OSError, json.JSONDecodeError) as error:
        raise EvidenceUnavailable(f"could not read {Path(path).name}") from error
    return value


def live_pattern(body, number):
    if isinstance(body, str):
        for line in body.splitlines():
            match = LIVE_LINE.fullmatch(line)
            if match:
                pattern = match.group(1).strip()
                if len(pattern) <= 500 and not any(ord(ch) < 32 for ch in pattern):
                    return pattern
    return LEGACY_PATTERNS.get(number)


def gh_prs(repo, lower_bound):
    lower_date = iso_time(lower_bound)[:10]
    search = f"repo:{repo} is:pr is:merged base:main merged:>={lower_date}"
    after = None
    rows = []
    for _ in range(20):
        command = ["gh", "api", "graphql", "-f", f"query={PR_QUERY}", "-f", f"q={search}"]
        if after:
            command += ["-f", f"after={after}"]
        try:
            result = gh_caller.run_gh(command, capture_output=True, text=True, check=False, timeout=15)
        except (OSError, subprocess.TimeoutExpired) as error:
            raise EvidenceUnavailable("GitHub merged PR query timed out or could not start") from error
        if result.returncode != 0:
            raise EvidenceUnavailable("GitHub merged PR query failed")
        try:
            data = json.loads(result.stdout)
            search_result = data["data"]["search"]
            nodes = search_result["nodes"]
            page = search_result["pageInfo"]
            if not isinstance(nodes, list) or not isinstance(page, dict):
                raise ValueError
        except (json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
            raise EvidenceUnavailable("GitHub merged PR query returned invalid data") from error
        rows.extend(node for node in nodes if isinstance(node, dict))
        if not page.get("hasNextPage"):
            return rows
        after = page.get("endCursor")
        if not isinstance(after, str) or not after:
            raise EvidenceUnavailable("GitHub merged PR pagination is incomplete")
    raise EvidenceUnavailable("GitHub merged PR query exceeded its page bound")


def issue_references(body):
    if not isinstance(body, str):
        return []
    return sorted({int(match.group(1)) for match in ISSUE_REFERENCE.finditer(body)})


def merge_sha(row):
    value = row.get("mergeCommit")
    sha = value.get("oid") if isinstance(value, dict) else None
    return sha if isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40,64}", sha) else None


def gh_issue_states(repo, numbers):
    if not numbers:
        return {}
    fixture = fixture_rows("ZF_LIVE_EVIDENCE_ISSUE_FIXTURE")
    if fixture is not None:
        rows = {int(row["number"]): row.get("state") for row in fixture
                if str(row.get("number", "")).isdigit()}
        if any(rows.get(number) not in ("OPEN", "CLOSED") for number in numbers):
            raise EvidenceUnavailable("GitHub issue state fixture is incomplete or invalid")
        return {number: rows[number] for number in numbers}
    if not re.fullmatch(r"[^/]+/[^/]+", repo):
        raise EvidenceUnavailable("GitHub issue state query has an invalid repository")
    owner, name = repo.split("/", 1)
    fields = " ".join(f"issue_{number}:issue(number:{number}){{number state}}" for number in numbers)
    query = (f"query{{repository(owner:{json.dumps(owner)},name:{json.dumps(name)})"
             f"{{{fields}}}}}")
    try:
        result = gh_caller.run_gh(["gh", "api", "graphql", "-f", f"query={query}"],
                                  capture_output=True, text=True, check=False, timeout=15)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise EvidenceUnavailable("GitHub issue state query timed out or could not start") from error
    if result.returncode != 0:
        raise EvidenceUnavailable("GitHub issue state query failed")
    try:
        data = json.loads(result.stdout)["data"]["repository"]
        states = {number: data[f"issue_{number}"]["state"] for number in numbers}
    except (json.JSONDecodeError, KeyError, TypeError) as error:
        raise EvidenceUnavailable("GitHub issue state query returned invalid data") from error
    if any(state not in ("OPEN", "CLOSED") for state in states.values()):
        raise EvidenceUnavailable("GitHub issue state query omitted an issue")
    return states


def pin_contains(repo_dir, merge_commit, pin_sha):
    try:
        result = subprocess.run(["git", "-C", repo_dir, "merge-base", "--is-ancestor", merge_commit, pin_sha],
                                capture_output=True, text=True, check=False, timeout=10)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise EvidenceUnavailable("local Git could not check pinned commit ancestry") from error
    if result.returncode == 0:
        return True
    if result.returncode == 1:
        return False
    raise EvidenceUnavailable("local Git could not resolve a merge or pin SHA")


def close_refusal_reason(agent_home, number, merge_commit):
    state_dir = os.environ.get("ZF_ISSUE_STATE_DIR") or os.path.join(agent_home, "state")
    path = Path(state_dir) / f"{number}.json"
    try:
        state = read_json(path, {})
    except EvidenceUnavailable:
        return "issue-state-unavailable"
    if not isinstance(state, dict):
        return "issue-state-unavailable"
    refusals = state.get("release_close_refusals")
    reason = refusals.get(merge_commit) if isinstance(refusals, dict) else None
    if isinstance(reason, str) and reason:
        if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,119}", reason):
            return reason
        return "unreadable-close-refusal-recorded"
    run = state.get("run") if isinstance(state.get("run"), dict) else {}
    evidence = run.get("evidence") if isinstance(run.get("evidence"), dict) else {}
    checks = evidence.get("mandatory_checks") if isinstance(evidence.get("mandatory_checks"), dict) else {}
    revision = [state.get("state"), state.get("requeued_at"), run.get("implement_started_at"),
                run.get("concluded_at"), run.get("previous_concluded_at"), evidence.get("pr_number"),
                evidence.get("merged_pr"), checks.get("status"), checks.get("head_sha")]
    if state.get("release_close_contract_refusal_revision") == revision:
        return "close-contract-failed"
    return "no-close-refusal-recorded"


def journal_rows(since, until, unit=None):
    command = ["journalctl", "--user"]
    if unit:
        command += ["-u", unit]
    command += ["--since", iso_time(since), "--until", iso_time(until), "--no-pager", "-o", "json"]
    try:
        result = subprocess.run(command, capture_output=True, text=True, check=False, timeout=20)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise EvidenceUnavailable("user journal query timed out or could not start") from error
    if result.returncode != 0:
        raise EvidenceUnavailable("user journal query failed")
    rows = []
    for line in result.stdout.splitlines():
        try:
            row = json.loads(line)
        except json.JSONDecodeError as error:
            raise EvidenceUnavailable("user journal returned invalid data") from error
        if isinstance(row, dict):
            rows.append(row)
    return rows


def fixture_rows(variable):
    path = os.environ.get(variable)
    if not path:
        return None
    value = read_json(path, [])
    if not isinstance(value, list) or any(not isinstance(row, dict) for row in value):
        raise EvidenceUnavailable(f"{variable} must name a JSON array of objects")
    return value


def row_epoch(row):
    if "timestamp" in row:
        return epoch(row.get("timestamp"))
    raw = row.get("__REALTIME_TIMESTAMP")
    try:
        return int(raw) // 1_000_000
    except (TypeError, ValueError):
        return None


def pin_events(rows):
    events = []
    for row in rows:
        at = row_epoch(row)
        message = row.get("message", row.get("MESSAGE", ""))
        if at is None or not isinstance(message, str):
            continue
        match = PIN_LINE.search(message)
        if match:
            events.append({"at": at, "sha": match.group(1)})
    return sorted(events, key=lambda item: item["at"])


def active_engine_logs(runtime_dir, agent_home):
    paths = [Path(runtime_dir) / "scheduler.log", Path(runtime_dir) / "scheduler.log.1",
             Path(runtime_dir) / "bell.log"]
    for directory in (Path(runtime_dir) / "alerts", Path(agent_home) / "logs"):
        try:
            paths.extend(path for path in directory.iterdir() if path.is_file() and path.suffix in (".log", ".md"))
        except OSError:
            pass
    fixture = os.environ.get("ZF_LIVE_EVIDENCE_ENGINE_LOGS")
    if fixture:
        paths = [Path(path) for path in fixture.split(os.pathsep) if path]
    return list(dict.fromkeys(paths))


def line_epoch(line):
    match = LOG_TIME.match(line)
    return epoch(match.group(1)) if match else None


def matching_patterns(watches, journal, log_paths, now):
    matches = set()
    for row in journal:
        at = row_epoch(row)
        message = row.get("message", row.get("MESSAGE", ""))
        if at is None or not isinstance(message, str):
            continue
        for key, watch in watches.items():
            if watch["pin_at"] <= at <= min(now, watch["pin_at"] + WINDOW_SECONDS):
                if watch["pattern"] in message:
                    matches.add(key)

    if not watches:
        return matches
    start = min(item["pin_at"] for item in watches.values())
    end = min(now, max(item["pin_at"] + WINDOW_SECONDS for item in watches.values()))
    for path in log_paths:
        try:
            stat = path.stat()
            if stat.st_mtime < start or stat.st_size > 20 * 1024 * 1024:
                continue
            with path.open("r", encoding="utf-8", errors="replace") as stream:
                for line in stream:
                    at = line_epoch(line)
                    if at is None or at < start or at > end:
                        continue
                    for key, watch in watches.items():
                        if watch["pin_at"] <= at <= min(now, watch["pin_at"] + WINDOW_SECONDS):
                            if watch["pattern"] in line:
                                matches.add(key)
        except OSError:
            continue
    return matches


def write_state(path, state):
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=f".{target.name}.", dir=target.parent, text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(state, stream, separators=(",", ":"), sort_keys=True)
            stream.write("\n")
        os.replace(temporary, target)
    except OSError:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def scan(args):
    now = args.now if args.now is not None else int(datetime.now(timezone.utc).timestamp())
    state = read_json(args.state, {})
    if not isinstance(state, dict) or (state and state.get("schema") != 1):
        raise EvidenceUnavailable("live evidence state is invalid")
    if state.get("repo") not in (None, args.repo):
        state = {}
    first_scan = "last_merge_seen" not in state
    lower = int(state.get("last_merge_seen", now - BOOTSTRAP_SECONDS))
    prs = fixture_rows("ZF_LIVE_EVIDENCE_PR_FIXTURE")
    rows = prs if prs is not None else gh_prs(args.repo, max(0, lower - 1))
    tracked = state.get("prs", {})
    if not isinstance(tracked, dict):
        raise EvidenceUnavailable("live evidence PR state is invalid")
    issue_watches = state.get("issue_watches", {})
    if not isinstance(issue_watches, dict):
        raise EvidenceUnavailable("live issue watch state is invalid")
    for row in rows:
        try:
            number = int(row.get("number"))
        except (TypeError, ValueError):
            continue
        merged = epoch(row.get("mergedAt"))
        if number < 1 or merged is None or merged > now or (not first_scan and merged < lower - 1):
            continue
        pattern = live_pattern(row.get("body"), number)
        if pattern:
            key = str(number)
            tracked.setdefault(key, {"number": number, "merged_at": merged, "pattern": pattern, "status": "awaiting-pin"})
        merge_commit = merge_sha(row)
        if merge_commit:
            for issue in issue_references(row.get("body")):
                key = f"{number}:{issue}"
                issue_watches.setdefault(key, {"issue": issue, "pr": number, "merged_at": merged,
                                               "merge_sha": merge_commit, "status": "awaiting-pin"})

    unpinned = [item for item in tracked.values() if item.get("status") == "awaiting-pin"]
    issue_unpinned = [item for item in issue_watches.values() if item.get("status") == "awaiting-pin"]
    if unpinned or issue_unpinned:
        since = min(item["merged_at"] for item in unpinned + issue_unpinned)
        pin_rows = fixture_rows("ZF_LIVE_EVIDENCE_PIN_FIXTURE")
        if pin_rows is None:
            pin_rows = journal_rows(since, now, "zf-auto-pin.service")
        events = [event for event in pin_events(pin_rows) if event["at"] >= since]
        for item in unpinned:
            event = next((pin for pin in events if pin["at"] >= item["merged_at"]), None)
            if event:
                item["pin_at"] = event["at"]
                item["pin_sha"] = event["sha"]
                item["status"] = "watching"
        ancestry = {}
        for item in issue_unpinned:
            for event in events:
                if event["at"] < item["merged_at"]:
                    continue
                key = (item["merge_sha"], event["sha"])
                if key not in ancestry:
                    ancestry[key] = pin_contains(args.repo_dir, *key)
                if ancestry[key]:
                    item["pin_at"] = event["at"]
                    item["pin_sha"] = event["sha"]
                    item["status"] = "watching"
                    break

    watches = {
        key: item for key, item in tracked.items()
        if item.get("status") == "watching" and int(item.get("pin_at", now + 1)) <= now
    }
    matched = set()
    if watches:
        start = min(item["pin_at"] for item in watches.values())
        end = min(now, max(item["pin_at"] + WINDOW_SECONDS for item in watches.values()))
        journal = fixture_rows("ZF_LIVE_EVIDENCE_JOURNAL_FIXTURE")
        if journal is None:
            journal = journal_rows(start, end)
        matched = matching_patterns(watches, journal, active_engine_logs(args.runtime_dir, args.agent_home), now)

    missing = []
    watching_count = 0
    for key, item in tracked.items():
        if item.get("status") != "watching":
            continue
        if key in matched:
            item["status"] = "matched"
        elif now >= item["pin_at"] + WINDOW_SECONDS:
            item["status"] = "missing"
            missing.append({"number": item["number"], "pattern": item["pattern"],
                            "pin_at": iso_time(item["pin_at"]), "pin_sha": item["pin_sha"]})
        else:
            watching_count += 1

    due_issue_watches = [(key, item) for key, item in issue_watches.items()
                         if item.get("status") in ("watching", "open")
                         and now >= int(item.get("pin_at", now + 1)) + ISSUE_OPEN_SECONDS]
    issue_states = gh_issue_states(args.repo, sorted({item["issue"] for _, item in due_issue_watches}))
    open_issues = []
    for _, item in due_issue_watches:
        if issue_states[item["issue"]] == "CLOSED":
            item["status"] = "closed"
            continue
        item["status"] = "open"
        open_issues.append({"number": item["issue"], "pr": item["pr"], "merge_sha": item["merge_sha"],
                            "pin_at": iso_time(item["pin_at"]), "pin_sha": item["pin_sha"],
                            "age_s": now - item["pin_at"],
                            "reason": close_refusal_reason(args.agent_home, item["issue"], item["merge_sha"])})

    for key, item in list(tracked.items()):
        terminal_at = item.get("pin_at", item.get("merged_at", now))
        if item.get("status") in ("matched", "missing") and now - terminal_at > KEEP_DONE_SECONDS:
            del tracked[key]
    for key, item in list(issue_watches.items()):
        terminal_at = item.get("pin_at", item.get("merged_at", now))
        if item.get("status") in ("closed", "open") and now - terminal_at > KEEP_DONE_SECONDS:
            del issue_watches[key]
    state = {"schema": 1, "repo": args.repo, "last_merge_seen": now, "prs": tracked,
             "issue_watches": issue_watches}
    if not args.check_only:
        write_state(args.state, state)
    checked_count = sum(item.get("status") in ("matched", "missing") for item in tracked.values())
    matched_total = sum(item.get("status") == "matched" for item in tracked.values())
    missing_total = sum(item.get("status") == "missing" for item in tracked.values())
    print(json.dumps({"missing": missing, "open_issues": open_issues, "watching": watching_count,
                      "matched": matched_total, "missing_count": missing_total,
                      "checked": checked_count}, separators=(",", ":")))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("scan", choices=("scan",))
    parser.add_argument("--state", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--repo-dir", required=True)
    parser.add_argument("--runtime-dir", required=True)
    parser.add_argument("--agent-home", required=True)
    parser.add_argument("--now", type=int)
    parser.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    try:
        scan(args)
    except (EvidenceUnavailable, OSError) as error:
        print(f"live-evidence: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
