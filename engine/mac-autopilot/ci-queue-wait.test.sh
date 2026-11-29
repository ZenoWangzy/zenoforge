#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
a="$test_env_root/queue-wait"
mkdir -p "$a" "$test_env_root/bin"
printf '%s\n' '{"units":[]}' > "$a/units.json"
cat > "$a/fixture.json" <<'JSON'
{
  "runs": [],
  "engine_runs": [
    {"id": 101, "name": "engine-tests", "event": "pull_request", "head_branch": "agent/a", "status": "completed", "created_at": "2026-10-21T11:00:00Z"},
    {"id": 102, "name": "engine-tests", "event": "pull_request", "head_branch": "agent/b", "status": "in_progress", "created_at": "2026-10-21T12:00:00Z"},
    {"id": 103, "name": "engine-tests", "event": "push", "head_branch": "main", "status": "completed", "conclusion": "success", "created_at": "2026-10-21T12:00:00Z", "updated_at": "2026-10-21T12:25:00Z"}
  ],
  "jobs": {
    "101": [
      {"name":"suites (0)","created_at":"2026-10-21T12:00:00Z","started_at":"2026-10-21T12:01:00Z","completed_at":"2026-10-21T12:02:00Z","runner_name":"runner"},
      {"name":"suites (1)","created_at":"2026-10-21T12:01:00Z","started_at":"2026-10-21T12:10:00Z","completed_at":"2026-10-21T12:15:00Z","runner_name":"runner"},
      {"name":"select","created_at":"2026-10-21T12:00:00Z","started_at":"2026-10-21T12:04:00Z","completed_at":"2026-10-21T12:05:00Z","runner_name":"runner"},
      {"name":"suites (2)","created_at":"2026-10-21T12:00:00Z","started_at":"2026-10-21T12:00:00Z","runner_name":null},
      {"name":"suites (3)","created_at":"2026-10-21T12:25:00Z","started_at":"2026-10-21T12:20:00Z","runner_name":"runner"},
      {"name":"suites (4)","created_at":"2026-10-21T12:30:00Z","started_at":"2026-10-21T12:31:00Z","runner_name":"runner"}
    ],
    "102": [
      {"name":"suites (0)","created_at":"2026-10-21T12:17:00Z","started_at":"2026-10-21T12:20:00Z","runner_name":"runner"}
    ],
    "103": [
      {"name":"suites (0)","created_at":"2026-10-21T12:13:00Z","started_at":"2026-10-21T12:15:00Z","completed_at":"2026-10-21T12:25:00Z","runner_name":"runner"}
    ]
  }
}
JSON
printf '%s\n' '{"101":{"created":"2026-10-21T11:00:00Z","jobs":[]}}' > "$a/ci-spend-cache.json"
python3 "$script_dir/ci_spend.py" --runtime "$a" --now 2026-10-21T12:30:00Z --fixture "$a/fixture.json" >/dev/null
jq -e '
  .queue_wait.hourly[] | select(.hour == "2026-10-21T12:00:00Z") |
  .all == {n:5,p50_min:3,p90_min:9} and
  .pr_suites == {n:3,p50_min:3,p90_min:9} and
  .main_suites == {n:1,p50_min:2,p90_min:2}
' "$a/ci-spend.json" >/dev/null
jq -e '.queue_wait.last_hour.pr_suites == {n:3,p50_min:3,p90_min:9}' "$a/ci-spend.json" >/dev/null
jq -e '."101".queue_waits | length == 5' "$a/ci-queue-wait-cache.json" >/dev/null
jq -e 'has("102") | not' "$a/ci-spend-cache.json" >/dev/null
jq '.pr_failed_cancelled_pct = 20.004 | .waste_pct = 25' "$a/ci-spend.json" > "$a/ci-spend-with-runner-share.json"
mv "$a/ci-spend-with-runner-share.json" "$a/ci-spend.json"

cat > "$test_env_root/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' '{}'
GH
chmod +x "$test_env_root/bin/gh"
export PATH="$test_env_root/bin:$PATH"
python3 "$script_dir/node_health.py" --runtime "$a" --now 2026-10-21T12:30:00Z --json "$a/node-health.json" > "$a/scorecard.txt"
grep -Fq 'CI queue wait p50 min, last hour' "$a/scorecard.txt"
grep -Fq 'CI queue wait p90 min, last hour' "$a/scorecard.txt"
grep -Fq '2026-10-21T12:00:00Z' "$a/scorecard.txt"
jq -e '[.metrics[] | select(.id == "ci.queue_wait_p90_min") | .value] == [9]' "$a/node-health.json" >/dev/null
jq -e '[.metrics[] | select(.id == "ci.pr_suite_queue_wait_p90_min") | .value] == [9]' "$a/node-health.json" >/dev/null
jq -e '[.metrics[] | select(.id == "ci.pr_failed_cancelled_runner_pct") | .value] == [20.004]' "$a/node-health.json" >/dev/null
jq -e '[.metrics[] | select(.id == "ci.waste_runner_pct") | .value] == [25]' "$a/node-health.json" >/dev/null

python3 "$script_dir/node_health.py" --runtime "$a" --now 2026-10-21T15:00:00Z --json "$a/stale.json" >/dev/null
jq -e '[.metrics[] | select(.id == "ci.queue_wait_p90_min") | .value] == [null]' "$a/stale.json" >/dev/null

jq '.engine_runs = [] | .jobs = {}' "$a/fixture.json" > "$a/later.json"
python3 "$script_dir/ci_spend.py" --runtime "$a" --now 2026-10-21T18:00:00Z --fixture "$a/later.json" >/dev/null
jq -e '.queue_wait.hourly[] | select(.hour == "2026-10-21T12:00:00Z") | .pr_suites == {n:3,p50_min:3,p90_min:9}' "$a/ci-spend.json" >/dev/null
