#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export ZF_REPO=fixture/repo ZF_GH_RETRY_MAX_ATTEMPTS=1
export GH_DIR="$AGENT_HOME/fake-gh"
mkdir -p "$GH_DIR/labels" "$GH_DIR/open"
cat > "$test_env_bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
d="$GH_DIR"
printf '%s\n' "$*" >> "$d/calls"
n="${3:-}"
fail() { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
case "${1:-} ${2:-}" in
  'api rate_limit')
    echo '{"resources":{"graphql":{"remaining":5000,"reset":9999999999},"core":{"remaining":5000,"reset":9999999999}}}' ;;
  'issue view')
    if [[ "$*" == *'--json labels'* ]]; then cat "$d/labels/$n"
    elif [[ "$*" == *'--json state'* ]]; then cat "$d/open/$n"
    else exit 90; fi ;;
  'issue list')
    for f in "$d"/open/*; do
      k="$(basename "$f")"
      if [[ "$*" == *'--label on-hold'* ]]; then grep -Fxq on-hold "$d/labels/$k" && echo "$k"
      elif [[ "$(cat "$f")" == OPEN ]]; then echo "$k"; fi
    done || true ;;
  'issue comment') ;;
  'issue close')
    [[ "$(cat "$d/mode")" != close-fail ]] || fail
    echo CLOSED > "$d/open/$n" ;;
  'issue reopen') echo OPEN > "$d/open/$n" ;;
  'issue edit')
    mode="$(cat "$d/mode")"
    adds=(); removes=(); shift 3
    while (($#)); do
      case "$1" in
        --add-label) adds+=("$2"); shift 2 ;;
        --remove-label) removes+=("$2"); shift 2 ;;
        *) shift ;;
      esac
    done
    [[ "$mode" != fail-none ]] || fail
    mapfile -t cur < "$d/labels/$n"
    if [[ "$mode" != fail-remove-only ]]; then cur+=("${adds[@]}"); fi
    if [[ "$mode" != fail-add-only ]]; then
      keep=()
      for l in "${cur[@]}"; do
        skip=0
        for r in "${removes[@]}"; do [[ "$l" != "$r" ]] || skip=1; done
        [[ "$skip" == 1 ]] || keep+=("$l")
      done
      cur=("${keep[@]}")
    fi
    printf '%s\n' "${cur[@]}" | awk 'NF && !seen[$0]++' > "$d/labels/$n"
    case "$mode" in fail-*) fail ;; esac ;;
  *) echo "unexpected fake gh call: $*" >&2; exit 90 ;;
esac
GH
chmod +x "$test_env_bin/gh"
source "$ENGINE_DIR/lib.sh"
roadmap_ensure_issue_parent() { :; }
ensure_state_labels() { :; }
set +e
setup_issue() {
  local n="$1" state_json="$2" gh_state="$3"; shift 3
  printf '%s\n' "$state_json" > "$AGENT_HOME/state/$n.json"
  printf '%s\n' "$@" > "$GH_DIR/labels/$n"
  printf '%s\n' "$gh_state" > "$GH_DIR/open/$n"
  printf 'ok\n' > "$GH_DIR/mode"
}
labels_of() { LC_ALL=C sort "$GH_DIR/labels/$1" | paste -sd, -; }
cache_of() { jq -r '.state' "$AGENT_HOME/state/$1.json"; }
mkdir -p "$AGENT_HOME/state"
exec 4>&1 1>"$AGENT_HOME/replay.out"
generated="$(bash "$HERE/gen-allowed.sh")"
modeled="$(sed -n '/^Allowed == /,/^}$/p' "$HERE/StageLabelEffects.tla")"
if [[ "$generated" == "$modeled" ]]; then table=MATCHED; else table=DRIFTED; fi
printf 'RESULT allowed-table: %s\n' "$table"

setup_issue 8101 '{"state":"needs-triage"}' OPEN needs-triage bug
issue_transition 8101 ready-for-agent pipeline-advance >/dev/null 2>&1
printf 'RESULT write-replaces-labels: %s cache=%s\n' "$(labels_of 8101)" "$(cache_of 8101)"

setup_issue 8102 '{"state":"needs-triage"}' OPEN needs-triage
echo fail-none > "$GH_DIR/mode"
issue_transition 8102 ready-for-agent pipeline-advance >/dev/null 2>&1; rc=$?
printf 'RESULT failed-write-none: rc=%s labels=%s cache=%s\n' "$([[ $rc != 0 ]] && echo nonzero || echo 0)" "$(labels_of 8102)" "$(cache_of 8102)"

setup_issue 8103 '{"state":"needs-triage"}' OPEN needs-triage
echo fail-add-only > "$GH_DIR/mode"
issue_transition 8103 ready-for-agent pipeline-advance >/dev/null 2>&1; rc=$?
printf 'RESULT failed-write-add-only: rc=%s labels=%s cache=%s\n' "$([[ $rc != 0 ]] && echo nonzero || echo 0)" "$(labels_of 8103)" "$(cache_of 8103)"
echo ok > "$GH_DIR/mode"
issue_transition 8103 ready-for-agent pipeline-advance >/dev/null 2>&1
printf 'RESULT retry-after-add-only: labels=%s cache=%s\n' "$(labels_of 8103)" "$(cache_of 8103)"

setup_issue 8104 '{"state":"awaiting-release"}' OPEN needs-advisor
issue_transition 8104 ready-for-agent pipeline-advance >/dev/null 2>&1
printf 'RESULT hand-edit-single-label: labels=%s cache=%s\n' "$(labels_of 8104)" "$(cache_of 8104)"

setup_issue 8105 '{"state":"awaiting-release"}' OPEN awaiting-release needs-advisor
issue_transition 8105 ready-for-agent pipeline-advance >/dev/null 2>&1; rc=$?
printf 'RESULT hand-edit-two-labels: rc=%s labels=%s cache=%s\n' "$([[ $rc != 0 ]] && echo nonzero || echo 0)" "$(labels_of 8105)" "$(cache_of 8105)"

setup_issue 8106 '{"state":"needs-triage"}' OPEN needs-triage
echo fail-remove-only > "$GH_DIR/mode"
issue_transition 8106 ready-for-agent pipeline-advance >/dev/null 2>&1; rc=$?
printf 'RESULT failed-write-remove-only: rc=%s labels=%s cache=%s\n' "$([[ $rc != 0 ]] && echo nonzero || echo 0)" "$(labels_of 8106)" "$(cache_of 8106)"
echo ok > "$GH_DIR/mode"
issue_transition 8106 ready-for-agent pipeline-advance >/dev/null 2>&1
printf 'RESULT retry-after-remove-only: labels=%s cache=%s\n' "$(labels_of 8106)" "$(cache_of 8106)"

# The unlabeled-issue rescue (sweeps.sh:624, :735) is the only caller that repairs a zero-label open issue; same call shape.
for pair in 8107:ready-for-agent 8108:awaiting-release 8109:concluded 8110:needs-triage 8111:needs-advisor 8112:wontfix; do
  n="${pair%%:*}"; st="${pair#*:}"
  setup_issue "$n" "{\"state\":\"$st\"}" OPEN
  issue_transition "$n" needs-triage unlabeled-rescue . 0 "{\"number\":$n,\"state\":\"OPEN\",\"labels\":[]}" >/dev/null 2>&1; rc=$?
  printf 'RESULT unlabeled-rescue-%s: rc=%s labels=%s cache=%s\n' "$st" "$([[ $rc != 0 ]] && echo nonzero || echo 0)" "$(labels_of "$n")" "$(cache_of "$n")"
done

setup_issue 8301 '{"state":"concluded","closed_by_pipeline":true}' CLOSED needs-advisor
issue_transition 8301 needs-triage pipeline-advance >/dev/null 2>&1; rc=$?
printf 'RESULT closed-terminal-adopt: rc=%s open=%s cache=%s labels=%s\n' "$([[ $rc != 0 ]] && echo nonzero || echo 0)" "$(cat "$GH_DIR/open/8301")" "$(cache_of 8301)" "$(labels_of 8301)"

setup_issue 8201 '{"state":"needs-triage"}' OPEN needs-triage
echo close-fail > "$GH_DIR/mode"
blocker_close_not_planned 8201 'fixture reason' >/dev/null 2>&1; rc=$?
echo ok > "$GH_DIR/mode"
printf 'RESULT not-planned-close-failed: rc=%s open=%s cache=%s closed_by_pipeline=%s\n' "$([[ $rc != 0 ]] && echo nonzero || echo 0)" "$(cat "$GH_DIR/open/8201")" "$(cache_of 8201)" "$(jq -r '.closed_by_pipeline' "$AGENT_HOME/state/8201.json")"
sweep_reopened_issues >/dev/null 2>&1
printf 'RESULT sweep-after-failed-close: cache=%s labels=%s closed_by_pipeline=%s\n' "$(cache_of 8201)" "$(labels_of 8201)" "$(jq -r '.closed_by_pipeline // "absent"' "$AGENT_HOME/state/8201.json")"

setup_issue 8202 '{"state":"concluded","closed_by_pipeline":true,"released":true}' CLOSED released
main_red_log() { :; }
main_red_reopen_ticket 8202 culprit0000 redsha00 4242 revert-ref >"$AGENT_HOME/main-red.out" 2>&1; rc=$?
printf 'RESULT main-red-reopen: rc=%s open=%s cache=%s labels=%s closed_by_pipeline=%s\n' "$([[ $rc != 0 ]] && echo nonzero || echo 0)" "$(cat "$GH_DIR/open/8202")" "$(cache_of 8202)" "$(labels_of 8202)" "$(jq -r '.closed_by_pipeline // "absent"' "$AGENT_HOME/state/8202.json")"
rm -f "$AGENT_HOME/reopened-issue-sweep.cursor"
sweep_reopened_issues >"$AGENT_HOME/sweep.out" 2>&1
printf 'RESULT sweep-after-main-red-reopen: cache=%s labels=%s closed_by_pipeline=%s\n' "$(cache_of 8202)" "$(labels_of 8202)" "$(jq -r '.closed_by_pipeline // "absent"' "$AGENT_HOME/state/8202.json")"

line_of() { grep -nF -- "$1" "$2" | head -1 | cut -d: -f1; }
before() { [[ "$1" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ && "$1" -lt "$2" ]] && echo "$3" || echo "$4"; }
order_main_red="$(before "$(line_of 'guarded_write gh issue reopen "$issue" --repo "$REPO"' "$ENGINE_DIR/lib.d/main-red.sh")" "$(line_of 'state_requeue "$issue" "" "main-red-revert"' "$ENGINE_DIR/lib.d/main-red.sh")" reopen-first requeue-first)"
order_blocker="$(before "$(line_of "issue_transition \"\$n\" wontfix close-not-planned" "$ENGINE_DIR/lib.d/blocker-recovery.sh")" "$(line_of 'guarded_write gh issue close "$n" --repo "$REPO" \' "$ENGINE_DIR/lib.d/blocker-recovery.sh")" state-first close-first)"
order_conclude="$(before "$(line_of 'issue_transition "$n" concluded conclude:deployed "$transition_filter"' "$ENGINE_DIR/lib.d/conclude-run.sh")" "$(line_of 'guarded_write gh issue close "$n" --repo "$REPO" || return 1' "$ENGINE_DIR/lib.d/conclude-run.sh")" state-first close-first)"
order_triage="$(before "$(line_of 'guarded_write gh issue close "$N" --repo "$REPO"' "$ENGINE_DIR/run-triage.sh")" "$(line_of "state_merge \"\$N\" '.closed_by_pipeline = true" "$ENGINE_DIR/run-triage.sh")" close-first state-first)"
printf 'RESULT write-order: main-red=%s blocker-close-not-planned=%s conclude-deployed=%s run-triage=%s\n' "$order_main_red" "$order_blocker" "$order_conclude" "$order_triage"

exec 1>&4
cat "$AGENT_HOME/replay.out"
expected='RESULT allowed-table: MATCHED
RESULT write-replaces-labels: bug,ready-for-agent cache=ready-for-agent
RESULT failed-write-none: rc=nonzero labels=needs-triage cache=needs-triage
RESULT failed-write-add-only: rc=nonzero labels=needs-triage,ready-for-agent cache=needs-triage
RESULT retry-after-add-only: labels=ready-for-agent cache=ready-for-agent
RESULT hand-edit-single-label: labels=ready-for-agent cache=ready-for-agent
RESULT hand-edit-two-labels: rc=nonzero labels=awaiting-release,needs-advisor cache=awaiting-release
RESULT failed-write-remove-only: rc=nonzero labels= cache=needs-triage
RESULT retry-after-remove-only: labels=ready-for-agent cache=ready-for-agent
RESULT unlabeled-rescue-ready-for-agent: rc=0 labels=needs-triage cache=needs-triage
RESULT unlabeled-rescue-awaiting-release: rc=nonzero labels= cache=awaiting-release
RESULT unlabeled-rescue-concluded: rc=nonzero labels= cache=concluded
RESULT unlabeled-rescue-needs-triage: rc=0 labels=needs-triage cache=needs-triage
RESULT unlabeled-rescue-needs-advisor: rc=0 labels=needs-triage cache=needs-triage
RESULT unlabeled-rescue-wontfix: rc=nonzero labels= cache=wontfix
RESULT closed-terminal-adopt: rc=0 open=CLOSED cache=needs-triage labels=needs-triage
RESULT not-planned-close-failed: rc=nonzero open=OPEN cache=wontfix closed_by_pipeline=true
RESULT sweep-after-failed-close: cache=needs-triage labels=needs-triage closed_by_pipeline=absent
RESULT main-red-reopen: rc=0 open=OPEN cache=ready-for-agent labels=ready-for-agent closed_by_pipeline=true
RESULT sweep-after-main-red-reopen: cache=needs-triage labels=needs-triage closed_by_pipeline=absent
RESULT write-order: main-red=reopen-first blocker-close-not-planned=state-first conclude-deployed=state-first run-triage=close-first'
actual="$(cat "$AGENT_HOME/replay.out")"
if [[ "$actual" != "$expected" ]]; then
  diff <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2
  exit 1
fi
