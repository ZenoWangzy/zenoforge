#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(cd -- "$SCRIPT_DIR/../.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/zenoforge-health-maintenance-test.XXXXXX")"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  [[ "$expected" == "$actual" ]] || { printf 'not ok - %s: expected %s, got %s\n' "$label" "$expected" "$actual" >&2; exit 1; }
  printf 'ok - %s\n' "$label"
}

fixture_repo="$tmp/repo"
fixture_agent="$tmp/agent"
mkdir -p -- "$fixture_repo/engine/night" "$fixture_agent/night" "$tmp/bin"
cp -- "$REPO_DIR/engine/config.sh" "$fixture_repo/engine/config.sh"
cp -- "$SCRIPT_DIR/health-maintenance.sh" "$fixture_repo/engine/night/health-maintenance.sh"
cat > "$fixture_repo/engine/night/node-health.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$PRODUCTION_MONITOR_ARGS"
printf '%s\n' "$PRODUCTION_MONITOR_OUTPUT"
exit "$PRODUCTION_MONITOR_EXIT"
EOF
cat > "$fixture_repo/engine/worktree-lifecycle.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  reap)
    printf '%s\n' "${WORKTREE_REAP_BUDGET_SECONDS:-unset}" > "$WORKTREE_REAP_BUDGET_FILE"
    printf '%s\n' "${WORKTREE_REAP_MAX_PER_RUN:-unset}" > "$WORKTREE_REAP_MAX_FILE"
    printf '%s\n' "${ZF_WORKTREE_REAP_TIMEOUT_SECONDS:-unset}" > "$WORKTREE_REAP_BUDGET_TIMEOUT_FILE"
    printf '%s\n' "${WORKTREE_REAP_PATCH_BATCHES_PER_RUN:-unset}" > "$WORKTREE_REAP_PATCH_BATCHES_FILE"
    printf 'worktree sweep completed\n'
    ;;
  stats) printf 'worktrees=0 local_branches=0 remote_branches=0 stale_over_24h=0\n' ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$fixture_repo/engine/night/node-health.sh" "$fixture_repo/engine/worktree-lifecycle.sh"
cat > "$fixture_repo/engine/night/maintainer-health-mail.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$MAINTAINER_MAIL_ARGS"
printf 'maintainer health mail: sent\n'
EOF
chmod +x "$fixture_repo/engine/night/maintainer-health-mail.sh"
cat > "$tmp/bin/timeout" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == -k && "$2" == 5 ]] || exit 90
if [[ "${5:-}" == */worktree-lifecycle.sh && "${6:-}" == reap ]]; then
  printf '%s\n' "$3" > "$WORKTREE_REAP_TIMEOUT_FILE"
fi
shift 3
exec "$@"
EOF
chmod +x "$tmp/bin/timeout"

run_maintenance() {
  local monitor_exit="$1" monitor_output="$2" reaper_timeout="$3"
  AGENT_HOME="$fixture_agent" \
  ZF_NIGHT_DIR="$fixture_agent/night" \
  ZF_REPO_DIR="$fixture_repo" \
  PRODUCTION_MONITOR_ARGS="$tmp/production-monitor-args" \
  PRODUCTION_MONITOR_EXIT="$monitor_exit" \
  PRODUCTION_MONITOR_OUTPUT="$monitor_output" \
  WORKTREE_REAP_BUDGET_FILE="$tmp/worktree-reap-budget" \
  WORKTREE_REAP_MAX_FILE="$tmp/worktree-reap-max" \
  WORKTREE_REAP_BUDGET_TIMEOUT_FILE="$tmp/worktree-reap-budget-timeout" \
  WORKTREE_REAP_TIMEOUT_FILE="$tmp/worktree-reap-timeout" \
  WORKTREE_REAP_PATCH_BATCHES_FILE="$tmp/worktree-reap-patch-batches" \
  ZF_WORKTREE_REAP_TIMEOUT_SECONDS="$reaper_timeout" \
  PATH="${MAINTENANCE_TEST_PATH:-$tmp/bin}:$PATH" \
    bash "$fixture_repo/engine/night/health-maintenance.sh" maintenance
}

AGENT_HOME="$fixture_agent" \
ZF_NIGHT_DIR="$fixture_agent/night" \
ZF_REPO_DIR="$fixture_repo" \
MAINTAINER_MAIL_ARGS="$tmp/founder-mail-args" \
PATH="$tmp/bin:$PATH" \
  bash "$fixture_repo/engine/night/health-maintenance.sh" founder-mail

[[ "$(cat "$tmp/founder-mail-args")" == tick ]]
jq -e '.verdict == "OK" and .detail == "maintainer health mail tick completed"' \
  "$fixture_agent/night/founder-health-mail-last-result.json" >/dev/null
echo 'ok - health maintenance invokes maintainer mail without a HEALTH path'

run_maintenance 0 'production monitor completed' ''
[[ "$(cat "$tmp/production-monitor-args")" == --prod-anomaly-only ]]
[[ "$(cat "$tmp/worktree-reap-timeout")" == 180 ]]
[[ "$(cat "$tmp/worktree-reap-budget-timeout")" == 180 ]]
[[ "$(cat "$tmp/worktree-reap-patch-batches")" == 1 ]]
[[ "$(cat "$tmp/worktree-reap-budget")" == 8 ]]
[[ "$(cat "$tmp/worktree-reap-max")" == 3 ]]
jq -e '.verdict == "OK" and .detail == "production monitor completed"' \
  "$fixture_agent/night/production-monitor-last-result.json" >/dev/null
echo 'ok - ten-minute health maintenance invokes bounded maintenance steps'

monitor_failure_output=$'production monitor failure detail\nproduction monitor verdict=UNKNOWN read failed'
for expected in 1 2 3; do
  failure_log="$tmp/production-monitor-failure-${expected}.stderr"
  if run_maintenance 7 "$monitor_failure_output" '' 2>"$failure_log"; then
    printf 'not ok - BROKEN production monitor run %s returned success\n' "$expected" >&2
    exit 1
  fi
  assert_eq "BROKEN production monitor run $expected logs its failure detail" \
    $'health-maintenance: production monitor failed (exit 7): production monitor verdict=UNKNOWN read failed\nhealth-maintenance: production monitor output follows:\nproduction monitor failure detail\nproduction monitor verdict=UNKNOWN read failed' \
    "$(cat -- "$failure_log")"
  assert_eq "BROKEN production monitor run increments streak to $expected" "$expected" \
    "$(jq -r '.broken_streak // "missing"' "$fixture_agent/night/production-monitor-last-result.json")"
done
assert_eq 'production monitor result keeps the latest failure text' \
  'production monitor failed (exit 7): production monitor verdict=UNKNOWN read failed' \
  "$(jq -r '.detail' "$fixture_agent/night/production-monitor-last-result.json")"
printf 'ok - three BROKEN production monitor runs persist the failure streak and detail\n'

large_monitor_output='primary cause marker'
for ((index = 0; index < 5000; index += 1)); do
  large_monitor_output+=$'\nmonitor diagnostic chunk'
done
large_monitor_output+=$'\nproduction monitor final summary'
large_failure_log="$tmp/large-production-monitor-failure.stderr"
if run_maintenance 7 "$large_monitor_output" '' 2>"$large_failure_log"; then
  printf 'not ok - large production monitor failure returned success\n' >&2
  exit 1
fi
logged_large_output="$(sed -n '3,$p' "$large_failure_log")"
if [[ "$logged_large_output" != "$large_monitor_output" ]]; then
  printf 'not ok - production monitor journal output is incomplete\n' >&2
  exit 1
fi
printf 'ok - large production monitor failure logs its complete output\n'

monitor_log_path="$fixture_agent/night/production-monitor.log"
rm -- "$monitor_log_path"
mkdir -- "$monitor_log_path"
retention_failure_log="$tmp/production-monitor-retention-failure.stderr"
if run_maintenance 0 'retention failure cause marker' '' 2>"$retention_failure_log"; then
  printf 'not ok - production monitor output retention failure returned success\n' >&2
  exit 1
fi
grep -Fxq 'retention failure cause marker' "$retention_failure_log" \
  || { printf 'not ok - output retention failure dropped captured output\n' >&2; exit 1; }
rmdir -- "$monitor_log_path"
printf 'ok - output retention failure logs captured output\n'

mkdir -p -- "$tmp/fail-production-output-bin"
cat > "$tmp/fail-production-output-bin/mktemp" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  */.production-monitor-output.XXXXXX) exit 1 ;;
esac
exec /usr/bin/mktemp "$@"
EOF
chmod +x "$tmp/fail-production-output-bin/mktemp"
failure_log="$tmp/production-monitor-output-create.stderr"
if MAINTENANCE_TEST_PATH="$tmp/fail-production-output-bin:$tmp/bin" \
  run_maintenance 0 'unused monitor output' '' 2>"$failure_log"; then
  printf 'not ok - production monitor output creation failure returned success\n' >&2
  exit 1
fi
assert_eq 'production monitor output creation failure logs its reason' \
  'health-maintenance: could not create monitor output file' \
  "$(cat -- "$failure_log")"
jq -e '.verdict == "BROKEN" and .detail == "could not create monitor output file"' \
  "$fixture_agent/night/production-monitor-last-result.json" >/dev/null
printf 'ok - production monitor output creation failure stays BROKEN\n'

run_maintenance 0 'production monitor recovered' ''
assert_eq 'an OK production monitor run clears the broken streak' '0' \
  "$(jq -r '.broken_streak // "missing"' "$fixture_agent/night/production-monitor-last-result.json")"
if run_maintenance 7 'production monitor failure one' ''; then exit 1; fi
run_maintenance 0 'production monitor recovered between failures' ''
if run_maintenance 7 'production monitor failure two' ''; then exit 1; fi
if run_maintenance 7 'production monitor failure three' ''; then exit 1; fi
assert_eq 'an OK between three BROKEN runs leaves the consecutive streak below alert threshold' '2' \
  "$(jq -r '.broken_streak // "missing"' "$fixture_agent/night/production-monitor-last-result.json")"
printf 'ok - an OK between BROKEN production monitor runs prevents a three-run streak\n'

run_maintenance 0 'production monitor completed' '37'
[[ "$(cat "$tmp/worktree-reap-timeout")" == 37 ]]
[[ "$(cat "$tmp/worktree-reap-budget-timeout")" == 37 ]]
echo 'ok - health maintenance preserves the configured reaper timeout'
