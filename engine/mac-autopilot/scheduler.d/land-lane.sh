
launch_land() { # id pr sha title report log workdir reviewed-pr-head [issue]
  local pid w pid_file
  local -a launcher=()
  command -v setsid >/dev/null 2>&1 && launcher=(setsid)
  pid_file="$(mktemp "$A/.worker-start.XXXXXX")" || return 1
  rm -f -- "$pid_file"
  worker_scope_launch "$pid_file" "$7" "$SUP/$6" "${launcher[@]}" -- \
    bash "$HERE/land-pr.sh" "$7" "$2" "$3" "$4" "$SUP/$5" "$8" "${9:-}" || {
    rm -f -- "$pid_file"; return 1;
  }
  pid="$WORKER_SCOPE_PID"
  rm -f -- "$pid_file"
  w="$(jqf -cn --argjson pid "$pid" --arg unit "$1" --arg log "$6" --arg report "$5" --arg at "$STAMP" --arg sha "$3" --arg pr_head "$8" --arg workdir "$7" \
    '{pid:$pid,unit:$unit,type:"land",log:$log,report:$report,started:$at,sha:$sha,pr_head:$pr_head,workdir:$workdir,model:"none"}')"
  jqf --argjson w "$w" '.workers += [$w]' "$WORKERS" | write_state "$WORKERS"
  say "dispatch land pid=$pid unit=$1 PR#${2:-none} sha=$3"
}
declare -F slow_call_yield >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/lock-free-calls.sh"
fast_land_clone_collect() { FAST_LAND_WT="$(ensure_clone "$1")"; return 0; } # row 898: the land clone runs with the ledger lock released
fast_land_lane() {
  local status
  if coord_lane_run land "${MERGE_LANE_WAIT:-120}" fast_land_lane_owned "$@"; then return 0; else status=$?; fi
  if (( status == 75 )) && [[ "${COORD_LANE_BUSY:-0}" == 1 ]]; then say "fast-land lane busy: pass skipped"; return 0; fi
  return "$status"
}
fast_land_lane_owned() {
  local u id pr approved target head candidate reviewed_pr_head title wt rep branch
  [[ "$(jqf -r .auto_merge <<<"$CFG")" == "true" ]] || return 0
  jqf -e 'any(.units[]; .stage=="landing")' "$UNITS" >/dev/null && return 0
  while read -r u; do
    id="$(jqf -r .id <<<"$u")"
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]]; then
        jqf -e 'any(.units[]; .stage=="landing")' "$UNITS" >/dev/null \
          && { scheduler_lock_yield_between_units || return 1; return 0; }
        u="$(jqf -c --arg id "$id" --arg policy "$(lane_policy_blob)" '.units[]
          | select(.id==$id and .stage=="ready-to-merge" and (.hold_handoff_waiting // false)==false
            and (.supervisor_owned // false)==false
            and ((.pr // null)!=null or (.lane // "")=="direct-main")
            and ((.lane // "")!="pr" or (.lane_policy // "")!=$policy))' "$UNITS")"
        [[ -n "$u" ]] || continue
    fi
    pr="$(jqf -r '.pr // empty' <<<"$u")"; approved="$(jqf -r '.approved_sha // empty' <<<"$u")"
    [[ "$(ensure_lane "$id" "$pr")" == direct-main ]] || continue
    branch="$(jqf -r '.branch // empty' <<<"$u")"
    target="$(unit_review_target "$id" "$pr" direct-main "$branch")" || {
      set_unit "$id" "$(hist approval-stale 'current PR head unavailable') | .approved_sha=null | .stage=\"rereview-pending\""
      continue
    }
    read -r head candidate <<<"$target"
    reviewed_pr_head="$(jqf -r '.reviewed_pr_head // empty' <<<"$u")"
    if [[ ! "$approved" =~ $SHA_RE || ! "$reviewed_pr_head" =~ $SHA_RE \
      || "$head" != "$reviewed_pr_head" || "$candidate" != "$approved" ]]; then
      set_unit "$id" "$(hist approval-stale "approved=${approved:-none} reviewed-pr-head=${reviewed_pr_head:-none} current-pr-head=$head candidate=$candidate") | .approved_sha=null | .stage=\"rereview-pending\""
      continue
    fi
    if ! pr_branch_writer_gate_for_branch "$id" "$branch" "$head"; then say "fast-land skip unit=$id: branch ownership denied"; continue; fi
    # Row 898: 落地克隆（git 拉取/建工作树）让开台账锁；重取后行仍是 ready-to-merge 且批准 head 未变才继续。
    slow_call_yield fast_land_lane fast_land_clone_collect "$id" || return 1
    if ! jqf -e --arg id "$id" --arg approved "$approved" 'any(.units[]; .id==$id and .stage=="ready-to-merge" and .approved_sha==$approved)' "$UNITS" >/dev/null; then
      say "fast-land skip unit=$id: the unit changed while the ledger lock was released"
      continue
    fi
    wt="$FAST_LAND_WT"
    [[ -n "$wt" ]] || { say "fast-land unit=$id: clone unavailable"; continue; }
    title="$(jqf -r '.title // ""' <<<"$u")"; rep="land-${pr:-$id}-${TAG}.md"
    launch_land "$id" "$pr" "$approved" "$title" "$rep" "${rep%.md}.worker.log" "$wt" "$reviewed_pr_head" "$(jqf -r '.issue // empty' <<<"$u")"
    set_unit "$id" "$(hist land-issued "${pr:+PR#$pr }$approved") | .stage=\"landing\""
    scheduler_lock_yield_between_units || return 1
    return 0
  done < <(fast_land_candidates)
  scheduler_lock_yield_between_units || return 1
}

# A closed unit under an open ready-for-agent issue is skipped by intake for good, so the unit closes only after the
# issue does. A failed close parks the unit, and obsolete_close_retry tries again on each GitHub pass.
# A worker's OBSOLETE line closes the issue, so it must name something on current main: a file:line, a commit or a run.
# "No data" means unanswered, not obsolete. Three issues closed on lines that named nothing, and one was a false claim.
obsolete_evidence_gate() { # first-report-line -> 0 when the claim can be checked
  local first="$1" token
  ! grep -Eiq '(没有|无|缺).{0,24}(复测|数据|样本|测量)|no (comparable |usable )?(data|measurement|re-?measure|sample)' <<<"$first" || return 1
  ! grep -Eq 'actions/runs/[0-9]+' <<<"$first" || return 0
  while IFS= read -r token; do
    ! git -C "$ROOT" cat-file -e "refs/remotes/origin/main:${token%%:*}" 2>/dev/null || return 0
  done < <(grep -oE '[[:alnum:]_./-]+\.[[:alnum:]]+:[0-9]+' <<<"$first")
  while IFS= read -r token; do
    ! git -C "$ROOT" merge-base --is-ancestor "$token" refs/remotes/origin/main 2>/dev/null || return 0
  done < <(grep -oE '[0-9a-f]{7,40}' <<<"$first")
  return 1
}
# The report says no change was needed, so a branch holding changes when that same run ended contradicts it.
obsolete_run_changes() { # unit -> paths at this run's write-end; empty when the run recorded none
  jqf -r --arg id "$1" '.units[] | select(.id == $id) | [(.history // [])[] | select(.stage == "write-start" or .stage == "write-end")] | last
    | select(.stage == "write-end") | (.result | fromjson? // []) | join(" ")' "$UNITS"
}
obsolete_issue_close() { # issue first-report-line
  gh issue close "$1" --comment "Autopilot: no change needed on current main. $2" >/dev/null 2>&1 || return $?
  (scheduler_scope_lib gh-key-cache && gh_issue_state_invalidate "${REPO:-${ZF_REPO:-}}" "$1") || :
}
obsolete_unit_close() { # unit issue first-report-line
  local changed; changed="$(obsolete_run_changes "$1")"
  if [[ -n "$changed" ]]; then
    to_supervisor "$1" "OBSOLETE report, but this run's branch holds changes (${changed:0:200}): $3"
    say "unit $1 obsolete: refused, this run's branch holds changes, sent to review"
    return 0
  fi
  if ! obsolete_evidence_gate "$3"; then
    to_supervisor "$1" "OBSOLETE report names nothing checkable on current main: $3"
    say "unit $1 obsolete: refused by obsolete_evidence_gate, sent to review"
    return 0
  fi
  if [[ -n "$2" ]] && ! obsolete_issue_close "$2" "$3"; then
    set_unit "$1" "$(hist obsolete-close-failed "$3") | .stage=\"parked\" | .parked_reason=\"obsolete-close-failed\" | .unpark_condition=\"the issue close succeeds\""
    say "unit $1 obsolete: closing issue #$2 failed; parked for retry"
    return 0
  fi
  set_unit "$1" "$(hist obsolete "$3") | .stage=\"closed\""
  say "unit $1 obsolete: $3"
}
obsolete_close_retry() {
  local id issue first
  while IFS=$'\t' read -r id issue; do
    first="$(jqf -r --arg id "$id" '.units[] | select(.id == $id) | [(.history // [])[] | select(.stage == "obsolete-close-failed") | .result] | last // ""' "$UNITS")"
    obsolete_issue_close "$issue" "$first" || continue
    set_unit "$id" "$(hist obsolete "$first") | .stage=\"closed\" | del(.parked_reason, .unpark_condition)"
    say "unit $id obsolete: closed issue #$issue on retry"
  done < <(jqf -r '.units[] | select(.stage == "parked" and .parked_reason == "obsolete-close-failed") | [.id, .issue] | @tsv' "$UNITS")
}
# A PR-lane worker whose diff the push preflight refuses as direct-main has no other route. A worker's word moves the
# lane once; land-direct-main still refuses product paths, and an opened PR or a second report goes to the supervisor.
needs_direct_route() { # unit first-report-line
  if [[ -n "$(unit_field "$1" '.pr // empty')" || "$(unit_retries "$1" needs-direct)" != 0 ]]; then
    to_supervisor "$1" "$2"; return 0
  fi
  set_unit "$1" "$(hist needs-direct "$2") | .lane=\"direct-main\" | .task += ($(js "

上一轮在 PR 车道判断：$2。本轮走直落车道：在本地分支提交，不 push、不开 PR；只能改非产品路径。")) | .stage=\"implement-pending\""
  say "unit $1 needs direct-main -> direct-main lane"
}
# NEEDS-PR（直落车道判断要改产品/工作流路径）：同一单元转 PR 车道重做，不转人工。harvest 落地被拒与直落实现报告两处共用。
unit_to_pr_lane() { # unit reason-line
  local issue; issue="$(unit_field "$1" .issue)"
  set_unit "$1" "$(hist needs-pr "$2") | .lane=\"pr\" | .branch=\"agent/${issue:+issue-}${issue:-$1}\" | .task += ($(js "

上一轮在直落车道判断：$2。本轮走 PR 车道，可以改产品/工作流路径。")) | .stage=\"implement-pending\""
  say "unit $1 needs a PR -> PR lane"
}

# 无 PR 的直落实现：本地提交 → 评审本地提交 → 直落 main；OBSOLETE 直接结案，NEEDS-PR 转人工开 PR。
harvest_prless_implement() { # unit report-path [local-only]
  local first issue branch dir local_head
  first="$(grep -m1 -v '^[[:space:]]*$' "$2" 2>/dev/null)"
  issue="$(unit_field "$1" .issue)"; branch="$(unit_field "$1" .branch)"; dir="$WT_ROOT/wt-$1"
  local dep; dep="$(blocked_on_of "$2")"
  [[ -n "$dep" ]] && { park_blocked "$1" "$dep"; return 0; }
  case "$first" in
    OBSOLETE:*)
      [[ "${3:-false}" != true ]] || return 1
      obsolete_unit_close "$1" "$issue" "$first"; return 0 ;;
    NEEDS-PR:*)
      unit_to_pr_lane "$1" "$first"; return 0 ;;
  esac
  local_head="$(git -C "$dir" rev-parse -q --verify "refs/heads/$branch" 2>/dev/null)"
  if [[ "$local_head" =~ $SHA_RE ]] && [[ -n "$(git -C "$dir" rev-list -n1 "refs/remotes/origin/main..$local_head" 2>/dev/null)" ]]; then
    set_unit "$1" "$(hist delivered "local commit $local_head") | .stage=\"review-pending\""
    say "unit $1 implemented locally at $local_head -> review-pending"
  elif [[ "$(unit_retries "$1" implement-no-commit)" == 0 ]]; then
    set_unit "$1" "$(hist implement-no-commit "$(basename "$2")") | .task += $(js "

上一轮交付了报告但分支 ${branch} 上没有本地提交：本轮必须在该分支提交改动（或按协议写 NEEDS-PR:）。") | .stage=\"implement-pending\""
  else
    to_supervisor "$1" "implement delivered no local commit on $branch twice (report $(basename "$2"))"
  fi
}
