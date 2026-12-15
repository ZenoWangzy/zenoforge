#!/usr/bin/env bash
# config.sh resolves the engine and target directories; every default must equal the derivation it replaced
# (lib.sh: REPO_DIR from its own location; the AGENT_HOME chain).
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
trap 'rm -rf -- "$test_env_root"' EXIT
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
check() { [[ "$2" == "$3" ]] || fail "$1: got '$2', want '$3'"; printf 'ok - %s\n' "$1"; }

factory_identity_root="$test_env_root/factory-identity"
factory_identity_home="$factory_identity_root/host"
factory_alpha_state="$factory_identity_root/alpha-state"
factory_beta_state="$factory_identity_root/beta-state"
mkdir -p "$factory_identity_home" "$factory_alpha_state" "$factory_beta_state"
factory_identity_file="$factory_identity_home/factories.json"
jq -n --arg alpha_state "$factory_alpha_state" --arg beta_state "$factory_beta_state" \
  '{schema_version:1,factories:[
    {name:"alpha",target_repository:"owner/alpha-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"candidate",state_root:$alpha_state,control_record:($alpha_state+"/PAUSE")},
    {name:"beta",target_repository:"owner/beta-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"stable",state_root:$beta_state,control_record:($beta_state+"/PAUSE")}
  ]}' > "$factory_identity_file"
factory_alpha="$(env -u ZF_REPO -u ZF_GH_REPO AGENT_HOME="$factory_identity_home" ZF_FACTORY_CONFIG_FILE="$factory_identity_file" ZF_FACTORY_NAME=alpha ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve; printf "%s|%s|%s|%s|%s|%s|%s|%s|%s" "$ZF_FACTORY_NAME" "$ZF_FACTORY_TARGET_REPOSITORY" "$ZF_FACTORY_ISSUE_TRACKER" "$ZF_FACTORY_ISSUE_REPOSITORY" "$ZF_ENGINE_CHANNEL" "$ZF_FACTORY_STATE_ROOT" "$ZF_FACTORY_CONTROL_RECORD" "$ZF_STATE_HOME" "$ZF_FACTORY_CONFIGURED"' _ "$SCRIPT_DIR")"
check "factory identity resolves alpha from its own record" "$factory_alpha" \
  "alpha|owner/alpha-target|github|ZenoWangzy/zenoforge|candidate|$factory_alpha_state|$factory_alpha_state/PAUSE|$factory_alpha_state|1"
factory_beta="$(env -u ZF_REPO -u ZF_GH_REPO AGENT_HOME="$factory_identity_home" ZF_FACTORY_CONFIG_FILE="$factory_identity_file" ZF_FACTORY_NAME=beta ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve; printf "%s|%s|%s|%s|%s|%s|%s|%s|%s" "$ZF_FACTORY_NAME" "$ZF_FACTORY_TARGET_REPOSITORY" "$ZF_FACTORY_ISSUE_TRACKER" "$ZF_FACTORY_ISSUE_REPOSITORY" "$ZF_ENGINE_CHANNEL" "$ZF_FACTORY_STATE_ROOT" "$ZF_FACTORY_CONTROL_RECORD" "$ZF_STATE_HOME" "$ZF_FACTORY_CONFIGURED"' _ "$SCRIPT_DIR")"
check "factory identity resolves beta without alpha values" "$factory_beta" \
  "beta|owner/beta-target|github|ZenoWangzy/zenoforge|stable|$factory_beta_state|$factory_beta_state/PAUSE|$factory_beta_state|1"
if factory_error="$(env AGENT_HOME="$factory_identity_home" ZF_FACTORY_CONFIG_FILE="$factory_identity_file" ZF_FACTORY_NAME=alpha \
  ZF_REPO=ZenoWangzy/vecta ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve' _ "$SCRIPT_DIR" 2>&1)"; then
  fail 'factory resolver silently replaced an explicit issue repository that conflicts with the registry'
fi
[[ "$factory_error" == *'ZF_REPO=ZenoWangzy/vecta'* && "$factory_error" == *'registry issue repository=ZenoWangzy/zenoforge'* ]] \
  || fail "factory issue repository conflict did not name both values: $factory_error"
printf '%s\n' 'ok - factory issue repository conflict names the explicit and registry values'
if factory_error="$(env -u ZF_FACTORY_NAME AGENT_HOME="$factory_identity_home" ZF_FACTORY_CONFIG_FILE="$factory_identity_file" ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve' _ "$SCRIPT_DIR" 2>&1)"; then
  fail 'factory resolver accepted an omitted identity with a registry'
fi
[[ "$factory_error" == *'factory <unset>: identity is required'* ]] || fail "omitted factory identity reason was not named: $factory_error"
printf '%s\n' 'ok - omitted factory identity fails closed with a reason'
if factory_error="$(env AGENT_HOME="$factory_identity_home" ZF_FACTORY_CONFIG_FILE="$factory_identity_file" 'ZF_FACTORY_NAME=Alpha One' ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve' _ "$SCRIPT_DIR" 2>&1)"; then
  fail 'factory resolver accepted an invalid identity'
fi
[[ "$factory_error" == *'factory Alpha\ One: invalid stable name'* ]] || fail "invalid factory identity reason was not named: $factory_error"
printf '%s\n' 'ok - invalid factory identity fails closed with a reason'
factory_duplicate_file="$factory_identity_root/duplicate.json"
jq '.factories += [.factories[0]]' "$factory_identity_file" > "$factory_duplicate_file"
if factory_error="$(env AGENT_HOME="$factory_identity_home" ZF_FACTORY_CONFIG_FILE="$factory_duplicate_file" ZF_FACTORY_NAME=alpha ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve' _ "$SCRIPT_DIR" 2>&1)"; then
  fail 'factory resolver accepted a duplicate identity'
fi
[[ "$factory_error" == *'factory alpha: identity is duplicated'* ]] || fail "duplicate factory identity reason was not named: $factory_error"
printf '%s\n' 'ok - duplicate factory identity fails closed with a reason'
factory_invalid_file="$factory_identity_root/invalid.json"
jq '(.factories[] | select(.name == "alpha")).engine_selector = "unstable"' "$factory_identity_file" > "$factory_invalid_file"
if factory_error="$(env AGENT_HOME="$factory_identity_home" ZF_FACTORY_CONFIG_FILE="$factory_invalid_file" ZF_FACTORY_NAME=alpha ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve' _ "$SCRIPT_DIR" 2>&1)"; then
  fail 'factory resolver accepted a malformed record'
fi
[[ "$factory_error" == *'factory alpha: invalid configuration record'* ]] || fail "malformed factory record reason was not named: $factory_error"
printf '%s\n' 'ok - malformed factory record fails closed with a reason'
factory_external_issues_file="$factory_identity_root/external-issues.json"
jq '(.factories[] | select(.name == "alpha")).issue_tracker.repository = "owner/external-issues"' "$factory_identity_file" > "$factory_external_issues_file"
if factory_error="$(env AGENT_HOME="$factory_identity_home" ZF_FACTORY_CONFIG_FILE="$factory_external_issues_file" ZF_FACTORY_NAME=alpha ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve' _ "$SCRIPT_DIR" 2>&1)"; then
  fail 'factory resolver accepted an issue tracker outside Zenoforge'
fi
[[ "$factory_error" == *'factory alpha: invalid configuration record'* ]] || fail "external issue tracker reason was not named: $factory_error"
printf '%s\n' 'ok - factory issue tracker stays on the Zenoforge repository'
factory_legacy_home="$factory_identity_root/legacy-home"
mkdir -p "$factory_legacy_home"
factory_legacy="$(env -u ZF_FACTORY_NAME -u ZF_FACTORY_CONFIG_FILE -u ZF_REPO -u ZF_GH_REPO AGENT_HOME="$factory_legacy_home" ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve; printf "%s|%s|%s|%s|%s|%s|%s" "$ZF_FACTORY_NAME" "$ZF_FACTORY_CONFIGURED" "$ZF_FACTORY_STATE_ROOT" "$ZF_FACTORY_CONTROL_RECORD" "$ZF_FACTORY_ISSUE_REPOSITORY" "$ZF_REPO" "$ZF_GH_REPO"' _ "$SCRIPT_DIR")"
check "single-factory defaults retain their roots and fill unset issue repositories" "$factory_legacy" \
  "default|0|$factory_legacy_home|$factory_legacy_home/PAUSE|ZenoWangzy/zenoforge|ZenoWangzy/zenoforge|ZenoWangzy/zenoforge"
factory_legacy_explicit="$(env -u ZF_FACTORY_NAME -u ZF_FACTORY_CONFIG_FILE AGENT_HOME="$factory_legacy_home" \
  ZF_REPO=ZenoWangzy/vecta ZF_GH_REPO=ZenoWangzy/vecta ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/config.sh"; zf_factory_resolve; printf "%s|%s|%s" "$ZF_FACTORY_ISSUE_REPOSITORY" "$ZF_REPO" "$ZF_GH_REPO"' _ "$SCRIPT_DIR")"
check "single-factory resolution preserves explicitly configured issue repositories" "$factory_legacy_explicit" \
  'ZenoWangzy/vecta|ZenoWangzy/vecta|ZenoWangzy/vecta'

channel_defaults=$(env -u ZF_ENGINE_CHANNEL -u ZF_ENGINE_CHANNEL_REMOTE AGENT_HOME="$test_env_root/channel-home" \
  ZF_HOST_ID=fixture ZF_ENGINE_DIR="$SCRIPT_DIR" ZF_REPO_DIR="$test_env_root/channel-target" \
  bash -c 'source "$1/config.sh"; printf "%s|%s" "$ZF_ENGINE_CHANNEL" "${ZF_ENGINE_CHANNEL_REMOTE:-}"' _ "$SCRIPT_DIR")
check "release channel defaults to no selection or remote override" "$channel_defaults" '|'
channel_override=$(env AGENT_HOME="$test_env_root/channel-home" ZF_HOST_ID=fixture ZF_ENGINE_DIR="$SCRIPT_DIR" \
  ZF_REPO_DIR="$test_env_root/channel-target" ZF_ENGINE_CHANNEL=candidate \
  ZF_ENGINE_CHANNEL_REMOTE=fixture://channels \
  bash -c 'source "$1/config.sh"; printf "%s|%s" "$ZF_ENGINE_CHANNEL" "$ZF_ENGINE_CHANNEL_REMOTE"' _ "$SCRIPT_DIR")
check "release channel settings accept factory environment overrides" "$channel_override" 'candidate|fixture://channels'

timer_config="$test_env_root/timer-config"
mkdir -p "$timer_config/host/scripts/agent/systemd" "$timer_config/engine/systemd" "$timer_config/target"
printf 'host\n' > "$timer_config/host/scripts/agent/systemd/job.timer"
printf 'engine\n' > "$timer_config/engine/systemd/job.timer"
printf 'target\n' > "$timer_config/target/job.timer"
printf '%s\n' scripts/agent/systemd/job.timer > "$timer_config/host/config-files.list"
timer_resolve() {
  env ZF_HOST_OPS_DIR="$timer_config/host" ZF_ENGINE_DIR="$timer_config/engine" \
    bash -c 'source "$1/config.sh"; zf_host_ops_file scripts/agent/systemd/job.timer "$2" config' _ "$SCRIPT_DIR" "$1"
}
check "declared host timer config wins over a different target" \
  "$(cat "$(timer_resolve "$timer_config/target/job.timer")")" host
printf '%s\n' scripts/agent/systemd/other.timer > "$timer_config/host/config-files.list"
check "undeclared host timer config falls back to the target" \
  "$(cat "$(timer_resolve "$timer_config/target/job.timer")")" target
check "undeclared host timer config falls back to the engine" \
  "$(cat "$(timer_resolve "$timer_config/engine/systemd/job.timer")")" engine
printf 'host code\n' > "$timer_config/host/scripts/agent/tool.sh"
printf 'engine code\n' > "$timer_config/engine/tool.sh"
printf '%s\n' scripts/agent/tool.sh >> "$timer_config/host/config-files.list"
check "declaring a tool as config does not bypass the engine code guard" \
  "$(env ZF_HOST_OPS_DIR="$timer_config/host" ZF_ENGINE_DIR="$timer_config/engine" bash -c \
    'source "$1/config.sh"; cat "$(zf_host_ops_file scripts/agent/tool.sh "" config)"' _ "$SCRIPT_DIR")" 'engine code'

factory="$test_env_root/factory"
mkdir -p "$factory/home/mac-autopilot" "$factory/runtime" "$factory/target" "$factory/repo"
printf '%s\n' '{"engine":{"canary_ticks":2},"daily_token_budget":100,"supervisor_arbiter":{"cap_triage":true},"issue_intake":{"max_clearable_backlog":7}}' > "$factory/runtime/config.json"
printf '%s\n' '{"engine":{"canary_ticks":5},"daily_token_budget":200,"supervisor_arbiter":{"cap_triage":false},"issue_intake":{"max_clearable_backlog":null}}' > "$factory/home/mac-autopilot/config.template.json"
env AGENT_HOME="$factory/home" ZF_REPO_DIR="$factory/repo" MAC_AUTOPILOT_ROOT="$factory/repo" \
  MAC_AUTOPILOT_SUPERVISOR_DIR="$factory" MAC_AUTOPILOT_RUNTIME_DIR="$factory/runtime" \
  bash "$SCRIPT_DIR/mac-autopilot/engine-canary.sh" record-swap old new old-engine new-engine old-autopi new-autopi
check "canary reads the host scheduler setting" \
  "$(jq -r '.canary_ticks' "$factory/home/engine-versions/.swap-record.json")" 5
check "health reads host scheduler switches" \
  "$(env AGENT_HOME="$factory/home" PYTHONPATH="$SCRIPT_DIR/mac-autopilot" python3 - "$factory/runtime" "$factory/home" <<'PY'
import sys
from datetime import datetime, timezone
from node_health import mechanism_heartbeat
rows, silent = mechanism_heartbeat([{"id": "fixture", "desc": "fixture", "supervisor": "fixture", "silence_hours": 1, "events": [], "held_when_false": "supervisor_arbiter.cap_triage"}], sys.argv[1], sys.argv[2], datetime.now(timezone.utc))
print(f"{rows[0]['held']}|{silent}")
PY
)" 'True|0'
check "scheduler config preserves the clearable backlog cap" \
  "$(env AGENT_HOME="$factory/home" ZF_ENGINE_DIR="$SCRIPT_DIR" PYTHONPATH="$SCRIPT_DIR/mac-autopilot" python3 - "$factory/runtime" "$factory/home" <<'PY'
import sys
from config_paths import zf_scheduler_config
print(zf_scheduler_config(sys.argv[1], sys.argv[2])["issue_intake"]["max_clearable_backlog"])
PY
)" 7
check "config template sets the current clearable backlog cap" \
  "$(jq -r '.issue_intake.max_clearable_backlog' "$SCRIPT_DIR/mac-autopilot/config.template.json")" 160
mkdir -p "$factory/bin"
printf '#!/usr/bin/env bash\nexit 1\n' > "$factory/bin/gh"
chmod +x "$factory/bin/gh"
printf '%s\n' '{"prereqs":[]}' > "$factory/prereqs.json"
env AGENT_HOME="$factory/home" ZF_CONFIG_ROOT="$factory/target" ZF_REPO_DIR="$factory/repo" \
  PATH="$factory/bin:$PATH" HOST_PREREQS_FILE="$factory/prereqs.json" PGTEST_URL='' NODE_HEALTH_JOURNALCTL=/bin/false \
  python3 "$SCRIPT_DIR/mac-autopilot/health-live-fixture.py" node_health --runtime "$factory/runtime" --audit "$factory/no-audit" \
  --now 2026-10-19T12:00:00Z --json "$factory/health.json" >/dev/null
check "health uses the host daily token budget" \
  "$(jq -r '.metrics[] | select(.id == "tokens.worker_per_day") | .healthy' "$factory/health.json")" 200
printf '%s\n' '{"acceptance":{"command":["bash","accept.sh"],"person":"target-user","target":"target"}}' > "$factory/target/hotfix.json"
printf '%s\n' '{"acceptance":{"command":["false"],"person":"host-user","target":"host"}}' > "$factory/home/hotfix.json"
printf 'printf "%%s\\n" "$2"\n' > "$factory/repo/accept.sh"
env -u HF_ACCEPT_SET -u HF_HARNESS_SHA -u VECTA_REPO_DIR AGENT_HOME="$factory/home" ZF_CONFIG_ROOT="$factory/target" ZF_REPO_DIR="$factory/repo" \
  HF_ACCEPT_LOG="$factory/accept.log" HF_ISSUE=12 bash "$SCRIPT_DIR/hotfix/hf-accept.sh" >/dev/null
check "hotfix acceptance uses the host target and person with the target command" \
  "$(tail -n 1 "$factory/accept.log")|$(jq -r '.accepted_by' "$factory/home/hotfix-live.jsonl")" 'host|host-user'
printf '%s\n' '{"acceptance":{"command":["bash","accept.sh"],"person":"target-user","target":"production","target_env":"ACCEPTANCE_TEST_ORIGIN"}}' > "$factory/target/hotfix.json"
printf '%s\n' '{"acceptance":{"person":"host-user","target":"staging"}}' > "$factory/home/hotfix.json"
env -u HF_ACCEPT_SET -u HF_HARNESS_SHA -u VECTA_REPO_DIR AGENT_HOME="$factory/home" ZF_CONFIG_ROOT="$factory/target" ZF_REPO_DIR="$factory/repo" \
  ACCEPTANCE_TEST_ORIGIN=production HF_ACCEPT_LOG="$factory/accept.log" HF_ISSUE=12 bash "$SCRIPT_DIR/hotfix/hf-accept.sh" >/dev/null
check "host acceptance target wins over the target environment" "$(tail -n 1 "$factory/accept.log")" staging
mv "$factory/home/hotfix.json" "$factory/home/hotfix.saved"
env -u HF_ACCEPT_SET -u HF_HARNESS_SHA -u VECTA_REPO_DIR AGENT_HOME="$factory/home" ZF_CONFIG_ROOT="$factory/target" ZF_REPO_DIR="$factory/repo" \
  ACCEPTANCE_TEST_ORIGIN=canary HF_ACCEPT_LOG="$factory/accept.log" HF_ISSUE=12 bash "$SCRIPT_DIR/hotfix/hf-accept.sh" >/dev/null
check "target acceptance environment applies without a host target" "$(tail -n 1 "$factory/accept.log")" canary
printf '%s\n' '{"acceptance":{"command":["bash","accept.sh"],"person":"target-user","target":"target"}}' > "$factory/target/hotfix.json"
env -u HF_ACCEPT_SET -u HF_HARNESS_SHA -u VECTA_REPO_DIR AGENT_HOME="$factory/home" ZF_CONFIG_ROOT="$factory/target" ZF_REPO_DIR="$factory/repo" \
  HF_ACCEPT_LOG="$factory/accept.log" HF_ISSUE=12 bash "$SCRIPT_DIR/hotfix/hf-accept.sh" >/dev/null
check "hotfix acceptance falls back to the target when the host leaves it unset" \
  "$(tail -n 1 "$factory/accept.log")|$(tail -n 1 "$factory/home/hotfix-live.jsonl" | jq -r '.accepted_by')" 'target|target-user'
printf '%s\n' '{"jobs":{"daily_ledger":{"enabled":true}}}' > "$factory/target/night.json"
printf '%s\n' '{"jobs":{"daily_ledger":{"enabled":false}}}' > "$factory/home/night.json"
check "host can switch off a target night job" \
  "$(env AGENT_HOME="$factory/home" ZF_CONFIG_ROOT="$factory/target" ZF_REPO_DIR="$factory/repo" bash "$SCRIPT_DIR/night/demo-ledger-daily.sh")" \
  'skip: daily ledger monitor is not configured'
printf '%s\n' '{"jobs":{"production_errors":{"enabled":true}}}' > "$factory/target/night.json"
printf '%s\n' '{"jobs":{"production_errors":{"enabled":false}}}' > "$factory/home/night.json"
check "host can switch off the target anomaly monitor" \
  "$(env AGENT_HOME="$factory/home" ZF_CONFIG_ROOT="$factory/target" ZF_REPO_DIR="$factory/repo" bash "$SCRIPT_DIR/night/node-health.sh" --prod-anomaly-only)" \
  'skip: production anomaly monitor is not configured'
printf '%s\n' '{"jobs":{"production_errors":{"enabled":false}},"production":{"ssh_hosts":{"production_errors":"fixture"},"container_names":{"production":["fixture"]}},"credentials":{"wrapper_env_name":"WRAPPER","environment_home_env_name":"ENV_HOME","environment_file_name":"env"},"anomaly_rules":{"production_logs":{"window":"1h","min_requests":1,"non_2xx_percent":1,"base_log_line_cap":1,"shard_log_line_cap":1,"ssh_timeout_seconds":1,"remote_timeout_seconds":1}}}' > "$factory/target/night.json"
printf '%s\n' '{"jobs":{"production_errors":{"enabled":true}}}' > "$factory/home/night.json"
check "host can enable the monitor while its product configuration stays in the target" \
  "$(env AGENT_HOME="$factory/home" ZF_CONFIG_ROOT="$factory/target" ZF_REPO_DIR="$factory/repo" bash -c \
    'source "$1/night/node-health-rules.sh"; if prod_errors_config_ready; then printf ready; else printf skipped; fi' _ "$SCRIPT_DIR")" ready

# resolve <dir holding config.sh> [env args...] -> "engine|repo|agent home" as a script that sources it sees them
resolve() {
  local dir="$1"; shift
  env "$@" bash -c 'source "$1/config.sh"; printf "%s|%s|%s\n" "$ZF_ENGINE_DIR" "$ZF_REPO_DIR" "$AGENT_HOME"' _ "$dir"
}

target="$test_env_root/target"; other="$test_env_root/other"
for r in "$target" "$other"; do mkdir -p "$r/engine"; cp "$SCRIPT_DIR/config.sh" "$r/engine/"; done
engine_checkout="$test_env_root/engine-checkout"; split_target="$test_env_root/split-target"
mkdir -p "$engine_checkout/engine" "$split_target"
cp "$SCRIPT_DIR/config.sh" "$engine_checkout/engine/"
target="$(cd -- "$target" && pwd -P)"; other="$(cd -- "$other" && pwd -P)"
engine_checkout="$(cd -- "$engine_checkout" && pwd -P)"; split_target="$(cd -- "$split_target" && pwd -P)"
unset_all=(-u ZF_ENGINE_DIR -u ZF_REPO_DIR -u ZF_HOME -u AGENT_HOME)

policy_repo="$test_env_root/policy-target"
policy_runtime="$test_env_root/policy-runtime"
policy_home="$test_env_root/policy-home"
mkdir -p "$policy_repo/.zenoforge" "$policy_runtime/alerts" "$policy_home/mac-autopilot"
jq '.forbidden = ["b"] | del(.allow_roles.terra)' "$SCRIPT_DIR/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.default.json"
printf '%s\n' '{"worker":{"mem_high":"2G","mem_max":"4G"}}' > "$policy_repo/.zenoforge/config.json"
printf '%s\n' '{"worker":{"mem_high":"1G"}}' > "$policy_home/config.json"
check "worker memory caps use host choices and target fallbacks" \
  "$(env AGENT_HOME="$policy_home" ZF_REPO_DIR="$policy_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" bash -c 'source "$1/config.sh"; printf "%s|%s" "$(zf_worker_mem_cap mem_high)" "$(zf_worker_mem_cap mem_max)"' _ "$SCRIPT_DIR")" '1G|4G'
printf '%s\n' '{"max_workers":8,"implement_cap":5,"daily_token_budget":100,"merge_gate":{"main_workflow":"target"}}' > "$policy_runtime/config.json"
printf '%s\n' '{"max_workers":2,"daily_token_budget":30,"merge_gate":{"main_workflow":"host"}}' > "$policy_home/mac-autopilot/config.template.json"
scheduler_policy() {
  env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE \
    AGENT_HOME="$policy_home" ZF_REPO_DIR="$policy_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" \
    MAC_AUTOPILOT_ROOT="$policy_repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root" \
    MAC_AUTOPILOT_RUNTIME_DIR="$policy_runtime" AUTOPI_TEST_LIBRARY_ONLY=true \
    bash -c 'source "$1/mac-autopilot/scheduler.sh"; model_policy_role_fields work | cut -f2; jq -c .forbidden <<<"$SCHED_MODEL_POLICY_JSON"; printf "%s|%s\n" "$(review_identity_family custom-work || printf unknown)" "$(review_identity_family GLM-test || printf unknown)"; printf "%s|%s|%s|%s\n" "$MAX" "$IMPLEMENT_CAP" "$BUDGET" "$(jq -r .merge_gate.main_workflow <<<"$CFG")"' _ "$SCRIPT_DIR"
}
partial_home="$test_env_root/partial-policy-home"
mkdir -p "$partial_home"
printf '%s\n' '{"roles":{"work":{"model":"gpt-6-host"}},"forbidden":["host-only"]}' > "$partial_home/model-policy.json"
cp "$partial_home/model-policy.json" "$partial_home/original.json"
cp "$SCRIPT_DIR/model-policy.default.json" "$policy_repo/.zenoforge/model-policy.default.json"
partial_identity="$(env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE AGENT_HOME="$partial_home" ZF_REPO_DIR="$policy_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/lib.sh"; model_policy identity work' _ "$SCRIPT_DIR")"
check "library startup keeps a partial host policy model" "${partial_identity%:*}" 'codex:gpt-6-host'
check "library startup keeps the partial host policy unchanged" "$(cmp -s "$partial_home/original.json" "$partial_home/model-policy.json" && printf yes || printf no)" 'yes'
versioned_home="$test_env_root/versioned-policy-home"
missing_home="$test_env_root/missing-policy-home"
changing_repo="$test_env_root/changing-policy-target"
mkdir -p "$versioned_home" "$missing_home" "$changing_repo/.zenoforge"
printf '%s\n' '{"schema_version":2,"roles":{"work":{"model":"gpt-6-host"}},"forbidden":["host-only"]}' > "$versioned_home/model-policy.json"
cp "$versioned_home/model-policy.json" "$versioned_home/original.json"
cp "$SCRIPT_DIR/model-policy.default.json" "$changing_repo/.zenoforge/model-policy.default.json"
versioned_result="$(env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE AGENT_HOME="$versioned_home" ZF_REPO_DIR="$changing_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/lib.sh"; printf "%s|%s|" "$(model_policy identity work)" "$(jq -r ".forbidden | index(\"host-only\") != null" "$AGENT_HOME/model-policy.json")"; if cmp -s "$AGENT_HOME/original.json" "$AGENT_HOME/model-policy.json"; then printf preserved; else printf changed; fi' _ "$SCRIPT_DIR")"
missing_result="$(env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE AGENT_HOME="$missing_home" ZF_REPO_DIR="$changing_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" \
  bash -c 'source "$1/lib.sh"; initial="$(model_policy identity work)|$(model_policy identity production)"; if [[ -e "$AGENT_HOME/model-policy.json" ]]; then created=yes; else created=no; fi; jq '\'' .roles.work.effort = "low" | .roles.production.model = "gpt-6-next" '\'' "$MODEL_POLICY_DEFAULT" > "$AGENT_HOME/updated.json"; mv "$AGENT_HOME/updated.json" "$MODEL_POLICY_DEFAULT"; MODEL_POLICY_DEFAULT_JSON=""; printf "%s|%s|%s|%s|" "$initial" "$(model_policy identity work)" "$(model_policy identity production)" "$created"; if [[ -e "$AGENT_HOME/model-policy.json" ]]; then printf yes; else printf no; fi' _ "$SCRIPT_DIR")"
printf 'F12 schema-2 overlay: %s\nF16 absent host overlay: %s\n' "$versioned_result" "$missing_result"
check "schema-2 host overlay retains its model, restriction and bytes" "$versioned_result" 'codex:gpt-6-host:max|true|preserved'
check "missing host overlay follows target updates without creating a host file" "$missing_result" 'codex:gpt-6-luna:max|codex:gpt-6-luna:high|codex:gpt-6-luna:low|codex:gpt-6-next:high|no|no'
check "missing host overlay retains the target roadmap switch" \
  "$(env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE AGENT_HOME="$missing_home" ZF_REPO_DIR="$changing_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" bash -c 'source "$1/lib.sh"; roadmap_switch_value' _ "$SCRIPT_DIR")" 'true'
check "triage uses the target roadmap switch without a host overlay" \
  "$(env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE AGENT_HOME="$missing_home" ZF_REPO_DIR="$changing_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" PYTHONPATH="$SCRIPT_DIR/mac-autopilot" python3 -c 'import triage_split; print(str(triage_split.roadmap_order_on()).lower())')" 'true'
mkdir -p "$test_env_root/no-engine-dir"
check "triage keeps the engine roadmap switch when the engine dir points elsewhere" \
  "$(env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE AGENT_HOME="$missing_home" ZF_REPO_DIR="$test_env_root/no-engine-dir" ZF_ENGINE_DIR="$test_env_root/no-engine-dir" PYTHONPATH="$SCRIPT_DIR/mac-autopilot" python3 -c 'import triage_split; print(str(triage_split.roadmap_order_on()).lower())')" 'true'
jq '.forbidden = ["b"] | del(.allow_roles.terra)' "$SCRIPT_DIR/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.default.json"
printf '%s\n' '{"roles":{"work":{"model":"terra"}},"forbidden":["a"],"model_families":{"codex":["custom-*"]}}' > "$policy_home/model-policy.json"
policy_result="$(scheduler_policy)"
check "scheduler uses the host work model and keeps both forbidden lists" "$(head -n 2 <<<"$policy_result")" $'terra\n["a","b"]'
check "scheduler uses host model families and retains unset target families" "$(sed -n 3p <<<"$policy_result")" 'codex|glm'
check "scheduler uses host caps and budget while retaining target choices and rules" "$(tail -n 1 <<<"$policy_result")" '2|5|30|target'
jq '.forbidden = ["not-allowed"]' "$policy_repo/.zenoforge/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.tmp"
mv "$policy_repo/.zenoforge/model-policy.tmp" "$policy_repo/.zenoforge/model-policy.default.json"
printf '%s\n' '{"roles":{"work":{"model":"terra"}},"forbidden":["never-use"]}' > "$policy_home/model-policy.json"
check "CODEX_MODEL overrides the host and target work models at dispatch" \
  "$(env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE \
    AGENT_HOME="$policy_home" ZF_REPO_DIR="$policy_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" \
    MAC_AUTOPILOT_ROOT="$policy_repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root" \
    MAC_AUTOPILOT_RUNTIME_DIR="$policy_runtime" AUTOPI_TEST_LIBRARY_ONLY=true CODEX_MODEL=env-model \
    bash -c 'source "$1/mac-autopilot/scheduler.sh"; model="$(model_policy_role_fields work | cut -f2)"; effective_dispatch_model "$model" implement codex false "{}"; printf "%s|%s|%s" "$model" "$DISPATCH_MODEL" "$DISPATCH_MODEL_SOURCE"' _ "$SCRIPT_DIR")" \
  'terra|env-model|CODEX_MODEL'
jq '.forbidden = ["b"]' "$policy_repo/.zenoforge/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.tmp"
mv "$policy_repo/.zenoforge/model-policy.tmp" "$policy_repo/.zenoforge/model-policy.default.json"
printf '%s\n' '{"forbidden":["a"]}' > "$policy_home/model-policy.json"
printf '{}\n' > "$policy_home/mac-autopilot/config.template.json"
policy_result="$(scheduler_policy)"
check "scheduler uses the target work model when the host leaves it unset" "$(head -n 2 <<<"$policy_result")" $'gpt-6-luna\n["a","b"]'
check "scheduler uses target model families when the host leaves them unset" "$(sed -n 3p <<<"$policy_result")" 'unknown|glm'
check "scheduler uses target caps when the host leaves them unset" "$(tail -n 1 <<<"$policy_result")" '8|5|100|target'

jq '.forbidden = ["not-allowed"] | del(.allow_roles.terra)' "$SCRIPT_DIR/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.default.json"
jq '.implement_cap=99 | .repair_dispatch_cap=8 | .models.implement_hotfix=["gpt-6-hotfix-target","high"] | .models.hard=["gpt-6-hard-target","high"] | .supervisor_arbiter.cap_triage=true | .engine.mem_admission.estimates_mb.implement=128' "$SCRIPT_DIR/mac-autopilot/config.template.json" > "$policy_runtime/config.json"
printf '%s\n' '{"roles":{"work":{"model":"gpt-6.1-terra"},"production":{"model":"gpt-6.1-terra"}},"forbidden":["never-use"]}' > "$policy_home/model-policy.json"
printf '%s\n' '{"repair_dispatch_cap":null,"supervisor_arbiter":{"cap_triage":false},"engine":{"mem_admission":{"estimates_mb":{"implement":4096}}}}' > "$policy_home/mac-autopilot/config.template.json"
review_scheduler() {
  env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE -u CODEX_MODEL \
    AGENT_HOME="$policy_home" ZF_REPO_DIR="$policy_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" \
    MAC_AUTOPILOT_ROOT="$policy_repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root" \
    MAC_AUTOPILOT_RUNTIME_DIR="$policy_runtime" AUTOPI_TEST_LIBRARY_ONLY=true \
    bash -s -- "$SCRIPT_DIR" "$1" <<'SH'
source "$1/mac-autopilot/scheduler.sh"
quota_marker_blocks() { return 1; }
cooling() { return 1; }
codex_week_stopped() { return 1; }
model_not_found_cache_has() { return 1; }
case "$2" in
  models|models-env)
    if [[ "$2" == models-env ]]; then export CODEX_MODEL=gpt-6-env; fi
    pick_codex_work_identity '{"labels":["hotfix"]}' || exit 1
    printf '%s|' "$PICK_MODEL"
    hard_implementer_fields || exit 1
    printf '%s' "$PICK_MODEL"
    ;;
  model-efforts)
    pick_codex_work_identity '{"labels":["hotfix"]}' || exit 1
    printf '%s|' "$PICK_EFFORT"
    hard_implementer_fields || exit 1
    printf '%s' "$PICK_EFFORT"
    ;;
  forbidden)
    if provider_runtime_ready codex gpt-never-use production '{}'; then printf admitted; else printf refused; fi
    printf '|'
    if CODEX_MODEL=gpt-not-allowed effective_dispatch_model gpt-6-luna implement codex false '{}'; then printf admitted; else printf refused; fi
    printf '|'
    if CODEX_MODEL=gpt-never-use effective_dispatch_model gpt-6-luna repair codex true '{}'; then printf admitted; else printf refused; fi
    printf '|'
    refill_stopped() { return 1; }
    room_for() { printf reached > "$A/policy-room-marker"; return 1; }
    CODEX_MODEL=gpt-not-allowed dispatch_if_room fixture implement implement worker.log report.md gpt-6-luna high prompt '' '' '' '' '{}' false codex false >/dev/null 2>&1 || true
    if [[ -e "$A/policy-room-marker" ]]; then printf admitted; else printf refused; fi
    ;;
  exception)
    if CODEX_MODEL=gpt-fable effective_dispatch_model gpt-6-luna review codex false '{}'; then printf admitted; else printf refused; fi
    ;;
  identity-exception)
    if model_policy identity review >/dev/null 2>&1; then printf admitted; else printf refused; fi
    ;;
  caps) printf '%s|%s' "$REPAIR_DISPATCH_CAP" "$SUPERVISOR_CAP_TRIAGE" ;;
  memory) jq -r '.engine.mem_admission.estimates_mb.implement' <<<"$CFG" ;;
esac
SH
}
review_failures=0
record_review_case() { if ( check "$@" ); then :; else review_failures=$((review_failures + 1)); fi; }
record_review_case "host choices win for hotfix and hard-repair models" "$(review_scheduler models)" 'gpt-6.1-terra|gpt-6.1-terra'
record_review_case "environment model wins for hotfix and hard repair" "$(review_scheduler models-env)" 'gpt-6-env|gpt-6-env'
record_review_case "host and target restrictions reject hard-repair and final environment models" "$(review_scheduler forbidden)" 'refused|refused|refused|refused'
record_review_case "null host repair cap preserves the target cap" "$(review_scheduler caps | cut -d'|' -f1)" '8'
record_review_case "host memory estimate reaches execution admission" \
  "$(env AGENT_HOME="$policy_home" MAC_AUTOPILOT_RUNTIME_DIR="$policy_runtime" python3 -c 'import importlib.util, pathlib, sys; s=importlib.util.spec_from_file_location("admission", sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.memory_admission_settings(pathlib.Path(sys.argv[2]), 512)["estimates_mb"]["implement"])' "$SCRIPT_DIR/execution-admission.py" "$policy_home")|$(review_scheduler memory)" '4096|4096'
record_review_case "host memory estimate applies without a runtime config" \
  "$(env AGENT_HOME="$policy_home" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/no-runtime" python3 -c 'import importlib.util, pathlib, sys; s=importlib.util.spec_from_file_location("admission", sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.memory_admission_settings(pathlib.Path(sys.argv[2]), 512)["estimates_mb"]["implement"])' "$SCRIPT_DIR/execution-admission.py" "$policy_home")" '4096'
mkdir -p "$test_env_root/no-host" "$test_env_root/no-target" "$test_env_root/pack"
printf '%s\n' '{"worker":{"mem_max":"8G"}}' > "$test_env_root/pack/config.json"
record_review_case "worker memory cap ignores pack defaults without host or target config" \
  "$(env AGENT_HOME="$test_env_root/no-host" ZF_CONFIG_ROOT="$test_env_root/no-target" ZF_PACK_DIR="$test_env_root/pack" ZF_ENGINE_DIR="$SCRIPT_DIR" ZF_REPO_DIR="$policy_repo" bash -c 'source "$1/config.sh"; zf_worker_mem_cap mem_max' _ "$SCRIPT_DIR")" ''
record_review_case "host cap-triage switch wins over the target" "$(review_scheduler caps | cut -d'|' -f2)" 'false'
printf '%s\n' '{"roles":{"work":{"effort":"max"},"production":{"effort":"max"}},"forbidden":["never-use"]}' > "$policy_home/model-policy.json"
record_review_case "target hotfix and hard-repair models fill unset host choices" "$(review_scheduler models)" 'gpt-6-hotfix-target|gpt-6-hard-target'
record_review_case "host effort overrides the target hotfix and hard-repair effort" "$(review_scheduler model-efforts)" 'max|max'
printf '%s\n' '{"engine":{"mem_admission":{"estimates_mb":{"implement":null}}}}' > "$policy_home/mac-autopilot/config.template.json"
record_review_case "nested null host memory estimate preserves the target" "$(review_scheduler memory)" '128'
mkdir -p "$test_env_root/empty-runtime"
printf '{}\n' > "$test_env_root/empty-runtime/config.json"
record_review_case "nested null host memory estimate uses the default without a target subtree" \
  "$(env AGENT_HOME="$policy_home" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/empty-runtime" python3 -c 'import importlib.util, pathlib, sys; s=importlib.util.spec_from_file_location("admission", sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.memory_admission_settings(pathlib.Path(sys.argv[2]), 512)["estimates_mb"]["implement"])' "$SCRIPT_DIR/execution-admission.py" "$policy_home" 2>/dev/null || printf deferred)" '512'
jq '.forbidden = ["not-allowed","fable"] | del(.allow_roles.terra) | .allow_roles.fable = ["review"]' "$SCRIPT_DIR/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.default.json"
printf '%s\n' '{"forbidden":["fable"]}' > "$policy_home/model-policy.json"
record_review_case "target exception cannot override host restriction" "$(review_scheduler exception)" 'refused'
jq '.forbidden = ["not-allowed","fable"] | del(.allow_roles.terra, .allow_roles.fable)' "$SCRIPT_DIR/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.default.json"
printf '%s\n' '{"forbidden":["fable"],"allow_roles":{"fable":["review"]}}' > "$policy_home/model-policy.json"
record_review_case "host exception cannot override target restriction" "$(review_scheduler exception)" 'refused'
printf '%s\n' '{"allow_roles":{"fable":["review"]}}' > "$policy_home/model-policy.json"
record_review_case "host exception without a restriction cannot override the target" "$(review_scheduler exception)" 'refused'
jq '.forbidden = ["not-allowed"] | del(.allow_roles.terra, .allow_roles.fable)' "$SCRIPT_DIR/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.default.json"
printf '%s\n' '{"forbidden":["fable"],"allow_roles":{"fable":["review"]}}' > "$policy_home/model-policy.json"
record_review_case "host exception permits its own restriction" "$(review_scheduler exception)" 'admitted'
jq '.forbidden = ["not-allowed","fable"] | del(.allow_roles.terra) | .allow_roles.fable = ["review"]' "$SCRIPT_DIR/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.default.json"
printf '%s\n' '{"forbidden":["never-use"]}' > "$policy_home/model-policy.json"
record_review_case "target exception permits its own restriction" "$(review_scheduler exception)" 'admitted'
jq '.roles.review.model = "gpt-fable"' "$policy_repo/.zenoforge/model-policy.default.json" > "$policy_repo/.zenoforge/model-policy.tmp"
mv "$policy_repo/.zenoforge/model-policy.tmp" "$policy_repo/.zenoforge/model-policy.default.json"
printf '%s\n' '{"schema_version":3,"forbidden":["fable"]}' > "$policy_home/model-policy.json"
record_review_case "configured role identity also obeys host restriction" "$(review_scheduler identity-exception)" 'refused'
(( review_failures == 0 )) || fail "$review_failures factory policy review cases failed"

engine_only_repo="$test_env_root/engine-only-target"
engine_only_home="$test_env_root/engine-only-home"
mkdir -p "$engine_only_repo" "$engine_only_home"
printf '%s\n' '{"allow_roles":{"sonnet":["review_fallback"]}}' > "$engine_only_home/model-policy.json"
check "host may allow a reviewer forbidden only by the engine default" \
  "$(env AGENT_HOME="$engine_only_home" ZF_REPO_DIR="$engine_only_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" \
    bash -c 'source "$1/lib.sh"; if model_policy_model_allowed_for_role claude-sonnet-4-5 review_fallback; then printf allowed; else printf refused; fi' _ "$SCRIPT_DIR")" 'allowed'

implicit_scheduler_reviewer() {
  env -u MODEL_POLICY_DEFAULT -u MODEL_POLICY_FILE -u ZF_ENGINE_DIR -u ZF_CONFIG_ROOT \
    AGENT_HOME="$engine_only_home" ZF_REPO_DIR="$1" MAC_AUTOPILOT_ROOT="$1" \
    MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root" MAC_AUTOPILOT_RUNTIME_DIR="$policy_runtime" \
    AUTOPI_TEST_LIBRARY_ONLY=true bash -c 'source "$1/mac-autopilot/scheduler.sh"; if model_policy_model_allowed_for_role claude-sonnet-4-5 review_fallback; then printf allowed; else printf refused; fi' _ "$SCRIPT_DIR"
}
linked_policy_repo="$test_env_root/linked-policy-target"
mkdir -p "$linked_policy_repo/.zenoforge"
ln -s "$SCRIPT_DIR/model-policy.default.json" "$linked_policy_repo/.zenoforge/model-policy.default.json"
check "standalone scheduler keeps a linked target policy restriction" "$(implicit_scheduler_reviewer "$linked_policy_repo")" 'refused'
check "standalone scheduler permits the host reviewer with implicit engine defaults" "$(implicit_scheduler_reviewer "$engine_only_repo")" 'allowed'

check "engine inside the target: both default to the file's location, home to ~/.zenoforge" \
  "$(resolve "$target/engine" "${unset_all[@]}")" "$target/engine|$target|$HOME/.zenoforge"
check "ZF_ENGINE_DIR defaults to the config file's directory" \
  "$(resolve "$SCRIPT_DIR" "${unset_all[@]}" | cut -d'|' -f1)" "$SCRIPT_DIR"
check "config works without optional off-mode coordination helpers" \
  "$(env -i HOME="$HOME" PATH="$PATH" bash -e -c 'source "$1/config.sh"; printf loaded' _ "$other/engine")" "loaded"
check "same repo directory lib.sh derived before config.sh" \
  "$(resolve "$SCRIPT_DIR" "${unset_all[@]}" | cut -d'|' -f2)" "$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
check "an exported ZF_REPO_DIR wins" \
  "$(resolve "$target/engine" "${unset_all[@]}" ZF_REPO_DIR=/elsewhere)" "$target/engine|/elsewhere|$HOME/.zenoforge"
check "split layout: exported engine and target directories both win" \
  "$(resolve "$target/engine" "${unset_all[@]}" ZF_ENGINE_DIR=/engine ZF_REPO_DIR=/target)" "/engine|/target|$HOME/.zenoforge"
check "separate engine and target checkouts resolve independently" \
  "$(resolve "$engine_checkout/engine" "${unset_all[@]}" ZF_ENGINE_DIR="$engine_checkout/engine" ZF_REPO_DIR="$split_target")" \
  "$engine_checkout/engine|$split_target|$HOME/.zenoforge"
check "the separate target checkout has no embedded engine" "$(test ! -e "$split_target/engine" && echo absent)" absent
check "AGENT_HOME beats ZF_HOME" \
  "$(resolve "$target/engine" "${unset_all[@]}" AGENT_HOME=/a ZF_HOME=/b | cut -d'|' -f3)" "/a"
check "ZF_HOME beats the default" \
  "$(resolve "$target/engine" "${unset_all[@]}" ZF_HOME=/b | cut -d'|' -f3)" "/b"

lookup_env() {
  local dir="$1"; shift
  env -i HOME="$HOME" PATH="$PATH" "$@" bash -c \
    'source "$1/config.sh"; if value="$(zf_env_get SAMPLE)"; then printf "set:%s" "$value"; else printf unset; fi' \
    _ "$dir"
}
mkdir -p "$target/.zenoforge"
check "env lookup without config uses the public spelling" \
  "$(lookup_env "$other/engine" ZF_SAMPLE=public)" "set:public"
check "env lookup with no config has no deployment alias" \
  "$(lookup_env "$other/engine")" "unset"
check "no config uses the supplied engine default" \
  "$(env -i HOME="$HOME" PATH="$PATH" bash -c \
    'source "$1/config.sh"; zf_env_get SAMPLE engine-default' _ "$other/engine")" "engine-default"
printf '%s\n' '{"env_prefix":"DEPLOY_"}' > "$target/.zenoforge/config.json"
check "configured prefix wins over the public spelling" \
  "$(lookup_env "$target/engine" DEPLOY_SAMPLE=deployment ZF_SAMPLE=public)" "set:deployment"
check "configured prefix falls back to the public spelling" \
  "$(lookup_env "$target/engine" ZF_SAMPLE=public)" "set:public"
check "a configured empty value stays empty" \
  "$(lookup_env "$target/engine" DEPLOY_SAMPLE= ZF_SAMPLE=public)" "set:"
check "the configured repo key resolves before the engine default" \
  "$(env -i HOME="$HOME" PATH="$PATH" DEPLOY_REPO_DIR="$test_env_root/deployed" bash -c \
    'source "$1/config.sh"; printf "%s" "$ZF_REPO_DIR"' _ "$target/engine")" \
  "$test_env_root/deployed"

# A script that loads another checkout's lib.sh must get that checkout's directories, not the first one's.
check "sourcing a second checkout's config.sh re-derives" \
  "$(env "${unset_all[@]}" bash -c 'source "$1/config.sh"; source "$2/config.sh"; printf "%s|%s" "$ZF_ENGINE_DIR" "$ZF_REPO_DIR"' _ "$target/engine" "$other/engine")" \
  "$other/engine|$other"

# The engine path stays logical for live-link behavior; paths beside the version use its physical directory.
linked="$test_env_root/linked"; mkdir -p "$linked/scripts"; ln -s "$target/engine" "$linked/engine"
linked="$(cd -- "$linked" && pwd -P)"
mkdir -p "$target/.agents/skills/web-advisor-provider"
: > "$target/.agents/skills/web-advisor-provider/ask.cjs"
check "symlinked engine resolves advisor provider inside the physical version root" \
  "$(env "${unset_all[@]}" -u ZF_WEB_ADVISOR_PROVIDER_SCRIPT bash -c \
    'source "$1/config.sh"; printf "%s|%s|%s\n" "$ZF_ENGINE_DIR" "$ZF_REPO_DIR" "$ZF_WEB_ADVISOR_PROVIDER_SCRIPT"; test -r "$ZF_WEB_ADVISOR_PROVIDER_SCRIPT"' \
    _ "$linked/engine")" \
  "$linked/engine|$target|$target/.agents/skills/web-advisor-provider/ask.cjs"
check "symlinked engine keeps its logical live path and derives the physical version root" \
  "$(resolve "$linked/engine" "${unset_all[@]}")" "$linked/engine|$target|$HOME/.zenoforge"

# Sourcing resolves paths only: no git, gh or network call.
mkdir -p "$test_env_root/shims"
for tool in git gh; do printf '#!/usr/bin/env bash\ntouch "%s/called-%s"\nexit 99\n' "$test_env_root" "$tool" > "$test_env_root/shims/$tool"; chmod +x "$test_env_root/shims/$tool"; done
resolve "$target/engine" "${unset_all[@]}" PATH="$test_env_root/shims:$PATH" >/dev/null
check "sourcing runs no git or gh" "$(find "$test_env_root" -maxdepth 1 -name 'called-*' | wc -l | tr -d ' ')" "0"
# Deployment identity settings: each default is the literal it replaced; a variable the caller sets wins, even when empty.
setting() { env "${unset_all[@]}" -u "$1" "${@:2}" bash -c 'source "$1/config.sh"; printf "%s" "${!2}"' _ "$target/engine" "$1"; }
check "host CDP lease defaults beside the engine" \
  "$(setting ZF_CDP_BROWSER_LEASE_SCRIPT)" "$target/engine/cdp-browser-lease.sh"
check "an exported CDP lease path wins" \
  "$(setting ZF_CDP_BROWSER_LEASE_SCRIPT ZF_CDP_BROWSER_LEASE_SCRIPT=/host/lease.sh)" "/host/lease.sh"
check "advisor endpoint defaults are neutral config values" \
  "$(setting ZF_WEB_ADVISOR_PROVIDER_CDP_PORT)" "9224"
check "advisor request timeout defaults to 900 seconds" \
  "$(setting ZF_WEB_ADVISOR_PROVIDER_CALL_TIMEOUT_SECONDS)" "900"
check "advisor job deadline defaults to 2400 seconds" \
  "$(setting ZF_WEB_ADVISOR_PROVIDER_JOB_TIMEOUT_SECONDS)" "2400"
check "advisor job poll interval defaults to 30 seconds" \
  "$(setting ZF_WEB_ADVISOR_PROVIDER_POLL_INTERVAL_SECONDS)" "30"
check "CI host defaults to cihost" "$(setting ZF_CIHOST_HOST)" "cihost"
check "acceptance user defaults to 验收用户" "$(setting ZF_ACCEPTANCE_USER)" "验收用户"
check "an exported value wins" "$(setting ZF_INFRA_REPO ZF_INFRA_REPO=o/r)" "o/r"
check "an empty host sync path list stays empty" "$(setting ZF_CIHOST_SYNC_PATHS ZF_CIHOST_SYNC_PATHS=)" ""
check "host sync roots default to the lib, systemd and ops sources" "$(setting ZF_CIHOST_SYNC_ROOTS | cut -d' ' -f1-3)" "engine/lib.sh engine/closing-keywords.sh engine/systemd"
check "prefixed identity is exported under the public shell name" \
  "$(setting ZF_AGENT_GIT_USER_NAME DEPLOY_AGENT_GIT_USER_NAME=deployment)" "deployment"
check "prefixed identity wins over the public spelling" \
  "$(setting ZF_AGENT_GIT_USER_NAME DEPLOY_AGENT_GIT_USER_NAME=deployment ZF_AGENT_GIT_USER_NAME=public)" "deployment"
check "an empty prefixed identity stays empty" \
  "$(setting ZF_AGENT_GIT_USER_NAME DEPLOY_AGENT_GIT_USER_NAME= ZF_AGENT_GIT_USER_NAME=public)" ""
# Host identity: the short hostname, sanitized and persisted in AGENT_HOME/host-id; a caller's value wins.
mkdir -p "$test_env_root/hostshim"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$HOST_SHIM_NAME"\n' > "$test_env_root/hostshim/hostname"
chmod +x "$test_env_root/hostshim/hostname"
host_id() { # <agent home> <hostname -s output> -> ZF_HOST_ID
  env "${unset_all[@]}" -u ZF_HOST_ID AGENT_HOME="$1" HOST_SHIM_NAME="$2" PATH="$test_env_root/hostshim:$PATH" \
    bash -c 'source "$1/config.sh"; printf "%s" "$ZF_HOST_ID"' _ "$target/engine"
}
host_home="$test_env_root/host-home"; mkdir -p "$host_home"
check "host id is the sanitized short hostname" "$(host_id "$host_home" 'Weird_Host.Name')" "weird-host-name"
check "host id persists when the hostname changes" "$(host_id "$host_home" 'other-box')" "weird-host-name"
check "persisted host id is written to host-id" "$(cat "$host_home/host-id")" "weird-host-name"
check "a hostname with no usable characters falls back to host" "$(host_id "$test_env_root/host-home-2" '__')" "host"
check "an exported host id wins over the derived one" \
  "$(setting ZF_HOST_ID ZF_HOST_ID=caller-set)" "caller-set"
check "coordination switch defaults to off" "$(setting ZF_COORD)" "off"
check "an exported coordination switch wins" "$(setting ZF_COORD ZF_COORD=on)" "on"

# Separate engine and target repositories: update engine/main, but only fetch target/main.
split_engine_origin="$test_env_root/split-engine-origin"
split_engine="$test_env_root/split-engine"
split_engine_publisher="$test_env_root/split-engine-publisher"
split_target_origin="$test_env_root/split-target-origin"
split_target="$test_env_root/split-target-repo"
split_target_publisher="$test_env_root/split-target-publisher"
for origin in "$split_engine_origin" "$split_target_origin"; do
  git init -q --bare "$origin"
  git -C "$origin" symbolic-ref HEAD refs/heads/main
done
git init -q -b main "$split_engine"
git -C "$split_engine" config user.email test@example.com
git -C "$split_engine" config user.name Test
mkdir -p "$split_engine/engine/systemd"
cp "$SCRIPT_DIR/model-policy.default.json" "$split_engine/engine/model-policy.default.json"
printf '# no timers\n' > "$split_engine/engine/systemd/pipeline-timers.list"
printf '#!/usr/bin/env bash\nexit 0\n' > "$split_engine/engine/issue-pipeline.sh"
chmod +x "$split_engine/engine/issue-pipeline.sh"
git -C "$split_engine" add engine
git -C "$split_engine" commit -q -m engine-seed
git -C "$split_engine" remote add origin "$split_engine_origin"
git -C "$split_engine" push -q -u origin main
git init -q -b main "$split_target"
git -C "$split_target" config user.email test@example.com
git -C "$split_target" config user.name Test
printf 'target seed\n' > "$split_target/seed.txt"
git -C "$split_target" add seed.txt
git -C "$split_target" commit -q -m target-seed
git -C "$split_target" remote add origin "$split_target_origin"
git -C "$split_target" push -q -u origin main
split_target_head="$(git -C "$split_target" rev-parse HEAD)"
git clone -q "$split_engine_origin" "$split_engine_publisher"
git -C "$split_engine_publisher" config user.email test@example.com
git -C "$split_engine_publisher" config user.name Test
printf 'engine update\n' > "$split_engine_publisher/engine-update.txt"
git -C "$split_engine_publisher" add engine-update.txt
git -C "$split_engine_publisher" commit -q -m engine-update
git -C "$split_engine_publisher" push -q origin main
split_engine_head="$(git -C "$split_engine_publisher" rev-parse HEAD)"
git clone -q "$split_target_origin" "$split_target_publisher"
git -C "$split_target_publisher" config user.email test@example.com
git -C "$split_target_publisher" config user.name Test
printf 'target update\n' > "$split_target_publisher/target-update.txt"
git -C "$split_target_publisher" add target-update.txt
git -C "$split_target_publisher" commit -q -m target-update
git -C "$split_target_publisher" push -q origin main
split_target_remote_head="$(git -C "$split_target_publisher" rev-parse HEAD)"
split_agent_home="$test_env_root/split-agent-home"
mkdir -p "$split_agent_home"
split_tick_status=0
if split_tick_output="$(AGENT_HOME="$split_agent_home" AGENT_DRY_RUN=1 \
  ZF_ENGINE_DIR="$split_engine/engine" ZF_ENGINE_REPO_DIR="$split_engine" \
  ZF_REPO_DIR="$split_target" ZF_PACK_DIR="$split_engine/engine" ZF_PACK_REL=engine \
  ZF_CONFIG_ROOT="$split_target/.zenoforge" ZF_ENGINE_SYNC=/nonexistent \
  SYSTEMD_USER_UNIT_DIR="$test_env_root/split-units" \
  bash "$SCRIPT_DIR/run-tick.sh" 2>&1)"; then
  :
else
  split_tick_status=$?
fi
check "a tick succeeds with separate engine and target repositories" "$split_tick_status" 0
[[ "$split_tick_status" == 0 ]] || { printf '%s\n' "$split_tick_output" >&2; fail "split repository tick output is shown above"; }
check "the engine checkout fast-forwards" "$(git -C "$split_engine" rev-parse HEAD)" "$split_engine_head"
check "the target checkout is only fetched" "$(git -C "$split_target" rev-parse HEAD)" "$split_target_head"
check "the target origin/main ref advances" "$(git -C "$split_target" rev-parse origin/main)" "$split_target_remote_head"

# Keep target-relative engine paths from returning in production engine code; fixtures may name them.
repo_root="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
if forbidden_paths="$(git -C "$repo_root" grep -nE '\$\{?ZF_REPO_DIR\}?/engine/' -- engine ':!**/*.test.*' 2>&1)"; then
  fail "engine code hard-codes the engine under ZF_REPO_DIR: $forbidden_paths"
else
  lint_status=$?
  [[ "$lint_status" == 1 ]] || fail "could not scan engine paths for the lint (git grep rc=$lint_status): $forbidden_paths"
fi
checkout_engine_paths_added() {
  local root="$1" base_ref="$2" base diff head_parents
  head_parents="$(git -C "$root" show -s --format=%P HEAD)" || return 2
  if [[ "$head_parents" == *' '* ]] \
    && [[ "$(git -C "$root" rev-parse "$base_ref")" != "$(git -C "$root" rev-parse HEAD)" ]]; then
    base="$(git -C "$root" rev-parse "${head_parents%% *}")" || return 2
  else
    base="$(git -C "$root" merge-base "$base_ref" HEAD)" || {
      [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == true ]] || return 2
      base="$base_ref"
    }
  fi
  diff="$(git -C "$root" diff --unified=0 "$base" HEAD -- engine ':!**/*.test.*')" || return 2
  grep -nE '^\+[^+].*(\$\{[A-Za-z_][A-Za-z_0-9]*[^}]*\}"?/engine/|\$[A-Za-z_][A-Za-z_0-9]*"?/engine/)' <<<"$diff" \
    | grep -vE '(\$\{live_artifact\}|\$live_artifact)/engine/'
}
lint_fixture="$test_env_root/checkout-engine-lint"
git init -q -b main "$lint_fixture"
git -C "$lint_fixture" config user.email test@example.com
git -C "$lint_fixture" config user.name Test
mkdir -p "$lint_fixture/engine"
printf 'seed\n' > "$lint_fixture/engine/seed.sh"
git -C "$lint_fixture" add engine/seed.sh
git -C "$lint_fixture" commit -q -m seed
printf '%s\n' 'source "$other_checkout/engine/config.sh"' 'source "${another_checkout}"/engine/lib.sh' > "$lint_fixture/engine/new.sh"
git -C "$lint_fixture" add engine/new.sh
git -C "$lint_fixture" commit -q -m added
if fixture_path="$(checkout_engine_paths_added "$lint_fixture" HEAD^ 2>&1)"; then
  [[ "$fixture_path" == *'$other_checkout/engine/'* ]] || fail "checkout-path lint returned an unrelated fixture line: $fixture_path"
  [[ "$fixture_path" == *'${another_checkout}"/engine/'* ]] || fail "checkout-path lint missed a quoted checkout root: $fixture_path"
else
  lint_status=$?
  fail "checkout-path lint missed an alternate checkout root (rc=$lint_status)"
fi
printf 'runner="$live_artifact/engine/pin-build.sh"\n' > "$lint_fixture/engine/safe.sh"
git -C "$lint_fixture" add engine/safe.sh
git -C "$lint_fixture" commit -q -m live-artifact-path
if fixture_path="$(checkout_engine_paths_added "$lint_fixture" HEAD^ 2>&1)"; then
  fail "checkout-path lint marked the live artifact as a target checkout: $fixture_path"
else
  lint_status=$?
  [[ "$lint_status" == 1 ]] || fail "checkout-path lint could not inspect a live artifact path (rc=$lint_status): $fixture_path"
fi
merge_lint_fixture="$test_env_root/checkout-engine-merge-lint"
git init -q -b main "$merge_lint_fixture"
git -C "$merge_lint_fixture" config user.email test@example.com
git -C "$merge_lint_fixture" config user.name Test
mkdir -p "$merge_lint_fixture/engine"
printf 'seed\n' > "$merge_lint_fixture/engine/seed.sh"
git -C "$merge_lint_fixture" add engine/seed.sh
git -C "$merge_lint_fixture" commit -q -m seed
merge_lint_base="$(git -C "$merge_lint_fixture" rev-parse HEAD)"
git -C "$merge_lint_fixture" switch -q -c base-update
printf 'source "$ENGINE_ROOT/engine/base.sh"\n' > "$merge_lint_fixture/engine/base.sh"
git -C "$merge_lint_fixture" add engine/base.sh
git -C "$merge_lint_fixture" commit -q -m base-update
git -C "$merge_lint_fixture" switch -q -c pull-request "$merge_lint_base"
printf 'safe\n' > "$merge_lint_fixture/engine/pr.sh"
git -C "$merge_lint_fixture" add engine/pr.sh
git -C "$merge_lint_fixture" commit -q -m pull-request
git -C "$merge_lint_fixture" switch -q base-update
git -C "$merge_lint_fixture" merge -q --no-ff pull-request -m merged
if merge_fixture_path="$(checkout_engine_paths_added "$merge_lint_fixture" "$merge_lint_base" 2>&1)"; then
  fail "checkout-path lint attributed a base-only path to the pull request: $merge_fixture_path"
else
  lint_status=$?
  [[ "$lint_status" == 1 ]] || fail "checkout-path lint could not inspect a merged fixture (rc=$lint_status): $merge_fixture_path"
fi
lint_base_ref=origin/main
git -C "$repo_root" rev-parse --verify "$lint_base_ref" >/dev/null 2>&1 || lint_base_ref=HEAD
if forbidden_paths="$(checkout_engine_paths_added "$repo_root" "$lint_base_ref" 2>&1)"; then
  fail "engine code added checkout-relative engine paths: $forbidden_paths"
else
  lint_status=$?
  [[ "$lint_status" == 1 ]] || fail "could not scan added engine paths for the lint (rc=$lint_status): $forbidden_paths"
fi
echo "config.test.sh: PASS"
