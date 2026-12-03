#!/usr/bin/env python3
import argparse
import glob
import hashlib
import json
import os
import re
import shlex
import sys
from collections import defaultdict
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import usage_reader


DEFAULT_SKILLS = ("interrogate/SKILL.md", "unslop/SKILL.md", "reframe/SKILL.md", "tdd/SKILL.md",
                  "engine/vendor/pstack/skills/blast-radius/SKILL.md")
READERS = frozenset(("cat", "sed", "head", "tail", "awk", "grep", "rg", "less", "more", "bat"))
COMMAND_TOOLS = frozenset(("exec", "exec_command", "shell", "bash", "zsh"))
STAMP_KEYS = ("timestamp", "created_at", "createdAt", "time")


def parse_stamp(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


def stamp_of(record):
    if not isinstance(record, dict):
        return None
    for key in STAMP_KEYS:
        stamp = parse_stamp(record.get(key))
        if stamp is not None:
            return stamp
    return None


def json_records(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as source:
            for line in source:
                try:
                    value = json.loads(line)
                except (TypeError, ValueError):
                    continue
                if isinstance(value, dict):
                    yield value
    except OSError:
        return


def normalized_path(value):
    return re.sub(r"/+", "/", str(value).replace("\\", "/")).strip()


def skill_target(value):
    target = normalized_path(value)
    if not target:
        return None
    if not target.endswith("/SKILL.md") and target != "SKILL.md":
        target += "/SKILL.md"
    return target


def target_matches(value, target):
    candidate = normalized_path(value).strip("'\"")
    wanted = normalized_path(target).strip("'\"")
    return candidate == wanted or candidate.endswith("/" + wanted)


def command_has_reader(command):
    if isinstance(command, list):
        command = " ".join(str(part) for part in command)
    if not isinstance(command, str):
        return False
    try:
        tokens = shlex.split(command)
    except ValueError:
        tokens = command.split()
    for index, token in enumerate(tokens):
        if token.rsplit("/", 1)[-1] in READERS:
            return True
        if token.rsplit("/", 1)[-1] in {"bash", "sh", "zsh"} and index + 2 < len(tokens) \
                and tokens[index + 1] in {"-c", "-lc", "-ic"} and command_has_reader(tokens[index + 2]):
            return True
    return False


def command_targets(command, targets):
    if not command_has_reader(command):
        return set()
    text = normalized_path(command)
    return {target for target in targets if target in text or any(
        target_matches(part, target) for part in re.split(r"\s+", text) if part
    )}


def call_arguments(payload):
    value = payload.get("input", payload.get("arguments", {}))
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except (TypeError, ValueError):
            return {}, value
    return value if isinstance(value, dict) else {}, ""


def payload_commands(payload):
    if not isinstance(payload, dict):
        return []
    kind = str(payload.get("type", "")).lower().replace("-", "_")
    if kind == "custom_tool_call":
        name = str(payload.get("name", "")).rsplit(".", 1)[-1].lower()
        arguments, raw = call_arguments(payload)
        if name == "read":
            return [(arguments.get("file_path"), True)]
        if name in COMMAND_TOOLS or any(key in arguments for key in ("cmd", "command")):
            return [(arguments.get("cmd", arguments.get("command", raw)), False)]
        return []
    if kind == "command_execution":
        return [(payload.get("command"), False)]
    return []


def item_commands(item):
    if not isinstance(item, dict):
        return []
    kind = str(item.get("type", "")).lower().replace("-", "_")
    if kind == "command_execution":
        return [(item.get("command"), False)]
    if kind == "custom_tool_call":
        return payload_commands(item)
    return []


def record_commands(record):
    commands = []
    if not isinstance(record, dict):
        return commands
    commands.extend(item_commands(record.get("item")))
    payload = record.get("payload")
    if isinstance(payload, dict):
        commands.extend(item_commands(payload.get("item")))
    commands.extend(payload_commands(record.get("payload")))
    if str(record.get("type", "")).lower().replace("-", "_") == "command_execution":
        commands.append((record.get("command"), False))
    return commands


def skill_reads_in_codex(path, targets, since, until):
    found = set()
    for record in json_records(path):
        stamp = stamp_of(record) or since
        if stamp < since or stamp > until:
            continue
        for command, direct in record_commands(record):
            if direct:
                if isinstance(command, str):
                    found.update(target for target in targets if target_matches(command, target))
                continue
            found.update(command_targets(command, targets))
    return found


def codex_paths(sessions_root, since, until):
    if not sessions_root or not os.path.isdir(sessions_root):
        return []
    since_text = since.strftime("%Y-%m-%dT%H:%M:%SZ")
    until_text = until.strftime("%Y-%m-%dT%H:%M:%SZ")
    discovered = set()
    try:
        session_stats = usage_reader.codex_sessions_between(sessions_root, since_text, until_text)
    except (OSError, ValueError, KeyError, TypeError, usage_reader.Unavailable):
        session_stats = {}
    for session_id in session_stats:
        path = usage_reader.find_codex_session_file(sessions_root, session_id)
        if path:
            discovered.add(path)
    pattern = os.path.join(sessions_root, "*", "*", "*", "*.jsonl")
    discovered.update(path for path in glob.glob(pattern) if os.path.isfile(path))
    return sorted(discovered)


def claude_paths(projects_root, clone_root, since, until):
    if not projects_root or not clone_root or not os.path.isdir(projects_root):
        return []
    since_text = since.strftime("%Y-%m-%dT%H:%M:%SZ")
    until_text = until.strftime("%Y-%m-%dT%H:%M:%SZ")
    try:
        usage_reader.claude_unit_sessions(projects_root, clone_root, since_text, until_text)
    except (OSError, ValueError, KeyError, TypeError, usage_reader.Unavailable):
        pass
    prefix = usage_reader._claude_directory_name(clone_root.rstrip("/") + "/wt-")
    paths = []
    for directory in sorted(os.listdir(projects_root)):
        if directory.startswith(prefix):
            paths.extend(glob.glob(os.path.join(projects_root, directory, "*.jsonl")))
    return sorted(path for path in paths if os.path.isfile(path))


def skill_session_counts(codex_root, claude_root, clone_root, targets, since, until):
    sessions_by_skill = defaultdict(set)
    for path in codex_paths(codex_root, since, until):
        for target in skill_reads_in_codex(path, targets, since, until):
            sessions_by_skill[target].add(("codex", path))
    for path in claude_paths(claude_root, clone_root, since, until):
        found = set()
        for record in json_records(path):
            stamp = stamp_of(record) or since
            if stamp < since or stamp > until:
                continue
            message = record.get("message") if isinstance(record, dict) else None
            blocks = message.get("content") if isinstance(message, dict) else record.get("content")
            if not isinstance(blocks, list):
                blocks = []
            for block in blocks:
                if not isinstance(block, dict) or str(block.get("type", "")).lower() != "tool_use":
                    continue
                if str(block.get("name", "")).lower() != "read":
                    continue
                value = (block.get("input") or {}).get("file_path") if isinstance(block.get("input"), dict) else None
                found.update(target for target in targets if isinstance(value, str) and target_matches(value, target))
        for target in found:
            sessions_by_skill[target].add(("claude", path))
    return {target: len(sessions_by_skill[target]) for target in targets}


def json_value(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as source:
            return json.load(source)
    except (OSError, TypeError, ValueError):
        try:
            with open(path, encoding="utf-8", errors="replace") as source:
                return [json.loads(line) for line in source if line.strip()]
        except (OSError, TypeError, ValueError):
            return None


def finding_records(value, inherited_at=None):
    if isinstance(value, list):
        for item in value:
            yield from finding_records(item, inherited_at)
        return
    if not isinstance(value, dict):
        return
    at = value.get("at") or inherited_at
    if isinstance(value.get("units"), list):
        yield from finding_records(value["units"], at)
    if isinstance(value.get("review_findings"), list):
        yield from finding_records(value["review_findings"], at)
    for key in ("all_findings", "findings", "records"):
        if isinstance(value.get(key), list):
            yield from finding_records(value[key], at)
    if value.get("id") is not None and ("status" in value or "class" in value or "rule" in value):
        yield value, at


def finding_class(finding):
    value = finding.get("class")
    if isinstance(value, str) and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,49}", value):
        return value
    rule = next((finding.get(key) for key in ("rule_id", "rule", "title")
                 if isinstance(finding.get(key), str) and finding.get(key).strip()), "")
    rule = re.sub(r"\s+", " ", rule.strip().lower())
    file_name = next((finding.get(key) for key in ("file", "path")
                      if isinstance(finding.get(key), str) and finding.get(key).strip()), "")
    file_name = re.sub(r"/+", "/", file_name.strip().replace("\\", "/"))
    line = finding.get("line")
    if rule and file_name and type(line) is int and line > 0:
        start = ((line - 1) // 20) * 20 + 1
        basis = json.dumps([rule, file_name, start, start + 19], ensure_ascii=False, separators=(",", ":"))
        return "finding-" + hashlib.sha1(basis.encode("utf-8")).hexdigest()[:12]
    return "unclassified"


def finding_counts(paths, since, until):
    latest = {}
    for path in paths:
        value = json_value(path)
        if value is None:
            continue
        for finding, at in finding_records(value):
            stamp = parse_stamp(at)
            if stamp is not None and (stamp < since or stamp > until):
                continue
            identifier = str(finding.get("id"))
            latest[identifier] = finding
    counts = defaultdict(lambda: defaultdict(int))
    for finding in latest.values():
        status = finding.get("status")
        status = status.strip() if isinstance(status, str) and status.strip() else "unknown"
        counts[finding_class(finding)][status] += 1
    return {name: dict(sorted(statuses.items())) for name, statuses in sorted(counts.items())}, len(latest)


def split_skills(values):
    result = []
    for value in values:
        result.extend(part for part in value.split(",") if part.strip())
    return result


def cli():
    parser = argparse.ArgumentParser()
    parser.add_argument("--days", type=int, default=7)
    parser.add_argument("--since")
    parser.add_argument("--until", "--now", dest="until")
    parser.add_argument("--codex-sessions", default=os.environ.get("CODEX_SESSIONS_DIR"))
    parser.add_argument("--claude-projects", default=os.environ.get("CLAUDE_PROJECTS_DIR"))
    parser.add_argument("--clone-root", default=os.environ.get("MAC_AUTOPILOT_ROOT"))
    parser.add_argument("--runtime")
    parser.add_argument("--units", "--findings", "--review-findings", "--review-class-state", dest="findings_path")
    parser.add_argument("--skill", action="append", default=[])
    parser.add_argument("--skills", action="append", nargs="+", default=[])
    args = parser.parse_args()
    if args.days <= 0:
        parser.error("--days must be positive")
    until = parse_stamp(args.until) if args.until else datetime.now(timezone.utc)
    since = parse_stamp(args.since) if args.since else until - timedelta(days=args.days)
    if since is None or until is None or since > until:
        parser.error("invalid reporting window")
    raw_skills = split_skills(args.skill + [item for group in args.skills for item in group]) or list(DEFAULT_SKILLS)
    targets = []
    for value in raw_skills + ["tdd/SKILL.md"]:
        target = skill_target(value)
        if target and target not in targets:
            targets.append(target)
    runtime = args.runtime or os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR")
    findings_paths = []
    if args.findings_path:
        findings_paths.append(args.findings_path)
    elif runtime:
        findings_paths.append(os.path.join(runtime, "units.json"))
    counts = skill_session_counts(args.codex_sessions, args.claude_projects, args.clone_root, targets, since, until)
    findings, total = finding_counts(findings_paths, since, until)
    control = next(target for target in targets if target.endswith("tdd/SKILL.md"))
    if counts.get(control, 0) == 0:
        print("pattern found no known read: " + control, file=sys.stderr)
        return 1
    report = {
        "days": args.days,
        "since": since.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "until": until.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "skills": counts,
        "control": {"path": control, "sessions": counts[control]},
        "findings": findings,
        "finding_total": total,
    }
    print(json.dumps(report, ensure_ascii=False, sort_keys=True, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(cli())
