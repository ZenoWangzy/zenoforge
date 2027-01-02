source "$(dirname -- "${BASH_SOURCE[0]}")/model-routing.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/model-policy-restrictions.sh"
model_policy_overlay_json() {
  local default_json="$1" overlay_file="$2" mode="${3:-live}"
  [[ -r "$overlay_file" ]] || overlay_file=/dev/null
  jq -s --argjson default "$default_json" --arg mode "$mode" '
    ($default) as $default | (.[0] // {}) as $live
    | ($default * $live)
    | .schema_version = $default.schema_version
    | .model_families = (($default.model_families // {}) * ($live.model_families // {}))
    | .allow_roles = reduce ((($default.allow_roles // {}) + ($live.allow_roles // {})) | keys[]) as $family
        ({}; .[$family] = ((($default.allow_roles[$family] // []) + ($live.allow_roles[$family] // [])) | unique))
    | .roles = reduce ((($default.roles // {}) + ($live.roles // {})) | keys[]) as $role
        ({}; .[$role] = (
          ($default.roles[$role] // {}) as $default_role
          | ($live.roles[$role] // {}) as $live_role
          | (if $mode == "target" and ($live_role | has("provider"))
             then $default_role | del(.disabled) | if $live_role.provider != "codex" then del(.fallback_model, .fallback_identity) else . end
             else $default_role
             end) as $target_default_role
          | if $mode == "live" and ($default_role.provider // null) != null
               and ($live_role.provider // null) != null
               and $default_role.provider != $live_role.provider
            then (($default_role | with_entries(select(.key == "model" or .key == "effort"))) * $live_role)
            else $target_default_role * $live_role
            end
        ))
    | .forbidden = reduce ((($live.forbidden // []) + ($default.forbidden // []))[]) as $word
        ([]; if index($word) == null then . + [$word] else . end)
  ' "$overlay_file"
}
model_policy_stale_work_overlay_json() {
  local base_json="$1" target_file="$2" mode="${3:-target}" policy work_model
  policy="$(model_policy_overlay_json "$base_json" <(jq -c '.roles = {work:.roles.work}' "$target_file") "$mode")" || return 1
  work_model="$(jq -er '.roles.work.model' <<< "$policy")" || return 1
  jq --arg work_model "$work_model" '
    .roles |= with_entries(if .value.provider == "codex" and (.value | has("fallback_model")) then .value.fallback_model = $work_model
      elif .value.provider == "codex" and (.value.fallback_identity | type == "string") then .value.fallback_identity = "codex:" + $work_model + ":" + (.value.fallback_identity | split(":")[2])
      else . end)
  ' <<< "$policy"
}
model_policy_target_schema_is_stale() {
  local target_file="$1" engine_file="${2:-}" engine_json target_json engine_schema target_schema shape_missing
  [[ -n "$engine_file" ]] || engine_file="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/model-policy.default.json"
  [[ -r "$target_file" && -r "$engine_file" && ! "$target_file" -ef "$engine_file" ]] || return 1
  engine_json="$(jq -c . "$engine_file" 2>/dev/null)" || return 1
  target_json="$(jq -c . "$target_file" 2>/dev/null)" || return 1
  engine_schema="$(jq -r '.schema_version | select(type == "number") // 0' <<< "$engine_json")"
  target_schema="$(jq -r '.schema_version | select(type == "number") // 0' <<< "$target_json")"
  [[ "$engine_schema" =~ ^[0-9]+$ && "$target_schema" =~ ^[0-9]+$ ]] || return 1
  (( target_schema < engine_schema )) && return 0
  (( target_schema == engine_schema )) || return 1
  shape_missing="$(jq -nr --argjson engine "$engine_json" --argjson target "$target_json" 'def missing_keys($source; $target): [($source // {} | keys[]) as $key | select((($target // {}) | has($key)) | not)] | length > 0; missing_keys($engine; $target) or missing_keys($engine.roles; $target.roles) or any(($engine.roles // {}) | to_entries[]; missing_keys(.value; $target.roles[.key])) or missing_keys($engine.model_families; $target.model_families) or missing_keys($engine.escalation; $target.escalation) or missing_keys($engine.hand_loop_breaker; $target.hand_loop_breaker)')"
  [[ "$shape_missing" == true ]]
}

model_policy_default_json() {
  [[ -n "${MODEL_POLICY_DEFAULT_JSON:-}" ]] && { printf '%s' "$MODEL_POLICY_DEFAULT_JSON"; return 0; }
  local target_default="${MODEL_POLICY_DEFAULT:-}" engine_default="${MODEL_POLICY_ENGINE_DEFAULT:-}"
  local engine_json target_json
  [[ -n "$target_default" ]] || return 1
  if [[ -z "$engine_default" ]]; then
    engine_default="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/model-policy.default.json"
  fi
  [[ -r "$engine_default" ]] || engine_default="$target_default"
  engine_json="$(jq -c . "$engine_default" 2>/dev/null)" || return 1
  if [[ "$target_default" -ef "$engine_default" ]]; then
    printf '%s' "$engine_json"
    return 0
  fi
  target_json="$(jq -c . "$target_default" 2>/dev/null)" || return 1
  if model_policy_target_schema_is_stale "$target_default" "$engine_default"; then
    model_policy_overlay_json "$engine_json" "$target_default" target
  else
    printf '%s' "$target_json"
  fi
}

model_policy_validate_json() {
  local canonical
  canonical="$(model_policy_default_json)" || return 1
  jq -e --argjson canonical "$canonical" '
    . as $policy
    | .roles["hand-claude"] as $hand
    | ([ $policy.roles | to_entries[] | select(.value.fallback_identity != null)
        | . as $entry
        | if ($entry.value.fallback_identity | type) != "string"
             or (($entry.value.fallback_identity | test("^codex:[A-Za-z0-9._-]+:[A-Za-z0-9_-]+$")) | not)
          then false
          else ($entry.value.provider == "codex")
            and (($entry.value.fallback_identity | split(":")[1]) == $canonical.roles.work.model)
            and (($entry.value.fallback_identity | split(":")[1]) != $entry.value.model)
            and any($policy.roles[]; .provider == "codex" and .disabled != true
              and ("codex:" + .model + ":" + .effort) == $entry.value.fallback_identity)
          end
      ] | all) as $fallbacks_valid
    | .schema_version == $canonical.schema_version
    and $fallbacks_valid
    and ([.roles[] | select(has("fallback_disabled")) | .fallback_disabled] | all(type == "boolean"))
    and (.roles.work.provider == "codex" or
      (.roles.work.provider == "claude" and $canonical.roles.work.provider == "claude"
       and .roles.work.model == $hand.model and $hand.disabled != true
       and .roles.work.provider == $hand.provider and .roles.work.effort == $hand.effort
       and (.roles.work.model | test("^claude-(haiku|sonnet)-"))
       and .roles.work.model == $canonical.roles.work.model))
    and (.roles.production.provider == "codex")
    and (.roles.advisor.provider == "web-advisor-provider" or .roles.advisor.provider == "subagent" or .roles.advisor.provider == "codex")
    and ([.roles | to_entries[] | select(.key != "production" and .value.provider == "zcode" and .value.disabled != true)] | length == 0)
    and (.roles.review.provider != .roles.work.provider or .roles.review.model != .roles.work.model)
    and ([.roles[] | .model] | all(type == "string" and test("^[A-Za-z0-9._-]+$")))
    and ([.roles | to_entries[] | if (.key == "work" or .key == "review" or .key == "production") then
      (.value | (has("fallback_model") | not) and (has("fallback_identity") | not))
      elif .key == "advisor" and .value.provider == "codex" then
        ((.value | has("fallback_model") | not) and (.value | has("fallback_identity") | not))
      elif .value.provider == "codex" then
        (if (.value | has("fallback_model")) then
          .value.fallback_model == $canonical.roles.work.model
         else (.value.disabled == true or .value.fallback_disabled == true) end)
      else (.value | has("fallback_model") | not) end] | all(. == true))
    and ([.roles[] | select(.provider == "codex" or .provider == "zcode") | .effort] | all(type == "string" and length > 0 and test("^[A-Za-z0-9_-]+$")))
    and ([.roles[] | select(has("service_tier")) | .service_tier] | all(.[]; type == "string"))
    and (.forbidden | type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Za-z0-9-]+$")))
    and (.model_families | type == "object"
      and (keys | sort) == ["claude", "codex", "glm"]
      and ([.[] | type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Za-z0-9*._:-]+$"))] | all))
    and (if has("allow_roles") then
      (.allow_roles | type == "object")
      and ([.allow_roles | to_entries[] | .key as $family | .value as $roles
        | (($family != "claude")
          and (($policy.forbidden + $canonical.forbidden + ["sonnet", "haiku"] | index($family)) != null))
          and ($roles | type == "array" and length > 0
            and all(.[]; type == "string" and test("^[A-Za-z0-9_-]+$")
            and (. != "work" or (($family == "haiku" or $family == "sonnet") and $canonical.roles.work.provider == "claude")) and . != "production" and . != "implement"))
          and (if ($family == "sonnet" or $family == "haiku") and $canonical.roles.work.provider == "claude"
            then all($roles[]; . as $role | ($canonical.allow_roles[$family] // [] | index($role)) != null)
            elif $family == "sonnet"
            then all($roles[]; . == "review_fallback" or . == "hand-claude" or . == "unit-review-same-family")
            elif $family == "haiku" then all($roles[];
              . == "review" or . == "triage-haiku" or . == "hand-claude"
              or . == "review_fallback" or . == "unit-review-cross" or . == "unit-review-fallback")
            else true end)] | all)
    else true end)
    and ((.forbidden + $canonical.forbidden | unique) as $forbidden
      | [.roles | to_entries[] as $entry | $forbidden[] as $word
          | select((($entry.value.model + " " + ($entry.value.effort // "") + " " + ($entry.value.fallback_model // "")) | ascii_downcase | contains($word | ascii_downcase))
            and (if $word == "claude" and (($entry.value.model | ascii_downcase) | startswith("claude-sonnet-"))
              then ((($policy.allow_roles.sonnet // []) | index($entry.key)) == null)
              elif $word == "claude" and (($entry.value.model | ascii_downcase) | startswith("claude-haiku-"))
              then ((($policy.allow_roles.haiku // []) | index($entry.key)) == null)
              else ((($policy.allow_roles[$word] // []) | index($entry.key)) == null) end))]
      | length == 0)
    and (.escalation.initial_step | type == "string" and length > 0)
    and (.escalation.steps | type == "array" and length > 0 and all(.[]; (.name | type == "string" and length > 0)))
    and (.escalation as $e | ([$e.steps[].name] | unique | length) == ($e.steps | length))
    and (if has("switches") then (.switches | type == "object" and (if has("roadmap-order") then .["roadmap-order"] | type == "boolean" else true end)) else true end)
    and ([.escalation.steps[].role?] | all(. as $role | $role == null or ($role | type == "string")))
  ' >/dev/null 2>&1
}

model_policy_validate_file() {
  model_policy_validate_json < "$1"
}

model_policy_effective_live_json() {
  local default_json effective_json
  default_json="$(model_policy_default_json)" || return 1
  effective_json="$(model_policy_overlay_json "$default_json" "$1")" || return 1
  if model_policy_target_schema_is_stale "${MODEL_POLICY_DEFAULT:-}" "${MODEL_POLICY_ENGINE_DEFAULT:-}" && \
    ! model_policy_validate_json <<< "$effective_json"; then
    model_policy_stale_work_overlay_json "$default_json" "$1" live
  else
    printf '%s' "$effective_json"
  fi
}

model_policy_identity_is_allowed() {
  local effective_policy default_json
  effective_policy="$(model_policy_effective_live_json "$MODEL_POLICY_FILE")" || return 1
  default_json="$(model_policy_default_json)" || return 1
  jq -e --argjson defaults "$default_json" --arg identity "$1" '
    ([.roles[], $defaults.roles[]]
      | map(if .provider == "codex" or .provider == "zcode" or .provider == "claude" then
          [.provider + ":" + .model + ":" + .effort]
          + (if .fallback_model then [.provider + ":" + .fallback_model + ":" + .effort] else [] end)
        else ["web:" + .model] end)
      | flatten) as $configured
    | ($configured + [.roles[].fallback_identity?, $defaults.roles[].fallback_identity? | select(type == "string")])
    | index($identity) != null
  ' <<< "$effective_policy" >/dev/null 2>&1
}

model_policy_require_role_identity() {
  local role="$1" identity="$2" expected fallback fallback_model_identity
  expected="$(model_policy identity "$role")" || return 1
  fallback="$(model_policy_effective_live_json "$MODEL_POLICY_FILE" | jq -r --arg role "$role" 'if .roles[$role].fallback_disabled == true then empty else .roles[$role].fallback_identity // empty end')"
  fallback_model_identity="$(model_policy fallback-identity "$role" 2>/dev/null || true)"
  [ "$identity" = "$expected" ] || { [ -n "$fallback" ] && [ "$identity" = "$fallback" ]; } \
    || { [ -n "$fallback_model_identity" ] && [ "$identity" = "$fallback_model_identity" ]; } || {
    echo "model_policy: identity does not match role '$role' (expected $expected${fallback:+ or $fallback}${fallback_model_identity:+ or $fallback_model_identity})" >&2
    return 64
  }
}

# The escalation ladder runs implement/repair on the work role first and on
# the production role as its last step (model-policy.json). Codex launch
# boundaries accept either; any other role (advisor, forbidden) is refused.
model_policy_require_implementer_identity() {
  local identity="$1" role fallback fallback_model_identity
  for role in work production; do
    [ "$identity" = "$(model_policy identity "$role")" ] && return 0
    fallback="$(model_policy_effective_live_json "$MODEL_POLICY_FILE" | jq -r --arg role "$role" 'if .roles[$role].fallback_disabled == true then empty else .roles[$role].fallback_identity // empty end')"
    [ -n "$fallback" ] && [ "$identity" = "$fallback" ] && return 0
    fallback_model_identity="$(model_policy fallback-identity "$role" 2>/dev/null || true)"
    [ -n "$fallback_model_identity" ] && [ "$identity" = "$fallback_model_identity" ] && return 0
  done
  echo "model_policy: identity matches neither the work nor the production role" >&2
  return 64
}

# Stages that run on the work role (implement, review, triage, recut) also
# run on the ladder's production step (V346); other roles must match exactly.
# The review stage uses only an identity from another model family. Availability
# failure is a wait; the implementer identity is never a legal review fallback.
model_policy_require_stage_identity() {
  case "$1" in
    work) model_policy_require_implementer_identity "$2" ;;
    review)
      local review_identity work_identity review_family work_family
      review_identity="$(model_policy identity review 2>/dev/null || true)"
      work_identity="$(model_policy identity work 2>/dev/null || true)"
      review_family="$(review_identity_family "$review_identity" 2>/dev/null || true)"
      work_family="$(review_identity_family "$work_identity" 2>/dev/null || true)"
      if [[ -n "$review_identity" && "$2" == "$review_identity" ]]; then
        [[ -n "$review_family" ]] || return 64
        # The scheduler has the unit's writer identity and makes the strict
        # per-head family decision before dispatch. This shared stage gate
        # admits either configured reviewer role for that checked selection.
        return 0
      fi
      if [[ -n "$work_identity" && "$2" == "$work_identity" ]]; then
        [[ -n "$work_family" ]] || return 64
        return 0
      fi
      if [ "$2" = "$(model_policy identity review_fallback 2>/dev/null || true)" ]; then
        local fallback_model="${2#*:}"
        fallback_model="${fallback_model%:*}"
        local fallback_family
        fallback_family="$(review_identity_family "$2" 2>/dev/null || true)"
        [[ -n "$fallback_family" && "$fallback_family" != "$work_family" ]] \
          && model_policy_model_allowed_for_role "$fallback_model" review_fallback && return 0
      fi
      if [[ "$2" == claude:* ]]; then
        local sonnet_model="${2#*:}"
        sonnet_model="${sonnet_model%:*}"
        [[ "$(review_identity_family "$2" 2>/dev/null || true)" == claude ]] \
          && model_policy_model_allowed_for_role "$sonnet_model" review_fallback && return 0
      fi
      echo 'model_policy: identity does not match a cross-family reviewer role' >&2
      return 64
      ;;
    *) model_policy_require_role_identity "$1" "$2" ;;
  esac
}

model_policy() {
  local action="${1:-}" arg="${2:-}" field="${3:-}" override effective_policy identity fallback primary_identity selected_model default_json
  default_json="$(model_policy_default_json)" || {
    echo "model_policy: versioned policy is invalid" >&2
    return 1
  }
  if { [ "$action" = "source-check" ] && [[ -n "${MODEL_POLICY_DEFAULT_REFUSED:-}" ]]; } || ! model_policy_validate_json <<< "$default_json"; then
    echo "model_policy: versioned policy is invalid" >&2
    return 1
  fi
  effective_policy="$(model_policy_effective_live_json "$MODEL_POLICY_FILE" 2>/dev/null)" || {
    echo "model_policy: persistent policy is invalid or contains a forbidden model" >&2
    return 1
  }
  if ! model_policy_validate_json <<< "$effective_policy"; then
    echo "model_policy: persistent policy is invalid or contains a forbidden model" >&2
    return 1
  fi
  if [ "$action" = "source-check" ]; then
    model_policy_scan_sources || return 1
    echo clean
    return 0
  fi
  case "$action" in
    identity)
      identity="$(jq -er --arg role "$arg" '
        .roles[$role] as $r |
        # A disabled role stays in the policy but resolves to nothing, so dispatch refuses it.
        if $r.disabled == true then error("role disabled")
        elif $r.provider == "codex" then "codex:" + $r.model + ":" + $r.effort
        elif $r.provider == "zcode" then "zcode:" + $r.model + ":" + $r.effort
        elif $r.provider == "claude" then "claude:" + $r.model + ":" + $r.effort
        elif $r.provider == "web-advisor-provider" then "web:" + $r.model
        elif $role == "advisor" and $r.provider == "subagent" then "subagent:" + $r.model
        else error("unsupported role provider") end
      ' <<< "$effective_policy")" || return 1
      selected_model="${identity#*:}"
      [[ "$identity" == web:* || "$identity" == subagent:* ]] || selected_model="${selected_model%:*}"
      if [[ "$identity" == subagent:* ]]; then
        local target_policy="${MODEL_POLICY_DEFAULT_REFUSED:-$MODEL_POLICY_DEFAULT}"
        [[ -s "$MODEL_POLICY_FILE" && "$MODEL_POLICY_FILE" -ef "$AGENT_HOME/model-policy.json" ]] || return 1
        [[ ! "$target_policy" -ef "${MODEL_POLICY_ENGINE_DEFAULT:-}" ]] || target_policy=''
        python3 -I "${BASH_SOURCE[0]%/*}/../advisor-subagent.py" authorize "$identity" "$MODEL_POLICY_FILE" "$target_policy" || return 1
      fi
      model_policy_sources_allow_role "$selected_model" "$arg" "$effective_policy" || return 1
      printf '%s\n' "$identity"
      ;;
    fallback-identity)
      identity="$(jq -er --argjson defaults "$default_json" --arg role "$arg" '
        .roles[$role] as $r |
        ($r.fallback_model // $defaults.roles[$role].fallback_model // empty) as $model |
        if $r.disabled == true or $r.fallback_disabled == true or $r.provider != "codex" or $model == "" then error("fallback model unavailable")
        else "codex:" + $model + ":" + $r.effort end
      ' <<< "$effective_policy")" || return 1
      selected_model="${identity#*:}"
      model_policy_sources_allow_role "${selected_model%:*}" "$arg" "$effective_policy" || return 1
      printf '%s\n' "$identity"
      ;;
    dispatch-identity)
      identity="$(model_policy identity "$arg")" || return $?
      primary_identity="$identity"
      if [ -n "$field" ] && [ "$field" != "$identity" ]; then
        fallback="$(jq -r --arg role "$arg" 'if .roles[$role].fallback_disabled == true then empty else .roles[$role].fallback_identity // empty end' <<< "$effective_policy")"
        [ -n "$fallback" ] || fallback="$(model_policy fallback-identity "$arg" 2>/dev/null || true)"
        [ -n "$fallback" ] && [ "$field" = "$fallback" ] || return 64
        identity="$field"
      fi
      if [ "$identity" = "$primary_identity" ] && [[ "$identity" == codex:* ]] \
        && codex_model_capacity_held "$identity"; then
        fallback="$(jq -r --arg role "$arg" 'if .roles[$role].fallback_disabled == true then empty else .roles[$role].fallback_identity // empty end' <<< "$effective_policy")"
        [ -n "$fallback" ] || fallback="$(model_policy fallback-identity "$arg" 2>/dev/null || true)"
        if [ -n "$fallback" ] && model_policy_identity_is_allowed "$fallback" \
          && ! codex_model_capacity_held "$fallback"; then
          identity="$fallback"
        elif jq -e --arg role "$arg" '.roles[$role].fallback_disabled == true' <<< "$effective_policy" >/dev/null; then
          return 75
        fi
      fi
      if [[ "$identity" != "$primary_identity" ]]; then
        selected_model="${identity#*:}"
        model_policy_sources_allow_role "${selected_model%:*}" "$arg" "$effective_policy" || return 1
      fi
      printf '%s\n' "$identity"
      ;;
    tier)
      jq -r --arg role "$arg" '
        (if .roles[$role] != null then .roles[$role]
         else [.roles[] | select(.provider == "codex" and ("codex:" + .model + ":" + .effort) == $role)][0] // {}
         end) | .service_tier // empty
      ' <<< "$effective_policy"
      ;;
    resolve)
      [[ "$field" =~ ^AGENT_MODEL([A-Z0-9_]*)$ ]] || { echo "model_policy: invalid override name" >&2; return 64; }
      override="${!field:-}"
      if [ -n "$override" ]; then
        model_policy_require_role_identity "$arg" "$override" || return $?
        printf '%s\n' "$override"
      else
        model_policy identity "$arg"
      fi
      ;;
    step-role)
      jq -er --arg step "$arg" '.escalation.steps[] | select(.name == $step) | .role' <<< "$effective_policy"
      ;;
    transition)
      jq -er --arg step "$arg" --arg event "$field" '.escalation.steps[] | select(.name == $step) | .[$event]' <<< "$effective_policy"
      ;;
    initial-step)
      jq -er '.escalation.initial_step' <<< "$effective_policy"
      ;;
    state-identity)
      local issue="$arg" unit="${field:-implement}" step role state
      state="$(state_read "$issue")"
      if [ "$(jq -r '.model_policy.unit // (if .model_policy.step then "implement" else empty end)' <<< "$state")" != "$unit" ]; then
        step="$(model_policy initial-step)"
      else
        step="$(jq -r '.model_policy.step // empty' <<< "$state")"
        step="${step:-$(model_policy initial-step)}"
      fi
      role="$(model_policy step-role "$step")" || return 1
      model_policy identity "$role"
      ;;
    dispatch-state-identity)
      local issue="$arg" unit="${field:-implement}" step role state active_role active_identity primary fallback fallback_model_identity
      state="$(state_read "$issue")"
      if [ "$(jq -r '.model_policy.unit // (if .model_policy.step then "implement" else empty end)' <<< "$state")" != "$unit" ]; then
        step="$(model_policy initial-step)"
      else
        step="$(jq -r '.model_policy.step // empty' <<< "$state")"
        step="${step:-$(model_policy initial-step)}"
      fi
      role="$(model_policy step-role "$step")" || return 1
      primary="$(model_policy identity "$role")" || return 1
      active_role="$(jq -r '.model_policy.active.role // empty' <<< "$state")"
      active_identity="$(jq -r '.model_policy.active.identity // empty' <<< "$state")"
      fallback="$(jq -r --arg role "$role" 'if .roles[$role].fallback_disabled == true then empty else .roles[$role].fallback_identity // empty end' <<< "$effective_policy")"
      fallback_model_identity="$(model_policy fallback-identity "$role" 2>/dev/null || true)"
      if [ "$active_role" = "$role" ] && [[ "$active_identity" == "$primary" \
        || ( -n "$fallback" && "$active_identity" == "$fallback" ) \
        || ( -n "$fallback_model_identity" && "$active_identity" == "$fallback_model_identity" ) ]]; then
        printf '%s\n' "$active_identity"
      else
        model_policy dispatch-identity "$role"
      fi
      ;;
    live)
      local forbidden_words allowed_identities pipeline_worktrees pipeline_settings legacy_settings policy_age
      forbidden_words="$(jq -r '.forbidden | join(",")' <<< "$effective_policy")"
      allowed_identities="$(jq -nr --argjson live "$effective_policy" --argjson defaults "$default_json" '
        [$live.roles[], $defaults.roles[]]
          | map(select(.provider == "codex")
            | [.model + ":" + .effort]
              + (if .fallback_model then [.fallback_model + ":" + .effort] else [] end))
          | flatten | unique | join(",")
      ')"
      pipeline_worktrees="${ZF_WORKTREE_ROOT:-${HOME:?HOME is not set}/wt}/"
      # Dispatchers pass the resolved settings file; runs started from the legacy engine path still count.
      legacy_settings="${ZF_ENGINE_LIVE:-$AGENT_HOME/checkout/engine}/prompts/agent-settings.json"
      pipeline_settings="$(zf_config_file prompts/agent-settings.json 2>/dev/null || true)"
      [[ -n "$pipeline_settings" ]] || pipeline_settings="$legacy_settings"
      # A Codex run older than the live policy file was dispatched under an earlier policy; judging it
      # by today's roles turned 4 in-flight agents BROKEN for hours after a role change (2026-09-30).
      # Forbidden names still apply to it.
      policy_age=$(( $(date +%s) - $(stat -c %Y "$(if [[ -s "$MODEL_POLICY_FILE" ]]; then printf %s "$MODEL_POLICY_FILE"; else printf %s "$MODEL_POLICY_DEFAULT"; fi)") ))
      ps -ww -eo etime=,comm=,args= | awk -v forbidden_words="$forbidden_words" \
        -v allowed_identities="$allowed_identities" -v policy_age="$policy_age" \
        -v worktrees="$pipeline_worktrees" -v settings="$pipeline_settings" -v legacy_settings="$legacy_settings" '
        BEGIN {
          bad = 0
          forbidden_count = split(forbidden_words, forbidden, ",")
          allowed_count = split(allowed_identities, allowed, ",")
        }
        function basename(value) { sub(/^.*\//, "", value); return tolower(value) }
        function elapsed_seconds(value, parts, count) {
          count = split(value, parts, /[-:]/)
          if (value ~ /-/) return parts[1] * 86400 + parts[2] * 3600 + parts[3] * 60 + parts[4]
          return count == 3 ? parts[1] * 3600 + parts[2] * 60 + parts[3] : count == 2 ? parts[1] * 60 + parts[2] : value + 0
        }
        # Whole-token match: a substring test flagged package paths such as
        # example-admin and turned model-policy BROKEN on ordinary runs.
        function prohibited(value, i, word) {
          value = tolower(value)
          for (i = 1; i <= forbidden_count; i++) {
            word = tolower(forbidden[i])
            if (word == "") continue
            gsub(/\./, "\\.", word)
            if (value ~ ("(^|[^a-z0-9])" word "([^a-z0-9]|$)")) return 1
          }
          return 0
        }
        function allowed_identity(model, effort, i, identity) {
          identity = tolower(model ":" effort); for (i = 1; i <= allowed_count; i++) if (identity == tolower(allowed[i])) return 1
          return 0
        }
        {
          predates_policy = (elapsed_seconds($1) > policy_age + 0)
          $1 = ""
          $0 = $0
          has_forbidden_executable = 0
          has_codex_exec = 0
          in_pipeline_worktree = 0
          uses_pipeline_settings = 0
          model = ""
          effort = ""
          process = basename($1)
          argv0 = basename($2)
          if (prohibited(process) || prohibited(argv0)) has_forbidden_executable = 1
          if ((process == "codex" || argv0 == "codex") && $3 == "exec") has_codex_exec = 1
          for (i = 1; i < NF; i++) {
            if ($i == "--settings" && (index($(i + 1), settings) == 1 || index($(i + 1), legacy_settings) == 1)) uses_pipeline_settings = 1
            if ($i == "--cd" && index($(i + 1), worktrees) == 1) in_pipeline_worktree = 1
            if (index($i, "--cd=") == 1 && index(substr($i, 6), worktrees) == 1) in_pipeline_worktree = 1
            if (index($i, worktrees) == 1) in_pipeline_worktree = 1
            if ($i == "-m" || $i == "--model") {
              model = tolower($(i + 1))
            }
            if ($i ~ /^--model=/) {
              model = tolower(substr($i, 9))
            }
            if (($i == "-c" || $i == "--config") && $(i + 1) ~ /^model_reasoning_effort=/) {
              effort = tolower($(i + 1))
              sub(/^model_reasoning_effort=/, "", effort)
              gsub(/^[\047\042]|[\047\042]$/, "", effort)
            }
            if ($i ~ /^model_reasoning_effort=/) {
              effort = tolower($i)
              sub(/^model_reasoning_effort=/, "", effort)
              gsub(/^[\047\042]|[\047\042]$/, "", effort)
            }
          }
          if (has_forbidden_executable && (uses_pipeline_settings || in_pipeline_worktree)) bad = 1
          if (has_codex_exec && in_pipeline_worktree && (model == "" || prohibited(model))) bad = 1
          if (has_codex_exec && in_pipeline_worktree && !predates_policy && (effort == "" || !allowed_identity(model, effort))) bad = 1
        }
        END { exit bad }
      ' || { echo forbidden; return 1; }
      echo clean
      ;;
    *)
      echo "model_policy: unsupported operation" >&2
      return 64
      ;;
  esac
}

model_policy_scan_sources() {
  local script_dir file source process_name target_text selection word model scan_detail
  local default_json
  local expected_id blocked_family approved_filter approved_sanitized_filter approved_policy_input legacy_policy_input expanded_approved_policy_input assertion incident_guards_file rulings_file
  local -a forbidden_words role_models forbidden_patterns role_patterns
  if [[ "${ZF_CHECK_RULINGS_POLICY_SOURCE_SCAN_VERIFIED:-0}" == 1 ]]; then return 0; fi
  script_dir="$(dirname -- "$MODEL_POLICY_DEFAULT")"
  if [[ -n "$ZF_CONFIG_ROOT" && "$MODEL_POLICY_DEFAULT" == "$ZF_CONFIG_ROOT/"* ]]; then
    # Config is data-only; keep scanning executable sources from the engine.
    script_dir="$_AGENT_LIB_DIR"
  fi
  incident_guards_file="$(zf_config_file state/incident-guards.json 2>/dev/null || true)"
  rulings_file="$(zf_config_file state/rulings.json 2>/dev/null || true)"
  default_json="$(model_policy_default_json)" || return 1
  mapfile -t forbidden_words < <(jq -r '.forbidden[]' <<< "$default_json")
  mapfile -t role_models < <(jq -r '.roles[].model' <<< "$default_json")
  for word in "${forbidden_words[@]}"; do forbidden_patterns+=( -e "$word" ); done
  for model in "${role_models[@]}"; do role_patterns+=( -e "$model" ); done
  while IFS= read -r -d '' file; do
    [[ "$file" == "$MODEL_POLICY_DEFAULT" || "$file" == "$script_dir/model-policy.default.json" || "$file" == *.test.* || "${file##*/}" == test-* || "$file" == *-test.* ]] && continue
    if [[ "$file" == "$rulings_file" || "$file" == "$script_dir/state/rulings.json" ]]; then
      # Keep each switch and argv intact. Only the one exact repository jq assertion is eligible for masking.
      source=""
      expected_id='gpt-6-luna'
      blocked_family='sol'
      approved_filter=".roles.work.provider == \"codex\" and .roles.work.model == \"$expected_id\" and .roles.work.effort == \"max\" and (.roles.work | (has(\"fallback_identity\") | not) and (has(\"fallback_model\") | not)) and .roles.review.provider == \"codex\" and .roles.review.model == \"$expected_id\" and .roles.review.effort == \"max\" and (.roles.review | (has(\"fallback_identity\") | not) and (has(\"fallback_model\") | not)) and .roles.production.provider == \"codex\" and .roles.production.model == \"$expected_id\" and .roles.production.effort == \"high\" and (.roles.production | (has(\"fallback_identity\") | not) and (has(\"fallback_model\") | not)) and (.forbidden | index(\"$blocked_family\")) != null"
      approved_sanitized_filter="$approved_filter"
      assertion=".roles.work.model == \"$expected_id\""
      approved_sanitized_filter="${approved_sanitized_filter//"$assertion"/__approved_policy_assertion__}"
      assertion=".roles.review.model == \"$expected_id\""
      approved_sanitized_filter="${approved_sanitized_filter//"$assertion"/__approved_policy_assertion__}"
      assertion=".roles.production.model == \"$expected_id\""
      approved_sanitized_filter="${approved_sanitized_filter//"$assertion"/__approved_policy_assertion__}"
      assertion="(.forbidden | index(\"$blocked_family\")) != null"
      approved_sanitized_filter="${approved_sanitized_filter//"$assertion"/__approved_policy_assertion__}"
      # This file has hundreds of switches. Extract all command strings in one jq
      # pass instead of starting multiple jq processes for every switch on each
      # HEALTH sample. Preserve the exact approved assertion exception.
      if [[ "$MODEL_POLICY_DEFAULT" == "$REPO_DIR/"* ]]; then
        approved_policy_input="\${REPO_DIR}/${MODEL_POLICY_DEFAULT#"$REPO_DIR"/}"
      else
        approved_policy_input="\${REPO_DIR}/$ZF_PACK_REL/model-policy.default.json"
      fi
      legacy_policy_input="\${REPO_DIR}/$ZF_PACK_REL/model-policy.default.json"
      expanded_approved_policy_input="${approved_policy_input//'${REPO_DIR}'/$REPO_DIR}"
      [[ "$expanded_approved_policy_input" == "$MODEL_POLICY_DEFAULT" ]] || approved_policy_input=""
      while IFS= read -r -d '' target_text; do
        source+="$target_text"$'\n'
      done < <(jq -j --arg filter "$approved_filter" --arg input "$approved_policy_input" --arg legacy_input "$legacy_policy_input" \
        --arg sanitized_filter "$approved_sanitized_filter" '
        def emit: if type == "string" then ., "\u0000" else empty end;
        .rulings[]? | .switches[]? as $switch
        | if $switch.kind == "command" and $switch.scope == "repository"
             and $switch.expected == "exit:0"
             and ($switch | (has("per_tick_target") | not) and (has("per_tick_scope") | not))
             and ($switch.target | type == "array" and length == 4 and all(.[]; type == "string"))
             and $switch.target[0] == "jq" and $switch.target[1] == "-e"
             and $switch.target[2] == $filter
             and ($switch.target[3] == $input or $switch.target[3] == $legacy_input)
          then [$switch.target[0], $switch.target[1], $sanitized_filter, $switch.target[3]][]
          else [$switch.target?, $switch.per_tick_target?][]
            | if type == "array" then .[]? else . end
          end
        | emit
      ' "$file")
      source="$(sed -E 's/\.claude([^[:alnum:]_]|$)/ /Ig' <<< "$source")"
      selection="$source"
    elif [[ "$file" == "$incident_guards_file" || "$file" == "$script_dir/state/incident-guards.json" || "$file" == */state/incident-guards.d/*.json ]]; then
      # Incident records mix prose with machine checks. Only machine-check argv
      # is executable; projecting that field masks all prose, including fields
      # added to the record schema later.
      # An unreadable registry (a duplicate id, a bad fragment) must fail the scan, not read as no commands.
      source="$(zf_incident_guards_read "$file")" || { echo "model_policy: incident guard registry unreadable: $file" >&2; return 1; }
      selection="$(jq -r '.incidents[]?.machine_checks[]?.command[]? | strings' <<< "$source" | sed -E 's/\.claude([^[:alnum:]_]|$)/ /Ig')"
    else
      source="$(sed -E 's/CLAUDE\.md//Ig; s/\.claude([^[:alnum:]_]|$)/ /Ig; s#/tmp/[[:alpha:]]+-[0-9]+# #g; /source=.*CLAUDE/d' "$file" | tr -d '\000')"
      if [[ "$file" == "$script_dir/network-traffic.py" ]]; then
        # `comm` is read-only OS process metadata here, not a model choice.
        # Split token so this scanner does not match its own exception.
        process_name=cla
        process_name+=ude
        source="$(sed -E "s/(comm[[:space:]]+in[[:space:]]*\\([^)]*)([^[:alnum:]_])${process_name}([^[:alnum:]_][^)]*\\))/\\1\\2process-name\\3/g" <<< "$source")"
      fi
      if [[ "$file" == "$script_dir"/fragment-text--*.txt ]]; then
        selection="$source"
      else
        selection="$(grep -Ei '(^|[^[:alnum:]_])(--[[:alnum:]_-]*model([_-]name)?([[:space:]]+|=|[[:punct:]]+[[:space:]]*[,;])|([[:alnum:]_]*_)?model([_-](name|id|provider))?[[:space:]]*[:=])' <<< "$source" || true)"
      fi
    fi
    if [[ ${#forbidden_patterns[@]} -gt 0 ]] \
      && grep -Eiwq "${forbidden_patterns[@]}" <<< "$selection"; then
      scan_detail=""
      for word in "${forbidden_words[@]}"; do
        if grep -Fiwq -- "$word" <<< "$selection"; then scan_detail="$word"; break; fi
      done
      echo "model_policy: forbidden model name '$scan_detail' appears in $file" >&2
      return 1
    fi
    if [[ ${#role_patterns[@]} -gt 0 ]] \
      && grep -Fiwq "${role_patterns[@]}" <<< "$selection"; then
      echo "model_policy: role model is hardcoded in $file" >&2
      return 1
    fi
    if grep -Eiq 'gpt-[0-9][[:alnum:]._-]*|(^|[^[:alnum:]_])(codex|web):[[:alnum:]][[:alnum:]._-]*(:[[:alnum:]_-]+)?([^[:alnum:]_]|$)' <<< "$selection"; then
      echo "model_policy: hardcoded model identity appears in $file" >&2
      return 1
    fi
  # bin/ (the worker launchers luna, terra, worker in a packaged engine) names concrete models on purpose. vendor/pstack/agents is upstream text that the engine never launches.
  done < <(
    find "$script_dir" -type f ! -name '*.test.*' ! -path "$script_dir/bin/*" ! -path "$script_dir/vendor/pstack/agents/*" -print0
    for file in "$rulings_file" "$incident_guards_file"; do
      [[ -n "$file" && "$file" != "$script_dir/"* && -f "$file" ]] && printf '%s\0' "$file"
    done
  )
}

model_policy_identity_allowed() {
  model_policy_identity_is_allowed "$1"
}


implement_model_for_attempt() {
  local issue="${N:-}"
  if [[ "$issue" =~ ^[0-9]+$ ]]; then model_policy dispatch-state-identity "$issue"; else model_policy dispatch-identity work; fi
}

zcode_provider_config_model_matches() {
  local identity="$1" model config_model
  model="${identity#zcode:}"
  model="${model%:*}"
  [ -r "$ZCODE_PROVIDER_CONFIG_FILE" ] || return 1
  config_model="$(jq -er '.config.defaultModelSelection.modelId | strings' "$ZCODE_PROVIDER_CONFIG_FILE" 2>/dev/null || true)"
  [ -n "$config_model" ] && [ "$config_model" = "$model" ]
}

# This is the single family table reader used by both identity selection and
# scheduler dispatch. Adding a model family is one row in model-policy.default.json.
REVIEW_IDENTITY_FAMILY_TABLE_SOURCE=""
REVIEW_IDENTITY_FAMILY_TABLE=""
review_identity_family() {
  local identity="$1" family pattern policy source="${MODEL_POLICY_DEFAULT}:${MODEL_POLICY_FILE:-}" result_var="${2:-}"
  if [[ "$REVIEW_IDENTITY_FAMILY_TABLE_SOURCE" != "$source" ]]; then
    if [[ -s "${MODEL_POLICY_FILE:-}" ]]; then policy="$(model_policy_effective_live_json "$MODEL_POLICY_FILE")" || return 1; else policy="$(model_policy_default_json)" || return 1; fi
    REVIEW_IDENTITY_FAMILY_TABLE="$(jq -r '.model_families | to_entries[] as $entry | $entry.value[] | "\($entry.key)\t\(.)"' <<<"$policy" 2>/dev/null)" || return 1; REVIEW_IDENTITY_FAMILY_TABLE_SOURCE="$source"
  fi
  while IFS=$'\t' read -r family pattern; do
    [[ -n "$family" && -n "$pattern" ]] || continue
    case "$identity" in
      $pattern)
        if [[ -n "$result_var" ]]; then
          [[ "$result_var" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || return 64
          printf -v "$result_var" '%s' "$family"
        else
          printf '%s\n' "$family"
        fi
        return 0
        ;;
    esac
  done <<< "$REVIEW_IDENTITY_FAMILY_TABLE"
  return 1
}

review_identity_unavailable_reason() {
  local identity="$1" role="${2:-review}" provider model family marker_reason
  provider="${identity%%:*}"; model="${identity#*:}"; model="${model%:*}"
  family="$(review_identity_family "$identity" 2>/dev/null || echo unknown)"
  model_policy_model_allowed_for_role "$model" "$role" || { echo 'policy refused'; return 0; }
  if [[ "$provider" == claude ]] && marker_reason="$(quota_marker_blocks claude review 2>/dev/null)"; then [[ "$marker_reason" == claude.week_stop:* ]] && echo 'claude week-stop' || echo 'claude hold'; return 0; fi
  if [[ "$provider" == claude ]] && ! command -v claude >/dev/null 2>&1; then echo 'claude cli missing'; return 0; fi
  if declare -F cooling >/dev/null 2>&1 && cooling "$provider"; then echo "$family hold"; return 0; fi
  case "$provider" in
    codex)
      if codex_quota_exhausted "$identity"; then echo 'codex hold'
      elif ! codex_probe_ok; then echo 'codex probe missing'
      elif ! command -v codex >/dev/null 2>&1; then echo 'codex cli missing'
      else echo 'codex unavailable'; fi
      ;;
    zcode)
      if ! zcode_review_open; then echo 'glm hold'
      elif ! zf_zcode_bin_argv >/dev/null 2>&1; then echo 'glm cli missing'
      elif ! zcode_provider_config_model_matches "$identity"; then echo 'glm config mismatch'
      else echo 'glm unavailable'; fi
      ;;
    claude)
      echo 'claude unavailable'
      ;;
    *) echo 'unknown provider' ;;
  esac
}

review_identity_available() {
  local identity="$1" role="${2:-review}" provider family model
  provider="${identity%%:*}"
  family="$(review_identity_family "$identity" 2>/dev/null || true)"
  [[ -n "$family" ]] || return 1
  model="${identity#*:}"; model="${model%:*}"
  model_policy_model_allowed_for_role "$model" "$role" || return 1
  if declare -F cooling >/dev/null 2>&1 && cooling "$provider"; then return 1; fi
  case "$provider" in
    codex)
      if codex_quota_exhausted "$identity" && quota_marker_blocks codex review >/dev/null; then codex_credits_review_open "${3:-}" || return 1; fi
      codex_probe_ok || return 1
      command -v codex >/dev/null 2>&1
      ;;
    zcode)
      zcode_review_open || return 1
      zf_zcode_bin_argv >/dev/null 2>&1 || return 1
      zcode_provider_config_model_matches "$identity"
      ;;
    claude) ! quota_marker_blocks claude review >/dev/null && command -v claude >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

review_cross_identity_for() {
  local author_identity="$1" codex_identity glm_identity author_family
  if (( $# >= 3 )); then
    codex_identity="$2"; glm_identity="$3"
  else
    codex_identity="$(model_policy identity work 2>/dev/null || true)"
    glm_identity="$(model_policy identity review 2>/dev/null || true)"
  fi
  author_family="$(review_identity_family "$author_identity" 2>/dev/null || true)"
  case "$author_family" in
    codex) [[ -n "$glm_identity" ]] && printf '%s\n' "$glm_identity" ;;
    glm) [[ -n "$codex_identity" ]] && printf '%s\n' "$codex_identity" ;;
    claude)
      if [[ -n "$glm_identity" ]]; then printf '%s\n' "$glm_identity"
      elif [[ -n "$codex_identity" ]]; then printf '%s\n' "$codex_identity"; fi
      ;;
    *) return 1 ;;
  esac
}

record_review_provider_fallback() {
  local issue="$1" wanted="$2" used="$3" reason="$4" wanted_json used_json reason_json reason_file
  wanted_json="$(jq -cn --arg value "$wanted" '$value')" || return 1
  used_json="$(jq -cn --arg value "$used" '$value')" || return 1
  reason_file="$(jq_arg_file "$reason")" || return 1
  reason_json="$(jq -cn --rawfile value "$reason_file" '$value')" || { rm -f "$reason_file"; return 1; }
  rm -f "$reason_file"
  state_merge "$issue" ".review_provider_fallback = {at:(now|todate),wanted:$wanted_json,used:$used_json,reason:$reason_json} | .review_provider_fallback_history = ((.review_provider_fallback_history // []) + [.review_provider_fallback]) | .review_provider_fallback_history |= .[-5:]" >/dev/null
}

review_family_log() {
  if declare -F say >/dev/null 2>&1; then say "$1"; else echo "$1" >&2; fi
}

review_same_family_model_allowed() {
  local author="$1" reviewer="$2" author_family reviewer_family author_model reviewer_model
  author_family="$(review_identity_family "$author" 2>/dev/null || true)"
  reviewer_family="$(review_identity_family "$reviewer" 2>/dev/null || true)"
  [[ -n "$author_family" && "$reviewer_family" == "$author_family" ]] || return 1
  author_model="${author#*:}"; author_model="${author_model%:*}"
  reviewer_model="${reviewer#*:}"; reviewer_model="${reviewer_model%:*}"
  [[ -n "$author_model" && -n "$reviewer_model" && "$reviewer_model" != "$author_model" ]]
}

review_model_for_implementer() {
  local issue="$1" author_identity="$2" codex_identity="${3-}" glm_identity="${4-}" sonnet_identity="${5-}" unit="${6:-unknown}"
  local allow_same_family="${7:-false}" author_family cross candidate candidate_family candidate_role unavailable_reason candidate_model primary_reason=""
  local -a candidates=()
  author_family="$(review_identity_family "$author_identity" 2>/dev/null || true)"
  if (( $# >= 5 )); then
    cross="$(review_cross_identity_for "$author_identity" "$codex_identity" "$glm_identity" 2>/dev/null || true)"
  else
    cross="$(review_cross_identity_for "$author_identity" 2>/dev/null || true)"
  fi
  [[ -z "$cross" ]] || candidates+=("$cross")
  # A Claude-authored head is unusual and cannot use Sonnet. Try the other
  # configured independent family after the preferred family for resilience.
  if [[ "$author_family" == claude ]]; then
    local second=""
    case "$(review_identity_family "$cross" 2>/dev/null || true)" in
      glm) second="$codex_identity" ;;
      codex) second="$glm_identity" ;;
      *) second="$codex_identity" ;;
    esac
    [[ -z "$second" || "$second" == "$cross" ]] || candidates+=("$second")
  fi
  [[ -z "$sonnet_identity" ]] || candidates+=("$sonnet_identity")
  if routing_configured; then
    mapfile -t candidates < <(routing_review_candidates "$author_family" "$codex_identity" "$glm_identity" "$sonnet_identity")
    if [[ "$allow_same_family" == true ]]; then
      local same_candidate
      for same_candidate in "$codex_identity" "$glm_identity" "$sonnet_identity"; do
        [[ "$(review_identity_family "$same_candidate" 2>/dev/null || true)" == "$author_family" ]] && candidates+=("$same_candidate")
      done
    fi
  fi

  for candidate in "${candidates[@]}"; do
    [[ -n "$candidate" ]] || continue
    candidate_model=""
    candidate_family="$(review_identity_family "$candidate" 2>/dev/null || true)"
    if [[ -z "$candidate_family" ]]; then
      review_family_log "review-family refused unit=$unit author=${author_family:-unknown} reviewer=${candidate_family:-unknown} reason=same-family-or-unknown"
      continue
    fi
    candidate_role=review
    if [[ "$candidate_family" == "$author_family" ]]; then
      if [[ "$allow_same_family" == true ]] && review_same_family_model_allowed "$author_identity" "$candidate"; then
        candidate_role=unit-review-same-family
      else
        review_family_log "review-family refused unit=$unit author=${author_family:-unknown} reviewer=$candidate_family reason=same-family-or-unknown"
        continue
      fi
    fi
    if [[ "$candidate_family" == claude && "$candidate_family" != "$author_family" ]]; then
      candidate_role=review_fallback
      candidate_model="${candidate#*:}"; candidate_model="${candidate_model%:*}"
      if [[ ! "$candidate_model" =~ ^claude-(haiku|sonnet)- ]]; then
        review_family_log "review-family refused unit=$unit author=$author_family reviewer=claude reason=fallback-must-be-claude-tier-and-cross-family"
        continue
      fi
    fi
    if review_identity_available "$candidate" "$candidate_role" "$author_family"; then
      review_family_candidate_selected "$candidate_role" "$issue" "$unit" "$author_family" "${candidate_model:-}" "${primary_reason:-}" "$candidate"
      printf '%s\n' "$candidate"
      return 0
    fi
    unavailable_reason="$(review_identity_unavailable_reason "$candidate" "$candidate_role")"
    [[ "$candidate_role" == review_fallback ]] || primary_reason="$unavailable_reason"
  done
  return 75
}


# resolve_guarded_reviewer <identity> [fallback] -> a policy-approved identity.
resolve_guarded_reviewer() {
  local id="$1" fallback="${2:-$(model_policy identity work)}"
  model_policy_identity_allowed "$fallback" || fallback="$(model_policy identity work)"
  model_policy_identity_allowed "$id" || { echo "$fallback"; return 0; }
  case "$id" in
    codex:*)
      if [ ! -f "$CODEX_PROBE_MARKER" ]; then
        echo "guarded reviewer $id requested but $CODEX_PROBE_MARKER is absent -- engine/probe-codex-sandbox.sh has not passed on this box; using $fallback" >&2
        echo "$fallback"
      elif codex_quota_exhausted; then
        # 2026-09-17: a second, different reason to refuse the same identity.
        # The probe gate above is about safety and is unchanged. This one is
        # availability: while the Codex account-wide usage-limit window is
        # open, dispatching a Codex reviewer buys a guaranteed refusal, and
        # each refusal that reaches run-advisor.sh's ladder end writes the
        # PAUSE file and stops the WHOLE pipeline for an hour -- so one
        # provider outage was idling unrelated issue work too.
        echo "guarded reviewer $id requested but the Codex quota window is closed until $(date -d "@$(cat "$CODEX_EXHAUSTED_MARKER_FILE" 2>/dev/null || echo 0)" '+%H:%M:%S' 2>/dev/null) -- using $fallback" >&2
        echo "$fallback"
      else
        echo "$id"
      fi
      ;;
    *) echo "$id" ;;
  esac
}
