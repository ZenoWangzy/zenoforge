#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
scratch="$test_env_root/scratch"
luna="$scratch/luna"
worker_calls="$test_env_root/worker-calls"
current_ticket="$luna/ticket-current"
current_result_seen="$test_env_root/current-result-seen.json"
mkdir -p "$scratch/bin" "$luna/ticket-old" "$luna/ticket-recent" \
  "$luna/ticket-active" "$luna/not-a-ticket" "$current_ticket"
printf '%s\n' '{"key":"old","final":"implemented"}' > "$luna/ticket-old/result.json"
printf '%s\n' '{"key":"recent","final":"implemented"}' > "$luna/ticket-recent/result.json"
printf '%s\n' 'in progress' > "$luna/ticket-active/progress.log"
printf '%s\n' '{"key":"other","final":"implemented"}' > "$luna/not-a-ticket/result.json"
printf '%s\n' '{"key":"current","final":"previous"}' > "$current_ticket/result.json"
touch -d '91 days ago' "$luna/ticket-old/result.json" "$luna/ticket-active/progress.log" \
  "$luna/not-a-ticket/result.json" "$current_ticket/result.json"
touch -d '89 days ago' "$luna/ticket-recent/result.json"
printf '%s\n' 'fixture rules' > "$luna/common-rules.md"
cat > "$scratch/bin/worker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$1" >> "$WORKER_CALLS"
if [[ "$1" == current-impl ]]; then
  cp "$CURRENT_TICKET/result.json" "$CURRENT_RESULT_SEEN"
fi
stage_dir="$WORKER_SCRATCH_ROOT/luna/$1"
mkdir -p "$stage_dir"
printf '%s\n' '{"status":"done"}' > "$stage_dir/last.md"
SH
chmod +x "$scratch/bin/worker"
export WORKER_CALLS="$worker_calls" CURRENT_TICKET="$current_ticket" CURRENT_RESULT_SEEN="$current_result_seen"
WORKER_SCRATCH_ROOT="$scratch" bash "$engine/bin/luna-ticket" current \
  "$test_env_root/worktree" "$test_env_root/ticket.md" "$test_env_root/spec.md" "$test_env_root/notes.md" --impl-only

test ! -e "$luna/ticket-old"
test -d "$luna/ticket-recent"
test -r "$luna/ticket-recent/result.json"
jq -e '.final == "implemented"' "$luna/ticket-recent/result.json" >/dev/null
test -d "$luna/not-a-ticket"
jq -e '.final == "implemented"' "$luna/not-a-ticket/result.json" >/dev/null
test -d "$luna/ticket-active"
test -r "$luna/ticket-active/progress.log"
test ! -e "$luna/ticket-active/result.json"
test -d "$current_ticket"
jq -e '.final == "previous"' "$current_result_seen" >/dev/null
jq -e '.final == "implemented"' "$current_ticket/result.json" >/dev/null
test -f "$luna/.ticket-retention-last-scan"
test "$(wc -l < "$worker_calls")" -eq 1
grep -qx 'current-impl' "$worker_calls"

mkdir -p "$luna/ticket-after-sweep"
printf '%s\n' '{"key":"after-sweep","final":"implemented"}' > "$luna/ticket-after-sweep/result.json"
touch -d '91 days ago' "$luna/ticket-after-sweep/result.json"
WORKER_SCRATCH_ROOT="$scratch" bash "$engine/bin/luna-ticket" later \
  "$test_env_root/worktree" "$test_env_root/ticket.md" "$test_env_root/spec.md" "$test_env_root/notes.md" --impl-only
test -d "$luna/ticket-after-sweep"
test "$(wc -l < "$worker_calls")" -eq 2
grep -qx 'later-impl' "$worker_calls"
