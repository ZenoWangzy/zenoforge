#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$root/engine/lib.sh"
policy="$test_env_root/review-policy.json"
jq '.allow_roles.terra += ["unit-review", "unit-review-cross", "unit-review-fallback"]
  | reduce ["unit-review", "unit-review-cross", "unit-review-fallback"][] as $role (. ;
      .roles[$role] = {provider:"codex",model:"gpt-6.1-terra",effort:"high",fallback_model:"gpt-6-luna",fallback_disabled:true})' \
  "$root/engine/model-policy.default.json" > "$policy"
export MODEL_POLICY_DEFAULT="$policy" MODEL_POLICY_ENGINE_DEFAULT="$policy" MODEL_POLICY_FILE="$policy" MODEL_POLICY_DEFAULT_JSON=""
model_policy_validate_file "$policy" || { echo 'FAIL: configured review policy invalid' >&2; exit 1; }
codex_model_capacity_held() { [[ "$1" == codex:gpt-6.1-terra:* ]]; }
for role in unit-review unit-review-cross unit-review-fallback; do
  if model_policy fallback-identity "$role" >/dev/null 2>&1; then echo "FAIL: $role resolved a fallback" >&2; exit 1; fi
  if model_policy dispatch-identity "$role" codex:gpt-6-luna:high >/dev/null 2>&1; then echo "FAIL: $role accepted Luna" >&2; exit 1; fi
  if model_policy dispatch-identity "$role" >/dev/null 2>&1; then echo "FAIL: $role accepted unavailable Terra" >&2; exit 1; fi
done
codex_model_capacity_held() { return 1; }
[[ "$(model_policy dispatch-identity unit-review)" == codex:gpt-6.1-terra:high ]] || { echo 'FAIL: available Terra was rejected' >&2; exit 1; }
echo 'PASS review rejects Luna fallback and waits for Terra'
