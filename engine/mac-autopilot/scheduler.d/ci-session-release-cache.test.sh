#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$test_env_root/ci-session-release-cache"
mkdir -p "$fixture/runtime"
A="$fixture/runtime"
UNITS="$A/units.json"
LOG="$A/scheduler.log"
STAMP=cache-test
CFG='{"factory_prs_only":true}'
GATED_LABEL=agent/ci-gated
SCHED_LOCK_HELD=true
SCHEDULER_LOCK_YIELDED=false
TICK_PRS='[]'
SESSION_RELEASE_PRS="$(jq -cn '[range(1;41) | {number:.,labels:[{name:"session-owned"}]}]')"
jq -cn '[range(1;41) | {id:("pr-"+tostring),pr:.,stage:"review-pending",hotpatch:false,history:[]}] | {units:.}' > "$UNITS"
cp "$UNITS" "$fixture/ledger.before"
: > "$LOG"
: > "$fixture/reads"
: > "$fixture/writes"
: > "$fixture/decisions"

jqf() {
  local arg
  for arg in "$@"; do
    [[ ! -e "$arg" ]] || ! [[ "$arg" -ef "$UNITS" ]] || printf 'read\n' >> "$fixture/reads"
  done
  command jq "$@"
}
scheduler_lock_yield_between_units() {
  if [[ "${CACHE_TEST_SCENARIO:-census}" == census || "${CACHE_TEST_SCENARIO:-census}" == fallback ]]; then
    TICK_PRS='[]'
  elif [[ "${CACHE_TEST_MUTATED:-false}" != true ]]; then
    jq --arg id pr-1 '.units |= map(if .id == $id then .stage = "closed" else . end)' "$UNITS" > "$fixture/units.next"
    mv "$fixture/units.next" "$UNITS"
    cp "$UNITS" "$fixture/ledger.after-external-write"
    CACHE_TEST_MUTATED=true
  fi
  SCHEDULER_LOCK_YIELDED=true
  return 0
}
set_unit() { printf '%s\n' "$*" >> "$fixture/writes"; }
say() { printf '%s\n' "$*" >> "$fixture/decisions"; }
hist() { printf 'history'; }

source "$here/scheduler.d/tick-census.sh"
source "$here/scheduler.d/ci-status.sh"
slow_call_yield() { SESSION_RELEASE_PRS="$SESSION_RELEASE_PRS"; }
release_session_pr_units
[[ ! -e "$A/.session-release-units.$BASHPID" ]] \
  || { echo 'FAIL: release candidate snapshot hard link was left behind after the call' >&2; exit 1; }

parse_count="$(wc -l < "$fixture/reads")"
[[ "$parse_count" -le 2 ]] \
  || { printf 'FAIL: unchanged candidate snapshot parsed units.json %s times\n' "$parse_count" >&2; exit 1; }
cmp -s "$fixture/ledger.before" "$UNITS" \
  || { echo 'FAIL: ledger changed for candidates removed by the refreshed PR census' >&2; exit 1; }
[[ ! -s "$fixture/writes" && ! -s "$fixture/decisions" && ! -s "$LOG" ]] \
  || { echo 'FAIL: refreshed census changed ledger writes or decision logs' >&2; exit 1; }
printf 'PASS: refreshed census skipped 40 candidates; units.json parses=%s; ledger writes=0; decision lines=0\n' "$parse_count"

jq -cn '[range(1;3) | {id:("pr-"+tostring),pr:.,stage:"review-pending",hotpatch:false,history:[]}] | {units:.}' > "$UNITS"
SESSION_RELEASE_PRS="$(jq -cn '[range(1;3) | {number:.,labels:[{name:"session-owned"}]}]')"
TICK_PRS='[]'
SCHEDULER_LOCK_YIELDED=false
CACHE_TEST_SCENARIO=ledger
CACHE_TEST_MUTATED=false
: > "$fixture/reads"
: > "$fixture/writes"
: > "$fixture/decisions"
: > "$LOG"
release_session_pr_units
[[ ! -e "$A/.session-release-units.$BASHPID" ]] \
  || { echo 'FAIL: refreshed candidate snapshot hard link was left behind after the call' >&2; exit 1; }
parse_count="$(wc -l < "$fixture/reads")"
[[ "$parse_count" -le 2 ]] \
  || { printf 'FAIL: a changed ledger snapshot was parsed %s times\n' "$parse_count" >&2; exit 1; }
cmp -s "$fixture/ledger.after-external-write" "$UNITS" \
  || { echo 'FAIL: revalidation wrote an already-closed candidate' >&2; exit 1; }
[[ "$(wc -l < "$fixture/writes")" == 1 && "$(sed -n '1s/ .*//p' "$fixture/writes")" == pr-2 ]] \
  || { echo 'FAIL: fresh ledger revalidation did not write only the still-open candidate' >&2; exit 1; }
[[ "$(cat "$fixture/decisions")" == 'session-owned release unit=pr-2' ]] \
  || { echo 'FAIL: fresh ledger revalidation changed the decision lines' >&2; exit 1; }
printf 'PASS: changed ledger invalidated the snapshot; units.json parses=%s; pr-2 alone was parked\n' "$parse_count"

jq -cn '[range(1;3) | {id:("pr-"+tostring),pr:.,stage:"review-pending",hotpatch:false,history:[]}] | {units:.}' > "$UNITS"
cp "$UNITS" "$fixture/fallback.ledger.before"
SESSION_RELEASE_PRS="$(jq -cn '[range(1;3) | {number:.,labels:[{name:"session-owned"}]}]')"
TICK_PRS='[]'
SCHEDULER_LOCK_YIELDED=false
CACHE_TEST_SCENARIO=fallback
: > "$fixture/reads"
: > "$fixture/writes"
: > "$fixture/decisions"
: > "$LOG"
ln() { return 1; }
release_session_pr_units
[[ ! -e "$A/.session-release-units.$BASHPID" ]] \
  || { echo 'FAIL: failed hard-link cache left a file behind' >&2; exit 1; }
cmp -s "$fixture/fallback.ledger.before" "$UNITS" \
  || { echo 'FAIL: hard-link fallback changed the ledger' >&2; exit 1; }
[[ ! -s "$fixture/writes" && ! -s "$fixture/decisions" && ! -s "$LOG" ]] \
  || { echo 'FAIL: hard-link fallback changed ledger writes or decision logs' >&2; exit 1; }
printf 'PASS: hard-link failure used the shared eligibility filter without writes or decision lines\n'
