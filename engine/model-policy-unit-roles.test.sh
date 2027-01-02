#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

root="$MODEL_POLICY_TEST_REPO"
config="$root/engine/mac-autopilot/config.template.json"
MODEL_POLICY_DEFAULT="$root/engine/model-policy.default.json"
MODEL_POLICY_FILE=""
source "$root/engine/lib.d/model-policy.sh"

fail() { printf 'model-policy-unit-roles.test.sh: %s\n' "$*" >&2; exit 1; }
while IFS= read -r -d '' template; do
  jq -e '
    [(.models // {} | to_entries[])
      | .value as $entry
      | if ($entry | type) == "array" then $entry[2]
        elif ($entry | type) == "object" then $entry.service_tier
        else empty
        end
      | select(. == "fast" or . == "priority")
    ] | length == 0
  ' "$template" >/dev/null || fail "$template: models entry names a forbidden service tier"
done < <(find "$root/engine" -type f -name '*.template.json' -print0)

while IFS= read -r key; do
  role="unit-${key//_/-}"
  jq -e --arg role "$role" '.roles | has($role)' "$MODEL_POLICY_DEFAULT" >/dev/null || fail "$key: missing role $role"
  for field in model effort service_tier; do
    case "$field" in model) index=0 ;; effort) index=1 ;; service_tier) index=2 ;; esac
    expected="$(jq -c --arg key "$key" --argjson index "$index" '.models[$key][$index] // null' "$config")"
    actual="$(jq -c --arg role "$role" --arg field "$field" '.roles[$role][$field] // null' "$MODEL_POLICY_DEFAULT")"
    [[ "$expected" == "$actual" ]] || fail "$key: $field differs (config=$expected policy=$actual)"
  done
  model="$(jq -r --arg role "$role" '.roles[$role].model' "$MODEL_POLICY_DEFAULT")"
  family="$(review_identity_family "$model")" || fail "$key: unknown model family for $model"
  case "$family" in codex) provider=codex ;; glm) provider=zcode ;; claude) provider=claude ;; *) fail "$key: unknown model family $family" ;; esac
  actual_provider="$(jq -r --arg role "$role" '.roles[$role].provider' "$MODEL_POLICY_DEFAULT")"
  [[ "$provider" == "$actual_provider" ]] || fail "$key: provider differs (inferred=$provider policy=$actual_provider)"
  model_policy_model_allowed_for_role "$model" "$role" || fail "$key: model validation failed for $role"
done < <(jq -r '.models | to_entries[] | select(.key != "hard" and .key != "implement_share" and .key != "codex_credits") | select(.value | type == "array") | .key' "$config")
while IFS= read -r role; do
  key="${role#unit-}"
  key="${key//-/_}"
  jq -e --arg key "$key" '($key != "hard" and $key != "implement_share" and $key != "codex_credits") and (.models[$key] | type == "array")' "$config" >/dev/null || fail "$role: missing tuple $key"
done < <(jq -r '.roles | keys[] | select(startswith("unit-"))' "$MODEL_POLICY_DEFAULT")
model_policy_model_allowed_for_role 'claude-haiku-5-5' 'unit-review' && fail 'unit-review: Haiku exception is not role-specific'
model_policy_model_allowed_for_role 'gpt-6.1-terra' 'unit-implement' && fail 'unit-implement: Terra exception is not role-specific'
model_policy_model_allowed_for_role 'gpt-6.1-terra' 'unit-review-same-family' || fail 'same-family reviewer: Terra High role is not permitted'
model_policy_model_allowed_for_role 'claude-sonnet-4-6' 'unit-review-same-family' || fail 'same-family reviewer: Sonnet role is not permitted'
model_policy_model_allowed_for_role 'gpt-6.1-terra' 'review' && fail 'same-family reviewer: Terra permission leaked into the shared review role'
(
  policy="$test_env_root/claude-policy.json"
  jq '.roles.work=.roles["hand-claude"] | .roles.review={provider:"claude",model:"claude-sonnet-4-6",effort:"high"}
    | .roles["unit-implement"]=.roles.work | .roles["unit-implement-hotfix"]=.roles.work
    | .roles["unit-triage"]=.roles.work | .roles["unit-review"]=.roles.review
    | .allow_roles.haiku+=["work","unit-implement","unit-implement-hotfix","unit-triage"]
    | .allow_roles.sonnet+=["review","unit-review"]' "$MODEL_POLICY_DEFAULT" > "$policy"
  if model_policy_validate_file "$policy"; then fail 'a live override changed the target work provider'; fi
  MODEL_POLICY_DEFAULT="$policy" MODEL_POLICY_FILE="$policy"
  [[ "$(model_policy identity work)" == claude:claude-haiku-5-5:high ]] || fail 'configured Claude worker'
  [[ "$(model_policy identity review)" == claude:claude-sonnet-4-6:high ]] || fail 'configured Claude reviewer'
  [[ "$(model_policy identity unit-implement)" == "$(model_policy identity work)" ]] || fail 'unit and work roles disagree'
  if model_policy_model_allowed_for_role claude-haiku-5-5 production; then fail 'worker cannot assume production'; fi
)
echo 'model-policy-unit-roles.test.sh: all assertions passed'
