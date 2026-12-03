#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../engine" && pwd -P)/test-env.sh"
repo=$MODEL_POLICY_TEST_REPO
script=$repo/tools/pin-fail-triage.sh
tmp=$(mktemp -d "$TMPDIR/pin-fail-triage-test.XXXXXX")
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
[[ "$1 $2" == 'pr list' ]] || exit 1
[[ ! -f ${PR_FIXTURE:-} ]] || cat "$PR_FIXTURE"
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
  export AGENT_HOME=$d/agent ZF_STATE_HOME=$d/state
  export FAIL_SHA='' FAIL_RC=1 CANDIDATE_CALLS=$d/candidate-calls
  mkdir -p "$ZF_AUTO_PIN_HOME" "$engine/tools" "$engine/engine" "$AGENT_HOME/engine-versions"
  : > "$CANDIDATE_CALLS"
  printf 'base\n' > "$engine/base"
  git -C "$engine" add base
  git -C "$engine" commit -qm 'base engine'
  git -C "$engine" push -q -u origin main
  pinned=$(git -C "$engine" rev-parse HEAD)
  mkdir -p "$AGENT_HOME/engine-versions/$pinned/engine"
  printf 'zenoforge_sha=%s\n' "$pinned" > "$AGENT_HOME/engine-versions/$pinned/BUILD-INFO"
  ln -s "engine-versions/$pinned/engine" "$AGENT_HOME/engine-live"
  cp "$repo/engine/engine-pin.sh" "$engine/engine/engine-pin.sh"
  cp -R "$repo/engine/lib.d" "$engine/engine/lib.d"
  cp "$repo/tools/main-red-revert.sh" "$engine/tools/main-red-revert.sh"
  cat > "$engine/tools/pin-vecta.sh" <<'PIN'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$CANDIDATE_CALLS"
if [[ "$1" == "$FAIL_SHA" ]]; then
  echo 'pin-vecta: refusing pin build sha fixture build_status=1 check_status=1 preflight_status=1'
  exit "$FAIL_RC"
fi
exit 0
PIN
  chmod +x "$engine/tools/pin-vecta.sh"
  log=$d/pin.log
  printf 'pin-vecta: refusing pin sha=%s build_status=1 check_status=1 preflight_status=1\n' "$pinned" > "$log"
}
put() {
  printf '%s\n' "$2" > "$engine/$1"
  git -C "$engine" add -- "$1"
  git -C "$engine" commit -qm "$3"
  git -C "$engine" push -q origin HEAD:main
  git -C "$engine" rev-parse HEAD
}
run_triage() { bash "$script" "$engine" "$head" "$log" "${1:-1}" > "$tmp/out" 2>&1 || :; }
alert_has() { [[ -f $ZF_ALERTS_FILE ]] && grep -q " $1 " "$ZF_ALERTS_FILE"; }
head_is() { [[ $(git -C "$bare" rev-parse main) == "$1" ]]; }
no_target() { [[ ! -e $AGENT_HOME/checkout ]] || fail 'triage required a product checkout'; }

case_dir single
head=$(put broken broken 'break engine pin')
run_triage
no_target
alert_has PIN-FAIL-AUTO-REVERT || { cat "$tmp/out" >&2; fail 'single engine candidate was not reverted'; }
[[ $(git -C "$bare" show main:base) == base ]] || fail 'failed engine candidate remains on main'
! git -C "$bare" cat-file -e main:broken 2>/dev/null || fail 'failed engine candidate file remains on main'
grep -Fq "head=$head pinned=$pinned" "$ZF_ALERTS_FILE" || fail 'revert alert omitted failed and pinned heads'

case_dir multiple
first=$(put first one 'first change')
second=$(put second two 'second change')
head=$(put third three 'third change')
export FAIL_SHA=$second
run_triage
no_target
alert_has PIN-FAIL-AUTO-REVERT || fail 'multiple engine candidates did not identify the failed candidate'
[[ $(git -C "$bare" show main:first) == one ]] || fail 'first passing candidate was reverted'
! git -C "$bare" cat-file -e main:second 2>/dev/null || fail 'failing second candidate remains on main'
[[ $(cat "$CANDIDATE_CALLS") == "$first"$'\n'"$second" ]] || fail 'candidates were not checked oldest first'

case_dir no_candidate_failure
first=$(put first one 'first change')
head=$(put second two 'second change')
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'passing engine candidates were attributed'
grep -Fq "${first:0:7}" "$ZF_ALERTS_FILE" && grep -Fq "${head:0:7}" "$ZF_ALERTS_FILE" \
  || fail 'no-culprit alert omitted candidate SHAs'
head_is "$head" || fail 'passing candidates pushed a revert'

case_dir unavailable
first=$(put first one 'first change')
head=$(put second two 'second change')
export FAIL_SHA=$first FAIL_RC=2
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'unavailable engine candidate did not stop attribution'
head_is "$head" || fail 'unavailable candidate pushed a revert'

case_dir preflight
head=$(put broken broken 'engine preflight fails')
printf 'pin-vecta: refusing pin sha=%s build_status=0 check_status=0 preflight_status=1\n' "$head" > "$log"
run_triage
alert_has PIN-FAIL-AUTO-REVERT || fail 'engine-owned preflight failure did not select its candidate'
[[ $(git -C "$bare" show main:base) == base ]] || fail 'preflight rollback removed the pinned base'
! git -C "$bare" cat-file -e main:broken 2>/dev/null || fail 'preflight failure remained on main'

case_dir cap
for i in 1 2 3 4 5 6; do head=$(put "file$i" "$i" "change $i"); done
run_triage
alert_has PIN-FAIL-NO-CULPRIT || fail 'more than five candidates did not alert'
[[ ! -s $CANDIDATE_CALLS ]] || fail 'more than five candidates ran artifact checks'
head_is "$head" || fail 'candidate cap pushed a revert'

case_dir excluded
head=$(put broken broken 'break engine pin')
for reason in 'rate limit' 'could not read zenoforge main CI runs' 'main CI runs were not valid JSON' 'source checkout has changes'; do
  printf '%s\n' "$reason" > "$log"
  run_triage
  [[ ! -s $CANDIDATE_CALLS && ! -e $ZF_ALERTS_FILE ]] || fail "$reason was triaged"
done
for rc in 2 75 124 137; do
  run_triage "$rc"
  [[ ! -s $CANDIDATE_CALLS && ! -e $ZF_ALERTS_FILE ]] || fail "exit $rc was triaged"
done

case_dir claimed
head=$(put broken broken 'break engine pin')
printf '%s fixer %s\n' "${head:0:7}" "$(date +%s)" > "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"
run_triage
alert_has PIN-FAIL-FIX-IN-PROGRESS || fail 'an active engine fix claim did not hold rollback'
head_is "$head" || fail 'an active engine fix claim still pushed a revert'

case_dir stopped
head=$(put broken broken 'break engine pin')
touch "$ZF_AUTO_PIN_HOME/pin-fail-triage.stop"
run_triage
[[ ! -s $CANDIDATE_CALLS && ! -e $ZF_ALERTS_FILE ]] || fail 'stop file did not disable triage'
head_is "$head" || fail 'stop file still allowed rollback'

echo 'pin-fail-triage.test.sh: all passed'
