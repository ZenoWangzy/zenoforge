# Row 898: slow GitHub reads with the ledger lock released. Pattern: decide under the lock, run the call in
# this window, revalidate the row after the re-take, then write. phase_yield_lock_batch clears the warm
# tick-PR caches; this variant keeps them (a refill running in the window changes no PRs) so a per-unit
# window does not add one gh pr list per unit to the owning phase.
slow_call_yield() { # phase-name fn args… → the callback's rc, or 1 when the re-take was refused
  local rc=0 phase="$1"; shift
  # A caller that never held the lock (library-mode phase tests) must not gain one here: the
  # unconditional re-take below leaked a held lock into unlocked callers (row 898 round 2).
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then
    "$@"
    return $?
  fi
  if harvest_station_active; then
    hs_unlock
    "$@" || rc=$?
    hs_lock || rc=1
  else
    release_scheduler_lock
    "$@" || rc=$?
    reacquire_scheduler_lock_timed || rc=1
  fi
  phase_mark "$phase"
  LIVE_WORKER_CACHE_UNTIL=0
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  TICK_FOOTPRINT_CONFLICT_VALID=false
  return "$rc"
}

session_release_census() { SESSION_RELEASE_PRS="$(tick_prs)"; }
pr_adopt_remote_read() { ADOPT_REMOTE="$(git -C "$ROOT" ls-remote origin "refs/heads/$1" 2>/dev/null | awk 'NR==1 {print $1}')" || ADOPT_REMOTE=""; }
scheduler_reservation_active() {
  local pid="$1" start="$2" current
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  [[ -n "$start" ]] || return 0
  current="$(coord_process_start_ticks "$pid" 2>/dev/null)" || return 0
  [[ "$current" == "$start" ]]
}

# retire_landed_pr_units's per-unit GitHub reads: PR state, the merged PR's mergeCommit, and the closed-PR
# issue route. The pure branch tests (ready-to-merge, awaiting-release marks) re-run under the lock at apply
# time; only the network answers travel through these globals.
retire_row_current() { # id pr → 0 while the unit row still matches the row the retire list was built from
  jqf -e --arg id "$1" --argjson pr "$2" 'any(.units[]; .id==$id and .pr==$pr
    and ((.stage | IN("closed","landed","merged","done","needs-human")) | not)
    and (.hold_handoff_waiting // false) == false)' "$UNITS" >/dev/null
}
RETIRE_STATE=""; RETIRE_MERGE_SHA=""; RETIRE_ROUTE_RC=0
retire_unit_collect() {
  local id="$1" pr="$2" state="${3:-}"
  RETIRE_STATE="" RETIRE_MERGE_SHA="" RETIRE_ROUTE_RC=0
  [[ -n "$state" ]] || state="$(pr_view "$pr" state)"
  RETIRE_STATE="$state"
  [[ -z "$state" ]] || TICK_PR_STATE["$pr"]="$state"
  case "$state" in
    MERGED)
      if jqf -e --arg id "$id" 'any(.units[]; .id == $id and .stage == "ready-to-merge"
          and ((.approved_sha // "") != "") and (.hotpatch // false) == false and (.supervisor_owned // false) == false)' "$UNITS" >/dev/null; then
        RETIRE_MERGE_SHA="$(gh pr view "$pr" --json mergeCommit --jq '.mergeCommit.oid // empty' 2>/dev/null)"
      fi ;;
    CLOSED)
      closed_unit_issue_route "$id" pr-closed || RETIRE_ROUTE_RC=$? ;;
  esac
  return 0
}
