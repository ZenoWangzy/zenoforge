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
  local model="$1" role="$2" engine_default=false
  local -a policy_files=("$MODEL_POLICY_DEFAULT")
  if [[ "$MODEL_POLICY_DEFAULT" != "${ZF_CONFIG_ROOT:-}/model-policy.default.json" ]] && \
    { [[ -n "${ZF_ENGINE_DIR:-}" && "$MODEL_POLICY_DEFAULT" -ef "$ZF_ENGINE_DIR/model-policy.default.json" ]] || \
      [[ -n "${ZF_PACK_DIR:-}" && "$MODEL_POLICY_DEFAULT" -ef "$ZF_PACK_DIR/model-policy.default.json" ]]; }; then
    engine_default=true
  fi
  [[ ! -s "${MODEL_POLICY_FILE:-}" ]] || policy_files+=("$MODEL_POLICY_FILE")
  jq -e -s --arg model "$model" --arg role "$role" --argjson engine_default "$engine_default" '
    (if $engine_default and length > 1 then
       .[1] as $host
       | .[0].allow_roles |= ((. // {}) as $defaults
           | reduce (($host.allow_roles // {}) | to_entries[]) as $entry
               ($defaults; .[$entry.key] = ((.[$entry.key] // []) + $entry.value | unique)))
     else . end)
    |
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
