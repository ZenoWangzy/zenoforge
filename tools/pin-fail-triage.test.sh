#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../engine" && pwd -P)/test-env.sh"
repo=$MODEL_POLICY_TEST_REPO
script=$repo/tools/pin-fail-triage.sh
tmp=$(mktemp -d "$TMPDIR/pin-fail-triage-test.XXXXXX")
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
if [[ "$1 $2" == 'pr list' ]]; then
  [[ ${PR_FAIL:-0} != 1 ]] || exit 1
  is_head_lookup=0
  for arg in "$@"; do [[ $arg != --head ]] || is_head_lookup=1; done
  if ((is_head_lookup)); then
    [[ ! -f $PR_FIXTURE ]] || cat "$PR_FIXTURE"
  elif [[ -f $PR_CLAIM_FIXTURE ]]; then
    cat "$PR_CLAIM_FIXTURE"
  fi
  exit 0
fi
if [[ "$1 $2" == 'pr create' ]]; then
  title='' base='' head='' body_file=''
  while (($#)); do
    case $1 in
      --title) title=$2; shift 2 ;;
      --base) base=$2; shift 2 ;;
      --head) head=$2; shift 2 ;;
      --body-file) body_file=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  number=77
  body=$(<"$body_file")
  jq -cn --arg number "$number" --arg title "$title" --arg base "$base" --arg head "$head" --arg body "$body" \
    '{number:$number,title:$title,base:$base,head:$head,body:$body}' > "$PR_CREATED"
  printf '%s\n' "$number" > "$PR_FIXTURE"
  jq -cn --argjson number "$number" --arg head "$head" '[{number:$number,headRefName:$head}]' > "$PR_CLAIM_FIXTURE"
  printf 'https://github.com/test/zenoforge/pull/%s\n' "$number"
  exit 0
fi
if [[ "$1 $2" == 'run view' ]]; then
  run_id=$3 want_json=0
  for arg in "$@"; do [[ $arg != --json ]] || want_json=1; done
  if ((want_json)); then
    jobs='[{"name":"engine-tests / fixture","conclusion":"failure"}]'
    [[ ${MISSING_FAILURE_DETAILS:-0} != 1 ]] || jobs='[]'
    jq -cn --arg url "$FAILURE_RUN_URL" --arg sha "$FAILURE_SHA" --arg check "$FAILURE_WORKFLOW" --argjson jobs "$jobs" \
      '{url:$url,headSha:$sha,conclusion:"failure",name:$check,jobs:$jobs}'
  elif [[ -f $RUN_LOGS/$run_id ]]; then
    cat "$RUN_LOGS/$run_id"
  fi
  exit 0
fi
exit 1
GH
chmod +x "$tmp/bin/gh"
real_date=$(command -v date)
export ZF_PIN_FAIL_TEST_REAL_DATE=$real_date
cat > "$tmp/bin/date" <<'DATE'
#!/usr/bin/env bash
if [[ ${1:-} == -u && ${2:-} == +%Y-%m-%d && -n ${ZF_PIN_FAIL_TEST_DAY:-} ]]; then
  printf '%s\n' "$ZF_PIN_FAIL_TEST_DAY"
  exit 0
fi
exec "$ZF_PIN_FAIL_TEST_REAL_DATE" "$@"
DATE
chmod +x "$tmp/bin/date"
export PATH="$tmp/bin:$PATH"
fail() { echo "pin-fail-triage.test.sh: $*" >&2; exit 1; }
case_dir() {
  local d=$tmp/$1
  mkdir -p "$d"
  git init -q --bare "$d/engine-origin.git"
  git clone -q "$d/engine-origin.git" "$d/engine" 2>/dev/null
  git -C "$d/engine" checkout -q -b main
  engine=$d/engine bare=$d/engine-origin.git
  export ZF_AUTO_PIN_HOME=$d/home ZF_MAIN_RED_REVERT_HOME=$d/home ZF_ALERTS_FILE=$d/alerts
  export ZF_STATE_HOME=$d/state AGENT_HOME=$d/agent
  export CANDIDATE_CALLS=$d/candidate-calls PR_FIXTURE=$d/pr PR_CLAIM_FIXTURE=$d/pr-claim.json PR_CREATED=$d/pr-created.json PR_FAIL=0 FAIL_SHA='' FAIL_RC=1
  mkdir -p "$ZF_AUTO_PIN_HOME" "$ZF_STATE_HOME" "$engine/tools" "$engine/engine" "$d/run-logs"
  export RUN_LOGS=$d/run-logs
  : > "$CANDIDATE_CALLS"
  cp "$repo/tools/main-red-revert.sh" "$engine/tools/main-red-revert.sh"
  cp -R "$repo/engine/lib.d" "$engine/engine/lib.d"
  cp "$repo/engine/engine-pin.sh" "$engine/engine/engine-pin.sh"
  g=$(put base base baseline)
  mkdir -p "$AGENT_HOME/engine-versions/$g/engine"
  printf 'zenoforge_sha=%s\n' "$g" > "$AGENT_HOME/engine-versions/$g/BUILD-INFO"
  ln -s "engine-versions/$g/engine" "$AGENT_HOME/engine-live"
  printf '%s\n' "$g" > "$ZF_STATE_HOME/engine-pin"
  {
    cat <<'PIN'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$CANDIDATE_CALLS"
if [[ $1 == "$FAIL_SHA" ]]; then
  [[ ${FAIL_SILENT:-0} == 1 ]] || printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=engine check failed\n' "$1" "$ACTIVE_SHA" >&2
  exit "$FAIL_RC"
fi
exit 0
PIN
    cat "$repo/tools/pin-vecta.sh"
  } > "$engine/tools/pin-vecta.sh"
  chmod +x "$engine/tools/pin-vecta.sh"
  export ACTIVE_SHA=$g PRODUCT_CHECK_CALLS=$d/product-check-calls
  log=$d/pin.log
  printf 'pin-vecta: refusing pin selected sha=failed active sha=%s reason=build_status=1 check_status=1 preflight_status=1\n' "$g" > "$log"
}
put() {
  printf '%s\n' "$2" > "$engine/$1"
  git -C "$engine" add -- "$1"
  git -C "$engine" commit -qm "$3"
  git -C "$engine" push -q origin HEAD:main
  git -C "$engine" rev-parse HEAD
}
run_triage() {
  local workflow=${2:-engine-tests}
  printf '%s\n' "$g" > "$ZF_STATE_HOME/engine-pin"
  printf 'PIN-ON-RED sha=%s workflow=%s run=https://github.com/test/zenoforge/actions/runs/701 incident=zf_main_ci_scan\n' "$h" "$workflow" >> "$log"
  if [[ ${MISSING_FAILURE_DETAILS:-0} == 1 ]]; then
    rm -f "$RUN_LOGS/701"
  else
    if [[ $workflow == cli-tests ]]; then
      printf 'FAIL tools/cli.test.sh rc=1\n' > "$RUN_LOGS/701"
    else
      printf 'FAIL engine/mac-autopilot/main-red-bisect.test.sh rc=1\n' > "$RUN_LOGS/701"
    fi
  fi
  export FAILURE_SHA=$h FAILURE_RUN_ID=701 FAILURE_WORKFLOW=$workflow FAILURE_RUN_URL=https://github.com/test/zenoforge/actions/runs/701
  bash "$script" "$engine" "$h" "$log" "${1:-1}" > "$tmp/out" 2>&1 || :
}
alert_has() { [[ -f $ZF_ALERTS_FILE ]] && grep -q " $1 " "$ZF_ALERTS_FILE"; }
alert_count_is() { [[ $(wc -l < "$ZF_ALERTS_FILE") -eq $1 ]]; }
head_is() { [[ $(git -C "$bare" rev-parse main) == "$1" ]]; }
revert_ref() { git -C "$bare" for-each-ref --format='%(refname:short)' 'refs/heads/agent/main-red-revert-*' | head -1; }
revert_pr_is_open() {
  jq -e --arg head "$(revert_ref)" '.base == "main" and .head == $head and (.body | contains("## prior-art"))' "$PR_CREATED" >/dev/null 2>&1
}

case_dir single
h=$(put base bad 'break pin')
export MISSING_FAILURE_DETAILS=1
run_triage
head_is "$h" || fail 'candidate was reverted without a failed job or suite'
[[ -z $(revert_ref) ]] || fail 'revert branch was pushed without a failed job or suite'
[[ ! -e "$log.pin-fail-triaged" ]] || fail 'unavailable failure context left the triage marker set'
grep -Fq 'failed check details unavailable for engine-tests run 701; no revert' "$tmp/out" \
  || fail 'missing failure context was not reported'
unset MISSING_FAILURE_DETAILS
cat >"$engine/tools/main-red-revert.sh" <<'REVERT'
#!/usr/bin/env bash
printf 'MAIN-RED-FAILURE-CONTEXT\t%s\t%s\t%s\n' "$FAILURE_WORKFLOW" "$FAILURE_RUN_URL" 'engine-tests / fixture'
exit 1
REVERT
run_triage
grep -Fq 'failed check engine-tests; run https://github.com/test/zenoforge/actions/runs/701; failed job/suite engine-tests / fixture' "$ZF_ALERTS_FILE" \
  || fail 'fallback alert omitted context verified by main-red'
head_is "$h" || fail 'fallback after validation reverted the candidate'
cp "$repo/tools/main-red-revert.sh" "$engine/tools/main-red-revert.sh"
rm -f "$log.pin-fail-triaged"
run_triage
alert_has PIN-FAIL-AUTO-REVERT || { cat "$tmp/out" >&2; fail 'single engine failure was not reverted'; }
head_is "$h" || fail 'single candidate was reverted directly on main'
[[ $(git -C "$bare" show "$(revert_ref):base") == base ]] || fail 'revert PR branch does not revert the candidate'
git -C "$bare" log -1 --format=%B "$(revert_ref)" | grep -q "$g" || fail 'revert message omitted pinned commit'
revert_pr_is_open || fail 'single candidate revert PR was not opened against main'
grep -Fq "head=$h pinned=$g" "$ZF_ALERTS_FILE" || fail 'revert alert omitted full failed and active SHAs'
grep -Fq 'failed check engine-tests; run https://github.com/test/zenoforge/actions/runs/701; failed job/suite engine/mac-autopilot/main-red-bisect.test.sh' "$ZF_ALERTS_FILE" \
  || fail 'revert alert omitted the verified failure context'
[[ ! -e $PRODUCT_CHECK_CALLS ]] || fail 'pin triage ran a product integration check'
[[ ! -e "$AGENT_HOME/checkout" ]] || fail 'pin triage created a target checkout'

case_dir cli_workflow
h=$(put base bad 'break CLI tests')
run_triage 1 cli-tests
alert_has PIN-FAIL-AUTO-REVERT || fail 'CLI workflow failure was not attributed'
grep -Fq 'failed check cli-tests; run https://github.com/test/zenoforge/actions/runs/701; failed job/suite tools/cli.test.sh' "$ZF_ALERTS_FILE" \
  || fail 'pin triage did not preserve CLI workflow context'
jq -e --arg url 'https://github.com/test/zenoforge/actions/runs/701' --arg suite 'tools/cli.test.sh' \
  '.body | contains($url) and contains($suite) and contains("Failed check: cli-tests")' "$PR_CREATED" >/dev/null \
  || fail 'CLI failure context was not recorded in the revert PR body'

case_dir no_marker
h=$(put base bad 'break pin')
h2=$(put second bad 'another failed head')
export ZF_PIN_FAIL_TEST_DAY=2026-12-07
printf '%s\n' "$g" > "$ZF_STATE_HOME/engine-pin"
for missing_head in "$h" "$h2"; do
  output=$tmp/no-marker-$missing_head
  bash "$script" "$engine" "$missing_head" "$log" 1 > "$output" 2>&1 || fail 'missing marker was not deferred'
  grep -Fq "PIN-FAIL-REVERT-DEFERRED sha=$missing_head reason=no-matching-failed-check-run" "$output" \
    || fail 'missing marker deferral was not reported to stdout'
done
alert_has PIN-FAIL-REVERT-DEFERRED || fail 'missing marker deferral did not alert'
alert_count_is 1 || fail 'missing marker alert repeated for another head on the same pin and day'
export ZF_PIN_FAIL_TEST_DAY=2026-12-08
bash "$script" "$engine" "$h2" "$log" 1 > "$tmp/no-marker-next-day" 2>&1 || fail 'missing marker was not deferred on the next day'
alert_count_is 2 || fail 'missing marker did not alert again on the next day'
printf '%s\n' "$h" > "$ZF_STATE_HOME/engine-pin"
mkdir -p "$AGENT_HOME/engine-versions/$h/engine"
printf 'zenoforge_sha=%s\n' "$h" > "$AGENT_HOME/engine-versions/$h/BUILD-INFO"
ln -sfn "engine-versions/$h/engine" "$AGENT_HOME/engine-live"
bash "$script" "$engine" "$h2" "$log" 1 > "$tmp/no-marker-next-pin" 2>&1 || fail 'missing marker was not deferred for a new pin'
alert_count_is 3 || fail 'missing marker did not alert for a different pin on the same day'

case_dir override
h=$(put base bad 'break override')
printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=override three-way merge conflicts\n' "$h" "$g" > "$log"
run_triage
alert_has PIN-FAIL-AUTO-REVERT || fail 'engine override refusal did not select its culprit'
head_is "$h" || fail 'override conflict culprit was reverted directly on main'
[[ $(git -C "$bare" show "$(revert_ref):base") == base ]] || fail 'override revert PR branch does not restore the base'

case_dir product_gate
h=$(put base bad 'product integration failure')
printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=vecta_gate_status=1\n' "$h" "$g" > "$log"
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'product integration failure was attributed to engine selection'
head_is "$h" || fail 'product integration failure reverted engine main'
[[ ! -e $PRODUCT_CHECK_CALLS ]] || fail 'pin triage ran a product integration check'

case_dir multiple
first=$(put first one 'first change')
second=$(put second two 'second change')
h=$(put third three 'third change')
export FAIL_SHA=$second
run_triage
alert_has PIN-FAIL-AUTO-REVERT || fail 'multiple candidates did not revert the failed engine commit'
head_is "$h" || fail 'multiple-candidate attribution changed main'
[[ $(git -C "$bare" show "$(revert_ref):first") == one ]] || fail 'revert PR branch changed the earlier candidate'
! git -C "$bare" cat-file -e "$(revert_ref):second" 2>/dev/null || fail 'the selected candidate remains on the revert PR branch'
revert_pr_is_open || fail 'multiple-candidate revert PR was not opened against main'
[[ $(cat "$CANDIDATE_CALLS") == "$first"$'\n'"$second" ]] || fail 'candidates were not tested oldest first'

case_dir cap
for i in 1 2 3 4 5 6; do h=$(put "file$i" "$i" "change $i"); done
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'more than five candidates did not alert'
[[ ! -s $CANDIDATE_CALLS ]] || fail 'more than five candidates ran dry pins'
head_is "$h" || fail 'more than five candidates pushed a revert'

case_dir unavailable
first=$(put first one 'first change')
h=$(put second two 'second change')
export FAIL_SHA=$first FAIL_RC=2
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'candidate setup refusal did not stop attribution'
head_is "$h" || fail 'candidate setup refusal pushed a revert'

case_dir preflight
h=$(put base bad 'preflight only')
printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=preflight_status=1\n' "$h" "$g" > "$log"
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'preflight-only failure selected a culprit'
head_is "$h" || fail 'preflight-only failure pushed a revert'

case_dir claim
h=$(put base bad 'break pin')
printf '%s fixer %s\n' "${h:0:7}" "$(date +%s)" > "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run_triage
alert_has PIN-FAIL-FIX-IN-PROGRESS || fail 'claim did not hold revert'
head_is "$h" || fail 'claim still pushed a revert'
(cd "$engine" && bash tools/main-red-revert.sh --culprit "$h" --reason 'pin build failed' --last-pinned "$g" --failed-head "$h") \
  > "$tmp/repeat" 2>&1
[[ $(wc -l < "$ZF_ALERTS_FILE") == 1 ]] || fail 'same culprit got a second decision'

case_dir excluded
h=$(put base bad 'break pin')
for reason in 'rate limit' 'add this row' 'proposed host config row' 'source checkout has changes' \
  'could not read zenoforge main CI runs' 'result=land-failed'; do
  printf '%s\n' "$reason" > "$log"
  run_triage
  [[ ! -e $ZF_ALERTS_FILE ]] || fail "$reason was triaged"
done
for rc in 2 75 124 137; do
  run_triage "$rc"
  [[ ! -e $ZF_ALERTS_FILE ]] || fail "exit $rc was triaged"
done

case_dir all_pass
first=$(put first one 'first change')
h=$(put second two 'second change')
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'passing candidates did not alert'
grep -Fq "${first:0:7}" "$ZF_ALERTS_FILE" && grep -Fq "${h:0:7}" "$ZF_ALERTS_FILE" \
  || fail 'no-culprit alert omitted candidates'
head_is "$h" || fail 'passing candidates pushed a revert'

case_dir conflict
first=$(put base first 'first change')
h=$(put base later 'later change')
export FAIL_SHA=$first
run_triage
alert_has PIN-FAIL-REVERT-CONFLICT || fail 'conflicting revert did not alert'
head_is "$h" || fail 'conflicting revert was pushed'

case_dir reverted
first=$(put base first 'first change')
git -C "$engine" revert --no-edit "$first" >/dev/null
git -C "$engine" push -q origin HEAD:main
h=$(git -C "$engine" rev-parse HEAD)
export FAIL_SHA=$first
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'already reverted candidate did not alert'
head_is "$h" || fail 'already reverted candidate was reverted again'

case_dir pr
h=$(put base bad 'break pin')
jq -cn --argjson number 42 --arg head 'agent/fix-42' '[{number:$number,headRefName:$head}]' > "$PR_CLAIM_FIXTURE"
run_triage
alert_has PIN-FAIL-FIX-IN-PROGRESS || fail 'open PR did not hold revert'
head_is "$h" || fail 'open PR still allowed a revert'

case_dir pr_unavailable
h=$(put base bad 'break pin')
export PR_FAIL=1
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'unavailable PR search did not stop attribution'
head_is "$h" || fail 'unavailable PR search still allowed a revert'

case_dir revert_subject
h=$(put base bad 'Revert "old change"')
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'revert subject was not refused'
head_is "$h" || fail 'a revert commit was reverted'

case_dir rejected
h=$(put base bad 'break pin')
mkdir -p "$bare/hooks"
printf '#!/usr/bin/env bash\nexit 1\n' > "$bare/hooks/pre-receive"
chmod +x "$bare/hooks/pre-receive"
run_triage
alert_has PIN-FAIL-REVERT-CONFLICT || fail 'rejected revert push did not alert'
head_is "$h" || fail 'rejected revert push moved main'

case_dir pin_body
h=$(put base bad 'break pin')
refusal="pin-vecta: refusing pin selected sha=$h active sha=$g reason=build_status=1 check_status=1 preflight_status=1"
printf 'pin-build: required target configuration preflight failed: Missing target configuration: CI_RUNNER_USER\n%s\n' "$refusal" > "$log"
run_triage
alert_has PIN-FAIL-AUTO-REVERT || fail 'pin refusal did not open a revert'
jq -e --arg log "$log" --arg refusal "$refusal" \
  '.body | contains("engine pin preparation") and contains("> " + $refusal) and contains($log) and contains("> pin-build: required target configuration preflight failed")' \
  "$PR_CREATED" >/dev/null || fail 'pin revert PR body omitted the pin refusal line or pin log file name'

case_dir no_evidence
first=$(put first one 'first change')
h=$(put second two 'second change')
printf 'pin-build: setup failed before any refusal\n' > "$log"
export MISSING_FAILURE_DETAILS=1
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'no pin refusal line and no failed job did not stop triage'
head_is "$h" || fail 'no pin refusal line and no failed job pushed a revert'
[[ -z $(revert_ref) ]] || fail 'no pin refusal line and no failed job pushed a revert branch'
unset MISSING_FAILURE_DETAILS
export FAIL_SHA=$first FAIL_RC=1 FAIL_SILENT=1
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'candidate failure without a pin refusal line selected a culprit'
head_is "$h" || fail 'candidate failure without a pin refusal line pushed a revert'
[[ -z $(revert_ref) ]] || fail 'candidate failure without a pin refusal line pushed a revert branch'
unset FAIL_SILENT

case_dir merge
git -C "$engine" checkout -q -b feature
printf 'change\n' > "$engine/feature"
git -C "$engine" add feature
git -C "$engine" commit -qm feature
git -C "$engine" checkout -q main
git -C "$engine" merge -q --no-ff feature -m 'merge feature'
git -C "$engine" push -q origin HEAD:main
h=$(git -C "$engine" rev-parse HEAD)
run_triage
alert_has PIN-FAIL-AUTO-REVERT || fail 'merge culprit was not reverted'
head_is "$h" || fail 'merge revert changed engine main directly'
! git -C "$bare" cat-file -e "$(revert_ref):feature" 2>/dev/null || fail 'merge revert PR branch retained the merge-only change'

case_dir stop
h=$(put base bad 'break pin')
touch "$ZF_AUTO_PIN_HOME/pin-fail-triage.stop"
run_triage
[[ ! -s $CANDIDATE_CALLS && ! -e $ZF_ALERTS_FILE ]] || fail 'stop file did not disable triage'
head_is "$h" || fail 'stop file still allowed a revert'

echo 'pin-fail-triage.test.sh: all passed'
