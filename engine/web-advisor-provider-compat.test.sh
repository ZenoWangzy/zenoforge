#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
trap 'rm -rf -- "$test_env_root"' EXIT
version="$test_env_root/version"
target="$test_env_root/target"
mkdir -p "$version" "$target/.zenoforge" "$version/.agents/skills/web-advisor-provider"
cp -a "$script_dir" "$version/engine"
: > "$version/.agents/skills/web-advisor-provider/ask.cjs"
ln -s "$version/engine" "$test_env_root/engine-live"
export ZF_REPO_DIR="$target" ZF_PACK_DIR="$test_env_root/empty-pack"
unset ZF_ENGINE_DIR ZF_WEB_ADVISOR_PROVIDER_SCRIPT ZF_CONFIG_ROOT
source "$test_env_root/engine-live/lib.sh"
[[ "$(zf_config_file providers/web-advisor-provider.sh)" == "$test_env_root/engine-live/providers/web-advisor-provider.sh" ]]
[[ "$ZF_WEB_ADVISOR_PROVIDER_SCRIPT" == "$version/.agents/skills/web-advisor-provider/ask.cjs" ]]
[[ "$(type -t web_advisor_provider_fault_signature)" == function ]]
for detail in '模型 slug' '模型标识'; do
  [[ "$(web_advisor_provider_fault_signature "$detail")" == env:web-advisor-provider:model-slug-mismatch ]]
done
for detail in '模型菜单' '选择模型' '当前模型或推理档位'; do
  [[ "$(web_advisor_provider_fault_signature "$detail")" == env:web-advisor-provider:picker-not-found ]]
done
[[ "$(web_advisor_provider_fault_signature 'ChatGPT tab lost')" == env:web-advisor-provider:browser-context-lost ]]
# The settings line every job logs names the picker; it says nothing about the failure.
ladder=$'发问设置：GPT-6 / Pro（Pro 优先的 picker ladder）\n'
[[ "$(web_advisor_provider_fault_signature "${ladder}FAIL: ADVISOR_SEND_NOT_CONFIRMED: send clicked once")" == env:web-advisor-provider:send-not-confirmed ]]
[[ "$(web_advisor_provider_fault_signature "${ladder}FAIL: ADVISOR_CONVERSATION_MISMATCH: no attachment")" == env:web-advisor-provider:conversation-mismatch ]]
[[ "$(web_advisor_provider_fault_signature "${ladder}FAIL: something new")" == env:web-advisor-provider:call-failed ]]
[[ "$(web_advisor_provider_fault_signature 'CDP port unreachable')" == env:web-advisor-provider:cdp-unreachable ]]
printf '发问前已验证的 picker 设置：first\n本次实际使用：second\n' > "$test_env_root/log"
[[ "$(web_advisor_provider_model_used "$test_env_root/log")" == second ]]
printf 'VERIFIED_MODEL: new\n' >> "$test_env_root/log"
[[ "$(web_advisor_provider_model_used "$test_env_root/log")" == new ]]
[[ "$(printf '%s' '{"text":"ok:chatgpt-content-reference{index="1"}"}' | web_advisor_provider_normalize_batch_json)" == '{"text":"ok"}' ]]
[[ "$(printf '%s' '{"text":"ok:web-content-reference{index="2"}"}' | web_advisor_provider_normalize_batch_json)" == '{"text":"ok"}' ]]
mkdir -p "$target/.zenoforge/providers"
printf '%s\n' '{"model_slug_mismatch":["custom fault"]}' > "$target/.zenoforge/providers/web-advisor-provider-fault-patterns.json"
[[ "$(web_advisor_provider_fault_signature 'custom fault')" == env:web-advisor-provider:model-slug-mismatch ]]
printf '%s\n' '{"model_markers":["CUSTOM: "],"citation_tokens":["custom.token"]}' > "$target/.zenoforge/providers/web-advisor-provider-response-formats.json"
printf 'CUSTOM: configured\n' > "$test_env_root/log"
[[ "$(web_advisor_provider_model_used "$test_env_root/log")" == configured ]]
[[ "$(printf '%s' '{"text":"ok:custom.token{index="3"}"}' | web_advisor_provider_normalize_batch_json)" == '{"text":"ok"}' ]]
state_scan_dir="$test_env_root/state-scan"
state_scan_bin="$test_env_root/state-scan-bin"
mkdir -p "$state_scan_dir" "$state_scan_bin"
printf '%s\n' '{"web_advisor_provider_job_id":"job-9","pending_advisor_verdict":{}}' > "$state_scan_dir/9.json"
printf '%s\n' '{"web_advisor_provider_job_id":"job-10","pending_advisor_verdict":{}}' > "$state_scan_dir/10.json"
printf '%s\n' '{"web_advisor_provider_job_id":4,"pending_advisor_verdict":{}}' > "$state_scan_dir/20.json"
printf '%s\n' '{"web_advisor_provider_job_id":"","pending_advisor_verdict":null}' > "$state_scan_dir/30.json"
printf '%s\n' 'invalid json' > "$state_scan_dir/40.json"
STATE_DIR="$state_scan_dir"
REAL_JQ_BIN="$(command -v jq)"
JQ_CALL_LOG="$test_env_root/jq-calls.log"
saved_path="$PATH"
: > "$JQ_CALL_LOG"
export REAL_JQ_BIN JQ_CALL_LOG
cat > "$state_scan_bin/jq" <<'SH'
#!/usr/bin/env bash
printf 'call\n' >> "$JQ_CALL_LOG"
exec "$REAL_JQ_BIN" "$@"
SH
chmod +x "$state_scan_bin/jq"
PATH="$state_scan_bin:$PATH"
provider_job_ids="$(web_advisor_provider_job_ids)"
provider_jq_calls="$(wc -l < "$JQ_CALL_LOG")"
[[ "$provider_job_ids" == $'9\n10' ]] || { echo "not ok - provider job scan changed results: $provider_job_ids" >&2; exit 1; }
[[ "$provider_jq_calls" == 0 ]] || { echo "not ok - provider job scan launched jq $provider_jq_calls times for state files" >&2; exit 1; }
: > "$JQ_CALL_LOG"
pending_verdict_ids="$(advisor_pending_orphan_candidates)"
pending_jq_calls="$(wc -l < "$JQ_CALL_LOG")"
[[ "$pending_verdict_ids" == $'9\n10\n20' ]] || { echo "not ok - pending verdict scan changed results: $pending_verdict_ids" >&2; exit 1; }
[[ "$pending_jq_calls" == 0 ]] || { echo "not ok - pending verdict scan launched jq $pending_jq_calls times for state files" >&2; exit 1; }
PATH="$saved_path"
printf 'ok - provider compatibility and live layout\n'
