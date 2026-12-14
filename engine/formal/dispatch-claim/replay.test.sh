#!/usr/bin/env bash
# Prints one RESULT line per guard. FORMAL_AGENT_DIR points at the engine tree to replay (default: this checkout).
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
set +e  # scheduler.sh and coord.sh run without errexit (coord_acquire reads with a non-zero status)
AGENT_DIR="${FORMAL_AGENT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
T="$(mktemp -d)"
cleanup() {
  local p
  for p in $(jq -r ".workers[].pid" "$T/workers.json" || :); do kill "$p" || :; done
  rm -rf "$T"
}
trap cleanup EXIT
export AGENT_HOME="$T/home"; mkdir -p "$AGENT_HOME" "$T/sup"
UNITS="$T/units.json"; WORKERS="$T/workers.json"; LOG="$T/log"; SUP="$T/sup"; ROOT="$T"; STAMP=replay; GH_PRS="$T/gh-prs.json"
export ZF_ENGINE_DIR="$AGENT_DIR" ZF_REPO_DIR="$(cd -- "$AGENT_DIR/.." && pwd -P)" ZF_REPO=fixture-owner/fixture-repo
unset REPO
SCHEDULER_LIB_REPO=''
SCHEDULER_LIB_REPO_DIR=''
SCHEDULER_LIB_CONTEXT_FOR=''
scheduler_lib_context() { SCHEDULER_LIB_REPO=fixture-owner/fixture-repo; SCHEDULER_LIB_REPO_DIR="$ZF_REPO_DIR"; }
NOW_EPOCH="$(date +%s)"
A="$T"; CFG='{"engine":{"worker_tasks_max":0}}'
SD="$AGENT_DIR/mac-autopilot/scheduler.d"
MODEL_POLICY_DEFAULT="$AGENT_DIR/model-policy.default.json"
FRESH_UNITS='{"units":[{"id":"issue-99","issue":99,"lane":"direct-main","stage":"implement-pending"}]}'
echo "$FRESH_UNITS" > "$UNITS"
echo '{"workers":[]}' > "$WORKERS"; echo '[]' > "$GH_PRS"
source "$AGENT_DIR/coord.sh"
source "$AGENT_DIR/lib.d/model-policy.sh"
fn() { sed -n "/^$2() {/,/^}/p" "$SD/$1"; }  # the real function text, nothing else from the file
source <(fn core.sh jqf); source <(fn units.sh unit_field)
source <(fn models.sh dispatch_model_allowed)
[[ ! -f "$SD/worker-scope.sh" ]] || source "$SD/worker-scope.sh"
source "$SD/harvest-workers.sh"; source <(fn dispatch.sh dispatch_target_repo_resolve); source <(fn dispatch.sh dispatch)
source <(fn dispatch.sh dispatch_issue_path_admission)
source <(fn dispatch.sh dispatch_start)
[[ ! -f "$SD/aged-pr-reservations.sh" ]] || source "$SD/aged-pr-reservations.sh"
gh() {
  if [[ "$1 ${2:-}" == 'issue view' ]]; then
    [[ " $* " == *' --repo fixture-owner/fixture-repo '* ]] || return 1
    jq -cn '{number:99,state:"OPEN",body:"## Paths\n- engine/mac-autopilot/scheduler.d/dispatch.sh",labels:[{name:"ready-for-agent"}]}'
  fi
}
# Stubs for what dispatch() needs around the claim: the worker command, the GitHub census, state writes, liveness.
build_codex_command() { CODEX_COMMAND=(sleep 300); CODEX_MODE=fresh; CODEX_PATH_REASON=replay; CODEX_SESSION_ID=""; CODEX_USAGE_START=0; }
tick_prs() { cat "$GH_PRS"; }
write_state() { local t; t="$(mktemp "$1.tmp.XXXXXX")"; cat > "$t"; mv "$t" "$1"; }
alive() { kill -0 "$1" 2>/dev/null; }
stuck_worker_stop() { kill "$1" 2>/dev/null; }
WORKER_STDOUT_REPORT=0; LIVE_WORKER_CACHE_UNTIL=0; declare -A LIVE_WORKER_CACHE_TYPES

launches() { jq '.workers|length' "$WORKERS"; }
try() { # refill? -> HELD / LAUNCHED
  local before; before="$(launches)"
  TICK_DISPATCH_LOCAL_REFILL="$1" dispatch implement m e issue-99 w.log w.md prompt >/dev/null 2>&1 || :
  (( $(launches) > before )) && echo LAUNCHED || echo HELD
}
result() { echo "RESULT $1: $2"; }

if declare -F aged_pr_reserved >/dev/null 2>&1; then
  mkdir -p "$A/.aged-pr-reservations"
  printf '%s\n' '{"pr":501,"issue":99,"replacement":null}' > "$A/.aged-pr-reservations/pr-501.json"
  [[ "$(try true)" == HELD ]] || { echo "replay setup failed: reserved dispatch launched"; exit 2; }
  command unlink "$A/.aged-pr-reservations/pr-501.json"
fi
# Trace steps (refill-gap.cfg): refill launches w1, w1 opens a PR and dies without a report, the claim is released, a tick dispatches again.
first="$(try true)"; result refill-first-launch "$first"                                                      # Snap/Check/Claim/Launch(refill)
[[ "$first" == LAUNCHED ]] || { echo "replay setup failed: first dispatch held"; exit 2; }
grep -Fq 'hist write-start' "$SD/self-check.sh" || { echo "dispatch_if_room no longer writes write-start; the refill hold reads it" >&2; exit 1; }
jq '.units[0].history += [{"stage":"write-start","work_type":"implement"}]' "$UNITS" | write_state "$UNITS"
result live-worker-guard "$(try false)"                                                                       # second tick while w1 lives
w1="$(jq -r '.workers[0]' "$WORKERS")"
pid1="$(jq -r .pid <<<"$w1")"; kill "$pid1"                                                                                                  # Crash(w1) ...
wait "$pid1" 2>/dev/null || :
echo '[{"number":501,"title":"fix #99","body":"","headRefName":"agent/issue-99"}]' > "$GH_PRS"               # ... after OpenPR(w1)
jq '.workers[0].harvested=true' "$WORKERS" | write_state "$WORKERS"
coord_release "$(jq -r .claim_key <<<"$w1")" "$(jq -r .claim_owner <<<"$w1")"                                 # harvest releases the claim
result slow-pr-guard "$(try false)"                                                                           # slow tick, PR open
result refill-pr-guard "$(try true)"                                                                          # refill tick, PR open
# Claim guard alone: nothing live, no PR, no earlier launch, but another owner holds the ticket's claim.
echo "$FRESH_UNITS" > "$UNITS"
echo '[]' > "$GH_PRS"; echo '{"workers":[]}' > "$WORKERS"
coord_acquire issue-99 other-owner scheduler-worker 99 other implement
result claim-guard "$(try true)"
# Pretty-printed workers.json (jq default output): the live-worker loop must read one compact worker per line.
sleep 60 & live_pid=$!
jq -n --argjson pid "$live_pid" '{workers:[{unit:"issue-98",issue:98,type:"implement",pid:$pid}]}' > "$WORKERS"
: > "$LOG"
live98="$(coord_scheduler_live_worker issue-98 "" && echo LIVE || echo IDLE)"
result coord-live-worker-pretty "$live98"
[[ "$live98" == LIVE ]] || { echo "coord_scheduler_live_worker missed a live worker in pretty-printed workers.json" >&2; exit 1; }
! grep -Fq 'jqf error' "$LOG" || { echo "coord_scheduler_live_worker logged a jqf error" >&2; exit 1; }
