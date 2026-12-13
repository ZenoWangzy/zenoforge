load_main_patch_ids() {
  local batch_limit="$1" batches=0
  local index_dir="$REAP_PROGRESS_PREFIX.patchids" state_file commits_file ids_file
  local current_head indexed_head pending_head cursor total batch_end remaining reserve chunk_reserve
  local state_version state_cursor tmp_ids batch_ids batch_status loaded_pending_head=""
  local cache_existed=0 invalidated=0
  local -a state_lines=() pending_commits=() batch_commits=()
  state_file="$index_dir/state"
  commits_file="$index_dir/commits"
  ids_file="$index_dir/ids"
  [ -d "$index_dir" ] && cache_existed=1
  mkdir -p -- "$index_dir" || return 1

  if [ ! -f "$state_file" ]; then
    : > "$ids_file" || return 1
    main_patch_index_write_state "$index_dir" - - 0 || return 1
    if [ "$cache_existed" = 1 ]; then invalidated=1; fi
  else
    mapfile -t state_lines < "$state_file" || return 1
    if [ "${#state_lines[@]}" -ne 4 ] || [ "${state_lines[0]}" != v1 ] \
      || { [ "${state_lines[1]}" != - ] && ! [[ "${state_lines[1]}" =~ ^[0-9a-f]{40,64}$ ]]; } \
      || { [ "${state_lines[2]}" != - ] && ! [[ "${state_lines[2]}" =~ ^[0-9a-f]{40,64}$ ]]; } \
      || ! [[ "${state_lines[3]}" =~ ^[0-9]+$ ]] || [ ! -f "$ids_file" ]; then
      : > "$ids_file" || return 1
      rm -f -- "$commits_file" || return 1
      main_patch_index_write_state "$index_dir" - - 0 || return 1
      invalidated=1
    fi
  fi
  if [ "$invalidated" = 1 ]; then
    say "reap deferred; main patch index cache invalidated"
    printf 'progress=main-patch-index state=invalidated\n'
    return 3
  fi

  while :; do
    current_head="$(git -C "$REPO" rev-parse --verify refs/remotes/origin/main 2>/dev/null)" || return 1
    mapfile -t state_lines < "$state_file" || return 1
    state_version="${state_lines[0]}"
    indexed_head="${state_lines[1]}"
    pending_head="${state_lines[2]}"
    state_cursor="${state_lines[3]}"
    [[ "$state_version" = v1 && "$state_cursor" =~ ^[0-9]+$ ]] || return 1
    cursor=$((10#$state_cursor))

    if [ "$pending_head" != - ]; then
      if ! [[ "$pending_head" =~ ^[0-9a-f]{40,64}$ ]] || [ ! -f "$commits_file" ]; then
        : > "$ids_file" || return 1
        rm -f -- "$commits_file" || return 1
        main_patch_index_write_state "$index_dir" - - 0 || return 1
        say "reap deferred; incomplete main patch index state reset"
        printf 'progress=main-patch-index state=invalidated\n'
        return 3
      fi
      if [ "$pending_head" != "$current_head" ] \
        && ! git -C "$REPO" merge-base --is-ancestor "$pending_head" "$current_head" 2>/dev/null; then
        : > "$ids_file" || return 1
        rm -f -- "$commits_file" || return 1
        main_patch_index_write_state "$index_dir" - - 0 || return 1
        say "reap deferred; origin/main rewrote during patch indexing"
        printf 'progress=main-patch-index state=rewritten\n'
        return 3
      fi
    elif [ "$indexed_head" != - ]; then
      if [ "$indexed_head" = "$current_head" ]; then
        MAIN_PATCH_INDEXED_HEAD="$indexed_head"
        MAIN_PATCH_IDS="$(cat -- "$ids_file")" || return 1
        return 0
      fi
      if ! git -C "$REPO" merge-base --is-ancestor "$indexed_head" "$current_head" 2>/dev/null; then
        : > "$ids_file" || return 1
        rm -f -- "$commits_file" || return 1
        main_patch_index_write_state "$index_dir" - - 0 || return 1
        say "reap deferred; origin/main is not a descendant of the indexed snapshot"
        printf 'progress=main-patch-index state=rewritten\n'
        return 3
      fi
      main_patch_index_prepare_pending "$index_dir" "$current_head" "$indexed_head" || return $?
      continue
    else
      main_patch_index_prepare_pending "$index_dir" "$current_head" - || return $?
      continue
    fi

    if [ "$loaded_pending_head" != "$pending_head" ]; then
      mapfile -t pending_commits < "$commits_file" || return 1
      total="${#pending_commits[@]}"
      loaded_pending_head="$pending_head"
    fi
    if (( cursor > total )); then
      : > "$ids_file" || return 1
      rm -f -- "$commits_file" || return 1
      main_patch_index_write_state "$index_dir" - - 0 || return 1
      say "reap deferred; main patch index cursor exceeded its snapshot"
      printf 'progress=main-patch-index state=invalidated\n'
      return 3
    fi
    if (( cursor == total )); then
      indexed_head="$pending_head"
      main_patch_index_write_state "$index_dir" "$indexed_head" - 0 || return 1
      rm -f -- "$commits_file" || return 1
      loaded_pending_head=""
      continue
    fi

    reserve="$(reap_remote_batch_reserve_seconds)" || return 1
    chunk_reserve=$((LIFECYCLE_GIT_TIMEOUT_SECONDS + LIFECYCLE_GIT_KILL_AFTER_SECONDS))
    remaining="$(reap_budget_remaining_seconds)" || return 1
    if (( remaining <= reserve + chunk_reserve || (batch_limit > 0 && batches >= batch_limit) )); then
      say "reap deferred; main patch index at $cursor/$total, preserving $reserve seconds for remote lease/readback"
      printf 'progress=main-patch-index indexed=%s pending=%s cursor=%s total=%s remaining_seconds=%s reserve_seconds=%s\n' \
        "$indexed_head" "$pending_head" "$cursor" "$total" "$remaining" "$reserve"
      return 3
    fi

    batch_end=$((cursor + 64))
    (( batch_end > total )) && batch_end="$total"
    batch_commits=("${pending_commits[@]:cursor:batch_end-cursor}")
    if batch_ids="$(timeout -k "$LIFECYCLE_GIT_KILL_AFTER_SECONDS" "$LIFECYCLE_GIT_TIMEOUT_SECONDS" \
      bash -c 'set -o pipefail; repo="$1"; shift; git -C "$repo" show --binary --no-ext-diff --format="commit %H" -p "$@" | git -C "$repo" patch-id --stable | awk '\''{print $1}'\''' \
      _ "$REPO" "${batch_commits[@]}")"; then
      :
    else
      batch_status=$?
      say "reap deferred; patch-id batch timed out or failed at $cursor/$total (status=$batch_status)"
      printf 'progress=main-patch-index indexed=%s pending=%s cursor=%s total=%s state=batch-incomplete\n' \
        "$indexed_head" "$pending_head" "$cursor" "$total"
      return 3
    fi
    tmp_ids="$ids_file.tmp.$$"
    cat -- "$ids_file" > "$tmp_ids" || { rm -f -- "$tmp_ids"; return 1; }
    if [ -n "$batch_ids" ]; then printf '%s\n' "$batch_ids" >> "$tmp_ids" || { rm -f -- "$tmp_ids"; return 1; }; fi
    LC_ALL=C sort -u "$tmp_ids" -o "$tmp_ids" || { rm -f -- "$tmp_ids"; return 1; }
    mv -f -- "$tmp_ids" "$ids_file" || return 1
    cursor="$batch_end"
    main_patch_index_write_state "$index_dir" "$indexed_head" "$pending_head" "$cursor" || return 1
    batches=$((batches + 1))
  done
}

main_patch_index_write_state() {
  local index_dir="$1" indexed_head="$2" pending_head="$3" cursor="$4" tmp
  tmp="$index_dir/state.tmp.$$"
  printf 'v1\n%s\n%s\n%s\n' "$indexed_head" "$pending_head" "$cursor" > "$tmp" \
    && mv -f -- "$tmp" "$index_dir/state" || { rm -f -- "$tmp"; return 1; }
}

main_patch_index_prepare_pending() {
  local index_dir="$1" pending_head="$2" base_head="$3" tmp status
  tmp="$index_dir/commits.tmp.$$"
  if [ "$base_head" = - ]; then
    if timeout -k "$LIFECYCLE_GIT_KILL_AFTER_SECONDS" "$LIFECYCLE_GIT_TIMEOUT_SECONDS" \
      git -C "$REPO" rev-list --no-merges "$pending_head" > "$tmp"; then
      :
    else
      status=$?
      rm -f -- "$tmp"
      say "reap deferred; could not list main patch-index commits (status=$status)"
      printf 'progress=main-patch-index pending=%s state=commit-list-incomplete\n' "$pending_head"
      return 3
    fi
  else
    if timeout -k "$LIFECYCLE_GIT_KILL_AFTER_SECONDS" "$LIFECYCLE_GIT_TIMEOUT_SECONDS" \
      git -C "$REPO" rev-list --no-merges "$pending_head" "^$base_head" > "$tmp"; then
      :
    else
      status=$?
      rm -f -- "$tmp"
      say "reap deferred; could not list main patch-index delta (status=$status)"
      printf 'progress=main-patch-index indexed=%s pending=%s state=delta-list-incomplete\n' "$base_head" "$pending_head"
      return 3
    fi
  fi
  mv -f -- "$tmp" "$index_dir/commits" || { rm -f -- "$tmp"; return 1; }
  if [ "$base_head" = - ]; then
    main_patch_index_write_state "$index_dir" - "$pending_head" 0 || return 1
  else
    main_patch_index_write_state "$index_dir" "$base_head" "$pending_head" 0 || return 1
  fi
  if [ ! -s "$index_dir/commits" ]; then
    main_patch_index_write_state "$index_dir" "$pending_head" - 0 || return 1
    rm -f -- "$index_dir/commits" || return 1
  fi
}
