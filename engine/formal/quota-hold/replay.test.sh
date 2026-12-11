#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
AGENT_DIR="${FORMAL_AGENT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
T="$test_env_root"
trap 'rm -rf -- "$test_env_root"' EXIT
export AGENT_HOME="$T/agent"; mkdir -p "$AGENT_HOME"
export CODEX_DAILY_TOKEN_BUDGET=8000000 CODEX_PRODUCTION_TOKEN_RESERVE=2000000 CODEX_BUDGET_RESERVATION_TOKENS=2200000
export CODEX_PRODUCTION_RESERVATION_TOKENS=1000000
source "$AGENT_DIR/lib.sh"
set +e
IDENT=codex:replay-model:high
DISPATCH_CODEX="$AGENT_DIR/dispatch-codex.sh"
result() { echo "RESULT $1: $2"; }
reset_hold() { rm -f "$CODEX_EXHAUSTED_MARKER_FILE" "$CODEX_EXHAUSTED_MARKER_FILE.alerted" "$CODEX_PROVIDER_PROBE_REQUIRED_FILE" "$CODEX_PROVIDER_FAILURE_EVENTS_FILE"; rm -rf "$CODEX_BUDGET_DIR"; }
supervisor_inbox_append() { :; }
reserve_status() { codex_budget_reserve "$@" >/dev/null 2>&1; echo $?; }

reset_hold
provider_quota_write_until codex "$(( $(date +%s) + 600 ))"
[[ "$(reserve_status work r-held 1 1 "" "$IDENT")" == 75 ]] && result reserve-under-hold HELD || result reserve-under-hold GRANTED
reset_hold
provider_quota_write_until codex "$(( $(date +%s) - 10 ))"
[[ "$(reserve_status work r-expired 1 1 "" "$IDENT")" == 0 ]] && result reserve-after-expiry GRANTED || result reserve-after-expiry HELD

reset_hold
note_provider_quota_exhausted codex "" >/dev/null 2>&1
until="$(cat "$CODEX_EXHAUSTED_MARKER_FILE" 2>/dev/null)"
if [[ "$until" =~ ^[0-9]+$ && "$until" -gt "$(date +%s)" && -e "$CODEX_EXHAUSTED_MARKER_FILE.alerted" ]]; then result refuse-writes-hold FUTURE-MARKER-ALERTED; else result refuse-writes-hold MISSING; fi
provider_quota_recovered codex >/dev/null 2>&1
[[ ! -e "$CODEX_EXHAUSTED_MARKER_FILE" && ! -e "$CODEX_EXHAUSTED_MARKER_FILE.alerted" ]] && result recovered-clears-hold CLEARED || result recovered-clears-hold KEPT

reset_hold
[[ "$(reserve_status work hand-1 1 1 "" "$IDENT")" == 0 ]] || { echo "replay setup failed: provisional reserve refused" >&2; exit 2; }
note_provider_quota_exhausted codex "" >/dev/null 2>&1
codex_budget_adopt hand-1 "$$" >/dev/null 2>&1 && ! codex_start_held >/dev/null 2>&1 && result hand-adopt-under-hold ADOPTED || result hand-adopt-under-hold REFUSED
codex_start_held owner_session >/dev/null 2>&1 && result owner-recheck-under-hold HELD || result owner-recheck-under-hold ALLOWED
codex_budget_release hand-1

reset_hold
date -u +%FT%TZ > "$CODEX_PROBE_MARKER"
echo $(( $(date +%s) + 600 )) > "$CODEX_PROVIDER_PROBE_REQUIRED_FILE"
[[ "$(reserve_status work lease-latch 1 1 "" "$IDENT")" == 75 ]] && result reserve-under-latch HELD || result reserve-under-latch GRANTED
codex_start_held owner_session >/dev/null 2>&1 && result owner-recheck-under-latch HELD || result owner-recheck-under-latch ALLOWED
rm -f "$CODEX_PROBE_MARKER"

reset_hold
now="$(date +%s)"
for n in 701 702 703; do note_codex_provider_outage "$n" provider-outage replay "$IDENT" "$now" >/dev/null 2>&1; done
due="$(cat "$CODEX_PROVIDER_PROBE_REQUIRED_FILE" 2>/dev/null)"
if [[ "$due" =~ ^[0-9]+$ && "$due" -gt "$now" && "$(cat "$CODEX_EXHAUSTED_MARKER_FILE" 2>/dev/null)" -gt "$now" ]]; then result circuit-latch-due FINITE; else result circuit-latch-due "NONE($due)"; fi

fn() { sed -n "/^$1() {/,/^}/p" "$DISPATCH_CODEX"; }
spend_rows() { cat "$SPEND_DIR"/*.log 2>/dev/null | wc -l; }
run_spend() {
  local inject="$1" w="$T/spend-$1"; mkdir -p "$w/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$w/bin/owner-stop-request.sh"; chmod +x "$w/bin/owner-stop-request.sh"
  printf '%s\n' 'item' 'tokens used' '4,321' > "$w/log"; printf '{"log_file":"%s","status":"exited"}\n' "$w/log" > "$w/manifest.json"
  {
    echo 'codex_session_failure() { :; }'
    fn dispatch_owner_session_exit; fn dispatch_owner_session_signal
    echo 'main_spend_block() {'; awk '/^  tokens="\$\(codex_tokens_used "\$final_log"/ {p=1} p {print} p && /^  fi$/ {exit}' "$DISPATCH_CODEX"; echo '}'
  } > "$w/real.sh"
  rm -rf "$SPEND_DIR"; mkdir -p "$SPEND_DIR"
  AGENT_DIR="$AGENT_DIR" W="$w" INJECT="$inject" bash -c '
    set +e; source "$AGENT_DIR/lib.sh"; source "$W/real.sh"; SCRIPT_DIR="$W/bin"
    OWNER_SESSION_MANIFEST_FILE="$W/manifest.json"; OWNER_SESSION_PENDING_LOG=""; OWNER_SESSION_SIGNAL=""
    OWNER_SESSION_BUDGET_ROLE=work; OWNER_SESSION_BUDGET_MODEL=m; OWNER_SESSION_BUDGET_EFFORT=high; OWNER_SESSION_BUDGET_SOURCE=replay
    OWNER_SESSION_BUDGET_STARTED_AT="$(date +%s)"; OWNER_SESSION_BUDGET_RECORDED=0; OWNER_SESSION_FAILURE_RECORDED=0; OWNER_SESSION_BUDGET_ID=""
    on_exit() { dispatch_owner_session_exit "$?"; }; on_term() { dispatch_owner_session_signal TERM 143; }
    trap on_exit EXIT; trap on_term TERM
    final_log="$W/log"; exit_code=0
    [[ "$INJECT" != 1 ]] || spend_log_retention() { kill -TERM $$; }
    main_spend_block
  ' >/dev/null 2>&1
  spend_rows
}
result spend-without-signal "ROWS=$(run_spend 0)"
result spend-signal-in-record "ROWS=$(run_spend 1)"
