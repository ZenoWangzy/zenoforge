#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export ZF_REPO=test/repo ZF_REPO_DIR="$MODEL_POLICY_TEST_REPO" AGENT_DRY_RUN=0
source "$SCRIPT_DIR/lib.sh"
export MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/autopi"
export GH_CALLS="$test_env_root/gh-calls" GH_ISSUE_FILE="$test_env_root/issue.json"
export GH_POSTED_COMMENT="$test_env_root/posted-comment" GH_FAIL_COMMENT=0 GH_CHANGE_STATE_DURING_COMMENT=0
mkdir -p "$MAC_AUTOPILOT_RUNTIME_DIR" "$AGENT_HOME/state"
cat > "$test_env_bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$GH_CALLS"
case "${1:-}:${2:-}" in
  label:list) printf '%s\n' needs-triage needs-info ready-for-agent ready-for-human needs-owner checks-blocked duplicate finish-first wontfix needs-advisor needs-recut awaiting-release awaiting-pipeline-sync awaiting-pipeline-health released concluded on-hold tracker ;;
  api:graphql) printf '%s\n' '[{"data":{"repository":{"issues":{"nodes":[]}}}}]' ;;
  issue:view)
    if [[ " $* " == *" --json comments "* ]]; then
      jq 'if (.comments | type) == "array" then . else . + {comments:[]} end' "$GH_ISSUE_FILE"
    else
      cat "$GH_ISSUE_FILE"
    fi
    ;;
  issue:comment)
    shift 2
    body_file=""
    while (($#)); do
      case "$1" in
        --body-file) body_file="$2"; shift 2 ;;
        --repo) shift 2 ;;
        *) shift ;;
      esac
    done
    [[ "$GH_FAIL_COMMENT" != 1 ]] || exit 1
    cat "$body_file" > "$GH_POSTED_COMMENT"
    jq --rawfile body "$body_file" '.comments = ((.comments // []) + [{body:$body}])' \
      "$GH_ISSUE_FILE" > "$GH_ISSUE_FILE.tmp"
    mv "$GH_ISSUE_FILE.tmp" "$GH_ISSUE_FILE"
    if [[ "$GH_CHANGE_STATE_DURING_COMMENT" == 1 ]]; then
      jq '.state = "needs-advisor"' "$AGENT_HOME/state/88001.json" > "$AGENT_HOME/state/88001.json.tmp"
      mv "$AGENT_HOME/state/88001.json.tmp" "$AGENT_HOME/state/88001.json"
      jq '.labels = [.labels[]? | select(.name != "needs-triage")] + [{name:"needs-advisor"}]' \
        "$GH_ISSUE_FILE" > "$GH_ISSUE_FILE.tmp"
      mv "$GH_ISSUE_FILE.tmp" "$GH_ISSUE_FILE"
    fi
    ;;
  issue:edit)
    shift 3
    while (($#)); do
      case "$1" in
        --repo) shift 2 ;;
        --add-label)
          jq --arg name "$2" 'if any(.labels[]?; .name == $name) then . else .labels += [{name:$name}] end' \
            "$GH_ISSUE_FILE" > "$GH_ISSUE_FILE.tmp"
          mv "$GH_ISSUE_FILE.tmp" "$GH_ISSUE_FILE"
          shift 2
          ;;
        --remove-label)
          jq --arg name "$2" '.labels = [.labels[]? | select(.name != $name)]' \
            "$GH_ISSUE_FILE" > "$GH_ISSUE_FILE.tmp"
          mv "$GH_ISSUE_FILE.tmp" "$GH_ISSUE_FILE"
          shift 2
          ;;
        *) shift ;;
      esac
    done
    ;;
  *) printf 'unexpected fake gh call: %s\n' "$*" >&2; exit 64 ;;
esac
GH
chmod +x "$test_env_bin/gh"
printf '%s\n' '{"state":"needs-triage"}' > "$AGENT_HOME/state/88001.json"
jq -n '{number:88001,state:"OPEN",labels:[{name:"needs-triage"}]}' > "$GH_ISSUE_FILE"
: > "$GH_CALLS"
raw_rc=0
issue_transition 88001 needs-info raw-transition-without-question >/dev/null 2> "$test_env_root/raw-transition.err" || raw_rc=$?
[[ "$raw_rc" != 0 ]] || { echo 'FAIL: issue_transition accepted needs-info without a question comment' >&2; exit 1; }
jq -e '.state == "needs-triage"' "$AGENT_HOME/state/88001.json" >/dev/null || { echo 'FAIL: refused needs-info transition changed local state' >&2; exit 1; }
jq -e 'any(.labels[]; .name == "needs-triage") and all(.labels[]; .name != "needs-info")' "$GH_ISSUE_FILE" >/dev/null || { echo 'FAIL: refused needs-info transition changed GitHub labels' >&2; exit 1; }
grep -Fq 'needs-info requires a posted question' "$test_env_root/raw-transition.err" || { echo 'FAIL: refusal did not explain the missing needs-info question' >&2; exit 1; }
printf 'ok - a raw needs-info transition without a question is refused\n'

env_rc=0
ISSUE_TRANSITION_NEEDS_INFO_COMMENT_POSTED=1 issue_transition 88001 needs-info env-transition-without-question >/dev/null 2> "$test_env_root/env-transition.err" || env_rc=$?
[[ "$env_rc" != 0 ]] || { echo 'FAIL: an environment variable bypassed the needs-info question guard' >&2; exit 1; }
jq -e '.state == "needs-triage"' "$AGENT_HOME/state/88001.json" >/dev/null || { echo 'FAIL: environment bypass changed local state' >&2; exit 1; }
printf 'ok - an environment variable cannot bypass the needs-info question guard\n'

issue_needs_info_transition 88001 m5-live-event-missing \
  'pipeline-system acceptance is missing its registered live-event item.' \
  'Add the live-event acceptance item and its registered mechanism, then reapply ready-for-agent.' . "$(cat "$GH_ISSUE_FILE")" ""
jq -e '.state == "needs-info" and .state_changed_from == "needs-triage"' "$AGENT_HOME/state/88001.json" >/dev/null || { echo 'FAIL: question transition did not persist needs-info state' >&2; exit 1; }
jq -e 'any(.labels[]; .name == "needs-info") and all(.labels[]; .name != "needs-triage")' "$GH_ISSUE_FILE" >/dev/null || { echo 'FAIL: question transition did not apply needs-info label' >&2; exit 1; }
grep -Fq "$BOT_DISCLAIMER" "$GH_POSTED_COMMENT" || { echo 'FAIL: needs-info comment omitted BOT_DISCLAIMER' >&2; exit 1; }
grep -Fq 'pipeline-system acceptance is missing its registered live-event item.' "$GH_POSTED_COMMENT" || { echo 'FAIL: needs-info comment omitted the reason' >&2; exit 1; }
grep -Fq 'then reapply ready-for-agent.' "$GH_POSTED_COMMENT" || { echo 'FAIL: needs-info comment omitted how to clear the wait' >&2; exit 1; }
grep -Fq 'needs-info-attempt issue=#88001 rule=m5-live-event-missing' "$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log" || { echo 'FAIL: needs-info attempt omitted issue and rule from scheduler.log' >&2; exit 1; }
comment_line="$(grep -n '^issue comment ' "$GH_CALLS" | head -n1 | cut -d: -f1)"
label_line="$(grep -n '^issue edit ' "$GH_CALLS" | head -n1 | cut -d: -f1)"
[[ -n "$comment_line" && -n "$label_line" && "$comment_line" -lt "$label_line" ]] || { echo 'FAIL: needs-info label was written before its question comment' >&2; exit 1; }
printf 'ok - needs-info posts a reasoned question before its label and records the rule\n'

printf '%s\n' '{"state":"needs-triage"}' > "$AGENT_HOME/state/88001.json"
jq -n '{number:88001,state:"OPEN",labels:[{name:"needs-triage"}]}' > "$GH_ISSUE_FILE"
: > "$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
GH_CHANGE_STATE_DURING_COMMENT=1 issue_needs_info_transition 88001 stale-question \
  'The issue was triaged before this request was recorded.' \
  'Reply with the missing details after confirming the current request.' . "$(cat "$GH_ISSUE_FILE")" "" \
  > "$test_env_root/stale-question.out" 2>&1 && { echo 'FAIL: stale needs-info question transitioned after the issue state changed' >&2; exit 1; }
jq -e '.state == "needs-advisor"' "$AGENT_HOME/state/88001.json" >/dev/null || { echo 'FAIL: stale question changed the newer issue state' >&2; exit 1; }
jq -e 'any(.labels[]; .name == "needs-advisor") and all(.labels[]; .name != "needs-info")' "$GH_ISSUE_FILE" >/dev/null || { echo 'FAIL: stale question changed the newer issue label' >&2; exit 1; }
[[ ! -s "$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log" ]] || { echo 'FAIL: stale question wrote a needs-info attempt log line' >&2; exit 1; }
printf 'ok - a changed source state prevents a stale needs-info question from transitioning\n'

printf '%s\n' '{"state":"needs-triage"}' > "$AGENT_HOME/state/88001.json"
jq -n '{number:88001,state:"OPEN",labels:[{name:"needs-triage"}]}' > "$GH_ISSUE_FILE"
: > "$GH_CALLS"
: > "$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
GH_FAIL_COMMENT=1 issue_needs_info_transition 88001 m5-live-event-missing \
  'pipeline-system acceptance is missing its registered live-event item.' \
  'Add the live-event acceptance item and its registered mechanism, then reapply ready-for-agent.' . "$(cat "$GH_ISSUE_FILE")" "" \
  > "$test_env_root/comment-failure.out" 2>&1 && { echo 'FAIL: comment failure still entered needs-info' >&2; exit 1; }
jq -e '.state == "needs-triage"' "$AGENT_HOME/state/88001.json" >/dev/null || { echo 'FAIL: failed question write changed local state' >&2; exit 1; }
jq -e 'any(.labels[]; .name == "needs-triage") and all(.labels[]; .name != "needs-info")' "$GH_ISSUE_FILE" >/dev/null || { echo 'FAIL: failed question write changed GitHub labels' >&2; exit 1; }
[[ ! -s "$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log" ]] || { echo 'FAIL: failed question write logged a successful needs-info entry' >&2; exit 1; }
printf 'ok - needs-info comment failure leaves the issue out of the waiting state\n'

printf '%s\n' '{"state":"needs-triage"}' > "$AGENT_HOME/state/88001.json"
jq -n '{number:88001,state:"OPEN",labels:[{name:"needs-triage"}]}' > "$GH_ISSUE_FILE"
: > "$GH_CALLS"
bad_runtime_dir="$test_env_root/runtime-path-is-a-file"
printf 'block directory creation\n' > "$bad_runtime_dir"
MAC_AUTOPILOT_RUNTIME_DIR="$bad_runtime_dir" issue_needs_info_transition 88001 log-unavailable \
  'The required scheduler log path is unavailable for this transition check.' \
  'Keep the issue in its current stage until scheduler logging works.' . "$(cat "$GH_ISSUE_FILE")" "" \
  > "$test_env_root/log-failure.out" 2>&1 && { echo 'FAIL: needs-info reported success without its scheduler log line' >&2; exit 1; }
jq -e '.state == "needs-triage"' "$AGENT_HOME/state/88001.json" >/dev/null || { echo 'FAIL: log failure changed the original issue state' >&2; exit 1; }
jq -e 'any(.labels[]; .name == "needs-triage") and all(.labels[]; .name != "needs-info")' "$GH_ISSUE_FILE" >/dev/null || { echo 'FAIL: log failure changed the original issue label' >&2; exit 1; }
grep -Fq 'could not create scheduler log directory for #88001 (rule=log-unavailable)' "$test_env_root/log-failure.out" || { echo 'FAIL: log failure was not reported with issue and rule' >&2; exit 1; }
printf 'ok - scheduler log failure is reported before the needs-info transition\n'
: > "$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
issue_needs_info_transition 88001 log-unavailable \
  'The required scheduler log path is unavailable for this transition check.' \
  'Keep the issue in its current stage until scheduler logging works.' . "$(cat "$GH_ISSUE_FILE")" ""
jq -e '.state == "needs-info"' "$AGENT_HOME/state/88001.json" >/dev/null || { echo 'FAIL: successful log retry did not enter needs-info' >&2; exit 1; }
jq -e '(.comments | length) == 1' "$GH_ISSUE_FILE" >/dev/null || { echo 'FAIL: retry after log failure duplicated the question comment' >&2; exit 1; }
grep -Fq 'needs-info-attempt issue=#88001 rule=log-unavailable' "$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log" || { echo 'FAIL: successful log retry omitted issue and rule' >&2; exit 1; }
printf 'ok - retry after log failure reuses the exact question comment\n'

rm -f "$AGENT_HOME/state/88001.json"
jq -n '{number:88001,state:"OPEN",labels:[{name:"ready-for-agent"},{name:"pipeline-system"}]}' > "$GH_ISSUE_FILE"
MAC_AUTOPILOT_RUNTIME_DIR="$bad_runtime_dir" issue_needs_info_transition 88001 m5-live-event-missing \
  'The pipeline-system acceptance block is missing its registered live-event item.' \
  'Add the acceptance item and mechanism before it enters ready-for-agent.' . "$(cat "$GH_ISSUE_FILE")" "" \
  > "$test_env_root/untracked-log-failure.out" 2>&1 && { echo 'FAIL: untracked M5 entry reported success without its scheduler log line' >&2; exit 1; }
[[ ! -e "$AGENT_HOME/state/88001.json" ]] || { echo 'FAIL: untracked log rollback created a state file' >&2; exit 1; }
jq -e 'all(.labels[]; .name != "needs-info" and .name != "untracked") and any(.labels[]; .name == "pipeline-system") and any(.labels[]; .name == "ready-for-agent")' "$GH_ISSUE_FILE" >/dev/null || { echo 'FAIL: untracked M5 log failure changed the original labels' >&2; exit 1; }
printf 'ok - scheduler log failure leaves an untracked M5 issue and its ready label unchanged\n'
