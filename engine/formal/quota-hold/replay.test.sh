#!/usr/bin/env bash
# Prints one RESULT line per replayed promise. FORMAL_AGENT_DIR points at the engine tree to replay (default: this checkout).
# Real functions run: codex_budget_reserve/adopt/release, provider_quota_write_until, note_provider_quota_exhausted,
# provider_quota_recovered, note_codex_provider_outage, quota_marker_blocks, record_premium_spend, dispatch_owner_session_exit
# and the spend block of dispatch_owner_session. Stubbed: the Codex binary is never run, codex_session_failure (env-fault
# bookkeeping unrelated to spend), owner-stop-request.sh (systemd stop) and the supervisor inbox.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
AGENT_DIR="${FORMAL_AGENT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
T="$test_env_root"
trap 'rm -rf -- "$T"' EXIT
export AGENT_HOME="$T/agent"; mkdir -p "$AGENT_HOME"
export CODEX_DAILY_TOKEN_BUDGET=8000000 CODEX_PRODUCTION_TOKEN_RESERVE=2000000 CODEX_BUDGET_RESERVATION_TOKENS=2200000
export CODEX_PRODUCTION_RESERVATION_TOKENS=1000000
source "$AGENT_DIR/lib.sh"
set +e  # the replayed functions return non-zero statuses on purpose
IDENT=codex:replay-model:high
DISPATCH_CODEX="$AGENT_DIR/dispatch-codex.sh"
result() { echo "RESULT $1: $2"; }
reset_hold() { rm -f "$CODEX_EXHAUSTED_MARKER_FILE" "$CODEX_EXHAUSTED_MARKER_FILE.alerted" "$CODEX_PROVIDER_PROBE_REQUIRED_FILE" "$CODEX_PROVIDER_FAILURE_EVENTS_FILE"; rm -rf "$CODEX_BUDGET_DIR"; }
supervisor_inbox_append() { :; }
reserve_status() { codex_budget_reserve "$@" >/dev/null 2>&1; echo $?; }

# Reserve(r) with the hold in force / expired (codex-budget.sh:186-199). Real epochs, no sleeps.
reset_hold
provider_quota_write_until codex "$(( $(date +%s) + 600 ))"
[[ "$(reserve_status work r-held 1 1 "" "$IDENT")" == 75 ]] && result reserve-under-hold HELD || result reserve-under-hold GRANTED
reset_hold
provider_quota_write_until codex "$(( $(date +%s) - 10 ))"
[[ "$(reserve_status work r-expired 1 1 "" "$IDENT")" == 0 ]] && result reserve-after-expiry GRANTED || result reserve-after-expiry HELD

# Refuse: note_provider_quota_exhausted writes a future marker and the alert file; Recovered clears both.
reset_hold
note_provider_quota_exhausted codex "" >/dev/null 2>&1
until="$(cat "$CODEX_EXHAUSTED_MARKER_FILE" 2>/dev/null)"
if [[ "$until" =~ ^[0-9]+$ && "$until" -gt "$(date +%s)" && -e "$CODEX_EXHAUSTED_MARKER_FILE.alerted" ]]; then result refuse-writes-hold FUTURE-MARKER-ALERTED; else result refuse-writes-hold MISSING; fi
provider_quota_recovered codex >/dev/null 2>&1
[[ ! -e "$CODEX_EXHAUSTED_MARKER_FILE" && ! -e "$CODEX_EXHAUSTED_MARKER_FILE.alerted" ]] && result recovered-clears-hold CLEARED || result recovered-clears-hold KEPT

# Start(r), hand dispatch (night/dispatch.sh:95 reserve, :338 adopt): lease taken before the refusal, adopted after it.
reset_hold
[[ "$(reserve_status work hand-1 1 1 "" "$IDENT")" == 0 ]] || { echo "replay setup failed: provisional reserve refused" >&2; exit 2; }
note_provider_quota_exhausted codex "" >/dev/null 2>&1
codex_budget_adopt hand-1 "$$" >/dev/null 2>&1 && result hand-adopt-under-hold ADOPTED || result hand-adopt-under-hold REFUSED
# Start(r), owner session (dispatch-codex.sh:318): the read that follows the adopt.
quota_marker_blocks codex owner_session >/dev/null 2>&1 && result owner-recheck-under-hold HELD || result owner-recheck-under-hold ALLOWED
codex_budget_release hand-1

# Start(r), owner session, probe-required file in force and marker expired: reserve refuses, the owner-session read does not.
reset_hold
date -u +%FT%TZ > "$CODEX_PROBE_MARKER"
echo $(( $(date +%s) + 600 )) > "$CODEX_PROVIDER_PROBE_REQUIRED_FILE"
[[ "$(reserve_status work lease-latch 1 1 "" "$IDENT")" == 75 ]] && result reserve-under-latch HELD || result reserve-under-latch GRANTED
quota_marker_blocks codex owner_session >/dev/null 2>&1 && result owner-recheck-under-latch HELD || result owner-recheck-under-latch ALLOWED
rm -f "$CODEX_PROBE_MARKER"

# CircuitOpen: three distinct issues open the circuit; the latch carries a finite due and the marker is in the future.
reset_hold
now="$(date +%s)"
for n in 701 702 703; do note_codex_provider_outage "$n" provider-outage replay "$IDENT" "$now" >/dev/null 2>&1; done
due="$(cat "$CODEX_PROVIDER_PROBE_REQUIRED_FILE" 2>/dev/null)"
if [[ "$due" =~ ^[0-9]+$ && "$due" -gt "$now" && "$(cat "$CODEX_EXHAUSTED_MARKER_FILE" 2>/dev/null)" -gt "$now" ]]; then result circuit-latch-due FINITE; else result circuit-latch-due "NONE($due)"; fi

# Step1/Step2/ExitTrap: the real spend block and exit handler of the owner session, with and without a TERM delivered
# while the spend row is being recorded (the step boundary between the row and OWNER_SESSION_BUDGET_RECORDED=1).
# dispatch-codex.sh runs its main program when sourced and the owner session needs the Codex binary, so the real function text is
# extracted (same idiom as ../dispatch-claim/replay.test.sh); a rename of an extracted function makes the replay fail, not pass.
fn() { sed -n "/^$1() {/,/^}/p" "$DISPATCH_CODEX"; }
spend_rows() { cat "$SPEND_DIR"/*.log 2>/dev/null | wc -l; }
run_spend() { # inject-term(0|1) -> number of spend rows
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
    trap '"'"'dispatch_owner_session_exit "$?"'"'"' EXIT
    trap '"'"'dispatch_owner_session_signal TERM 143'"'"' TERM
    final_log="$W/log"; exit_code=0
    [[ "$INJECT" != 1 ]] || spend_log_retention() { kill -TERM $$; }
    main_spend_block
  ' >/dev/null 2>&1
  spend_rows
}
result spend-without-signal "ROWS=$(run_spend 0)"
result spend-signal-in-record "ROWS=$(run_spend 1)"
