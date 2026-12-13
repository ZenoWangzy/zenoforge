manifest_file_size() {
  local size
  if size="$(stat -c %s -- "$1" 2>/dev/null)"; then
    printf '%s\n' "$size"
  else
    stat -f %z "$1"
  fi
}

manifest_write_count() {
  local count_file="$1" count="$2" count_tmp="${1}.tmp.$$"
  if printf '%s\n' "$count" > "$count_tmp" && mv -f -- "$count_tmp" "$count_file"; then
    return 0
  fi
  rm -f -- "$count_tmp"
  return 1
}

manifest_recover_pending() {
  local pending_file="$1" count_file="$2" old_size record_size next_count actual_size expected_size current_count manifest_tmp
  [ -e "$pending_file" ] || return 0
  IFS=' ' read -r old_size record_size next_count < "$pending_file" || return 1
  [[ "$old_size" =~ ^[0-9]+$ && "$record_size" =~ ^[1-9][0-9]*$ && "$next_count" =~ ^[1-9][0-9]*$ ]] || return 1
  old_size=$((10#$old_size))
  record_size=$((10#$record_size))
  next_count=$((10#$next_count))
  actual_size="$(manifest_file_size "$MANIFEST")" || return 1
  expected_size=$((old_size + record_size))
  (( actual_size >= old_size && actual_size <= expected_size )) || return 1
  if (( actual_size > old_size && actual_size < expected_size )); then
    manifest_tmp="${MANIFEST}.tmp.$$"
    if head -c "$old_size" "$MANIFEST" > "$manifest_tmp" && mv -f -- "$manifest_tmp" "$MANIFEST"; then
      actual_size="$old_size"
    else
      rm -f -- "$manifest_tmp"
      return 1
    fi
  fi
  if (( actual_size == old_size )); then
    rm -f -- "$pending_file"
    return $?
  fi
  if [ -e "$count_file" ]; then
    current_count="$(cat "$count_file")" || return 1
    [[ "$current_count" =~ ^[0-9]+$ ]] || return 1
    current_count=$((10#$current_count))
    (( current_count <= next_count )) || return 1
  else
    current_count=$((next_count - 1))
  fi
  if (( current_count < next_count )); then
    manifest_write_count "$count_file" "$next_count" || return 1
  fi
  rm -f -- "$pending_file"
}

manifest_record() {
  local action="$1" name="$2" head="$3" detail="${4:-}"
  local max_lines="${ZF_WORKTREE_CLEANUP_MANIFEST_MAX_LINES:-20000}"
  local lock_file="${MANIFEST}.lock" count_file="${MANIFEST}.count" pending_file="${MANIFEST}.pending"
  local cumulative next_count manifest_tmp pending_tmp manifest_size record record_size status=0
  [[ "$max_lines" =~ ^[0-9]+$ ]] || return 2
  max_lines=$((10#$max_lines))
  mkdir -p -- "$(dirname -- "$MANIFEST")" || return 1
  exec 9>>"$lock_file" || return 1
  flock -x 9 || { exec 9>&-; return 1; }
  if [ ! -s "$MANIFEST" ]; then
    printf 'time_utc\taction\tname\thead_sha\tdetail\n' > "$MANIFEST" || status=1
  fi
  if [ "$status" -eq 0 ]; then
    manifest_recover_pending "$pending_file" "$count_file" || status=1
  fi
  if [ "$status" -eq 0 ]; then
    if [ -e "$count_file" ]; then
      cumulative="$(cat "$count_file")" || status=1
      [[ "$cumulative" =~ ^[0-9]+$ ]] || status=1
    else
      cumulative="$(awk 'END { print (NR > 0 ? NR - 1 : 0) }' "$MANIFEST")" || status=1
    fi
  fi
  if [ "$status" -eq 0 ]; then
    cumulative=$((10#$cumulative))
    next_count=$((cumulative + 1))
    record="$(printf '%s\t%s\t%s\t%s\t%s' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$action" "$name" "$head" "$detail")"
    manifest_size="$(manifest_file_size "$MANIFEST")" || status=1
    record_size="$(printf '%s\n' "$record" | wc -c)"
    record_size="${record_size//[[:space:]]/}"
  fi
  if [ "$status" -eq 0 ]; then
    pending_tmp="${pending_file}.tmp.$$"
    if printf '%s %s %s\n' "$manifest_size" "$record_size" "$next_count" > "$pending_tmp" \
      && mv -f -- "$pending_tmp" "$pending_file"; then
      :
    else
      rm -f -- "$pending_tmp"
      status=1
    fi
  fi
  if [ "$status" -eq 0 ]; then
    printf '%s\n' "$record" >> "$MANIFEST" || status=1
  fi
  if [ "$status" -eq 0 ]; then
    manifest_write_count "$count_file" "$next_count" || status=1
  fi
  if [ "$status" -eq 0 ]; then
    rm -f -- "$pending_file" || status=1
  fi
  if [ "$status" -eq 0 ] && (( next_count > max_lines )); then
    manifest_tmp="${MANIFEST}.tmp.$$"
    if { head -n 1 "$MANIFEST" && tail -n +2 "$MANIFEST" | tail -n "$max_lines"; } > "$manifest_tmp" \
      && mv -f -- "$manifest_tmp" "$MANIFEST"; then
      :
    else
      rm -f -- "$manifest_tmp"
      status=1
    fi
  fi
  flock -u 9 || status=1
  exec 9>&-
  return "$status"
}
