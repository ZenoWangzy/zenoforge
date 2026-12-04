#!/usr/bin/env bash
# Sourced by roadmap.sh (kept apart: roadmap.sh sits at the 800-line size-ratchet cap).
# roadmap_body_check_refuse <body-file> <label>... -> rc 0 to create; rc 1 with the check's output on stderr to refuse.
# Rule: ready-for-agent feature bodies pass the baseline before night.json `roadmap.body_check_command` (target,
# then pack, then engine) runs; bug/hotfix/engine/pipeline-system tickets stay exempt. No target setting skips the hook.
roadmap_body_check_is_relative_path() {
  local value="$1" segment
  local -a segments
  value="${value#\`}"; value="${value%\`}"
  while [[ "$value" == ./* ]]; do value="${value#./}"; done
  [[ -n "$value" && "$value" != /* && "$value" != ../* && "$value" != *://* ]] || return 1
  [[ "$value" != *[[:space:]]* && "$value" != *'`'* ]] || return 1
  [[ "$value" == */* || "$value" == *.* ]] || return 1
  IFS=/ read -r -a segments <<< "$value"
  for segment in "${segments[@]}"; do
    [[ -n "$segment" && "$segment" != . && "$segment" != .. ]] || return 1
  done
}

roadmap_body_check_baseline_refuse() {
  local body_file="$1" line section="" candidate
  local has_what=0 has_paths=0 has_acceptance=0 has_path=0 has_checklist=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*##[[:space:]]+What[[:space:]]+to[[:space:]]+build[[:space:]]*$ ]]; then
      has_what=1; section='what'; continue
    fi
    if [[ "$line" =~ ^[[:space:]]*##[[:space:]]+Paths[[:space:]]*$ ]]; then
      has_paths=1; section='paths'; continue
    fi
    if [[ "$line" =~ ^[[:space:]]*##[[:space:]]+Acceptance[[:space:]]+criteria[[:space:]]*$ ]]; then
      has_acceptance=1; section='acceptance'; continue
    fi
    if [[ "$line" =~ ^[[:space:]]*##[[:space:]]+ ]]; then
      section=""
      continue
    fi
    if [[ "$section" == acceptance && "$line" =~ ^[[:space:]]*[-+*][[:space:]]+\[[[:space:]xX]\][[:space:]]+[^[:space:]] ]]; then
      has_checklist=1
      continue
    fi
    if [[ "$section" == paths ]]; then
      candidate="${line#"${line%%[![:space:]]*}"}"
      if [[ "$candidate" =~ ^[-+*][[:space:]]+(.+)$ ]]; then candidate="${BASH_REMATCH[1]}"; fi
      if [[ "$candidate" =~ ^[0-9]+\.[[:space:]]+(.+)$ ]]; then candidate="${BASH_REMATCH[1]}"; fi
      if [[ "$candidate" == \`* ]]; then
        candidate="${candidate#\`}"; candidate="${candidate%%\`*}"
      else
        candidate="${candidate%%[[:space:]]*}"
      fi
      if roadmap_body_check_is_relative_path "$candidate"; then has_path=1; fi
    fi
  done < "$body_file"
  if [[ "$has_what" != 1 ]]; then
    echo 'roadmap: refusing to create issue; missing required section: ## What to build' >&2
    return 1
  fi
  if [[ "$has_paths" != 1 ]]; then
    echo 'roadmap: refusing to create issue; missing required section: ## Paths' >&2
    return 1
  fi
  if [[ "$has_acceptance" != 1 ]]; then
    echo 'roadmap: refusing to create issue; missing required section: ## Acceptance criteria' >&2
    return 1
  fi
  if [[ "$has_path" != 1 ]]; then
    echo 'roadmap: refusing to create issue; missing repository-relative path in ## Paths' >&2
    return 1
  fi
  if [[ "$has_checklist" != 1 ]]; then
    echo 'roadmap: refusing to create issue; missing checklist row in ## Acceptance criteria' >&2
    return 1
  fi
}

roadmap_body_check_refuse() {
  local body_file="$1" night_config_file check_cmd check_out label is_feature=0
  shift
  for label in "$@"; do
    case "$label" in
      ready-for-agent) is_feature=1 ;;
      bug|hotfix|engine|pipeline-system) return 0 ;; # pipeline-system: engine incidents, not feature tickets (597)
    esac
  done
  [[ "$is_feature" == 1 ]] || return 0
  roadmap_body_check_baseline_refuse "$body_file" || return 1
  declare -F zf_config_file >/dev/null || { echo 'roadmap: refusing to create issue; zf_config_file is undefined' >&2; return 1; }
  night_config_file="$(zf_config_file night.json 2>/dev/null || true)"
  [[ -n "$night_config_file" && -f "$night_config_file" ]] || return 0
  check_cmd="$(jq -r '.roadmap.body_check_command // ""' "$night_config_file")" || {
    echo "roadmap: refusing to create issue; $night_config_file is not readable JSON" >&2
    return 1
  }
  [[ -n "$check_cmd" ]] || return 0
  if ! check_out="$(bash -c "$check_cmd \"\$1\"" roadmap-body-check "$body_file" 2>&1)"; then
    [[ -z "$check_out" ]] || printf '%s\n' "$check_out" >&2
    echo 'roadmap: refusing to create issue; roadmap.body_check_command rejected the ticket body' >&2
    return 1
  fi
}
