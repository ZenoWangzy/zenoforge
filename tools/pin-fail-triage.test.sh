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
  [[ ! -f $PR_FIXTURE ]] || cat "$PR_FIXTURE"
  exit 0
fi
if [[ "$1 $2" == 'pr create' ]]; then
  title='' base='' head='' body=''
  while (($#)); do
    case $1 in
      --title) title=$2; shift 2 ;;
      --base) base=$2; shift 2 ;;
      --head) head=$2; shift 2 ;;
      --body) body=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  number=77
  jq -cn --arg number "$number" --arg title "$title" --arg base "$base" --arg head "$head" --arg body "$body" \
    '{number:$number,title:$title,base:$base,head:$head,body:$body}' > "$PR_CREATED"
  printf '%s\n' "$number" > "$PR_FIXTURE"
  printf 'https://github.com/test/zenoforge/pull/%s\n' "$number"
  exit 0
fi
exit 1
GH
chmod +x "$tmp/bin/gh"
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
  export CANDIDATE_CALLS=$d/candidate-calls PR_FIXTURE=$d/pr PR_CREATED=$d/pr-created.json PR_FAIL=0 FAIL_SHA='' FAIL_RC=1
  mkdir -p "$ZF_AUTO_PIN_HOME" "$ZF_STATE_HOME" "$engine/tools" "$engine/engine"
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
  printf 'pin-vecta: refusing pin selected sha=%s active sha=%s reason=engine check failed\n' "$1" "$ACTIVE_SHA" >&2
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
  printf '%s\n' "$g" > "$ZF_STATE_HOME/engine-pin"
  bash "$script" "$engine" "$h" "$log" "${1:-1}" > "$tmp/out" 2>&1 || :
}
alert_has() { [[ -f $ZF_ALERTS_FILE ]] && grep -q " $1 " "$ZF_ALERTS_FILE"; }
head_is() { [[ $(git -C "$bare" rev-parse main) == "$1" ]]; }
revert_ref() { git -C "$bare" for-each-ref --format='%(refname:short)' 'refs/heads/agent/main-red-revert-*' | head -1; }
revert_pr_is_open() {
  jq -e --arg head "$(revert_ref)" '.base == "main" and .head == $head and (.body | contains("## prior-art"))' "$PR_CREATED" >/dev/null 2>&1
}

case_dir single
h=$(put base bad 'break pin')
run_triage
alert_has PIN-FAIL-AUTO-REVERT || { cat "$tmp/out" >&2; fail 'single engine failure was not reverted'; }
head_is "$h" || fail 'single candidate was reverted directly on main'
[[ $(git -C "$bare" show "$(revert_ref):base") == base ]] || fail 'revert PR branch does not revert the candidate'
git -C "$bare" log -1 --format=%B "$(revert_ref)" | grep -q "$g" || fail 'revert message omitted pinned commit'
revert_pr_is_open || fail 'single candidate revert PR was not opened against main'
grep -Fq "head=$h pinned=$g" "$ZF_ALERTS_FILE" || fail 'revert alert omitted full failed and active SHAs'
[[ ! -e $PRODUCT_CHECK_CALLS ]] || fail 'pin triage ran a product integration check'
[[ ! -e "$AGENT_HOME/checkout" ]] || fail 'pin triage created a target checkout'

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
echo 42 > "$PR_FIXTURE"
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
