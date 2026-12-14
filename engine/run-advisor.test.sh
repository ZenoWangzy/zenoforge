#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT
target="$tmp/target/.zenoforge"
pack="$tmp/pack"
mkdir -p "$target/prompts" "$pack/prompts"
printf 'target prompt\n' > "$target/prompts/advisor.md"
printf 'pack prompt\n' > "$pack/prompts/advisor.md"
printf '{"target":true}\n' > "$target/prompts/advisor.schema.json"
printf '{"pack":true}\n' > "$pack/prompts/advisor.schema.json"
printf '{"advisor":{"provider":"web-advisor-provider","prompts":{"single":"prompts/advisor.md"},"schemas":{"single":"prompts/advisor.schema.json"},"labels":{"queue":"target-queue"}}}\n' > "$target/night.json"
printf '{"advisor":{"provider":"unused-provider","prompts":{"single":"prompts/pack.md"},"schemas":{"single":"prompts/pack.schema.json"},"labels":{"queue":"pack-queue"}}}\n' > "$pack/night.json"
printf 'pack prompt\n' > "$pack/prompts/pack.md"
printf '{"pack":true}\n' > "$pack/prompts/pack.schema.json"

ZF_CONFIG_ROOT="$target" ZF_PACK_DIR="$pack" bash -c '
  source "$1/advisor-config.sh"
  model_policy() { [[ "$1 $2" == "identity advisor" ]] && printf "web:fixture-model\\n"; }
  advisor_provider_ready
  [[ "$(advisor_prompt_file single)" == "$ZF_CONFIG_ROOT/prompts/advisor.md" ]]
  [[ "$(advisor_schema_file single)" == "$ZF_CONFIG_ROOT/prompts/advisor.schema.json" ]]
  [[ "$(advisor_queue_label)" == target-queue ]]
  grep -Fq "target prompt" "$(advisor_prompt_file single)"
  ! grep -Fq "pack prompt" "$(advisor_prompt_file single)"
' _ "$script_dir"

set +e
unset_provider_output="$(ZF_CONFIG_ROOT="$tmp/empty/.zenoforge" ZF_PACK_DIR='' bash -c '
  source "$1/advisor-config.sh"
  model_policy() { return 1; }
  advisor_provider_ready
' _ "$script_dir" 2>&1)"
unset_provider_status=$?
set -e
[[ "$unset_provider_status" == 1 ]]
grep -Fq 'skip: advisor provider is not configured for this engine' <<< "$unset_provider_output"

set +e
engine_disabled_output="$(AGENT_HOME="$tmp/engine-disabled-agent" ZF_PACK_DIR='' bash -c '
  source "$1/lib.sh"
  source "$1/advisor-config.sh"
  advisor_provider_ready
' _ "$script_dir" 2>&1)"
engine_disabled_status=$?
set -e
[[ "$engine_disabled_status" == 1 ]]
grep -Fq 'skip: advisor role is disabled by the engine default' <<< "$engine_disabled_output"

jq '.roles.work.model = null' "$script_dir/model-policy.default.json" > "$tmp/invalid-model-policy.json"
set +e
invalid_policy_output="$(AGENT_HOME="$tmp/invalid-policy-agent" ZF_PACK_DIR='' bash -c '
  source "$1/lib.sh"
  source "$1/advisor-config.sh"
  MODEL_POLICY_FILE="$2"
  advisor_provider_ready
' _ "$script_dir" "$tmp/invalid-model-policy.json" 2>&1)"
invalid_policy_status=$?
set -e
[[ "$invalid_policy_status" == 1 ]]
grep -Fq 'skip: advisor model policy is invalid' <<< "$invalid_policy_output"

mkdir -p "$tmp/disabled/.zenoforge"
printf '{"advisor":{"provider":""}}\n' > "$tmp/disabled/.zenoforge/night.json"
runner_home="$tmp/runner-home"; mkdir -p "$runner_home/quarantine"; printf '%s\n' '{"canaries":0,"next_canary_at":0}' > "$runner_home/quarantine/advisor.json"
runner_output="$(AGENT_HOME="$runner_home" AGENT_DRY_RUN=0 ZF_QUARANTINE_CANARY_SCOPES=advisor ZF_CONFIG_ROOT="$tmp/disabled/.zenoforge" ZF_PACK_DIR='' ZF_REPO_DIR="$PWD" bash "$script_dir/run-advisor.sh" 930001 2>&1)"
grep -Fq 'skip: advisor provider is not configured for this engine' <<< "$runner_output"
jq -e '.canaries == 0' "$runner_home/quarantine/advisor.json" >/dev/null

echo 'ok - advisor settings use the target config override and skip when the provider is unset'

source "$script_dir/lib.sh"
maintainer_home="$tmp/maintainer-home"
mkdir -p "$maintainer_home/state"
AGENT_HOME="$maintainer_home"
STATE_DIR="$AGENT_HOME/state"
DRY_RUN=0
AGENT_DRY_RUN=0
printf '%s\n' '{"state":"needs-advisor","needs_info_advisor_asks":1,"kept":"yes"}' > "$STATE_DIR/930001.json"
MAINTAINER_TEST_ORIGINAL_TRANSITION="$(declare -f issue_transition)"
issue_transition() {
  local to_json
  to_json="$(jq -cn --arg state "$2" '$state')" || return 1
  state_merge "$1" "$4 | .state = $to_json"
}
needs_info_advisor_asks_transition 930001 thread-930001 needs-advisor
jq -e '.state == "needs-info" and .needs_info_origin == "advisor" and .needs_info_advisor_asks == 2 and .needs_info_thread_id == "thread-930001" and .kept == "yes"' \
  "$STATE_DIR/930001.json" >/dev/null
eval "$MAINTAINER_TEST_ORIGINAL_TRANSITION"
echo 'ok - maintainer verdict increments needs_info_advisor_asks'

posted="$tmp/default-posted"
default_comment_run() {
  rm -f "$posted"
  (
    NEEDS_INFO_QUESTION_TIMEOUT_SECONDS=10 NEEDS_INFO_ADVISOR_ASK_CAP=3 BOT_DISCLAIMER=bot REPO=owner/repo
    DEFAULT_THREAD="$2" POSTED="$posted"
    state_read() { printf '{"needs_info_thread_id":"%s","needs_info_default_option":"keep","needs_info_question_sent_at":0}\n' "$DEFAULT_THREAD"; }
    state_merge() { :; }
    needs_info_human_reply_after() { return 1; }
    needs_info_resume_answered_issue() { :; }
    guarded_write() { printf '%s\n' "${@: -1}" > "$POSTED"; }
    issue="$(jq -cn --argjson c "$1" '{labels:[{name:"needs-info"}],comments:$c}')"
    needs_info_timeout_step 7 "$issue" 100 >/dev/null
    printf '%s\n' "$NEEDS_INFO_TIMEOUT_ACTION"
  )
}
legacy_t1='[{"body":"<!-- vecta-needs-info-default issue=7 thread=t1 -->"}]'
neutral_t1='[{"body":"<!-- zf-needs-info-default issue=7 thread=t1 -->"}]'
[[ "$(default_comment_run "$legacy_t1" t1)" == default-applied && ! -e "$posted" ]] \
  || { echo 'not ok - a legacy vecta marker for the thread did not suppress the default comment' >&2; exit 1; }
[[ "$(default_comment_run "$neutral_t1" t1)" == default-applied && ! -e "$posted" ]] \
  || { echo 'not ok - a neutral marker for the thread did not suppress the default comment' >&2; exit 1; }
[[ "$(default_comment_run "$legacy_t1" t2)" == default-applied ]] && grep -Fq '<!-- zf-needs-info-default issue=7 thread=t2 -->' "$posted" && ! grep -Fq 'vecta-needs-info-default' "$posted" \
  || { echo 'not ok - a marker for another thread suppressed the default comment, or the new comment used the old marker' >&2; exit 1; }
[[ "$(default_comment_run '[]' t1)" == default-applied ]] && grep -Fq '<!-- zf-needs-info-default issue=7 thread=t1 -->' "$posted" \
  || { echo 'not ok - a new default comment does not carry the neutral marker' >&2; exit 1; }
echo 'ok - default-action comment reads both markers and posts the neutral one'
