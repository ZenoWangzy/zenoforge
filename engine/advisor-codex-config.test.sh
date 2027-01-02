#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine="$MODEL_POLICY_TEST_ENGINE"
config="$HOME/advisor-config"
mkdir -p "$config"
jq '.roles.advisor = {provider:"codex",model:"gpt-6.3-astra",effort:"medium",disabled:false} | .allow_roles.astra = ["advisor"]' "$engine/model-policy.default.json" > "$config/model-policy.default.json"
printf '{"advisor":{"provider":"codex"}}\n' > "$config/night.json"
ZF_CONFIG_ROOT="$config" bash -c '
  source "$1/lib.sh"
  source "$1/advisor-config.sh"
  [[ "$(model_policy identity advisor)" == codex:gpt-6.3-astra:medium ]]
  advisor_provider_ready batch
  ! advisor_provider_ready single
  ! run_codex_text /tmp gpt-6.3-astra medium 1 /dev/null /dev/null other-model advisor
' _ "$engine"
printf '{"advisor":{"provider":"web-advisor-provider"}}\n' > "$config/night.json"
ZF_CONFIG_ROOT="$config" bash -c '
  source "$1/lib.sh"
  source "$1/advisor-config.sh"
  ! advisor_provider_ready batch
' _ "$engine"
jq '.roles.advisor.fallback_model = .roles.work.model' "$config/model-policy.default.json" > "$config/invalid.json"
mv "$config/invalid.json" "$config/model-policy.default.json"
ZF_CONFIG_ROOT="$config" bash -c '
  source "$1/lib.sh"
  ! model_policy identity advisor
' _ "$engine"
printf 'advisor-codex-config.test.sh: passed\n'
