model_policy_family_allowed_for_role() {
  local family="$1" role="$2"
  [[ "$family" != glm || "$role" == production ]]
}

model_policy_model_allowed_for_role() {
  local model="$1" role="$2" policy_json
  if [[ -s "${MODEL_POLICY_FILE:-}" ]]; then
    policy_json="$(model_policy_effective_live_json "$MODEL_POLICY_FILE" 2>/dev/null)" || return 1
  else
    policy_json="$(model_policy_default_json 2>/dev/null)" || return 1
  fi
  model_policy_validate_json <<< "$policy_json" || return 1
  model_policy_sources_allow_role "$model" "$role" "$policy_json"
}

model_policy_sources_allow_role() {
  local model="$1" role="$2" policy_json="$3" engine_default=false policy_dir engine_dir target_root default_json live_file
  default_json="$(model_policy_default_json)" || return 1
  policy_dir="${MODEL_POLICY_DEFAULT%/*}"
  engine_dir="${ZF_ENGINE_DIR:-${BASH_SOURCE[0]%/*}/..}"
  target_root="${ZF_CONFIG_ROOT:-${ZF_REPO_DIR:-${MAC_AUTOPILOT_ROOT:-}}/.zenoforge}"
  if [[ "$MODEL_POLICY_DEFAULT" != "$target_root/model-policy.default.json" ]] && \
    { [[ "$policy_dir" -ef "$engine_dir" ]] || \
      [[ -n "${ZF_PACK_DIR:-}" && "$policy_dir" -ef "$ZF_PACK_DIR" ]]; }; then
    engine_default=true
  fi
  live_file="${MODEL_POLICY_FILE:-/dev/null}"
  [[ -s "$live_file" ]] || live_file=/dev/null
  jq -e -n --argjson default "$default_json" --slurpfile host "$live_file" --argjson policy "$policy_json" --arg model "$model" --arg role "$role" --argjson engine_default "$engine_default" '
    def glob_regex: gsub("\\."; "[.]") | gsub("\\*"; ".*") | "^" + . + "$";
    def glob_matches($pattern; $value): ($pattern | glob_regex) as $regex | $value | test($regex);
    ([$policy.model_families | to_entries[] | .key as $family | .value[] as $pattern | select(glob_matches($pattern; $model)) | $family][0] // "") as $selected_family
    |
    ([$default] + $host)
    |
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
        end)
    and ($role == "production" or $selected_family != "glm"))
  ' >/dev/null 2>&1
}
