#!/usr/bin/env bash
dispatch_load_exceeded() {
  local load_1m="${1:-}" processors="${2:-}" \
    limit_multiple="${3:-${AGENT_DISPATCH_LOAD_LIMIT_MULTIPLIER:-2}}" reject_at_limit="${4:-0}"
  [[ "$load_1m" =~ ^[0-9]+([.][0-9]+)?$ \
    && "$processors" =~ ^[1-9][0-9]*$ \
    && "$limit_multiple" =~ ^[1-9][0-9]*$ \
    && "$reject_at_limit" =~ ^[01]$ ]] || return 2
  LC_ALL=C awk -v load_value="$load_1m" -v processors="$processors" \
    -v limit_multiple="$limit_multiple" -v reject_at_limit="$reject_at_limit" \
    'BEGIN {
      limit = limit_multiple * processors
      exit !(reject_at_limit == 1 ? load_value >= limit : load_value > limit)
    }'
}

if ! declare -F hand_priority_state_file >/dev/null 2>&1; then
  hand_priority_state_file() {
    local candidate relative_path=state/hand-priority.json config_file
    [[ -n "${HAND_PRIORITY_STATE:-}" ]] && { printf '%s\n' "$HAND_PRIORITY_STATE"; return 0; }
    if declare -F zf_config_file >/dev/null 2>&1 && candidate="$(zf_config_file "$relative_path")"; then
      printf '%s\n' "$candidate"
      return 0
    fi
    config_file="$(dirname -- "${BASH_SOURCE[0]}")/config.sh"
    if [[ -r "$config_file" ]]; then
      ( source "$config_file" && hand_priority_state_file )
      return
    fi
    printf '%s\n' "$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")/$relative_path"
  }
fi

hand_priority_state() {
  local candidate relative_path=state/hand-priority.json host_home="${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}"
  [[ -n "${HAND_PRIORITY_STATE:-}" ]] && { printf '%s\n' "$HAND_PRIORITY_STATE"; return 0; }
  if declare -F zf_factory_config_file >/dev/null 2>&1 && candidate="$(zf_factory_config_file "$relative_path")"; then
    printf '%s\n' "$candidate"; return 0
  fi
  if declare -F hand_priority_state_file >/dev/null 2>&1; then
    hand_priority_state_file
    return
  fi
  if declare -F zf_config_file >/dev/null 2>&1 && candidate="$(zf_config_file "$relative_path")"; then
    printf '%s\n' "$candidate"; return 0
  fi
  if [[ -f "$host_home/$relative_path" ]]; then
    printf '%s\n' "$host_home/$relative_path"; return 0
  fi
  printf '%s\n' "$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")/$relative_path"
}


hand_dispatch_tier() {
  local role="${1:-work}" name="${2:-}" priority="${3:-}" tier="${ENQUEUE_TIER:-}" session="${SUPERVISOR_SESSION:-}"
  local night="${ZF_NIGHT_DIR:-${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}/night}"
  if [ -z "$tier" ] && [ -n "$name" ]; then
    tier="$(jq -r '.tier // empty' "$night/hand-registry/$name.json" 2>/dev/null || true)"
  fi
  if [ -z "$session" ] && [ -n "${TMUX:-}" ]; then
    session="$(tmux display-message -p -t "${TMUX_PANE:-}" '#S' 2>/dev/null || true)"
  fi
  jq -er --arg tier "$tier" --arg session "$session" --arg role "$role" --arg priority "$priority" '
    if $tier != "" and (.order | index($tier)) == null then error("invalid hand tier") else . end |
    (.roles[$role] // (if $tier != "" then $tier else .sessions[$session] //
      (if $priority == "pipeline" then "optimization" else .default end) end)) as $selected |
    if (.order | index($selected)) != null then $selected else error("invalid hand tier") end
  ' "$(hand_priority_state)"
}

hand_dispatch_worker_priority() {
  case "${1:-}" in
    hotfix) printf 'hotfix\n' ;;
    optimization) printf 'opt\n' ;;
    *) printf 'normal\n' ;;
  esac
}

hand_dispatch_memory_floor() {
  case "$1" in
    hotfix) printf '%s\n' "${AGENT_DISPATCH_HOTFIX_MIN_MEM_MB:-$(jq -er '.memory_floor_mb.hotfix' "$(hand_priority_state)")}" ;;
    finishing) jq -er '.memory_floor_mb.finishing' "$(hand_priority_state)" ;;
    optimization|general) printf '%s\n' "${AGENT_DISPATCH_MIN_MEM_MB:-$(jq -er --arg tier "$1" '.memory_floor_mb[$tier]' "$(hand_priority_state)")}" ;;
    *) return 2 ;;
  esac
}
