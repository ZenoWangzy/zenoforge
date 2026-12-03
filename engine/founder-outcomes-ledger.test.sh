#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/lib.d/founder-outcomes-ledger.sh"

fail() {
  printf 'founder-outcomes-ledger.test.sh: %s\n' "$*" >&2
  exit 1
}

assert_has_at() {
  founder_outcomes_ledger_contains_recent "$1" "$2" "$3" "$4" || fail "$5"
}

assert_missing_at() {
  local rc=0
  founder_outcomes_ledger_contains_recent "$1" "$2" "$3" "$4" || rc=$?
  [[ "$rc" -eq 1 ]] || fail "$5"
}

now=1796200000
later=$((now + 31536001))
cutoff=$((later - 31536000))
later_at="$(date -u -d "@$later" '+%Y-%m-%dT%H:%M:%SZ')"
cutoff_at="$(date -u -d "@$cutoff" '+%Y-%m-%dT%H:%M:%SZ')"
recent_at="$(date -u -d "@$((later - 86400))" '+%Y-%m-%dT%H:%M:%SZ')"
old_at="$(date -u -d "@$((cutoff - 1))" '+%Y-%m-%dT%H:%M:%SZ')"
ledger="$TMPDIR/founder-outcomes-sent"

founder_outcomes_ledger_record "$ledger" 1001 sha-1001 "$now"
assert_has_at "$ledger" 1001 sha-1001 "$now" 'newly sent issue/SHA pair suppresses a replay'
printf '2001 sha-legacy\n2002 sha-expired %s\n2003 sha-cutoff %s\n2004 sha-recent %s\n' \
  "$old_at" "$cutoff_at" "$recent_at" >> "$ledger"
founder_outcomes_ledger_prune "$ledger" "$later"

assert_missing_at "$ledger" 1001 sha-1001 "$later" 'a key older than 365 days is pruned'
assert_missing_at "$ledger" 2002 sha-expired "$later" 'an older timestamped key is pruned'
assert_has_at "$ledger" 2001 sha-legacy "$later" 'a legacy two-column key remains deduplicated during migration'
assert_has_at "$ledger" 2003 sha-cutoff "$later" 'the exact 365-day cutoff key remains deduplicated'
assert_has_at "$ledger" 2004 sha-recent "$later" 'a recent timestamped key remains deduplicated'
grep -Fxq "2001 sha-legacy $later_at" "$ledger" || fail 'legacy row is timestamped during migration'
grep -Fxq "2003 sha-cutoff $cutoff_at" "$ledger" || fail 'cutoff row keeps its timestamp'
[[ "$(wc -l < "$ledger" | tr -d ' ')" == 3 ]] || fail 'only expired keys are pruned'

concurrent_ledger="$TMPDIR/concurrent-ledger"
queue_lock="$TMPDIR/founder-outcomes-queue.lock"
append_under_lock() {
  local queue_lock_fd
  exec {queue_lock_fd}>"$queue_lock"
  flock -x "$queue_lock_fd"
  founder_outcomes_ledger_record "$concurrent_ledger" "$1" "$2" "$later"
}
append_under_lock 3001 sha-3001 &
first_writer=$!
append_under_lock 3002 sha-3002 &
second_writer=$!
wait "$first_writer"
wait "$second_writer"
assert_has_at "$concurrent_ledger" 3001 sha-3001 "$later" 'serialized concurrent append retains the first pair'
assert_has_at "$concurrent_ledger" 3002 sha-3002 "$later" 'serialized concurrent append retains the second pair'
[[ "$(wc -l < "$concurrent_ledger" | tr -d ' ')" == 2 ]] || fail 'concurrent appends do not lose ledger rows'

printf 'ok - founder outcome ledger retention and concurrent append\n'
