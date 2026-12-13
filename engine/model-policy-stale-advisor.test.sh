#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine="$MODEL_POLICY_TEST_REPO/engine"
target="$test_env_root/target/.zenoforge"
agent="$test_env_root/agent"
mkdir -p "$target" "$agent"
jq 'del(.switches) | .roles.advisor |= del(.disabled) | .roles.advisor.model = "gpt6"' \
  "$engine/model-policy.default.json" > "$target/model-policy.default.json"
cp "$target/model-policy.default.json" "$agent/model-policy.json"
identity="$(AGENT_HOME="$agent" ZF_CONFIG_ROOT="$target" ZF_ENGINE_DIR="$engine" MODEL_POLICY_READ_ONLY=1 \
  bash -c 'source "$1/lib.sh"; model_policy_target_schema_is_stale "$MODEL_POLICY_DEFAULT" "$MODEL_POLICY_ENGINE_DEFAULT" || exit 1; model_policy identity advisor' _ "$engine")"
[[ "$identity" == 'web:gpt6' ]] || { echo "not ok - stale target advisor resolved $identity" >&2; exit 1; }

disabled_target="$test_env_root/disabled-target/.zenoforge"
disabled_agent="$test_env_root/disabled-agent"
mkdir -p "$disabled_target" "$disabled_agent"
jq '.roles.advisor.disabled = true' "$target/model-policy.default.json" > "$disabled_target/model-policy.default.json"
cp "$disabled_target/model-policy.default.json" "$disabled_agent/model-policy.json"
disabled_output="$(AGENT_HOME="$disabled_agent" ZF_CONFIG_ROOT="$disabled_target" ZF_ENGINE_DIR="$engine" MODEL_POLICY_READ_ONLY=1 \
  bash -c 'source "$1/lib.sh"; model_policy_target_schema_is_stale "$MODEL_POLICY_DEFAULT" "$MODEL_POLICY_ENGINE_DEFAULT" || exit 1; if model_policy identity advisor 2>/dev/null; then exit 1; fi; advisor_role_disabled && printf disabled' _ "$engine")"
[[ "$disabled_output" == disabled ]] || { echo "not ok - target-disabled advisor role resolved $disabled_output" >&2; exit 1; }

echo 'ok - stale target advisor roles override engine defaults unless explicitly disabled'
