#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TMP="$test_env_root"
trap 'rm -rf -- "$test_env_root"' EXIT
export AGENT_HOME="$TMP/agent"
export CODEX_DAILY_TOKEN_BUDGET=8000000
export CODEX_PRODUCTION_TOKEN_RESERVE=2000000
export CODEX_BUDGET_RESERVATION_TOKENS=2200000
export CODEX_PRODUCTION_RESERVATION_TOKENS=1000000
source "$ROOT/engine/lib.sh"

pass=0
fail=0
assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    printf 'ok - %s\n' "$name"
    pass=$((pass + 1))
  else
    printf 'not ok - %s (expected [%s], got [%s])\n' "$name" "$expected" "$actual" >&2
    fail=$((fail + 1))
  fi
}
assert_true() {
  local name="$1"; shift
  if "$@"; then
    printf 'ok - %s\n' "$name"
    pass=$((pass + 1))
  else
    printf 'not ok - %s\n' "$name" >&2
    fail=$((fail + 1))
  fi
}
assert_reserve_status() {
  local name="$1" expected="$2" status=0
  shift 2
  codex_budget_reserve "$@" >/dev/null 2>&1 || status=$?
  assert_eq "$name" "$expected" "$status"
}

now="$(date +%s)"
output_file="$TMP/fake-codex.log"
printf '%s\n' 'finished' 'tokens used' '5,900,123' > "$output_file"
assert_eq 'fake Codex tokens used output parses with separators' 5900123 "$(codex_tokens_used "$output_file")"

assert_eq 'first concurrent work reservation accepted' 0 "$(codex_budget_reserve work test-a 2>/dev/null; echo $?)"
assert_eq 'second concurrent work reservation accepted' 0 "$(codex_budget_reserve work test-b 2>/dev/null; echo $?)"
assert_reserve_status 'third work reservation throttled at work ceiling' 75 work test-c
codex_budget_release test-a
codex_budget_release test-b
ZF_SHARED_QUOTA_STOP_FILE="$TMP/shared-stop"
export ZF_SHARED_QUOTA_STOP_FILE
printf 'STOP\n' > "$ZF_SHARED_QUOTA_STOP_FILE"
assert_reserve_status 'shared stop blocks native reservation' 75 work shared-held
assert_reserve_status 'shared stop blocks owner continuation reservation' 75 work shared-resume 1 0 '' codex:m:high owner_session
rm "$ZF_SHARED_QUOTA_STOP_FILE"
assert_reserve_status 'removing shared stop allows native reservation' 0 work shared-open
codex_budget_release shared-open
assert_eq 'hand dispatch reserves remaining work slice by default' 6000000 "$CODEX_HAND_DISPATCH_RESERVATION_TOKENS"
assert_eq 'first large hand dispatch reserve accepted' 0 "$(codex_budget_reserve work hand-a "$CODEX_HAND_DISPATCH_RESERVATION_TOKENS" 2>/dev/null; echo $?)"
assert_reserve_status 'second large hand dispatch is throttled while first is active' 75 work hand-b "$CODEX_HAND_DISPATCH_RESERVATION_TOKENS"
assert_eq 'production incident reserve remains available during hand dispatch' 0 "$(codex_budget_reserve production incident-a 1000000 2>/dev/null; echo $?)"
codex_budget_release hand-a
codex_budget_release incident-a

work_identity="$(model_policy identity work)"
marker="$(_quota_marker_file codex)"
printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$marker"
routing_file="$TMP/model-routing.json"
printf '%s\n' '{"quota_marker_scope":{"codex":{"owner_session":"allow"}}}' > "$routing_file"
CFG="$(jq -cn --arg file "$routing_file" '{models:{routing_file:$file}}')"
printf 'STOP\n' > "$ZF_SHARED_QUOTA_STOP_FILE"
assert_reserve_status 'shared stop overrides owner-session scope allow' 75 work shared-scoped 1 0 '' "$work_identity" owner_session
assert_true 'shared stop blocks owner-session start despite scope allow' codex_start_held owner_session
rm "$ZF_SHARED_QUOTA_STOP_FILE"
owner_scope_status=0
owner_scope_output="$(codex_budget_reserve work owner-scope-allowed 1 0 '' "$work_identity" owner_session 2>&1)" || owner_scope_status=$?
assert_eq 'owner-session reservation follows the quota scope allow' 0 "$owner_scope_status"
if [ "$owner_scope_status" -ne 0 ]; then printf '%s\n' "$owner_scope_output" >&2; fi
codex_budget_release owner-scope-allowed
unset CFG
rm -f "$marker"

record_premium_spend implement "$work_identity" 123 '' "$now" 5900123
assert_reserve_status 'work stays below hard limit but cannot reserve another dispatch' 75 work test-after-spend
production_identity="$(model_policy identity production)"
assert_eq 'production reserve remains available to production role' 0 "$(codex_budget_reserve production test-production 2>/dev/null; echo $?)"
codex_budget_release test-production

IFS=$'\t' read -r verdict used limit projected work_used production_used reserved reset_at \
  <<< "$(codex_budget_status "$now")"
assert_eq 'budget health turns SLOW at 70 percent' SLOW "$verdict"
assert_eq 'budget health reports actual tokens used' 5900123 "$used"
assert_eq 'budget health reports configured account budget' 8000000 "$limit"
assert_eq 'budget health reports production role usage' 0 "$production_used"

record_premium_spend production "$production_identity" node-auto-owner '' "$now" 2099877
IFS=$'\t' read -r verdict used limit projected work_used production_used reserved reset_at \
  <<< "$(codex_budget_status "$now")"
assert_eq 'budget health turns BROKEN at configured limit' BROKEN "$verdict"
assert_eq 'budget health total includes work and production roles' 8000000 "$used"

read -r reset_month reset_day reset_year < <(date -d "@$((now + 172800))" '+%b %-d %Y')
case "$reset_day" in
  1|21|31) reset_ordinal=st ;;
  2|22) reset_ordinal=nd ;;
  3|23) reset_ordinal=rd ;;
  *) reset_ordinal=th ;;
esac
usage_limit="ERROR: You’ve hit your usage limit. Try again at $reset_month ${reset_day}${reset_ordinal}, $reset_year 1:13 AM"
usage_limit_output="$TMP/fake-codex-usage-limit.log"
printf '%s\n' "$usage_limit" > "$usage_limit_output"
usage_limit="$(cat "$usage_limit_output")"
# Pipeline suites run with LC_ALL=C. Keep both CLI apostrophe spellings covered
# under that locale so UTF-8 matching cannot regress on the CI runner image.
export LC_ALL=C
assert_true 'fake Codex usage-limit output with curly apostrophe is a quota refusal' premium_call_is_quota_refused "$usage_limit" 1
ascii_usage_limit="ERROR: You've hit your usage limit. Try again at $reset_month ${reset_day}${reset_ordinal}, $reset_year 1:13 AM"
assert_true 'fake Codex usage-limit output with ASCII apostrophe is a quota refusal' premium_call_is_quota_refused "$ascii_usage_limit" 1
expected_reset="$(agent_epoch "$reset_month $reset_day, $reset_year 1:13 AM")"
assert_eq 'Codex usage-limit reset time parses from error text' "$expected_reset" "$(parse_quota_reset_epoch "$usage_limit")"
note_provider_quota_exhausted codex '' "$usage_limit" >/dev/null 2>&1
marker="$(_quota_marker_file codex)"
assert_eq 'usage-limit message holds Codex until stated reset' "$expected_reset" "$(cat "$marker")"
assert_reserve_status 'usage-limit hold blocks launches until reset time' 75 work test-usage-hold
fault_file="$ENV_FAULT_DIR/$(env_fault_key env:codex-usage-limit).log"
assert_true 'usage-limit message records reset in environment fault ledger' grep -q 'env:codex-usage-limit.*reset' "$fault_file"

default_hand_slots="$(env -u CODEX_DAILY_TOKEN_BUDGET -u CODEX_PRODUCTION_TOKEN_RESERVE -u CODEX_HAND_DISPATCH_RESERVATION_TOKENS \
  AGENT_HOME="$TMP/defaults-agent" bash -c 'source "$1/engine/lib.sh" >/dev/null 2>&1
    echo $(( (CODEX_DAILY_TOKEN_BUDGET - CODEX_PRODUCTION_TOKEN_RESERVE) / CODEX_HAND_DISPATCH_RESERVATION_TOKENS ))' _ "$ROOT")"
assert_true 'default budget admits at least ten concurrent hand reservations' test "${default_hand_slots:-0}" -ge 10

hold_probe() {
  AGENT_HOME="$TMP/$1" bash -c 'source "$1/engine/lib.sh" >/dev/null 2>&1; set +e; mkdir -p "$AGENT_HOME"
    '"$2"'' _ "$ROOT" 2>&1 | tr '\n' ' '
}
hand_out="$(hold_probe hand-hold 'codex_budget_reserve work hand-1 1 1 "" codex:m:high >/dev/null 2>&1; echo "reserve=$?"
  note_provider_quota_exhausted codex "" >/dev/null 2>&1
  codex_budget_adopt hand-1 $$ >/dev/null 2>&1; echo "adopt=$?"
  codex_start_held >/dev/null 2>&1; echo "held=$?"')"
assert_eq 'hand dispatch child re-reads the quota hold after adopting its lease' 'reserve=0 adopt=0 held=0 ' "$hand_out"
hand_adopt_line="$(grep -n 'codex_budget_adopt "$budget_id"' "$ROOT/engine/night/dispatch.sh" | head -n 1 | cut -d: -f1)"
hand_hold_line="$(grep -n 'codex_start_held' "$ROOT/engine/night/dispatch.sh" | head -n 1 | cut -d: -f1 || true)"
hand_exec_line="$(grep -n 'codex exec' "$ROOT/engine/night/dispatch.sh" | head -n 1 | cut -d: -f1)"
assert_true 'hand dispatch child reads the hold between adopt and codex exec' test "${hand_adopt_line:-0}" -gt 0 -a "${hand_hold_line:-0}" -gt "${hand_adopt_line:-0}" -a "${hand_exec_line:-0}" -gt "${hand_hold_line:-0}"

latch_out="$(hold_probe latch-hold 'date -u +%FT%TZ > "$CODEX_PROBE_MARKER"
  echo $(( $(date +%s) + 600 )) > "$CODEX_PROVIDER_PROBE_REQUIRED_FILE"
  codex_budget_reserve work lease-1 1 1 "" codex:m:high >/dev/null 2>&1; echo "reserve=$?"
  codex_start_held owner_session >/dev/null 2>&1; echo "held=$?"')"
assert_eq 'owner session start read is held while the probe-required file exists' 'reserve=75 held=0 ' "$latch_out"
assert_true 'owner session reads the hold through codex_start_held' grep -qF 'codex_start_held owner_session' "$ROOT/engine/dispatch-codex.sh"

spend_w="$TMP/spend-window"
mkdir -p "$spend_w/bin"
printf '#!/bin/sh\nexit 0\n' > "$spend_w/bin/owner-stop-request.sh"; chmod +x "$spend_w/bin/owner-stop-request.sh"
printf '%s\n' item 'tokens used' '4,321' > "$spend_w/log"
printf '{"log_file":"%s","status":"exited"}\n' "$spend_w/log" > "$spend_w/manifest.json"
{ echo 'codex_session_failure() { :; }'
  echo 'harness_exit() { dispatch_owner_session_exit "$?"; }'
  echo 'harness_term() { dispatch_owner_session_signal TERM 143; }'
  awk '/^dispatch_owner_session_(exit|signal)\(\) \{/ {p=1} p {print} p && /^}/ {p=0}' "$ROOT/engine/dispatch-codex.sh"
  echo 'main_spend_block() {'
  awk '/^  tokens="\$\(codex_tokens_used "\$final_log"/ {p=1} p {print} p && /^  fi$/ {exit}' "$ROOT/engine/dispatch-codex.sh"
  echo '}'
} > "$spend_w/real.sh"
spend_rows() {
  rm -rf "$spend_w/agent"; mkdir -p "$spend_w/agent"
  INJECT="$1" W="$spend_w" AGENT_HOME="$spend_w/agent" bash -c '
    set +e; source "$2/engine/lib.sh"; source "$W/real.sh"; SCRIPT_DIR="$W/bin"
    OWNER_SESSION_MANIFEST_FILE="$W/manifest.json"; OWNER_SESSION_PENDING_LOG=""; OWNER_SESSION_SIGNAL=""
    OWNER_SESSION_BUDGET_ROLE=work; OWNER_SESSION_BUDGET_MODEL=m; OWNER_SESSION_BUDGET_EFFORT=high; OWNER_SESSION_BUDGET_SOURCE=repro
    OWNER_SESSION_BUDGET_STARTED_AT="$(date +%s)"; OWNER_SESSION_BUDGET_RECORDED=0; OWNER_SESSION_FAILURE_RECORDED=0; OWNER_SESSION_BUDGET_ID=""
    trap harness_exit EXIT; trap harness_term TERM
    final_log="$W/log"; exit_code=0
    [ "$INJECT" != 1 ] || spend_log_retention() { kill -TERM $$; }
    main_spend_block' _ "$spend_w" "$ROOT" >/dev/null 2>&1 || true
  cat "$spend_w"/agent/spend/*.log 2>/dev/null | wc -l
}
assert_eq 'owner session spend row is recorded once without a signal' 1 "$(spend_rows 0)"
assert_eq 'a TERM during the owner session spend record does not append a second row' 1 "$(spend_rows 1)"

printf 'RESULTS: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
