#!/usr/bin/env bash
# These checks pin the supported path: one stage change through the command
# updates the state file and performs the label write exactly once, a
# disallowed transition exits non-zero and writes nothing, and --dry-run
# writes nothing at all. gh is a PATH stub.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

CLI="$ENGINE_DIR/bin/zf-issue-transition"
GH_LOG="$AGENT_HOME/gh-calls.log"
LIVE_LABELS_DIR="$AGENT_HOME/gh-live-labels"
mkdir -p "$LIVE_LABELS_DIR" "$AGENT_HOME/state"
# Roadmap parent placement (switch roadmap-order) is issue_transition's own
# upstream guard, exercised by its own suites; a fake gh cannot serve the
# roadmap tree, so seed the persistent policy from the engine default with
# that one switch off -- the documented roadmap-disabled deployment mode and
# the subprocess equivalent of the drift suite's roadmap_ensure_issue_parent
# stub. Same version as the default, so lib.sh's policy seeding leaves it.
jq '.switches["roadmap-order"] = false' "$ENGINE_DIR/model-policy.default.json" \
  > "$AGENT_HOME/model-policy.json"
chmod 600 "$AGENT_HOME/model-policy.json"
export ZF_GH_LOG="$GH_LOG" ZF_GH_LIVE_LABELS="$LIVE_LABELS_DIR"
# Every gh call the transition path can make: bulk label snapshots, label
# existence healing, live label reads, the sub-issue parent probe, and the
# one issue edit. Anything else fails the run loudly.
cat > "$test_env_bin/gh" <<'STUB'
#!/usr/bin/env bash
set -u
printf 'gh %s\n' "$*" >> "${ZF_GH_LOG:?}"
if [ "${1:-}" = issue ] && [ "${2:-}" = view ]; then
  case "$*" in
    *"--json comments"*) cat "${ZF_GH_LIVE_LABELS:?}/${3}.comments" 2>/dev/null || printf '{"comments":[]}\n'; exit 0 ;;
    *"--json state"*) cat "${ZF_GH_LIVE_LABELS:?}/${3}.state" 2>/dev/null || printf 'CLOSED\n'; exit 0 ;;
    *"--json title,body,subIssuesSummary"*) cat "${ZF_GH_LIVE_LABELS:?}/${3}.parent" 2>/dev/null || printf '{"title":"fixture leaf","body":"","subIssuesSummary":{"total":0,"completed":0}}\n'; exit 0 ;;
  esac
  cat "${ZF_GH_LIVE_LABELS:?}/${3}.labels" 2>/dev/null || true
  exit 0
fi
if [ "${1:-}" = issue ] && [ "${2:-}" = list ]; then
  # A lagging bulk label snapshot: numbers listed here still show as on-hold.
  case "$*" in *"--label on-hold"*) cat "${ZF_GH_LIVE_LABELS:?}/stale-on-hold" 2>/dev/null || true ;; esac
  exit 0
fi
if [ "${1:-}" = label ] && [ "${2:-}" = list ]; then
  printf '%s\n' needs-triage needs-info ready-for-agent ready-for-human needs-owner checks-blocked duplicate finish-first wontfix needs-advisor needs-recut awaiting-release awaiting-pipeline-sync awaiting-pipeline-health released concluded
  exit 0
fi
if [ "${1:-}" = api ]; then
  api_include=0
  if [[ " $* " == *" --include "* ]]; then api_include=1; fi
  api_json() {
    if [ "$api_include" = 1 ]; then printf 'HTTP/1.1 200 OK\n\n%s\n' "$1"; else printf '%s\n' "$1"; fi
  }
  case "$*" in
    *issues/1274/parent*) api_json '{"number":3228,"state":"open"}'; exit 0 ;;
    *issues/*/parent*) printf 'HTTP/2.0 404 Not Found\n\n{"message":"Not Found"}\n' ; exit 1 ;;
    *issues/5336/sub_issues*) api_json '[{"number":5338,"state":"closed","closed_at":"2026-11-10T00:00:00Z","labels":[]}]'; exit 0 ;;
    *issues/5337/sub_issues*) printf 'fixture sub-issue read failed\n' >&2; exit 1 ;;
    *sub_issues*) api_json '[]'; exit 0 ;;
    */issues/[0-9]*)
      n="${2##*/}"; [ "${ZF_GH_UNREADABLE_ISSUE:-}" != "$n" ] || { printf 'fixture issue read failed\n' >&2; exit 1; }
      st="$(cat "${ZF_GH_LIVE_LABELS:?}/$n.state" 2>/dev/null || echo CLOSED)"
      api_json "$(printf '{"number":%s,"title":"t","body":"","state":"%s","labels":[]}' "$n" "$(printf '%s' "$st" | tr 'A-Z' 'a-z')")"; exit 0 ;;
  esac
  printf 'unexpected gh api call: %s\n' "$*" >&2
  exit 1
fi
if [ "${1:-}" = issue ] && [ "${2:-}" = edit ]; then
  [ "${ZF_GH_FAIL_ISSUE_EDIT:-0}" != 1 ] || exit 1
  exit 0
fi
printf 'unexpected gh call: %s\n' "$*" >&2
exit 1
STUB
chmod +x "$test_env_bin/gh"
: > "$GH_LOG"

fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
live_labels() { printf '%s\n' "$2" > "$LIVE_LABELS_DIR/$1.labels"; }
seed_state() { printf '%s\n' "$2" > "$AGENT_HOME/state/$1.json"; }
edit_count() { grep -c -- "issue edit $1 " "$GH_LOG" || true; }

# A stage change through the command updates the state file and calls the
# label write once.
live_labels 5310 needs-advisor
seed_state 5310 '{"state":"needs-advisor","attempts":0}'
: > "$GH_LOG"
err="$(mktemp)"
if ! out="$(bash "$CLI" 5310 ready-for-agent advisor-admit 2>"$err")"; then
  cat "$err" >&2
  fail 'allowed transition through the command failed'
fi
[ "$out" = 'transition #5310 needs-advisor -> ready-for-agent (reason=advisor-admit)' ] \
  || fail "unexpected success line: $out"
[ "$(jq -r .state "$AGENT_HOME/state/5310.json")" = ready-for-agent ] \
  || fail 'state file was not updated to the target state'
[ "$(jq -r .state_changed_from "$AGENT_HOME/state/5310.json")" = needs-advisor ] \
  || fail 'state file does not record the transition origin'
[ "$(edit_count 5310)" -eq 1 ] || fail "expected exactly one label write, got $(edit_count 5310)"
grep -Fq -- '--add-label ready-for-agent' "$GH_LOG" || fail 'label write misses --add-label ready-for-agent'
grep -Fq -- '--remove-label needs-advisor' "$GH_LOG" || fail 'label write misses --remove-label needs-advisor'
echo 'ok - stage change through the command updates state and writes labels once'

collision_issue=5500
collision_root_state="$AGENT_HOME/state/$collision_issue.json"
collision_scoped_state="$AGENT_HOME/state/zenowangzy__zenoforge/$collision_issue.json"
printf '%s\n' '{"state":"tracker","tracker_parent":true,"recut_children":[4447,4448,4449,4450]}' > "$collision_root_state"
cp "$collision_root_state" "$test_env_root/collision-root-before.json"
live_labels "$collision_issue" needs-triage
if ! ZF_REPO=ZenoWangzy/zenoforge bash "$CLI" "$collision_issue" ready-for-agent zf-launch 2>"$err"; then
  cat "$err" >&2
  fail 'Zenoforge transition read the root tracker state'
fi
cmp "$test_env_root/collision-root-before.json" "$collision_root_state" \
  || fail 'Zenoforge transition changed the root tracker state'
[ "$(jq -r .state "$collision_scoped_state")" = ready-for-agent ] \
  || fail 'Zenoforge transition did not write its repository-scoped state'
echo 'ok - Zenoforge transition leaves root tracker state untouched'

# A transition the table disallows exits non-zero with issue_transition's
# refusal line and writes nothing (state file bytes and label writes).
live_labels 5311 needs-info
seed_state 5311 '{"state":"needs-info","attempts":0}'
before_state="$(cat "$AGENT_HOME/state/5311.json")"
: > "$GH_LOG"
refuse_rc=0
out="$(bash "$CLI" 5311 awaiting-release merged-pr 2>"$err")" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'disallowed transition exited 0'
[ -z "$out" ] || fail "disallowed transition printed stdout: $out"
grep -Fq 'issue_transition: refused #5311 needs-info -> awaiting-release (reason=merged-pr)' "$err" \
  || fail "refusal line missing or malformed: $(cat "$err")"
[ "$(cat "$AGENT_HOME/state/5311.json")" = "$before_state" ] \
  || fail 'refused transition changed the state file'
[ "$(edit_count 5311)" -eq 0 ] || fail 'refused transition wrote labels'
echo 'ok - disallowed transition refuses without writing'

# --dry-run answers from the table and writes nothing: no state change, no gh
# call at all.
live_labels 5312 needs-advisor
seed_state 5312 '{"state":"needs-advisor","attempts":0}'
before_state="$(cat "$AGENT_HOME/state/5312.json")"
: > "$GH_LOG"
if ! out="$(bash "$CLI" --dry-run 5312 ready-for-agent advisor-admit)"; then
  fail 'dry-run of an allowed transition failed'
fi
[ "$out" = 'dry-run: table allows #5312 needs-advisor -> ready-for-agent (reason=advisor-admit)' ] \
  || fail "unexpected dry-run allowed line: $out"
[ "$(cat "$AGENT_HOME/state/5312.json")" = "$before_state" ] || fail 'dry-run changed the state file'
[ ! -s "$GH_LOG" ] || fail "dry-run made gh calls: $(cat "$GH_LOG")"
dry_rc=0
out="$(bash "$CLI" --dry-run 5312 duplicate supervisor-close 2>"$err")" || dry_rc=$?
[ "$dry_rc" -ne 0 ] || fail 'dry-run of a disallowed transition exited 0'
grep -Fq 'dry-run: table refuses #5312 needs-advisor -> duplicate (reason=supervisor-close)' "$err" \
  || fail "unexpected dry-run refusal line: $(cat "$err")"
[ "$(cat "$AGENT_HOME/state/5312.json")" = "$before_state" ] || fail 'dry-run refusal changed the state file'
[ ! -s "$GH_LOG" ] || fail "dry-run refusal made gh calls: $(cat "$GH_LOG")"
echo 'ok - dry-run reports the table answer without writing'

# Task state follows the same stage choke point and restores its prior bytes
# when the GitHub label write fails.
live_labels 5410 needs-triage
seed_state 5410 '{"state":"needs-triage","goal":"ship the fixture","done_when":"merged","owner_id":"worker-triage"}'
# Triage routes the issue to an agent; stored implement success, advisor review, and merged evidence
# then exercise the same transition choke point through release and conclusion.
bash "$CLI" 5410 ready-for-agent triage-complete >/dev/null
jq '.run.implement_started_at="2026-11-19T00:00:00Z" | .unit_results.implement={result:"success",exit_status:0} | .model_policy={unit:"implement",step:"work"}' \
  "$AGENT_HOME/state/5410.json" > "$AGENT_HOME/state/5410.json.tmp"
mv "$AGENT_HOME/state/5410.json.tmp" "$AGENT_HOME/state/5410.json"
bash "$CLI" 5410 needs-advisor advisor-route >/dev/null
jq '.advisor_decision="admit after review" | .advisor_ruled_at="2026-11-19T00:00:00Z"' \
  "$AGENT_HOME/state/5410.json" > "$AGENT_HOME/state/5410.json.tmp"
mv "$AGENT_HOME/state/5410.json.tmp" "$AGENT_HOME/state/5410.json"
bash "$CLI" 5410 ready-for-agent advisor-admission >/dev/null
jq '.run.outcome="merged" | .run.evidence.pr_number=77 | .deploy_state="pending"' \
  "$AGENT_HOME/state/5410.json" > "$AGENT_HOME/state/5410.json.tmp"
mv "$AGENT_HOME/state/5410.json.tmp" "$AGENT_HOME/state/5410.json"
bash "$CLI" 5410 awaiting-release merged-pr >/dev/null
bash "$CLI" 5410 concluded conclude:deployed >/dev/null
task_dir="$AGENT_HOME/task-state/issue-5410"
jq -e '.stage == "concluded" and .owner == "worker-triage"' "$task_dir/task.json" >/dev/null \
  || fail 'triage, implement, review and merge did not leave one current task at the final stage'
[ "$(grep -c '^task.json$' < <(ls "$task_dir"))" -eq 1 ] || fail 'expected one task record for the issue'
jq -se 'length == 1 and .[0].record_type == "decision" and .[0].decision == "admit after review" and .[0].by == "advisor"' \
  "$task_dir/events.jsonl" >/dev/null || fail 'stored advisor ruling was not recorded once'
echo 'ok - issue stage changes keep one current task and record the advisor ruling'

live_labels 5413 needs-advisor
seed_state 5413 '{"state":"needs-advisor","advisor_decision":"admit with safeguards","guard_reason":"required checks remain enabled"}'
bash "$CLI" 5413 ready-for-agent guarded-admission >/dev/null
jq -se 'length == 1 and .[0].record_type == "decision" and .[0].decision == "admit with safeguards" and .[0].by == "advisor" and .[0].why == "required checks remain enabled"' \
  "$AGENT_HOME/task-state/issue-5413/events.jsonl" >/dev/null || fail 'guarded advisor ruling was not recorded'
echo 'ok - guarded advisor admission records the stored ruling'

live_labels 5411 needs-triage
seed_state 5411 '{"state":"needs-triage"}'
bash "$CLI" 5411 on-hold hold-applied >/dev/null
jq -se 'length == 1 and .[0].record_type == "handoff" and .[0].from == "issue-5411" and .[0].to == "hold"' \
  "$AGENT_HOME/task-state/issue-5411/events.jsonl" >/dev/null \
  || fail 'a held issue did not append a handoff record'

live_labels 5412 needs-triage
seed_state 5412 '{"state":"needs-triage"}'
fail_rc=0
ZF_GH_FAIL_ISSUE_EDIT=1 bash "$CLI" 5412 ready-for-agent triage-complete >/dev/null 2>&1 || fail_rc=$?
[ "$fail_rc" -ne 0 ] || fail 'failed GitHub label write unexpectedly succeeded'
[ "$(jq -r .state "$AGENT_HOME/state/5412.json")" = needs-triage ] || fail 'failed GitHub write did not restore the issue snapshot'
[ ! -e "$AGENT_HOME/task-state/issue-5412/task.json" ] || fail 'failed GitHub write left a task record behind'
[ ! -e "$AGENT_HOME/task-state/issue-5412/events.jsonl" ] || fail 'failed GitHub write left task events behind'
echo 'ok - failed GitHub label writes roll task records and events back'

# #352: a label-only hold (no state record) cannot be released by an ordinary
# reason, but `bare-hold-release:<why>` clears the label and moves the issue in
# one write. A state that records a hold keeps its own release reasons.
live_labels 5320 on-hold
printf '5320\n5321\n' > "$LIVE_LABELS_DIR/stale-on-hold"
: > "$GH_LOG"
refuse_rc=0
bash "$CLI" 5320 needs-triage supervisor-batch >/dev/null 2>"$err" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'ordinary reason moved a bare-held issue'
grep -Fq 'issue_transition: refused held #5320 untracked -> needs-triage' "$err" \
  || fail "bare-hold refusal line missing: $(cat "$err")"
[ "$(edit_count 5320)" -eq 0 ] || fail 'refused bare-hold transition wrote labels'
if ! out="$(bash "$CLI" 5320 needs-triage bare-hold-release:prod-anomaly-batch 2>"$err")"; then
  cat "$err" >&2
  fail 'bare-hold-release failed'
fi
[ "$out" = 'transition #5320 untracked -> needs-triage (reason=bare-hold-release:prod-anomaly-batch)' ] \
  || fail "unexpected bare-hold success line: $out"
[ "$(edit_count 5320)" -eq 1 ] || fail "expected one label write, got $(edit_count 5320)"
grep -Fq -- '--remove-label on-hold' "$GH_LOG" || fail 'bare-hold release did not remove the on-hold label'
grep -Fq -- '--add-label needs-triage' "$GH_LOG" || fail 'bare-hold release did not add needs-triage'
[ "$(jq -r .state "$AGENT_HOME/state/5320.json")" = needs-triage ] || fail 'bare-hold release left the wrong state'
refuse_rc=0
bash "$CLI" 5320 needs-triage 'bare-hold-release:' >/dev/null 2>"$err" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'bare-hold-release without a reason text was accepted'
live_labels 5321 on-hold
seed_state 5321 '{"state":"needs-info","hold":{"kind":"owner"}}'
refuse_rc=0
bash "$CLI" 5321 needs-triage bare-hold-release:no-record >/dev/null 2>"$err" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'bare-hold-release moved a tracked hold'
grep -Fq 'refused bare-hold-release for #5321' "$err" || fail "tracked-hold refusal line missing: $(cat "$err")"
# A hold whose local state file is missing but whose durable record sits in the
# issue comments is a tracked hold: hold_restore can bring it back, so the bare
# release is refused and the label stays.
live_labels 5324 on-hold
record='{"holder":"supervisor","release_condition":"owner answers","expires_at":"2099-01-01T00:00:00Z","stage_before":"needs-info","kind":"owner"}'
jq -n --arg b "<!-- vecta-hold-record-v1 issue=5324 record=$(printf '%s' "$record" | base64 -w0) -->" \
  '{comments:[{body:$b}]}' > "$LIVE_LABELS_DIR/5324.comments"
rm -f "$AGENT_HOME/state/5324.json"
: > "$GH_LOG"
refuse_rc=0
bash "$CLI" 5324 needs-triage bare-hold-release:no-state-file >/dev/null 2>"$err" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'bare-hold-release moved a hold recorded only in issue comments'
grep -Fq 'refused bare-hold-release for #5324' "$err" || fail "comment-record refusal line missing: $(cat "$err")"
[ "$(edit_count 5324)" -eq 0 ] || fail 'refused comment-record release wrote labels'
rm -f "$LIVE_LABELS_DIR/stale-on-hold"
echo 'ok - bare on-hold label is released by one reasoned command'

# #352: the bulk on-hold snapshot still lists an issue whose label was just
# removed; the live read of that one issue decides, so the move is not refused.
live_labels 5322 needs-info
seed_state 5322 '{"state":"needs-info","attempts":0}'
printf '5322\n' > "$LIVE_LABELS_DIR/stale-on-hold"
: > "$GH_LOG"
if ! out="$(bash "$CLI" 5322 needs-triage supervisor-batch 2>"$err")"; then
  cat "$err" >&2
  fail 'a lagging on-hold snapshot refused a live-unheld issue'
fi
[ "$(edit_count 5322)" -eq 1 ] || fail "lagging snapshot: expected one label write, got $(edit_count 5322)"
live_labels 5323 $'needs-info\non-hold'
seed_state 5323 '{"state":"needs-info","attempts":0}'
printf '5323\n' > "$LIVE_LABELS_DIR/stale-on-hold"
refuse_rc=0
bash "$CLI" 5323 needs-triage supervisor-batch >/dev/null 2>"$err" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'a live-held issue was moved'
rm -f "$LIVE_LABELS_DIR/stale-on-hold"
echo 'ok - a lagging on-hold snapshot does not refuse a live-unheld issue'

live_labels 1271 tracker
seed_state 1271 '{"state":"tracker","recut_children":[7069]}'
printf 'CLOSED\n' > "$LIVE_LABELS_DIR/7069.state"
: > "$GH_LOG"
if ! out="$(bash "$CLI" 1271 ready-for-agent pipeline-requeue 2>"$err")"; then
  cat "$err" >&2
  fail 'a tracker with only closed recorded children could not return to ready-for-agent'
fi
[ "$out" = 'transition #1271 tracker -> ready-for-agent (reason=pipeline-requeue)' ] \
  || fail "unexpected stale tracker transition line: $out"
grep -Fq 'issue_transition: cleared stale tracker_parent on #1271' "$err" \
  || fail "stale tracker clear line missing: $(cat "$err")"
[ "$(jq -r '.state' "$AGENT_HOME/state/1271.json")" = ready-for-agent ] \
  || fail 'closed-child tracker did not reach ready-for-agent'

live_labels 1272 tracker
seed_state 1272 '{"state":"tracker","recut_children":[7072]}'
printf 'OPEN\n' > "$LIVE_LABELS_DIR/7072.state"
: > "$GH_LOG"
refuse_rc=0
bash "$CLI" 1272 ready-for-agent pipeline-requeue >/dev/null 2>"$err" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'a tracker with an open recorded child reached ready-for-agent'
grep -Fq 'issue_transition: refused tracker parent #1272 -> active state ready-for-agent' "$err" \
  || fail "open-child tracker refusal line missing: $(cat "$err")"
[ "$(jq -r '.state' "$AGENT_HOME/state/1272.json")" = tracker ] \
  || fail 'open-child tracker state changed after refusal'
[ "$(edit_count 1272)" -eq 0 ] || fail 'open-child tracker refusal wrote labels'

live_labels 1273 tracker
seed_state 1273 '{"state":"tracker","recut_children":[7073]}'
: > "$GH_LOG"
refuse_rc=0
ZF_GH_UNREADABLE_ISSUE=7073 bash "$CLI" 1273 ready-for-agent pipeline-requeue >/dev/null 2>"$err" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'a tracker with an unreadable recorded child reached ready-for-agent'
grep -Fq 'issue_transition: refused tracker parent #1273 -> active state ready-for-agent' "$err" \
  || fail "unreadable-child tracker refusal line missing: $(cat "$err")"
[ "$(jq -r '.state' "$AGENT_HOME/state/1273.json")" = tracker ] \
  || fail 'unreadable-child tracker state changed after refusal'
[ "$(edit_count 1273)" -eq 0 ] || fail 'unreadable-child tracker refusal wrote labels'
echo 'ok - stale trackers return to work only after every child is verified closed'

live_labels 1274 tracker
seed_state 1274 '{"state":"tracker","tracker_parent":true,"recut_children":[7074]}'
: > "$GH_LOG"
if ! out="$(ZF_GH_UNREADABLE_ISSUE=7074 bash "$CLI" 1274 ready-for-agent pipeline-requeue 2>"$err")"; then
  cat "$err" >&2
  fail 'a child issue with no native sub-issues stayed parked for an unreadable stale recut child'
fi
[ "$out" = 'transition #1274 tracker -> ready-for-agent (reason=pipeline-requeue)' ] \
  || fail "unexpected child-of-epic transition line: $out"
grep -Fq 'issue_transition: cleared stale tracker_parent on #1274' "$err" \
  || fail "stale child tracker clear line missing: $(cat "$err")"
grep -Fq 'issues/1274/parent' "$GH_LOG" \
  || fail 'transition did not verify the issue parent through the native parent endpoint'
[ "$(jq -r '.state' "$AGENT_HOME/state/1274.json")" = ready-for-agent ] \
  || fail 'child of an epic did not leave tracker state'
echo 'ok - an epic child with no native sub-issues is not kept as a tracker by stale recut state'

# A state=tracker leaf can return to triage or dispatch, and a merged leaf can
# enter release state. The same transition guard keeps a tracker with an open
# recut child out of active lanes.
for issue in 5330 5331 5332 5334; do
  live_labels "$issue" tracker
  seed_state "$issue" '{"state":"tracker","tracker_parent":true,"recut_children":[]}'
done
: > "$GH_LOG"
if ! out="$(bash "$CLI" 5330 needs-triage supervisor-batch 2>"$err")"; then
  cat "$err" >&2
  fail 'childless tracker could not return to needs-triage'
fi
[ "$out" = 'transition #5330 tracker -> needs-triage (reason=supervisor-batch)' ] \
  || fail "unexpected childless tracker triage line: $out"
[ "$(jq -r '.state' "$AGENT_HOME/state/5330.json")" = needs-triage ] \
  || fail 'childless tracker did not leave tracker for needs-triage'
[ "$(jq -r '.tracker_parent // false' "$AGENT_HOME/state/5330.json")" = false ] \
  || fail 'childless tracker kept its parent flag after triage transition'
grep -Fq -- '--remove-label tracker' "$GH_LOG" || fail 'triage transition did not remove the tracker label'

: > "$GH_LOG"
seed_state 5331 '{"state":"tracker","tracker_parent":true,"recut_children":[],"run":{"outcome":"merged","evidence":{"pr_number":"5331"}},"deploy_state":"pending"}'
if ! out="$(bash "$CLI" 5331 awaiting-release merged-pr 2>"$err")"; then
  cat "$err" >&2
  fail 'childless tracker could not enter awaiting-release'
fi
[ "$out" = 'transition #5331 tracker -> awaiting-release (reason=merged-pr)' ] \
  || fail "unexpected childless tracker release line: $out"
[ "$(jq -r '.state' "$AGENT_HOME/state/5331.json")" = awaiting-release ] \
  || fail 'childless tracker did not enter awaiting-release'
[ "$(jq -r '.tracker_parent // false' "$AGENT_HOME/state/5331.json")" = false ] \
  || fail 'childless tracker kept its parent flag after release transition'
grep -Fq -- '--remove-label tracker' "$GH_LOG" || fail 'release transition did not remove the tracker label'
grep -Fq -- '--add-label awaiting-release' "$GH_LOG" || fail 'release transition did not add the awaiting-release label'

live_labels 5336 tracker
seed_state 5336 '{"state":"tracker","tracker_parent":true,"recut_children":[]}'
: > "$GH_LOG"
if ! out="$(bash "$CLI" 5336 ready-for-agent pipeline-requeue 2>"$err")"; then
  cat "$err" >&2
  fail 'a tracker with only a closed native sub-issue could not return to ready-for-agent'
fi
[ "$out" = 'transition #5336 tracker -> ready-for-agent (reason=pipeline-requeue)' ] \
  || fail "unexpected closed native sub-issue transition line: $out"
[ "$(jq -r '.state' "$AGENT_HOME/state/5336.json")" = ready-for-agent ] \
  || fail 'closed native sub-issue tracker did not reach ready-for-agent'
[ "$(edit_count 5336)" -eq 1 ] || fail 'closed native sub-issue transition did not write labels'

live_labels 5332 tracker
seed_state 5332 '{"state":"tracker","tracker_parent":true,"recut_children":[5335],"run":{"outcome":"merged","evidence":{"pr_number":"5332"}},"deploy_state":"pending"}'
printf 'CLOSED\n' > "$LIVE_LABELS_DIR/5335.state"
: > "$GH_LOG"
if ! out="$(bash "$CLI" 5332 awaiting-release merged-pr 2>"$err")"; then
  cat "$err" >&2
  fail 'closed-child tracker could not enter awaiting-release'
fi
[ "$out" = 'transition #5332 tracker -> awaiting-release (reason=merged-pr)' ] \
  || fail "unexpected closed-child tracker release line: $out"
[ "$(jq -r '.state' "$AGENT_HOME/state/5332.json")" = awaiting-release ] \
  || fail 'closed-child tracker did not enter awaiting-release'
[ "$(jq -r '.tracker_parent // false' "$AGENT_HOME/state/5332.json")" = false ] \
  || fail 'closed-child tracker kept the tracker parent flag after release transition'
[ "$(edit_count 5332)" -eq 1 ] || fail 'closed-child tracker transition did not write labels'

live_labels 5334 tracker
seed_state 5334 '{"state":"tracker","tracker_parent":true,"recut_children":[5335]}'
printf 'OPEN\n' > "$LIVE_LABELS_DIR/5335.state"
: > "$GH_LOG"
refuse_rc=0
bash "$CLI" 5334 needs-triage supervisor-batch >/dev/null 2>"$err" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'tracker with an open recut child left tracker'
grep -Fq 'issue_transition: refused tracker parent #5334 -> active state needs-triage' "$err" \
  || fail "open-child tracker refusal line missing: $(cat "$err")"
[ "$(jq -r '.state' "$AGENT_HOME/state/5334.json")" = tracker ] \
  || fail 'open-child tracker state changed after refusal'
[ "$(edit_count 5334)" -eq 0 ] || fail 'open-child tracker refusal wrote labels'
echo 'ok - trackers with verified-closed children return to work, while open-child trackers stay parked'

live_labels 5337 tracker
seed_state 5337 '{"state":"tracker","tracker_parent":true,"recut_children":[]}'
: > "$GH_LOG"
refuse_rc=0
bash "$CLI" 5337 ready-for-agent pipeline-requeue >/dev/null 2>"$err" || refuse_rc=$?
[ "$refuse_rc" -ne 0 ] || fail 'tracker with an unavailable native sub-issue read re-entered ready-for-agent'
grep -Fq 'issue_transition: refused tracker parent #5337 -> active state ready-for-agent' "$err" \
  || fail "unavailable native sub-issue refusal line missing: $(cat "$err")"
[ "$(jq -r '.state' "$AGENT_HOME/state/5337.json")" = tracker ] \
  || fail 'unavailable native sub-issue tracker state changed after refusal'
[ "$(edit_count 5337)" -eq 0 ] || fail 'unavailable native sub-issue refusal wrote labels'
echo 'ok - an unavailable native sub-issue read keeps its tracker parent parked'
echo 'ok - all zf-issue-transition checks passed'
