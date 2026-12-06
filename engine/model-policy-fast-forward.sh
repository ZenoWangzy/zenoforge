#!/usr/bin/env bash

model_policy_fast_forward_alert() {
  local agent_home="$1" status="$2" message="$3" at
  message="node=model-policy status=$status $message"
  if declare -F append_supervisor_event >/dev/null; then
    append_supervisor_event model-policy-apply-failed "$message" && return 0
  fi
  if declare -F supervisor_inbox_append >/dev/null; then
    supervisor_inbox_append model-policy-apply-failed "$message" && return 0
  fi

  # lib.sh can fail to load when the old live policy became invalid under the new default.
  mkdir -p -- "$agent_home" || return 1
  at="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  {
    flock -x 9 || exit 1
    printf '%s model-policy-apply-failed %s\n' "$at" "$message" >> "$agent_home/supervisor-inbox"
  } 9>>"$agent_home/supervisor-inbox.lock"
}

model_policy_fast_forward_failed() {
  local agent_home="$1" repo_key="$2" message="$3"
  : > "$agent_home/model-policy-apply-pending.$repo_key" \
    || echo "model-policy-sync: could not persist pending alert state" >&2
  model_policy_fast_forward_alert "$agent_home" FAILED "$message" \
    || echo "model-policy-sync: supervisor inbox write failed" >&2
}

model_policy_fast_forward_recovered() {
  local agent_home="$1" repo_key="$2" message="$3"
  model_policy_fast_forward_alert "$agent_home" OK "$message" \
    || { echo "model-policy-sync: supervisor inbox write failed" >&2; return 1; }
  unlink -- "$agent_home/model-policy-apply-pending.$repo_key" \
    || { echo "model-policy-sync: could not clear pending alert state" >&2; return 1; }
}

sync_model_policy_default_after_fast_forward() {
  local repo_dir="$1" agent_home="$2" old_head="${3:-}" new_head="${4:-}"
  local policy_file policy_path live_file engine_dir policy_entry
  local repo_key default_digest live_digest reconcile_key state_file pending_file applied_key
  local apply_status apply_output diff_status default_changed=1 had_pending=0 reason

  policy_file="$(zf_config_file model-policy.default.json)" || return 0
  if [[ "$policy_file" == "$repo_dir/"* ]]; then
    policy_path="${policy_file#"$repo_dir"/}"
  else
    policy_path="${ZF_PACK_REL:-engine}/model-policy.default.json"
  fi
  repo_key="$(printf '%s\0' "$repo_dir" | sha256sum)" || return 1
  repo_key="${repo_key%% *}"
  pending_file="$agent_home/model-policy-apply-pending.$repo_key"
  if [[ "$policy_file" != "${ZF_CONFIG_ROOT%/}/model-policy.default.json" ]] \
    && policy_entry="$(git -C "$repo_dir" ls-tree -r --name-only origin/main ":(literal)$policy_path" 2>/dev/null)" \
    && [[ -z "$policy_entry" ]]; then
    if [[ -e "$pending_file" || -L "$pending_file" ]]; then
      model_policy_fast_forward_recovered "$agent_home" "$repo_key" \
        "repo=$repo_dir fallback skipped because origin/main has no target default" || return 1
    fi
    return 0
  fi
  state_file="$agent_home/model-policy-reconciled.$repo_key"
  live_file="$agent_home/model-policy.json"

  if default_digest="$(sha256sum -- "$policy_file")"; then
    default_digest="${default_digest%% *}"
  else
    reason="could not fingerprint model policy default"
    model_policy_fast_forward_failed "$agent_home" "$repo_key" "repo=$repo_dir reason=$reason"
    echo "model-policy-sync: $reason" >&2
    return 1
  fi

  live_digest=missing
  if [[ -e "$live_file" || -L "$live_file" ]]; then
    if live_digest="$(sha256sum -- "$live_file")"; then
      live_digest="${live_digest%% *}"
    else
      reason="could not fingerprint live model policy"
      model_policy_fast_forward_failed "$agent_home" "$repo_key" "repo=$repo_dir reason=$reason"
      echo "model-policy-sync: $reason" >&2
      return 1
    fi
  fi
  if reconcile_key="$(printf '%s\0' "$policy_file" "$default_digest" "$live_digest" | sha256sum)"; then
    reconcile_key="${reconcile_key%% *}"
  else
    reason="could not fingerprint model policy state"
    model_policy_fast_forward_failed "$agent_home" "$repo_key" "repo=$repo_dir reason=$reason"
    echo "model-policy-sync: $reason" >&2
    return 1
  fi

  if [[ -n "$old_head" && -n "$new_head" ]]; then
    if git -C "$repo_dir" diff --quiet "$old_head" "$new_head" -- "$policy_path"; then
      default_changed=0
    else
      diff_status=$?
      if [[ "$diff_status" != 1 ]]; then
        reason="could not compare policy defaults across fast-forward (git status $diff_status)"
        model_policy_fast_forward_failed "$agent_home" "$repo_key" "repo=$repo_dir reason=$reason"
        echo "model-policy-sync: $reason" >&2
        return 1
      fi
    fi
  fi
  if [[ -e "$pending_file" || -L "$pending_file" ]]; then
    had_pending=1
  elif [[ -r "$state_file" ]] && IFS= read -r applied_key < "$state_file" && [[ "$applied_key" == "$reconcile_key" ]]; then
    return 0
  fi

  engine_dir="${ZF_ENGINE_LIVE:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)}"
  if apply_output="$(AGENT_HOME="$agent_home" ZF_REPO_DIR="$repo_dir" \
    bash "$engine_dir/apply-model-policy-default.sh" 2>&1)"; then
    if [[ ! -f "$live_file" ]] || ! live_digest="$(sha256sum -- "$live_file")"; then
      reason="could not fingerprint synchronized live model policy"
      model_policy_fast_forward_failed "$agent_home" "$repo_key" "repo=$repo_dir reason=$reason"
      echo "model-policy-sync: $reason" >&2
      return 1
    fi
    live_digest="${live_digest%% *}"
    if reconcile_key="$(printf '%s\0' "$policy_file" "$default_digest" "$live_digest" | sha256sum)"; then
      reconcile_key="${reconcile_key%% *}"
    else
      reason="could not fingerprint synchronized model policy state"
      model_policy_fast_forward_failed "$agent_home" "$repo_key" "repo=$repo_dir reason=$reason"
      echo "model-policy-sync: $reason" >&2
      return 1
    fi
    if ! printf '%s\n' "$reconcile_key" > "$state_file"; then
      reason="could not record successful model policy reconciliation"
      model_policy_fast_forward_failed "$agent_home" "$repo_key" "repo=$repo_dir reason=$reason"
      echo "model-policy-sync: $reason" >&2
      return 1
    fi
    if [[ -e "$pending_file" ]]; then
      model_policy_fast_forward_recovered "$agent_home" "$repo_key" \
        "repo=$repo_dir live policy synchronized to landed default" || return 1
    fi
    if [[ "$default_changed" == 1 || "$had_pending" == 1 ]]; then
      echo 'model-policy-sync: validated deployed default and synchronized live model policy' >&2
    fi
    return 0
  else
    apply_status=$?
  fi
  reason="$(tail -n 1 <<< "$apply_output" | tr '\r\n\t' '   ' | cut -c1-240)"
  [[ -n "$reason" ]] || reason="apply exited $apply_status"
  model_policy_fast_forward_failed "$agent_home" "$repo_key" \
    "repo=$repo_dir apply_status=$apply_status reason=$reason"
  echo "model-policy-sync: apply failed (status=$apply_status reason=$reason)" >&2
  return 1
}
