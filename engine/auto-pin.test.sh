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
[[ ! -e "$PIN_RC.rate" ]] || echo 'pin-vecta: GraphQL: API rate limit already exceeded' >&2
exit "$(cat "$PIN_RC" 2>/dev/null || echo 0)"
STUB
cat > "$tmp/work/tools/pin-fail-triage.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s %s\n' "$3" "$5" >> "$TRIAGE_CALLS"
: > "$4.pin-fail-triaged"
STUB
commit() { echo "$1" > "$tmp/work/f"; g -C "$tmp/work" add -A; g -C "$tmp/work" commit -qm "$1"; g -C "$tmp/work" push -q origin main; g -C "$tmp/work" rev-parse HEAD; }
c1=$(commit one)
g clone -q "$tmp/origin.git" "$tmp/clone"
mkdir -p "$tmp/clone/engine"
cat > "$tmp/clone/engine/engine-sync.sh" <<'SYNC'
#!/usr/bin/env bash
[[ "$ZF_REPO_DIR" == "$AGENT_HOME/checkout" ]] || exit 97
echo converge >> "$PIN_CALLS"
SYNC
cp "$repo/engine/engine-pin.sh" "$tmp/clone/engine/engine-pin.sh"
chmod +x "$tmp/clone/engine/engine-sync.sh"
git init -q --bare "$tmp/product-origin.git"
g -C "$tmp/product-origin.git" symbolic-ref HEAD refs/heads/main
git init -q "$tmp/agent/checkout"; g -C "$tmp/agent/checkout" checkout -q -b main
g -C "$tmp/agent/checkout" remote add origin "$tmp/product-origin.git"
mkdir -p "$tmp/agent/checkout/.zenoforge/build"
: > "$tmp/agent/checkout/.zenoforge/build/intended-changes.tsv"
printf '#!/usr/bin/env bash\necho converge >> "$PIN_CALLS"\n' > "$tmp/agent/checkout/.zenoforge/build/engine-sync.sh"; chmod +x "$tmp/agent/checkout/.zenoforge/build/engine-sync.sh"
mkdir -p "$tmp/agent/engine-live"; printf '#!/usr/bin/env bash\necho wrapper >> "$PIN_CALLS"\n' > "$tmp/agent/engine-live/engine-sync.sh"; chmod +x "$tmp/agent/engine-live/engine-sync.sh"
g -C "$tmp/agent/checkout" add -A; g -C "$tmp/agent/checkout" commit -qm baseline
g -C "$tmp/agent/checkout" push -q -u origin main; g -C "$tmp/agent/checkout" fetch -q origin main
g clone -q "$tmp/product-origin.git" "$tmp/product-writer"
product_commit() { echo "$1" > "$tmp/product-writer/product-state"; g -C "$tmp/product-writer" add -A; g -C "$tmp/product-writer" commit -qm "$1"; g -C "$tmp/product-writer" push -q origin main; g -C "$tmp/product-writer" rev-parse HEAD; }

export ZF_AUTO_PIN_HOME=$tmp/home ZF_STATE_HOME=$tmp/zenoforge-state AGENT_HOME=$tmp/agent ZF_AUTO_PIN_CLONE=$tmp/clone ZF_AUTO_PIN_TOOL_CLONE=$tmp/missing-tool-clone ZF_AUTO_PIN_IDLE_SECS=0 ZF_AUTO_PIN_RETRY_SECS=0.2 ZF_AUTO_PIN_RATE_SECS=0.1
export GH_KEY_CACHE_DIR=$tmp/gh-key-cache
export ZF_AUTO_PIN_PSI_FILE=$tmp/cpu-pressure ZF_AUTO_PIN_LOAD_WAIT_SECS=900
printf 'some avg10=0 avg60=0 avg300=0 total=1\n' > "$ZF_AUTO_PIN_PSI_FILE"
export PIN_CALLS=$tmp/calls PIN_RC=$tmp/rc TRIAGE_CALLS=$tmp/triage-calls
export PIN_ARGS=$tmp/pin-args
unset ZF_AUTO_PIN_PRODUCT_FETCH_SECS
REAL_GIT=$(command -v git); export REAL_GIT PRODUCT_PROBE_CALLS=$tmp/product-probes AUTO_PIN_MAIN_FETCH_CALLS=$tmp/main-fetches
mkdir -p "$tmp/bin"; : > "$PRODUCT_PROBE_CALLS" "$AUTO_PIN_MAIN_FETCH_CALLS"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/systemctl"; chmod +x "$tmp/bin/systemctl"
cat > "$tmp/bin/git" <<'STUB'
#!/usr/bin/env bash
if [[ "${1-}" == -C && "${2-}" == "$AGENT_HOME/checkout" && "${3-}" == ls-remote ]]; then
  echo probe >> "$PRODUCT_PROBE_CALLS"
fi
if [[ "${1-}" == -C && "${2-}" == "$ZF_AUTO_PIN_CLONE" && "${3-}" == fetch ]]; then
  echo fetch >> "$AUTO_PIN_MAIN_FETCH_CALLS"
fi
exec "$REAL_GIT" "$@"
STUB
chmod +x "$tmp/bin/git"; PATH="$tmp/bin:$PATH"; export PATH
mkdir -p "$ZF_AUTO_PIN_HOME/auto-pin-logs"; echo "$c1" > "$ZF_AUTO_PIN_HOME/auto-pin.last"; : > "$PIN_CALLS"; : > "$TRIAGE_CALLS"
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
product_probe_count() { wc -l < "$PRODUCT_PROBE_CALLS"; }
auto_pin_main_fetch_count() { wc -l < "$AUTO_PIN_MAIN_FETCH_CALLS"; }
wait_for_product_probes() {
  local expected=$1
  for _ in {1..200}; do
    [[ $(product_probe_count) -ge $expected ]] && return 0
    sleep 0.05
  done
  return 1
}
wait_for_main_fetches() {
  local expected=$1
  for _ in {1..200}; do
    [[ $(auto_pin_main_fetch_count) -ge $expected ]] && return 0
    sleep 0.05
  done
  return 1
}

migration_home="$tmp/migration-agent"
migration_active=$(printf '%040d' 1)
migration_desired=$(printf '%040d' 2)
mkdir -p "$migration_home/checkout/.zenoforge/build" \
  "$migration_home/engine-versions/$migration_active/engine" \
  "$migration_home/engine-versions/$migration_desired/engine" \
  "$migration_home/engine-pin-configs/$migration_desired"
printf '{"engine":"%s","hook":".zenoforge/build/engine-sync.sh"}\n' "$migration_active" \
  > "$migration_home/checkout/.zenoforge/build.json"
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
[[ $(last) == "$c2" ]] || fail "failed commit not skipped: $(last)"
auto_pin_pass > /dev/null; [[ $(last) == "$c4" ]] || fail "second pass did not pin main's head: $(last)"
auto_pin_pass > /dev/null; [[ $(last) == "$c4" ]] || fail 'idle pass moved state'
[[ $(grep -Fc "$c2 1" "$TRIAGE_CALLS") == 1 ]] || fail 'failed pin did not call triage once'
! grep -Fq "$c4 " "$TRIAGE_CALLS" || fail 'successful pin called triage'
grep -Fq "$c4 $AGENT_HOME/checkout --engine-pin" "$PIN_ARGS" || fail 'auto-pin did not publish through external engine-pin state'
! grep -qx wrapper "$PIN_CALLS" || fail 'a successful pin called the current live engine wrapper'
[[ $(tr '\n' ' ' < "$PIN_CALLS") == "$c2 $c4 converge " ]] || fail "calls: $(tr '\n' ' ' < "$PIN_CALLS")"
# a batch of three merges since the last pin is pinned once, at the newest (ruling zenoforge-batch-land-2026-11-08)
: > "$PIN_CALLS"; b1=$(commit batch1); b2=$(commit batch2); b3=$(commit batch3)
auto_pin_pass > /dev/null; [[ $(last) == "$b3" ]] || fail "batch pass did not pin the newest: $(last)"
[[ $(tr '\n' ' ' < "$PIN_CALLS") == "$b3 converge " ]] || fail "batch calls: $(tr '\n' ' ' < "$PIN_CALLS")"
c4=$b3  # later cases continue from the batch head

# a pin refused for a dirty checkout is retried once the tree clears, with no new main commit
g -C "$tmp/agent/checkout" init -q
: > "$PIN_CALLS"; c5=$(commit five); echo 1 > "$PIN_RC"
sed -i '2i echo "pin-vecta: source checkout has changes; commit or clear them"' "$tmp/clone/tools/pin-vecta.sh" 2>/dev/null || :
touch "$tmp/agent/checkout/dirty"
auto_pin_pass > "$tmp/out" & pass=$!
sleep 1
kill -0 "$pass" 2>/dev/null || fail 'a dirty checkout ended the wait'
[[ $(last) == "$c4" ]] || fail 'state moved on a dirty checkout'
g -C "$tmp/agent/checkout" add -A; g -C "$tmp/agent/checkout" commit -qm clean
wait "$pass" || fail 'retry pass returned non-zero'
[[ $(last) == "$c4" ]] || fail 'state moved before the retry pinned'
echo 0 > "$PIN_RC"
auto_pin_pass > /dev/null; [[ $(last) == "$c5" ]] || fail "retry did not pin the same commit: $(last)"
[[ $(grep -c "$c5" "$PIN_CALLS") == 2 ]] || fail "calls: $(tr '\n' ' ' < "$PIN_CALLS")"
cat > "$tmp/clone/tools/pin-vecta.sh" <<'STUB'
#!/usr/bin/env bash
target_origin=$(git -C "$AGENT_HOME/checkout" remote get-url origin)
target_main=$(git ls-remote --heads "$target_origin" refs/heads/main | awk '$2 == "refs/heads/main" { print $1 }')
[[ -z $target_main ]] || printf 'pin-vecta: target-main=%s\n' "$target_main"
echo "$1" >> "$PIN_CALLS"; [[ ! -e "$PIN_RC.rate" ]] || echo 'pin-vecta: GraphQL: API rate limit already exceeded' >&2; exit "$(cat "$PIN_RC" 2>/dev/null || echo 0)"
STUB

# A product origin/main move retries this main commit once, even when the checked-out product HEAD stays put.
: > "$PIN_CALLS"; c_product=$(commit product-main-wakeup); echo 1 > "$PIN_RC"
export ZF_AUTO_PIN_PRODUCT_FETCH_SECS=600; retry=2; rm -f "$product_fetch_time"
product_head_before=$(g -C "$tmp/agent/checkout" rev-parse origin/main)
vecta_head_before=$(g -C "$tmp/agent/checkout" rev-parse HEAD)
auto_pin_pass > "$tmp/out" & pass=$!
wait_for_pin_calls "$c_product" 1 || fail 'product-main case did not start its failed pin'
product_head_after=$(product_commit product-only-fix)
[[ $(g -C "$tmp/agent/checkout" rev-parse HEAD) == "$vecta_head_before" ]] || fail 'product publisher moved the checked-out VectA HEAD'
wait_for_pass_exit "$pass" || fail 'product origin/main move did not return to retry the same commit'
wait "$pass" || fail 'product-main retry signal returned non-zero'
grep -Fq "RETRY-PRODUCT-MAIN from=$product_head_before to=$product_head_after commit=$c_product" "$tmp/out" || fail 'product retry log did not name both heads'
[[ $(last) == "$c5" ]] || fail 'state moved before the product-main retry pinned'
# A restarted daemon fetches the same product head but the persisted marker prevents another retry.
export ZF_AUTO_PIN_PRODUCT_FETCH_SECS=0; retry=0.2
fetches_before=$(product_probe_count)
(
  source "$repo/tools/auto-pin.sh"
  auto_pin_pass
) > "$tmp/restart-out" & pass=$!
wait_for_pin_calls "$c_product" 2 || fail 'restarted product-main pass did not run its pin'
wait_for_product_probes "$((fetches_before + 1))" || fail 'restarted product-main pass did not fetch the same head'
sleep 0.5
kill -0 "$pass" 2>/dev/null || fail 'restarted pass retried the unchanged product head'
! grep -q RETRY-PRODUCT-MAIN "$tmp/restart-out" || fail 'restart retried the same product head again'
[[ $(grep -Fc "$c_product" "$PIN_CALLS") == 2 ]] || fail 'unchanged product head caused another pin'
[[ $(grep -Fc "$c_product 1" "$TRIAGE_CALLS") == 1 ]] || fail 'same failed head called triage again'
c_product_next=$(commit after-product-wakeup)
wait "$pass" || fail 'same-product-head wait did not end after engine main advanced'
[[ $(last) == "$c_product" ]] || fail 'product-wakeup failure was not skipped when engine main advanced'
echo 0 > "$PIN_RC"; auto_pin_pass > /dev/null
[[ $(last) == "$c_product_next" ]] || fail 'engine main advance after product refusal did not pin'

# A refusal can retry for three changed product heads; a fourth head change waits for engine main.
: > "$PIN_CALLS"; c_product_cap=$(commit product-main-retry-cap); echo 1 > "$PIN_RC"
retry=1; export ZF_AUTO_PIN_PRODUCT_FETCH_SECS=0
for attempt in 1 2 3; do
  auto_pin_pass > "$tmp/product-cap-$attempt.out" & pass=$!
  wait_for_pin_calls "$c_product_cap" "$attempt" || fail "product retry cap attempt $attempt did not pin"
  cap_head=$(product_commit "product-cap-$attempt")
  wait_for_pass_exit "$pass" || fail "product retry cap attempt $attempt did not return on a changed head"
  wait "$pass" || fail "product retry cap attempt $attempt returned non-zero"
  grep -Fq "RETRY-PRODUCT-MAIN" "$tmp/product-cap-$attempt.out" || fail "product retry cap attempt $attempt did not log a wake"
done
auto_pin_pass > "$tmp/product-cap-fourth.out" & pass=$!
wait_for_pin_calls "$c_product_cap" 4 || fail 'fourth product-cap pin did not run'
fetches_before=$(product_probe_count)
product_commit product-cap-four
wait_for_product_probes "$((fetches_before + 1))" || fail 'fourth product head was not fetched'
sleep 0.2
kill -0 "$pass" 2>/dev/null || fail 'fourth product head change returned from the refusal wait'
! grep -q RETRY-PRODUCT-MAIN "$tmp/product-cap-fourth.out" || fail 'fourth product head change retried the pin'
[[ $(grep -Fc "$c_product_cap" "$PIN_CALLS") == 4 ]] || fail 'fourth product head change ran an extra pin'
[[ $(ls "$ZF_AUTO_PIN_HOME/auto-pin-logs/${c_product_cap:0:12}.log".product-main-*-retried 2>/dev/null | wc -l) == 3 ]] || fail 'product-main retry markers did not stop at three'
c_product_cap_next=$(commit after-product-retry-cap)
wait "$pass" || fail 'product retry cap wait did not end after engine main advanced'
[[ $(last) == "$c_product_cap" ]] || fail 'product retry cap failure was not skipped on engine main advance'
echo 0 > "$PIN_RC"; auto_pin_pass > /dev/null
[[ $(last) == "$c_product_cap_next" ]] || fail 'engine main advance after product retry cap did not pin'
retry=0.2; export ZF_AUTO_PIN_PRODUCT_FETCH_SECS=600

# The default 10-minute interval allows only one product ref probe across repeated wait-loop passes.
unset ZF_AUTO_PIN_PRODUCT_FETCH_SECS; retry=0.2; rm -f "$product_fetch_time"
: > "$PIN_CALLS"; c_product_throttle=$(commit product-fetch-throttle); echo 1 > "$PIN_RC"
fetches_before=$(product_probe_count)
main_fetches_before=$(auto_pin_main_fetch_count)
auto_pin_pass > "$tmp/product-throttle.out" & pass=$!
wait_for_pin_calls "$c_product_throttle" 1 || fail 'product throttle case did not start its failed pin'
wait_for_product_probes "$((fetches_before + 1))" || fail 'product throttle case did not perform its first remote ref probe'
wait_for_main_fetches "$((main_fetches_before + 3))" || fail "product throttle case did not run two wait-loop passes: before=$main_fetches_before actual=$(auto_pin_main_fetch_count)"
[[ $(product_probe_count) == $((fetches_before + 1)) ]] || fail 'product ref probe ran more than once inside the throttle interval'
kill -0 "$pass" 2>/dev/null || fail 'product throttle case ended before engine main advanced'
! grep -q RETRY-PRODUCT-MAIN "$tmp/product-throttle.out" || fail 'unchanged product head woke the throttle case'
c_product_throttle_next=$(commit after-product-fetch-throttle)
wait "$pass" || fail 'product throttle wait did not end after engine main advanced'
[[ $(last) == "$c_product_throttle" ]] || fail 'throttle refusal was not skipped when engine main advanced'
echo 0 > "$PIN_RC"; auto_pin_pass > /dev/null
[[ $(last) == "$c_product_throttle_next" ]] || fail 'engine main advance after product throttle did not pin'

# A failed bounded fetch is logged once and cannot use a changed stale tracking ref to wake a retry.
export ZF_AUTO_PIN_PRODUCT_FETCH_SECS=600; retry=1; rm -f "$product_fetch_time"
product_origin_url=$(g -C "$tmp/agent/checkout" remote get-url origin)
product_bad_old=$(g -C "$tmp/agent/checkout" rev-parse origin/main)
product_bad_head=$(product_commit product-head-after-fetch-failure)
g -C "$tmp/agent/checkout" fetch -q origin main
g -C "$tmp/agent/checkout" update-ref refs/remotes/origin/main "$product_bad_old" || fail 'could not restore the old product tracking ref'
g -C "$tmp/agent/checkout" remote set-url origin "$tmp/missing-product-origin.git"
: > "$PIN_CALLS"; c_product_fetch_failed=$(commit product-fetch-failed); echo 1 > "$PIN_RC"
fetches_before=$(product_probe_count)
auto_pin_pass > "$tmp/product-fetch-failed.out" & pass=$!
wait_for_pin_calls "$c_product_fetch_failed" 1 || fail 'bad-origin case did not start its failed pin'
for _ in {1..200}; do grep -q PIN-FAILED "$tmp/product-fetch-failed.out" && break; sleep 0.05; done
grep -q PIN-FAILED "$tmp/product-fetch-failed.out" || fail 'bad-origin pin failure was not recorded'
g -C "$tmp/agent/checkout" update-ref refs/remotes/origin/main "$product_bad_head" || fail 'could not stage a changed stale tracking ref'
wait_for_product_probes "$((fetches_before + 1))" || fail 'bad-origin case did not attempt the product ref probe'
sleep 0.2
[[ $(grep -c PRODUCT-REF-PROBE-FAILED "$tmp/product-fetch-failed.out") == 1 ]] || fail 'failed product ref probe did not log exactly one failure line'
! grep -q RETRY-PRODUCT-MAIN "$tmp/product-fetch-failed.out" || fail 'failed product ref probe treated the stale ref change as a product wake'
kill -0 "$pass" 2>/dev/null || fail 'bad-origin failure did not remain waiting'
kill "$pass" 2>/dev/null || :; wait "$pass" 2>/dev/null || :
g -C "$tmp/agent/checkout" remote set-url origin "$product_origin_url"
g -C "$tmp/agent/checkout" fetch -q origin main
c_product_fetch_failed_next=$(commit after-product-fetch-failure)
echo 0 > "$PIN_RC"; auto_pin_pass > /dev/null
[[ $(last) == "$c_product_fetch_failed_next" ]] || fail 'engine main advance after failed product ref probe did not pin'
retry=0.2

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

# With no VectA checkout or product origin/main movement, a refusal waits and is not retried.
: > "$PIN_CALLS"; c8=$(commit vecta-stays-put); echo 1 > "$PIN_RC"
product_unchanged=$(g -C "$tmp/agent/checkout" rev-parse origin/main)
auto_pin_pass > "$tmp/out" & pass=$!
wait_for_pin_calls "$c8" 1 || fail 'unchanged-head case did not start its failed pin'
sleep 0.5
kill -0 "$pass" 2>/dev/null || fail 'a refusal with no VectA head move ended the wait'
[[ $(grep -Fc "$c8" "$PIN_CALLS") == 1 ]] || fail 'a refusal with no VectA head move retried'
[[ $(g -C "$tmp/agent/checkout" rev-parse origin/main) == "$product_unchanged" ]] || fail 'product origin/main moved in the unchanged-head case'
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
export ZF_AUTO_PIN_PRODUCT_FETCH_SECS=99999
date +%s > "$product_fetch_time"
echo 0 > "$PIN_RC"
# The pin also moves the shared tool clone (ZF_AUTO_PIN_TOOL_CLONE) to the pinned commit; the sync never fails or undoes the pin (row 887).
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

echo "auto-pin.test.sh: ok"
