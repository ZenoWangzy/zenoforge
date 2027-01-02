#!/usr/bin/env bash
# Read advisor settings as data from the target config overlay.

_ADVISOR_CONFIG_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$_ADVISOR_CONFIG_DIR/config.sh"

advisor_config_value() {
  local filter="$1" fallback="$2" config value
  config="$(zf_config_file night.json || true)"
  [[ -n "$config" ]] || { printf '%s\n' "$fallback"; return 0; }
  value="$(jq -er "$filter | select(type == \"string\" and length > 0)" "$config" 2>/dev/null || true)"
  printf '%s\n' "${value:-$fallback}"
}

advisor_prompt_file() {
  local kind="$1" default path
  case "$kind" in
    single) default=prompts/advisor.md ;;
    batch) default=prompts/advisor-batch.md ;;
    *) return 2 ;;
  esac
  path="$(advisor_config_value ".advisor.prompts.$kind" "$default")"
  zf_config_file "$path"
}

advisor_schema_file() {
  local kind="$1" default path
  case "$kind" in
    single) default=prompts/advisor.schema.json ;;
    *) return 2 ;;
  esac
  path="$(advisor_config_value ".advisor.schemas.$kind" "$default")"
  zf_config_file "$path"
}

advisor_queue_label() {
  advisor_config_value '.advisor.labels.queue // .advisor.queue' 'needs-advisor'
}

advisor_priority_label() {
  advisor_config_value '.advisor.labels.priority' 'priority:top'
}

advisor_role_disabled_by_engine_default() {
  local engine_default="${MODEL_POLICY_ENGINE_DEFAULT:-$_ADVISOR_CONFIG_DIR/model-policy.default.json}"
  local target_default="${MODEL_POLICY_DEFAULT:-}" default_json
  [[ -r "$engine_default" ]] || return 1
  jq -e '.roles.advisor.disabled == true' "$engine_default" >/dev/null 2>&1 || return 1
  if [[ -n "$target_default" && -r "$target_default" ]] && [[ ! "$target_default" -ef "$engine_default" ]] \
    && jq -e '.roles.advisor.disabled == true' "$target_default" >/dev/null 2>&1; then
    return 1
  fi
  declare -F model_policy_default_json >/dev/null || return 1
  default_json="$(model_policy_default_json 2>/dev/null)" || return 1
  jq -e '.roles.advisor.disabled == true' <<< "$default_json" >/dev/null 2>&1
}

advisor_provider_ready() {
  local config provider identity
  config="$(zf_config_file night.json || true)"
  if [[ -n "$config" ]] && ! jq -e 'type == "object" and (.advisor? == null or (.advisor | type == "object"))' \
    "$config" >/dev/null 2>&1; then
    echo 'skip: advisor policy is invalid (night.json advisor settings)' >&2
    return 1
  fi
  ADVISOR_SUBAGENT_ID=''
  provider=''
  if [[ -n "$config" ]] && jq -e '(.advisor? // {}) | has("provider")' "$config" >/dev/null 2>&1; then
    provider="$(jq -r '.advisor.provider // empty | strings' "$config" 2>/dev/null || true)"
    if [[ "$provider" != web-advisor-provider && !( "$provider" == subagent && "${1:-}" == single ) && !( "$provider" == codex && "${1:-}" == batch ) ]]; then
      echo 'skip: advisor provider is not configured for this engine' >&2
      return 1
    fi
  fi
  identity="$(model_policy identity advisor 2>&1)" || {
    case "$identity" in
      *'policy is invalid'*)
        echo 'skip: advisor model policy is invalid' >&2
        ;;
      *'role disabled'*)
        if advisor_role_disabled_by_engine_default; then
          echo 'skip: advisor role is disabled by the engine default' >&2
        else
          echo 'skip: advisor role is disabled by the target model policy' >&2
        fi
        ;;
      *)
        echo 'skip: advisor provider is not configured for this engine' >&2
        ;;
    esac
    return 1
  }
  if [[ "$provider" == subagent ]]; then
    [[ "$identity" == subagent:* ]] || { echo 'skip: advisor identity mismatch' >&2; return 1; }
    ADVISOR_SUBAGENT_ID="$identity"
    return 0
  fi
  if [[ "${1:-}" == batch && "$identity" == codex:* && ( -z "$provider" || "$provider" == codex ) ]]; then
    return 0
  fi
  if [[ "$identity" != web:* || "$provider" == codex ]]; then
    echo 'skip: advisor provider does not match the configured advisor role' >&2
    return 1
  fi
  return 0
}
