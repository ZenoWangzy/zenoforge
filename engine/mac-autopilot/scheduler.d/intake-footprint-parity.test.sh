#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
repo="$(cd -- "$here/../.." && pwd -P)"
fixture="$test_env_root/intake-footprint"
STATE_DIR="$(test_state_dir_for "$fixture/agent" "$ZF_REPO")"
mkdir -p "$fixture/supervisor/autopi/alerts" "$STATE_DIR"
export MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi" AGENT_HOME="$fixture/agent" ZF_STATE_REPO_SCOPE="${ZF_REPO,,}" STATE_DIR
export AUTOPI_TEST_LIBRARY_ONLY=true
cp "$here/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
python3 - "$MAC_AUTOPILOT_RUNTIME_DIR/units.json" "$STATE_DIR" <<'PY'
import json
from pathlib import Path
import sys

states = Path(sys.argv[2])
(states / "4.json").write_text(json.dumps({"expected_paths": ["engine/mac-autopilot/scheduler.sh", "docs/absent.md"]}))
(states / "5.json").write_text(json.dumps({"expected_packages": ["packages/example/nested/", "docs/"]}))
(states / "8.json").write_text("not json")
(states / "10.json").write_text(json.dumps({"expected_paths": ["engine/mac-autopilot/scheduler.sh"]}))
(states / "13.json").write_text(json.dumps({"expected_packages": [None]}))
units = [
    {"id": "pr-diff", "issue": 1, "footprint_source": "pr-diff", "footprint": ["new/path"]},
    {"id": "write-end", "issue": 2, "history": [{"stage": "write-end", "result": '["new/actual"]'}]},
    {"id": "ledger", "issue": 3, "footprint": ["engine/mac-autopilot/scheduler.sh", "docs/absent.md"]},
    {"id": "state-paths", "issue": 4},
    {"id": "state-packages", "issue": 5},
    {"id": "unit-and-body", "issue": 6, "expected_paths": ["engine/mac-autopilot/scheduler.sh"], "task": "## Key Files\n- docs/design/AGENT-SCALE-PRINCIPLES.md\n## Other\nignored.md"},
    {"id": "label-body", "issue": 7, "task": "Fix paths: engine/mac-autopilot/scheduler.sh\nNotes:\nignored.md"},
    {"id": "bad-state", "issue": 8, "expected_packages": ["docs/design/"]},
    {"id": "empty", "issue": 9},
    {"id": "float-issue", "issue": 10.0},
    {"id": "null-history", "issue": 11, "history": [None, {"stage": "implement"}]},
    {"id": "pr-null-history", "issue": 12, "footprint_source": "pr-diff", "footprint": ["new/pr"], "history": [None, {"stage": "implement"}]},
    {"id": "invalid-packages", "issue": 13},
    {"id": "string-history", "issue": 14, "footprint": ["engine/mac-autopilot/scheduler.sh"], "history": ["legacy", {"stage": "implement"}]},
    {"id": "escape\\name", "issue": 15, "footprint_source": "pr-diff", "footprint": ["new/a"]},
    {"id": "escape\nline", "issue": 16, "footprint_source": "pr-diff", "footprint": ["new/b"]},
    {"id": "nul\u0000id", "issue": 17, "footprint_source": "pr-diff", "footprint": ["new/c"]},
    {"id": "multi-json", "issue": 18, "footprint": ["engine/mac-autopilot/scheduler.sh"], "history": [{"stage": "write-end", "result": '["new/first"]\n["new/second"]'}]},
    {"id": "boolean-footprint", "issue": 19, "footprint": True},
    {"id": "nul-path", "issue": 20, "footprint": ["engine/mac-autopilot/scheduler.sh\u00000", "engine/mac-autopilot/loop.sh"]},
    {"id": "empty-path", "issue": 21, "footprint": ["", "engine/mac-autopilot/loop.sh"]},
]
for unit in units:
    unit.setdefault("task", "work")
    unit.setdefault("history", [])
    unit["stage"] = "implement-pending"
units += [
    {"id": "supervisor", "stage": "implement-pending", "task": "work", "supervisor_owned": True},
    {"id": "blank", "stage": "implement-pending", "task": ""},
    {"id": "size", "stage": "repair-pending", "history": [{"stage": "supervisor-escalated", "result": "size admission: too large"}]},
    {"id": "review", "stage": "review-pending"},
]
Path(sys.argv[1]).write_text(json.dumps({"units": units}) + "\n")
PY
source "$here/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
active_footprint_snapshot() { printf '[]\n'; }
expected="$fixture/expected.jsonl"
: > "$expected"
while IFS= read -r unit; do
  id="$(jq -r '[.id] | @tsv' <<<"$unit")"
  scope="$(scheduler_footprint "$unit")"
  scope="$(jq -cs '.[0]' <<<"$scope")"
  jq -cn --arg id "$id" --argjson scope "$scope" '{id:$id,stage:"implement-pending",footprint:$scope}' >> "$expected"
done < <(jq -c '.units[0:21][]' "$UNITS")
intake_footprint_snapshot > "$fixture/actual.json"
jq -s 'sort_by(.id)' "$expected" > "$fixture/expected.json"
jq 'sort_by(.id)' "$fixture/actual.json" > "$fixture/sorted.json"
cmp "$fixture/expected.json" "$fixture/sorted.json" || { diff "$fixture/expected.json" "$fixture/sorted.json" | head -60 >&2; echo 'FAIL: batched footprint decisions differ from the existing resolver' >&2; exit 1; }
jq -e 'length == 21 and any(.[]; .id == "pr-diff" and .footprint == ["new/path"]) and any(.[]; .id == "write-end" and .footprint == ["new/actual"]) and any(.[]; .id == "empty" and .footprint == []) and any(.[]; .id == "invalid-packages" and .footprint == null) and any(.[]; .id == "multi-json" and .footprint == ["new/first"])' "$fixture/actual.json" >/dev/null
(
  jqf() {
    if [[ "${1:-}" == -j && "${2:-}" == 'to_entries[] as $r | ["scope","old_scope"]'* ]]; then
      printf '2\0scope\0engine/mac-autopilot/scheduler.sh\0'
      return 42
    fi
    command jq "$@"
  }
  intake_footprint_snapshot > "$fixture/partial-batch.json"
)
jq 'sort_by(.id)' "$fixture/partial-batch.json" > "$fixture/partial-sorted.json"
cmp "$fixture/expected.json" "$fixture/partial-sorted.json" || { echo 'FAIL: partial batch output changed footprint decisions' >&2; exit 1; }
if ( jqf() { [[ "${1:-}" != -j || "${2:-}" != 'to_entries[] as $r'* ]] || return 42; command jq "$@"; }; intake_footprint_snapshot >/dev/null 2>&1 ); then
  echo 'FAIL: intake accepted a failed footprint fallback' >&2
  exit 1
fi
(
  jqf() { local i; for ((i=0; i<100000; i++)); do printf '0\0[]\0null\0false\0false\0'; done; }
  scheduler_footprint_filter_main() { return 42; }
  export -f jqf scheduler_footprint_filter_main footprint_filter_rows_main_fallback
  status=0; timeout --foreground -k 2 3 bash -c 'footprint_filter_rows_main_fallback "[]" >/dev/null' || status=$?
  if (( status == 0 || status == 124 || status == 137 )); then echo "FAIL: failed footprint fallback returned $status" >&2; exit 1; fi
)
if ( SCHEDULER_SCOPE_LIB_DIR="$fixture/missing"; intake_footprint_snapshot >/dev/null 2>&1 ); then
  echo 'FAIL: intake proceeded without its scope policy' >&2
  exit 1
fi
if ( jqf() { [[ "${1:-}" != -c || "${2:-}" != '[to_entries[]'* ]] || return 42; command jq "$@"; }; intake_footprint_snapshot >/dev/null 2>&1 ); then
  echo 'FAIL: intake accepted a failed fallback list' >&2
  exit 1
fi
printf 'PASS: batched intake scopes match existing dispatch decisions\n'
