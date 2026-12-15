#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
unset LUNA_PRIORITY
# tools/auto-pin.sh: a pass pins main's newest commit (a batch is pinned once); a failed pin neither exits nor loops on the same commit.
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/auto-pin-test.XXXXXX"); trap 'kill $(jobs -p) 2>/dev/null || :; rm -rf -- "$tmp" "$test_env_root"' EXIT
fail() { echo "auto-pin.test.sh: $*" >&2; exit 1; }
g() { git -c user.name=t -c user.email=t@example.invalid "$@"; }

git init -q --bare "$tmp/origin.git"; g clone -q "$tmp/origin.git" "$tmp/work" 2>/dev/null; g -C "$tmp/work" checkout -q -b main
mkdir -p "$tmp/work/tools"
cat > "$tmp/work/tools/pin-vecta.sh" <<'STUB'
#!/usr/bin/env bash
echo "$1" >> "$PIN_CALLS"
printf '%s\n' "$*" >> "$PIN_ARGS"
printf '%s\n' "${ZF_ENGINE_SELECTION:-}" >> "$PIN_SELECTOR_CALLS"
[[ ! -e "$PIN_RC.rate" ]] || echo 'gh: rest rate-limit backoff active until 13:27:15Z (shared marker, rc 75)' >&2
exit "$(cat "$PIN_RC" 2>/dev/null || echo 0)"
STUB
cat > "$tmp/work/tools/pin-fail-triage.sh" <<'STUB'
#!/usr/bin/env bash
[[ $# == 4 ]] || exit 97
printf '%s %s\n' "$2" "$4" >> "$TRIAGE_CALLS"
: > "$3.pin-fail-triaged"
STUB
commit() { echo "$1" > "$tmp/work/f"; g -C "$tmp/work" add -A; g -C "$tmp/work" commit -qm "$1"; g -C "$tmp/work" push -q origin main; g -C "$tmp/work" rev-parse HEAD; }
c1=$(commit one)
g -C "$tmp/origin.git" symbolic-ref HEAD refs/heads/main
g clone -q "$tmp/origin.git" "$tmp/clone"
mkdir -p "$tmp/clone/engine/bin"
cp "$repo/engine/bin/zf-live-hotfix" "$tmp/clone/engine/bin/zf-live-hotfix"
cat > "$tmp/clone/engine/engine-sync.sh" <<'SYNC'
#!/usr/bin/env bash
[[ "${ZF_PIN_PATH:-}" == 1 && "$ZF_REPO_DIR" == "$ZF_STATE_HOME/engine-pin-configs/"* ]] || exit 97
echo converge >> "$PIN_CALLS"
if [[ "${SYNC_HOTFIX_SCENARIO:-0}" == 1 ]]; then
  candidate="$AGENT_HOME/engine-versions/$ZF_BUILD_ENGINE"
  mkdir -p "$candidate/engine/lib"
  printf 'zenoforge_sha=%s\n' "$ZF_BUILD_ENGINE" > "$candidate/BUILD-INFO"
  cp "$HOTFIX_SCENARIO_GOOD_BASE" "$candidate/engine/lib/good.sh"
  cp "$HOTFIX_SCENARIO_BAD_PIN" "$candidate/engine/lib/held.sh"
  if ! bash "$HOTFIX_TOOL" reapply-to "$candidate/engine"; then exit 1; fi
  ln -sfn "engine-versions/$ZF_BUILD_ENGINE/engine" "$AGENT_HOME/engine-live"
  exit 0
fi
exit "${SYNC_RC:-0}"
SYNC
cp "$repo/engine/engine-pin.sh" "$tmp/clone/engine/engine-pin.sh"
chmod +x "$tmp/clone/engine/engine-sync.sh"
export ZF_AUTO_PIN_HOME=$tmp/home ZF_STATE_HOME=$tmp/zenoforge-state ZF_HOTFIX_STATE=$tmp/zenoforge-state/hotfix-live AGENT_HOME=$tmp/agent ZF_AUTO_PIN_CLONE=$tmp/clone ZF_AUTO_PIN_TOOL_CLONE=$tmp/missing-tool-clone ZF_AUTO_PIN_IDLE_SECS=0 ZF_AUTO_PIN_RETRY_SECS=0.2 ZF_AUTO_PIN_RATE_SECS=0.1 ZF_AUTO_PIN_PR_REFRESH_SECS=0
export GH_KEY_CACHE_DIR=$tmp/gh-key-cache
export ZF_AUTO_PIN_PSI_FILE=$tmp/cpu-pressure ZF_AUTO_PIN_LOAD_WAIT_SECS=900
printf 'some avg10=0 avg60=0 avg300=0 total=1\n' > "$ZF_AUTO_PIN_PSI_FILE"
service_alerts="$tmp/service-alerts"
SERVICE_RESULT=exit-code EXIT_CODE=exited EXIT_STATUS=17 ZF_ALERTS_FILE="$service_alerts" \
  bash "$repo/tools/auto-pin.sh" --systemd-failure-alert
grep -Fq 'ZF-AUTO-PIN-FAILED unit=zf-auto-pin.service result=exit-code exit_code=exited exit_status=17' "$service_alerts" \
  || fail 'systemd failure alert omitted the unit or last exit status'
SERVICE_RESULT=success EXIT_CODE=exited EXIT_STATUS=0 ZF_ALERTS_FILE="$service_alerts" \
  bash "$repo/tools/auto-pin.sh" --systemd-failure-alert
[[ $(wc -l < "$service_alerts") == 1 ]] || fail 'successful systemd stop emitted a failure alert'
export PIN_CALLS=$tmp/calls PIN_RC=$tmp/rc TRIAGE_CALLS=$tmp/triage-calls
export PIN_ARGS=$tmp/pin-args
export PIN_SELECTOR_CALLS=$tmp/pin-selectors
mkdir -p "$tmp/bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/systemctl"; chmod +x "$tmp/bin/systemctl"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
[[ "$1 $2" == 'pr list' ]] || exit 97
cat "$GH_OPEN_PRS_FILE"
GH
chmod +x "$tmp/bin/gh"
PATH="$tmp/bin:$PATH"; export PATH
export GH_OPEN_PRS_FILE=$tmp/open-prs.json
printf '[]\n' > "$GH_OPEN_PRS_FILE"
mkdir -p "$ZF_AUTO_PIN_HOME/auto-pin-logs" "$AGENT_HOME/engine-versions/$c1/engine"
printf 'zenoforge_sha=%s\n' "$c1" > "$AGENT_HOME/engine-versions/$c1/BUILD-INFO"
ln -s "engine-versions/$c1/engine" "$AGENT_HOME/engine-live"
echo "$c1" > "$ZF_AUTO_PIN_HOME/auto-pin.last"; : > "$PIN_CALLS"; : > "$TRIAGE_CALLS"
source "$repo/tools/auto-pin.sh"; set +e  # the daemon runs without -e
mkdir -p "$tmp/deployed/bin"
cp "$repo/tools/auto-pin.sh" "$tmp/deployed/bin/zf-auto-pin"
( export ZF_AUTO_PIN_CLONE="$repo"; source "$tmp/deployed/bin/zf-auto-pin"; declare -F gh_key_cache_get >/dev/null ) \
  || fail 'deployed auto-pin copy could not load the shared cache helper from its clone'
last() { cat "$ZF_AUTO_PIN_HOME/auto-pin.last"; }
wait_for_pin_calls() {
  local commit=$1 expected=$2
  for _ in {1..200}; do
    [[ $(grep -Fc "$commit" "$PIN_CALLS" 2>/dev/null || :) -ge $expected ]] && return 0
    sleep 0.05
  done
  return 1
}
wait_for_pass_exit() {
  local pass=$1
  for _ in {1..200}; do
    kill -0 "$pass" 2>/dev/null || return 0
    sleep 0.05
  done
  return 1
}
migration_home="$tmp/migration-agent"
migration_active=$(printf '%040d' 1); migration_active=${migration_active/0/1}
migration_desired=$(printf '%040d' 2); migration_desired=${migration_desired/0/2}
mkdir -p "$migration_home/checkout/.zenoforge/build" \
  "$migration_home/engine-versions/$migration_active/engine" \
  "$migration_home/engine-versions/$migration_desired/engine" \
  "$migration_home/engine-pin-configs/$migration_desired"
printf '{"engine":"%s","hook":".zenoforge/build/engine-sync.sh"}\n' "$migration_active" \
  > "$migration_home/checkout/.zenoforge/build.json"
cp -a -- "$migration_home/checkout/.zenoforge/." "$migration_home/engine-pin-configs/$migration_desired/"
printf 'zenoforge_sha=%s\n' "$migration_active" > "$migration_home/engine-versions/$migration_active/BUILD-INFO"
printf 'zenoforge_sha=%s\n' "$migration_desired" > "$migration_home/engine-versions/$migration_desired/BUILD-INFO"
ln -s "engine-versions/$migration_active/engine" "$migration_home/engine-live"
printf '%s\n' "$migration_desired" > "$migration_home/engine-pin"
old_agent_home=$AGENT_HOME
AGENT_HOME=$migration_home
auto_pin_converge_external_pin || fail 'external pin migration converge failed'
[[ $(tr '\n' ' ' < "$PIN_CALLS") == 'converge ' ]] || fail 'external pin mismatch did not converge once'
[[ "$(cat "$ZF_STATE_HOME/engine-pin")" == "$migration_desired" ]] || fail 'legacy pin was not migrated to Zenoforge host state'
ln -sfn "engine-versions/$migration_desired/engine" "$migration_home/engine-live"
: > "$PIN_CALLS"
auto_pin_converge_external_pin || fail 'already-active external pin check failed'
[[ ! -s "$PIN_CALLS" ]] || fail 'already-active external pin converged again'
AGENT_HOME=$old_agent_home

# a failed pin waits in place while main stays put: the pass does not return, state does not move
c2=$(commit two); echo 1 > "$PIN_RC"
auto_pin_pass > "$tmp/out" & pass=$!
sleep 2
kill -0 "$pass" 2>/dev/null || fail 'daemon exited after a failed pin'
[[ $(last) == "$c1" ]] || fail 'state moved before main advanced'
# main advances twice: the waiting pass moves on, then one pass pins main's head; the commit between is not pinned on its own
c3=$(commit three); c4=$(commit four); echo 0 > "$PIN_RC"
wait "$pass" || fail 'pass returned non-zero'
grep -q PIN-FAILED "$tmp/out" || fail 'no PIN-FAILED line'
grep -Fq "PIN-FAILED ${c2:0:12} selected=$c2 active=$c1" "$tmp/out" \
  || fail 'failed pin did not report selected and active full SHAs'
[[ $(last) == "$c2" ]] || fail "failed commit not skipped: $(last)"
auto_pin_pass > "$tmp/pinned.out"; [[ $(last) == "$c4" ]] || fail "second pass did not pin main's head: $(last)"
grep -Fq "PINNED ${c4:0:12} selected=$c4 active=$c1" "$tmp/pinned.out" \
  || fail 'successful pin did not report selected and active full SHAs'
auto_pin_pass > /dev/null; [[ $(last) == "$c4" ]] || fail 'idle pass moved state'
[[ $(grep -Fc "$c2 1" "$TRIAGE_CALLS") == 1 ]] || fail 'failed pin did not call targetless triage once'
! grep -Fq "$c4 " "$TRIAGE_CALLS" || fail 'successful pin called triage'
grep -Fq "$c4 $ZF_STATE_HOME/engine-pin-configs/$c4 --engine-pin" "$PIN_ARGS" || fail 'auto-pin did not publish through external engine-pin state'
! grep -qx wrapper "$PIN_CALLS" || fail 'a successful pin called the current live engine wrapper'
[[ $(tr '\n' ' ' < "$PIN_CALLS") == "$c2 $c4 converge " ]] || fail "calls: $(tr '\n' ' ' < "$PIN_CALLS")"
: > "$PIN_CALLS"; b1=$(commit batch1); b2=$(commit batch2); b3=$(commit batch3)
auto_pin_pass > /dev/null; [[ $(last) == "$b3" ]] || fail "batch pass did not pin the newest: $(last)"
[[ $(tr '\n' ' ' < "$PIN_CALLS") == "$b3 converge " ]] || fail "batch calls: $(tr '\n' ' ' < "$PIN_CALLS")"
c4=$b3  # later cases continue from the batch head

converge_tool=$tmp/converge-tool; g clone -q "$tmp/origin.git" "$converge_tool"; g -C "$converge_tool" checkout -q --detach "$c4"
converge_version=$tmp/converge-live-version; converge_engine=$converge_version/engine; mkdir -p "$converge_engine"
printf 'zenoforge_sha=%s\n' "$c4" > "$converge_version/BUILD-INFO"
cat > "$converge_engine/pipeline-timers.sh" <<'TIMERS'
#!/usr/bin/env bash
printf '%s|%s|%s|%s\n' "$ZF_ENGINE_DIR" "$ZF_REPO_DIR" "$ZF_CONFIG_ROOT" "${ZF_PIN_PATH:-}" >> "$TIMER_CALLS"
TIMERS
chmod +x "$converge_engine/pipeline-timers.sh"
mkdir -p "$AGENT_HOME"
ln -sfn "$converge_engine" "$AGENT_HOME/engine-live"
export ZF_AUTO_PIN_TOOL_CLONE=$converge_tool TIMER_CALLS=$tmp/timer-calls SYNC_RC=1
: > "$PIN_CALLS"
c_converge=$(commit converge-retry); before=$(last)
auto_pin_pass > "$tmp/converge-failed.out"
converge_log=$logdir/${c_converge:0:12}.log
[[ $(last) == "$before" ]] || fail 'failed live convergence advanced auto-pin state'
! grep -q "PINNED ${c_converge:0:12}" "$tmp/converge-failed.out" || fail 'failed live convergence emitted PINNED'
grep -Fq "CONVERGE-FAILED ${c_converge:0:12}" "$converge_log" || fail 'failed live convergence was not recorded for the pending commit'
[[ $(tr '\n' ' ' < "$PIN_CALLS") == "$c_converge converge " ]] || fail 'failed live convergence did not attempt the accepted commit once'
[[ $(g -C "$converge_tool" rev-parse HEAD) == "$c4" ]] || fail 'failed live convergence synced the tool clone'
[[ ! -s "$TIMER_CALLS" ]] || fail 'failed live convergence reconciled timers'
export SYNC_RC=0
auto_pin_pass > "$tmp/converge-succeeded.out"
[[ $(last) == "$c_converge" ]] || fail 'successful convergence retry did not advance auto-pin state'
[[ $(grep -c "PINNED ${c_converge:0:12}" "$tmp/converge-succeeded.out") == 1 ]] || fail 'successful convergence retry did not emit one PINNED record'
[[ $(tr '\n' ' ' < "$PIN_CALLS") == "$c_converge converge $c_converge converge " ]] || fail 'successful convergence retry did not retry the same accepted commit'
[[ $(g -C "$converge_tool" rev-parse HEAD) == "$c_converge" ]] || fail 'successful convergence did not sync the tool clone'
[[ $(grep -Fxc "$converge_engine|$ZF_STATE_HOME/engine-pin-configs/$c_converge|$ZF_STATE_HOME/engine-pin-configs/$c_converge|1" "$TIMER_CALLS") == 1 ]] || fail 'successful convergence did not reconcile timers'
c4=$c_converge
export ZF_AUTO_PIN_TOOL_CLONE=$tmp/missing-tool-clone SYNC_RC=0

hotfix_state=$ZF_HOTFIX_STATE
mkdir -p "$hotfix_state/src"
bad_base="$tmp/hotfix-bad-base.sh"; bad_fix="$tmp/hotfix-bad-fix.sh"; bad_pin="$tmp/hotfix-bad-pin.sh"
good_base="$tmp/hotfix-good-base.sh"; good_fix="$tmp/hotfix-good-fix.sh"
printf 'echo bad-base\n' > "$bad_base"
printf 'echo bad-fix\n' > "$bad_fix"
printf 'echo pinned\n' > "$bad_pin"
printf 'echo good-base\n' > "$good_base"
printf 'echo good-fix\n' > "$good_fix"
bad_base_sha=$(sha256sum < "$bad_base" | cut -c1-64)
bad_fix_sha=$(sha256sum < "$bad_fix" | cut -c1-64)
good_base_sha=$(sha256sum < "$good_base" | cut -c1-64)
good_fix_sha=$(sha256sum < "$good_fix" | cut -c1-64)
cp "$bad_fix" "$hotfix_state/src/$bad_fix_sha"
cp "$good_base" "$hotfix_state/src/$good_base_sha"
cp "$good_fix" "$hotfix_state/src/$good_fix_sha"
printf '2026-12-13T02:42:00Z\tpr3641\t%s\tlib/good.sh\t%s\t%s\n' \
  "$AGENT_HOME/engine-versions/$c4/engine" "$good_base_sha" "$good_fix_sha" > "$hotfix_state/ledger.tsv"
printf '2026-12-13T02:42:01Z\tpr3642\t%s\tlib/held.sh\t%s\t%s\n' \
  "$AGENT_HOME/engine-versions/$c4/engine" "$bad_base_sha" "$bad_fix_sha" >> "$hotfix_state/ledger.tsv"
export HOTFIX_TOOL=$repo/engine/bin/zf-live-hotfix HOTFIX_SCENARIO_GOOD_BASE=$good_base HOTFIX_SCENARIO_BAD_PIN=$bad_pin SYNC_HOTFIX_SCENARIO=1
c_hotfix_park=$(commit hotfix-row-park)
auto_pin_pass > "$tmp/hotfix-row-park.out"
hotfix_park_log=$logdir/${c_hotfix_park:0:12}.log
[[ $(last) == "$c_hotfix_park" ]] || fail 'a blocked hotfix row kept the pin pending'
grep -Fq "HOTFIX-ROW-PARKED key=pr3642 path=lib/held.sh" "$hotfix_park_log" || fail 'the parked hotfix row was not logged with its key and path'
jq -e 'select(.key == "pr3642" and .path == "lib/held.sh" and (.repair_command | contains("unpark") and contains("reapply")))' \
  "$hotfix_state/parked.jsonl" >/dev/null || fail 'the park file omitted the row identity or repair command'
[[ "$(cat "$AGENT_HOME/engine-versions/$c_hotfix_park/engine/lib/held.sh")" == 'echo pinned' ]] \
  || fail 'the candidate changed the parked hotfix path'
[[ "$(cat "$AGENT_HOME/engine-versions/$c_hotfix_park/engine/lib/good.sh")" == 'echo good-fix' ]] \
  || fail 'a parked row blocked a later hotfix from reapplying'
[[ "$(readlink -e "$AGENT_HOME/engine-live")" == "$AGENT_HOME/engine-versions/$c_hotfix_park/engine" ]] \
  || fail 'the pin did not make the candidate engine live'
c4=$c_hotfix_park
unset SYNC_HOTFIX_SCENARIO HOTFIX_TOOL
rm -f "$hotfix_state/ledger.tsv" "$hotfix_state/parked.jsonl"

stale_at=$(date -u -d '13 hours ago' +%FT%TZ)
older_at=$(date -u -d '14 hours ago' +%FT%TZ)
recent_at=$(date -u -d '11 hours ago' +%FT%TZ)
printf '%s\tpr3641\t%s\tlib/held.sh\t%s\t%s\n' \
  "$stale_at" "$AGENT_HOME/engine-versions/$c4/engine" "$good_base_sha" "$good_fix_sha" > "$hotfix_state/ledger.tsv"
printf '%s\tpr3641\t%s\tlib/other-held.sh\t%s\t%s\n' \
  "$older_at" "$AGENT_HOME/engine-versions/$c4/engine" "$good_base_sha" "$good_fix_sha" >> "$hotfix_state/ledger.tsv"
printf '%s\tpr3642\t%s\tlib/recent.sh\t%s\t%s\n' \
  "$recent_at" "$AGENT_HOME/engine-versions/$c4/engine" "$good_base_sha" "$good_fix_sha" >> "$hotfix_state/ledger.tsv"
printf '[]\n' > "$GH_OPEN_PRS_FILE"
auto_pin_pass > "$tmp/hotfix-closed-pr.out"
[[ ! -e "$logdir/hotfix-pr-age.log" ]] || fail 'a closed PR produced an aged-hotfix alert'
printf '[{"number":3641},{"number":3642}]\n' > "$GH_OPEN_PRS_FILE"
auto_pin_pass > "$tmp/hotfix-open-pr-aged.out"
auto_pin_pass > /dev/null
hotfix_stale_log=$logdir/hotfix-pr-age.log
[[ $(last) == "$c4" ]] || fail 'an idle pass moved auto-pin state while checking aged PR rows'
[[ $(grep -Fc 'HOTFIX-OPEN-PR-OVER-12H key=pr3641 ' "$hotfix_stale_log") == 1 ]] \
  || fail 'an open PR with an aged hotfix row did not produce one auto-pin alert'
! grep -Fq 'HOTFIX-OPEN-PR-OVER-12H key=pr3642' "$hotfix_stale_log" || fail 'a hotfix row younger than 12 hours produced an alert'
rm -f "$hotfix_state/ledger.tsv"
printf '[]\n' > "$GH_OPEN_PRS_FILE"

: > "$PIN_CALLS"; c5=$(commit five); echo 1 > "$PIN_RC"
auto_pin_pass > "$tmp/out" & pass=$!
sleep 0.5
kill -0 "$pass" 2>/dev/null || fail 'a refusal ended its wait'
[[ $(last) == "$c4" ]] || fail 'state moved before the next main commit'
c6=$(commit six)
wait "$pass" || fail 'refusal wait returned non-zero'
[[ $(last) == "$c5" ]] || fail 'refused commit was not skipped after main advanced'
echo 0 > "$PIN_RC"; auto_pin_pass > /dev/null
[[ $(last) == "$c6" ]] || fail 'main advance after refusal did not pin'

# A rate-limited pin retries the same commit after a backoff, at most 3 times, then waits; a non-rate-limit failure waits at once.
: > "$PIN_CALLS"; c12=$(commit rate-limited); echo 1 > "$PIN_RC"; : > "$PIN_RC.rate"; before=$(last)
for _ in 1 2 3; do auto_pin_pass > "$tmp/out"; grep -q RATE-LIMIT-RETRY "$tmp/out" || fail 'rate-limited pin did not log a retry'; done
[[ $(last) == "$before" ]] || fail 'state moved during rate-limit retries'
auto_pin_pass > "$tmp/out" & pass=$!
sleep 1
kill -0 "$pass" 2>/dev/null || fail 'a fourth rate-limited pin did not wait'
[[ $(grep -Fc "$c12" "$PIN_CALLS") == 4 ]] || fail "rate-limit calls: $(tr '\n' ' ' < "$PIN_CALLS")"
! grep -q RATE-LIMIT-RETRY "$tmp/out" || fail 'a fourth rate-limited pin retried again'
c13=$(commit after-rate-limit)
wait "$pass" || fail 'rate-limit wait did not end after main advanced'
[[ $(last) == "$c12" ]] || fail "rate-limited commit was not skipped when main advanced: $(last)"
rm -f "$PIN_RC.rate"; : > "$PIN_CALLS"; echo 1 > "$PIN_RC"; c14=$(commit plain-failure)
auto_pin_pass > "$tmp/out" & pass=$!
wait_for_pin_calls "$c14" 1 || fail 'plain failure did not start its pin'
sleep 0.5
kill -0 "$pass" 2>/dev/null || fail 'a plain failure ended the wait'
! grep -q RATE-LIMIT-RETRY "$tmp/out" || fail 'a non-rate-limit failure was retried as a rate limit'
[[ $(grep -Fc "$c14" "$PIN_CALLS") == 1 ]] || fail 'a non-rate-limit failure retried'
c15=$(commit advance-after-plain-failure)
wait "$pass" || fail 'plain-failure wait did not end after main advanced'
echo 0 > "$PIN_RC"; auto_pin_pass > /dev/null
[[ $(last) == "$c15" ]] || fail "main advance after plain failure did not pin: $(last)"

: > "$PIN_CALLS"; c8=$(commit vecta-stays-put); echo 1 > "$PIN_RC"
auto_pin_pass > "$tmp/out" & pass=$!
wait_for_pin_calls "$c8" 1 || fail 'unchanged-head case did not start its failed pin'
sleep 0.5
kill -0 "$pass" 2>/dev/null || fail 'a refusal with no Zenoforge head move ended the wait'
[[ $(grep -Fc "$c8" "$PIN_CALLS") == 1 ]] || fail 'a refusal with no Zenoforge head move retried'
c9=$(commit advance-main-after-vecta-wait)
wait "$pass" || fail 'unchanged-head wait did not end after main advanced'
[[ $(last) == "$c8" ]] || fail 'unchanged-head failure was not skipped when main advanced'
echo 0 > "$PIN_RC"
auto_pin_pass > /dev/null
[[ $(last) == "$c9" ]] || fail 'main advance after unchanged-head failure did not pin'

# A clone script that differs from the running copy ends the daemon after its pass, so systemd reinstalls it.
echo 0 > "$PIN_RC"
{ cat "$repo/tools/auto-pin.sh"; echo '# newer'; } > "$tmp/clone/tools/auto-pin.sh"
( auto_pin_main ) > "$tmp/out" 2>&1 & daemon=$!
for _ in {1..40}; do kill -0 "$daemon" 2>/dev/null || break; sleep 0.25; done
kill -0 "$daemon" 2>/dev/null && { kill "$daemon"; fail 'a daemon behind its clone kept running'; }
wait "$daemon" || fail 'the self-restart exit was not clean'
grep -q 'newer script' "$tmp/out" || fail "no self-restart line: $(cat "$tmp/out")"
# High CPU pressure holds the pin until PSI avg60 falls below the bound.
export ZF_AUTO_PIN_PSI_FILE=$tmp/cpu-pressure ZF_AUTO_PIN_LOAD_WAIT_SECS=900
printf 'some avg10=58.21 avg60=75 avg300=55.02 total=1\n' > "$ZF_AUTO_PIN_PSI_FILE"
sleep() {
  if [[ ${1-} == 30 ]]; then command sleep 1; else command sleep "$@"; fi
}
: > "$PIN_CALLS"; c_psi_wait=$(commit psi-wait); auto_pin_pass > "$tmp/psi-wait.out" & pass=$!
for _ in {1..100}; do grep -q '^auto-pin: waiting, cpu psi avg60 75 > 60$' "$tmp/psi-wait.out" && break; sleep 0.05; done
grep -q '^auto-pin: waiting, cpu psi avg60 75 > 60$' "$tmp/psi-wait.out" || fail 'high CPU PSI did not log its wait'
[[ ! -s $PIN_CALLS ]] || fail 'pin ran before CPU PSI fell below the bound'
printf 'some avg10=38 avg60=38 avg300=38 total=1\n' > "$ZF_AUTO_PIN_PSI_FILE"
wait "$pass" || fail 'CPU PSI wait pass returned non-zero'
[[ $(grep -Fc "$c_psi_wait" "$PIN_CALLS") == 1 ]] || fail 'pin did not run once CPU PSI fell below the bound'
[[ $(grep -Fc 'auto-pin: waiting,' "$tmp/psi-wait.out") == 1 ]] || fail 'CPU PSI wait was logged more than once'
! grep -q 'auto-pin: load wait expired' "$tmp/psi-wait.out" || fail 'CPU PSI wait expired after pressure fell below the bound'

# Hotfix pins bypass the CPU PSI wait.
printf 'some avg10=75 avg60=75 avg300=75 total=1\n' > "$ZF_AUTO_PIN_PSI_FILE"
: > "$PIN_CALLS"; c_psi_hotfix=$(commit psi-hotfix); LUNA_PRIORITY=hotfix auto_pin_pass > "$tmp/psi-hotfix.out"
[[ $(grep -Fc "$c_psi_hotfix" "$PIN_CALLS") == 1 ]] || fail 'hotfix did not run at high CPU PSI'
! grep -q '^auto-pin: waiting,' "$tmp/psi-hotfix.out" || fail 'hotfix waited on CPU PSI'
unset -f sleep

# A zero wait bound logs expiry and still runs the pin at high CPU PSI.
export ZF_AUTO_PIN_LOAD_WAIT_SECS=0
printf 'some avg10=75 avg60=75 avg300=75 total=1\n' > "$ZF_AUTO_PIN_PSI_FILE"
: > "$PIN_CALLS"; c_psi_expired=$(commit psi-wait-expired); auto_pin_pass > "$tmp/psi-expired.out"
[[ $(grep -Fc "$c_psi_expired" "$PIN_CALLS") == 1 ]] || fail 'expired CPU PSI wait did not run the pin'
grep -q '^auto-pin: waiting, cpu psi avg60 75 > 60$' "$tmp/psi-expired.out" || fail 'expired CPU PSI wait did not log its wait'
grep -q '^auto-pin: load wait expired$' "$tmp/psi-expired.out" || fail 'expired CPU PSI wait did not log expiry'
anchor=$tmp/anchor
mkdir -p "$anchor"
export ZF_ALERTS_FILE=$anchor/alerts
anchor_line='/tmp/zf-pin-vecta-out.fixture/engine/example.sh: expected one patch anchor, found 0'
printf 'pin-vecta: refusing pin\n%s\n' "$anchor_line" > "$anchor/fail.log"
run_anchor() { pin_anchor_finding "$1" "$c1" "$c2"; }
run_anchor "$anchor/fail.log"
grep -Fq "PIN-ANCHOR-FIX local sha=$c2 detail=$anchor_line" "$ZF_ALERTS_FILE" \
  || fail 'patch-anchor refusal did not create a local alert'
[[ ! -e "$anchor/issues" ]] || fail 'patch-anchor refusal created a remote issue fixture'
unset ZF_ALERTS_FILE

printf 'some avg10=0 avg60=0 avg300=0 total=1\n' > "$ZF_AUTO_PIN_PSI_FILE"
unset ZF_AUTO_PIN_LOAD_WAIT_SECS
retry=0.2
echo 0 > "$PIN_RC"
printf 'some avg10=0 avg60=0 avg300=0 total=1\n' > "$ZF_AUTO_PIN_PSI_FILE"
unset ZF_AUTO_PIN_LOAD_WAIT_SECS
echo 0 > "$PIN_RC"
tool=$tmp/tool-clone; export ZF_AUTO_PIN_TOOL_CLONE=$tool
tool_alerts=$AGENT_HOME/logs/head-watch.alerts
mkdir -p "$AGENT_HOME/logs"; : > "$tool_alerts"

# a clean tool clone behind the pin ends detached at exactly the pinned commit, and the log names old and new HEAD
g clone -q "$tmp/origin.git" "$tool"
g -C "$tool" checkout -q --detach "$c1"
tool_old=$(g -C "$tool" rev-parse HEAD)
c_tool=$(commit tool-sync)
auto_pin_pass > "$tmp/tool-clean.out"
[[ $(last) == "$c_tool" ]] || fail 'the clean tool-clone pass did not pin'
[[ $(g -C "$tool" rev-parse HEAD) == "$c_tool" ]] || fail 'the tool clone did not move to the pinned commit'
if g -C "$tool" symbolic-ref -q HEAD; then fail 'the tool clone is not detached after the sync'; fi
grep -Fq "TOOL-CLONE-SYNCED ${tool_old:0:12} -> ${c_tool:0:12}" "$tmp/tool-clean.out" || fail 'the sync log does not name the old and new HEAD'
[[ $(grep -c TOOL-CLONE-STALE "$tool_alerts" 2>/dev/null || :) == 0 ]] || fail 'a clean sync alerted'

# a dirty tool clone keeps its HEAD and its uncommitted change; one alert, and a second pin with the same state adds no second alert
echo dirty-line >> "$tool/f"
tool_dirty_head=$(g -C "$tool" rev-parse HEAD)
c_tool2=$(commit tool-dirty)
auto_pin_pass > "$tmp/tool-dirty.out"
[[ $(last) == "$c_tool2" ]] || fail 'the dirty tool-clone pass did not pin'
[[ $(g -C "$tool" rev-parse HEAD) == "$tool_dirty_head" ]] || fail 'a dirty tool clone moved'
grep -q '^dirty-line$' "$tool/f" || fail 'a dirty tool clone lost its uncommitted change'
[[ $(grep -c TOOL-CLONE-STALE "$tool_alerts") == 1 ]] || fail 'a dirty tool clone did not alert exactly once'
grep -Fq "TOOL-CLONE-STALE $tool head=$tool_dirty_head reason=dirty" "$tool_alerts" || fail 'the dirty alert does not name the clone, its HEAD and the reason'
c_tool3=$(commit tool-dirty-again)
auto_pin_pass > "$tmp/tool-dirty2.out"
[[ $(last) == "$c_tool3" ]] || fail 'the second dirty tool-clone pass did not pin'
[[ $(grep -c TOOL-CLONE-STALE "$tool_alerts") == 1 ]] || fail 'a second pin with the same clone state alerted again'

# a tool clone with a local commit that is not on main keeps its HEAD, with one alert
g -C "$tool" checkout -q -- f
echo local > "$tool/local-only"; g -C "$tool" add -A; g -C "$tool" commit -qm off-main
tool_ahead_head=$(g -C "$tool" rev-parse HEAD)
c_tool4=$(commit tool-off-main)
auto_pin_pass > "$tmp/tool-ahead.out"
[[ $(last) == "$c_tool4" ]] || fail 'the off-main tool-clone pass did not pin'
[[ $(g -C "$tool" rev-parse HEAD) == "$tool_ahead_head" ]] || fail 'an off-main tool clone moved'
[[ $(grep -c TOOL-CLONE-STALE "$tool_alerts") == 2 ]] || fail 'an off-main tool clone did not alert exactly once'
grep -Fq "TOOL-CLONE-STALE $tool head=$tool_ahead_head reason=local-commit" "$tool_alerts" || fail 'the off-main alert does not name the clone, its HEAD and the reason'

# a missing tool clone directory: the pin is still PINNED, no alert
export ZF_AUTO_PIN_TOOL_CLONE=$tmp/no-such-tool-clone
c_tool5=$(commit tool-missing)
auto_pin_pass > "$tmp/tool-missing.out"
grep -q PINNED "$tmp/tool-missing.out" || fail 'a missing tool clone failed the pin'
[[ $(last) == "$c_tool5" ]] || fail 'a missing tool clone did not advance the state'
[[ $(grep -c TOOL-CLONE-STALE "$tool_alerts") == 2 ]] || fail 'a missing tool clone alerted'
grep -Fq "$tmp/no-such-tool-clone" "$tmp/tool-missing.out" || fail 'a missing tool clone did not log its skip'

# a failing fetch in the tool clone leaves the pin PINNED and the state file updated; the error only logs
export ZF_AUTO_PIN_TOOL_CLONE=$tool
g -C "$tool" remote set-url origin "$tmp/missing-origin.git"
c_tool6=$(commit tool-fetch-fail)
auto_pin_pass > "$tmp/tool-fetch-fail.out"
grep -q PINNED "$tmp/tool-fetch-fail.out" || fail 'a failed tool-clone fetch failed the pin'
[[ $(last) == "$c_tool6" ]] || fail 'a failed tool-clone fetch did not advance the state'
[[ $(grep -c TOOL-CLONE-STALE "$tool_alerts") == 2 ]] || fail 'a failed tool-clone fetch alerted'
grep -Fq 'tool-clone: fetch failed' "$tmp/tool-fetch-fail.out" || fail 'a failed tool-clone fetch did not log'
g -C "$tool" remote set-url origin "$tmp/origin.git"

cat > "$tmp/clone/tools/pin-vecta.sh" <<'STUB'
#!/usr/bin/env bash
echo "$1" >> "$PIN_CALLS"
printf '%s\n' "${ZF_ENGINE_SELECTION:-}" >> "$PIN_SELECTOR_CALLS"
case "${PIN_STUB_MODE:-}" in
  already)
    echo "pin-vecta: .zenoforge/build.json already pins $1" >&2
    exit 1
    ;;
  mismatch)
    echo "pin-vecta: .zenoforge/build.json already pins $PIN_ALREADY_SHA" >&2
    exit 1
    ;;
  retry)
    if [[ ! -e $PIN_ATTEMPT_MARKER ]]; then
      : > "$PIN_ATTEMPT_MARKER"
      echo 'first attempt: GraphQL API rate limit' >&2
      exit 1
    fi
    echo 'second attempt: pin result' >&2
    exit 0
    ;;
esac
exit 0
STUB

export PIN_STUB_MODE=already
: > "$PIN_CALLS"
c_already=$(commit already-pinned)
auto_pin_pass > "$tmp/already-pinned.out" & pass=$!
for _ in {1..200}; do
  grep -Eq 'PINNED|PIN-FAILED' "$tmp/already-pinned.out" 2>/dev/null && break
  sleep 0.05
done
grep -q "PINNED ${c_already:0:12}" "$tmp/already-pinned.out" || fail 'an already-pinned SHA was not recorded as PINNED'
! grep -q PIN-FAILED "$tmp/already-pinned.out" || fail 'an already-pinned SHA was recorded as PIN-FAILED'
wait "$pass" || fail 'the already-pinned pass returned non-zero'
[[ $(tr '\n' ' ' < "$PIN_CALLS") == "$c_already converge " ]] || fail 'an already-pinned SHA did not converge through the candidate engine'
[[ $(last) == "$c_already" ]] || fail 'the already-pinned SHA did not advance auto-pin state'

export PIN_STUB_MODE=mismatch PIN_ALREADY_SHA=$c_already
: > "$PIN_CALLS"
c_mismatch=$(commit already-pinned-mismatch)
auto_pin_pass > "$tmp/mismatch.out" & pass=$!
for _ in {1..200}; do
  grep -Eq 'PINNED|PIN-FAILED' "$tmp/mismatch.out" 2>/dev/null && break
  sleep 0.05
done
grep -q "PIN-FAILED ${c_mismatch:0:12}" "$tmp/mismatch.out" || fail 'an already-pinned message for a different SHA was accepted'
! grep -qx wrapper "$PIN_CALLS" && ! grep -qx converge "$PIN_CALLS" || fail 'a mismatched already-pinned SHA converged the engine'
unset PIN_STUB_MODE PIN_ALREADY_SHA
c_mismatch_next=$(commit after-mismatched-pin)
wait "$pass" || fail 'the mismatched-pin wait did not end after main advanced'
echo 0 > "$PIN_RC"
auto_pin_pass > "$tmp/mismatch-next.out"
[[ $(last) == "$c_mismatch_next" ]] || fail 'main advance after mismatched pin did not pin'

export PIN_STUB_MODE=retry PIN_ATTEMPT_MARKER=$tmp/pin-attempt-marker
rm -f "$PIN_ATTEMPT_MARKER"
: > "$PIN_CALLS"
c_log_retry=$(commit log-retry)
auto_pin_pass > "$tmp/log-retry-first.out"
grep -q RATE-LIMIT-RETRY "$tmp/log-retry-first.out" || fail 'the log retry case did not schedule a retry'
auto_pin_pass > "$tmp/log-retry-second.out"
log_retry_file=$logdir/${c_log_retry:0:12}.log
grep -Fq 'first attempt: GraphQL API rate limit' "$log_retry_file.1" || fail 'the retry did not preserve the first attempt log'
grep -Fq 'second attempt: pin result' "$log_retry_file" || fail 'the retry did not record its attempt in the current log'
[[ $(grep -Fc "$c_log_retry" "$PIN_CALLS") == 2 ]] || fail 'the log retry did not retry the same commit'
[[ $(last) == "$c_log_retry" ]] || fail 'the log retry did not pin its commit'
unset PIN_STUB_MODE PIN_ATTEMPT_MARKER

timer_version=$tmp/timer-engine
timer_engine=$timer_version/engine
mkdir -p "$timer_engine"
printf 'zenoforge_sha=%s\n' "$c4" > "$timer_version/BUILD-INFO"
cat > "$timer_engine/pipeline-timers.sh" <<'TIMERS'
#!/usr/bin/env bash
echo 'pipeline-timers: fixture reconciliation diagnostic' >&2
exit "${TIMER_RC:-0}"
TIMERS
chmod +x "$timer_engine/pipeline-timers.sh"
ln -sfn "$timer_engine" "$AGENT_HOME/engine-live"
export ZF_ALERTS_FILE=$tmp/timer-alerts SYNC_RC=0 TIMER_RC=1
: > "$ZF_ALERTS_FILE"
: > "$PIN_CALLS"
c_timer_fail=$(commit timers-fail)
auto_pin_pass > "$tmp/timer-fail.out"
timer_fail_log=$logdir/${c_timer_fail:0:12}.log
grep -q "PINNED ${c_timer_fail:0:12}" "$tmp/timer-fail.out" || fail 'a timer reconciliation failure failed the pin'
[[ $(last) == "$c_timer_fail" ]] || fail 'a timer reconciliation failure did not advance auto-pin state'
[[ $(grep -Fc "$c_timer_fail" "$PIN_CALLS") == 1 ]] || fail 'a timer reconciliation failure retried the pin'
grep -Fq 'pipeline-timers: fixture reconciliation diagnostic' "$timer_fail_log" || fail 'the timer diagnostic was not kept in the pin log'
grep -Fq "TIMER-CONVERGE-FAILED sha=$c_timer_fail" "$timer_fail_log" || fail 'the timer failure marker was not kept in the pin log'
[[ $(grep -Fc "TIMER-CONVERGE-FAILED sha=$c_timer_fail" "$ZF_ALERTS_FILE") == 1 ]] || fail 'the timer failure did not create one alert with the candidate SHA'

export TIMER_RC=0
c_timer_success=$(commit timers-success)
auto_pin_pass > "$tmp/timer-success.out"
grep -q "PINNED ${c_timer_success:0:12}" "$tmp/timer-success.out" || fail 'successful timer reconciliation did not record PINNED'
[[ $(last) == "$c_timer_success" ]] || fail 'successful timer reconciliation did not advance auto-pin state'
! grep -Fq "sha=$c_timer_success" "$ZF_ALERTS_FILE" || fail 'successful timer reconciliation created a failure alert'

mkdir -p "$tmp/clone/engine" "$ZF_STATE_HOME/engine-pin-configs"
cp "$repo/engine/config.sh" "$tmp/clone/engine/config.sh"
timer_migration_version="$tmp/timer-migration-engine"
timer_migration_engine="$timer_migration_version/engine"
mkdir -p "$timer_migration_engine"
printf 'zenoforge_sha=%s\n' "$c4" > "$timer_migration_version/BUILD-INFO"
cat > "$timer_migration_engine/pipeline-timers.sh" <<'TIMERS'
set -euo pipefail
source "$ZF_AUTO_PIN_CLONE/engine/config.sh"
[[ "$ZF_REPO_DIR" == "$ZF_CONFIG_ROOT" && "$ZF_REPO_DIR" == "$ZF_STATE_HOME/engine-pin-configs/"* ]]
gate="$(zf_migration_gate_file)" || { echo 'lib.sh: could not resolve configured migration gate' >&2; exit 1; }
source "$gate"
[[ "${MIGRATION_GATE_LOADED:-}" == yes ]]
TIMERS
chmod +x "$timer_migration_engine/pipeline-timers.sh"
ln -sfn "$timer_migration_engine" "$AGENT_HOME/engine-live"
c_timer_migration=$(commit timer-migration-gate)
mkdir -p "$ZF_STATE_HOME/engine-pin-configs/$c_timer_migration"
printf '{"migration":{"gate":"scripts/release/lib-migration-gate.sh"}}\n' \
  > "$ZF_STATE_HOME/engine-pin-configs/$c_timer_migration/release.json"
mkdir -p "$ZF_STATE_HOME/engine-pin-configs/$c_timer_migration/scripts/release"
printf 'MIGRATION_GATE_LOADED=yes\n' \
  > "$ZF_STATE_HOME/engine-pin-configs/$c_timer_migration/scripts/release/lib-migration-gate.sh"
auto_pin_pass > "$tmp/timer-migration.out"
timer_migration_log=$logdir/${c_timer_migration:0:12}.log
grep -q "PINNED ${c_timer_migration:0:12}" "$tmp/timer-migration.out" || fail 'target migration gate resolution failed the pin'
! grep -Fq "TIMER-CONVERGE-FAILED sha=$c_timer_migration" "$timer_migration_log" \
  || fail 'timer reconciliation could not resolve the target migration gate from the pin snapshot'
[[ $(last) == "$c_timer_migration" ]] || fail 'migration gate timer reconciliation did not advance auto-pin state'

ln -sfn "$timer_engine" "$AGENT_HOME/engine-live"
export SYNC_RC=1 TIMER_RC=1
c_both_fail=$(commit engine-and-timer-fail)
auto_pin_pass > "$tmp/engine-and-timer-fail.out"
both_fail_log=$logdir/${c_both_fail:0:12}.log
grep -Fq "CONVERGE-FAILED ${c_both_fail:0:12}" "$both_fail_log" || fail 'an engine convergence failure lost its log marker'
export SYNC_RC=0
auto_pin_pass > "$tmp/engine-and-timer-fail-retry.out"
grep -Fq "CONVERGE-FAILED ${c_both_fail:0:12}" "$both_fail_log.1" || fail 'the convergence retry did not preserve the failed attempt log'
grep -Fq "TIMER-CONVERGE-FAILED sha=$c_both_fail" "$both_fail_log" || fail 'a timer reconciliation failure lost its distinct log marker'
grep -Fq "TIMER-CONVERGE-FAILED sha=$c_both_fail" "$ZF_ALERTS_FILE" || fail 'the timer alert was not distinguishable from engine convergence failure'
! grep -Eq '(^|[[:space:]])CONVERGE-FAILED([[:space:]]|$)' "$ZF_ALERTS_FILE" || fail 'the timer alert was labeled as an engine convergence failure'

: > "$PIN_CALLS"
: > "$PIN_SELECTOR_CALLS"
ZF_BUILD_ENGINE="$c1" auto_pin_pass > "$tmp/exact-selection.out"
grep -q "PINNED ${c1:0:12}" "$tmp/exact-selection.out" || fail 'configured exact SHA was not installed'
[[ $(last) == "$c1" ]] || fail 'configured exact SHA was not recorded'
[[ $(tr '\n' ' ' < "$PIN_CALLS") == "$c1 converge " ]] || fail 'configured exact SHA did not converge'
[[ $(cat "$PIN_SELECTOR_CALLS") == "$c1" ]] || fail 'configured selector was not passed to pin-vecta'

reseed_shas="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
export RESEED_CALLS=$tmp/reseed-calls RESEED_RC=$tmp/reseed-rc
mkdir -p "$tmp/clone/tools"
cat > "$tmp/clone/tools/pin-reseed.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$RESEED_CALLS"
[[ $1 == --check ]] && exit 0
exit "$(cat "$RESEED_RC")"
STUB
g init -q "$AGENT_HOME/checkout"; mkdir -p "$AGENT_HOME/checkout/.zenoforge"; echo v1 > "$AGENT_HOME/checkout/.zenoforge/policy.txt"
g -C "$AGENT_HOME/checkout" add -A; g -C "$AGENT_HOME/checkout" commit -qm v1
auto_pin_active_sha() { printf '%s\n' "$RESEED_ACTIVE"; }
for RESEED_ACTIVE in $reseed_shas; do
  mkdir -p "$ZF_STATE_HOME/engine-pin-configs/$RESEED_ACTIVE"
  echo '{"seed":"0000000000000000000000000000000000000000"}' > "$ZF_STATE_HOME/engine-pin-configs/$RESEED_ACTIVE/build.json"
  echo 0 > "$RESEED_RC"; : > "$RESEED_CALLS"
  auto_pin_reseed_active 2>/dev/null
  [[ $(tr '\n' ';' < "$RESEED_CALLS") == "$RESEED_ACTIVE $AGENT_HOME/checkout;" ]] \
    || fail "a re-seed that applied still raised the drift check for ${RESEED_ACTIVE:0:12}: $(tr '\n' ';' < "$RESEED_CALLS")"
  echo 1 > "$RESEED_RC"; : > "$RESEED_CALLS"
  auto_pin_reseed_active 2>/dev/null
  [[ $(tr '\n' ';' < "$RESEED_CALLS") == "$RESEED_ACTIVE $AGENT_HOME/checkout;--check $RESEED_ACTIVE $AGENT_HOME/checkout;" ]] \
    || fail "a failed re-seed did not raise the drift check for ${RESEED_ACTIVE:0:12}: $(tr '\n' ';' < "$RESEED_CALLS")"
done

echo "auto-pin.test.sh: ok"
