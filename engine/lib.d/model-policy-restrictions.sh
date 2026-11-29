model_policy_model_allowed_for_role() {
  local model="$1" role="$2" policy_json
  if [[ -s "${MODEL_POLICY_FILE:-}" ]]; then
    policy_json="$(model_policy_effective_live_json "$MODEL_POLICY_FILE" 2>/dev/null)" || return 1
  else
    policy_json="$(cat "$MODEL_POLICY_DEFAULT" 2>/dev/null)" || return 1
  fi
  model_policy_validate_json <<< "$policy_json" || return 1
  model_policy_sources_allow_role "$model" "$role"
}

model_policy_sources_allow_role() {
  local model="$1" role="$2"
  local -a policy_files=("$MODEL_POLICY_DEFAULT")
  [[ ! -s "${MODEL_POLICY_FILE:-}" ]] || policy_files+=("$MODEL_POLICY_FILE")
  jq -e -s --arg model "$model" --arg role "$role" '
    all(.[]; . as $policy
    | [(.forbidden // [])[] as $word | select(($model | ascii_downcase | contains($word | ascii_downcase))) | $word] as $matches
    | all($matches[];
        if . == "claude" and (($model | ascii_downcase) | startswith("claude-sonnet-"))
        then (($policy.allow_roles.sonnet // []) | index($role)) != null
        elif . == "claude" and (($model | ascii_downcase) | startswith("claude-haiku-"))
        then (($policy.allow_roles.haiku // []) | index($role)) != null
        else (($policy.allow_roles[.] // []) | index($role)) != null
        end))
  ' "${policy_files[@]}" >/dev/null 2>&1
}
