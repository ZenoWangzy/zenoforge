#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/mac-autopilot/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"

fixture="$test_env_root/merge-tree-sweep"
supervisor="$fixture/supervisor"
root="$fixture/root"
source_repo="$fixture/source"
remote="$fixture/origin.git"
mkdir -p "$supervisor/autopi/alerts" "$fixture"
export MAC_AUTOPILOT_ROOT="$root" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi"
jq '.auto_merge = true' "$engine_dir/mac-autopilot/config.template.json" > "$supervisor/autopi/config.json"
echo '{"units":[]}' > "$supervisor/autopi/units.json"
echo '{"workers":[]}' > "$supervisor/autopi/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { printf 'merge-tree-sweep.test.sh: %s\n' "$*" >&2; exit 1; }
export GIT_AUTHOR_NAME='sweep fixture' GIT_AUTHOR_EMAIL='sweep@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
g() { command git -C "$source_repo" "$@"; }
command git init -q -b main "$source_repo"
printf 'one\ntwo\nthree\n' > "$source_repo/shared.txt"
printf 'a\n' > "$source_repo/other.txt"
g add -A; g commit -qm base
base="$(g rev-parse HEAD)"
branch_from_base() { # branch file content: one commit on top of base
  g checkout -q -b "$1" "$base"; printf '%s\n' "$3" > "$source_repo/$2"; g add -A; g commit -qm "$1"; g checkout -q main
}
branch_from_base agent/issue-801 shared.txt 'pr side'     # conflicts with main
branch_from_base agent/issue-802 other.txt 'b'            # merges clean
for n in 803 804 805 806 807 808 809; do branch_from_base "agent/issue-$n" shared.txt "pr $n"; done
for n in 811 812 813 814; do branch_from_base "agent/issue-$n" "other-$n.txt" "$n"; done
branch_from_base hand/issue-810 shared.txt 'pr 810'
printf 'main side\ntwo\nthree\n' > "$source_repo/shared.txt"; g add -A; g commit -qm main-moves
command git init -q --bare -b main "$remote"
g push -q "$remote" main
command git clone -q "$remote" "$root"
# The PR heads reach the remote only now, so the clone lacks them and the sweep must fetch.
# Only refs/pull/N/head, as on GitHub: the branch names are not on the remote, so a fetch by branch name would find nothing.
for b in $(g for-each-ref --format='%(refname:short)' refs/heads/agent refs/heads/hand); do command git --git-dir="$remote" fetch -q "$source_repo" "$b:refs/pull/${b##*-}/head"; done
head_of() { g rev-parse "$1"; }
MAIN_HEAD="$(command git -C "$root" rev-parse refs/remotes/origin/main)"
SCHED_LOCK_HELD=true
mt_enter() {
  while ! mkdir "$fixture/mt-lock" 2>/dev/null; do sleep 0.001; done
  local active max
  active="$(cat "$fixture/mt-active")"
  active=$((active + 1))
  printf '%s\n' "$active" > "$fixture/mt-active"
  max="$(cat "$fixture/mt-max-active")"
  (( active <= max )) || printf '%s\n' "$active" > "$fixture/mt-max-active"
  rmdir "$fixture/mt-lock"
}
mt_leave() {
  while ! mkdir "$fixture/mt-lock" 2>/dev/null; do sleep 0.001; done
  local active
  active="$(cat "$fixture/mt-active")"
  printf '%s\n' "$((active - 1))" > "$fixture/mt-active"
  rmdir "$fixture/mt-lock"
}
git() {
  local tracked=false rc=0
  if [[ "$*" == *" merge-tree --write-tree "* && "$*" != *--name-only* ]]; then
    tracked=true
    echo x >> "$fixture/mt-calls"
    printf '%s\n' "${SCHED_LOCK_HELD:-unset}" >> "$fixture/mt-lock-states"
    mt_enter
  fi
  command git "$@" || rc=$?
  if [[ "$tracked" == true ]]; then
    sleep 0.05
    mt_leave
  fi
  return "$rc"
}
mt_calls() { wc -l < "$fixture/mt-calls"; }
mt_max_active() { cat "$fixture/mt-max-active"; }
gh() { [[ "$1 $2" == 'pr view' ]] && { printf ' %s' "$3" >> "$fixture/gh-views"; printf 'UNKNOWN %s\n' "$(head_of "agent/issue-$3" 2>/dev/null || true)"; return 0; }; return 1; }
pr_branch_writer_gate() { return 0; }
tick_prs() { TICK_PRS="$(cat "$fixture/prs.json")"; printf '%s' "$TICK_PRS"; }

# unit rows: id pr branch stage [extra jq object]
census() { # pr:branch:label ...
  local rows=() spec n b l
  for spec in "$@"; do IFS=: read -r n b l <<<"$spec"
    rows+=("$(jq -cn --argjson n "$n" --arg b "$b" --arg h "$(head_of "$b")" --arg l "$l" \
      '{number:$n,headRefOid:$h,headRefName:$b,baseRefName:"main",labels:(if $l == "" then [] else [{name:$l}] end),isDraft:false,mergeable:"UNKNOWN"}')")
  done
  printf '%s\n' "${rows[@]}" | jq -cs . > "$fixture/prs.json"
}
unit() { # id pr stage [extra]
  jq -cn --arg id "$1" --argjson pr "$2" --arg st "$3" --argjson extra "${4:-{\}}" '{id:$id,pr:$pr,issue:$pr,stage:$st,approved_sha:"x",history:[]} + $extra'
}
reset() { # unit json lines...; clears memo, call counters and log
  printf '%s\n' "$@" | jq -cs '{units:.}' > "$UNITS"
  rm -f -- "$A/merge-tree-sweep.json"; : > "$LOG"; : > "$fixture/mt-calls"; : > "$fixture/mt-lock-states"; : > "$fixture/gh-views"; printf '0\n' > "$fixture/mt-active"; printf '0\n' > "$fixture/mt-max-active"; TICK_PRS=""
}
stage_of() { unit_field "$1" .stage; }
printf '0\n' > "$fixture/mt-active"
printf '0\n' > "$fixture/mt-max-active"

census 811:agent/issue-811: 812:agent/issue-812: 813:agent/issue-813: 814:agent/issue-814:
reset "$(unit pr-811 811 review-pending)" "$(unit pr-812 812 review-pending)" "$(unit pr-813 813 review-pending)" "$(unit pr-814 814 review-pending)"
MERGE_SWEEP_WORKERS=2 merge_tree_sweep
[[ "$(mt_calls)" == 4 ]] || fail "worker batch made $(mt_calls) merge-tree calls, want 4"
[[ "$(mt_max_active)" == 2 ]] || fail "worker batch reached $(mt_max_active) active checks, want 2"
[[ "$(grep -c '^false$' "$fixture/mt-lock-states")" == 4 ]] || fail 'local worker checks held the scheduler lock'
[[ -z "$(cat "$fixture/gh-views")" ]] || fail "local worker checks made GitHub calls: $(cat "$fixture/gh-views")"
[[ "$(jq -r 'keys | join(",")' "$A/merge-tree-sweep.json")" == 811,812,813,814 ]] || fail 'clean worker results did not update the memo in PR order'

reset "$(unit pr-811 811 review-pending)" "$(unit pr-812 812 review-pending)" "$(unit pr-813 813 review-pending)" "$(unit pr-814 814 review-pending)"
MERGE_SWEEP_WORKERS=1 merge_tree_sweep
[[ "$(mt_calls)" == 4 && "$(mt_max_active)" == 1 ]] || fail 'worker count one did not preserve serial checks'

# 1. main moved: the conflicting PR goes to repair through the existing route, the clean one is left alone; 2. an unfetched head is fetched.
census 801:agent/issue-801: 802:agent/issue-802:
reset "$(unit pr-801 801 ready-to-merge)" "$(unit pr-802 802 review-pending)"
command git -C "$root" cat-file -e "$(head_of agent/issue-801)^{commit}" 2>/dev/null && fail 'fixture: the clone must start without the PR heads'
merge_tree_sweep
[[ "$(stage_of pr-801)" == repair-pending && "$(unit_field pr-801 .approved_sha)" == '' ]] || fail 'a PR conflicting with main was not sent to repair'
[[ "$(unit_field pr-801 .merge_sweep_head)" == "$(head_of agent/issue-801)" ]] || fail 'the conflicting head was not recorded for the once-per-head guard'
[[ "$(stage_of pr-802)" == review-pending ]] || fail 'a PR that merges clean was moved'
[[ "$(cat "$fixture/gh-views")" == ' 801' ]] || fail "gh was asked about PRs other than the conflicting one: $(cat "$fixture/gh-views")"

# 3. memo: the same (head, main) is not merged again, and a moved main checks it again.
reset "$(unit pr-802 802 review-pending)"
merge_tree_sweep
[[ "$(mt_calls)" == 1 ]] || fail "first pass made $(mt_calls) merge-tree calls, want 1"
merge_tree_sweep
[[ "$(mt_calls)" == 1 ]] || fail 'an unchanged (head, main) was merged again'
MAIN_HEAD="$(head_of agent/issue-801)"
merge_tree_sweep
[[ "$(mt_calls)" == 2 ]] || fail 'a moved main did not trigger a new check'
MAIN_HEAD="$(command git -C "$root" rev-parse refs/remotes/origin/main)"

census 803:agent/issue-803: 801:agent/issue-801:
reset "$(unit pr-803 803 review-pending)" "$(unit pr-801 801 review-pending)"
MERGE_SWEEP_WORKERS=2 merge_tree_sweep
[[ "$(grep 'merge-conflict-attribution' "$LOG" | sed -n 's/.*unit=\([^ ]*\).*/\1/p' | paste -sd, -)" == pr-801,pr-803 ]] || fail 'result application was not in pull request order'

census 811:agent/issue-811:
reset "$(unit pr-811 811 review-pending)"
: > "$PAUSE_FILE"
MERGE_SWEEP_WORKERS=2 merge_tree_sweep
[[ "$(mt_calls)" == 0 ]] || fail 'a paused sweep started local checks'
rm -- "$PAUSE_FILE"

# 4. only idle stages: a unit already in repair or in a live review is not touched.
census 801:agent/issue-801:
for st in repair-pending repair review rereview supervisor-review parked; do
  reset "$(unit pr-801 801 "$st")"
  merge_tree_sweep
  [[ "$(stage_of pr-801)" == "$st" && "$(mt_calls)" == 0 ]] || fail "a $st unit was swept"
done

# 5. a head already sent to repair is not sent again when main moves and the unit comes back with the same head.
reset "$(unit pr-801 801 ready-to-merge)"
merge_tree_sweep
[[ "$(stage_of pr-801)" == repair-pending ]] || fail 'precondition: first sweep sends the conflict to repair'
set_unit pr-801 '.stage="review-pending"'
rm -f -- "$A/merge-tree-sweep.json"; : > "$fixture/gh-views"
merge_tree_sweep
[[ "$(stage_of pr-801)" == review-pending && ! -s "$fixture/gh-views" ]] || fail 'the same head was sent to repair twice'

# 6. not the factory's: session-owned label, hand/ branch, supervisor-owned unit, handoff wait.
census 801:agent/issue-801:session-owned
reset "$(unit pr-801 801 ready-to-merge)"; merge_tree_sweep
[[ "$(stage_of pr-801)" == ready-to-merge ]] || fail 'a session-owned PR was repaired'
census 801:agent/issue-801:
reset "$(unit pr-801 801 ready-to-merge '{"supervisor_owned":true}')"; merge_tree_sweep
[[ "$(stage_of pr-801)" == ready-to-merge ]] || fail 'a supervisor-owned unit was repaired'
reset "$(unit pr-801 801 ready-to-merge '{"hold_handoff_waiting":true}')"; merge_tree_sweep
[[ "$(stage_of pr-801)" == ready-to-merge ]] || fail 'a handoff-waiting unit was repaired'
census 810:hand/issue-810:
reset "$(unit pr-810 810 ready-to-merge)"; merge_tree_sweep
[[ "$(stage_of pr-810)" == ready-to-merge ]] || fail 'a hand-owned PR was repaired'

# 7. attempt cap: two repair rounds since the last ruling leave the unit to the cap path.
census 801:agent/issue-801:
reset "$(unit pr-801 801 review-pending '{"history":[{"stage":"repair-delivered"},{"stage":"repair-delivered"}]}')"; merge_tree_sweep
[[ "$(stage_of pr-801)" == review-pending ]] || fail 'a unit at the repair cap was sent to repair again'

# 8. bounded: MERGE_SWEEP_MAX stops the pass, and the memo keeps only open PRs.
census 803:agent/issue-803: 804:agent/issue-804: 805:agent/issue-805:
reset "$(unit pr-803 803 review-pending)" "$(unit pr-804 804 review-pending)" "$(unit pr-805 805 review-pending)" "$(unit pr-806 806 review-pending)"
MERGE_SWEEP_MAX=2 merge_tree_sweep
[[ "$(mt_calls)" == 2 ]] || fail "MERGE_SWEEP_MAX=2 allowed $(mt_calls) checks"
census 803:agent/issue-803: 806:agent/issue-806:
merge_tree_sweep
[[ "$(jq -r 'keys | join(",")' "$A/merge-tree-sweep.json")" == 803,806 ]] || fail 'the memo kept a PR that is no longer open'

# 9. attribution names the real conflicting paths (head and main as the line records them); a missing object says why.
census 801:agent/issue-801:
reset "$(unit pr-801 801 review-pending)"; merge_tree_sweep
grep -Fq "merge-conflict-attribution unit=pr-801 pr=801 pr_head=$(head_of agent/issue-801) main_sha=$MAIN_HEAD conflicting_files=shared.txt count=1" "$LOG" || fail "attribution did not name the path: $(grep attribution "$LOG")"
[[ "$(merge_conflict_files "$MAIN_HEAD" "$(printf '0%.0s' {1..40})")" == 'unavailable (objects missing)' ]] || fail 'a missing object did not say why'

# 10. a conflict already queued for repair (repair-pending from a conflict, no write-start since) is not flagged a second time,
# even from a stale review census and a newer main; once a repair has started, a new conflict is flagged again.
reset "$(unit pr-801 801 review-pending)"; merge_tree_sweep
conflicts() { jq -r --arg id "$1" '[.units[] | select(.id == $id) | .history[] | select(.stage == "merge-conflict")] | length' "$UNITS"; }
TICK_PRS="$(jq -c '[{number:801,mergeable:"CONFLICTING"}]' <<<'null')"
review_conflict_to_repair pr-801 801 "$(head_of agent/issue-801)" || fail 'a queued conflict was not handled by the review path'
[[ "$(conflicts pr-801)" == 1 ]] || fail "a queued conflict was flagged again ($(conflicts pr-801) merge-conflict events)"
set_unit pr-801 '.history += [{stage:"write-start",work_type:"repair"}] | .stage="review-pending"'
review_conflict_to_repair pr-801 801 "$(head_of agent/issue-801)" || fail 'a conflict after a repair run was dropped'
[[ "$(conflicts pr-801)" == 2 && "$(stage_of pr-801)" == repair-pending ]] || fail 'a conflict after a repair run was not flagged'

head="$(head_of agent/issue-801)"
reset "$(unit pr-801 801 ready-to-merge)"
merge_conflict_to_repair pr-801 801 'merge lane conflict' 'rebase brief' "$head"
jqf -e --arg head "$head" '.units[0] | .stage == "repair-pending" and .merge_rebase_pending == true and .merge_rebase_head == $head' "$UNITS" >/dev/null \
  || fail 'a merge conflict did not queue a rebase worker for its PR head'
[[ "$(grep -Fc "merge rebase queued PR#801 head=$head" "$LOG")" == 1 ]] || fail 'the first conflict did not log one rebase start'
merge_conflict_to_repair pr-801 801 'merge lane conflict' 'rebase brief' "$head"
[[ "$(grep -Fc "merge rebase queued PR#801 head=$head" "$LOG")" == 1 ]] || fail 'the second tick started another rebase for the same head'

reset "$(jqf -cn --arg head "$head" --arg other "$(printf '1%.0s' {1..40})" \
  '{id:"pr-801",pr:801,issue:801,branch:"agent/issue-801",stage:"ready-to-merge",history:[{stage:"write-start",merge_rebase_head:$head},{stage:"write-start",merge_rebase_head:$other}]}')"
merge_conflict_to_repair pr-801 801 'merge lane conflict' 'rebase brief' "$head"
jqf -e '.units[0] | .stage == "ready-to-merge" and (.merge_rebase_pending // false) == false' "$UNITS" >/dev/null \
  || fail 'the conflict cap queued a third rebase'
[[ "$(grep -Fc 'merge rebase exhausted PR#801' "$A/alerts/merge.md")" == 1 ]] || fail 'the second failed rebase did not raise one alert'
merge_conflict_to_repair pr-801 801 'merge lane conflict' 'rebase brief' "$head"
[[ "$(grep -Fc 'merge rebase exhausted PR#801' "$A/alerts/merge.md")" == 1 ]] || fail 'the exhausted rebase alert repeated on the same head'

printf 'merge-tree-sweep.test.sh: PASS\n'
