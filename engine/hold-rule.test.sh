#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# hold.sh --rule refuses a hold that is neither scheduler-stop-loss nor on the supervisor/head allowlist, and a non-owner comment.
export ZF_REPO=test/repo ZF_REPO_DIR="$MODEL_POLICY_TEST_REPO" AGENT_DRY_RUN=0
source "$SCRIPT_DIR/lib.sh"
cat > "$test_env_bin/gh" <<'EOT'
#!/usr/bin/env bash
[[ "$1:${2:-}" == api:repos/test/repo/issues/comments/7 ]] || exit 64
body='{"issue_url":"https://api.github.com/repos/test/repo/issues/5","author_association":"NONE","html_url":"u"}'
if [[ " $* " == *" --include "* ]]; then printf 'HTTP/1.1 200 OK\n\n%s\n' "$body"; else printf '%s\n' "$body"; fi
EOT
chmod +x "$test_env_bin/gh"
mkdir -p "$AGENT_HOME/state"
echo '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss"}}' > "$AGENT_HOME/state/5.json"
echo '{"state":"on-hold","hold":{"holder":"other"}}' > "$AGENT_HOME/state/6.json"
assert_rule_refusal() { # name expected-rc command... — every refusal has an explanation on stderr
  local name="$1" expected="$2" rc=0; shift 2
  "$@" > "$test_env_root/$name.out" 2> "$test_env_root/$name.err" || rc=$?
  [ "$rc" = "$expected" ] && [ -s "$test_env_root/$name.err" ] || { echo "FAIL: $name refusal rc=$rc stderr=$(cat "$test_env_root/$name.err")" >&2; exit 1; }
}
assert_rule_refusal foreign-hold 1 hold_rule 6 requeue 7
assert_rule_refusal non-owner-comment 1 hold_rule 5 requeue 7
assert_rule_refusal wrong-comment-issue 1 hold_rule pr-9 recut 7
assert_rule_refusal non-owner-waiver 1 hold_rule 5 requeue 7 "" 800
assert_rule_refusal invalid-rule-shape 64 hold_rule not-an-issue reroute 7
assert_rule_refusal missing-waiver 64 hold_rule 5 waiver 7
assert_rule_refusal reroute-waiver 64 hold_rule 5 reroute 7 "" 800
grep -Fq 'reroute keeps an existing waiver' "$test_env_root/reroute-waiver.err" || { echo "FAIL: reroute waiver refusal did not explain the retained waiver" >&2; exit 1; }
assert_rule_refusal ready-pr 64 hold_rule pr-9 ready 7
assert_rule_refusal missing-gh-comment 75 hold_rule 5 requeue 99
original_state_read="$(declare -f state_read)"
state_read() { return 1; }
assert_rule_refusal initial-state-read 75 hold_rule 5 requeue 7
eval "$original_state_read"
(
  fixture_engine="$test_env_root/hold-rule-engine"
  fixture_runtime="$test_env_root/hold-rule-autopi"
  fixture_bin="$test_env_root/hold-rule-bin"
  mkdir -p "$fixture_engine/mac-autopilot" "$fixture_runtime" "$fixture_bin" "$AGENT_HOME/state"
  cp "$SCRIPT_DIR/task-state.mjs" "$fixture_engine/task-state.mjs"
  cat > "$fixture_engine/mac-autopilot/scheduler.sh" <<'EOT'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == --rule-check && "${3:-}" == requeue ]]; then printf '%s\n' 'would-apply scheduler.sh --rule issue-7 --requeue'; exit 0; fi
[[ "${1:-}" == --rule && "${3:-}" == requeue ]] || exit 64
if [[ "${HOLD_RULE_FAKE_FAIL:-0}" == 1 ]]; then exit 1; fi
jq '.state = "ready-for-agent" | .hold = null' "$AGENT_HOME/state/7.json" > "$AGENT_HOME/state/7.json.tmp"
mv "$AGENT_HOME/state/7.json.tmp" "$AGENT_HOME/state/7.json"
jq --arg id "$2" '(.units[] | select(.id == $id) | .stage) = "rereview-pending" | (.units[] | select(.id == $id) | .history) += [{"stage":"supervisor-requeue"}]' "$MAC_AUTOPILOT_RUNTIME_DIR/units.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json.tmp"
mv "$MAC_AUTOPILOT_RUNTIME_DIR/units.json.tmp" "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
EOT
  cat > "$fixture_bin/gh" <<'EOT'
#!/usr/bin/env bash
[[ "$1:${2:-}" == api:repos/test/repo/issues/comments/9 ]] || exit 64
body='{"issue_url":"https://api.github.com/repos/test/repo/issues/7","author_association":"OWNER","html_url":"https://github.com/test/repo/issues/7#issuecomment-9","body":"requeue"}'
if [[ " $* " == *" --include "* ]]; then printf 'HTTP/1.1 200 OK\n\n%s\n' "$body"; else printf '%s\n' "$body"; fi
EOT
  chmod +x "$fixture_engine/mac-autopilot/scheduler.sh" "$fixture_bin/gh"
  PATH="$fixture_bin:$PATH"
  _AGENT_LIB_DIR="$fixture_engine"
  export MAC_AUTOPILOT_RUNTIME_DIR="$fixture_runtime" OPEN_ISSUE_BLOCKER_GRAPH_JSON='[]'
  printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss","kind":"conclusion","created_at":"before"},"recut_children":[]}' > "$AGENT_HOME/state/7.json"
  printf '%s\n' '{"units":[{"id":"issue-7","issue":7,"stage":"supervisor-review","pr":12,"lane":"pr","branch":"agent/issue-7","history":[{"stage":"review-request-changes"}]}]}' > "$fixture_runtime/units.json"
  rc=0
  hold_rule 7 requeue 9 > "$test_env_root/hold-rule-requeue.out" 2>&1 || rc=$?
  [ "$rc" = 0 ] && jq -e '.state == "ready-for-agent" and .hold == null' "$AGENT_HOME/state/7.json" >/dev/null && jq -e '.units[0].stage == "rereview-pending" and .units[0].history[-1].stage == "supervisor-requeue"' "$fixture_runtime/units.json" >/dev/null || {
    echo "FAIL: successful requeue did not return success with the unit requeued" >&2
    cat "$test_env_root/hold-rule-requeue.out" >&2
    exit 1
  }
  printf 'ok - hold --rule returns success when requeue already released the hold\n'
  printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss","kind":"conclusion","created_at":"before"},"recut_children":[]}' > "$AGENT_HOME/state/7.json"
  printf '%s\n' '{"units":[{"id":"issue-7","issue":7,"stage":"supervisor-review","pr":12,"lane":"pr","branch":"agent/issue-7","history":[{"stage":"review-request-changes"}]}]}' > "$fixture_runtime/units.json"
  export HOLD_RULE_FAKE_FAIL=1
  rc=0
  hold_rule 7 requeue 9 > "$test_env_root/hold-rule-failed-requeue.out" 2> "$test_env_root/hold-rule-failed-requeue.err" || rc=$?
  [ "$rc" -ne 0 ] && [ -s "$test_env_root/hold-rule-failed-requeue.err" ] && jq -e '.state == "on-hold" and .hold.holder == "scheduler-stop-loss"' "$AGENT_HOME/state/7.json" >/dev/null && jq -e '.units[0].stage == "supervisor-review"' "$fixture_runtime/units.json" >/dev/null || {
    echo "FAIL: failed requeue did not remain non-zero with the unit unchanged" >&2
    exit 1
  }
  printf 'ok - hold --rule remains non-zero when scheduler requeue fails\n'
  # An allowlisted (holder, kind) pair is released by an owner ruling and recorded; every other holder stays refused.
  cat > "$fixture_bin/gh" <<'EOT'
#!/usr/bin/env bash
case "${2:-}" in
  repos/test/repo/issues/comments/9) a=OWNER ;;
  repos/test/repo/issues/comments/10) a=NONE ;;
  *) exit 64 ;;
esac
body="{\"issue_url\":\"https://api.github.com/repos/test/repo/issues/7\",\"author_association\":\"$a\",\"html_url\":\"https://github.com/test/repo/issues/7#issuecomment-9\",\"body\":\"requeue\"}"
if [[ " $* " == *" --include "* ]]; then printf 'HTTP/1.1 200 OK\n\n%s\n' "$body"; else printf '%s\n' "$body"; fi
EOT
  unset HOLD_RULE_FAKE_FAIL
  release_calls="$test_env_root/hold-rule-release.calls"
  state_requeue() { printf '%s\n' "$1 $2" >> "$release_calls"; jq "$4 | .state = \"ready-for-agent\" | .hold = null" "$AGENT_HOME/state/$1.json" > "$AGENT_HOME/state/$1.json.tmp"; mv "$AGENT_HOME/state/$1.json.tmp" "$AGENT_HOME/state/$1.json"; }
  allow_case() { # holder kind comment expect(released|refused|foreign)
    : > "$release_calls"
    jq -cn --arg h "$1" --arg k "$2" '{state:"on-hold",hold:{holder:$h,kind:$k,release_condition:"why held",created_at:"before"},recut_children:[]}' > "$AGENT_HOME/state/7.json"
    printf '%s\n' '{"units":[{"id":"issue-7","issue":7,"stage":"supervisor-review","pr":12,"lane":"pr","branch":"agent/issue-7","history":[{"stage":"review-request-changes"}]}]}' > "$fixture_runtime/units.json"
    rc=0; hold_rule 7 requeue "$3" > "$test_env_root/hold-rule-allow.out" 2>&1 || rc=$?
    case "$4" in
      released)
        [ "$rc" = 0 ] && [ "$(cat "$release_calls")" = "7 release-hold" ] \
          && jq -e --arg h "$1" --arg k "$2" '.state == "ready-for-agent" and .hold == null and .hold_release_rulings[0].holder == $h and .hold_release_rulings[0].kind == $k and .hold_release_rulings[0].reason == "why held" and .hold_release_rulings[0].comment_id == 9' "$AGENT_HOME/state/7.json" >/dev/null \
          && jq -e '.units[0].stage == "rereview-pending" and .units[0].history[-1].stage == "supervisor-requeue"' "$fixture_runtime/units.json" >/dev/null || { echo "FAIL: $1/$2 hold not released, recorded and ruled" >&2; cat "$test_env_root/hold-rule-allow.out" >&2; exit 1; } ;;
      *)
        [ "$rc" -ne 0 ] && [ ! -s "$release_calls" ] && jq -e --arg h "$1" '.state == "on-hold" and .hold.holder == $h and (has("hold_release_rulings") | not)' "$AGENT_HOME/state/7.json" >/dev/null \
          && jq -e '.units[0].stage == "supervisor-review"' "$fixture_runtime/units.json" >/dev/null || { echo "FAIL: $1/$2 with comment $3 was not refused untouched" >&2; cat "$test_env_root/hold-rule-allow.out" >&2; exit 1; }
        [ "$4" != foreign ] || grep -Fq 'is held by someone other than scheduler-stop-loss' "$test_env_root/hold-rule-allow.out" || { echo "FAIL: $1/$2 refusal message changed" >&2; exit 1; } ;;
    esac
  }
  for pair in supervisor:production-access supervisor:guarded-recut-repeat supervisor:manual head:manual; do allow_case "${pair%%:*}" "${pair#*:}" 9 released; done
  for pair in supervisor:production-access head:manual; do allow_case "${pair%%:*}" "${pair#*:}" 10 refused; done
  for pair in founder:manual unknown:production-access supervisor:external-deliverable head:production-access fixture-aa:manual supervisor-inbox:supervisor-inbox; do allow_case "${pair%%:*}" "${pair#*:}" 9 foreign; done
  # scheduler-stop-loss: today's path, the fixture scheduler releases the hold and no ruling record or state_requeue is written.
  : > "$release_calls"
  printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss","kind":"conclusion","created_at":"before"},"recut_children":[]}' > "$AGENT_HOME/state/7.json"
  printf '%s\n' '{"units":[{"id":"issue-7","issue":7,"stage":"supervisor-review","pr":12,"lane":"pr","branch":"agent/issue-7","history":[{"stage":"review-request-changes"}]}]}' > "$fixture_runtime/units.json"
  hold_rule 7 requeue 9 >/dev/null 2>&1 && [ ! -s "$release_calls" ] && jq -e '.hold == null and (has("hold_release_rulings") | not)' "$AGENT_HOME/state/7.json" >/dev/null || { echo "FAIL: stop-loss release changed" >&2; exit 1; }
  printf 'ok - hold --rule releases allowlisted supervisor/head holds on an owner comment and refuses every other holder\n'
)
printf 'ok - hold --rule refuses foreign holds and non-owner comments\n'
# --reblock returns a unit to dependency wait, naming the blocker when the unit has none.
(
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup/autopi"
  mkdir -p "$test_env_root/repo" "$test_env_root/sup/autopi/alerts"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$test_env_root/sup/autopi/config.json"
  echo '{"units":[{"id":"issue-8","issue":8,"stage":"supervisor-review","blocked_on":3},{"id":"issue-9","issue":9,"stage":"repair-pending"}]}' > "$test_env_root/sup/autopi/units.json"
  echo '{"workers":[]}' > "$test_env_root/sup/autopi/workers.json"
  source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
  rule_entry issue-8 reblock u "" "" "" "" apply false
  rule_entry issue-9 reblock u "" 4 "" "" apply false
  [ "$(jq -r '[.units[]|.stage+(.blocked_on|tostring)]|join(",")' "$UNITS")" = "blocked-external3,blocked-external4" ] || { echo "FAIL: reblock" >&2; exit 1; }
)
printf 'ok - rule_entry reblock returns units to dependency wait\n'
# --reroute releases blocked_on; requeue moves supervisor-review back to work and rejects other active stages.
(
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup/autopi"
  mkdir -p "$test_env_root/repo" "$test_env_root/sup/autopi/alerts"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$test_env_root/sup/autopi/config.json"
  echo '{"units":[{"id":"issue-10","stage":"supervisor-review","blocked_on":3,"dep_dead_proved":3,"task":"t","branch":"b","history":[{"stage":"dep-dead-proved"}]},{"id":"issue-11","stage":"supervisor-review","lane":"direct-main","branch":"agent/issue-11","history":[{"stage":"repair-delivered"}]},{"id":"issue-12","stage":"implement-pending","task":"t","branch":"b","history":[]}]}' > "$test_env_root/sup/autopi/units.json"
  echo '{"workers":[]}' > "$test_env_root/sup/autopi/workers.json"
  source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
  rule_entry issue-10 reroute u "dependency dead" "" "" "" apply false
  [ "$(jq -r '.units[]|select(.id=="issue-10")|.stage+"|"+(has("blocked_on")|tostring)+"|"+.history[-1].stage' "$UNITS")" = "implement-pending|false|supervisor-reroute" ] || { echo "FAIL: reroute" >&2; exit 1; }
  dep_dead_ruled "$(jq -c '.units[]|select(.id=="issue-10")' "$UNITS")" 3 || { echo "FAIL: a hold.sh --rule reroute did not count as a supervisor ruling for dep_dead_ruled" >&2; exit 1; }
  rule_entry issue-11 requeue u "" "" "" "" apply false
  [ "$(jq -r '.units[]|select(.id=="issue-11")|.stage+"|"+.history[-1].stage' "$UNITS")" = "repair-pending|supervisor-requeue" ] || { echo "FAIL: requeue did not move delivered supervisor-review work to repair" >&2; exit 1; }
  [ "$(jq -r '.units[]|select(.id=="issue-11")|.history[-1].decision.owner' "$UNITS")" = supervisor ] || { echo "FAIL: requeue history has no supervisor decision" >&2; exit 1; }
  rc=0; rule_entry issue-12 requeue u "" "" "" "" apply false > "$test_env_root/requeue.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -q -- '--reroute' "$test_env_root/requeue.out" || { echo "FAIL: non-supervisor requeue did not name --reroute" >&2; exit 1; }
  [ "$(jq -r '.units[]|select(.id=="issue-12")|.stage+"|"+(.history|length|tostring)' "$UNITS")" = "implement-pending|0" ] || { echo "FAIL: refused requeue changed the unit" >&2; exit 1; }
)
printf 'ok - rule_entry reroute releases a blocker; requeue moves supervisor-review and rejects other active stages\n'
# A closed unit whose open issue sits on a scheduler-stop-loss hold: the ruling requeues it and releases the hold. Every other
# closed unit refuses, and the hint names --recut (the kind that takes a closed unit), never --reroute.
(
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup/autopi"
  mkdir -p "$test_env_root/repo" "$test_env_root/sup/autopi/alerts"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$test_env_root/sup/autopi/config.json"
  echo '{"workers":[]}' > "$test_env_root/sup/autopi/workers.json"
  echo '{"units":[{"id":"issue-20","issue":20,"stage":"closed","task":"t","branch":"b","history":[]},{"id":"issue-21","issue":21,"stage":"closed","task":"t","branch":"b","history":[]},{"id":"issue-22","issue":22,"stage":"closed","task":"t","branch":"b","history":[]},{"id":"issue-23","issue":23,"stage":"closed","task":"t","branch":"b","history":[]},{"id":"issue-24","issue":24,"stage":"closed","task":"t","branch":"b","history":[]},{"id":"issue-25","issue":25,"stage":"closed","task":"t","branch":"b","history":[]}]}' > "$test_env_root/sup/autopi/units.json"
  source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
  scheduler_issue_state() { cat "$AGENT_HOME/state/$1.json"; }
  gh() { # the state check is REST only (the GraphQL issue view read is what the rate limit emptied); FAIL makes it unreadable
    if [[ "$1" == api && "$2" == repos/test/repo/issues/* && $# == 2 ]]; then # the requeue refresh (issue_rest_view); scheduler_issue_transition is stubbed and ignores it
      [[ "${FAKE_REFRESH_READ:-}" != FAIL ]] || return 1
      jq -cn --argjson n "${2##*/}" '{number:$n,title:"t",body:"",state:"open",labels:[]}'; return
    fi
    [[ "$1" == api && "$2" == repos/test/repo/issues/* && "$4" == .state && "$FAKE_ISSUE_STATE" != FAIL ]] || return 1
    printf '%s\n' "$FAKE_ISSUE_STATE"; }
  scheduler_issue_transition() { jq '.state = "ready-for-agent" | .hold = null' "$AGENT_HOME/state/$1.json" > "$AGENT_HOME/state/$1.json.tmp" && mv "$AGENT_HOME/state/$1.json.tmp" "$AGENT_HOME/state/$1.json"; }
  stop_loss_state() { printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss"}}' > "$AGENT_HOME/state/$1.json"; }
  stop_loss_state 20; stop_loss_state 21; stop_loss_state 23; stop_loss_state 25
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/22.json"
  printf '%s\n' '{"state":"on-hold","hold":{"holder":"other"}}' > "$AGENT_HOME/state/24.json"
  FAKE_ISSUE_STATE=open; rule_entry issue-20 requeue u "" "" "" "" apply false
  [ "$(jq -r '.units[]|select(.id=="issue-20")|.stage' "$UNITS")" = implement-pending ] && jq -e '.state == "ready-for-agent" and .hold == null' "$AGENT_HOME/state/20.json" >/dev/null || { echo "FAIL: closed stop-loss unit did not requeue with its hold released" >&2; exit 1; }
  FAKE_ISSUE_STATE=closed; rc=0; rule_entry issue-21 requeue u "" "" "" "" apply false > "$test_env_root/closed-21.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -q -- '--recut' "$test_env_root/closed-21.out" && ! grep -q -- '--reroute' "$test_env_root/closed-21.out" || { echo "FAIL: closed issue requeue hint" >&2; cat "$test_env_root/closed-21.out" >&2; exit 1; }
  [ "$(jq -r '.units[]|select(.id=="issue-21")|.stage' "$UNITS")" = closed ] || { echo "FAIL: refused closed issue requeue changed the unit" >&2; exit 1; }
  FAKE_ISSUE_STATE=open; rc=0; rule_entry issue-22 requeue u "" "" "" "" apply false > "$test_env_root/closed-22.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -q -- '--recut' "$test_env_root/closed-22.out" && ! grep -q -- '--reroute' "$test_env_root/closed-22.out" || { echo "FAIL: closed unit without a hold requeue hint" >&2; cat "$test_env_root/closed-22.out" >&2; exit 1; }
  rc=0; rule_entry issue-24 requeue u "" "" "" "" apply false > "$test_env_root/closed-24.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -q -- '--recut' "$test_env_root/closed-24.out" || { echo "FAIL: closed unit with a non-stop-loss hold was not refused" >&2; exit 1; }
  # An unreadable GitHub state (the read fails) refuses both ways without recut or requeue advice, and never releases the hold.
  for act in requeue reroute; do
    FAKE_ISSUE_STATE=FAIL; rc=0; rule_entry issue-25 "$act" u "dead" "" "" "" apply false > "$test_env_root/closed-25-$act.out" 2>&1 || rc=$?
    [ "$rc" = 75 ] && grep -q -- 'could not be read' "$test_env_root/closed-25-$act.out" && ! grep -q -- '--recut' "$test_env_root/closed-25-$act.out" && ! grep -q -- '--requeue' "$test_env_root/closed-25-$act.out" || { echo "FAIL: unreadable closed state ($act) gave the wrong refusal" >&2; cat "$test_env_root/closed-25-$act.out" >&2; exit 1; }
    [ "$(jq -r '.units[]|select(.id=="issue-25")|.stage' "$UNITS")" = closed ] && jq -e '.state == "on-hold" and .hold.holder == "scheduler-stop-loss"' "$AGENT_HOME/state/25.json" >/dev/null || { echo "FAIL: unreadable closed state ($act) changed the unit or released its hold" >&2; exit 1; }
  done
  # The state read works but the refresh read behind the requeue fails: refuse, keep the hold and the unit.
  jq '.units += [{"id":"issue-26","issue":26,"stage":"closed","task":"t","branch":"b","history":[]}]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"; stop_loss_state 26
  FAKE_ISSUE_STATE=open FAKE_REFRESH_READ=FAIL; rc=0; rule_entry issue-26 requeue u "" "" "" "" apply false > "$test_env_root/refresh-26.out" 2>&1 || rc=$?
  FAKE_REFRESH_READ=
  [ "$rc" != 0 ] && [ "$(jq -r '.units[]|select(.id=="issue-26")|.stage' "$UNITS")" = closed ] && jq -e '.state == "on-hold" and .hold.holder == "scheduler-stop-loss"' "$AGENT_HOME/state/26.json" >/dev/null || { echo "FAIL: a failed refresh read changed the unit, released the hold or reported success" >&2; cat "$test_env_root/refresh-26.out" >&2; exit 1; }
  FAKE_ISSUE_STATE=closed; rc=0; rule_entry issue-21 reroute u "dead" "" "" "" apply false > "$test_env_root/closed-reroute.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -q -- '--recut' "$test_env_root/closed-reroute.out" && ! grep -q -- '--reroute' "$test_env_root/closed-reroute.out" || { echo "FAIL: reroute hint on a closed unit names --reroute" >&2; cat "$test_env_root/closed-reroute.out" >&2; exit 1; }
  FAKE_ISSUE_STATE=open; rc=0; rule_entry issue-23 reroute u "dead" "" "" "" apply false > "$test_env_root/closed-reroute-hold.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -q -- '--requeue' "$test_env_root/closed-reroute-hold.out" && ! grep -q -- '--reroute' "$test_env_root/closed-reroute-hold.out" || { echo "FAIL: reroute on a closed stop-loss unit must name --requeue" >&2; cat "$test_env_root/closed-reroute-hold.out" >&2; exit 1; }
)
printf 'ok - rule_entry requeues a closed unit whose issue is on a stop-loss hold; other closed units refuse with a working hint\n'
# The unit is archived after rule_entry restores it and before the write (the GitHub refresh stands in for the gap): the write matches no row, so the ruling fails.
(
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup/autopi"
  mkdir -p "$test_env_root/repo" "$test_env_root/sup/autopi/alerts"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$test_env_root/sup/autopi/config.json"
  echo '{"workers":[]}' > "$test_env_root/sup/autopi/workers.json"
  echo '{"units":[{"id":"issue-50","issue":50,"stage":"supervisor-review","task":"t","branch":"b","history":[]}]}' > "$test_env_root/sup/autopi/units.json"
  source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
  scheduler_issue_state() { printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss"}}'; }
  scheduler_issue_transition() { return 0; }
  gh() {
    if [[ "$1" == api && "$2" == repos/test/repo/issues/* && $# == 2 ]]; then
      jq -c '.units = []' "$UNITS" > "$UNITS.archived" && mv "$UNITS.archived" "$UNITS"
      jq -cn --argjson n "${2##*/}" '{number:$n,title:"t",body:"",state:"open",labels:[]}'; return
    fi
    return 1
  }
  rc=0; rule_entry issue-50 requeue u "" "" "" "" apply false > "$test_env_root/archived-50.out" 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "FAIL: a ruling whose unit was archived before its write reported success" >&2; cat "$test_env_root/archived-50.out" >&2; exit 1; }
  grep -Fq 'ledger-write-missed unit=issue-50' "$LOG" || { echo "FAIL: missed write was not logged" >&2; exit 1; }
)
printf 'ok - rule_entry returns non-zero when the unit is archived before the requeue write\n'
# A unit closed by a recut (cap-triage-recut, or a recut that refused to cut) whose issue stays open and ready-for-agent with no hold
# has no other way forward (#3405, #1135, #6206): the same requeue reopens it. Any other closed unit keeps the --recut refusal.
(
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/repo2" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup2" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup2/autopi"
  mkdir -p "$test_env_root/repo2" "$test_env_root/sup2/autopi/alerts"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$test_env_root/sup2/autopi/config.json"
  echo '{"workers":[]}' > "$test_env_root/sup2/autopi/workers.json"
  cu() { printf '{"id":"issue-%s","issue":%s,"stage":"closed","task":"t","branch":"b","history":[%s]}' "$1" "$1" "$2"; }
  hs() { local out="" s; for s; do out+="${out:+,}{\"stage\":\"$s\",\"at\":\"2026-11-13T00:00:00Z\"}"; done; printf '%s' "$out"; }
  printf '{"units":[%s,%s,%s,%s,%s,%s,%s,%s]}\n' \
    "$(cu 30 "$(hs supervisor-escalated supervisor-cap-triage-recut supervisor-cap-default)")" \
    "$(cu 31 "$(hs supervisor-cap-triage-recut merged)")" \
    "$(cu 32 "$(hs supervisor-cap-triage-recut)")" \
    "$(cu 33 "$(hs supervisor-cap-triage-recut)")" \
    "$(cu 34 "$(hs supervisor-cap-triage-recut)")" \
    "$(cu 35 "$(hs supervisor-recut hold-handoff)")" \
    "$(cu 36 "$(hs write-end)")" \
    "$(cu 37 "$(hs supervisor-cap-triage-recut)")" > "$test_env_root/sup2/autopi/units.json" # live-only
  source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
  scheduler_issue_state() { cat "$AGENT_HOME/state/$1.json"; }
  gh() { [[ "$1" == issue ]] && { printf '{}\n'; return; }
    [[ "$1" == api && "$2" == repos/test/repo/issues/* && "$4" == .state && "$FAKE_ISSUE_STATE" != FAIL ]] || return 1
    printf '%s\n' "$FAKE_ISSUE_STATE"; }
  scheduler_issue_transition() { echo "FAIL: a ready issue must not be transitioned" >&2; return 1; }
  for n in 30 31 32 34 36; do printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/$n.json"; done
  printf '%s\n' '{"state":"on-hold","hold":{"holder":"other"}}' > "$AGENT_HOME/state/33.json"
  printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"2026-11-13T00:00:01Z"}' > "$AGENT_HOME/state/35.json"
  printf '%s\n' '{"state":"ready-for-agent","recut_children":[1]}' > "$AGENT_HOME/state/37.json"
  stage() { jq -r --arg id "$1" '.units[]|select(.id==$id)|.stage' "$UNITS"; } # live-only
  refused() { # unit issue-state text: rc 1, the message has text, the unit stays closed
    FAKE_ISSUE_STATE="$2"; rc=0; rule_entry "$1" requeue u "" "" "" "" apply false > "$test_env_root/recut-$1.out" 2>&1 || rc=$?
    [[ "$rc" == 1 || ( "$2" == FAIL && "$rc" == 75 ) ]] && [ "$(stage "$1")" = closed ] && grep -q -- "$3" "$test_env_root/recut-$1.out" || { echo "FAIL: $1 (issue $2) was not refused with '$3'" >&2; cat "$test_env_root/recut-$1.out" >&2; exit 1; }
  }
  # the #3405 shape: closed by cap-triage-recut, issue open, no hold -> requeued
  FAKE_ISSUE_STATE=open; rule_entry issue-30 requeue u "" "" "" "" apply false
  [ "$(stage issue-30)" = implement-pending ] && [ "$(jq -r '.units[]|select(.id=="issue-30")|.history[-1].stage' "$UNITS")" = supervisor-requeue ] || { echo "FAIL: recut-closed unit did not requeue" >&2; exit 1; } # live-only
  # a refused recut (marker, no children) followed only by a handoff is the same shape (#1135, #6206)
  FAKE_ISSUE_STATE=open; rule_entry issue-35 requeue u "" "" "" "" apply false
  [ "$(stage issue-35)" = implement-pending ] || { echo "FAIL: refused-recut unit did not requeue" >&2; exit 1; }
  refused issue-31 open -- '--recut'        # delivered: merged in its history
  refused issue-32 closed -- '--recut'      # issue closed
  refused issue-33 open -- '--recut'        # issue on a hold
  refused issue-36 open -- '--recut'        # closed with no recut, obsolete or PR-close event
  refused issue-37 open -- '--recut'        # the recut produced children
  refused issue-34 FAIL 'could not be read' # unreadable GitHub state: retry the ruling
  # the arbitration cap closed it (supervisor-close) and a ruling released the hold, but the reopen was lost (#6530): the same requeue reopens it
  jq --argjson add "[$(cu 38 "$(hs supervisor-cap-default supervisor-close)"),$(cu 39 "$(hs supervisor-close)")]" '.units += $add' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS" # live-only
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/38.json"
  printf '%s\n' '{"state":"on-hold","hold":{"holder":"other"}}' > "$AGENT_HOME/state/39.json"
  FAKE_ISSUE_STATE=open; rule_entry issue-38 requeue u "" "" "" "" apply false
  [ "$(stage issue-38)" = implement-pending ] && [ "$(jq -r '.units[]|select(.id=="issue-38")|.history[-1].stage' "$UNITS")" = supervisor-requeue ] || { echo "FAIL: cap-closed unit with a released hold did not requeue" >&2; exit 1; } # live-only
  refused issue-39 open -- '--recut'        # cap-closed, but its issue is on another hold
  jq --argjson add "[$(cu 40 "$(hs hold-handoff obsolete hold-handoff obsolete)"),$(cu 41 "$(hs supervisor-requeue write-start delivered pr-closed)")]" '.units += $add' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
  for n in 40 41; do printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/$n.json"
    FAKE_ISSUE_STATE=open; rule_entry "issue-$n" requeue u "" "" "" "" apply false
    [ "$(stage "issue-$n")" = implement-pending ] || { echo "FAIL: issue-$n (obsolete or pr-closed, issue ready) did not requeue" >&2; exit 1; }
  done
  # the reroute refusal names the route that works
  FAKE_ISSUE_STATE=open; rc=0; rule_entry issue-32 reroute u "dead" "" "" "" apply false > "$test_env_root/recut-reroute.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -q -- '--requeue' "$test_env_root/recut-reroute.out" && ! grep -q -- '--reroute' "$test_env_root/recut-reroute.out" || { echo "FAIL: reroute hint on a recut-closed unit" >&2; cat "$test_env_root/recut-reroute.out" >&2; exit 1; }
)
printf 'ok - rule_entry requeues a recut-closed unit whose issue is open, ready and unheld; delivered, held, closed-issue, on-purpose, children and unreadable cases refuse\n'
# hold.sh --rule --requeue --size-waiver N: the comment author and first line become by/reason, one size-waiver event rides the
# requeue (before supervisor-requeue), and the unit's size limit is raised; out-of-range N, non-owner comments and other kinds refuse.
(
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/repo3" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup3" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup3/autopi"
  mkdir -p "$test_env_root/repo3" "$test_env_root/sup3/autopi/alerts"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$test_env_root/sup3/autopi/config.json"
  echo '{"workers":[]}' > "$test_env_root/sup3/autopi/workers.json"
  w() { printf '{"id":"issue-%s","issue":%s,"stage":"%s","task":"t","branch":"b","history":[{"stage":"supervisor-cap-triage-recut","at":"2026-11-13T00:00:00Z"}]}' "$1" "$1" "$2"; }
  printf '{"units":[%s,%s,%s,%s]}\n' "$(w 40 closed)" "$(w 41 closed)" "$(w 42 closed)" "$(w 43 parked)" > "$test_env_root/sup3/autopi/units.json" # live-only
  source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
  scheduler_issue_state() { cat "$AGENT_HOME/state/$1.json"; }
  gh() { [[ "$1" == issue ]] && { printf '{}\n'; return; }; [[ "$1" == api ]] && [[ "$4" == .state ]] && { echo open; return; }; return 1; }
  scheduler_issue_transition() { echo "FAIL: a ready issue must not be transitioned" >&2; return 1; }
  for n in 40 41 42 43; do printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"2026-11-13T02:46:11Z"}' > "$AGENT_HOME/state/$n.json"; done
  unit() { jq -c --arg id "$1" '.units[]|select(.id==$id)' "$UNITS"; } # live-only
  # the #6273 shape: closed, recut refused with 0 children; whole ticket at 740 lines against the 640 estimate line
  rule_entry issue-40 requeue u $'  Take it whole, 740 lines.  \nsecond line is not kept' "" 800 head-owner apply false
  [ "$(unit issue-40 | jq -r '.stage')" = implement-pending ] \
    && unit issue-40 | jq -e '.size_waiver == {max_lines: 800, by: "head-owner", at: .size_waiver.at, reason: "Take it whole, 740 lines."} and (.size_waiver.at | length > 0)' >/dev/null \
    && [ "$(unit issue-40 | jq -r '[.history[].stage] | map(select(. == "size-waiver")) | length')" = 1 ] \
    && [ "$(unit issue-40 | jq -r '.history[-2].stage + "|" + .history[-1].stage')" = size-waiver\|supervisor-requeue ] || { echo "FAIL: waiver on a closed recut-refused unit did not reopen it with the waiver set" >&2; unit issue-40 >&2; exit 1; }
  # size admission: 740 estimated lines against the 640 line is cut without the waiver and passes with it
  TICK_DISPATCH_LOCAL_REFILL=false; rejects=0
  size_admission_reject() { rejects=$((rejects + 1)); return 1; }
  size_admission_write_start issue-40 "" "$(unit issue-40 | jq -c '.estimated_changed_lines = 740')" || :
  [ "$rejects" = 0 ] || { echo "FAIL: size admission cut a waived 740-line ticket" >&2; exit 1; }
  size_admission_write_start issue-40 "" "$(unit issue-40 | jq -c '.estimated_changed_lines = 740 | del(.size_waiver)')" || :
  [ "$rejects" = 1 ] || { echo "FAIL: an unwaived 740-line ticket was not cut at the 640 line" >&2; exit 1; }
  size_admission_write_start issue-40 "" "$(unit issue-40 | jq -c '.estimated_changed_lines = 801')" || :
  [ "$rejects" = 2 ] || { echo "FAIL: a waived 801-line ticket was not cut at the 800 waiver" >&2; exit 1; }
  # out of range: refused, nothing written, the unit stays closed
  for bad in 640 641x 0 -5 1281 abc; do
    rc=0; rule_entry issue-41 requeue u "waiver" "" "$bad" owner apply false > "$test_env_root/waiver-bad.out" 2>&1 || rc=$?
    [ "$rc" = 1 ] && grep -q 'must be an integer above 640 and at most 1280' "$test_env_root/waiver-bad.out" && [ "$(unit issue-41 | jq -r '.stage')" = closed ] && unit issue-41 | jq -e 'has("size_waiver") | not' >/dev/null || { echo "FAIL: size waiver '$bad' was not refused untouched" >&2; cat "$test_env_root/waiver-bad.out" >&2; exit 1; }
  done
  rule_entry issue-42 requeue u "top of the range" "" 1280 owner apply false && unit issue-42 | jq -e '.size_waiver.max_lines == 1280' >/dev/null || { echo "FAIL: 2x the estimate line was refused" >&2; exit 1; }
  # a waiver rides only a requeue
  rc=0; rule_entry issue-43 reroute u "x" "" 800 owner apply false >/dev/null 2>&1 || rc=$?
  [ "$rc" = 64 ] && [ "$(unit issue-43 | jq -r '.stage')" = parked ] || { echo "FAIL: waiver with --reroute was not refused" >&2; exit 1; }
  # a parked unit takes the same route
  rule_entry issue-43 requeue u "parked too" "" 900 owner apply false && unit issue-43 | jq -e '.size_waiver.max_lines == 900 and .stage != "parked"' >/dev/null || { echo "FAIL: waiver on a parked unit" >&2; exit 1; }
)
# hold_rule hands the waiver and the comment author to scheduler.sh after checking the range; a bad range releases nothing.
(
  fe="$test_env_root/hold-waiver-engine"; fb="$test_env_root/hold-waiver-bin"; mkdir -p "$fe/mac-autopilot" "$fb"
  cp "$SCRIPT_DIR/task-state.mjs" "$fe/task-state.mjs"
  cat > "$fe/mac-autopilot/scheduler.sh" <<'EOT'
#!/usr/bin/env bash
if [[ "$1" == --size-waiver-check ]]; then [[ "$2" -le 1280 ]] || { echo "rule: out of range" >&2; exit 1; }; exit 0; fi
if [[ "$1" == --rule-check ]]; then
  if [[ -n "${7:-}" && "${7:-}" -gt 1280 ]]; then printf '%s\n' 'would refuse: rule: out of range'; exit 1; fi
  printf '%s\n' 'would-apply scheduler.sh --rule issue-8 --requeue'; exit 0
fi
printf '%s|' "$@" > "$AGENT_HOME/waiver.args"
EOT
  cat > "$fb/gh" <<'EOT'
#!/usr/bin/env bash
[[ "$1:${2:-}" == api:repos/test/repo/issues/comments/9 ]] || exit 64
body='{"issue_url":"https://api.github.com/repos/test/repo/issues/8","author_association":"OWNER","user":{"login":"head-owner"},"html_url":"https://github.com/test/repo/issues/8#issuecomment-9","body":"whole ticket"}'
if [[ " $* " == *" --include "* ]]; then printf 'HTTP/1.1 200 OK\n\n%s\n' "$body"; else printf '%s\n' "$body"; fi
EOT
  chmod +x "$fe/mac-autopilot/scheduler.sh" "$fb/gh"; PATH="$fb:$PATH"; _AGENT_LIB_DIR="$fe"
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/8.json"
  hold_rule 8 requeue 9 "" 800
  [ "$(cat "$AGENT_HOME/waiver.args")" = '--rule|issue-8|requeue|https://github.com/test/repo/issues/8#issuecomment-9|whole ticket||800|head-owner|' ] || { echo "FAIL: hold_rule did not pass the waiver and author: $(cat "$AGENT_HOME/waiver.args")" >&2; exit 1; }
  rm -f "$AGENT_HOME/waiver.args"; rc=0; hold_rule 8 requeue 9 "" 1281 >"$test_env_root/bad-waiver.out" 2>"$test_env_root/bad-waiver.err" || rc=$?
  [ "$rc" = 1 ] && [ ! -e "$AGENT_HOME/waiver.args" ] && [ -s "$test_env_root/bad-waiver.err" ] || { echo "FAIL: hold_rule ran the ruling or stayed silent for a bad waiver" >&2; exit 1; }
  assert_rule_refusal reroute-waiver-hold-rule 64 hold_rule 8 reroute 9 "" 800
  grep -Fq 'reroute keeps an existing waiver' "$test_env_root/reroute-waiver-hold-rule.err" || { echo "FAIL: hold_rule reroute waiver refusal omitted the retained waiver" >&2; exit 1; }
  assert_rule_refusal reroute-waiver-cli 64 hold_cli_main --rule issue-8 --reroute --comment 9 --size-waiver 800
  grep -Fq 'reroute keeps an existing waiver' "$test_env_root/reroute-waiver-cli.err" || { echo "FAIL: hold.sh reroute waiver refusal omitted the retained waiver" >&2; exit 1; }
  assert_rule_refusal zero-waiver-cli 64 hold_cli_main --rule issue-8 --requeue --comment 9 --size-waiver 0
  rm -f "$AGENT_HOME/waiver.args"; hold_cli_main --rule issue-8 --requeue --comment 9 --size-waiver 800
  grep -q '|800|head-owner|$' "$AGENT_HOME/waiver.args" || { echo "FAIL: hold.sh --size-waiver did not reach hold_rule" >&2; exit 1; }
)
printf 'ok - hold --rule --requeue --size-waiver writes the unit waiver in one event, reopens a recut-closed unit, and refuses a bad range, a non-owner comment and other kinds\n'
# hold.sh --rule accepts --reroute: it gets past the usage check (64) and stops at the owner-comment check.
assert_rule_refusal reroute-owner-check 1 hold_cli_main --rule issue-5 --reroute --comment 7
printf 'ok - hold.sh --rule accepts --reroute\n'
# --rule usage tells supervisors which wording the unchanged-head report-only harvest recognizes.
rc=0; bash "$SCRIPT_DIR/hold.sh" --rule >"$test_env_root/hold-rule-usage.out" 2>&1 || rc=$?
[ "$rc" = 64 ] && [ "$(wc -l < "$test_env_root/hold-rule-usage.out")" = 1 ] && grep -Fq 'report only' "$test_env_root/hold-rule-usage.out" || { echo "FAIL: hold.sh --rule usage omits one-line report-only requeue wording" >&2; exit 1; }
printf 'ok - hold.sh --rule usage names report-only requeue wording\n'
# A reroute drops the cleared blocker: the body reader does not re-derive it until a reblock names it again.
(
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup/autopi"
  mkdir -p "$test_env_root/repo" "$test_env_root/sup/autopi/alerts"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$test_env_root/sup/autopi/config.json"
  echo '{"units":[{"id":"issue-12","stage":"supervisor-review","blocked_on":5388,"task":"t","branch":"b","body_blocked_by":[5388],"history":[]}]}' > "$test_env_root/sup/autopi/units.json"
  echo '{"workers":[]}' > "$test_env_root/sup/autopi/workers.json"
  source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
  rule_entry issue-12 reroute u "dead blocker" "" "" "" apply false
  [ "$(jq -r '.units[0] | .stage+"|"+(has("blocked_on")|tostring)+"|"+(.dropped_deps|tostring)+"|"+.history[-1].result' "$UNITS")" = "implement-pending|false|[5388]|supervisor ruling u: dead blocker (dropped blocker #5388)" ] || { echo "FAIL: reroute did not record the dropped blocker" >&2; exit 1; }
  [ "$(jq -r '.units[0].released_deps[0] | "\(.issue)|\(.kind)|\(.reason)"' "$UNITS")" = "5388|ruling|#5388 ruled resolved by supervisor (supervisor ruling u: dead blocker)" ] || { echo "FAIL: reroute did not record the ruling in released_deps" >&2; exit 1; }
  park_if_body_blocked "$(jq -c '.units[0]' "$UNITS")" || :
  [ "$(jq -r '.units[0].stage' "$UNITS")" = implement-pending ] || { echo "FAIL: body reader re-blocked a rerouted unit" >&2; exit 1; }
  [ -z "$(unit_body_blockers "$(jq -c '.units[0]' "$UNITS")")" ] || { echo "FAIL: body reader still derives #5388" >&2; exit 1; }
  rule_entry issue-12 reblock u "" 5388 "" "" apply false
  [ "$(jq -r '.units[0] | .stage+"|"+(.blocked_on|tostring)+"|"+(.dropped_deps|tostring)' "$UNITS")" = "blocked-external|5388|[]" ] || { echo "FAIL: reblock did not re-block" >&2; exit 1; }
  [ "$(unit_body_blockers "$(jq -c '.units[0]' "$UNITS")")" = 5388 ] || { echo "FAIL: reblock did not restore the body blocker" >&2; exit 1; }
)
printf 'ok - reroute keeps a dropped body blocker off the unit until reblock names it\n'
bash "$SCRIPT_DIR/hold-rule-redo-from-main.test.sh"
# A worker report that blocks on a dropped dependency does not park the unit; one on any other dependency still parks.
(
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup/autopi"
  mkdir -p "$test_env_root/repo" "$test_env_root/sup/autopi/alerts"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$test_env_root/sup/autopi/config.json"
  echo '{"units":[{"id":"issue-13","stage":"implement-pending","task":"t","branch":"b","dropped_deps":[5388],"history":[]},{"id":"issue-14","stage":"supervisor-review","blocked_on":5388,"task":"t","branch":"b","history":[]},{"id":"issue-15","stage":"implement-pending","task":"t","branch":"b","dropped_deps":[5388],"history":[]}]}' > "$test_env_root/sup/autopi/units.json"
  echo '{"workers":[]}' > "$test_env_root/sup/autopi/workers.json"
  source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
  report="$test_env_root/report-13.txt"; printf 'BLOCKED-ON: #5388\n' > "$report"
  park_blocked issue-13 "$(blocked_on_of "$report")"
  [ "$(jq -r '.units[]|select(.id=="issue-13")|.stage+"|"+(.history[-1].stage)' "$UNITS")" = "implement-pending|dropped-dep-ignored" ] || { echo "FAIL: dropped dependency parked the unit" >&2; exit 1; }
  # The same ignore on the next tick changes nothing, so it writes no second event (issue-6164 got one every tick for 2 h).
  unit_dep_dropped issue-13 5388 && ! unit_dep_dropped issue-13 9999 || { echo "FAIL: unit_dep_dropped does not read dropped_deps" >&2; exit 1; }
  : > "$LOG"
  park_blocked issue-13 5388
  [ "$(jq -r '.units[]|select(.id=="issue-13")|.history|length' "$UNITS")" = 1 ] || { echo "FAIL: a repeated dropped dependency wrote a second history event" >&2; exit 1; }
  ! grep -q 'ignores dropped dependency' "$LOG" || { echo "FAIL: a repeated dropped dependency logged again" >&2; exit 1; }
  rule_entry issue-14 reroute u "dead blocker" "" "" "" apply false
  jq -e '.units[]|select(.id=="issue-14")|.task|contains("Supervisor ruling: dependency #5388 is resolved") and contains("do not report blocked on it")' "$UNITS" >/dev/null || { echo "FAIL: reroute task line missing" >&2; exit 1; }
  printf 'BLOCKED-ON: #9999\n' > "$report"
  park_blocked issue-15 "$(blocked_on_of "$report")"
  [ "$(jq -r '.units[]|select(.id=="issue-15")|.stage+"|"+(.blocked_on|tostring)' "$UNITS")" = "blocked-external|9999" ] || { echo "FAIL: undropped dependency did not park" >&2; exit 1; }
)
printf 'ok - a worker report on a dropped dependency does not park; the reroute task line says so; another dependency still parks\n'
# --supersede-handoff clears only the unit snapshot; the ruling and current PR head stay auditable.
(
  fixture_engine="$test_env_root/handoff-supersede-engine"
  fixture_repo="$test_env_root/handoff-supersede-repo"
  fixture_runtime="$test_env_root/handoff-supersede-autopi"
  fixture_sup="$test_env_root/handoff-supersede-supervisor"
  fixture_bin="$test_env_root/handoff-supersede-bin"
  remote_calls="$test_env_root/handoff-supersede-remote-calls.log"
  remote_refs="$test_env_root/handoff-supersede-remote-refs.txt"
  remote_head=1111111111111111111111111111111111111111
  rescue_sha=2222222222222222222222222222222222222222
  rescue_ref=refs/heads/rescued/agent-issue-7-fixture
  mkdir -p "$fixture_engine/mac-autopilot" "$fixture_repo" "$fixture_runtime/alerts" "$fixture_sup" "$fixture_bin" "$AGENT_HOME/state"
  cp "$SCRIPT_DIR/task-state.mjs" "$fixture_engine/task-state.mjs"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$fixture_runtime/config.json"
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/7.json"
  jq -cn --arg head "$remote_head" --arg sha "$rescue_sha" --arg ref "$rescue_ref" '{units:[{
    id:"issue-7",issue:7,pr:12,branch:"agent/issue-7",stage:"supervisor-review",reviewed_sha:$head,reviewed_pr_head:$head,history:[],
    handoff_worktree:"/preserved/owner",handoff_worktree_sha:$sha,handoff_worktree_dirty:true,handoff_worktree_applied:false,
    handoff_integration_sha:$sha,handoff_original_pr_head:"3333333333333333333333333333333333333333",handoff_delivery_verified_sha:null,
    handoff_start_ref:$ref,handoff_start_sha:$sha,handoff_start_applied:true
  }]}' > "$fixture_runtime/units.json"
  printf '%s %s\n' "$rescue_ref" "$rescue_sha" > "$remote_refs"
  cat > "$fixture_bin/git" <<'EOT'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "$REMOTE_CALLS"
case " $* " in
  *' push '*|*' update-ref -d '*|*' branch -D '*)
    : > "$REMOTE_REFS"
    exit 91
    ;;
esac
exec "$REAL_GIT" "$@"
EOT
  cat > "$fixture_bin/gh" <<'EOT'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "$REMOTE_CALLS"
case " $* " in
  *' push '*|*' delete '*|*' DELETE '*)
    : > "$REMOTE_REFS"
    exit 91
    ;;
esac
case "$*" in
  *'api repos/test/repo/issues/comments/9'*)
    body='{"issue_url":"https://api.github.com/repos/test/repo/issues/7","author_association":"OWNER","html_url":"https://github.com/test/repo/issues/7#issuecomment-9","body":"supersede the old snapshot"}'
    if [[ " $* " == *" --include "* ]]; then printf 'HTTP/1.1 200 OK\n\n%s\n' "$body"; else printf '%s\n' "$body"; fi
    ;;
  'pr view 12 --json headRefOid --jq .headRefOid') printf '%s\n' "$SUPERSEDE_HEAD" ;;
  *'repos/{owner}/{repo}/pulls/12'*) printf 'HTTP/1.1 200 OK\nETag: "fixture"\n\n{"head":{"sha":"%s"}}\n' "$SUPERSEDE_HEAD" ;;
  *) exit 64 ;;
esac
EOT
  cat > "$fixture_engine/mac-autopilot/scheduler.sh" <<'EOT'
#!/usr/bin/env bash
set -euo pipefail
source "$TEST_ENGINE/mac-autopilot/scheduler.sh"
if [[ "${1:-}" == --rule-check ]]; then rule_entry "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" "${8:-}" check "${9:-false}"; exit $?; fi
rule_entry "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" "${8:-}" apply false
unit_field "${2:-}" .stage > "$SUPERSEDE_STAGE_AFTER_RULE"
resume_handoff_integration "${2:-}" "$RESUME_WORKTREE"
: > "$RESUME_RESULT"
post_approved_status() { :; }
supervisor_apply_action "${2:-}" approve "$SUPERSEDE_REPORT"
EOT
  chmod +x "$fixture_bin/git" "$fixture_bin/gh" "$fixture_engine/mac-autopilot/scheduler.sh"
  export REMOTE_CALLS="$remote_calls" REMOTE_REFS="$remote_refs" REAL_GIT="$(command -v git)" SUPERSEDE_HEAD="$remote_head"
  export TEST_ENGINE="$SCRIPT_DIR" SUPERSEDE_STAGE_AFTER_RULE="$test_env_root/handoff-supersede-stage-after-rule"
  export RESUME_WORKTREE="$test_env_root/handoff-supersede-worktree" RESUME_RESULT="$test_env_root/handoff-supersede-resume-result"
  export SUPERSEDE_REPORT="$test_env_root/handoff-supersede-report.md"
  printf 'REASON: approve the reviewed current PR head\nREJECTED:\n- none\n' > "$SUPERSEDE_REPORT"
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$fixture_repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture_sup" MAC_AUTOPILOT_RUNTIME_DIR="$fixture_runtime" TICK_PRS='[]'
  export PATH="$fixture_bin:$PATH"
  _AGENT_LIB_DIR="$fixture_engine"
  rc=0
  hold_cli_main --rule issue-7 --supersede-handoff > "$test_env_root/handoff-supersede-usage.out" 2>&1 || rc=$?
  [ "$rc" = 64 ] && [ "$(wc -l < "$test_env_root/handoff-supersede-usage.out")" = 1 ] && grep -Fq -- '--comment <id>' "$test_env_root/handoff-supersede-usage.out" || { echo 'FAIL: supersede-handoff without --comment did not refuse with one-line usage' >&2; exit 1; }
  rc=0
  hold_cli_main --rule issue-7 --supersede-handoff --comment 9 > "$test_env_root/handoff-supersede.out" 2>&1 || rc=$?
  [ "$rc" = 0 ] || { echo 'FAIL: supersede-handoff ruling was rejected' >&2; cat "$test_env_root/handoff-supersede.out" >&2; exit 1; }
  jq -e '([.units[0] | keys[] | select(startswith("handoff_"))] | length) == 0 and .units[0].stage == "ready-to-merge"' "$fixture_runtime/units.json" >/dev/null || {
    echo 'FAIL: supersede-handoff retained a handoff field or approve still refused' >&2
    exit 1
  }
  [ "$(cat "$SUPERSEDE_STAGE_AFTER_RULE")" = supervisor-review ] || { echo 'FAIL: supersede-handoff changed the stage before a separate requeue or approve' >&2; exit 1; }
  [ -f "$RESUME_RESULT" ] || { echo 'FAIL: next dispatch could not resume after the snapshot was cleared' >&2; exit 1; }
  ! grep -E 'git .* (merge|push|update-ref -d|branch -D)( |$)|gh .* (push|delete|DELETE)( |$)' "$remote_calls" >/dev/null || {
    echo 'FAIL: supersede-handoff tried to merge, push, or delete a remote ref' >&2
    cat "$remote_calls" >&2
    exit 1
  }
  grep -Fxq -- "$rescue_ref $rescue_sha" "$remote_refs" || { echo 'FAIL: supersede-handoff changed the rescued remote ref' >&2; exit 1; }
  jq -e --arg head "$remote_head" --arg id 9 '
    ([.units[0].history[] | select(.stage == "handoff-superseded")] | last) as $event
    | $event.stage == "handoff-superseded"
      and ($event.result | contains($id) and contains($head))
      and $event.ruling_comment_id == $id
      and $event.pr_head == $head
      and $event.superseded_by == $head
  ' "$fixture_runtime/units.json" >/dev/null || { echo 'FAIL: supersede-handoff history omitted the ruling id or superseding PR head' >&2; exit 1; }
  jq -e '.units[0].history[-1].stage == "supervisor-approve"' "$fixture_runtime/units.json" >/dev/null || { echo 'FAIL: supervisor approve still refused after supersede-handoff' >&2; exit 1; }
)
printf 'ok - supersede-handoff clears the snapshot, records the ruling and current head, and leaves the rescued ref intact\n'
(
  fixture_engine="$test_env_root/ready-engine"
  fixture_runtime="$test_env_root/ready-autopi"
  ready_calls="$test_env_root/ready-calls.log"
  mkdir -p "$fixture_engine/mac-autopilot" "$fixture_runtime/alerts" "$test_env_root/ready-repo" "$test_env_root/ready-sup" "$AGENT_HOME/state"
  cp "$SCRIPT_DIR/task-state.mjs" "$fixture_engine/task-state.mjs"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$fixture_runtime/config.json"
  printf '%s\n' '{"workers":[]}' > "$fixture_runtime/workers.json"
  cat > "$fixture_engine/mac-autopilot/scheduler.sh" <<'EOT2'
#!/usr/bin/env bash
set -euo pipefail
source "$TEST_ENGINE/mac-autopilot/scheduler.sh"
if [[ "${1:-}" == --rule-check ]]; then rule_entry "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" "${8:-}" check "${9:-false}"; exit $?; fi
rule_entry "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" "${8:-}" apply false
EOT2
  chmod +x "$fixture_engine/mac-autopilot/scheduler.sh"
  export TEST_ENGINE="$SCRIPT_DIR" AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/ready-repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/ready-sup" MAC_AUTOPILOT_RUNTIME_DIR="$fixture_runtime"
  export READY_CALLS="$ready_calls"
  _AGENT_LIB_DIR="$fixture_engine"
  # Stubs for the GitHub writes and the tracker-children gate, which has its own tests.
  gh() {
    printf 'gh %s\n' "$*" >> "$READY_CALLS"
    case "$*" in
      'api repos/test/repo/issues/comments/9') printf '%s\n' '{"issue_url":"https://api.github.com/repos/test/repo/issues/42","author_association":"OWNER","html_url":"https://github.com/test/repo/issues/42#issuecomment-9","body":"ready for the agent"}' ;;
      'api repos/test/repo/issues/42') [ "$READY_ISSUE_STATE" != FAIL ] || return 1; jq -cn --arg s "$READY_ISSUE_STATE" '{number:42,state:($s|ascii_downcase),labels:[]}' ;;
      *) return 0 ;;
    esac
  }
  guarded_write() { printf 'guarded %s\n' "$*" >> "$READY_CALLS"; }
  ensure_state_labels() { :; }
  roadmap_ensure_issue_parent() { :; }
  tracker_parent_transition_is_blocked() { return 1; }
  reset() { # state-json issue-state
    printf '%s\n' "$1" > "$AGENT_HOME/state/42.json"
    jq -cn '{units:[{id:"issue-42",issue:42,stage:"closed",branch:"agent/issue-42",history:[{stage:"supervisor-budget-recut",at:"2026-11-10T00:00:00Z"},{stage:"size-recut-completed",at:"2026-11-11T00:00:00Z"}]}]}' > "$fixture_runtime/units.json"
    : > "$READY_CALLS"
    READY_ISSUE_STATE="$2"
  }
  reset '{"state":"tracker"}' OPEN
  rc=0; hold_cli_main --rule 42 --ready --comment 9 > "$test_env_root/ready.out" 2>&1 || rc=$?
  [ "$rc" = 0 ] || { echo "FAIL: --ready refused a tracker ruling" >&2; cat "$test_env_root/ready.out" >&2; exit 1; }
  jq -e '.state == "ready-for-agent" and .state_changed_from == "tracker" and (.state_changed_at // "") != ""' "$AGENT_HOME/state/42.json" >/dev/null || { echo "FAIL: --ready did not record the tracker from-state" >&2; exit 1; }
  jq -e '.units[0].history[-1].stage == "supervisor-ready" and .units[0].stage == "closed"' "$fixture_runtime/units.json" >/dev/null || { echo "FAIL: --ready did not record the ruling in unit history" >&2; exit 1; }
  grep -Fq -- 'ready-for-agent' "$READY_CALLS" || { echo "FAIL: --ready did not write the ready-for-agent label" >&2; exit 1; }
  printf 'ok - hold --rule --ready moves a tracker parent to ready-for-agent with its from-state recorded\n'
  for from in needs-advisor needs-triage needs-info; do
    reset "{\"state\":\"$from\"}" OPEN
    hold_rule 42 ready 9 >/dev/null 2>&1 || { echo "FAIL: --ready refused $from" >&2; exit 1; }
    jq -e --arg from "$from" '.state == "ready-for-agent" and .state_changed_from == $from' "$AGENT_HOME/state/42.json" >/dev/null || { echo "FAIL: --ready did not record $from" >&2; exit 1; }
    if [ "$from" = needs-info ]; then
      jq -e '.units[0].history[-1].result | contains("issuecomment-9")' "$fixture_runtime/units.json" >/dev/null || { echo 'FAIL: --ready did not record the needs-info ruling comment id' >&2; exit 1; }
      printf 'ok - hold --rule --ready exits needs-info with the ruling comment id recorded\n'
    fi
  done
  for case in '{"state":"ready-for-agent"}|OPEN' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss"}}|OPEN' '{"state":"tracker"}|CLOSED' '{"state":"tracker"}|FAIL'; do
    reset "${case%|*}" "${case##*|}"
    state_before="$(cat "$AGENT_HOME/state/42.json")"; units_before="$(cat "$fixture_runtime/units.json")"
    rc=0; hold_rule 42 ready 9 >/dev/null 2> "$test_env_root/ready-refused.err" || rc=$?
    [ "$rc" != 0 ] && [ -s "$test_env_root/ready-refused.err" ] && [ "$(cat "$AGENT_HOME/state/42.json")" = "$state_before" ] && [ "$(cat "$fixture_runtime/units.json")" = "$units_before" ] \
      || { echo "FAIL: --ready accepted or wrote for ${case%|*} issue ${case##*|}" >&2; exit 1; }
  done
  printf 'ok - hold --rule --ready refuses ready-for-agent, on-hold, other states, closed and unreadable issues without writing\n'
)
rc=0; bash "$SCRIPT_DIR/hold.sh" --rule >"$test_env_root/hold-rule-ready-usage.out" 2>&1 || rc=$?
[ "$rc" = 64 ] && [ "$(wc -l < "$test_env_root/hold-rule-ready-usage.out")" = 1 ] && grep -Fq -- '--ready' "$test_env_root/hold-rule-ready-usage.out" || { echo "FAIL: hold.sh --rule usage omits one-line --ready wording" >&2; exit 1; }
printf 'ok - hold.sh --rule usage names --ready\n'
# A post-ruling state read can fail after the scheduler records the verdict; the failure must be explained from either cwd.
(
  fixture_engine="$test_env_root/hold-rule-post-read-engine"
  mkdir -p "$fixture_engine/mac-autopilot"
  cp "$SCRIPT_DIR/task-state.mjs" "$fixture_engine/task-state.mjs"
  cat > "$fixture_engine/mac-autopilot/scheduler.sh" <<'EOT'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$HOLD_RULE_REPRO_RECORD"
EOT
  chmod +x "$fixture_engine/mac-autopilot/scheduler.sh"
  export HOLD_RULE_REPRO_RECORD="$test_env_root/hold-rule-post-read.record"
  gh() {
    [[ "$*" == 'api repos/test/repo/issues/comments/9' ]] || return 64
    printf '%s\n' '{"issue_url":"https://api.github.com/repos/test/repo/issues/6570","author_association":"OWNER","html_url":"https://github.com/test/repo/issues/6570#issuecomment-9","body":"reroute"}'
  }
  HOLD_RULE_READ_COUNT="$test_env_root/hold-rule-post-read.count"; export HOLD_RULE_READ_COUNT
  state_read() {
    local count; count="$(cat "$HOLD_RULE_READ_COUNT")"; count=$((count + 1)); printf '%s\n' "$count" > "$HOLD_RULE_READ_COUNT"
    if (( count == 1 )); then printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss"}}'; else return 1; fi
  }
  _AGENT_LIB_DIR="$fixture_engine"
  run_post_read_case() { # outside|inside
    local cwd="$1" rc=0
    (
      if [[ "$cwd" == inside ]]; then cd "$SCRIPT_DIR/.."; else cd "$test_env_root"; fi
      printf '0\n' > "$HOLD_RULE_READ_COUNT"; rm -f "$HOLD_RULE_REPRO_RECORD"
      hold_cli_main --rule issue-6570 --reroute --comment 9 >"$test_env_root/hold-rule-post-read.out" 2>"$test_env_root/hold-rule-post-read.err" || rc=$?
      [ -s "$HOLD_RULE_REPRO_RECORD" ] && grep -Fq -- '--rule issue-6570 reroute' "$HOLD_RULE_REPRO_RECORD" \
        && [ "$rc" = 1 ] && grep -Fq 'post-ruling state read failed' "$test_env_root/hold-rule-post-read.err" \
        || { echo "FAIL: $cwd post-ruling state read did not explain the recorded reroute refusal" >&2; cat "$test_env_root/hold-rule-post-read.err" >&2; exit 1; }
    )
  }
  run_post_read_case outside
  run_post_read_case inside
  state_read() { printf '%s\n' '{"state":"on-hold","hold":{"holder":"supervisor","kind":"guarded-recut-repeat","release_condition":"guarded recut repeat"}}'; }
  state_requeue() { return 1; }
  assert_rule_refusal pre-ruling-release 1 hold_cli_main --rule issue-6570 --recut --comment 9
  grep -Fq 'pre-ruling hold release failed' "$test_env_root/pre-ruling-release.err" || { echo 'FAIL: pre-ruling state release refusal was silent or unexplained' >&2; exit 1; }
  state_read() { printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss"}}'; }
  assert_rule_refusal final-ruling-release 1 hold_cli_main --rule issue-6570 --reroute --comment 9
  grep -Fq 'final hold release failed' "$test_env_root/final-ruling-release.err" || { echo 'FAIL: final state release refusal was silent or unexplained' >&2; exit 1; }
  state_read() { printf '%s\n' '{"state":"tracker"}'; }
  issue_rest_state() { printf 'OPEN\n'; }
  issue_transition() { return 1; }
  assert_rule_refusal ready-transition 1 hold_cli_main --rule issue-6570 --ready --comment 9
  grep -Fq 'ready-state transition failed' "$test_env_root/ready-transition.err" || { echo 'FAIL: ready transition refusal was silent or unexplained' >&2; exit 1; }
)
printf 'ok - hold --rule explains a post-ruling state read failure inside and outside the checkout\n'
(
  export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup" MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup/autopi"
  mkdir -p "$test_env_root/repo" "$test_env_root/sup/autopi/alerts"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$test_env_root/sup/autopi/config.json"
  echo '{"workers":[]}' > "$test_env_root/sup/autopi/workers.json"
  echo '{"units":[{"id":"issue-30","issue":30,"stage":"supervisor-review","parked_reason":"supervisor-cap-exhausted","task":"t","branch":"b","history":[]},{"id":"issue-31","issue":31,"stage":"supervisor-review","pr":31,"task":"t","branch":"b","history":[]}]}' > "$test_env_root/sup/autopi/units.json"
  source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
  close_calls="$test_env_root/close-calls"; : > "$close_calls"
  gh() { printf 'gh %s\n' "$*" >> "$close_calls"; case "$*" in *'repos/{owner}/{repo}/pulls/31'*) printf 'HTTP/1.1 200 OK\n\n{"state":"open"}\n' ;; *) return 64 ;; esac; }
  rc=0; rule_entry issue-30 close u "closing" "" "" "" apply false || rc=$?
  [ "$rc" = 0 ] && [ "$(jq -r '.units[]|select(.id=="issue-30")|.stage+"|"+.history[-1].stage+"|"+(.history[-1].result|tostring)+"|"+(has("parked_reason")|tostring)' "$UNITS")" = "closed|supervisor-close|supervisor ruling u: closing|false" ] && [ ! -s "$close_calls" ] || { echo "FAIL: close did not close the unit with a supervisor-close event, or touched GitHub" >&2; cat "$close_calls" >&2; exit 1; }
  rc=0; rule_entry issue-31 close u "closing" "" "" "" apply false > "$test_env_root/close-pr.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -Fq 'open PR #31' "$test_env_root/close-pr.out" && [ "$(jq -r '.units[]|select(.id=="issue-31")|.stage' "$UNITS")" = supervisor-review ] && [ "$(cat "$close_calls")" = 'gh api -i repos/{owner}/{repo}/pulls/31' ] || { echo "FAIL: close with an open PR was not refused by number, or changed the unit" >&2; cat "$test_env_root/close-pr.out" "$close_calls" >&2; exit 1; }
  jq '(.units[]|select(.id=="issue-31")|.stage) = "implement"' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
  rc=0; rule_entry issue-31 close u "closing" "" "" "" apply false > "$test_env_root/close-implement.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -Fq 'is in implement; close needs' "$test_env_root/close-implement.out" && [ "$(jq -r '.units[]|select(.id=="issue-31")|.stage' "$UNITS")" = implement ] && [ "$(wc -l < "$close_calls")" = 1 ] || { echo "FAIL: close of an implement unit was not refused by stage, or changed the unit" >&2; cat "$test_env_root/close-implement.out" "$close_calls" >&2; exit 1; }
)
printf 'ok - rule_entry close sets a unit closed with a supervisor-close event and refuses an open PR by number\n'
(
  check_runtime="$test_env_root/rule-check-runtime"
  check_bin="$test_env_root/rule-check-bin"
  mkdir -p "$check_runtime" "$check_bin" "$AGENT_HOME/state" "$test_env_root/repo"
  cat > "$check_bin/gh" <<'EOT'
#!/usr/bin/env bash
if [[ "${1:-}" == api && " $* " == *'/pulls/'* ]]; then
  [[ " $* " != *' --method '* && " $* " != *' -X '* && " $* " != *' POST '* ]] || exit 64
  printf '%s\n' "$*" >> "$RULE_CHECK_GH_CALLS"
  case "$*" in
    *'/pulls/83'*) printf 'HTTP/1.1 200 OK\n\n{"state":"open"}\n' ;;
    *'/pulls/84'*) printf 'HTTP/1.1 200 OK\n\n{"head":{"sha":"0123456789abcdef0123456789abcdef01234567"}}\n' ;;
    *) exit 64 ;;
  esac
  exit 0
fi
[[ "${1:-}" == api && ( "${2:-}" == user || "${2:-}" == repos/test/repo ) ]] || exit 64
[[ " $* " != *' --method '* && " $* " != *' -X '* && " $* " != *' POST '* ]] || exit 64
printf '%s\n' "$*" >> "$RULE_CHECK_GH_CALLS"
printf '%s\n' 'head-owner'
EOT
  chmod +x "$check_bin/gh"
  PATH="$check_bin:$PATH"
  export RULE_CHECK_GH_CALLS="$test_env_root/rule-check-gh.calls"
  : > "$RULE_CHECK_GH_CALLS"
  export MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/rule-check-sup" MAC_AUTOPILOT_RUNTIME_DIR="$check_runtime" ZF_ENGINE_DIR="$SCRIPT_DIR" ZF_REPO_DIR="$test_env_root/repo" OPEN_ISSUE_BLOCKER_GRAPH_JSON='[]'
  mkdir -p "$MAC_AUTOPILOT_SUPERVISOR_DIR"
  printf '%s\n' '{"state":"ready-for-agent","hold":null}' > "$AGENT_HOME/state/80.json"
  printf '%s\n' '{"units":[{"id":"issue-80","issue":80,"stage":"supervisor-review","history":[]}]}' > "$check_runtime/units.json"
  printf '%s\n' '{"units":[]}' > "$check_runtime/units-archive.json"
  printf '%s\n' '{"workers":[]}' > "$check_runtime/workers.json"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$check_runtime/config.json"
  mkdir -p "$check_runtime/alerts"
  (
    unset AUTOPI_TEST_LIBRARY_ONLY
    export RULE_CHECK_GH_CALLS="$test_env_root/scheduler-direct-rule-check-gh.calls"
    : > "$RULE_CHECK_GH_CALLS"
    rc=0; bash "$SCRIPT_DIR/mac-autopilot/scheduler.sh" --rule-check issue-80 requeue u '' '' '' '' > "$test_env_root/scheduler-direct-rule-check.out" 2> "$test_env_root/scheduler-direct-rule-check.err" || rc=$?
    [ "$rc" = 0 ] && [ "$(cat "$test_env_root/scheduler-direct-rule-check.out")" = 'would-apply scheduler.sh --rule issue-80 --requeue' ] \
      && [ ! -s "$test_env_root/scheduler-direct-rule-check.err" ] \
      && [ ! -e "$check_runtime/scheduler.log" ] && [ ! -e "$check_runtime/scheduler.log.lock" ] || {
        echo 'FAIL: scheduler --rule-check must not create scheduler.log' >&2
        cat "$test_env_root/scheduler-direct-rule-check.out" "$test_env_root/scheduler-direct-rule-check.err" >&2
        find "$check_runtime" -maxdepth 1 -type f -print >&2
        exit 1
      }
  )
  printf 'ok - scheduler --rule-check leaves scheduler.log absent\n'
  before_files="$(find "$AGENT_HOME" "$check_runtime" -type f -print | sort)"
  before_state="$(sha256sum "$AGENT_HOME/state/80.json")"
  before_units="$(sha256sum "$check_runtime/units.json")"
  rc=0; bash "$SCRIPT_DIR/hold.sh" --rule issue-80 --requeue --check --author head-owner --size-waiver 800 > "$test_env_root/rule-check.out" 2> "$test_env_root/rule-check.err" || rc=$?
  [ "$rc" = 0 ] && [ "$(cat "$test_env_root/rule-check.out")" = 'would-apply hold.sh --rule issue-80 --requeue' ] \
    && [ ! -s "$test_env_root/rule-check.err" ] \
    && [ "$(wc -l < "$RULE_CHECK_GH_CALLS")" = 2 ] \
    && [ "$(find "$AGENT_HOME" "$check_runtime" -type f -print | sort)" = "$before_files" ] \
    && [ "$(sha256sum "$AGENT_HOME/state/80.json")" = "$before_state" ] \
    && [ "$(sha256sum "$check_runtime/units.json")" = "$before_units" ] || {
      echo "FAIL: hold.sh --rule --check must decide through GET-only reads without writing" >&2
      cat "$test_env_root/rule-check.out" "$test_env_root/rule-check.err" >&2
      printf 'GitHub calls:\n' >&2; cat "$RULE_CHECK_GH_CALLS" >&2
      printf 'Added files:\n' >&2; comm -13 <(printf '%s\n' "$before_files") <(find "$AGENT_HOME" "$check_runtime" -type f -print | sort) >&2
      printf 'Removed files:\n' >&2; comm -23 <(printf '%s\n' "$before_files") <(find "$AGENT_HOME" "$check_runtime" -type f -print | sort) >&2
      printf 'State hashes: %s -> %s\nUnit hashes: %s -> %s\n' "$before_state" "$(sha256sum "$AGENT_HOME/state/80.json")" "$before_units" "$(sha256sum "$check_runtime/units.json")" >&2
      exit 1
    }
  printf '%s\n' '{"state":"on-hold","hold":{"holder":"other"}}' > "$AGENT_HOME/state/82.json"
  rc=0; bash "$SCRIPT_DIR/hold.sh" --rule issue-82 --requeue --comment 9 > "$test_env_root/rule-refusal.out" 2>&1 || rc=$?
  hold_refusal="$(cat "$test_env_root/rule-refusal.out")"
  rc_check=0; bash "$SCRIPT_DIR/hold.sh" --rule issue-82 --requeue --check --author head-owner > "$test_env_root/rule-refusal-check.out" 2>&1 || rc_check=$?
  [ "$rc" = 1 ] && [ "$rc_check" = 1 ] \
    && [ "$(cat "$test_env_root/rule-refusal-check.out")" = "would refuse: $hold_refusal" ] \
    || { echo 'FAIL: hold --rule and --check refusal text or status differed' >&2; cat "$test_env_root/rule-refusal.out" "$test_env_root/rule-refusal-check.out" >&2; exit 1; }
  printf '%s\n' '{"units":[{"id":"issue-80","issue":80,"stage":"supervisor-review","history":[]},{"id":"issue-81","issue":81,"stage":"implement-pending","history":[]}]}' > "$check_runtime/units.json"
  mkdir -p "$check_runtime/alerts"
  unset AUTOPI_TEST_LIBRARY_ONLY
  rm -f "$check_runtime/units-archive.json" "$check_runtime/workers.json"
  rmdir "$check_runtime/alerts"
  direct_before_files="$(find "$AGENT_HOME" "$check_runtime" -print | sort)"
  direct_before_units="$(sha256sum "$check_runtime/units.json")"
  rc=0; bash "$SCRIPT_DIR/mac-autopilot/scheduler.sh" --rule-check issue-80 requeue u '' '' '' '' > "$test_env_root/scheduler-rule-check.out" 2> "$test_env_root/scheduler-rule-check.err" || rc=$?
  [ "$rc" = 0 ] && [ "$(cat "$test_env_root/scheduler-rule-check.out")" = 'would-apply scheduler.sh --rule issue-80 --requeue' ] \
    && [ ! -s "$test_env_root/scheduler-rule-check.err" ] || { echo 'FAIL: scheduler --rule-check did not decide the allowed ruling' >&2; cat "$test_env_root/scheduler-rule-check.out" "$test_env_root/scheduler-rule-check.err" >&2; exit 1; }
  rc=0; bash "$SCRIPT_DIR/mac-autopilot/scheduler.sh" --rule issue-81 requeue u '' '' '' '' > "$test_env_root/scheduler-rule.out" 2>&1 || rc=$?
  rule_refusal="$(cat "$test_env_root/scheduler-rule.out")"
  [ "$rc" = 1 ] || { echo "FAIL: scheduler --rule refusal rc=$rc" >&2; cat "$test_env_root/scheduler-rule.out" >&2; exit 1; }
  rc=0; bash "$SCRIPT_DIR/mac-autopilot/scheduler.sh" --rule-check issue-81 requeue u '' '' '' '' > "$test_env_root/scheduler-rule-refusal.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && [ "$(cat "$test_env_root/scheduler-rule-refusal.out")" = "would refuse: $rule_refusal" ] \
    && [ "$(find "$AGENT_HOME" "$check_runtime" -print | sort)" = "$direct_before_files" ] \
    && [ "$(sha256sum "$check_runtime/units.json")" = "$direct_before_units" ] \
    || { echo 'FAIL: scheduler refusal parity changed state or created a file' >&2; cat "$test_env_root/scheduler-rule.out" "$test_env_root/scheduler-rule-refusal.out" >&2; exit 1; }
  ln -s "$check_runtime/missing-archive.json" "$check_runtime/units-archive.json"
  archive_probe_files="$(find "$AGENT_HOME" "$check_runtime" -print | sort)"
  rc=0; bash "$SCRIPT_DIR/mac-autopilot/scheduler.sh" --rule-check issue-82 requeue u '' '' '' '' > "$test_env_root/scheduler-archive-read.out" 2>&1 || rc=$?
  [ "$rc" = 75 ] && [ "$(cat "$test_env_root/scheduler-archive-read.out")" = 'rule: could not read archived units for issue-82' ] \
    && [ "$(find "$AGENT_HOME" "$check_runtime" -print | sort)" = "$archive_probe_files" ] \
    || { echo 'FAIL: an unreadable unit archive must defer the ruling without writing' >&2; cat "$test_env_root/scheduler-archive-read.out" >&2; exit 1; }
  rm "$check_runtime/units-archive.json"
  closed_agent_home="$test_env_root/closed-check-agent"
  closed_runtime="$test_env_root/closed-check-runtime"
  mkdir -p "$closed_agent_home" "$closed_runtime"
  printf 'test-host\n' > "$closed_agent_home/host-id"
  cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$closed_runtime/config.json"
  printf '%s\n' '{"units":[{"id":"issue-85","issue":85,"stage":"closed","history":[{"stage":"supervisor-close"}]}]}' > "$closed_runtime/units.json"
  closed_before="$(find "$closed_agent_home" "$closed_runtime" -print | sort)"
  for action in requeue reroute; do
    rc=0; AGENT_HOME="$closed_agent_home" MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/closed-check-sup" MAC_AUTOPILOT_RUNTIME_DIR="$closed_runtime" ZF_ENGINE_DIR="$SCRIPT_DIR" ZF_REPO_DIR="$test_env_root/repo" OPEN_ISSUE_BLOCKER_GRAPH_JSON='[]' bash "$SCRIPT_DIR/mac-autopilot/scheduler.sh" --rule-check issue-85 "$action" u '' '' '' '' > "$test_env_root/scheduler-closed-$action-check.out" 2>&1 || rc=$?
    [ "$rc" = 1 ] && [ "$(cat "$test_env_root/scheduler-closed-$action-check.out")" = 'would refuse: rule: issue-85 is closed; use --recut to route its issue to recut' ] \
      && [ "$(find "$closed_agent_home" "$closed_runtime" -print | sort)" = "$closed_before" ] \
      || { echo "FAIL: closed-unit $action check must stay read-only without creating a state lock" >&2; cat "$test_env_root/scheduler-closed-$action-check.out" >&2; find "$closed_agent_home" "$closed_runtime" -print >&2; exit 1; }
  done
  printf '%s\n' '{"units":[{"id":"issue-83","issue":83,"stage":"supervisor-review","pr":83,"history":[]},{"id":"issue-84","issue":84,"stage":"supervisor-review","pr":84,"history":[]}]}' > "$check_runtime/units.json"
  pr_read_before_files="$(find "$AGENT_HOME" "$check_runtime" -path '*/.gh-etag' -prune -o -print | sort)"
  pr_read_before_units="$(sha256sum "$check_runtime/units.json")"
  rc=0; bash "$SCRIPT_DIR/mac-autopilot/scheduler.sh" --rule-check issue-83 close u '' '' '' '' > "$test_env_root/scheduler-close-check.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && [ "$(cat "$test_env_root/scheduler-close-check.out")" = 'would refuse: rule: issue-83 has open PR #83; close or merge it first' ] \
    || { echo 'FAIL: close check did not use the read-only PR-state lookup' >&2; cat "$test_env_root/scheduler-close-check.out" >&2; exit 1; }
  rc=0; bash "$SCRIPT_DIR/mac-autopilot/scheduler.sh" --rule-check issue-84 supersede-handoff 'https://github.com/test/repo/issues/84#issuecomment-9' '' '' '' '' > "$test_env_root/scheduler-supersede-check.out" 2>&1 || rc=$?
  [ "$rc" = 0 ] && [ "$(cat "$test_env_root/scheduler-supersede-check.out")" = 'would-apply scheduler.sh --rule issue-84 --supersede-handoff' ] \
    && [ "$(tail -n2 "$RULE_CHECK_GH_CALLS")" = "api -i repos/{owner}/{repo}/pulls/83
api -i repos/{owner}/{repo}/pulls/84" ] \
    && [ "$(find "$AGENT_HOME" "$check_runtime" -path '*/.gh-etag' -prune -o -print | sort)" = "$pr_read_before_files" ] \
    && [ "$(sha256sum "$check_runtime/units.json")" = "$pr_read_before_units" ] \
    || { echo 'FAIL: close and supersede-handoff checks must read PRs without writing scheduler files' >&2; cat "$test_env_root/scheduler-supersede-check.out" >&2; exit 1; }
  rc=0; bash "$SCRIPT_DIR/hold.sh" --rule issue-80 --requeue --check --comment 9 > "$test_env_root/rule-check-comment.out" 2>&1 || rc=$?
  [ "$rc" = 64 ] || { echo 'FAIL: --comment must be rejected with --check' >&2; exit 1; }
  printf '%s\n' "$(($(date +%s) + 3600))" > "$AGENT_HOME/gh-rate-limit-until.graphql"
  rc=0; bash "$SCRIPT_DIR/hold.sh" --rule issue-80 --requeue --check --author head-owner > "$test_env_root/rule-check-backoff.out" 2>&1 || rc=$?
  [ "$rc" = 75 ] || { echo "FAIL: GraphQL backoff must return 75, got $rc" >&2; exit 1; }
)
printf 'ok - hold --rule --check is GET-only, write-free, rejects comments and returns 75 during GraphQL backoff\n'
python3 - "$SCRIPT_DIR" <<'PY'
import re
import subprocess
import sys
import tempfile
from pathlib import Path

engine = Path(sys.argv[1])
hold = (engine / "lib.d/hold-rule.sh").read_text()
scheduler = (engine / "mac-autopilot/scheduler.d/locks-views.sh").read_text()
fixtures = set("""hold_rule: GitHub GraphQL backoff is active
hold_rule: invalid target or action
hold_rule: --comment is not accepted with --check; --author must be a login
hold_rule: invalid comment id
hold_rule: waiver needs --size-waiver N
hold_rule: --size-waiver is allowed only with --requeue or alone as --waiver; --reroute keeps an existing waiver
hold_rule: --ready takes an issue, not a PR
hold_rule: initial state read failed for #$n
hold_rule: initial state is unreadable for #$n
hold_rule: #$n is held by someone other than scheduler-stop-loss
hold_rule: authenticated author could not be read
hold_rule: --author does not match the authenticated GitHub author
hold_rule: repository owner could not be read
hold_rule: ruling author is not the repository owner
hold_rule: GitHub comment lookup failed for comment $comment_id
hold_rule: GitHub comment response was unreadable
hold_rule: ruling comment is not on #$n
hold_rule: #$n is $state_name; --ready needs tracker, needs-advisor, needs-info or needs-triage
hold_rule: #$n state is unreadable; --ready refused
hold_rule: #$n is closed; --ready needs an open issue
usage: scheduler.sh --rule <unit> requeue|reroute|approve|arbiter|recut|reblock|supersede-handoff|ready|close|waiver <ref> [guidance]
rule: waiver needs --size-waiver <max_lines>
rule: --size-waiver goes with --requeue, or alone on an implement, *-pending or blocked* unit
rule: GitHub GraphQL backoff is active
rule: could not read units for $id
rule: could not read archived units for $id
rule: no unit $id
rule: could not read unit $id
rule: --size-waiver alone needs an implement, *-pending or blocked* unit; $id is in $stage, use --requeue
rule: --size-waiver needs the ruling comment author
rule: invalid projected hold release
rule: projected hold release is only valid for a checked size-waiver requeue
rule: $id has no blocker; pass --blocked-on N
rule: $id has no issue to recut
rule: $id is in $stage; close needs supervisor-review, parked or blocked-external
rule: $id PR #$pr state is unreadable; close refused
rule: $id has open PR #$pr; close or merge it first
rule: $id is in $stage; use --reroute to move it
rule: supersede-handoff requires an issuecomment URL
rule: $id has no PR head to supersede the handoff snapshot
rule: could not read the current head of PR #$pr
rule: $id has $result lifetime fresh tokens against hard token line $TOKEN_PARK_HARD_TOKENS; requeue refused; use hold.sh --rule $id --recut --comment <id>
rule: PR #$pr has no valid current head""".splitlines())

observed = set()
dynamic = set()
fixture_codes = {}
direct_fixtures = set("""hold_rule: could not prepare the hold-release record for #$n
hold_rule: pre-ruling hold release failed for #$n; --$action was not run
hold_rule: scheduler --rule refused #$n --$action; see the scheduler refusal above
hold_rule: ready-state transition failed for #$n after the ruling was recorded
hold_rule: post-ruling state read failed for #$n after --$action was recorded
hold_rule: final hold release failed for #$n after --$action was recorded
rule: supersede-handoff requires an issuecomment URL
rule: $id has no PR head to supersede the handoff snapshot
rule: could not read the current head of PR #$pr
rule: PR #$pr has no valid current head
rule: $1 is closed but its issue is on a stop-loss hold; use --requeue
rule: $1 was closed by a recut, an obsolete retirement or an outside PR close and its issue is open and ready-for-agent; use --requeue
rule: $1 is closed and its GitHub issue state could not be read; retry the ruling
rule: $1 is closed; use --recut to route its issue to recut
usage: scheduler.sh --rule <unit> requeue|reroute|approve|arbiter|recut|reblock|supersede-handoff|ready|close|waiver <ref> [guidance]
rule: no unit $1
rule: waiver needs --size-waiver <max_lines>
rule: --size-waiver goes with --requeue, or alone on an implement, *-pending or blocked* unit
rule: --size-waiver alone needs an implement, *-pending or blocked* unit; $1 is in $stage, use --requeue
rule: --size-waiver needs the ruling comment author
rule: $1 has no blocker; pass --blocked-on N
rule: $1 has no issue to recut
rule: $1 is in $stage; close needs supervisor-review, parked or blocked-external
rule: $1 PR #$pr state is unreadable; close refused
rule: $1 has open PR #$pr; close or merge it first
rule: $1 is in $stage; use --reroute to move it
usage: scheduler.sh --rule-check <unit> <action> <ref> [guidance]""".splitlines())
direct = set()
for source in (hold, scheduler):
    source_lines = source.splitlines()
    for index, line in enumerate(source_lines):
        for match in re.finditer(r'(?:echo|printf)\s+(?:"([^"]*)"|\'([^\']*)\')', line):
            value = match.group(1) if match.group(1) is not None else match.group(2)
            if value.startswith(("hold_rule:", "rule:", "usage:")):
                direct.add(value)
        if "REFUSAL_TEXT=" not in line or 'REFUSAL_TEXT=""' in line:
            continue
        match = re.search(r'(?:HOLD_RULE|RULE_ENTRY)_REFUSAL_TEXT="((?:hold_rule:|rule:|usage:)[^"]*)"', line)
        if match:
            value = match.group(1)
            observed.add(value)
            status = re.search(r'\breturn ([0-9]+)\b', line)
            if not status:
                status = next((found for following in source_lines[index + 1:index + 3] if (found := re.search(r'\breturn ([0-9]+)\b', following))), None)
            if not status:
                raise SystemExit(f"refusal has no literal exit code: {line.strip()}")
            code = int(status.group(1))
            if value in fixture_codes and fixture_codes[value] != code:
                raise SystemExit(f"refusal has conflicting exit codes: {value}")
            fixture_codes[value] = code
        elif "closed_unit_refusal" in line:
            dynamic.add("closed_unit_refusal")
        elif "scheduler_output" in line:
            dynamic.add("scheduler_output")
        elif "$result" in line:
            dynamic.add("size_waiver_result")
        else:
            raise SystemExit(f"unregistered refusal expression: {line.strip()}")
if observed != fixtures or dynamic != {"closed_unit_refusal", "scheduler_output", "size_waiver_result"}:
    missing = sorted(observed - fixtures)
    stale = sorted(fixtures - observed)
    raise SystemExit(f"refusal fixtures differ: missing={missing}, stale={stale}, dynamic={sorted(dynamic)}")
if direct != direct_fixtures:
    raise SystemExit(f"direct refusal output fixtures differ: missing={sorted(direct - direct_fixtures)}, stale={sorted(direct_fixtures - direct)}")
if set(fixture_codes) != fixtures:
    raise SystemExit(f"refusal fixture exit codes differ: missing={sorted(set(fixture_codes) - fixtures)}, stale={sorted(fixtures - set(fixture_codes))}")
if "hold_rule_decide " not in hold or "rule_entry_decide " not in scheduler:
    raise SystemExit("apply paths must use the shared decision functions")
with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", delete=False) as fixture_file:
    fixture_path = Path(fixture_file.name)
    for text, code in sorted(fixture_codes.items()):
        fixture_file.write(f"{code}\t{text}\n")
parity_lines = [
    "set -euo pipefail",
    'engine="$1"',
    'source "$engine/lib.d/hold-rule.sh"',
    'source "$engine/mac-autopilot/scheduler.d/locks-views.sh"',
    'hold_rule_decide() { HOLD_RULE_REFUSAL_TEXT="$fixture_text"; return "$fixture_rc"; }',
    'rule_entry_decide() { RULE_ENTRY_REFUSAL_TEXT="$fixture_text"; return "$fixture_rc"; }',
    "while IFS=$'\\t' read -r fixture_rc fixture_text; do",
    '  for mode in apply check; do',
    '    expected="$fixture_text"; if [[ "$mode" == check && "$fixture_rc" == 1 ]]; then expected="would refuse: $fixture_text"; fi',
    '    if [[ "$mode" == check ]]; then check_only=true; else check_only=false; fi',
    '    rc=0; output="$(hold_rule issue-1 requeue 7 "" "" "$check_only" reviewer 2>&1)" || rc=$?',
    '    [[ "$rc" == "$fixture_rc" && "$output" == "$expected" ]] || exit 1',
    '    rc=0; output="$(rule_entry issue-1 requeue reference "" "" "" reviewer "$mode" false 2>&1)" || rc=$?',
    '    [[ "$rc" == "$fixture_rc" && "$output" == "$expected" ]] || exit 1',
    '  done',
    'done < "$2"',
]
try:
    result = subprocess.run(["bash", "-c", "\n".join(parity_lines), "parity", str(engine), str(fixture_path)], capture_output=True, text=True)
finally:
    fixture_path.unlink(missing_ok=True)
if result.returncode != 0:
    raise SystemExit(f"refusal wrapper parity failed: {result.stdout}{result.stderr}")
PY
printf 'ok - each ruling refusal is registered and its rc and text match in apply and check modes\n'
