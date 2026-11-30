#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "$0")" && pwd -P)/test-env.sh"
trap 'rm -rf "$test_env_root"' EXIT

repo_root="$MAC_AUTOPILOT_ENV_ROOT"
HERE="$repo_root/engine/mac-autopilot"
ROOT="$test_env_root/product"
SUP="$test_env_root/sup"
mkdir -p "$ROOT" "$SUP"
source "$HERE/scheduler.d/self-check.sh"

jqf() { command jq "$@"; }
fail() { printf 'self-check-conflict-route.test.sh: %s\n' "$*" >&2; exit 1; }
UNITS="$test_env_root/units.json"
STAMP=20261130T000000Z
SHA_RE='^[0-9a-f]{40}$'
say() { :; }
js() { command jq -Rn --arg v "$1" '$v'; }
unit_field() { jqf -r --arg id "$1" "([.units[] | select(.id==\$id) | ($2 // empty)][0] // empty)" "$UNITS"; }
set_unit() {
  jqf --arg id "$1" "(.units[] |= (if .id==\$id then ($2) else . end))" "$UNITS" > "$UNITS.tmp"
  mv "$UNITS.tmp" "$UNITS"
}
hist() {
  local entry
  entry="$(jqf -scR --arg stage "$1" --arg at "$STAMP" '{stage:$stage,result:.[0:-1],at:$at}' <<<"${2:-}")"
  printf '.history += [%s]' "$entry"
}
scheduler_lock_yield_between_units() { SCHEDULER_LOCK_YIELDED=false; }
self_check_report_fingerprint() { printf 'rh\n'; }
tick_pr_base() { printf 'basesha\n'; }
self_check_main_fresh() { return 1; }
self_check_run() { return 0; }

sha=1111111111111111111111111111111111111111
ROUTE_LOG="$test_env_root/route.log"
merge_conflict_to_repair() { printf '%s|%s|%s|%s\n' "$1" "$2" "$3" "$5" >> "$ROUTE_LOG"; }

# A conflict result must hand the unit to the merge-rebase route, not just record the status.
out="$test_env_root/self-check-u1.log"
: > "$out"
printf 'conflict\n' > "$out.result"
: > "$ROUTE_LOG"
printf '{"units":[{"id":"u1","lane":"pr","pr":202,"stage":"review","self_check_pid":999999,"self_check_output":"%s","self_check_sha":"%s","self_check_start":"","history":[]}]}\n' "$out" "$sha" > "$UNITS"
self_check_harvest
grep -Fq "u1|202|self-check: conflicts with main|$sha" "$ROUTE_LOG" \
  || fail "conflict result was not handed to merge_conflict_to_repair"
[[ "$(unit_field u1 .self_check_status)" == conflict ]] || fail "conflict status not recorded"
[[ -z "$(unit_field u1 .self_check_pid)" ]] || fail "conflict left self_check_pid set"

# The same head with a conflict result must not start another self-check.
dir="$test_env_root/repo"
git init -q -b main "$dir"
git -C "$dir" -c user.name=fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m base
git -C "$dir" update-ref refs/remotes/origin/main HEAD
head_sha="$(git -C "$dir" rev-parse HEAD)"
printf '{"units":[{"id":"u2","lane":"pr","pr":203,"stage":"review","self_check_sha":"%s","self_check_status":"conflict","self_check_lane":"pr","self_check_base":"basesha","self_check_report_hash":"rh","history":[]}]}\n' "$head_sha" > "$UNITS"
u2="$(jqf -c '.units[0]' "$UNITS")"
rc=0
self_check_before_review u2 "$head_sha" "$dir" "$u2" || rc=$?
[[ "$rc" != 0 ]] || fail "same-head conflict let review proceed"
[[ -z "$(unit_field u2 .self_check_pid)" ]] || fail "same-head conflict restarted self-check"
printf 'self-check-conflict-route.test.sh: ok\n'
