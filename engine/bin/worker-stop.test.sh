#!/usr/bin/env bash
# worker-stop reports "stopped" only when the run's event log is still, and stops a child that left the process group.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
fail() { echo "FAIL $1"; exit 1; }
rc=0; "$here/worker-stop" >/dev/null || rc=$?; [[ $rc == 64 ]] || fail 'no key must exit 64'
(
  export WORKER_SCRATCH_ROOT="$test_env_root/stop-markers" ZF_WORKER_STOP_QUIET=0
  marker="$WORKER_SCRATCH_ROOT/luna/marker/stopped-by"
  mkdir -p "${marker%/*}"
  SCOPE_STOP_CALLS="$WORKER_SCRATCH_ROOT/scope-stop-calls"
  export SCOPE_STOP_CALLS
  systemctl() {
    case "$*" in
      *--all*) printf 'luna-marker-123.scope loaded active running\n' ;;
      *' is-active '*) return 1 ;;
      *' stop '*) printf '%s\n' "${3:-}" >> "$SCOPE_STOP_CALLS"; cp "${WORKER_STOP_EXPECTED_MARKER:-$WORKER_SCRATCH_ROOT/luna/marker/stopped-by}" "$WORKER_SCRATCH_ROOT/marker-at-stop" ;;
    esac
  }
  sleep() { :; }
  export -f systemctl sleep

  ZF_STOP_BY=supervisor-test ZF_STOP_REASON='CI green; ending local wait' "$here/worker-stop" marker >/dev/null || fail 'stop with reason failed'
  [[ -s "$marker" ]] || fail 'stop did not write a marker'
  text="$(cat "$marker")"
  [[ "$text" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z[[:space:]] ]] || fail 'stop marker has no UTC timestamp'
  [[ "$text" == *supervisor-test* && "$text" == *'CI green; ending local wait'* ]] || fail 'stop marker omitted the caller or reason'
  cmp -s "$marker" "$WORKER_SCRATCH_ROOT/marker-at-stop" || fail 'stop marker was not written before signalling the scope'

  printf 'old stop reason\n' > "$marker"
  touch -d '2 minutes ago' "$marker"
  "$here/worker-stop" marker >/dev/null || fail 'stop with an old marker failed'
  text="$(cat "$marker")"
  [[ "$text" != *'old stop reason'* && "$text" == *'no reason given'* ]] || fail 'old stop marker was not replaced with the default reason'
  caller_pattern="by=.+ pid=$BASHPID reason=no reason given"
  [[ "$text" =~ $caller_pattern ]] || fail 'default stop caller omitted the parent process name or pid'
  cmp -s "$marker" "$WORKER_SCRATCH_ROOT/marker-at-stop" || fail 'old stop marker was not replaced before signalling the scope'

  printf 'memory shed: preserving the original caller and reason\n' > "$WORKER_SCRATCH_ROOT/expected-marker"
  cp "$WORKER_SCRATCH_ROOT/expected-marker" "$marker"
  touch -d '30 seconds ago' "$marker"
  ZF_STOP_BY=supervisor-test ZF_STOP_REASON='another reason' "$here/worker-stop" marker >/dev/null || fail 'stop with a fresh marker failed'
  cmp -s "$marker" "$WORKER_SCRATCH_ROOT/expected-marker" || fail 'stop replaced a marker younger than 60 seconds'
  cmp -s "$marker" "$WORKER_SCRATCH_ROOT/marker-at-stop" || fail 'fresh stop marker changed after signalling the scope'
  scope_override='zf-remote-marker-01234567.scope'
  printf '%s\n' 'zf-remote-marker-aaaaaaaa' > "$WORKER_SCRATCH_ROOT/luna/marker/remote.scope"
  mkdir -p "$WORKER_SCRATCH_ROOT/tmp/luna-marker-11.test"
  printf '%s\n' "$scope_override" > "$WORKER_SCRATCH_ROOT/tmp/luna-marker-11.test/scope"
  : > "$SCOPE_STOP_CALLS"
  ZF_STOP_BY=supervisor-test ZF_STOP_REASON='worker end cleanup' "$here/worker-stop" marker "$scope_override" >/dev/null || fail 'stop with an explicit remote scope failed'
  grep -Fxq "$scope_override" "$SCOPE_STOP_CALLS" || fail 'explicit remote scope did not use the worker-stop path'
  run_pid=12345
  run_marker="$WORKER_SCRATCH_ROOT/luna/marker/runs/$run_pid/stopped-by"
  mkdir -p "${run_marker%/*}"
  ZF_STOP_BY=supervisor-test ZF_STOP_REASON='worker end cleanup' WORKER_STOP_EXPECTED_MARKER="$run_marker" \
    "$here/worker-stop" marker "$scope_override" "$run_pid" >/dev/null || fail 'stop with a per-run marker failed'
  [[ -s "$run_marker" ]] || fail 'per-run stop marker was not written'
  cmp -s "$run_marker" "$WORKER_SCRATCH_ROOT/marker-at-stop" || fail 'per-run stop marker was not written before signalling the scope'
  grep -Fxq "$scope_override" "$SCOPE_STOP_CALLS" || fail 'per-run stop did not use the worker-stop path'
  [[ -f "$marker" ]] || fail 'per-run stop overwrote the shared stop marker'
  factory_scope_override='zf-remote-alpha-marker-89abcdef.scope'
  printf '%s\n' 'zf-remote-alpha-marker-aaaaaaaa' > "$WORKER_SCRATCH_ROOT/luna/marker/remote.scope"
  mkdir -p "$WORKER_SCRATCH_ROOT/tmp/luna-marker-12.test"
  printf '%s\n' "$factory_scope_override" > "$WORKER_SCRATCH_ROOT/tmp/luna-marker-12.test/scope"
  ZF_STOP_BY=supervisor-test ZF_STOP_REASON='worker end cleanup' "$here/worker-stop" marker "$factory_scope_override" >/dev/null || fail 'stop with a factory remote scope failed'
  grep -Fxq "$factory_scope_override" "$SCOPE_STOP_CALLS" || fail 'factory remote scope did not use the worker-stop path'
  echo 'PASS worker-stop: reason recorded before signals, old marker replaced, fresh marker preserved'
)
# The scope cases need a user systemd manager; a CI container has none.
systemd-run --user --scope --quiet true 2>/dev/null || { echo 'PASS usage and stop markers (no user systemd manager here: scope cases skipped)'; exit 0; }
T="$(mktemp -d)"; tag="wstest$$"
cleanup() { systemctl --user stop "luna-$tag-1-$$.scope" "luna-$tag-1-more-$$.scope" >/dev/null 2>&1 || true; [[ -z ${stray:-} ]] || pkill -g "$stray" 2>/dev/null || true; rm -rf -- "$T" "$test_env_root"; }
trap cleanup EXIT
writer='for i in $(seq 40); do echo x >> "$0/events.jsonl"; sleep 1; done'
mkdir -p "$T/luna/$tag-1" "$T/luna/$tag-1-more" "$T/luna/$tag-2"
# A run in a scope whose writer double-forks into its own session, as a backend command does.
systemd-run --user --scope --quiet --unit="luna-$tag-1-$$" bash -c "( setsid bash -c '$writer' \"\$0\" & ); sleep 40" "$T/luna/$tag-1" >/dev/null 2>&1 &
# A second run whose key starts with the first key: stopping the first must leave it alone.
systemd-run --user --scope --quiet --unit="luna-$tag-1-more-$$" bash -c "$writer" "$T/luna/$tag-1-more" >/dev/null 2>&1 &
sleep 3
WORKER_SCRATCH_ROOT="$T" ZF_WORKER_STOP_QUIET=3 "$here/worker-stop" "$tag-1" >/dev/null || fail 'a scoped run with a detached child was not stopped'
a="$(wc -l < "$T/luna/$tag-1/events.jsonl")"; m1="$(wc -l < "$T/luna/$tag-1-more/events.jsonl")"; sleep 2
[[ "$(wc -l < "$T/luna/$tag-1/events.jsonl")" == "$a" ]] || fail 'the detached child kept writing after "stopped"'
[[ "$(wc -l < "$T/luna/$tag-1-more/events.jsonl")" -gt "$m1" ]] || fail 'stopping one key also stopped a longer key with the same prefix'
# A writer outside any scope and with no pid file cannot be reached: the answer must be "still running", not "stopped".
setsid bash -c "$writer" "$T/luna/$tag-2" >/dev/null 2>&1 & stray=$!
sleep 2
rc=0; out="$(WORKER_SCRATCH_ROOT="$T" ZF_WORKER_STOP_QUIET=3 "$here/worker-stop" "$tag-2")" || rc=$?
[[ $rc == 1 && "$out" == *'STILL RUNNING'* ]] || fail "a run that keeps writing events was reported stopped (rc=$rc)"
echo 'PASS worker-stop: detached child stopped, prefix key untouched, unreachable writer reported still running'
