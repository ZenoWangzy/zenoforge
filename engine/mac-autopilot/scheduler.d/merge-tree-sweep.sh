# ---------- merge-tree sweep: when origin/main moves, find text conflicts on every open PR and start the repair then ----------
# Runs in the CI admission station after ci_admission, never in the full tick or the refill. Sources: MergeGym (arXiv 2610.04779,
# local `git merge-tree` median 0.02 s) and linux-next (all pending changes merged continuously to see conflicts early).
# Before this, a conflict surfaced only when a PR reached review dispatch, a CI slot or the merge lane, or via aged_pr_lifecycle
# (aged PRs only, at most 6 an hour). It reuses merge_conflict_to_repair, the route those places share, and builds no new one.
# shortcut: this proves a TEXT conflict with main and nothing about builds, tests or semantics (two clean merges can still break
# each other: Google's "mid-air collision"); main-moved is read from the local origin/main the station just fetched, so no gh call per PR.
# Bounds: PRs already checked at this (head, main) are skipped from the memo, a pass stops at MERGE_SWEEP_LIMIT_SECONDS or
# MERGE_SWEEP_MAX PRs, and only idle PR stages are touched. A head is sent to repair once (.merge_sweep_head); two repair rounds stop it.
MERGE_SWEEP_STAGES='["review-pending","rereview-pending","ready-to-merge"]'
merge_tree_sweep_check() {
  local root="$1" main="$2" head="$3" result="$4" rc=0
  if ! git -C "$root" cat-file -e "$head^{commit}" 2>/dev/null; then
    printf 'missing\n' > "$result"
    return 0
  fi
  git -C "$root" merge-tree --write-tree "$main" "$head" >/dev/null 2>/dev/null || rc=$?
  if (( rc <= 1 )); then
    printf '%s\n' "$rc" > "$result"
  else
    printf 'error\n' > "$result"
  fi
}
merge_tree_sweep() {
  local memo="$A/merge-tree-sweep.json" pr_census rows id pr head branch issue u rounds status
  local max="${MERGE_SWEEP_MAX:-60}" limit="${MERGE_SWEEP_LIMIT_SECONDS:-30}" workers="${MERGE_SWEEP_WORKERS:-1}"
  local checked=0 started=$SECONDS missing="" work_dir="" valid_results="" updates="" lock_was_held="${SCHED_LOCK_HELD:-false}"
  local i j next=0 batch_size launched result batch_count
  local -a ids=() pr_numbers=() heads=() issues=() pids=() batch_indices=()
  [[ "${MAIN_HEAD:-}" =~ $SHA_RE ]] || return 0
  [[ "$max" =~ ^[0-9]+$ ]] || max=60
  [[ "$limit" =~ ^[0-9]+$ ]] || limit=30
  [[ "$workers" =~ ^[1-9][0-9]*$ ]] || workers=1
  max=$((10#$max)); limit=$((10#$limit)); workers=$((10#$workers))
  pr_census="$(tick_prs 2>/dev/null)" || return 0
  [[ -s "$memo" ]] || echo '{}' > "$memo"
  rows="$(jqf -r --slurpfile census <(printf '%s' "$pr_census") --slurpfile memo "$memo" --arg main "$MAIN_HEAD" --arg owned "$SESSION_OWNED_LABEL" \
      --argjson stages "$MERGE_SWEEP_STAGES" '
      ($census[0] | map({key:(.number | tostring), value:.}) | from_entries) as $c
      | [.units[] | select((.pr | type) == "number" and (.stage | IN($stages[])) and (.supervisor_owned // false) == false)
          | ($c[(.pr | tostring)] // empty) as $p
          | select($p.baseRefName == "main" and ($p.headRefName | test("^agent/")) and ($p.labels | any(.name == $owned) | not))
          | select(($memo[0][(.pr | tostring)] // "") != "\($p.headRefOid) \($main)" and (.merge_sweep_head // "") != $p.headRefOid)
          | [.id, .pr, $p.headRefOid, $p.headRefName, (.issue // 0)]]
      | sort_by(.[1])[] | @tsv' "$UNITS")" || return 0
  [[ -n "$rows" ]] || return 0

  while IFS=$'\t' read -r id pr head branch issue; do
    [[ -n "$id" ]] || continue
    ids+=("$id"); pr_numbers+=("$pr"); heads+=("$head"); issues+=("$issue")
  done <<<"$rows"
  ((${#ids[@]} > 0)) || return 0

  while IFS=$'\t' read -r id pr head branch issue; do
    git -C "$ROOT" cat-file -e "$head^{commit}" 2>/dev/null || missing+=" refs/pull/$pr/head"
  done <<<"$rows"
  [[ -z "$missing" ]] || timeout 60 git -C "$ROOT" fetch -q --no-write-fetch-head origin $missing 2>/dev/null || :
  work_dir="$(mktemp -d)" || return 0
  valid_results="$work_dir/valid"
  updates="$work_dir/updates"
  : > "$valid_results"
  : > "$updates"
  [[ "$lock_was_held" != true ]] || release_scheduler_lock
  while (( next < ${#ids[@]} && checked < max )); do
    (( SECONDS - started < limit )) || break
    [[ ! -e "$PAUSE_FILE" ]] || break
    batch_size=$workers
    batch_count=$(( ${#ids[@]} - next )); (( batch_size > batch_count )) && batch_size=$batch_count
    batch_count=$((max - checked)); (( batch_size > batch_count )) && batch_size=$batch_count
    pids=(); batch_indices=()
    for ((j = 0; j < batch_size; j++)); do
      (( SECONDS - started < limit )) || break
      [[ ! -e "$PAUSE_FILE" ]] || break
      i=$((next + j)); result="$work_dir/$i"
      merge_tree_sweep_check "$ROOT" "$MAIN_HEAD" "${heads[$i]}" "$result" &
      pids+=("$!"); batch_indices+=("$i")
    done
    launched=${#batch_indices[@]}
    (( launched > 0 )) || break
    next=$((next + launched))
    for i in "${pids[@]}"; do wait "$i" || :; done
    for i in "${batch_indices[@]}"; do
      status="$(cat "$work_dir/$i" 2>/dev/null || true)"
      case "$status" in
        0|1)
          checked=$((checked + 1))
          printf '%s\t%s\n' "$i" "$status" >> "$valid_results" ;;
      esac
    done
  done
  if [[ "$lock_was_held" == true ]]; then
    if declare -F reacquire_scheduler_lock_timed >/dev/null 2>&1; then
      reacquire_scheduler_lock_timed || { rm -rf -- "$work_dir"; return 0; }
    else
      acquire_scheduler_lock_wait || { rm -rf -- "$work_dir"; return 0; }
    fi
  fi
  while IFS=$'\t' read -r i status; do
    [[ -n "$i" ]] || continue
    id="${ids[$i]}"; pr="${pr_numbers[$i]}"; head="${heads[$i]}"; issue="${issues[$i]}"
    if [[ "$status" == 1 ]]; then
      u="$(jqf -c --arg id "$id" '[.units[] | select(.id == $id)][0] // empty' "$UNITS")"
      rounds="$(repair_rounds_since_ruling "$u")" || continue
      if (( rounds >= 2 )); then
        say "merge-tree sweep PR#$pr conflicts with main; repair cap reached ($rounds rounds), left to the cap path"
      elif handoff_pr_waiting "$pr" "$issue"; then
        say "merge-tree sweep PR#$pr conflicts with main; handoff wait holds it"
      else
        set_unit "$id" ".merge_sweep_head=$(js "$head")" || continue
        say "merge-tree sweep PR#$pr conflicts with main $MAIN_HEAD"
        merge_conflict_to_repair "$id" "$pr" "merge-tree sweep: text conflict with main after main moved" \
          "PR 与最新 main 冲突，main 前进后的 merge-tree 预检发现（只证文本冲突）。git merge --no-edit origin/main，按两边意图解决冲突，只运行静态检查并 push，由 PR CI 验证。" "$head"
      fi
    fi
    printf '%s\t%s\n' "$pr" "$head $MAIN_HEAD" >> "$updates"
  done < "$valid_results"
  jqf -Rn --slurpfile old "$memo" --slurpfile census <(printf '%s' "$pr_census") '
    [inputs | split("\t") | {key:.[0], value:.[1]}] as $new
    | ($census[0] | map(.number | tostring)) as $open
    | ($old[0] | with_entries(select(.key | IN($open[])))) + ($new | from_entries)' < "$updates" > "$memo.tmp" && mv -f -- "$memo.tmp" "$memo"
  rm -rf -- "$work_dir"
  (( checked == 0 )) || say "merge-tree sweep: checked=$checked secs=$((SECONDS - started)) main=${MAIN_HEAD:0:9}"
  return 0
}
