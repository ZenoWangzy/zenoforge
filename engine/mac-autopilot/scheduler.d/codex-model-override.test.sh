#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
unset CODEX_MODEL

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$test_env_root/codex-model-override"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export WORKER_SCRATCH_ROOT="$fixture/scratch"
jq '.models.implement=["gpt-6-luna","max","default"] | .models.review=["gpt-6-luna","max"] | .models.triage=["gpt-6-luna","max"]' \
  "$script_dir/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
jq '.forbidden |= map(select(. != "terra")) | del(.allow_roles.terra)' "$MODEL_POLICY_DEFAULT" > "$fixture/allowed-model-policy.json"
MODEL_POLICY_DEFAULT="$fixture/allowed-model-policy.json"
MODEL_POLICY_DEFAULT_JSON=""

fail() { printf 'codex-model-override.test.sh: %s\n' "$*" >&2; exit 1; }
room_for() { return 0; }
refill_stopped() { return 1; }
dispatch_claim_prepare() { SCHEDULER_DISPATCH_UNIT_JSON="$2"; SCHEDULER_DISPATCH_START_SILENT_CHECKED=true; }
dispatch_claim_release() { :; }
dispatch_claim_clear() { :; }
size_admission_write_start() { return 0; }
footprint_recurrence_brief() { :; }
incident_worker_prompt() { printf '%s' "$3"; }
pr_body_refresh() { :; }
dispatch_why_clear() { :; }
set_unit() {
  jq --arg id "$1" "(.units[] | select(.id==\$id)) |= ($2)" "$UNITS" > "$fixture/units.tmp"
  mv "$fixture/units.tmp" "$UNITS"
}
worker_write_guard_env() { :; }
coord_scheduler_live_worker() { return 1; }
coord_unit_key() { printf 'unit-%s\n' "$1"; }
coord_new_owner() { printf 'fixture-owner\n'; }
coord_acquire() { return 0; }
coord_assert_owned() { return 0; }
coord_renew() { return 0; }
worker_pidfile() { printf '%s/pid\n' "$fixture"; }
worker_scope_launch() { WORKER_SCOPE_PID=$$; WORKER_SCOPE_PID_START=1; WORKER_SCOPE_MODE=process; }
build_codex_command() {
  built_model="$2"; built_provider="$8"; built_effort="$3"; built_tier="${11:-}"
  CODEX_SERVICE_TIER="$built_tier"
  CODEX_MODE=fresh; CODEX_PATH_REASON=fixture; CODEX_SESSION_ID=''; CODEX_USAGE_START=null
  WORKER_STDOUT_REPORT=0; CODEX_COMMAND=(fixture); CODEX_FRESH_COMMAND=(fixture)
  if [[ -n "${SIMULATE_PRIOR_MODEL:-}" ]]; then
    built_model="$SIMULATE_PRIOR_MODEL"; CODEX_MODE=resume; CODEX_PATH_REASON=resume-prior-model; CODEX_RESUME_MODEL="$SIMULATE_PRIOR_MODEL"
  fi
}
SCHED_LOCK_HELD=true
TICK_ACTIVE_FOOTPRINTS_VALID=false

check_dispatch() {
  local role="$1" configured="$2" provider="$3" expected="$4" source="$5" hard="${6:-false}" labels="${7:-[]}" unit
  unit="$(jq -cn --arg role "$role" --argjson labels "$labels" '{id:"fixture",stage:($role + "-pending"),pr:123,history:[],footprint:[],labels:$labels}')"
  printf '{"units":[%s]}\n' "$unit" > "$UNITS"
  printf '%s\n' '{"workers":[]}' > "$WORKERS"
  : > "$LOG"
  dispatch_if_room fixture "$role" "$role" worker.log report.md "$configured" max prompt '' '' '' '' "$unit" false "$provider" "$hard" configured "$provider" \
    || fail "$role dispatch failed"
  [[ "$built_model" == "$expected" && "$built_provider" == "$provider" && "$built_effort" == max ]] \
    || fail "$role command selected $built_provider/$built_model/$built_effort, expected $provider/$expected/max"
  jq -e --arg model "$expected" --arg provider "$provider" '.workers | length == 1 and .[0].model == $model and .[0].provider == $provider' "$WORKERS" >/dev/null \
    || fail "$role worker ledger did not record $provider/$expected"
  if [[ -n "$built_tier" ]]; then
    jq -e --arg tier "$built_tier" '.workers[0].service_tier == $tier' "$WORKERS" >/dev/null || fail "$role worker ledger lost its service tier"
  fi
  if [[ "$role" == implement || "$role" == repair ]]; then
    jq -e --arg model "$expected" '.units[0].implement_model == $model and (.units[0].implement_identity | contains(":" + $model + ":"))' "$UNITS" >/dev/null \
      || fail "$role unit ledger did not record $expected"
  fi
  grep -Fq "type=$role unit=fixture model=$expected model_source=$source" "$LOG" \
    || fail "$role dispatch did not log its model source"
}

export ZF_SHARED_QUOTA_STOP_FILE="$fixture/shared-stop"
printf 'STOP\n' > "$ZF_SHARED_QUOTA_STOP_FILE"
for mode in fresh resume; do
  unit='{"id":"fixture","stage":"repair-pending","pr":123,"history":[],"footprint":[],"labels":[]}'
  printf '{"units":[%s]}\n' "$unit" > "$UNITS"
  printf '%s\n' '{"workers":[]}' > "$WORKERS"
  prior=''; [[ "$mode" != resume ]] || prior=gpt-6-luna
  if SIMULATE_PRIOR_MODEL="$prior" dispatch_if_room fixture repair repair worker.log report.md gpt-6-luna max prompt '' '' '' '' "$unit" false codex false configured codex; then
    fail "shared quota stop allowed $mode dispatch"
  fi
  jq -e '.workers | length == 0' "$WORKERS" >/dev/null || fail "shared quota stop launched $mode worker"
done
rm "$ZF_SHARED_QUOTA_STOP_FILE"
export CODEX_MODEL=gpt-6.1-terra
for role in implement review triage repair; do
  configured_role="$role"; [[ "$role" != repair ]] || configured_role=implement
  configured="$(jq -r --arg role "$configured_role" '.models[$role][0]' <<<"$CFG")"
  check_dispatch "$role" "$configured" codex gpt-6.1-terra CODEX_MODEL
done
SIMULATE_PRIOR_MODEL=gpt-6-luna check_dispatch repair gpt-6-luna codex gpt-6-luna recorded-session
unit='{"id":"fixture","stage":"repair-pending","pr":123,"history":[],"footprint":[],"labels":[]}'
printf '{"units":[%s]}\n' "$unit" > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
if SIMULATE_PRIOR_MODEL=gpt-5 dispatch_if_room fixture repair repair worker.log report.md gpt-6-luna max prompt '' '' '' '' "$unit" false codex false configured codex; then
  fail 'a forbidden recorded-session model reached dispatch'
fi
jq -e '.workers | length == 0' "$WORKERS" >/dev/null || fail 'a forbidden recorded-session model started a worker'
CFG="$(jq '.models.review=["gpt-6.1-terra","max","fast"]' <<<"$CFG")"
check_dispatch implement gpt-6-luna codex gpt-6.1-terra CODEX_MODEL
[[ "$built_tier" == default ]] || fail "the override inherited another role's tier: $built_tier"
CFG="$(jq '.models.review=["GLM-5.3","max"]' <<<"$CFG")"
unit="$(jq -cn '{id:"fixture",stage:"review-pending",pr:123,history:[],footprint:[],labels:[]}')"
printf '{"units":[%s]}\n' "$unit" > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
if dispatch_if_room fixture review review worker.log report.md GLM-5.3 max prompt '' '' '' '' "$unit" false zcode false configured zcode; then
  fail 'a GLM review outside production was dispatched'
fi
jq -e '.workers | length == 0' "$WORKERS" >/dev/null || fail 'a GLM review outside production started a worker'
mkdir -p "$WORKER_SCRATCH_ROOT/luna"
printf 'gpt-6.1-terra\t%s\n' "$(( $(date +%s) + 3600 ))" > "$WORKER_SCRATCH_ROOT/luna/model-not-found.cache"
check_dispatch repair gpt-6-luna codex gpt-6-luna model-not-found-cache true
check_dispatch implement gpt-6-luna codex gpt-6-luna model-not-found-cache false '["hotfix"]'
printf 'gpt-6.1-terra\t0\n' > "$WORKER_SCRATCH_ROOT/luna/model-not-found.cache"
unset CODEX_MODEL
check_dispatch implement gpt-6-luna codex gpt-6-luna configured
CODEX_MODEL='' check_dispatch review gpt-6-luna codex gpt-6-luna configured

(
  export CODEX_MODEL=gpt-6.1-terra
  printf 'fixture failure\n' > "$fixture/self-check.out"
  unit="$(jq -cn --arg dir "$fixture/repo" --arg out "$fixture/self-check.out" \
    '{id:"fixture",stage:"repair-pending",pr:123,branch:"fixture",lane:"pr",history:[],self_check_workdir:$dir,self_check_output:$out,implement_provider:"codex",implement_model:"gpt-6.1-terra",implement_effort:"max"}')"
  printf '{"units":[%s]}\n' "$unit" > "$UNITS"
  pick() { PICK_MODEL=gpt-6-luna; PICK_EFFORT=max; PICK_PROVIDER=codex; PICK_HARD=false; PICK_REASON=configured; PICK_ROUTE_PROVIDER=codex; }
  git() { return 0; }
  matt_method_rule() { :; }
  set_unit() { printf '%s\n' "$2" >> "$fixture/self-fix-updates"; }
  tick_pr_head() { printf '%040d\n' 123; }
  pr_branch_writer_gate() { return 0; }
  dispatch_if_room() { [[ "$6" == gpt-6-luna ]] || fail "self-fix lost its selected model: $6"; }
  : > "$fixture/self-fix-updates"
  self_fix_dispatch "$unit" || fail 'self-fix dispatch failed'
  grep -Fxq '.self_fix_active=true' "$fixture/self-fix-updates" || fail 'self-fix did not recognize its existing overridden session'
  unit="$(jq '.implement_model="gpt-6-luna"' <<<"$unit")"
  printf '{"units":[%s]}\n' "$unit" > "$UNITS"
  : > "$fixture/self-fix-updates"
  self_fix_dispatch "$unit" || fail 'self-fix with a changed model did not dispatch'
  grep -Fxq '.self_fix_active=false' "$fixture/self-fix-updates" || fail 'self-fix reused a session with a different model'
)

printf '%s\n' 'codex-model-override.test.sh: PASS'
