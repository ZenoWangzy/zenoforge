#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/skill-reads"
codex="$fixture/codex"
claude="$fixture/claude"
clone="$fixture/repo"
runtime="$fixture/runtime"
mkdir -p "$codex/2026/12/01" "$claude" "$clone" "$runtime"

python3 - "$codex/2026/12/01" "$claude" "$clone" "$runtime/units.json" <<'PY'
import json
import os
import re
import sys
from datetime import datetime

codex_root, claude_root, clone_root, units_path = sys.argv[1:]

def write_rollout(name, records):
    with open(os.path.join(codex_root, name), "w", encoding="utf-8") as output:
        for record in records:
            output.write(json.dumps(record) + "\n")

def base():
    return [
        {"type": "session_meta", "timestamp": "2026-12-01T10:00:00.000Z"},
        {"type": "event_msg", "timestamp": "2026-12-01T10:00:01.000Z", "payload": {"type": "token_count", "info": {
            "last_token_usage": {"input_tokens": 10, "cached_input_tokens": 0, "output_tokens": 1},
            "total_token_usage": {"input_tokens": 10, "cached_input_tokens": 0, "output_tokens": 1}}}},
    ]

write_rollout("rollout-11111111-2222-3333-4444-555555555555.jsonl", base() + [
    {"type": "item.completed", "timestamp": "2026-12-01T10:00:02.000Z", "item": {
        "type": "command_execution", "command": "cat engine/vendor/pstack/skills/interrogate/SKILL.md",
        "aggregated_output": "skill text"}},
])
write_rollout("rollout-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl", base() + [
    {"type": "response_item", "timestamp": "2026-12-01T10:01:02.000Z", "payload": {
        "type": "custom_tool_call", "name": "functions.exec_command", "input": {
            "cmd": "sed -n '1,20p' engine/vendor/pstack/skills/unslop/SKILL.md"}}},
])
write_rollout("rollout-bbbbbbbb-cccc-dddd-eeee-ffffffffffff.jsonl", base() + [
    {"type": "item.completed", "timestamp": "2026-12-01T10:02:02.000Z", "item": {
        "type": "command_execution", "command": "ls engine/vendor/pstack/skills",
        "aggregated_output": "tdd/SKILL.md reframe/SKILL.md"}},
])
write_rollout("rollout-cccccccc-dddd-eeee-ffff-000000000000.jsonl", base() + [
    {"type": "item.completed", "timestamp": "2026-12-01T10:02:30.000Z", "item": {
        "type": "command_execution", "command": "cat engine/vendor/pstack/skills/blast-radius/SKILL.md",
        "aggregated_output": "skill text"}},
])
write_rollout("rollout-dddddddd-eeee-ffff-0000-111111111111.jsonl", base() + [
    {"type": "item.completed", "timestamp": "2026-12-01T10:02:45.000Z", "item": {
        "type": "command_execution", "command": "echo engine/vendor/pstack/skills/blast-radius/SKILL.md",
        "aggregated_output": "engine/vendor/pstack/skills/blast-radius/SKILL.md"}},
])

directory = re.sub(r"[^A-Za-z0-9]", "-", clone_root.rstrip("/") + "/wt-1")
project = os.path.join(claude_root, directory)
os.makedirs(project, exist_ok=True)
with open(os.path.join(project, "session.jsonl"), "w", encoding="utf-8") as output:
    output.write(json.dumps({"type": "assistant", "timestamp": "2026-12-01T10:03:00.000Z", "message": {
        "id": "message-1", "content": [{"type": "tool_use", "name": "Read", "input": {
            "file_path": os.path.join(clone_root, ".agents", "skills", "tdd", "SKILL.md")}}]}}) + "\n")
with open(os.path.join(project, "session-blast-radius.jsonl"), "w", encoding="utf-8") as output:
    output.write(json.dumps({"type": "assistant", "timestamp": "2026-12-01T10:04:00.000Z", "message": {
        "id": "message-2", "content": [{"type": "tool_use", "name": "Read", "input": {
            "file_path": os.path.join(clone_root, "engine", "vendor", "pstack", "skills", "blast-radius", "SKILL.md")}}]}}) + "\n")

with open(units_path, "w", encoding="utf-8") as output:
    json.dump({"units": [{"id": "unit-1", "review_findings": [{"at": "2026-12-01T10:00:00Z", "all_findings": [
        {"id": "F1", "class": "scope", "status": "open"},
        {"id": "F2", "class": "quality", "status": "resolved"}]}]},
        {"id": "unit-2", "review_findings": [{"at": "2026-12-01T10:05:00Z", "findings": [
        {"id": "F1", "class": "scope", "status": "open"},
        {"id": "F3", "class": "scope", "status": "open"}]}]}]}, output)

mtime = datetime.fromisoformat("2026-12-01T11:00:00+00:00").timestamp()
for root in (codex_root, project):
    for name in os.listdir(root):
        os.utime(os.path.join(root, name), (mtime, mtime))
PY

before="$(find "$fixture" -type f -exec sha256sum {} + | sort)"
report="$(python3 "$script_dir/skill_reads.py" --days 7 --until 2026-12-01T12:00:00Z \
  --codex-sessions "$codex" --claude-projects "$claude" --clone-root "$clone" --units "$runtime/units.json" \
  --skill interrogate/SKILL.md --skill unslop/SKILL.md)"
after="$(find "$fixture" -type f -exec sha256sum {} + | sort)"
[[ "$before" == "$after" ]] || { echo 'skill_reads changed its inputs' >&2; exit 1; }
jq -e '.skills["interrogate/SKILL.md"] == 1 and .skills["unslop/SKILL.md"] == 1 and .skills["tdd/SKILL.md"] == 1' <<<"$report" >/dev/null
jq -e '.findings.scope.open == 2 and .findings.quality.resolved == 1 and (.finding_total == 3)' <<<"$report" >/dev/null

default_report="$(python3 "$script_dir/skill_reads.py" --days 7 --until 2026-12-01T12:00:00Z \
  --codex-sessions "$codex" --claude-projects "$claude" --clone-root "$clone" --units "$runtime/units.json")"
jq -e '.skills["engine/vendor/pstack/skills/blast-radius/SKILL.md"] == 2' <<<"$default_report" >/dev/null

selected_report="$(python3 "$script_dir/skill_reads.py" --days 7 --until 2026-12-01T12:00:00Z \
  --codex-sessions "$codex" --claude-projects "$claude" --clone-root "$clone" --units "$runtime/units.json" \
  --skill engine/vendor/pstack/skills/blast-radius/SKILL.md)"
jq -e '.skills["engine/vendor/pstack/skills/blast-radius/SKILL.md"] == 2' <<<"$selected_report" >/dev/null

control_error="$fixture/control-error.txt"
if python3 "$script_dir/skill_reads.py" --days 7 --until 2026-12-01T12:00:00Z \
  --codex-sessions "$codex" --claude-projects "$fixture/no-claude" --clone-root "$clone" \
  --skill interrogate/SKILL.md >"$fixture/control-output.json" 2>"$control_error"; then
  echo 'a missing positive control was reported as success' >&2
  exit 1
fi
grep -Fq 'pattern found no known read' "$control_error"

python3 - "$script_dir" "$fixture/metadata" <<'PY'
import builtins
import io
import json
import os
import sys
from collections import Counter
from contextlib import redirect_stdout
from datetime import datetime
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
import skill_reads

root = sys.argv[2]
codex_root = os.path.join(root, "codex")
claude_root = os.path.join(root, "claude")
clone_root = os.path.join(root, "repo")
project = os.path.join(claude_root, skill_reads.usage_reader._claude_directory_name(clone_root + "/wt-1"))
since_text, until_text = "2026-11-24T12:00:00Z", "2026-12-01T12:00:00Z"
since = datetime.fromisoformat(since_text.replace("Z", "+00:00")).timestamp()
until = datetime.fromisoformat(until_text.replace("Z", "+00:00")).timestamp()

def codex_read(stamp, skill):
    return {"timestamp": stamp, "type": "item.completed", "item": {
        "type": "command_execution", "command": "cat " + skill + "/SKILL.md"}}

def claude_read(stamp, skill):
    return {"timestamp": stamp, "type": "assistant", "message": {"content": [
        {"type": "tool_use", "name": "Read", "input": {"file_path": skill + "/SKILL.md"}}]}}

def transcript(path, records, mtime):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as output:
        for record in records:
            output.write(json.dumps(record) + "\n")
    os.utime(path, (mtime, mtime))
    return path

recent_paths = [
    transcript(os.path.join(codex_root, "2020", "01", "01", "rollout-11111111-2222-3333-4444-555555555555.jsonl"), [
        {"timestamp": "2020-01-01T00:00:00Z", "type": "session_meta"},
        codex_read(since_text, "reframe")], since),
    transcript(os.path.join(codex_root, "2026", "12", "01", "rollout-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl"), [
        codex_read(until_text, "interrogate"),
        codex_read("2026-12-01T12:00:01Z", "unslop")], until + 3600),
    transcript(os.path.join(project, "session-resumed.jsonl"), [
        claude_read("2020-01-01T00:00:00Z", "unslop"),
        claude_read(since_text, "tdd")], since),
    transcript(os.path.join(project, "session-after-until.jsonl"), [
        claude_read(until_text, "engine/vendor/pstack/skills/blast-radius"),
        claude_read("2026-12-01T12:00:01Z", "unslop")], until + 3600),
]
units_path = os.path.join(root, "units.json")
with open(units_path, "w", encoding="utf-8") as output:
    json.dump([], output)

real_open, real_loads = builtins.open, json.loads

def report_reads():
    reads, decodes = Counter(), []
    output = io.StringIO()

    def tracked_open(path, *args, **kwargs):
        if os.fspath(path).endswith(".jsonl"):
            reads[os.fspath(path)] += 1
        return real_open(path, *args, **kwargs)

    def tracked_loads(value, *args, **kwargs):
        decodes.append(value)
        return real_loads(value, *args, **kwargs)

    args = ["skill_reads.py", "--since", since_text, "--until", until_text,
            "--codex-sessions", codex_root, "--claude-projects", claude_root,
            "--clone-root", clone_root, "--units", units_path]
    with patch.object(sys, "argv", args), redirect_stdout(output), \
            patch("builtins.open", tracked_open), patch("json.loads", tracked_loads):
        assert skill_reads.cli() == 0
    report = json.loads(output.getvalue())
    assert report["skills"] == {"interrogate/SKILL.md": 1, "unslop/SKILL.md": 0,
                                "reframe/SKILL.md": 1, "tdd/SKILL.md": 1,
                                "engine/vendor/pstack/skills/blast-radius/SKILL.md": 1}, report
    assert reads == Counter({path: 1 for path in recent_paths}), reads
    assert len(decodes) == 9, len(decodes)
    return reads, decodes

baseline = report_reads()
for index in range(50):
    transcript(os.path.join(codex_root, "2020", "01", "01", f"rollout-{index:08x}-0000-0000-0000-000000000000.jsonl"), [
        codex_read(until_text, "unslop")], since - 1)
    transcript(os.path.join(project, f"session-old-{index}.jsonl"), [
        claude_read(until_text, "unslop")], since - 1)
assert report_reads() == baseline, "100 untouched old transcripts added content reads or JSON decodes"
PY

echo 'skill_reads.test.sh: PASS'
