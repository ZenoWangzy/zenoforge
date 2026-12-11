merge_lane_engine_pin_dry() {
  local repo="${REPO:-${ZF_REPO:-}}" engine_repo="${ZF_ENGINE_REPO:-ZenoWangzy/zenoforge}"
  if [[ -z "$repo" ]]; then
    scheduler_lib_context || { printf 'pin dry run: cannot determine merge repository\n' >&2; return 1; }
    repo="$SCHEDULER_LIB_REPO"
  fi
  [[ "${repo,,}" == "${engine_repo,,}" ]] || return 0
  [[ -r "$ROOT/tools/zf-pin-pr.sh" ]] || { printf 'pin dry run: merge admission tool is missing\n' >&2; return 1; }
  (cd "$ROOT" && bash "$ROOT/tools/zf-pin-pr.sh" "$@")
}

merge_lane_refusal_summary() {
  local text="$1" line
  while IFS= read -r line; do
    if [[ "$line" == *'zf-pin-dry: selected sha='*' refused:'* ]]; then printf '%s\n' "$line"; return; fi
  done <<< "$text"
  text="$(sed '/^refuse:merge-pr:[a-z][a-z0-9-]*$/d' <<< "$text")"
  text=${text//$'\n'/ }; text=${text//$'\t'/ }
  printf '%.300s\n' "$text"
}

merge_lane_refusal_class() {
  local text="$1" line
  while IFS= read -r line; do
    if [[ "$line" =~ ^refuse:merge-pr:([a-z][a-z0-9-]*)$ ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return
    fi
    if [[ "$line" == refuse:merge:head-moved || "$line" == refuse:merge:head-moved:* ]]; then
      printf 'transient\n'
      return
    fi
  done <<< "$text"
  printf 'other\n'
}

merge_lane_refusal_moved_head() {
  local text="$1" line
  while IFS= read -r line; do
    if [[ "$line" =~ ^refuse:merge:head-moved:([0-9a-f]{40,64})([[:space:]]|$) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return
    fi
  done <<< "$text"
}

merge_lane_refusal_repair_detail() {
  local text="$1" line reason='' action='' separator='; fix: '
  while IFS= read -r line; do
    [[ "$line" == refusing\ to\ merge\ PR\ #* ]] || continue
    reason="${line%%"$separator"*}"
    [[ "$line" != *"$separator"* ]] || action="${line#*"$separator"}"
    break
  done <<< "$text"
  if [[ -n "$reason" ]]; then
    printf '%s%s\n' "$reason" "${action:+; fix: $action}"
  else
    merge_lane_refusal_summary "$text"
  fi
}

merge_lane_record_refusal() {
  local id="$1" pr="$2" text="$3" head="${4:-}" class summary repair_detail update attempts=0 retry_attempt=0 retry_limit=3 note moved_head
  class="$(merge_lane_refusal_class "$text")"
  summary="$(merge_lane_refusal_summary "$text")"
  moved_head="$(merge_lane_refusal_moved_head "$text")"
  [[ "$head" =~ $SHA_RE ]] || head="$(unit_field "$id" '.approved_sha // empty')"
  [[ "$head" =~ $SHA_RE ]] || head="$moved_head"
  update="$(hist merge-refused "class=$class") | .history[-1].class=$(js "$class")"
  [[ ! "$head" =~ $SHA_RE ]] || update+=" | .history[-1].head=$(js "$head")"
  if [[ "$moved_head" =~ $SHA_RE && "$moved_head" == "$head" ]]; then
    note="The approved PR head moved during merge admission; wait for a new head and review."
    update+=" | .history[-1].cause=\"head-moved\" | if .stage == \"ready-to-merge\" and .approved_sha == $(js "$head") then .approved_sha=null | .stage=\"parked\" | .parked_reason=\"merge-head-moved\" | .unpark_condition=\"the PR head changes\" | .parked_from_stage=\"rereview-pending\" | .stop_loss_park_head=$(js "$head") | .note=$(js "$note") else . end"
  elif [[ "$class" == fix ]]; then
    repair_detail="$(merge_lane_refusal_repair_detail "$text")"
    update+=" | .approved_sha=null | .repair_hint=$(js "Merge lane refusal requires a fix: $repair_detail. Repair the stated cause on this existing PR branch, push the fix, and let PR CI validate the new head.") | .stage=\"repair-pending\""
  elif [[ "$class" == transient && "$head" =~ $SHA_RE ]]; then
    attempts="$(unit_field "$id" "[(.history // [])[] | select(.stage == \"merge-refused\" and .class == \"transient\" and .head == $(js "$head"))] | length")"
    [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
    retry_attempt=$((attempts + 1))
    note="Transient merge refusal after $retry_attempt attempts: $summary"
    update+=" | .history[-1].retry_attempt=$retry_attempt | .history[-1].retry_limit=$retry_limit | .history[-1].retry_reason=$(js "$summary")"
    if (( retry_attempt >= retry_limit )); then
      update+=" | if .stage == \"ready-to-merge\" and .approved_sha == $(js "$head") then .stage=\"parked\" | .parked_reason=\"merge-transient-exhausted\" | .unpark_condition=\"the PR head changes\" | .parked_from_stage=\"ready-to-merge\" | .stop_loss_park_head=$(js "$head") | .note=$(js "$note") else . end"
    fi
  fi
  say "merge skipped PR#$pr (synchronous squash merge failed: $summary; class=$class)"
  set_unit "$id" "$update" || return $?
  if [[ "$class" == fix ]]; then
    say "merge refusal PR#$pr class=fix -> repair-pending"
  elif [[ "$moved_head" =~ $SHA_RE && "$moved_head" == "$head" ]]; then
    say "merge refusal PR#$pr class=transient cause=head-moved -> parked until new head, then rereview"
  elif [[ "$class" == transient && "$head" =~ $SHA_RE ]]; then
    if (( retry_attempt >= retry_limit )); then
      say "merge refusal PR#$pr class=transient attempts=$retry_attempt/$retry_limit -> parked until head changes"
    else
      say "merge refusal PR#$pr class=transient attempts=$retry_attempt/$retry_limit -> retry next pass"
    fi
  fi
}

merge_lane_pin_update() {
  [[ "$3" == 73 ]] || return 0
  ci_update_branch "$1" "$2" || :
}

engine_batch_land() {
  local repo script merge_root limit max_prs mtimeout deadline fd list n head draft mergeable try out rc refusal_class landed=0 skipped=0 GH_REPO
  [[ "$(jqf -r '.engine_batch_land.enabled // false' <<<"$CFG")" == true ]] || return 0
  repo="$(jqf -r '.engine_batch_land.repo // "ZenoWangzy/zenoforge"' <<<"$CFG")"
  GH_REPO="$repo"; export GH_REPO
  script="$(jqf -r '.engine_batch_land.merge_script // empty' <<<"$CFG")"
  limit="$(jqf -r '.engine_batch_land.limit_seconds // 240' <<<"$CFG")"; [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=240
  max_prs="$(jqf -r '.engine_batch_land.max_per_pass // 5' <<<"$CFG")"; [[ "$max_prs" =~ ^[1-9][0-9]*$ ]] || max_prs=5
  mtimeout="$(jqf -r '.engine_batch_land.merge_timeout_seconds // 560' <<<"$CFG")"; [[ "$mtimeout" =~ ^[1-9][0-9]*$ ]] || mtimeout=560
  if [[ ! -f "$script" ]]; then
    say "engine batch land: merge_script ${script:-unset} is missing; nothing landed"
    return 0
  fi
  merge_root="$(git -C "$(dirname -- "$script")" rev-parse --show-toplevel 2>/dev/null)" || merge_root=''
  if [[ -z "$merge_root" ]]; then
    say "engine batch land: merge_script $script is outside a Git checkout; nothing landed"
    return 0
  fi
  exec {fd}>"$A/.engine-batch-land.lock" || return 0
  if ! flock -n "$fd"; then exec {fd}>&-; say "engine batch land busy: pass skipped"; return 0; fi
  deadline=$((SECONDS + limit))
  if ! list="$(gh pr list -R "$repo" --state open --base main --limit 50 --json number,headRefOid,isDraft,mergeable 2>/dev/null)" \
    || ! jqf -e 'type == "array"' <<<"$list" >/dev/null 2>&1; then
    exec {fd}>&-; say "engine batch land: could not list open PRs of $repo"; return 0
  fi
  while IFS=$'\t' read -r n head draft mergeable; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    if (( SECONDS >= deadline || landed >= max_prs )); then say "engine batch land: pass limit reached before PR#$n; it waits for the next pass"; break; fi
    if [[ "$draft" == true ]]; then say "engine batch land PR#$n skipped: draft"; skipped=$((skipped + 1)); continue; fi
    # GitHub recomputes mergeability after each merge: UNKNOWN is read again, a few seconds apart.
    for try in 1 2 3 4 5 6; do
      [[ "$mergeable" == UNKNOWN ]] || break
      read -r -t "${ENGINE_BATCH_LAND_UNKNOWN_WAIT:-5}" <> <(:) || :
      mergeable="$(gh pr view "$n" -R "$repo" --json mergeable -q .mergeable 2>/dev/null)" || mergeable=UNKNOWN
    done
    if [[ "$mergeable" != MERGEABLE ]]; then say "engine batch land PR#$n skipped: mergeable=${mergeable:-unknown}"; skipped=$((skipped + 1)); continue; fi
    if ! pr_branch_writer_gate "" "$n" "$head"; then say "engine batch land PR#$n skipped: branch ownership"; skipped=$((skipped + 1)); continue; fi
    rc=0; out="$(cd "$merge_root" && GH_REPO="$repo" timeout -k 10 "$mtimeout" bash "$script" "$n" "$head" 2>&1)" || rc=$?
    if (( rc == 0 )); then
      landed=$((landed + 1)); say "engine batch land PR#$n merged (head ${head:0:12})"
    else
      refusal_class="$(merge_lane_refusal_class "$out")"
      skipped=$((skipped + 1)); say "engine batch land PR#$n skipped: merge-pr rc=$rc: $(merge_lane_refusal_summary "$out") class=$refusal_class"
      (cd "$merge_root" && GH_REPO="$repo" merge_lane_pin_update "$n" "$head" "$rc")
    fi
  done < <(jqf -r 'sort_by(.number) | .[] | [.number, .headRefOid, (.isDraft | tostring), .mergeable] | @tsv' <<<"$list")
  exec {fd}>&-
  say "engine batch land done landed=$landed skipped=$skipped"
}
