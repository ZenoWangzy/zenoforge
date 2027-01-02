head_notes_luna_root() {
  if [[ ${ZF_FACTORY_CONFIGURED:-0} == 1 && -n ${ZF_FACTORY_HOST_STATE_ROOT:-} ]]; then
    printf '%s/scratch/luna\n' "$ZF_FACTORY_HOST_STATE_ROOT"
  elif [[ -n ${WORKER_SCRATCH_ROOT:-} ]]; then
    printf '%s/luna\n' "$WORKER_SCRATCH_ROOT"
  elif [[ -n ${ZF_FACTORY_HOST_STATE_ROOT:-} ]]; then
    printf '%s/scratch/luna\n' "$ZF_FACTORY_HOST_STATE_ROOT"
  else
    printf '%s/.zenoforge/scratch/luna\n' "${HOME:?}"
  fi
}

head_notes_report_dir() {
  local report_dir
  if [[ -n ${ZF_HEAD_NOTE_REPORTS_DIR:-} ]]; then
    report_dir=$ZF_HEAD_NOTE_REPORTS_DIR
  elif [[ -n ${ZF_STATE_HOME:-} ]]; then
    report_dir="$ZF_STATE_HOME/work/reports"
  elif [[ ${ZF_FACTORY_CONFIGURED:-0} == 1 && -n ${ZF_FACTORY_STATE_ROOT:-} ]]; then
    report_dir="$ZF_FACTORY_STATE_ROOT/work/reports"
  elif [[ -n ${ZF_FACTORY_STATE_ROOT:-} ]]; then
    report_dir="$ZF_FACTORY_STATE_ROOT/state/work/reports"
  else
    report_dir="${HOME:?}/.zenoforge/state/work/reports"
  fi
  [[ $report_dir == /* ]] || {
    printf 'head-notes: report directory must be absolute\n' >&2
    return 1
  }
  printf '%s\n' "$report_dir"
}

head_notes_worker_running() {
  local worker_dir=$1 key=$2 pid unit
  [[ -d $worker_dir && ! -e $worker_dir/rc ]] || return 1
  pid=$(cat "$worker_dir/worker.pid" 2>/dev/null || true)
  if [[ $pid =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
    return 0
  fi
  unit=$key
  [[ -z ${ZF_FACTORY_NAME:-} ]] || unit="$ZF_FACTORY_NAME-$key"
  command -v systemctl >/dev/null 2>&1 && systemctl --user is-active --quiet "$unit" >/dev/null 2>&1
}

head_notes_events_identity() {
  python3 -c 'import os,sys; stat=os.stat(sys.argv[1]); print(f"{stat.st_dev}:{stat.st_ino}")' "$1" 2>/dev/null
}

head_notes_append_if_missing() {
  local report=$1 line=$2
  grep -Fqx -- "$line" "$report" 2>/dev/null && return 0
  mkdir -p "${report%/*}" || return 1
  if [[ -s $report ]] && [[ $(tail -c 1 -- "$report") != $'\n' ]]; then
    printf '\n' >> "$report" || return 1
  fi
  printf '%s\n' "$line" >> "$report"
}

head_notes_events_contain_body() {
  local events_file=$1 body=$2 event_line_count=$3
  [[ $event_line_count =~ ^[0-9]+$ ]] || return 1
  [[ -s $events_file ]] || return 1
  tail -n "+$((event_line_count + 1))" -- "$events_file" |
    jq -Rr 'fromjson? | .. | strings' 2>/dev/null | grep -F -- "$body" >/dev/null 2>&1
}

head_notes_append_ledger() {
  local worker_dir=$1 record=$2 ledger line_count
  ledger="$worker_dir/head-notes.jsonl"
  if [[ -f $ledger ]]; then
    line_count=$(wc -l < "$ledger") || return 1
  else
    line_count=0
  fi
  if (( line_count >= 256 )); then
    printf 'zf-head-note: 指令账本已满 256 条；请用新任务书重派\n' >&2
    return 1
  fi
  printf '%s\n' "$record" >> "$ledger"
}

head_notes_sync_worker() (
  local worker_dir=$1 key=$2 reports_dir=$3 now_epoch=$4 stamp=$5
  local ledger="$worker_dir/head-notes.jsonl" report="$reports_dir/$key.md" next="$worker_dir/head-notes.next"
  local record line marker body sent_at_epoch event_line_count event_byte_count current_line_count current_byte_count
  local event_identity current_identity status
  [[ -s $ledger ]] || return 0
  mkdir -p "$reports_dir" || return 1
  exec 9>>"$worker_dir/head-notes.lock" || return 1
  flock -x 9 || return 1
  : > "$next" || return 1
  while IFS= read -r record; do
    [[ -n $record ]] || continue
    line=$(jq -er '.line | strings' <<< "$record" 2>/dev/null) || continue
    marker=$(jq -er '.marker | strings' <<< "$record" 2>/dev/null) || continue
    body=$(jq -er '.body | strings' <<< "$record" 2>/dev/null) || body=${line#"$marker："}
    [[ $body != "$line" ]] || continue
    sent_at_epoch=$(jq -er '.sent_at_epoch | numbers' <<< "$record" 2>/dev/null) || continue
    event_line_count=$(jq -er '.events_line_count | numbers' <<< "$record" 2>/dev/null) || event_line_count=0
    event_byte_count=$(jq -er '.events_byte_count | numbers' <<< "$record" 2>/dev/null) || event_byte_count=0
    event_identity=$(jq -er '.events_identity | strings' <<< "$record" 2>/dev/null) || event_identity=missing
    current_identity=$(head_notes_events_identity "$worker_dir/events.jsonl" 2>/dev/null) || current_identity=missing
    current_line_count=0
    current_byte_count=0
    if [[ -f $worker_dir/events.jsonl ]]; then
      current_line_count=$(wc -l < "$worker_dir/events.jsonl") || return 1
      current_byte_count=$(wc -c < "$worker_dir/events.jsonl") || return 1
    fi
    if [[ $event_identity != "$current_identity" ]] || (( current_line_count < event_line_count || current_byte_count < event_byte_count )); then
      event_line_count=0
    fi
    status=$(jq -er '.status | strings' <<< "$record" 2>/dev/null) || status=pending
    if ! grep -Fqx -- "$line" "$report" 2>/dev/null; then
      head_notes_append_if_missing "$report" "$line" || return 1
      printf 'HEAD-NOTE-RESTORED worker=%s note=%s\n' "$key" "$marker"
    fi
    if [[ $status == pending ]]; then
      if head_notes_events_contain_body "$worker_dir/events.jsonl" "$body" "$event_line_count"; then
        record=$(jq -c '.status = "acknowledged"' <<< "$record") || return 1
      elif (( now_epoch - sent_at_epoch >= 600 )); then
        record=$(jq -c '.status = "notified"' <<< "$record") || return 1
        printf '%s HEAD-NOTE-UNREAD worker=%s note=%s 停掉并用新任务书重派\n' "$stamp" "$key" "$marker"
      fi
    fi
    printf '%s\n' "$record" >> "$next" || return 1
  done < "$ledger"
  mv -- "$next" "$ledger"
)
