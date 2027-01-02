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

declare -A first_at first_epoch future_pr row_count pr_state pr_age row_prs cached_state cached_duration cached_merge_epoch open_now failed_pr
declare -a prs=() durations=() candidates=() selected_prs=()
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
mkdir -p "$state" || { echo "hf-live-age: cannot create state directory $state" >&2; exit 2; }
mapfile -t prs < <(printf '%s\n' "${!row_count[@]}" | sort -n)
for pr in "${prs[@]}"; do
  first_epoch_value=$(date -u -d "${first_at[$pr]}" +%s 2>/dev/null) \
    || { echo "hf-live-age: invalid timestamp for PR #$pr" >&2; exit 2; }
  [[ $first_epoch_value =~ ^[0-9]+$ ]] \
    || { echo "hf-live-age: invalid timestamp for PR #$pr" >&2; exit 2; }
  first_epoch[$pr]=$first_epoch_value
  if (( first_epoch_value > now )); then
    future_pr[$pr]=1
    echo "hf-live-age: PR #$pr has a future live timestamp; skipping"
  fi
done

cache_file="$state/pr-cache.tsv"
cursor_file="$state/read-cursor"
if [[ -f $cache_file ]]; then
  cache_line=0
  while IFS= read -r line || [[ -n $line ]]; do
    cache_line=$((cache_line + 1))
    [[ -n $line ]] || continue
    IFS=$'\t' read -r pr cache_kind cache_value cache_epoch extra <<< "$line"
    [[ $pr =~ ^[1-9][0-9]*$ && -z ${extra:-} ]] \
      || { echo "hf-live-age: invalid PR cache row $cache_line" >&2; exit 2; }
    case "$cache_kind" in
      MERGED)
        [[ $cache_value =~ ^[0-9]+$ ]] \
          || { echo "hf-live-age: invalid merged duration for PR #$pr" >&2; exit 2; }
        [[ $cache_epoch =~ ^[0-9]+$ ]] \
          || { echo "hf-live-age: invalid merged timestamp for PR #$pr" >&2; exit 2; }
        cached_state[$pr]=MERGED
        cached_duration[$pr]=$cache_value
        cached_merge_epoch[$pr]=$cache_epoch
        ;;
      OPEN|CLOSED)
        [[ $cache_value == - && $cache_epoch == - ]] \
          || { echo "hf-live-age: invalid cached state for PR #$pr" >&2; exit 2; }
        cached_state[$pr]=$cache_kind
        cached_duration[$pr]=-
        cached_merge_epoch[$pr]=-
        ;;
      *) echo "hf-live-age: invalid cached state for PR #$pr" >&2; exit 2 ;;
    esac
  done < "$cache_file"
fi

max_reads="${HF_LIVE_MAX_PR_READS:-20}"
[[ $max_reads =~ ^([1-9][0-9]{0,2}|1000)$ ]] \
  || { echo 'hf-live-age: HF_LIVE_MAX_PR_READS must be an integer from 1 to 1000' >&2; exit 2; }
max_cached_samples=1000
read_cursor=0
read_ceiling=0
if [[ -f $cursor_file ]]; then
  IFS=$'\t' read -r read_cursor read_ceiling extra < "$cursor_file"
  [[ $read_cursor =~ ^(0|[1-9][0-9]*)$ && $read_ceiling =~ ^(0|[1-9][0-9]*)$ && -z ${extra:-} ]] \
    || { echo 'hf-live-age: invalid PR read cursor' >&2; exit 2; }
fi

open_list_failed=0
if ! open_json=$(gh pr list --state open --limit 1000 --json number 2>/dev/null); then
  echo 'hf-live-age: cannot list open PRs' >&2
  open_list_failed=1
elif ! open_numbers=$(jq -r 'if type == "array" then .[] | .number | select(type == "number") else error("invalid open PR list") end' <<< "$open_json" 2>/dev/null); then
  echo 'hf-live-age: invalid open PR list' >&2
  open_list_failed=1
else
  while IFS= read -r open_pr; do
    [[ -n $open_pr ]] || continue
    if [[ ! $open_pr =~ ^[1-9][0-9]*$ ]]; then
      echo 'hf-live-age: invalid PR number in open PR list' >&2
      open_now=()
      open_list_failed=1
      break
    fi
    open_now[$open_pr]=1
  done <<< "$open_numbers"
fi

for pr in "${prs[@]}"; do
  case "${cached_state[$pr]-}" in
    MERGED) ;;
    OPEN) candidates+=( "$pr" ) ;;
    CLOSED)
      if [[ -n ${open_now[$pr]+present} ]]; then
        cached_state[$pr]=OPEN
        cached_duration[$pr]=-
        cached_merge_epoch[$pr]=-
        candidates+=( "$pr" )
      fi
      ;;
    *)
      if [[ -n ${open_now[$pr]+present} ]]; then
        cached_state[$pr]=OPEN
        cached_duration[$pr]=-
        cached_merge_epoch[$pr]=-
      fi
      candidates+=( "$pr" )
      ;;
  esac
done

candidate_max=0
due_max=0
for pr in "${candidates[@]}"; do
  (( pr > candidate_max )) && candidate_max=$pr
  if (( pr <= read_ceiling && pr > due_max )); then due_max=$pr; fi
done
if (( read_ceiling == 0 || read_cursor >= due_max )); then
  read_cursor=0
  read_ceiling=$candidate_max
fi
for pr in "${candidates[@]}"; do
  if (( pr > read_cursor && pr <= read_ceiling && ${#selected_prs[@]} < max_reads )); then
    selected_prs+=( "$pr" )
  fi
done
for pr in "${candidates[@]}"; do
  if (( pr <= read_cursor && pr <= read_ceiling && ${#selected_prs[@]} < max_reads )); then
    selected_prs+=( "$pr" )
  fi
done

read_attempts=0
read_successes=0
for pr in "${selected_prs[@]}"; do
  [[ -n ${future_pr[$pr]+present} ]] && continue
  read_attempts=$((read_attempts + 1))
  first_epoch_value=${first_epoch[$pr]}
  if ! metadata=$(gh pr view "$pr" --json state,mergedAt 2>/dev/null); then
    echo "hf-live-age: cannot read PR #$pr" >&2
    failed_pr[$pr]=1
    continue
  fi
  if ! state_value=$(jq -er '.state | select(type == "string")' <<< "$metadata" 2>/dev/null); then
    echo "hf-live-age: invalid GitHub state for PR #$pr" >&2
    failed_pr[$pr]=1
    continue
  fi
  if ! merged_at=$(jq -r '.mergedAt // empty' <<< "$metadata" 2>/dev/null); then
    echo "hf-live-age: invalid GitHub merge time for PR #$pr" >&2
    failed_pr[$pr]=1
    continue
  fi
  if [[ $state_value != OPEN && $state_value != CLOSED ]]; then
    echo "hf-live-age: invalid GitHub state for PR #$pr" >&2
    failed_pr[$pr]=1
    continue
  fi
  if [[ -n $merged_at ]]; then
    if ! merged_epoch=$(date -u -d "$merged_at" +%s 2>/dev/null); then
      echo "hf-live-age: invalid merge time for PR #$pr" >&2
      failed_pr[$pr]=1
      continue
    fi
    duration_seconds=$((merged_epoch - first_epoch_value))
    duration=0
    (( duration_seconds > 0 )) && duration=$(((duration_seconds + 59) / 60))
    cached_state[$pr]=MERGED
    cached_duration[$pr]=$duration
    cached_merge_epoch[$pr]=$merged_epoch
    read_successes=$((read_successes + 1))
    continue
  fi
  age=$((now - first_epoch_value))
  cached_state[$pr]=$state_value
  cached_duration[$pr]=-
  cached_merge_epoch[$pr]=-
  pr_state[$pr]=$state_value
  pr_age[$pr]=$((age / 60))
  read_successes=$((read_successes + 1))
done

if ((${#selected_prs[@]} > 0)); then
  read_cursor=${selected_prs[$((${#selected_prs[@]} - 1))]}
  cursor_tmp=$(mktemp "$state/.read-cursor.XXXXXX") \
    || { echo 'hf-live-age: cannot update PR read cursor' >&2; exit 2; }
  printf '%s\t%s\n' "$read_cursor" "$read_ceiling" > "$cursor_tmp"
  if ! mv -- "$cursor_tmp" "$cursor_file"; then
    rm -- "$cursor_tmp"
    echo 'hf-live-age: cannot update PR read cursor' >&2
    exit 2
  fi
fi

cache_tmp=$(mktemp "$state/.pr-cache.XXXXXX") \
  || { echo 'hf-live-age: cannot update PR cache' >&2; exit 2; }
closed_tmp=$(mktemp "$state/.closed-cache.XXXXXX") \
  || { rm -- "$cache_tmp"; echo 'hf-live-age: cannot update PR cache' >&2; exit 2; }
merge_tmp=$(mktemp "$state/.merged-cache.XXXXXX") \
  || { rm -- "$cache_tmp" "$closed_tmp"; echo 'hf-live-age: cannot update PR cache' >&2; exit 2; }
while IFS= read -r pr; do
  [[ -n $pr ]] || continue
  case "${cached_state[$pr]}" in
    MERGED) printf '%s\t%s\t%s\n' "${cached_merge_epoch[$pr]}" "$pr" "${cached_duration[$pr]}" >> "$merge_tmp" ;;
    OPEN)
      [[ -n ${row_count[$pr]+present} ]] || continue
      printf '%s\tOPEN\t-\t-\n' "$pr" >> "$cache_tmp"
      ;;
    CLOSED)
      [[ -n ${row_count[$pr]+present} ]] || continue
      printf '%s\tCLOSED\t-\t-\n' "$pr" >> "$closed_tmp"
      ;;
  esac
done < <(printf '%s\n' "${!cached_state[@]}" | sort -n)
sort -nr -k1,1 "$closed_tmp" | awk -v limit="$max_cached_samples" 'NR <= limit { print }' >> "$cache_tmp"
sort -nr -k1,1 "$merge_tmp" | awk -v limit="$max_cached_samples" 'NR <= limit { printf "%s\tMERGED\t%s\t%s\n", $2, $3, $1 }' >> "$cache_tmp"
rm -- "$closed_tmp" "$merge_tmp"
if ! mv -- "$cache_tmp" "$cache_file"; then
  rm -- "$cache_tmp"
  echo 'hf-live-age: cannot update PR cache' >&2
  exit 2
fi

if (( (read_attempts > 0 && read_successes == 0) || (open_list_failed && read_attempts == 0) )); then
  exit 2
fi

for pr in "${prs[@]}"; do
  [[ -n ${future_pr[$pr]+present} ]] && continue
  [[ -n ${failed_pr[$pr]+present} ]] && continue
  [[ -n ${pr_state[$pr]+present} ]] && continue
  case "${cached_state[$pr]-}" in
    CLOSED)
      (( open_list_failed )) && continue
      if [[ -n ${open_now[$pr]+present} ]]; then
        pr_state[$pr]=OPEN
      else
        pr_state[$pr]=CLOSED
      fi
      ;;
    OPEN)
      pr_state[$pr]=OPEN
      ;;
    *) continue ;;
  esac
  first_epoch_value=${first_epoch[$pr]}
  age=$((now - first_epoch_value))
  pr_age[$pr]=$((age / 60))
done

if [[ -n ${HF_LIVE_WARN_MIN+x} ]]; then
  warning=$HF_LIVE_WARN_MIN
  warning_source='HF_LIVE_WARN_MIN override'
else
  durations=()
  mapfile -t durations < <(
    for pr in "${!cached_state[@]}"; do
      [[ ${cached_state[$pr]} == MERGED && ${cached_duration[$pr]} =~ ^[1-9][0-9]*$ ]] \
        && printf '%s\t%s\n' "${cached_merge_epoch[$pr]}" "${cached_duration[$pr]}"
    done | sort -nr -k1,1 | awk -v limit="$max_cached_samples" 'NR <= limit { print $2 }'
  )
  ((${#durations[@]} > 0)) || {
    echo 'hf-live-age: no merged live-to-merge durations; set HF_LIVE_WARN_MIN'
    exit 0
  }
  mapfile -t sorted_durations < <(printf '%s\n' "${durations[@]}" | sort -n)
  rank=$(((${#sorted_durations[@]} * 90 + 99) / 100))
  warning=${sorted_durations[$((rank - 1))]}
  warning_source="nearest-rank p90 of the latest ${#durations[@]} merged live-to-merge durations"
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
  printf 'hf-live-age: ALERT PR #%s age=%s min (%s); ledger_rows=%s; started_at=%s\n' \
    "$pr" "$age" "$(format_duration "$age")" "${row_count[$pr]}" "${first_at[$pr]}"
  (( age >= escalation )) || continue
  if [[ ${pr_state[$pr]} == OPEN ]]; then
    printf 'hf-live-age: SUGGEST queue-first PR #%s age=%s min (%s); ledger_rows=%s; started_at=%s\n' \
      "$pr" "$age" "$(format_duration "$age")" "${row_count[$pr]}" "${first_at[$pr]}"
  else
    printf 'hf-live-age: SUGGEST retire PR #%s age=%s min (%s); ledger_rows=%s; started_at=%s\n' \
      "$pr" "$age" "$(format_duration "$age")" "${row_count[$pr]}" "${first_at[$pr]}"
  fi
done

(( overdue == 0 )) && exit 0
exit 1
