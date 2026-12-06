#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/lib.sh"

issue=2930001
patch_file="$(mktemp)"
superseded_conditions=()

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

merge_state() {
  local state="$1" brief="$2" risk="$3" level="$4" conditions="$5"
  jq -n \
    --arg state "$state" \
    --arg brief "$brief" \
    --arg risk "$risk" \
    --arg level "$level" \
    --arg conditions "$conditions" \
    '{state:$state,brief_md:$brief,risk_class:$risk,level:$level,merge_conditions_md:$conditions}' \
    > "$patch_file"
  state_merge "$issue" '. + $state_merge_patch[0]' '' "$patch_file"
}

assert_single_banner() {
  local brief="$1" banner_count
  banner_count="$(printf '%s\n' "$brief" | grep -Fc -e '**这张票按「加强看护」' -e '**顾问已改判' || true)"
  [[ "$banner_count" -eq 1 ]] || fail "state merge left $banner_count current or superseded banners"
}

assert_current_banner() {
  local expected_risk="$1" expected_level="$2" expected_conditions="$3"
  local state_json brief stale
  state_json="$(state_read "$issue")"
  brief="$(jq -r '.brief_md' <<< "$state_json")"
  assert_single_banner "$brief"
  jq -e --arg risk "$expected_risk" --arg level "$expected_level" \
    '.state == "ready-for-agent" and .risk_class == $risk and .level == $level' \
    <<< "$state_json" >/dev/null || fail "state merge did not persist the current advisor classification"
  [[ "$brief" == *"risk_class=$expected_risk, level=$expected_level, state=ready-for-agent"* ]] \
    || fail "brief does not carry the current advisor banner"
  [[ "$brief" == *"$expected_conditions"* ]] || fail "brief does not carry the current advisor conditions"
  for stale in "${superseded_conditions[@]}"; do
    [[ "$brief" != *"$stale"* ]] || fail "brief retained superseded advisor conditions: $stale"
  done
}

seed_brief="$(guarded_brief 'Original triage narrative.' P0 L1 seed-condition)"
merge_state ready-for-agent "$seed_brief" P0 L1 seed-condition
seed_state="$(state_read "$issue")"
seed_stored_brief="$(jq -r '.brief_md' <<< "$seed_state")"
assert_single_banner "$seed_stored_brief"
[[ "$seed_stored_brief" == *seed-condition* ]] || fail "seed banner condition was not persisted"

superseded_conditions=(seed-condition)
for classification in 'P1 L2 flip-one' 'P2 L3 flip-two' 'P3 L1 flip-three' 'P1 L4 flip-four'; do
  read -r risk level conditions <<< "$classification"
  state_merge "$issue" '.state = "needs-advisor"'
  pending_state="$(state_read "$issue")"
  old_brief="$(jq -r '.brief_md' <<< "$pending_state")"
  assert_single_banner "$old_brief"
  new_brief="$(advisor_superseded_brief "$old_brief" "$risk" "$level" "$conditions")"
  merge_state ready-for-agent "$new_brief" "$risk" "$level" "$conditions"
  assert_current_banner "$risk" "$level" "$conditions"
  superseded_conditions+=("$conditions")
done

printf 'advisor-banner-state-merge.test.sh: repeated advisor label recuts keep one current banner\n'
