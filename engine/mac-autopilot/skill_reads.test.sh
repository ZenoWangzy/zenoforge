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

echo 'skill_reads.test.sh: PASS'
