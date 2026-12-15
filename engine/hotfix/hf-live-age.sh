#!/usr/bin/env bash
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$here/../lib.d/transport.sh"
unset GH_TOKEN

state="${ZF_HOTFIX_STATE:-$HOME/.zenoforge/state/hotfix-live}"
ledger="$state/ledger.tsv"
agent_home="${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}"
event_ledger="$agent_home/hotfix-live.jsonl"
if [[ ! -f $ledger && ! -f $event_ledger ]]; then
  echo 'hf-live-age: no live-hotfix ledger is available'
  exit 0
fi

now="${HF_NOW:-$(date -u +%s)}"
[[ $now =~ ^[0-9]+$ ]] || { echo 'hf-live-age: HF_NOW must be an epoch timestamp' >&2; exit 2; }

declare -A first_at row_count pr_state pr_age row_prs
declare -a prs=() durations=()
valid_timestamp() {
  [[ $1 =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}

record_live_row() {
  local at=$1 pr=$2
  if [[ -z ${first_at[$pr]+present} ]] || [[ $at < ${first_at[$pr]} ]]; then
    first_at[$pr]=$at
  fi
  if [[ -z ${row_count[$pr]+present} ]]; then
    row_count[$pr]=0
  fi
  row_count[$pr]=$((row_count[$pr] + 1))
}

if [[ -f $ledger ]]; then
  ledger_line=0
  while IFS= read -r line || [[ -n $line ]]; do
    ledger_line=$((ledger_line + 1))
    [[ -n $line ]] || continue
    IFS=$'\t' read -r at key engine_dir rel_path base_sha fix_sha extra <<< "$line"
    [[ -n $at && -n $key && -n $engine_dir && -n $rel_path && -n $base_sha && -n $fix_sha && -z ${extra:-} ]] \
      || { echo "hf-live-age: invalid ledger row $ledger_line" >&2; exit 2; }
    valid_timestamp "$at" \
      || { echo "hf-live-age: invalid timestamp on ledger row $ledger_line" >&2; exit 2; }
    row_prs=()
    rest=$key
    while [[ $rest =~ (^|[^[:alnum:]])(pr([1-9][0-9]*)) ]]; do
      token=${BASH_REMATCH[2]}
      pr=${BASH_REMATCH[3]}
      if [[ -z ${row_prs[$pr]+present} ]]; then
        row_prs[$pr]=1
        record_live_row "$at" "$pr"
      fi
      rest=${rest#*"$token"}
    done
  done < "$ledger"
fi

if [[ -f $event_ledger ]]; then
  event_rows=$(jq -r 'select(.kind == "hotfix-live" and (.pr | type == "number") and (.at | type == "string")) | [.at, (.pr | tostring)] | @tsv' "$event_ledger" 2>/dev/null) \
    || { echo 'hf-live-age: invalid hotfix event ledger' >&2; exit 2; }
  event_line=0
  while IFS=$'\t' read -r at pr extra || [[ -n $at || -n $pr || -n ${extra:-} ]]; do
    event_line=$((event_line + 1))
    [[ -n $at || -n $pr || -n ${extra:-} ]] || continue
    [[ -z ${extra:-} && $pr =~ ^[1-9][0-9]*$ ]] \
      || { echo "hf-live-age: invalid hotfix event row $event_line" >&2; exit 2; }
    valid_timestamp "$at" \
      || { echo "hf-live-age: invalid timestamp on hotfix event row $event_line" >&2; exit 2; }
    record_live_row "$at" "$pr"
  done <<< "$event_rows"
fi

if ((${#row_count[@]} == 0)); then
  echo 'hf-live-age: ledger has no PR-keyed rows'
  exit 0
fi
mapfile -t prs < <(printf '%s\n' "${!row_count[@]}" | sort -n)

for pr in "${prs[@]}"; do
  first_epoch_value=$(date -u -d "${first_at[$pr]}" +%s 2>/dev/null) \
    || { echo "hf-live-age: invalid timestamp for PR #$pr" >&2; exit 2; }
  [[ $first_epoch_value =~ ^[0-9]+$ ]] \
    || { echo "hf-live-age: invalid timestamp for PR #$pr" >&2; exit 2; }
  metadata=$(gh pr view "$pr" --json state,mergedAt 2>/dev/null) \
    || { echo "hf-live-age: cannot read PR #$pr" >&2; exit 2; }
  state_value=$(jq -er '.state | select(type == "string")' <<< "$metadata") \
    || { echo "hf-live-age: invalid GitHub state for PR #$pr" >&2; exit 2; }
  merged_at=$(jq -r '.mergedAt // empty' <<< "$metadata") \
    || { echo "hf-live-age: invalid GitHub merge time for PR #$pr" >&2; exit 2; }
  [[ $state_value == OPEN || $state_value == CLOSED ]] \
    || { echo "hf-live-age: invalid GitHub state for PR #$pr" >&2; exit 2; }
  if [[ -n $merged_at ]]; then
    merged_epoch=$(date -u -d "$merged_at" +%s 2>/dev/null) \
      || { echo "hf-live-age: invalid merge time for PR #$pr" >&2; exit 2; }
    duration=$((merged_epoch - first_epoch_value))
    if (( duration > 0 )); then
      durations+=( "$(((duration + 59) / 60))" )
    fi
    continue
  fi
  age=$((now - first_epoch_value))
  (( age >= 0 )) || { echo "hf-live-age: PR #$pr has a future live timestamp" >&2; exit 2; }
  pr_state[$pr]=$state_value
  pr_age[$pr]=$((age / 60))
done

if [[ -n ${HF_LIVE_WARN_MIN+x} ]]; then
  warning=$HF_LIVE_WARN_MIN
  warning_source='HF_LIVE_WARN_MIN override'
else
  ((${#durations[@]} > 0)) || {
    echo 'hf-live-age: no merged live-to-merge durations; set HF_LIVE_WARN_MIN' >&2
    exit 2
  }
  mapfile -t sorted_durations < <(printf '%s\n' "${durations[@]}" | sort -n)
  rank=$(((${#sorted_durations[@]} * 90 + 99) / 100))
  warning=${sorted_durations[$((rank - 1))]}
  warning_source="nearest-rank p90 of ${#durations[@]} merged live-to-merge durations"
fi
[[ $warning =~ ^[1-9][0-9]*$ ]] || { echo 'hf-live-age: warning limit must be a positive integer' >&2; exit 2; }

if [[ -n ${HF_LIVE_ESCALATE_MIN+x} ]]; then
  escalation=$HF_LIVE_ESCALATE_MIN
  escalation_source='HF_LIVE_ESCALATE_MIN override'
else
  escalation=$((warning * 2))
  escalation_source='2x warning limit'
fi
[[ $escalation =~ ^[1-9][0-9]*$ ]] || { echo 'hf-live-age: escalation limit must be a positive integer' >&2; exit 2; }
(( escalation > warning )) || { echo 'hf-live-age: escalation limit must exceed warning limit' >&2; exit 2; }

format_duration() {
  local minutes=$1 hours remainder
  hours=$((minutes / 60))
  remainder=$((minutes % 60))
  if (( hours > 0 )); then
    printf '%dh%02dm' "$hours" "$remainder"
  else
    printf '%dm' "$minutes"
  fi
}

printf 'hf-live-age: warning=%s min (%s, %s); escalation=%s min (%s)\n' \
  "$warning" "$(format_duration "$warning")" "$warning_source" \
  "$escalation" "$(format_duration "$escalation")" "$escalation_source"

overdue=0
for pr in "${prs[@]}"; do
  [[ -n ${pr_age[$pr]+present} ]] || continue
  age=${pr_age[$pr]}
  (( age >= warning )) || continue
  overdue=1
  printf 'hf-live-age: ALERT PR #%s age=%s min (%s); ledger_rows=%s\n' \
    "$pr" "$age" "$(format_duration "$age")" "${row_count[$pr]}"
  (( age >= escalation )) || continue
  if [[ ${pr_state[$pr]} == OPEN ]]; then
    printf 'hf-live-age: SUGGEST queue-first PR #%s age=%s min (%s); ledger_rows=%s\n' \
      "$pr" "$age" "$(format_duration "$age")" "${row_count[$pr]}"
  else
    printf 'hf-live-age: SUGGEST retire PR #%s age=%s min (%s); ledger_rows=%s\n' \
      "$pr" "$age" "$(format_duration "$age")" "${row_count[$pr]}"
  fi
done

(( overdue == 0 )) && exit 0
exit 1
