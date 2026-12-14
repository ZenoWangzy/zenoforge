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

engine_batch_land_ci_state() {
  local pr="$1" repo="$2" checks
  checks="$(gh pr checks "$pr" --repo "$repo" --json name,bucket 2>/dev/null)" || :
  if ! jq -e 'type == "array" and length > 0 and all(.[]; (.bucket | type) == "string")' <<<"$checks" >/dev/null 2>&1; then
    printf 'unknown\n'
  elif jq -e 'any(.[]; .bucket == "pending")' <<<"$checks" >/dev/null 2>&1; then
    printf 'pending\n'
  elif jq -e 'any(.[]; .bucket == "fail" or .bucket == "cancel")' <<<"$checks" >/dev/null 2>&1; then
    printf 'red\n'
  else
    printf 'green\n'
  fi
}

engine_batch_land_pr_json() {
  gh pr view "$1" --repo "$2" --json state,headRefOid,isDraft,mergeable,headRefName,body 2>/dev/null
}

engine_batch_land_members_from_body() {
  awk '$1 == "Member" && $2 == "head" {
    n=$3; sha=$4; sub(/^#/, "", n); sub(/:$/, "", n)
    if (n ~ /^[1-9][0-9]*$/ && sha ~ /^[0-9a-f]+$/ && length(sha) >= 40 && length(sha) <= 64) print n ":" sha
  }' <<<"$1"
}

engine_batch_land_numbers() {
  awk '{ for (i=1; i<=NF; i++) { split($i, pair, ":"); if (pair[1] ~ /^[1-9][0-9]*$/) { printf "%s%s", separator, pair[1]; separator=" " } } } END { print "" }' <<<"$1"
}

engine_batch_land_refresh_members() {
  local repo="$1" numbers="$2" n source state head members=''
  for n in $numbers; do
    source="$(engine_batch_land_pr_json "$n" "$repo")" || source=''
    state="$(jq -r '.state // empty' <<<"$source" 2>/dev/null)"
    head="$(jq -r '.headRefOid // empty' <<<"$source" 2>/dev/null)"
    if [[ "$state" == OPEN && "$head" =~ $SHA_RE ]]; then members+=" $n:$head"; fi
  done
  sed 's/^[[:space:]]*//' <<<"$members"
}

engine_batch_land_merge_call() {
  local repo="$1" merge_root="$2" script="$3" timeout_seconds="$4" pr="$5" head="$6"
  ENGINE_BATCH_MERGE_RC=0
  ENGINE_BATCH_MERGE_OUT="$(cd "$merge_root" && GH_REPO="$repo" timeout -k 10 "$timeout_seconds" bash "$script" "$pr" "$head" 2>&1)" || ENGINE_BATCH_MERGE_RC=$?
}

engine_batch_land_single() {
  local repo="$1" script="$2" merge_root="$3" timeout_seconds="$4" pr="$5" head="$6" rc
  engine_batch_land_merge_call "$repo" "$merge_root" "$script" "$timeout_seconds" "$pr" "$head"
  rc="$ENGINE_BATCH_MERGE_RC"
  if (( rc == 0 )); then
    say "engine batch land PR#$pr merged (head $(cut -c1-12 <<<"$head"))"
  else
    say "engine batch land PR#$pr skipped: merge-pr rc=$rc: $(merge_lane_refusal_summary "$ENGINE_BATCH_MERGE_OUT") class=$(merge_lane_refusal_class "$ENGINE_BATCH_MERGE_OUT")"
    (cd "$merge_root" && GH_REPO="$repo" merge_lane_pin_update "$pr" "$head" "$rc")
  fi
}

engine_batch_land_bisect() {
  local repo="$1" script="$2" merge_root="$3" timeout_seconds="$4" members="$5" count half left right numbers
  count="$(wc -w <<<"$members" | tr -d ' ')"
  [[ "$count" =~ ^[0-9]+$ ]] || return 1
  (( count > 1 )) || { engine_batch_land_group "$repo" "$script" "$merge_root" "$timeout_seconds" "$members"; return $?; }
  half=$((count / 2))
  left="$(awk -v half="$half" '{ for (i=1; i<=half && i<=NF; i++) { printf "%s%s", sep, $i; sep=" " } }' <<<"$members")"
  right="$(awk -v half="$half" '{ for (i=half+1; i<=NF; i++) { printf "%s%s", sep, $i; sep=" " } }' <<<"$members")"
  numbers="$(engine_batch_land_numbers "$members")"
  say "engine batch land split $numbers into $(engine_batch_land_numbers "$left") | $(engine_batch_land_numbers "$right")"
  engine_batch_land_group "$repo" "$script" "$merge_root" "$timeout_seconds" "$left"
  engine_batch_land_group "$repo" "$script" "$merge_root" "$timeout_seconds" "$right"
}

engine_batch_land_close_batch() {
  local pr="$1" repo="$2" comment="$3"
  if gh pr close "$pr" --repo "$repo" --delete-branch --comment "$comment" >/dev/null 2>&1; then return 0; fi
  say "engine batch land PR#$pr could not close before retry"
  return 1
}

engine_batch_land_close_source() {
  local pr="$1" batch="$2" repo="$3" comment="Landed in batch #$2." source state
  if gh pr close "$pr" --repo "$repo" --comment "$comment" >/dev/null 2>&1; then return 0; fi
  source="$(engine_batch_land_pr_json "$pr" "$repo")" || source=''
  state="$(jq -r '.state // empty' <<<"$source" 2>/dev/null)"
  if [[ "$state" == CLOSED || "$state" == MERGED ]] \
    && gh pr comment "$pr" --repo "$repo" --body "$comment" >/dev/null 2>&1; then return 0; fi
  say "engine batch land PR#$pr close or batch comment failed after batch #$batch merged"
  return 1
}

engine_batch_land_process() {
  local repo="$1" script="$2" merge_root="$3" timeout_seconds="$4" pr="$5" body="$6" expected_head="$7"
  local members member n expected source current_head state ci head rc draft source_branch source_body
  members="$(engine_batch_land_members_from_body "$body" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
  if [[ -z "$members" ]]; then
    say "engine batch land PR#$pr skipped: member heads are missing"
    return 0
  fi
  for member in $members; do
    n="$(cut -d: -f1 <<<"$member")"; expected="$(cut -d: -f2 <<<"$member")"
    source="$(engine_batch_land_pr_json "$n" "$repo")" || source=''
    state="$(jq -r '.state // empty' <<<"$source" 2>/dev/null)"
    current_head="$(jq -r '.headRefOid // empty' <<<"$source" 2>/dev/null)"
    draft="$(jq -r '.isDraft == true' <<<"$source" 2>/dev/null)"
    source_branch="$(jq -r '.headRefName // empty' <<<"$source" 2>/dev/null)"
    source_body="$(jq -r '.body // empty' <<<"$source" 2>/dev/null)"
    if [[ "$state" != OPEN || "$current_head" != "$expected" || "$draft" == true || "$source_branch" == batch/* || "$source_branch" == engine-batch/* \
      || "$source_body" =~ (^|$'\n')Merge:[[:space:]]review-hold([[:space:]]|$) ]] || ! pr_branch_writer_gate "" "$n" "$expected"; then
      say "engine batch land PR#$pr skipped: source PR#$n changed after staging"
      engine_batch_land_close_batch "$pr" "$repo" "Batch inputs changed before merge; rebuild from the current source PR heads." || return 0
      engine_batch_land_group "$repo" "$script" "$merge_root" "$timeout_seconds" "$(engine_batch_land_refresh_members "$repo" "$(engine_batch_land_numbers "$members")")"
      return 0
    fi
  done
  head="$(gh pr view "$pr" --repo "$repo" --json headRefOid -q .headRefOid 2>/dev/null)" || head=''
  if [[ ! "$head" =~ $SHA_RE || "$head" != "$expected_head" ]]; then
    say "engine batch land PR#$pr skipped: batch head moved or is unreadable"
    return 0
  fi
  ci="$(engine_batch_land_ci_state "$pr" "$repo")"
  case "$ci" in
    pending|unknown)
      say "engine batch land PR#$pr waiting: ci=$ci"
      return 0
      ;;
    red)
      engine_batch_land_close_batch "$pr" "$repo" "Batch CI is red; split its source PRs into two batches." || return 0
      say "engine batch land PR#$pr red; splitting its source PRs"
      engine_batch_land_bisect "$repo" "$script" "$merge_root" "$timeout_seconds" "$members"
      return 0
      ;;
  esac
  for member in $members; do
    n="$(cut -d: -f1 <<<"$member")"
    ci="$(engine_batch_land_ci_state "$n" "$repo")"
    if [[ "$ci" != green ]]; then
      say "engine batch land PR#$pr skipped: source PR#$n ci=$ci after staging"
      engine_batch_land_close_batch "$pr" "$repo" "A source PR is no longer ready; rebuild the batch from current ready PRs." || return 0
      engine_batch_land_group "$repo" "$script" "$merge_root" "$timeout_seconds" "$(engine_batch_land_refresh_members "$repo" "$(engine_batch_land_numbers "$members")")"
      return 0
    fi
  done
  git -C "$merge_root" fetch -q --no-tags origin "+refs/pull/$pr/head:refs/zf-engine-batch/pr/$pr" || {
    say "engine batch land PR#$pr skipped: could not fetch the staging head"
    return 0
  }
  current_head="$(git -C "$merge_root" rev-parse "refs/zf-engine-batch/pr/$pr^{commit}" 2>/dev/null)" || current_head=''
  if [[ "$current_head" != "$head" ]]; then
    say "engine batch land PR#$pr skipped: staging head moved during fetch"
    return 0
  fi
  git -C "$merge_root" checkout -q --detach "$current_head" || {
    say "engine batch land PR#$pr skipped: could not check out the staging head"
    return 0
  }
  engine_batch_land_merge_call "$repo" "$merge_root" "$script" "$timeout_seconds" "$pr" "$head"
  rc="$ENGINE_BATCH_MERGE_RC"
  if (( rc == 0 )); then
    for member in $members; do
      n="$(cut -d: -f1 <<<"$member")"
      engine_batch_land_close_source "$n" "$pr" "$repo" || :
    done
    say "engine batch land PR#$pr merged members=$(engine_batch_land_numbers "$members")"
    return 0
  fi
  say "engine batch land PR#$pr refused: rc=$rc: $(merge_lane_refusal_summary "$ENGINE_BATCH_MERGE_OUT"); splitting members"
  engine_batch_land_close_batch "$pr" "$repo" "The merge gate refused this batch; split its source PRs into two batches." || return 0
  engine_batch_land_bisect "$repo" "$script" "$merge_root" "$timeout_seconds" "$members"
}

engine_batch_land_group() {
  local repo="$1" script="$2" merge_root="$3" timeout_seconds="$4" members="$5"
  local member n expected source state head draft mergeable branch body ci fetched count included first branch_name title pr_url pr batch_head included_numbers row source_branch
  count="$(wc -w <<<"$members" | tr -d ' ')"
  [[ "$count" =~ ^[0-9]+$ ]] || return 1
  (( count > 0 )) || return 0
  for member in $members; do
    n="$(cut -d: -f1 <<<"$member")"; expected="$(cut -d: -f2 <<<"$member")"
    if [[ ! "$n" =~ ^[1-9][0-9]*$ || ! "$expected" =~ $SHA_RE ]]; then
      say "engine batch land: source PR#$n has no pinned head"
      return 0
    fi
  done
  if (( count == 1 )); then
    git -C "$merge_root" fetch -q --no-tags origin +refs/heads/main:refs/remotes/origin/main || return 0
    git -C "$merge_root" checkout -q --detach origin/main || return 0
    member="$members"; n="$(cut -d: -f1 <<<"$member")"; expected="$(cut -d: -f2 <<<"$member")"
    source="$(engine_batch_land_pr_json "$n" "$repo")" || source=''
    state="$(jq -r '.state // empty' <<<"$source" 2>/dev/null)"
    head="$(jq -r '.headRefOid // empty' <<<"$source" 2>/dev/null)"
    draft="$(jq -r '.isDraft == true' <<<"$source" 2>/dev/null)"
    mergeable="$(jq -r '.mergeable // empty' <<<"$source" 2>/dev/null)"
    source_branch="$(jq -r '.headRefName // empty' <<<"$source" 2>/dev/null)"
    body="$(jq -r '.body // empty' <<<"$source" 2>/dev/null)"
    if [[ "$state" == OPEN && "$draft" == false && "$mergeable" == MERGEABLE && "$head" =~ $SHA_RE && "$expected" == "$head" \
      && "$source_branch" != batch/* && "$source_branch" != engine-batch/* \
      && ! "$body" =~ (^|$'\n')Merge:[[:space:]]review-hold([[:space:]]|$) ]] && pr_branch_writer_gate "" "$n" "$head"; then
      engine_batch_land_single "$repo" "$script" "$merge_root" "$timeout_seconds" "$n" "$head"
    else
      say "engine batch land PR#$n skipped: no longer a ready singleton"
    fi
    return 0
  fi
  git -C "$merge_root" fetch -q --no-tags origin +refs/heads/main:refs/remotes/origin/main || {
    say "engine batch land: could not fetch origin/main for staging"
    return 0
  }
  first="$(cut -d: -f1 <<<"$members" | awk '{print $1}')"
  branch_name="engine-batch/$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM-$first"
  git -C "$merge_root" checkout -q -B "$branch_name" origin/main || {
    say "engine batch land: could not create staging branch $branch_name from origin/main"
    return 0
  }
  included=''
  for member in $members; do
    n="$(cut -d: -f1 <<<"$member")"; expected="$(cut -d: -f2 <<<"$member")"
    source="$(engine_batch_land_pr_json "$n" "$repo")" || source=''
    state="$(jq -r '.state // empty' <<<"$source" 2>/dev/null)"
    head="$(jq -r '.headRefOid // empty' <<<"$source" 2>/dev/null)"
    draft="$(jq -r '.isDraft == true' <<<"$source" 2>/dev/null)"
    mergeable="$(jq -r '.mergeable // empty' <<<"$source" 2>/dev/null)"
    branch="$(jq -r '.headRefName // empty' <<<"$source" 2>/dev/null)"
    body="$(jq -r '.body // empty' <<<"$source" 2>/dev/null)"
    if [[ "$state" != OPEN || "$draft" != false || "$mergeable" != MERGEABLE || ! "$head" =~ $SHA_RE \
      || "$expected" != "$head" || "$branch" == batch/* || "$branch" == engine-batch/* \
      || "$body" =~ (^|$'\n')Merge:[[:space:]]review-hold([[:space:]]|$) ]]; then
      say "engine batch land PR#$n skipped while staging: no longer ready"
      continue
    fi
    pr_branch_writer_gate "" "$n" "$head" || { say "engine batch land PR#$n skipped while staging: branch ownership"; continue; }
    ci="$(engine_batch_land_ci_state "$n" "$repo")"
    if [[ "$ci" != green ]]; then
      say "engine batch land PR#$n skipped while staging: ci=$ci"
      continue
    fi
    git -C "$merge_root" fetch -q --no-tags origin "+refs/pull/$n/head:refs/zf-engine-batch/source/$n" || {
      say "engine batch land PR#$n skipped while staging: fetch failed"
      continue
    }
    fetched="$(git -C "$merge_root" rev-parse "refs/zf-engine-batch/source/$n^{commit}" 2>/dev/null)" || fetched=''
    if [[ "$fetched" != "$head" ]]; then
      say "engine batch land PR#$n skipped while staging: head moved during fetch"
      continue
    fi
    if git -C "$merge_root" merge --no-ff --no-edit -m "batch: #$n" "$fetched" >/dev/null 2>&1; then
      included+=" $n:$head"
    else
      git -C "$merge_root" merge --abort >/dev/null 2>&1 || :
      say "engine batch land PR#$n skipped: conflicts with the staging batch"
    fi
  done
  included="$(sed 's/^[[:space:]]*//' <<<"$included")"
  count="$(wc -w <<<"$included" | tr -d ' ')"
  [[ "$count" =~ ^[0-9]+$ ]] || return 1
  (( count > 0 )) || { git -C "$merge_root" checkout -q --detach origin/main || :; return 0; }
  if (( count == 1 )); then
    git -C "$merge_root" checkout -q --detach origin/main || :
    engine_batch_land_group "$repo" "$script" "$merge_root" "$timeout_seconds" "$included"
    return 0
  fi
  included_numbers="$(engine_batch_land_numbers "$included")"
  body="Batch landing of $included_numbers as one squash commit."$'\n'
  for member in $included; do
    n="$(cut -d: -f1 <<<"$member")"; head="$(cut -d: -f2 <<<"$member")"
    printf -v row 'Closes #%s\nMember head #%s: %s\n' "$n" "$n" "$head"
    body+="$row"
  done
  body+=$'\nMerge: lane\n\n## prior-art\n\nhttps://github.com/bors-ng/bors-ng\n'
  title="batch: land $included_numbers"
  git -C "$merge_root" push -q origin "$branch_name" || {
    say "engine batch land: push of $branch_name failed"
    return 0
  }
  pr_url="$(gh pr create --repo "$repo" --base main --head "$branch_name" --title "$title" --body "$body" 2>/dev/null)" || pr_url=''
  pr="$(grep -oE '[1-9][0-9]*$' <<<"$pr_url" | tail -n 1)"
  if [[ ! "$pr" =~ ^[1-9][0-9]*$ ]]; then
    git -C "$merge_root" push -q origin --delete "$branch_name" >/dev/null 2>&1 || :
    say "engine batch land: could not open a PR for $branch_name"
    return 0
  fi
  batch_head="$(gh pr view "$pr" --repo "$repo" --json headRefOid -q .headRefOid 2>/dev/null)" || batch_head=''
  if [[ ! "$batch_head" =~ $SHA_RE ]]; then
    say "engine batch land PR#$pr opened but its head is unreadable"
    return 0
  fi
  say "engine batch land PR#$pr opened: $included_numbers"
  engine_batch_land_process "$repo" "$script" "$merge_root" "$timeout_seconds" "$pr" "$body" "$batch_head"
}

engine_batch_land() {
  local repo script merge_root limit max_prs mtimeout deadline fd list row n head draft mergeable branch body try ci batch_rows batch_number batch_body batch_head member_count members member GH_REPO
  local -a ready=()
  [[ "$(jqf -r '.engine_batch_land.enabled // false' <<<"$CFG")" == true ]] || return 0
  repo="$(jqf -r '.engine_batch_land.repo // "ZenoWangzy/zenoforge"' <<<"$CFG")"
  GH_REPO="$repo"; export GH_REPO
  script="$(jqf -r '.engine_batch_land.merge_script // empty' <<<"$CFG")"
  limit="$(jqf -r '.engine_batch_land.limit_seconds // 240' <<<"$CFG")"; [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=240
  max_prs="$(jqf -r '.engine_batch_land.max_per_pass // 5' <<<"$CFG")"; [[ "$max_prs" =~ ^[1-9][0-9]*$ ]] || max_prs=5
  mtimeout="$(jqf -r '.engine_batch_land.merge_timeout_seconds // 900' <<<"$CFG")"; [[ "$mtimeout" =~ ^[1-9][0-9]*$ ]] || mtimeout=900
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
  ENGINE_BATCH_LAND_DEADLINE=$((SECONDS + limit))
  if ! list="$(gh pr list -R "$repo" --state open --base main --limit 50 --json number,headRefOid,isDraft,mergeable,headRefName,body 2>/dev/null)" \
    || ! jqf -e 'type == "array"' <<<"$list" >/dev/null 2>&1; then
    exec {fd}>&-; say "engine batch land: could not list open PRs of $repo"; return 0
  fi
  batch_rows="$(jqf -c '[.[] | select((.headRefName // "") | startswith("engine-batch/"))][]' <<<"$list")"
  if [[ -n "$batch_rows" ]]; then
    while IFS= read -r row; do
      batch_number="$(jqf -r '.number' <<<"$row")"
      batch_body="$(jqf -r '.body // empty' <<<"$row")"
      batch_head="$(jqf -r '.headRefOid // empty' <<<"$row")"
      engine_batch_land_process "$repo" "$script" "$merge_root" "$mtimeout" "$batch_number" "$batch_body" "$batch_head"
    done <<<"$batch_rows"
    exec {fd}>&-
    return 0
  fi
  while IFS= read -r row; do
    n="$(jqf -r '.number' <<<"$row")"; head="$(jqf -r '.headRefOid // empty' <<<"$row")"
    draft="$(jqf -r '.isDraft | tostring' <<<"$row")"; mergeable="$(jqf -r '.mergeable // empty' <<<"$row")"
    branch="$(jqf -r '.headRefName // empty' <<<"$row")"; body="$(jqf -r '.body // empty' <<<"$row")"
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    if (( SECONDS >= ENGINE_BATCH_LAND_DEADLINE )); then
      say "engine batch land: pass time limit reached before PR#$n; it waits for the next pass"
      break
    fi
    if (( ${#ready[@]} >= max_prs )); then
      say "engine batch land: pass limit reached before PR#$n; it waits for the next pass"
      break
    fi
    if [[ "$branch" == batch/* || "$branch" == engine-batch/* ]]; then continue; fi
    if [[ "$draft" == true ]]; then say "engine batch land PR#$n skipped: draft"; continue; fi
    if [[ "$body" =~ (^|$'\n')Merge:[[:space:]]review-hold([[:space:]]|$) ]]; then say "engine batch land PR#$n skipped: review hold"; continue; fi
    for try in 1 2 3 4 5 6; do
      [[ "$mergeable" == UNKNOWN ]] || break
      read -r -t "${ENGINE_BATCH_LAND_UNKNOWN_WAIT:-5}" <> <(:) || :
      mergeable="$(gh pr view "$n" -R "$repo" --json mergeable -q .mergeable 2>/dev/null)" || mergeable=UNKNOWN
    done
    if [[ "$mergeable" != MERGEABLE ]]; then say "engine batch land PR#$n skipped: mergeable=${mergeable:-unknown}"; continue; fi
    if ! pr_branch_writer_gate "" "$n" "$head"; then say "engine batch land PR#$n skipped: branch ownership"; continue; fi
    ci="$(engine_batch_land_ci_state "$n" "$repo")"
    if [[ "$ci" != green ]]; then say "engine batch land PR#$n skipped: ci=$ci"; continue; fi
    ready+=("$n:$head")
  done < <(jqf -c 'sort_by(.number)[]' <<<"$list")
  member_count="${#ready[@]}"
  if (( member_count == 0 )); then
    exec {fd}>&-
    say "engine batch land done landed=0 skipped=0"
    return 0
  fi
  members="$(printf '%s\n' "${ready[@]}" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
  if (( member_count == 1 )); then
    member="$members"; n="$(cut -d: -f1 <<<"$member")"; head="$(cut -d: -f2 <<<"$member")"
    engine_batch_land_single "$repo" "$script" "$merge_root" "$mtimeout" "$n" "$head"
  elif (( member_count > 1 )); then
    engine_batch_land_group "$repo" "$script" "$merge_root" "$mtimeout" "$members"
  fi
  exec {fd}>&-
}
