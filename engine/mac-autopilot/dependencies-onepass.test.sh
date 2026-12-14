#!/usr/bin/env bash
# release_dependency_blocks is one pass: ledger reads and writes stay constant as blocked units grow, and every outcome
# (freed, still blocked, dead blocker routed, cache hit) leaves the same ledger, log and gh calls as the row-by-row version did.
# The expected file was written by the row-by-row version (origin/main at 992ed0d) on this fixture; DEP_ONEPASS_WRITE_EXPECTED=1 rewrites it.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/.." && pwd -P)"
fail() { printf 'dependencies-onepass.test.sh: %s\n' "$*" >&2; exit 1; }

fixture="$test_env_root/dependencies-onepass"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/shim"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
cp "$engine_dir/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
source "$engine_dir/lib.d/blockers.sh"
source "$engine_dir/supervisor-holds.sh"
efficiency_metrics_append_rows() { :; }
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"; LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"; A="$MAC_AUTOPILOT_RUNTIME_DIR"
STAMP=2026-11-08T10:47:12Z; NOW_EPOCH=1794221232
real_jq="$(command -v jq)"
reads="$fixture/jq-reads"; writes="$fixture/writes"; ghlog="$fixture/gh-calls"; blocked_by_calls="$fixture/native-blocker-calls"

# A shim counts the jq runs that read the ledger or a history view (a file argument or a process substitution); hist/js build small strings and do not count.
cat > "$fixture/shim/jq" <<SHIM
#!/usr/bin/env bash
last="\${*: -1}"
case "\$last" in "$UNITS"|/dev/fd/*|/proc/self/fd/*) echo r >> "$reads" ;; esac
echo all >> "$reads.all"
case "\${ZF_TEST_JQ_FAIL:-}" in
  ids-json) [[ " \$* " != *' -Rn '* ]] || exit 91 ;;
  entry-json) [[ " \$* " != *' --argjson checked_at '* ]] || exit 92 ;;
  update-json) [[ " \$* " != *' --argjson entry '* ]] || exit 93 ;;
esac
exec "$real_jq" "\$@"
SHIM
chmod +x "$fixture/shim/jq"

cancel_unit_runs() { :; }
tick_prs() { printf '%s' "${PRS:-[]}"; }
scheduler_issue_state() { # the dead-blocker cases name their state by predecessor number
  case "$1" in
    108) printf '{"state":"ready-for-agent","recut_children":[109]}' ;;
    110) printf '{"state":"tracker"}' ;;
    111) printf '{"state":"ready-for-agent"}' ;;
    140) printf '{"state":"tracker"}' ;;
    9510) printf '{"state":"tracker","recut_children":[9781,9782]}' ;;                  # tracker parent, both children delivered
    9512) printf '{\n  "state": "tracker",\n  "recut_children": [9514, 9522, 9523]\n}' ;; # own parent of 9514, pretty-printed like the state file
    9530) printf '{"tracker_parent":true,"state":"tracker","recut_children":[9531,9532]}' ;; # one child still live
    9600) printf '{"state":"tracker","recut_children":[9601]}' ;;
    9610) printf '{"state":"tracker"}' ;;
    9621) printf '{"state":"needs-recut"}' ;;
    9622) printf '{"state":"on-hold"}' ;;
    9623|9624) printf '{"state":"ready-for-agent"}' ;;
    9630) printf '{"state":"ready-for-agent"}' ;;
    2628) printf '{"state":"tracker","native_subissue_parent":true}' ;;
    5028) printf '{"state":"tracker","native_subissue_parent":true,"recut_children":[5947]}' ;;
    *) printf '{"state":"ready-for-agent"}' ;;
  esac
}
# The native sub-issue read (recut.sh): 2628 has open child 5028 and closed child 5029; NATIVE_STUB_FAIL=1 makes the read fail (rc 2).
native_calls="$fixture/native-calls"
native_parent_subissues_json() {
  printf '%s\n' "$1" >> "$native_calls"
  [[ "${NATIVE_STUB_FAIL:-0}" != 1 ]] || return 2
  case "$1" in
    2628) printf '[{"number":5028,"state":"open","closed_at":"","labels":[]},{"number":5029,"state":"closed","closed_at":"2026-11-10T00:00:00Z","labels":[]}]\n' ;;
    *) printf '[]\n' ;;
  esac
}
# scheduler_lib_context reads the repo from lib.sh once per process; the test presets it so no lib.sh load happens.
SCHEDULER_LIB_CONTEXT_FOR="${SCHEDULER_AGENT_LIB:-}" SCHEDULER_LIB_REPO=test/repo SCHEDULER_LIB_REPO_DIR="$fixture/repo"
dep_states() { # number → state<TAB>labels<TAB>issue state<TAB>reason, from the table the case fills
  local d row
  for d in "$@"; do
    row="${CACHE_ROWS[$d]:-}"
    [[ -z "$row" ]] || printf '%s\t%s\n' "$d" "$row"
  done
}
gh() {
  printf '%s\n' "$*" >> "$ghlog"
  if [[ "$*" == *"/dependencies/blocked_by"* ]]; then
    printf 'x\n' >> "$blocked_by_calls"
    if [[ -n "${BLOCKER_GH_BARRIER:-}" ]]; then
      printf 'x\n' >> "$BLOCKER_GH_BARRIER"
      for _ in {1..100}; do
        [[ "$(wc -l < "$BLOCKER_GH_BARRIER")" -ge 2 ]] && break
        sleep 0.01
      done
      [[ "$(wc -l < "$BLOCKER_GH_BARRIER")" -ge 2 ]] || return 1
    fi
    if [[ "${FAKE_BLOCKER_JSON_ERROR:-0}" == 1 ]]; then printf 'not-json\n'; return 0; fi
    printf '[{"number":91001131,"state":"open","labels":[]},{"number":91001132,"state":"open","labels":[]},{"number":91001133,"state":"closed","labels":[]}]\n'
    return 0
  fi
  case "$*" in
    "pr close"*) return 0 ;;
    *sub_issues*) # dead-root sweep reads the same children: 2628 has open child 5028; the failure switch fails this read too
      [[ "${NATIVE_STUB_FAIL:-0}" != 1 ]] || return 1
      [[ "$*" != *"/issues/2628/"* ]] || printf '5028\n'
      return 0 ;;
    *git/ref/heads/*) printf 'abcdef0123456789\n'; return 0 ;;
  esac
  return 1
}
orig_write_state="$(declare -f write_state)"; eval "orig_$orig_write_state"
write_state() { echo w >> "$writes"; orig_write_state "$@"; }
unit() { # id issue stage [jq edits]
  jq -cn --arg id "$1" --argjson issue "$2" --arg stage "$3" '{id:$id,issue:$issue,stage:$stage,task:"t",branch:"agent/issue-\($issue)",history:[]}' | jq -c "${4:-.}"
}
declare -A CACHE_ROWS=()
reset_run() { rm -f "$reads" "$reads.all" "$writes" "$ghlog" "$A/dep-check.epoch" "$A/dep-check.cache.json"; : > "$LOG"; : > "$ghlog"; : > "$reads"; : > "$reads.all"; : > "$writes"; rm -f "$A/alerts/events.md"; }
count() { wc -l < "$1" | tr -d ' '; }
run_counted() { PATH="$fixture/shim:$PATH" release_dependency_blocks || :; } # || : as the other suites: the function reads a missing epoch file

# ---- scaling: N blocked units, one blocker each ----
scale_fixture() { # N state: N waiters, blocker i is a live unit whose GitHub state is $2
  local n="$1" i rows=""
  CACHE_ROWS=()
  for ((i = 1; i <= n; i++)); do
    rows+="$(unit "issue-$((1000 + i))" "$((1000 + i))" implement-pending)"$'\n'
    rows+="$(unit "issue-$((2000 + i))" "$((2000 + i))" blocked-external ".blocked_on=$((1000 + i)) | .body_blocked_by=[]")"$'\n'
    CACHE_ROWS[$((1000 + i))]="$2"$'\t'
  done
  printf '%s' "$rows" | jq -cs '{units: .}' > "$UNITS"
  printf '{"workers":[]}\n' > "$A/workers.json"
  DEP_DELIVERED_CACHE=()
}
measure() { # N state → "<ledger reads> <writes> <all jq>"
  scale_fixture "$1" "$2"; reset_run
  run_counted
  printf '%s %s %s' "$(count "$reads")" "$(count "$writes")" "$(count "$reads.all")"
}
if [[ "${DEP_ONEPASS_WRITE_EXPECTED:-}" != 1 ]]; then
for st in OPEN MERGED; do
  small="$(measure 5 "$st")"; large="$(measure 20 "$st")"
  printf 'scale %s: N=5 [%s] N=20 [%s] (ledger-reads writes all-jq)\n' "$st" "$small" "$large"
  [[ "${small%% *}" == "${large%% *}" ]] || fail "$st: ledger reads must not grow with blocked units: N=5 '${small}', N=20 '${large}' (reads writes alljq)"
  s="${small#* }"; l="${large#* }"
  [[ "${s%% *}" == "${l%% *}" ]] || fail "$st: ledger writes must not grow with blocked units: N=5 '${small}', N=20 '${large}'"
  [[ "$st" != OPEN ]] || [[ "${small##* }" == "${large##* }" ]] || fail "OPEN: jq runs must not grow with still-blocked units: N=5 '${small}', N=20 '${large}'"
done
scale_fixture 20 MERGED; reset_run; run_counted
[[ "$(jq '[.units[] | select(.stage == "implement-pending" and (.id | startswith("issue-2")))] | length' "$UNITS")" == 20 ]] || fail 'all 20 delivered waiters must be freed'
grep -q 'dep detail steps .*release_row=' "$LOG" || fail 'the pass must log its per-step seconds: dep detail steps'
fi

# ---- equivalence: one ledger with every outcome ----
mixed_fixture() {
  local -a rows=()
  add() { rows+=("$1"); }
  W() { unit "issue-$1" "$1" blocked-external ".blocked_on=$2 | .body_blocked_by=[$2]${3:+ | $3}"; }
  add "$(unit issue-100 100 merged)"; add "$(W 1 100)"                                    # delivered in the ledger
  add "$(unit issue-101 101 implement-pending)"; add "$(W 2 101)"                       # blocker MERGED on GitHub
  add "$(W 3 102)"                                                                       # blocker CLOSED on GitHub, no unit
  add "$(unit issue-103 103 implement-pending)"; add "$(W 4 103)"                        # still blocked
  add "$(W 105 106)"; add "$(W 106 105)"                                                 # mutual wait
  add "$(W 6781 6780 '.dep_wait_delivery=6780')"; add "$(W 6780 6781 '.dep_wait_delivery=6781')" # latched mutual wait
  add "$(unit issue-107 107 parked)"; add "$(W 7 107)"                                   # parked blocker: stop waiting
  add "$(W 8 107 '.history=[{stage:"unblocked",result:"stopped waiting on #107: x"}]')" # ... a second block goes to the supervisor
  add "$(unit issue-108 108 closed)"; add "$(W 9 108 '.issue=9')"                        # dead blocker with a recut child
  add "$(unit issue-110 110 closed)"; add "$(W 10 110)"                                  # dead blocker: tracker parent
  add "$(unit issue-111 111 closed)"; add "$(W 11 111)"                                  # dead blocker: nobody to wait for
  add "$(W 12 112)"; add "$(W 13 112 '.history=[{stage:"epic-not-predecessor",result:"#112"}]')" # roadmap epic, first and second time
  add "$(W 14 113 '.stacked_on="issue-9" | .body_blocked_by=[]')"                        # stacked, not declared: skipped
  add "$(W 15 113 '.stacked_on="issue-9"')"                                              # stacked, declared: judged
  add "$(W 16 113 '.size_recut_pending=true')"                                           # size recut: skipped
  add "$(W 17 114)"                                                                      # no cached state: skipped
  add "$(unit issue-115 115 implement)"; add "$(W 18 115 '.dep_wait_delivery=115')"      # marker, closed on GitHub, live unit
  add "$(W 19 116 '.dep_wait_delivery=116')"                                             # marker, closed on GitHub, no unit
  add "$(W 20 117 'del(.body_blocked_by) | .task="x\n--- issue 正文（任务数据）---\n## Blocked by\n- #117\n--- 正文结束 ---"')" # older unit, no stored list
  add "$(unit issue-118 118 implement-pending)"; add "$(W 21 118 '.labels=["stack-pilot"]')" # stack pilot with no ready predecessor
  add "$(unit issue-119 119 merged)"; add "$(unit issue-22 22 parked '.blocked_on=119 | .parked_reason="waiting-predecessor"')" # parked on a delivered blocker
  add "$(unit issue-120 120 implement)"; add "$(unit issue-23 23 parked '.blocked_on=120 | .dep_wait_delivery=120 | .parked_reason="waiting-predecessor"')" # marked, live blocker
  add "$(unit issue-24 24 parked '.blocked_on=121 | .parked_reason="waiting-predecessor"')" # parked on a closed blocker
  add "$(W 130 131)"; add "$(W 132 133 '.pr=900')"                                       # own issue closed / closed as not planned
  add "$(unit issue-150 150 parked '.blocked_on=119 | .parked_reason="waiting-predecessor" | .pr=901')"  # freed first ...
  add "$(unit issue-27 27 parked '.blocked_on=150 | .dep_wait_delivery=150 | .parked_reason="waiting-predecessor"')" # ... so this marked waiter sees a live row, not the parked one the index read
  add "$(unit issue-25 25 blocked-external)"                                             # no predecessor named
  add "$(unit issue-140 140 closed)"; add "$(W 26 140 '.dep_wait_delivery=140')"         # dead predecessor reaches the arbiter
  printf '%s\n' "${rows[@]}" | jq -cs '{units: .}' > "$UNITS"
  printf '{"workers":[]}\n' > "$A/workers.json"
  DEP_DELIVERED_CACHE=()
  CACHE_ROWS=([102]=$'CLOSED\t' [101]=$'MERGED\t' [103]=$'OPEN\t' [106]=$'OPEN\t' [105]=$'OPEN\t' [107]=$'OPEN\t' [108]=$'OPEN\t' [110]=$'OPEN\t'
    [111]=$'OPEN\t' [112]=$'OPEN\troadmap-epic' [113]=$'OPEN\t' [115]=$'CLOSED\t' [116]=$'CLOSED\t' [117]=$'OPEN\t' [118]=$'OPEN\t' [119]=$'MERGED\t' [109]=$'OPEN\t'
    [120]=$'OPEN\t' [121]=$'CLOSED\t' [131]=$'OPEN\t' [140]=$'OPEN\t' [130]=$'CLOSED\t' [133]=$'CLOSED\t' [132]=$'CLOSED\t\tCLOSED\tNOT_PLANNED' [150]=$'CLOSED\t'
    [6780]=$'OPEN\t' [6781]=$'OPEN\t')
}
snapshot() { # normalised ledger, log without the timing line, and gh calls
  printf '== ledger\n'; jq -S 'del(.units[].factory_eligible_at)' "$UNITS"
  printf '== log\n'; grep -v 'dep detail steps' "$LOG" | sed 's/ secs=[0-9]*s//'
  printf '== gh\n'; cat "$ghlog"
  printf '== cache\n'; jq -S . "$A/dep-check.cache.json"
}
mixed_fixture; reset_run; PRS='[{"number":900}]'
run_counted
jq -e '.units[] | select(.id == "issue-6781") | .stage == "supervisor-review" and (.note | contains("#6780") and contains("#6781") and contains("rule which goes first") and contains("merge the two"))' "$UNITS" >/dev/null \
  || fail 'latched dependency cycle must send the larger issue to the supervisor with both issues and the ruling request'
jq -e '.units[] | select(.id == "issue-6780") | .stage == "blocked-external" and .blocked_on == 6781' "$UNITS" >/dev/null \
  || fail 'latched dependency cycle must leave the smaller issue blocked'
cycle_escalations_before="$(jq '[.units[] | select(.issue == 6780 or .issue == 6781) | .history[] | select(.stage == "supervisor-escalated")] | length' "$UNITS")"
out="$(snapshot)"
reset_log() { : > "$LOG"; : > "$ghlog"; }; reset_log
run_counted
[[ "$(jq '[.units[] | select(.issue == 6780 or .issue == 6781) | .history[] | select(.stage == "supervisor-escalated")] | length' "$UNITS")" == "$cycle_escalations_before" ]] \
  || fail 'second pass sent a latched cycle unit to the supervisor again'
! grep -q 'supervisor-review unit=issue-6781:' "$LOG" || fail 'second pass logged another latched-cycle escalation'
out+=$'\n== cache hit\n'"$(snapshot)"
expected="$script_dir/dependencies-onepass.expected"
if [[ "${DEP_ONEPASS_WRITE_EXPECTED:-}" == 1 ]]; then printf '%s\n' "$out" > "$expected"; echo "wrote $expected"; exit 0; fi
printf '%s\n' "$out" > "$fixture/actual"
cmp -s "$fixture/actual" "$expected" || { diff "$expected" "$fixture/actual" | head -40 >&2; fail 'ledger, log or gh calls differ from the row-by-row version'; }
# The asserts below read the ledger and the log only, so they sit after the snapshot comparison and leave the expected file alone.
tracker_fixture() { # edits: 9511 waits on tracker 9510 (real_wait latched); 9514 on its own parent 9512; 9540 on tracker 9530 with a live child
  local -a rows=()
  rows+=("$(unit issue-9781 9781 merged)" "$(unit issue-9782 9782 awaiting-live-event)")
  rows+=("$(unit issue-9511 9511 blocked-external '.blocked_on=9510 | .dep_wait_delivery=9510 | .body_blocked_by=[9510]')")
  rows+=("$(unit issue-9522 9522 merged)" "$(unit issue-9523 9523 "${SIBLING_STAGE:-implement-pending}")")
  rows+=("$(unit issue-9514 9514 blocked-external '.blocked_on=9512 | .body_blocked_by=[9512]')")
  rows+=("$(unit issue-9531 9531 merged)" "$(unit issue-9532 9532 implement-pending)")
  rows+=("$(unit issue-9540 9540 blocked-external '.blocked_on=9530 | .dep_wait_delivery=9530 | .body_blocked_by=[9530]')")
  printf '%s\n' "${rows[@]}" | jq -cs '{units: .}' > "$UNITS"
  printf '{"workers":[]}\n' > "$A/workers.json"
  DEP_DELIVERED_CACHE=(); CACHE_ROWS=([9510]=$'OPEN\t' [9512]=$'OPEN\t' [9530]=$'OPEN\t')
}
stage_of() { jq -r --arg id "$1" '.units[] | select(.id == $id) | .stage' "$UNITS"; }
unit_json() { jq -c --arg id "$1" '.units[] | select(.id == $id)' "$UNITS"; }
tracker_fixture; reset_run; run_counted
[[ "$(stage_of issue-9511)" == implement-pending ]] || fail "case A: a latched wait on a tracker whose children are delivered must free the unit, got $(stage_of issue-9511)"
grep -q 'unit issue-9511 unblocked: #9510 tracker' "$LOG" || fail 'case A: the release must log the tracker unblock'
[[ "$(jq -r '.units[] | select(.id == "issue-9511") | .dep_wait_delivery // "none"' "$UNITS")" == none ]] || fail 'case A: the delivery marker must end with the release'
dep_delivered_snapshot
dep_cleared "$(unit_json issue-9511)" 9510 || fail 'case A: dispatch must not re-park the freed unit (dep_cleared)'
! park_if_body_blocked "$(unit_json issue-9511)" || fail 'case A: park_if_body_blocked parked the freed unit again'
[[ "$(stage_of issue-9514)" == blocked-external ]] || fail "case B: a child waits on its live sibling 9523, got $(stage_of issue-9514)"
dep_cleared "$(unit_json issue-9514)" 9512 && fail 'case B: dep_cleared must hold while sibling 9523 is undelivered'
[[ "$(stage_of issue-9540)" == blocked-external ]] || fail 'negative: a tracker with an undelivered child must still block'
dep_cleared "$(unit_json issue-9540)" 9530 && fail 'negative: dep_cleared must hold on a tracker with a live child'
SIBLING_STAGE=merged tracker_fixture; reset_run; run_counted
[[ "$(stage_of issue-9514)" == implement-pending ]] || fail "case B: once its siblings are delivered the child must not wait on its own parent, got $(stage_of issue-9514)"
grep -q 'unit issue-9514 unblocked: #9512 tracker' "$LOG" || fail 'case B: the release must log the unblock'
[[ "$(stage_of issue-9540)" == blocked-external ]] || fail 'negative: the live child 9532 still blocks 9540 after the second pass'
SIBLING_STAGE=merged tracker_fixture; dep_delivered_snapshot
dep_cleared "$(unit_json issue-9514)" 9512 || fail 'case B: dispatch must see the siblings delivered (dep_cleared)'
grep -q 'issue #9514 waits on tracker #9512, its own parent' "$LOG" || fail 'case B: the rewrite must name itself in the log'

# Dead roots either point at live recut work or enter the existing dep-dead path.
dead_root_fixture() {
  printf '%s\n' "$@" | jq -cs '{units:.}' > "$UNITS"
  printf '{"workers":[]}\n' > "$A/workers.json"
  DEP_DELIVERED_CACHE=()
  reset_run
}
dead_root_fixture \
  "$(unit issue-9600 9600 closed)" \
  "$(unit issue-9601 9601 implement-pending)" \
  "$(unit issue-9690 9690 blocked-external '.blocked_on=9600 | .dep_wait_delivery=9600 | .body_blocked_by=[9600]')"
CACHE_ROWS=([9600]=$'OPEN\t' [9601]=$'OPEN\t' [9690]=$'OPEN\t')
run_counted
jq -e '.units[] | select(.id=="issue-9690") | .stage=="blocked-external" and .blocked_on==9601 and .dep_wait_delivery==9601 and .history[-1].stage=="blocker-repointed"' "$UNITS" >/dev/null \
  || fail "a latched wait on a closed tracker must follow its open child: $(jq -c '.units[] | select(.id=="issue-9690")' "$UNITS")"
jq -e '.units[] | select(.id=="issue-9690") | .task | contains("Do not report BLOCKED-ON #9600")' "$UNITS" >/dev/null \
  || fail "a repointed unit's brief must tell the worker not to report BLOCKED-ON the recut root"
if dep="$(blocking_body_dependency "$(jq -c '.units[] | select(.id=="issue-9690")' "$UNITS")")"; then fail "a repointed unit must not re-block on its recut root through the body: #$dep"; fi

dead_root_fixture \
  "$(unit issue-9610 9610 closed)" \
  "$(unit issue-9691 9691 blocked-external '.blocked_on=9610 | .body_blocked_by=[9610]')"
CACHE_ROWS=([9610]=$'OPEN\t' [9691]=$'OPEN\t')
run_counted
jq -e '.units[] | select(.id=="issue-9691") | .stage=="implement-pending" and .blocked_on==null and any(.history[]; .stage=="unblocked" and .result=="#9610 closed on purpose (tracker/spec parent)")' "$UNITS" >/dev/null \
  || fail "a closed tracker with no open child must use the tracker-parent unblock path: $(jq -c '.units[] | select(.id=="issue-9691")' "$UNITS")"

dead_root_fixture \
  "$(unit issue-9692 9692 blocked-external '.blocked_on=9623 | .dep_wait_delivery=9623 | .body_blocked_by=[9623]')"
CACHE_ROWS=([9623]=$'OPEN\tneeds-owner\tOPEN\t' [9692]=$'OPEN\t')
run_counted
jq -e '.units[] | select(.id=="issue-9692") | .stage=="supervisor-review" and .dep_dead_proved==9623 and .blocked_on==null and any(.history[]; .stage=="dep-dead-proved")' "$UNITS" >/dev/null \
  || fail "an open needs-owner issue with no unit must use dep-dead proof: $(jq -c '.units[] | select(.id=="issue-9692")' "$UNITS")"

dead_root_fixture \
  "$(unit issue-9693 9693 parked '.parked_reason="on-hold"')" \
  "$(unit issue-9694 9694 blocked-external '.blocked_on=9693 | .dep_wait_delivery=9693 | .body_blocked_by=[9693]')"
CACHE_ROWS=([9693]=$'OPEN\ton-hold\tOPEN\t' [9694]=$'OPEN\t')
run_counted
jq -e '.units[] | select(.id=="issue-9694") | .stage=="blocked-external" and .dep_dead_proved==null and .blocked_on==9693' "$UNITS" >/dev/null \
  || fail "an on-hold parked root must keep its waiter blocked: $(jq -c '.units[] | select(.id=="issue-9694")' "$UNITS")"

dead_root_fixture \
  "$(unit issue-9621 9621 implement-pending)" \
  "$(unit issue-9622 9622 blocked-external '.blocked_on=9621 | .dep_wait_delivery=9621 | .body_blocked_by=[9621]')"
CACHE_ROWS=([9621]=$'OPEN\t' [9622]=$'OPEN\t')
run_counted
jq -e '.units[] | select(.id=="issue-9622") | .stage=="blocked-external" and .blocked_on==9621 and .dep_dead_proved==null' "$UNITS" >/dev/null \
  || fail "a live root must keep its waiter blocked: $(jq -c '.units[] | select(.id=="issue-9622")' "$UNITS")"

# A no-unit issue still on an automatic route can deliver, so neither the
# recut queue nor an expiring hold is proof that its dependents are dead.
dead_root_fixture \
  "$(unit issue-9695 9695 blocked-external '.blocked_on=9621 | .dep_wait_delivery=9621 | .body_blocked_by=[9621]')" \
  "$(unit issue-9696 9696 blocked-external '.blocked_on=9622 | .dep_wait_delivery=9622 | .body_blocked_by=[9622]')" \
  "$(unit issue-9697 9697 blocked-external '.blocked_on=9624 | .dep_wait_delivery=9624 | .body_blocked_by=[9624]')"
CACHE_ROWS=([9621]=$'OPEN\tneeds-recut\tOPEN\t' [9622]=$'OPEN\ton-hold\tOPEN\t' [9624]=$'OPEN\topt-lane,pipeline-system\tOPEN\t' [9695]=$'OPEN\t' [9696]=$'OPEN\t' [9697]=$'OPEN\t')
run_counted
jq -e '[.units[] | select(.id=="issue-9695" or .id=="issue-9696" or .id=="issue-9697") | .stage=="blocked-external"] | all' "$UNITS" >/dev/null \
  || fail 'no-unit roots on recut, hold or opt-lane routes must remain blocked'

# Native parent: #2628 has no recut_children; its open native child is #5028, a tracker whose recut child #5947 is delivered.
native_root_rows() {
  dead_root_fixture \
    "$(unit issue-2628 2628 closed)" \
    "$(unit issue-1271 1271 blocked-external '.blocked_on=2628 | .dep_wait_delivery=2628 | .body_blocked_by=[2628]')" \
    "$(unit issue-5947 5947 merged)"
  CACHE_ROWS=([2628]=$'OPEN\t' [5028]=$'OPEN\t')
}
# (a) and (b): the first pass repoints the waiter to #5028 (not "closed on purpose"); the next pass clears it through #5028's delivered recut child.
native_root_rows; : > "$native_calls"; run_counted
jq -e '.units[] | select(.id=="issue-1271") | .stage=="blocked-external" and .blocked_on==5028 and .dep_wait_delivery==5028
  and any(.history[]; .stage=="blocker-repointed") and ([.history[] | select(.stage=="unblocked")] | length == 0)' "$UNITS" >/dev/null \
  || fail "(a) a closed native parent with no recut_children must repoint its waiter to its open native child: $(unit_json issue-1271)"
rm -f "$A/dep-check.epoch"; run_counted
jq -e '.units[] | select(.id=="issue-1271") | .stage=="implement-pending" and .blocked_on==null' "$UNITS" >/dev/null \
  || fail "(b) the next pass must clear the waiter once #5028's recut child #5947 is delivered: $(unit_json issue-1271)"
# (c) the native read fails: the blocker is not cleared, so the waiter is neither repointed nor unblocked.
native_root_rows; : > "$native_calls"; export NATIVE_STUB_FAIL=1; run_counted; unset NATIVE_STUB_FAIL
jq -e '.units[] | select(.id=="issue-1271") | .stage=="blocked-external" and .blocked_on==2628 and ([.history[] | select(.stage=="unblocked" or .stage=="blocker-repointed")] | length == 0)' "$UNITS" >/dev/null \
  || fail "(c) a failed native read must neither repoint nor unblock the waiter: $(unit_json issue-1271)"
# (d) a plain closed blocker with no native flag and no children never reaches the native read.
dead_root_fixture \
  "$(unit issue-9698 9698 closed)" \
  "$(unit issue-9699 9699 blocked-external '.blocked_on=9698 | .body_blocked_by=[9698]')"
CACHE_ROWS=([9698]=$'OPEN\t' [9699]=$'OPEN\t'); : > "$native_calls"; run_counted
[[ ! -s "$native_calls" ]] || fail "(d) a plain blocker must not cost a native sub-issue read: $(cat "$native_calls")"

# A closed GitHub issue retires an unchanged supervisor-review unit once.
CACHE_ROWS=([5974]=$'CLOSED\t')
unit issue-5974 5974 supervisor-review | jq -s '{units:.}' > "$UNITS"
printf '{"workers":[]}\n' > "$A/workers.json"
DEP_DELIVERED_CACHE=(); reset_run; run_counted
[[ "$(jq -r '.units[0].stage' "$UNITS")" == closed ]] || fail 'a closed GitHub issue did not retire its supervisor-review unit'
[[ "$(jq '[.units[0].history[] | select(.stage == "issue-closed" and (.result | contains("issue #5974")))] | length' "$UNITS")" == 1 ]] \
  || fail 'retiring the unit did not record one issue-naming history event'
writes_after_close="$(count "$writes")"
run_counted
[[ "$(count "$writes")" == "$writes_after_close" ]] || fail 'a rerun wrote the already retired unit again'
[[ "$(jq '[.units[0].history[] | select(.stage == "issue-closed")] | length' "$UNITS")" == 1 ]] || fail 'a rerun added a second issue-closed event'

# No blocker means there is no event to wait for. Resume only when the current
# GitHub label cache still says ready-for-agent; stale ledger labels do not count.
CACHE_ROWS=(); reset_run
CACHE_ROWS=([25]=$'OPEN\tready-for-agent\tOPEN\t' [26]=$'OPEN\tready-for-agent\tOPEN\t' [27]=$'OPEN\tneeds-recut\tOPEN\t')
{
  unit issue-25 25 blocked-external '.labels=["ready-for-agent"]'
  unit issue-26 26 blocked-external '.labels=["ready-for-agent"]'
  unit issue-27 27 blocked-external '.labels=["ready-for-agent"]'
} | jq -cs '{units:.}' > "$UNITS"
run_counted
[[ "$(jq -r '.units[] | select(.id=="issue-25") | .stage' "$UNITS")" == implement-pending ]] || fail 'a ready unit with no recorded blocker must resume'
[[ "$(jq -r '.units[] | select(.id=="issue-26") | .stage' "$UNITS")" == implement-pending ]] || fail 'a second ready unit with no recorded blocker must resume'
[[ "$(jq -r '.units[] | select(.id=="issue-27") | .stage' "$UNITS")" == supervisor-review ]] || fail 'a stale ready label must not release a non-ready issue'

# Native blocked_by reads share the existing DEP_CHECK_SECONDS cache, including
# across a dep-check refresh that rewrites the state snapshot in the same file.
reset_run
NOW_EPOCH=1794221232; DEP_CHECK_SECONDS=600; REPO=test/repo
: > "$blocked_by_calls"
printf '{"units":[]}\n' > "$UNITS"
printf '{"workers":[]}\n' > "$A/workers.json"
hand_agent_worktree_pid() { return 1; }
for _ in 1 2; do
  supervisor_hold_owner_state 9000100 external-deliverable || fail 'native blocker check failed'
  [[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]] || fail 'native blocker cache changed the blocked decision'
done
[[ "$(count "$blocked_by_calls")" == 1 ]] || fail "two reads in one DEP_CHECK_SECONDS window made $(count "$blocked_by_calls") native API calls"
[[ "$(jq -r '.blocked_by["9000100"].ids | join(", ")' "$A/dep-check.cache.json")" == '91001131, 91001132' ]] || fail 'native blocker cache lost one of multiple open blockers'
rm -f "$A/dep-check.epoch"
run_counted
supervisor_hold_owner_state 9000100 external-deliverable || fail 'native blocker check after dep refresh failed'
[[ "$(count "$blocked_by_calls")" == 1 ]] || fail 'release_dependency_blocks dropped the native blocker cache'
NOW_EPOCH=$((NOW_EPOCH + DEP_CHECK_SECONDS))
supervisor_hold_owner_state 9000100 external-deliverable || fail 'native blocker refresh failed'
[[ "$(count "$blocked_by_calls")" == 2 ]] || fail 'native blocker cache did not refresh at DEP_CHECK_SECONDS'
: > "$fixture/blocker-gh-barrier"
export BLOCKER_GH_BARRIER="$fixture/blocker-gh-barrier"
(
  supervisor_hold_owner_state 9000101 external-deliverable || exit 1
  [[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]]
) &
first_reader=$!
(
  supervisor_hold_owner_state 9000101 external-deliverable || exit 1
  [[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]]
) &
second_reader=$!
wait "$first_reader" || fail 'first concurrent native blocker reader failed'
wait "$second_reader" || fail 'second concurrent native blocker reader failed'
unset BLOCKER_GH_BARRIER
[[ "$(count "$blocked_by_calls")" == 4 ]] || fail 'cache lock was held across the concurrent native blocker API calls'
(
  supervisor_hold_owner_state 9000102 external-deliverable || exit 1
  [[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]]
) &
first_issue_reader=$!
(
  supervisor_hold_owner_state 9000103 external-deliverable || exit 1
  [[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]]
) &
second_issue_reader=$!
wait "$first_issue_reader" || fail 'first concurrent distinct-issue reader failed'
wait "$second_issue_reader" || fail 'second concurrent distinct-issue reader failed'
[[ "$(count "$blocked_by_calls")" == 6 ]] || fail 'concurrent reads of distinct issues did not each make one API call'
[[ "$(jq -r '.blocked_by["9000102"].ids | join(", ")' "$A/dep-check.cache.json")" == '91001131, 91001132' ]] \
  || fail 'first concurrent distinct-issue cache entry was lost'
[[ "$(jq -r '.blocked_by["9000103"].ids | join(", ")' "$A/dep-check.cache.json")" == '91001131, 91001132' ]] \
  || fail 'second concurrent distinct-issue cache entry was lost'
mv() { return 1; }
write_failure_calls_before="$(count "$blocked_by_calls")"
supervisor_hold_owner_state 9000104 external-deliverable || fail 'native blocker cache-write failure changed the blocked decision'
[[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]] || fail 'cache-write failure changed the fresh blocker result'
supervisor_hold_owner_state 9000104 external-deliverable || fail 'second native blocker check after cache-write failure failed'
[[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]] || fail 'second native blocker check after cache-write failure lost the fresh result'
unset -f mv
write_failure_calls_after="$(count "$blocked_by_calls")"
[[ "$((write_failure_calls_after - write_failure_calls_before))" == 2 ]] || fail 'cache-write failure did not let the next call refetch'
[[ ! -s "$A/dep-check.cache.lock" ]] || fail 'cache lock file contains fallback records'
unset DEP_CHECK_SECONDS

# An open issue delivered by a merged implementation PR must leave the ready queue, while a session-owned state stays put.
declare -A ISSUE_STATES=([991]=ready-for-agent [992]=on-hold [993]=ready-for-agent)
issue_transition_calls="$fixture/merged-issue-transitions"; : > "$issue_transition_calls"
scheduler_issue_state() { printf '{"state":"%s"}\n' "${ISSUE_STATES[$1]}"; }
scheduler_conclude_merged_pr() {
  printf '%s %s\n' "$1" "$2" >> "$issue_transition_calls"
  [[ "${ISSUE_STATES[$1]}" == ready-for-agent ]] || return 1
  ISSUE_STATES[$1]=awaiting-release
}
CACHE_ROWS=([991]=$'MERGED\t\tOPEN\t\t\t\t8001' [992]=$'MERGED\t\tOPEN\t\t\t\t8002' [993]=$'CLOSED\t\tCLOSED\t\t\t\t')
printf '%s\n' "$(unit issue-991 991 parked)" "$(unit issue-992 992 supervisor-review)" "$(unit issue-993 993 blocked-external)" \
  | jq -cs '{units:.}' > "$UNITS"
printf '{"workers":[]}\n' > "$A/workers.json"
reset_run; PRS='[]'; run_counted
[[ "${ISSUE_STATES[991]}" == awaiting-release ]] || fail 'a MERGED+OPEN ready-for-agent issue must reach awaiting-release'
[[ "${ISSUE_STATES[992]}" == on-hold ]] || fail 'a MERGED+OPEN on-hold issue must keep its state'
[[ "$(cat "$issue_transition_calls")" == '991 8001' ]] || fail 'only the ready-for-agent issue may use the merged-PR transition'
jqf -e '.units[] | select(.id == "issue-991") | .stage == "merged" and .history[-1].stage == "issue-merged" and .history[-1].result == "issue #991 delivered by merged PR; awaiting release"' "$UNITS" >/dev/null \
  || fail 'the merged issue history must use the awaiting-release wording'
grep -Fq 'unit=issue-991 issue #991 delivered by merged PR; awaiting release' "$LOG" || fail 'the merged issue log must use the awaiting-release wording'
jqf -e '.units[] | select(.id == "issue-992") | .stage == "merged" and .awaiting_release_pending == null' "$UNITS" >/dev/null \
  || fail 'an on-hold issue must retire its unit without a deferred state transition'
jqf -e '.units[] | select(.id == "issue-993") | .stage == "closed" and .history[-1].stage == "issue-closed" and .history[-1].result == "issue #993 already closed on GitHub"' "$UNITS" >/dev/null \
  || fail 'a CLOSED issue must keep the existing retirement path'
grep -Fq 'unit=issue-993 issue #993 already closed on GitHub; retired' "$LOG" || fail 'a CLOSED issue must keep the existing log wording'

# lib.sh callers have no scheduler-local A; use the repo runtime cache if no
# scheduler runtime directory was forwarded either.
reset_run
REPO_DIR="$fixture/fallback-repo"; mkdir -p "$REPO_DIR"; unset A MAC_AUTOPILOT_RUNTIME_DIR
NOW_EPOCH=1794221232; DEP_CHECK_SECONDS=600
: > "$blocked_by_calls"
for _ in 1 2; do
  supervisor_hold_owner_state 9000100 external-deliverable || fail 'native blocker check without scheduler A failed'
  [[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]] || fail 'fallback native blocker cache changed the blocked decision'
done
[[ "$(count "$blocked_by_calls")" == 1 ]] || fail "two reads without scheduler A made $(count "$blocked_by_calls") native API calls"
[[ "$(jq -r '.blocked_by["9000100"].ids | join(", ")' "$REPO_DIR/.scratch-supervisor/autopi/dep-check.cache.json")" == '91001131, 91001132' ]] \
  || fail 'fallback native blocker cache did not persist the open blocker IDs'
unset DEP_CHECK_SECONDS

# Malformed API data stays fail closed and is cached for the same window.
assert_blocker_query_failure_cached() {
  local issue="$1" rc
  A="$fixture/supervisor/autopi/blocker-error-malformed"; mkdir -p "$A"
  NOW_EPOCH=1794221232; DEP_CHECK_SECONDS=600; REPO=test/repo
  rm -f "$A/dep-check.cache.json" "$A/dep-check.cache.lock"
  : > "$blocked_by_calls"
  FAKE_BLOCKER_JSON_ERROR=1
  unset ZF_TEST_JQ_FAIL
  if PATH="$fixture/shim:$PATH" supervisor_hold_owner_state "$issue" external-deliverable; then
    fail 'malformed blocker response unexpectedly returned a known owner state'
  else
    rc=$?
  fi
  [[ "$rc" == 2 && "$SUPERVISOR_HOLD_OWNER_STATE" == unknown ]] || fail 'malformed blocker response did not fail closed'
  (
    if PATH="$fixture/shim:$PATH" supervisor_hold_owner_state "$issue" external-deliverable; then exit 1; else rc=$?; fi
    [[ "$rc" == 2 && "$SUPERVISOR_HOLD_OWNER_STATE" == unknown ]]
  ) || fail 'cached malformed blocker response was not fail closed in a second process'
  [[ "$(count "$blocked_by_calls")" == 1 ]] || fail 'cached malformed blocker response caused more than one REST read'
  unset FAKE_BLOCKER_JSON_ERROR DEP_CHECK_SECONDS
}
assert_blocker_query_failure_cached 9000105

# Cache JSON or disk write failures preserve the fresh result and force the next call to refetch.
assert_blocker_cache_write_failure_refetches() {
  local issue="$1" mode="$2" calls_before calls_after
  A="$fixture/supervisor/autopi/blocker-write-$mode"; mkdir -p "$A"
  NOW_EPOCH=1794221232; DEP_CHECK_SECONDS=600; REPO=test/repo
  rm -f "$A/dep-check.cache.json" "$A/dep-check.cache.lock"
  : > "$blocked_by_calls"
  unset FAKE_BLOCKER_JSON_ERROR
  export ZF_TEST_JQ_FAIL="$mode"
  PATH="$fixture/shim:$PATH" supervisor_hold_owner_state "$issue" external-deliverable \
    || fail "$mode cache-write failure discarded the fresh blocker result"
  [[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]] || fail "$mode cache-write failure changed the fresh blocker state"
  [[ "$OPEN_BLOCKER_IDS" == '91001131, 91001132' ]] || fail "$mode cache-write failure discarded fresh blocker IDs"
  calls_before="$(count "$blocked_by_calls")"
  PATH="$fixture/shim:$PATH" supervisor_hold_owner_state "$issue" external-deliverable \
    || fail "$mode second blocker check failed"
  [[ "$SUPERVISOR_HOLD_OWNER_STATE" == blocked ]] || fail "$mode second blocker check lost the fresh result"
  calls_after="$(count "$blocked_by_calls")"
  [[ "$((calls_after - calls_before))" == 1 ]] || fail "$mode cache-write failure did not let the next call refetch"
  [[ ! -s "$A/dep-check.cache.lock" ]] || fail "$mode cache lock file contains fallback records"
  unset ZF_TEST_JQ_FAIL DEP_CHECK_SECONDS
}
assert_blocker_cache_write_failure_refetches 9000106 ids-json
assert_blocker_cache_write_failure_refetches 9000107 entry-json

cycle_fixture() {
  printf '%s\n' \
    "$(unit issue-7001 7001 blocked-external '.blocked_on=7002 | .dep_wait_delivery=7002 | .body_blocked_by=[7002]')" \
    "$(unit issue-7002 7002 blocked-external '.blocked_on=7003 | .dep_wait_delivery=7003 | .body_blocked_by=[7003]')" \
    "$(unit issue-7003 7003 blocked-external '.blocked_on=7001 | .dep_wait_delivery=7001 | .body_blocked_by=[7001]')" \
    | jq -s '{units:.}' > "$UNITS"
  printf '{"workers":[]}\n' > "$A/workers.json"
  DEP_DELIVERED_CACHE=(); CACHE_ROWS=([7001]=$'OPEN\t' [7002]=$'OPEN\t' [7003]=$'OPEN\t')
}
cycle_fixture; reset_run; run_counted
[[ "$(jq '[.units[] | .history[]? | select(.stage == "supervisor-escalated")] | length' "$UNITS")" == 1 ]] \
  || fail 'a three-node dependency cycle must make one supervisor request'
cycle_note="$(jq -r '[.units[] | select(.stage == "supervisor-review") | .note] | .[0]' "$UNITS")"
for cycle_issue in 7001 7002 7003; do
  [[ "$cycle_note" == *"#$cycle_issue"* ]] || fail "the cycle handoff must list #$cycle_issue: $cycle_note"
done
assert_blocker_cache_write_failure_refetches 9000108 update-json

export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
A="$MAC_AUTOPILOT_RUNTIME_DIR"; UNITS="$A/units.json"; LOG="$A/scheduler.log"
NOW_EPOCH="$(date +%s)"; STAMP="$(date -u -d "@$NOW_EPOCH" +%Y-%m-%dT%H:%M:%SZ)"
CACHE_ROWS=([93817]=$'OPEN\tneeds-info\tOPEN')
printf '%s\n' "$(unit issue-93817 93817 needs-human)" | jq -cs '{units:.}' > "$UNITS"
printf '{"workers":[]}\n' > "$A/workers.json"
reset_run; PRS='[]'; run_counted
jqf -e '.states["93817"].state == "OPEN" and .states["93817"].labels == "needs-info"' "$A/dep-check.cache.json" >/dev/null \
  || fail 'a needs-human issue must be included in the dependency batch snapshot'

CACHE_ROWS=([1132]=$'CLOSED\t')
printf '%s\n' "$(unit issue-1135 1135 blocked-external '.blocked_on=1132 | .dep_wait_delivery=1132 | .size_recut_pending=true | .body_blocked_by=[1132]')" | jq -cs '{units:.}' > "$UNITS"
printf '{"workers":[]}\n' > "$A/workers.json"
DEP_DELIVERED_CACHE=(); reset_run; PRS='[]'; run_counted
jqf -e '.units[] | select(.id == "issue-1135") | .stage == "blocked-external" and .size_recut_pending == true and .blocked_on == null and .dep_wait_delivery == null and ([.history[] | select(.stage == "stale-block-cleared")] | length) == 1' "$UNITS" >/dev/null \
  || fail "a closed blocker edge must clear while a size recut keeps ownership: $(jqf -c '.units[] | select(.id == "issue-1135")' "$UNITS")"

echo 'dependencies-onepass.test.sh: ok'
