#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
unset ZF_CDP_BROWSER_LEASE_METRICS_FILE
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
base="$test_env_root/proof-browser-health"
runtime="$base/runtime"
mkdir -p "$base/bin" "$runtime" "$base/agent" "$base/supervisor/autopi/alerts" "$base/root" "$base/config/.zenoforge"
cp "$script_dir/config.template.json" "$base/supervisor/autopi/config.json"
cp "$script_dir/config.template.json" "$runtime/config.json"
printf '{"workers":[]}' > "$base/supervisor/autopi/workers.json"
printf '{"units":[]}' > "$base/supervisor/autopi/units.json"
export AGENT_HOME="$base/agent" ZF_HOME="$base/agent" ZF_CONFIG_ROOT="$base/config/.zenoforge"
export MAC_AUTOPILOT_RUNTIME_DIR="$runtime" ZF_CDP_BROWSER_LEASE_SCRIPT="$base/bin/lease"
export MAC_AUTOPILOT_ROOT="$base/root" MAC_AUTOPILOT_SUPERVISOR_DIR="$base/supervisor" AUTOPI_TEST_LIBRARY_ONLY=true
export FAKE_LEASE_WAIT_SECONDS=0.12 PYTHONPATH="$script_dir"
unset GH_TOKEN GITHUB_TOKEN
source "$script_dir/scheduler.sh"
proof_project="$base/proof-target"
mkdir -p "$proof_project/src" "$proof_project/custom/proof"
printf '' > "$proof_project/src/configured.ts"
cat > "$proof_project/custom/proof/catalog.json" <<'CATALOG'
{"features":[{"id":"configured","name":"Configured","verification":{"paths":["src/configured.ts"]}}]}
CATALOG
cat > "$ZF_CONFIG_ROOT/night.json" <<'CONFIG'
{"proof":{"catalog":"custom/proof/catalog.json","producer":"custom/proof/producer.mjs"}}
CONFIG
plan="$(verification_plan_for_state "$proof_project" '{"expected_paths":["src/configured.ts"]}')"
brief="$(verification_plan_brief "$plan")"
prompt="$(feature_verification_prompt pr "$brief")"
[[ "$prompt" == *'node custom/proof/producer.mjs --feature configured --target <base-url> --json <proof-path>'* ]] \
  || { printf 'dispatch prompt omitted configured proof producer: %s\n' "$prompt" >&2; exit 1; }
cat > "$ZF_CDP_BROWSER_LEASE_SCRIPT" <<'LEASE'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == -- ]] || exit 64
shift
sleep "${FAKE_LEASE_WAIT_SECONDS:-0.12}"
exec "$@"
LEASE
chmod +x "$ZF_CDP_BROWSER_LEASE_SCRIPT"
proof="$base/proof.json"
success_arg="proof-command-argument"
success_env="proof-command-environment"
export PROOF_COMMAND_ENV="$success_env"
python3 "$script_dir/proof_browser_run.py" --json "$proof" -- python3 -c 'import json,sys,time; time.sleep(.12); json.dump({"source_sha":"sample","features":[]}, open(sys.argv[1], "w"))' "$proof" "$success_arg"
unset PROOF_COMMAND_ENV
failed_proof="$base/failed-proof.json"
printf '{"source_sha":"failed","features":[]}' > "$failed_proof"
if python3 "$script_dir/proof_browser_run.py" --json "$failed_proof" -- python3 -c 'import sys; sys.exit(23)' "$success_arg"; then
  failed_status=0
else
  failed_status=$?
fi
[[ "$failed_status" == 23 ]] || { printf 'proof wrapper returned %s for failed command\n' "$failed_status" >&2; exit 1; }
malformed_proof="$base/malformed-proof.json"
printf '{"source_sha":' > "$malformed_proof"
malformed_before="$base/malformed-proof.before"
cp "$malformed_proof" "$malformed_before"
malformed_error="$base/malformed-proof.error"
python3 "$script_dir/proof_browser_run.py" --json "$malformed_proof" -- python3 -c 'pass' 2>"$malformed_error"
grep -Fq 'proof metrics JSON update failed:' "$malformed_error"
cmp -s "$malformed_before" "$malformed_proof"
python3 - "$proof" "$failed_proof" "$runtime/proof-browser-runs.jsonl" "$success_arg" "$success_env" <<'PY'
import json
import sys
from pathlib import Path

proof_text = Path(sys.argv[1]).read_text()
proof = json.loads(proof_text)
failed_proof = json.loads(Path(sys.argv[2]).read_text())
records = [json.loads(line) for line in Path(sys.argv[3]).read_text().splitlines()]
assert proof["source_sha"] == "sample"
assert proof["lock_wait_ms"] >= 80
assert proof["run_ms"] >= 80
assert proof["exit_code"] == 0
assert failed_proof["exit_code"] == 23
assert len(records) == 3
assert records[0]["lock_wait_ms"] == proof["lock_wait_ms"]
assert records[0]["run_ms"] == proof["run_ms"]
assert records[0]["exit_code"] == 0
assert records[1]["exit_code"] == 23
assert records[2]["exit_code"] == 0
assert records[0]["completed_at"].endswith("Z")
assert records[1]["completed_at"].endswith("Z")
sample = Path(sys.argv[3]).read_text()
assert sys.argv[4] not in proof_text
assert sys.argv[4] not in sample
assert sys.argv[5] not in proof_text
assert sys.argv[5] not in sample
PY
mkdir -p "$base/bin"
cat > "$base/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '[]\n'
GH
chmod +x "$base/bin/gh"
python3 - "$base" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
for name, wait, count in (("long", 6000, 20), ("none", 0, 20), ("small", 6000, 3)):
    folder = root / name
    folder.mkdir(parents=True, exist_ok=True)
    with (folder / "proof-browser-runs.jsonl").open("w", encoding="utf-8") as output:
        for _ in range(count):
            output.write(json.dumps({"completed_at": "2026-11-27T11:30:00Z",
                                     "lock_wait_ms": wait, "run_ms": 250}) + "\n")
fixtures = {
    "mixed": [
        {"completed_at": "2026-11-27T11:30:00Z", "lock_wait_ms": 100, "run_ms": 250, "exit_code": 0},
        {"completed_at": "2026-11-27T11:31:00Z", "lock_wait_ms": 300, "run_ms": 250, "exit_code": 0},
        {"completed_at": "2026-11-27T11:32:00Z", "lock_wait_ms": 700, "run_ms": 250},
        {"completed_at": "2026-11-27T11:33:00Z", "lock_wait_ms": 9000, "run_ms": 250, "exit_code": 3},
        {"completed_at": "2026-11-27T11:34:00Z", "lock_wait_ms": "bad", "run_ms": 250},
        {"completed_at": "2026-11-27T11:35:00Z", "lock_wait_ms": 100, "run_ms": "bad", "exit_code": 0},
    ],
    "all-failed": [
        {"completed_at": "2026-11-27T11:30:00Z", "lock_wait_ms": 6000, "run_ms": 250, "exit_code": 1},
        {"completed_at": "2026-11-27T11:31:00Z", "lock_wait_ms": "bad", "run_ms": 250, "exit_code": 0},
        {"completed_at": "2026-11-27T11:32:00Z", "lock_wait_ms": 100, "run_ms": None, "exit_code": 0},
    ],
}
for name, rows in fixtures.items():
    folder = root / name
    folder.mkdir(parents=True, exist_ok=True)
    with (folder / "proof-browser-runs.jsonl").open("w", encoding="utf-8") as output:
        for row in rows:
            output.write(json.dumps(row) + "\n")
PY
python3 - "$base/mixed" "$base/all-failed" <<'PY'
import sys
from datetime import datetime, timezone
import proof_browser_health

now = datetime(2026, 11, 27, 12, tzinfo=timezone.utc)
counts = {}
values = proof_browser_health.collect(sys.argv[1], sys.argv[1], now.replace(hour=0), now, counts)
assert values[proof_browser_health.LOCK_WAIT_P50] == 300
assert values[proof_browser_health.LOCK_WAIT_P90] == 700
assert values[proof_browser_health.WAIT_OVER_THRESHOLD] == 0
assert values[proof_browser_health.FAILED_SAMPLE_COUNT] == 3
assert counts[proof_browser_health.LOCK_WAIT_P50] == 3
assert counts[proof_browser_health.FAILED_SAMPLE_COUNT] == 3

failed_counts = {}
failed = proof_browser_health.collect(sys.argv[2], sys.argv[2], now.replace(hour=0), now, failed_counts)
assert all(failed[metric] is None for metric in proof_browser_health.CRITERIA)
assert failed[proof_browser_health.FAILED_SAMPLE_COUNT] == 3
assert failed_counts[proof_browser_health.LOCK_WAIT_P50] == 0
assert failed_counts[proof_browser_health.FAILED_SAMPLE_COUNT] == 3
PY
python3 - "$base/long" <<'PY'
import sys
from datetime import datetime, timezone
import proof_browser_health

now = datetime(2026, 11, 27, 12, tzinfo=timezone.utc)
values = proof_browser_health.collect(sys.argv[1], sys.argv[1], now.replace(hour=0), now)
assert values[proof_browser_health.LOCK_WAIT_P50] == 6000
assert values[proof_browser_health.LOCK_WAIT_P90] == 6000
assert values[proof_browser_health.WAIT_OVER_THRESHOLD] == 100
PY
small_output=""
for name in long none small; do
  folder="$base/$name"
  output="$(PATH="$base/bin:$PATH" ZF_REPO=example/repo MAC_AUTOPILOT_RUNTIME_DIR="$folder" \
    python3 "$script_dir/health-live-fixture.py" node_health --runtime "$folder" --audit "$base/audit.jsonl" \
      --hours 5 --now 2026-11-27T12:00:00Z --json "$folder/node-health.json" 2>&1)"
  [[ -n "$output" ]] || { printf 'node_health.py printed no scorecard for %s\n' "$name" >&2; exit 1; }
  [[ "$name" != small ]] || small_output="$output"
done
jq -e '[.metrics[] | select(.id | startswith("delivery.proof_browser_")) | .status] | length == 3 and all(. == "UNHEALTHY")' "$base/long/node-health.json" >/dev/null
jq -e '[.metrics[] | select(.id | startswith("delivery.proof_browser_")) | .status] | length == 3 and all(. == "OK")' "$base/none/node-health.json" >/dev/null
jq -e '[.metrics[] | select(.id | startswith("delivery.proof_browser_")) | .status] | length == 3 and all(. == "LOW-N")' "$base/small/node-health.json" >/dev/null
jq -e '[.metrics[] | select(.id | startswith("delivery.proof_browser_")) | .sample_n] | length == 3 and all(. == 3)' "$base/small/node-health.json" >/dev/null
[[ "$small_output" == *"LOW-N"* ]]
echo 'proof-browser-health.test.sh: PASS'
