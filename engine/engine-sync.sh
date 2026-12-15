#!/usr/bin/env bash
# Dispatch build operations to the target repository's configured hook.
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
engine_sync_build_sha() {
  [[ -r "$1" ]] || return 0
  sed -nE 's/^(zenoforge_sha|engine_sha)=([0-9a-f]{40})$/\2/p' "$1" | sort -u
}
engine_sync_rollback() {
  local selected_sha="$1" agent_home="${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}"
  local live_link="${ZF_ENGINE_LIVE:-$agent_home/engine-live}" engine_versions="$agent_home/engine-versions"
  local live_engine_dir old_version_dir old_id old_sha info artifact_sha version_dir selected_version='' selected_id
  local artifact_found=0 verification_output='' swap_history swap_record temp_link
  [[ "$selected_sha" =~ ^[0-9a-f]{40}$ ]] || {
    printf 'engine-sync: rollback refused: expected a full lowercase engine SHA, got %s\n' "$selected_sha" >&2
    return 2
  }
  live_engine_dir=$(readlink -e -- "$live_link") || {
    printf 'engine-sync: rollback refused: cannot resolve live engine %s\n' "$live_link" >&2
    return 1
  }
  old_version_dir=$(dirname -- "$live_engine_dir")
  old_id=$(basename -- "$old_version_dir")
  old_sha=$(engine_sync_build_sha "$old_version_dir/BUILD-INFO" 2>/dev/null || true)
  [[ "$old_sha" =~ ^[0-9a-f]{40}$ ]] || {
    printf 'engine-sync: rollback refused: live engine %s has no unique full SHA in BUILD-INFO\n' "$old_id" >&2
    return 1
  }
  [[ -d "$engine_versions" ]] || {
    printf 'engine-sync: rollback refused for %s: no immutable engine release artifact is available\n' "$selected_sha" >&2
    return 1
  }
  for info in "$engine_versions"/*/BUILD-INFO; do
    [[ -f "$info" && ! -L "$info" && ! -L "${info%/BUILD-INFO}" ]] || continue
    artifact_sha=$(engine_sync_build_sha "$info")
    [[ "$artifact_sha" == "$selected_sha" ]] || continue
    artifact_found=1
    version_dir=${info%/BUILD-INFO}
    if [[ ! -d "$version_dir/engine" || -L "$version_dir/engine" ]]; then
      verification_output='release artifact engine directory is missing or linked'
      continue
    fi
    if ! verification_output=$(bash "$here/pin-build.sh" --check "$version_dir" 2>&1); then
      continue
    fi
    selected_version="$version_dir"
    break
  done
  if [[ -z "$selected_version" ]]; then
    if (( artifact_found )); then
      printf 'engine-sync: rollback refused for %s: artifact verification failed: %s\n' \
        "$selected_sha" "${verification_output:-pin-build check failed}" >&2
    else
      printf 'engine-sync: rollback refused for %s: no immutable engine release artifact is available\n' "$selected_sha" >&2
    fi
    return 1
  fi
  selected_version=$(cd -- "$selected_version" && pwd -P)
  selected_id=$(basename -- "$selected_version")
  swap_history="$engine_versions/.swap-history.jsonl"
  swap_record=$(jq -cn --arg old_id "$old_id" --arg new_id "$selected_id" \
    --arg old_sha "$old_sha" --arg selected_sha "$selected_sha" \
    --arg swapped_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{old_id:$old_id,new_id:$new_id,old_sha:$old_sha,selected_sha:$selected_sha,swapped_at:$swapped_at,kind:"rollback"}') || {
    printf 'engine-sync: rollback refused for %s: could not prepare swap history record\n' "$selected_sha" >&2
    return 1
  }
  if [[ "$live_engine_dir" != "$selected_version/engine" ]]; then
    temp_link="${live_link}.rollback.${BASHPID}.${RANDOM}"
    ln -s -- "$selected_version/engine" "$temp_link" || {
      printf 'engine-sync: rollback refused for %s: could not prepare live engine link\n' "$selected_sha" >&2
      return 1
    }
    if ! mv -Tf -- "$temp_link" "$live_link"; then
      unlink "$temp_link" 2>/dev/null || true
      printf 'engine-sync: rollback refused for %s: could not switch live engine link\n' "$selected_sha" >&2
      return 1
    fi
  fi
  if ! printf '%s\n' "$swap_record" >> "$swap_history"; then
    printf 'engine-sync: rollback switched live engine but could not record swap history\n' >&2
    return 1
  fi
  printf 'engine-sync: rollback old_sha=%s selected_sha=%s old_id=%s selected_id=%s\n' \
    "$old_sha" "$selected_sha" "$old_id" "$selected_id"
}
if [[ "${1:-}" == --rollback ]]; then
  [[ $# == 2 ]] || { echo 'usage: engine-sync.sh --rollback <full engine SHA>' >&2; exit 2; }
  rollback_factory_config="${ZF_FACTORY_CONFIG_FILE:-${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}/factories.json}"
  if [[ -e "$rollback_factory_config" || -n "${ZF_FACTORY_CONFIG_FILE:-}" \
    || ( -n "${ZF_FACTORY_NAME:-}" && "${ZF_FACTORY_NAME:-}" != default ) ]]; then
    source "$here/config.sh"
    zf_factory_resolve || exit $?
    if [[ "${ZF_FACTORY_CONFIGURED:-0}" == 1 ]]; then
      AGENT_HOME="$ZF_FACTORY_STATE_ROOT"
      ZF_ENGINE_LIVE="$ZF_FACTORY_STATE_ROOT/engine-live"
    fi
  fi
  engine_sync_rollback "$2"
  exit $?
fi
source "$here/config.sh"
factory_config_file="${ZF_FACTORY_CONFIG_FILE:-${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}/factories.json}"
if [[ -e "$factory_config_file" || -n "${ZF_FACTORY_CONFIG_FILE:-}" \
  || ( -n "${ZF_FACTORY_NAME:-}" && "${ZF_FACTORY_NAME:-}" != default ) ]]; then
  zf_factory_resolve || exit $?
else
  ZF_FACTORY_CONFIGURED="${ZF_FACTORY_CONFIGURED:-0}"
fi
runtime_active_pin=0
if [[ -n "${ZF_ENGINE_SYNC_ACTIVE_PIN:-}" ]]; then
  [[ "$ZF_ENGINE_SYNC_ACTIVE_PIN" == 1 ]] || { echo 'engine-sync: invalid runtime active-pin mode' >&2; exit 2; }
  case "${1:-}" in
    --build|--check) ;;
    *) echo 'engine-sync: runtime active-pin mode requires --build or --check' >&2; exit 2 ;;
  esac
  [[ "${ZF_PIN_PATH:-}" != 1 ]] || { echo 'engine-sync: runtime active-pin mode is unavailable for pinned builds' >&2; exit 2; }
  runtime_active_pin=1
fi
runtime_sync_select_active_pin() {
  local active_pin
  active_pin="$(bash "$here/engine-pin.sh" current)" || {
    echo 'engine-sync: active runtime engine pin is unavailable' >&2
    return 1
  }
  [[ "$active_pin" =~ ^[0-9a-f]{40}$ ]] || {
    echo 'engine-sync: active runtime engine pin is not a full SHA' >&2
    return 1
  }
  if [[ -n "${ZF_BUILD_ENGINE:-}" && "$ZF_BUILD_ENGINE" != "$active_pin" ]]; then
    echo 'engine-sync: requested runtime engine does not match active pin' >&2
    return 2
  fi
  if [[ -n "${ZF_ENGINE_SELECTION:-}" && "$ZF_ENGINE_SELECTION" != "$active_pin" ]]; then
    echo 'engine-sync: runtime engine selection does not match active pin' >&2
    return 2
  fi
  if [[ "${1:-}" == --build && "${2:-}" != "$active_pin" ]]; then
    echo 'engine-sync: build argument does not match active pin' >&2
    return 2
  fi
  ZF_BUILD_ENGINE="$active_pin"
  ZF_ENGINE_SELECTION="$active_pin"
  export ZF_BUILD_ENGINE ZF_ENGINE_SELECTION
}
if [[ "${ZF_FACTORY_CONFIGURED:-0}" == 1 ]]; then
  factory_state_root="$ZF_FACTORY_STATE_ROOT"
  factory_target_checkout="$(zf_factory_checkout)" || exit $?
  if [[ "${ZF_PIN_PATH:-}" != 1 ]]; then
    if [[ -n "${_AGENT_REPO_DIR_DERIVED:-}" && "$ZF_REPO_DIR" != "$_AGENT_REPO_DIR_DERIVED" \
      && "$ZF_REPO_DIR" != "$factory_target_checkout" ]] || \
      [[ -z "${_AGENT_REPO_DIR_DERIVED:-}" && -n "${ZF_REPO_DIR:-}" && "$ZF_REPO_DIR" != "$factory_target_checkout" ]]; then
      printf 'factory %s: target path does not match selected checkout\n' "$ZF_FACTORY_NAME" >&2
      exit 1
    fi
    if [[ -n "${ZF_CONFIG_ROOT:-}" && -z "${_AGENT_CONFIG_ROOT_DERIVED:-}" \
      && "$ZF_CONFIG_ROOT" != "$factory_target_checkout/.zenoforge" ]]; then
      printf 'factory %s: config root does not match selected checkout\n' "$ZF_FACTORY_NAME" >&2
      exit 1
    fi
  fi
  zf_factory_validate_target_repository "$factory_target_checkout" || exit $?
  ZF_REPO_DIR="$factory_target_checkout"
  if [[ "${ZF_PIN_PATH:-}" != 1 || -n "${_AGENT_CONFIG_ROOT_DERIVED:-}" ]]; then
    ZF_CONFIG_ROOT="$ZF_REPO_DIR/.zenoforge"
  fi
  AGENT_HOME="$factory_state_root"
  ZF_STATE_HOME="$factory_state_root"
  ZF_ENGINE_LIVE="$factory_state_root/engine-live"
  MAC_AUTOPILOT_SUPERVISOR_DIR="$factory_state_root/.scratch-supervisor"
  MAC_AUTOPILOT_RUNTIME_DIR="$ZF_FACTORY_HOST_STATE_ROOT/.scratch-supervisor/autopi"
  if (( runtime_active_pin )); then
    runtime_sync_select_active_pin || exit $?
  elif [[ -n "${ZF_BUILD_ENGINE:-}" && "$ZF_BUILD_ENGINE" != "$ZF_ENGINE_CHANNEL" ]]; then
    printf 'factory %s: requested engine does not match selector\n' "$ZF_FACTORY_NAME" >&2
    exit 2
  else
    ZF_BUILD_ENGINE="$ZF_ENGINE_CHANNEL"
  fi
  export AGENT_HOME ZF_STATE_HOME ZF_ENGINE_LIVE ZF_REPO_DIR ZF_CONFIG_ROOT ZF_BUILD_ENGINE \
    MAC_AUTOPILOT_SUPERVISOR_DIR MAC_AUTOPILOT_RUNTIME_DIR
fi
if (( runtime_active_pin )) && [[ "${ZF_FACTORY_CONFIGURED:-0}" != 1 ]]; then
  runtime_sync_select_active_pin || exit $?
fi
if [[ "${ZF_PIN_PATH:-}" == 1 && -x "$here/pin-build.sh" ]]; then
  case "${1:-}" in
    --build|--check|--preflight) exec bash "$here/pin-build.sh" "$@" ;;
  esac
fi
if [[ -z "${ZF_BUILD_ENGINE:-}" && -n "$ZF_ENGINE_CHANNEL" ]]; then
  if [[ ! "$ZF_ENGINE_CHANNEL" =~ ^[0-9a-f]{40}$ ]]; then
    bash "$here/release/channel.sh" validate "$ZF_ENGINE_CHANNEL" >/dev/null || {
      echo "engine-sync: unknown engine channel '$ZF_ENGINE_CHANNEL'" >&2
      exit 2
    }
  fi
  ZF_BUILD_ENGINE=$ZF_ENGINE_CHANNEL
  export ZF_BUILD_ENGINE
fi
selection_is_explicit=0
[[ -z "${ZF_BUILD_ENGINE:-}" ]] || selection_is_explicit=1
state_home=${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}
pin_file=${ZF_ENGINE_PIN_FILE:-$state_home/engine-pin}
if [[ -n "${ZF_PIN_PATH:-}" ]]; then
  config="${ZF_CONFIG_ROOT:-}/build.json"
  [[ -r "$config" ]] || { echo 'engine-sync: pinned build config not found' >&2; exit 1; }
else
  config=$(zf_config_file build.json) || { echo 'engine-sync: build.json not found' >&2; exit 1; }
fi
requested_selection=$(bash "$here/engine-pin.sh" selection < "$config") || { echo 'engine-sync: engine selector not found' >&2; exit 1; }
engine=$(bash "$here/engine-pin.sh" desired < "$config") || { echo 'engine-sync: engine pin not found' >&2; exit 1; }
pin_config_dir=$(bash "$here/engine-pin.sh" config-dir "$engine" 2>/dev/null || true)
if [[ "$selection_is_explicit" == 0 && -f "$pin_file" && -d "$pin_config_dir" \
  && -n "${_AGENT_CONFIG_ROOT_DERIVED:-}" && "$ZF_CONFIG_ROOT" == "$_AGENT_CONFIG_ROOT_DERIVED" ]]; then
  current_engine=$(bash "$here/engine-pin.sh" current 2>/dev/null || true)
  if [[ "$current_engine" != "$engine" ]]; then
    ZF_CONFIG_ROOT=$pin_config_dir
    export ZF_CONFIG_ROOT
    config=$(zf_config_file build.json) || { echo 'engine-sync: pinned build config not found' >&2; exit 1; }
  fi
fi
hook=$(jq -er '.hook | select(type == "string" and length > 0)' "$config")
hook_file="$ZF_REPO_DIR/$hook"
if [[ "$hook" == .zenoforge/* && -f "$ZF_CONFIG_ROOT/${hook#.zenoforge/}" ]]; then
  hook_file="$ZF_CONFIG_ROOT/${hook#.zenoforge/}"
fi
[[ "${ZF_PIN_PATH:-}" != 1 || ! -x "$here/pin-build.sh" ]] || hook_file="$here/pin-build.sh"
export ZF_ENGINE_SELECTION="${ZF_ENGINE_SELECTION:-$requested_selection}" ZF_BUILD_ENGINE="$engine"
live_link="${ZF_ENGINE_LIVE:-$AGENT_HOME/engine-live}"
engine_versions="$AGENT_HOME/engine-versions"
engine_failed_marker() {
  [[ "$engine" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  [[ -e "$engine_versions/.failed-$engine" ]] && return 0
  local info version_id
  for info in "$engine_versions"/*/BUILD-INFO; do
    [[ -r "$info" ]] && grep -Eq "^(zenoforge_sha|engine_sha)=$engine$" "$info" || continue
    version_id="${info%/BUILD-INFO}"; version_id="${version_id##*/}"
    [[ -e "$engine_versions/.failed-$version_id" ]] && return 0
  done
  return 1
}
engine_version_id() {
  local path="$1"
  if [[ "$path" =~ /engine-versions/([^/]+)/engine/?$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf '%s' "$(basename -- "$(dirname -- "$path")")"
  fi
}
engine_version_was_live() {
  local id="$1" history="$engine_versions/.swap-history.jsonl"
  [[ -r "$history" ]] || return 1
  jq -e -s --arg id "$id" 'any(.[]; .old_id == $id or .new_id == $id)' "$history" >/dev/null 2>&1
}

# Eval-on-pin gate (founder ruling 2026-11-03): a new engine pin is evaluated before it
# goes live. The gate reuses the eval suite's decision gate, launched from inside the
# built version directory, and holds the engine-live flip until a verdict exists; the
# #162 canary then watches the swap exactly as before. State lives beside the engine
# versions, keyed by version id, so a gate runs once per id and survives a restart.
engine_eval_runtime_dir() {
  printf '%s' "${MAC_AUTOPILOT_RUNTIME_DIR:-${MAC_AUTOPILOT_SUPERVISOR_DIR:-$ZF_REPO_DIR/.scratch-supervisor}/autopi}"
}

engine_eval_config() { # key, default → runtime config value for engine.eval_on_pin.<key>
  local config="$(engine_eval_runtime_dir)/config.json"
  if [[ -r "$config" ]]; then
    jq -r --arg fallback "$2" ".engine.eval_on_pin.$1 | if . == null then \$fallback else . end" "$config" 2>/dev/null || printf '%s\n' "$2"
  else
    printf '%s\n' "$2"
  fi
}

engine_eval_log() { # event line without stamp → the scheduler log the canary also writes
  local runtime
  runtime="$(engine_eval_runtime_dir)"
  mkdir -p "$runtime"
  source "$here/lib.d/scheduler-log.sh"
  scheduler_log_append "$runtime/scheduler.log" "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $1"
}

engine_eval_inform_supervisor() { # live engine dir, key, message → one inbox line through the live engine's lib
  AGENT_HOME="$AGENT_HOME" ZF_ENGINE_DIR="$1" ZF_REPO_DIR="$ZF_REPO_DIR" \
    bash -c 'source "$ZF_ENGINE_DIR/lib.sh" && supervisor_inbox_append_once "$1" "$2"' \
    engine-sync "$2" "$3" || echo "engine-sync: supervisor inbox append failed for $2" >&2
}

engine_eval_accepted_label() { # live engine id → its accepted label: per-id registry, then the pipeline's accepted label, then 'baseline'
  local label=''
  if [[ -r "$engine_versions/.eval-baselines.json" ]]; then
    label="$(jq -r --arg id "$1" '.[$id] // empty' "$engine_versions/.eval-baselines.json" 2>/dev/null || true)"
  fi
  [[ -n "$label" ]] || label="$(head -n1 "$AGENT_HOME/eval-accepted-label" 2>/dev/null || true)"
  printf '%s' "${label:-baseline}"
}

engine_eval_accept_label() { # engine id, label → the passing gate label becomes this id's accepted baseline
  local base='{}' tmp
  [[ -r "$engine_versions/.eval-baselines.json" ]] && base="$(cat "$engine_versions/.eval-baselines.json" 2>/dev/null || printf '{}')"
  tmp="$(mktemp "$engine_versions/.eval-baselines.XXXXXX")" || return 1
  jq -c --arg id "$1" --arg label "$2" '. + {($id): $label}' <<<"$base" > "$tmp" \
    && mv -f -- "$tmp" "$engine_versions/.eval-baselines.json" || { rm -f -- "$tmp"; return 1; }
}

engine_eval_state() { # state file, key=value... → atomic in-place update (numbers stay numbers)
  local file="$1" kv name value base='{}' tmp program=''
  shift
  local -a jq_args=()
  for kv in "$@"; do
    name="${kv%%=*}"
    value="${kv#*=}"
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ "$value" =~ ^[0-9]+$ ]]; then jq_args+=(--argjson "$name" "$value"); else jq_args+=(--arg "$name" "$value"); fi
    program+=".${name} = \$${name} | "
  done
  [[ -n "$program" ]] || return 0
  [[ -s "$file" ]] && base="$(cat "$file" 2>/dev/null || printf '{}')"
  tmp="$(mktemp "${file%/*}/.eval-on-pin-state.XXXXXX")" || return 1
  jq -c ${jq_args[@]+"${jq_args[@]}"} "${program% | }" <<<"$base" > "$tmp" \
    && mv -f -- "$tmp" "$file" || { rm -f -- "$tmp"; return 1; }
}

engine_eval_stages_for_pin() { # built version dir, live ref, new ref → comma-separated stages; empty when no stage surface is touched
  local dir="$1" paths stages stage csv=''
  if [[ -n "${ZF_PIN_PATH:-}" ]]; then
    [[ -n "$2" && -n "${ZF_LOCAL_CLONE:-}" ]] || return 1
    if ! paths="$(git -C "$ZF_LOCAL_CLONE" diff --no-renames --name-only "$2" "$3" 2>/dev/null)"; then
      return 1
    fi
  elif ! paths="$(git -C "$ZF_REPO_DIR" diff --no-renames --name-only "$2" "$3" 2>/dev/null)"; then
    return 1
  fi
  [[ -r "$dir/engine/eval/decision-stages.sh" ]] || return 1
  stages="$(bash "$dir/engine/eval/decision-stages.sh" --engine-pin <<<"$paths")" || return 1
  for stage in triage advisor implement review supervisor end-to-end retro; do
    grep -qw "$stage" <<<"$stages" && csv="${csv:+$csv,}$stage"
  done
  printf '%s\n' "$csv"
}

engine_eval_configured_stages() { # null/missing means derive from the diff; otherwise accept a JSON array or comma-separated string
  local config="$(engine_eval_runtime_dir)/config.json"
  [[ -r "$config" ]] || { printf '__derive__\n'; return 0; }
  jq -er '
    (.engine.eval_on_pin.stages // null) as $stages
    | if $stages == null then "__derive__"
      elif ($stages | type) == "array" and ($stages | length) > 0 and all($stages[]; type == "string") then ($stages | join(","))
      elif ($stages | type) == "string" and ($stages | length) > 0 then $stages
      else error("engine.eval_on_pin.stages must be null or a nonempty list of stage names") end
  ' "$config" 2>/dev/null
}

engine_eval_valid_stages() { # comma-separated stages → 0 when every name is a selectable eval stage
  local stage
  [[ -n "$1" && "$1" != ,* && "$1" != *, && "$1" != *,,* ]] || return 1
  for stage in ${1//,/ }; do
    case "$stage" in
      triage|advisor|implement|review|supervisor|end-to-end|retro) ;;
      *) return 1 ;;
    esac
  done
  return 0
}

engine_eval_gate_start() { # version dir, sha, tree, stages, baseline, label, seconds, report, log → background pid
  local dir="$1" sha="$2" tree="$3" stages="$4" baseline="$5" label="$6" seconds="$7" report="$8" log_file="$9"
  local gate_repo="$dir"
  local -a gate=(node "$dir/engine/eval/decision-gate.mjs")
  # ZF_EVAL_GATE swaps the gate process itself, so tests exercise the state machine without model calls.
  [[ -z "${ZF_EVAL_GATE:-}" ]] || gate=(bash "$ZF_EVAL_GATE")
  local -a launcher=()
  command -v setsid >/dev/null 2>&1 && launcher=(setsid)
  if [[ "${ZF_PIN_PATH:-}" == 1 ]]; then
    gate_repo="$(mktemp -d "$engine_versions/.pin-eval.XXXXXXXX")" || return 1
    if ! git -C "$ZF_LOCAL_CLONE" worktree add --quiet --detach "$gate_repo" "$sha" > "$log_file" 2>&1; then
      rmdir "$gate_repo" 2>/dev/null || true
      return 1
    fi
  fi
  (
    cd "$dir" || exit 1
    if [[ "$gate_repo" != "$dir" ]]; then
      export ZF_REPO_DIR="$gate_repo" ZF_ENGINE_DIR="$gate_repo/engine"
      exec ${launcher[@]+"${launcher[@]}"} bash -c '
        source_repo=$1 candidate_dir=$2 deadline=$3
        shift 3
        trap '\''git -C "$source_repo" worktree remove --force "$candidate_dir" || echo "engine-sync: eval worktree cleanup failed" >&2'\'' EXIT
        timeout -k 30 "$deadline" "$@"
      ' engine-eval "$ZF_LOCAL_CLONE" "$gate_repo" "$seconds" "${gate[@]}" \
        --repo "$gate_repo" --sha "$sha" --tree "$tree" --stages "$stages" \
        --baseline "$baseline" --label "$label" --subset --output "$report"
    fi
    # The gate must outlive this converge tick; `timeout` bounds it at the configured deadline.
    exec ${launcher[@]+"${launcher[@]}"} timeout -k 30 "$seconds" "${gate[@]}" \
      --repo "$gate_repo" --sha "$sha" --tree "$tree" --stages "$stages" \
      --baseline "$baseline" --label "$label" --subset --output "$report"
  ) > "$log_file" 2>&1 < /dev/null &
  printf '%s' "$!"
}

engine_eval_on_pin() { # new version dir/id, live engine dir/id, live ref, new ref, previously-live flag
  # → 0 = the flip may proceed, 1 = hold it (gate pending, rejected or timed out)
  local new_dir="$1" new_id="$2" live_dir="$3" live_id="$4" live_ref="$5" new_ref="$6" previously_live="$7"
  engine_versions="${new_dir%/*}"
  if [[ "$(engine_eval_config enabled true)" != true ]]; then
    engine_eval_log "EVAL-SKIP engine $new_id: engine.eval_on_pin disabled"
    return 0
  fi
  if [[ "$previously_live" == 1 ]]; then
    # The #162 rollback path: this id already ran live under its own accepted baseline.
    engine_eval_log "EVAL-SKIP engine $new_id: returning to a previously live engine"
    return 0
  fi
  if ! [[ "$new_id" =~ ^[A-Za-z0-9._-]+$ ]]; then
    engine_eval_log "EVAL-HOLD engine $new_id: unsafe version id for eval state"
    return 1
  fi
  local state="$engine_versions/.eval-on-pin-$new_id.json"
  local report="$engine_versions/.eval-on-pin-$new_id.report.json"
  local gate_log="$engine_versions/.eval-on-pin-$new_id.log"
  local timeout_min now started pid stages_csv baseline label gate_sha gate_tree
  timeout_min="$(engine_eval_config timeout_minutes 45)"
  [[ "$timeout_min" =~ ^[1-9][0-9]*$ ]] || timeout_min=45

  local status=''
  [[ -r "$state" ]] && status="$(jq -r '.status // empty' "$state" 2>/dev/null || true)"
  case "$status" in
    passed) return 0 ;;
    # failed: the .failed marker keeps converge from retrying the id; timed-out: hold without a marker.
    failed|timed-out) return 1 ;;
  esac

  if [[ -s "$report" ]]; then
    local verdict first_regression passed_label passed_baseline expected_baseline
    verdict="$(jq -r '.status // empty' "$report" 2>/dev/null || true)"
    if [[ "$verdict" == passed ]]; then
      passed_label="$(jq -r '.label // empty' "$report" 2>/dev/null || true)"
      passed_baseline="$(jq -r '.baseline // empty' "$report" 2>/dev/null || true)"
      label="$(jq -r '.label // empty' "$state" 2>/dev/null || true)"
      expected_baseline="$(jq -r '.baseline // empty' "$state" 2>/dev/null || true)"
      if [[ -z "$passed_label" || "$passed_label" != "$label" || "$passed_baseline" != "$expected_baseline" ]] \
        || ! engine_eval_accept_label "$new_id" "$passed_label"; then
        engine_eval_log "EVAL-HOLD engine $new_id: passing result did not match its saved gate state"
        return 1
      fi
      if ! engine_eval_state "$state" status=passed; then
        engine_eval_log "EVAL-HOLD engine $new_id: passing gate state could not be stored"
        return 1
      fi
      return 0
    fi
    if [[ "$verdict" == failed ]]; then
      first_regression="$(jq -r '.regressions[0] // .criticalFailures[0] // .supervisor.failures[0] // "eval gate failed"' "$report" 2>/dev/null || true)"
      if ! engine_eval_state "$state" status=failed "first_regression=$first_regression"; then
        engine_eval_log "EVAL-HOLD engine $new_id: reject state could not be stored"
        return 1
      fi
      : > "$engine_versions/.failed-$new_id"
      engine_eval_log "EVAL-REJECT engine $new_id: $first_regression"
      engine_eval_inform_supervisor "$live_dir" "engine-eval-reject:$new_id" "EVAL-REJECT engine $new_id: $first_regression"
      return 1
    fi
    # Any other verdict is a gate infrastructure error, not a decision: keep waiting below.
  fi

  local now started pid
  now="$(date +%s)"
  if [[ "$status" == running ]]; then
    started="$(jq -r '.started_at // 0' "$state" 2>/dev/null || true)"
    [[ "$started" =~ ^[0-9]+$ ]] || started=0
    if (( now - started > timeout_min * 60 )); then
      pid="$(jq -r '.pid // 0' "$state" 2>/dev/null || true)"
      if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
        kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
      fi
      engine_eval_state "$state" status=timed-out || return 1
      engine_eval_log "EVAL-TIMEOUT engine $new_id: no gate result within ${timeout_min} minutes"
      engine_eval_inform_supervisor "$live_dir" "engine-eval-timeout:$new_id" "EVAL-TIMEOUT engine $new_id: no gate result within ${timeout_min} minutes"
      return 1
    fi
    pid="$(jq -r '.pid // 0' "$state" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
      return 1 # a gate launched on an earlier tick is still running
    fi
    # The gate process is gone (e.g. a restart): resume the same label; decision-gate keeps
    # finished case/runs and only runs the missing ones.
    gate_sha="$(jq -r '.sha // empty' "$state")"
    gate_tree="$(jq -r '.tree // empty' "$state")"
    stages_csv="$(jq -r '.stages // empty' "$state")"
    baseline="$(jq -r '.baseline // empty' "$state")"
    label="$(jq -r '.label // empty' "$state")"
    if [[ -n "$gate_tree" && -n "$stages_csv" && -n "$baseline" && -n "$label" ]]; then
      pid="$(engine_eval_gate_start "$new_dir" "$gate_sha" "$gate_tree" "$stages_csv" "$baseline" "$label" \
        "$((timeout_min * 60))" "$report" "$gate_log")"
      engine_eval_state "$state" "pid=$pid" || { kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true; return 1; }
    fi
    return 1
  fi

  # First preflight for this id: derive the gate inputs, start the eval, hold the flip.
  if ! stages_csv="$(engine_eval_configured_stages)"; then
    engine_eval_log "EVAL-HOLD engine $new_id: invalid engine.eval_on_pin.stages configuration"
    return 1
  fi
  if [[ "$stages_csv" == __derive__ ]]; then
    if ! stages_csv="$(engine_eval_stages_for_pin "$new_dir" "$live_ref" "$new_ref")"; then
      engine_eval_log "EVAL-HOLD engine $new_id: cannot read the live-to-pin diff"
      return 1
    fi
  fi
  stages_csv="${stages_csv//[[:space:]]/}"
  if [[ -n "$stages_csv" ]] && ! engine_eval_valid_stages "$stages_csv"; then
    engine_eval_log "EVAL-HOLD engine $new_id: invalid engine.eval_on_pin.stages: $stages_csv"
    return 1
  fi
  if [[ -z "$stages_csv" ]]; then
    engine_eval_log "EVAL-SKIP engine $new_id: diff touches no stage prompt or stage code"
    # Decisions are unchanged, so the live id's accepted baseline keeps describing the new id.
    local carried
    carried="$(engine_eval_accepted_label "$live_id")"
    if ! engine_eval_accept_label "$new_id" "$carried"; then
      engine_eval_log "EVAL-HOLD engine $new_id: could not carry accepted baseline $carried forward"
      return 1
    fi
    return 0
  fi
  baseline="$(engine_eval_accepted_label "$live_id")"
  if [[ ! -s "$AGENT_HOME/eval/$baseline/results.json" ]]; then
    if [[ "${ZF_PIN_PATH:-}" == 1 ]]; then
      engine_eval_log "EVAL-SKIP engine $new_id: accepted baseline label $baseline for live engine $live_id is missing"
      return 0
    fi
    if [[ "$status" != waiting-baseline ]]; then
      engine_eval_state "$state" "engine=$new_id" "live_id=$live_id" "baseline=$baseline" status=waiting-baseline || return 1
      engine_eval_log "EVAL-HOLD engine $new_id: accepted baseline label $baseline for live engine $live_id is missing"
    fi
    return 1
  fi
  label="pin-$(tr -c 'A-Za-z0-9._-' '-' <<<"$new_id" | sed 's/-$//')"
  gate_sha="$new_ref"
  if [[ -n "${ZF_PIN_PATH:-}" && -n "${ZF_LOCAL_CLONE:-}" ]]; then
    gate_tree="$(git -C "$ZF_LOCAL_CLONE" rev-parse "${gate_sha}^{tree}" 2>/dev/null || true)"
  else
    gate_tree="$(git -C "$ZF_REPO_DIR" rev-parse "${gate_sha}^{tree}" 2>/dev/null || true)"
  fi
  engine_eval_state "$state" "engine=$new_id" "live_id=$live_id" "baseline=$baseline" "label=$label" \
    "stages=$stages_csv" "sha=$gate_sha" "tree=$gate_tree" "started_at=$now" status=running || return 1
  if [[ -n "$gate_tree" ]]; then
    pid="$(engine_eval_gate_start "$new_dir" "$gate_sha" "$gate_tree" "$stages_csv" "$baseline" "$label" \
      "$((timeout_min * 60))" "$report" "$gate_log")"
    engine_eval_state "$state" "pid=$pid" || { kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true; return 1; }
    engine_eval_log "EVAL-START engine $new_id: stages=$stages_csv baseline=$baseline label=$label timeout=${timeout_min}m"
  else
    # Without a resolvable candidate identity the gate cannot run; the deadline still bounds the hold.
    engine_eval_log "EVAL-HOLD engine $new_id: cannot resolve git identity for $new_ref in $ZF_REPO_DIR"
  fi
  return 1
}
if [[ "${1:-}" == --pin-eval ]]; then
  [[ $# == 2 && "${ZF_PIN_PATH:-}" == 1 ]] || { echo 'usage: engine-sync.sh --pin-eval <version dir>' >&2; exit 2; }
  new_version_dir=$(cd -- "$2" 2>/dev/null && pwd -P) || exit 1
  live_engine_dir=$(readlink -e -- "$live_link") || exit 1
  live_ref=$(bash "$here/engine-pin.sh" current) || exit 1
  new_version_id=$(basename -- "$new_version_dir")
  previously_live=0
  engine_version_was_live "$new_version_id" && previously_live=1
  engine_eval_on_pin "$new_version_dir" "$new_version_id" "$live_engine_dir" "$(engine_version_id "$live_engine_dir")" \
    "$live_ref" "$engine" "$previously_live"
  exit $?
fi
if [[ "${1:-}" == --preflight ]]; then
  shift
  if [[ $# -lt 1 || $# -gt 2 || ( $# -eq 2 && -z "$2" ) ]]; then
    echo "usage: engine-sync.sh --preflight <new version dir> [intended-change list]" >&2
    exit 2
  fi
  new_version_dir=$(cd -- "$1" 2>/dev/null && pwd -P) || {
    echo "engine-sync: new version directory not found: $1" >&2
    exit 1
  }
  new_version_id="$(basename -- "$new_version_dir")"
  live_engine_dir=$(readlink -e -- "$live_link") || {
    echo "engine-sync: cannot resolve $live_link" >&2
    exit 1
  }
  live_version_dir=$(dirname -- "$live_engine_dir")
  [[ -d "$live_engine_dir" && -d "$new_version_dir/engine" ]] || {
    echo "engine-sync: preflight expects engine directories in the live and new versions" >&2
    exit 1
  }
  # Compare against the target commit each version was built from: at converge time HEAD is already the new commit.
  # A hook that knows the commit the live checkout ran can pass it in ZF_PREFLIGHT_LIVE_REF.
  build_ref() { # product_sha, else the commit in pack_sha; empty when the version has no BUILD-INFO
    local info="$1/BUILD-INFO" ref
    [[ -r "$info" ]] || return 0
    ref=$(sed -n 's/^product_sha=//p' "$info")
    [[ -n "$ref" ]] || ref=$(sed -n 's/^pack_sha=\([0-9a-f]*\):.*/\1/p' "$info")
    printf '%s' "${ref%%$'\n'*}"
  }
  live_ref=${ZF_PREFLIGHT_LIVE_REF:-$(build_ref "$live_version_dir")}
  new_ref=$(build_ref "$new_version_dir")
  [[ -n "$live_ref" ]] || { echo "engine-sync: cannot tell which target commit the live version ran; set ZF_PREFLIGHT_LIVE_REF" >&2; exit 1; }
  preflight_args=("$live_version_dir" "$new_version_dir" "$ZF_REPO_DIR" "$live_ref" "${new_ref:-HEAD}")
  [[ $# -eq 1 ]] || preflight_args+=("$2")
  if engine_version_was_live "$new_version_id"; then
    export ZF_PREFLIGHT_PREVIOUSLY_LIVE=1
    echo "engine-sync: returning to previously live engine $new_version_id; skipping resolved-config and dropped-file-refs comparisons" >&2
  fi
  bash "$here/publish-preflight/run.sh" "${preflight_args[@]}"
  # Manual preflight remains a build-integrity check; converge marks the hook call so
  # only a live pin attempt starts the asynchronous decision gate.
  [[ "${ZF_ENGINE_SYNC_CONVERGE:-0}" == 1 ]] || exit 0
  # The hook calls this preflight after building and checking the new version and before it
  # flips engine-live, so the eval-on-pin gate is the last step of that check: it holds the
  # flip (nonzero) until the eval verdict exists, and never blocks the tick itself — the
  # eval runs in the background and a later converge flips on the verdict.
  if ! engine_eval_on_pin "$new_version_dir" "$new_version_id" "$live_engine_dir" "$(engine_version_id "$live_engine_dir")" \
    "$live_ref" "${new_ref:-HEAD}" "${ZF_PREFLIGHT_PREVIOUSLY_LIVE:-0}"; then
    exit 1
  fi
  exit 0
fi
if [[ "${1:-}" == --converge ]] && engine_failed_marker; then
  echo "engine-sync: skipping previously failed engine $engine"
  exit 0
fi

engine_sync_run_hook() {
  local staging_root="$1" hook_status=0 staging lock_file='' lock_fd='' lock_status=0
  shift
  declare -A staging_before=()
  if [[ -n "$staging_root" ]]; then
    if ! mkdir -p -- "$staging_root"; then
      printf 'engine-sync: could not create staging root %s\n' "$staging_root" >&2
      return 1
    fi
    lock_file="$staging_root/.engine-sync-build.lock"
    if ! exec {lock_fd}>>"$lock_file"; then
      printf 'engine-sync: could not open build lock %s\n' "$lock_file" >&2
      return 1
    fi
    if flock -x -w 240 -E 75 "$lock_fd"; then
      :
    else
      lock_status=$?
      exec {lock_fd}>&-
      if [[ "$lock_status" == 75 ]]; then
        printf 'engine-sync: build lock wait timed out after 240s: %s\n' "$lock_file" >&2
      else
        printf 'engine-sync: could not acquire build lock %s (flock status %s)\n' "$lock_file" "$lock_status" >&2
      fi
      return "$lock_status"
    fi
    for staging in "$staging_root"/.build.*; do [[ ! -e "$staging" ]] || staging_before["$staging"]=1; done
  fi
  if [[ -n "$staging_root" ]]; then
    "$hook_file" "$@" {lock_fd}>&- || hook_status=$?
  else
    "$hook_file" "$@" || hook_status=$?
  fi
  if [[ "$hook_status" != 0 && -n "$staging_root" ]]; then
    for staging in "$staging_root"/.build.*; do
      [[ -d "$staging" && -z "${staging_before[$staging]:-}" ]] || continue
      chmod -R u+w -- "$staging" 2>/dev/null || :
      rm -rf -- "$staging"
    done
  fi
  [[ -z "$staging_root" ]] || exec {lock_fd}>&-
  return "$hook_status"
}

if [[ "${1:-}" == --converge ]]; then
  autopi_root="$ZF_REPO_DIR"
  [[ "${ZF_PIN_PATH:-}" != 1 || -n "${MAC_AUTOPILOT_SUPERVISOR_DIR:-}" ]] || autopi_root="$AGENT_HOME/checkout"
  autopi_supervisor="${MAC_AUTOPILOT_SUPERVISOR_DIR:-$autopi_root/.scratch-supervisor}"
  autopi_runtime="${MAC_AUTOPILOT_RUNTIME_DIR:-$autopi_supervisor/autopi}"
  autopi_link="$autopi_supervisor/autopi-live"
  old_engine_target="$(readlink -- "$live_link" 2>/dev/null || true)"
  old_engine_dir="$(readlink -e -- "$live_link" 2>/dev/null || true)"
  old_autopi_target="$(readlink -- "$autopi_link" 2>/dev/null || true)"
  hook_status=0
  ZF_ENGINE_SYNC_CONVERGE=1 engine_sync_run_hook "$engine_versions" "$@" || hook_status=$?
  new_engine_dir="$(readlink -e -- "$live_link" 2>/dev/null || true)"
  new_engine_target="$(readlink -- "$live_link" 2>/dev/null || true)"
  new_autopi_target="$(readlink -- "$autopi_link" 2>/dev/null || true)"
  if [[ -n "$old_engine_target" && -n "$old_engine_dir" && -n "$new_engine_dir" && "$old_engine_dir" != "$new_engine_dir" ]]; then
    old_engine_id="$(engine_version_id "$old_engine_dir")"
    new_engine_id="$(engine_version_id "$new_engine_dir")"
    if [[ -n "$old_engine_dir" && "$old_engine_id" != "$new_engine_id" ]]; then
      if [[ "$hook_status" == 0 && -n "$old_autopi_target" && "$old_autopi_target" == "$new_autopi_target" \
        && -f "$new_engine_dir/mac-autopilot/start.sh" ]]; then
        env -u ZF_PIN_PATH -u ZF_CONFIG_ROOT -u ZF_PIN_BASE_ENGINE -u ZF_BUILD_ENGINE -u ZF_ENGINE_SELECTION -u ZF_ENGINE_CHANNEL -u ZF_LOCAL_CLONE \
          ZF_ENGINE_DIR="$new_engine_dir" ZF_REPO_DIR="$autopi_root" AGENT_HOME="$AGENT_HOME" \
          MAC_AUTOPILOT_ROOT="$autopi_root" MAC_AUTOPILOT_SUPERVISOR_DIR="$autopi_supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$autopi_runtime" \
          timeout 120 bash "$new_engine_dir/mac-autopilot/start.sh" --sync-only >&2 \
          || echo "engine-sync: autopi-live sync failed; it stays at $old_autopi_target" >&2
        new_autopi_target="$(readlink -- "$autopi_link" 2>/dev/null || true)"
      fi
      ZF_ENGINE_DIR="$new_engine_dir" ZF_REPO_DIR="$ZF_REPO_DIR" AGENT_HOME="$AGENT_HOME" \
        MAC_AUTOPILOT_ROOT="$autopi_root" MAC_AUTOPILOT_SUPERVISOR_DIR="$autopi_supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$autopi_runtime" \
        bash "$new_engine_dir/mac-autopilot/engine-canary.sh" record-swap \
          "$old_engine_id" "$new_engine_id" "$old_engine_target" "$new_engine_target" \
          "$old_autopi_target" "$new_autopi_target"
      [[ "$hook_status" != 0 ]] || bash "$here/engine-prune.sh" --versions "$engine_versions" \
        --configs "${ZF_ENGINE_PIN_CONFIG_ROOT:-$state_home/engine-pin-configs}" --link "$live_link" --link "$autopi_link" \
        || echo 'engine-sync: engine-versions prune failed' >&2
    fi
  fi
  active_engine_sha=$(bash "$here/engine-pin.sh" current 2>/dev/null || true)
  if [[ -n "$active_engine_sha" && "$active_engine_sha" == "$engine" ]]; then
    bash "$here/engine-pin.sh" record-selection "$active_engine_sha" "${ZF_ENGINE_SELECTION:-$requested_selection}" \
      || echo "engine-sync: could not record selector for active engine $active_engine_sha" >&2
  fi
  exit "$hook_status"
fi
hook_staging_root=''
if [[ "${1:-}" == --build ]]; then
  hook_expect_out=0
  for hook_arg in "$@"; do
    if [[ "$hook_expect_out" == 1 ]]; then
      hook_staging_root="$hook_arg"
      break
    fi
    [[ "$hook_arg" != --out ]] || hook_expect_out=1
  done
fi
hook_status=0
engine_sync_run_hook "$hook_staging_root" "$@" || hook_status=$?
exit "$hook_status"
