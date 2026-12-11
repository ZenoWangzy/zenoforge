#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/auto-pin-zero-vecta-writes.XXXXXXXX")
cleanup_zero_vecta_test() {
  chmod -R u+w -- "$tmp" 2>/dev/null || :
  rm -rf -- "$tmp"
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_zero_vecta_test EXIT
mkdir -p "$tmp/bin" "$tmp/tmp"
export TMPDIR="$tmp/tmp" PATH="$tmp/bin:$PATH"
fail() { echo "auto-pin-zero-vecta-writes.test.sh: $*" >&2; exit 1; }
g() { git -c user.name='fixture' -c user.email='fixture@example.invalid' "$@"; }
git_manifest() {
  find "$1/.git" -printf '%y %p %s %T@\n' | LC_ALL=C sort
  find "$1/.git" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
}
capture_synthetic_target_state() {
  before_synthetic_target_head=$(git -C "$synthetic_target_checkout" rev-parse HEAD)
  before_synthetic_target_refs=$(git -C "$synthetic_target_checkout" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)
  before_synthetic_target_commits=$(git -C "$synthetic_target_checkout" rev-list --all | LC_ALL=C sort)
  before_synthetic_target_manifest=$(git_manifest "$synthetic_target_checkout")
  before_synthetic_target_origin_refs=$(git --git-dir="$synthetic_target_origin" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)
  before_synthetic_target_origin_commits=$(git --git-dir="$synthetic_target_origin" rev-list --all | LC_ALL=C sort)
}
assert_synthetic_target_unchanged() {
  local label=$1
  [[ "$(git -C "$synthetic_target_checkout" rev-parse HEAD)" == "$before_synthetic_target_head" ]] || fail "$label: synthetic target checkout HEAD changed"
  [[ "$(git -C "$synthetic_target_checkout" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)" == "$before_synthetic_target_refs" ]] \
    || fail "$label: synthetic target checkout refs changed"
  [[ "$(git -C "$synthetic_target_checkout" rev-list --all | LC_ALL=C sort)" == "$before_synthetic_target_commits" ]] || fail "$label: synthetic target checkout gained commits"
  [[ "$(git --git-dir="$synthetic_target_origin" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)" == "$before_synthetic_target_origin_refs" ]] \
    || fail "$label: synthetic target fixture remote refs changed"
  [[ "$(git --git-dir="$synthetic_target_origin" rev-list --all | LC_ALL=C sort)" == "$before_synthetic_target_origin_commits" ]] || fail "$label: synthetic target fixture remote gained commits"
  [[ "$(GIT_OPTIONAL_LOCKS=0 git -C "$synthetic_target_checkout" status --porcelain)" == '' ]] || fail "$label: synthetic target checkout is dirty"
  [[ "$(git_manifest "$synthetic_target_checkout")" == "$before_synthetic_target_manifest" ]] || fail "$label: synthetic target local Git files changed"
}
assert_zero_synthetic_target_writes() {
  local label=$1
  [[ ! -s "$GH_WRITES" ]] || fail "$label: auto-pin attempted a GitHub write: $(cat -- "$GH_WRITES")"
  assert_synthetic_target_unchanged "$label"
}
run_failed_auto_pin() {
  local label=$1 output=$2 pass
  rm -f -- "$ZF_AUTO_PIN_HOME/auto-pin.stop" "$output"
  auto_pin_pass > "$output" 2>&1 &
  pass=$!
  for _ in {1..600}; do
    grep -q 'PIN-FAILED' "$output" 2>/dev/null && break
    sleep 0.05
  done
  if ! grep -q 'PIN-FAILED' "$output" 2>/dev/null; then
    : > "$ZF_AUTO_PIN_HOME/auto-pin.stop"
    wait "$pass" || :
    fail "$label: auto-pin did not report PIN-FAILED"
  fi
  : > "$ZF_AUTO_PIN_HOME/auto-pin.stop"
  wait "$pass" || fail "$label: auto-pin failure pass did not finish"
  rm -f -- "$ZF_AUTO_PIN_HOME/auto-pin.stop"
}

cat > "$tmp/bin/systemd-run" <<'SYSTEMD'
#!/usr/bin/env bash
set -euo pipefail
while (($#)) && [[ "$1" != -- ]]; do shift; done
[[ $# -gt 1 ]] || exit 2
shift
exec "$@"
SYSTEMD
chmod +x "$tmp/bin/systemd-run"

export GH_CALLS="$tmp/gh.calls" GH_WRITES="$tmp/gh.writes"
synthetic_engine_repository=example-owner/engine-fixture
export GH_REPO="$synthetic_engine_repository" ZF_SYNTHETIC_ENGINE_REPOSITORY="$synthetic_engine_repository"
: > "$GH_CALLS" "$GH_WRITES"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
reject_write() {
  printf '%s\n' "$*" >> "$GH_WRITES"
  : > "$ZF_AUTO_PIN_HOME/auto-pin.stop"
  echo 'fixture rejects GitHub writes' >&2
  exit 90
}
printf '%s\n' "$*" >> "$GH_CALLS"
api_route=${6:-}
api_route=${api_route//\{owner\}/${GH_REPO%%/*}}
api_route=${api_route//\{repo\}/${GH_REPO#*/}}
if [[ ${1:-} == api && $# == 6 && ${2:-} == --method && ${3:-} == GET \
  && ${4:-} == --paginate && ${5:-} == --slurp \
  && "$api_route" == "repos/$ZF_SYNTHETIC_ENGINE_REPOSITORY/actions/runs?head_sha="* ]]; then
  if [[ ${PIN_FAILURE_MODE:-} == anchor || ${PIN_FAILURE_MODE:-} == conflict ]]; then
    : > "$ZF_AUTO_PIN_HOME/auto-pin.stop"
  fi
  printf '%s\n' '[{"workflow_runs":[]}]'
  exit 0
fi
reject_write "$@"
GH
chmod +x "$tmp/bin/gh"
export GH="$tmp/bin/gh"

engine_origin="$tmp/zenoforge-origin.git"
engine_source="$tmp/zenoforge-source"
engine_clone="$tmp/zenoforge-clone"
git init -q --bare "$engine_origin"
git init -q --initial-branch=main "$engine_source"
g -C "$engine_source" remote add origin "$engine_origin"
mkdir -p "$engine_source/tools" "$engine_source/engine/lib.d" "$engine_source/engine/release" "$engine_source/engine" \
  "$engine_source/.zenoforge/build/pack/scripts/agent" "$engine_source/.zenoforge/build/pack/scripts/zenoforge-pack"
cp "$repo/tools/auto-pin.sh" "$repo/tools/pin-vecta.sh" "$repo/tools/pin-fail-triage.sh" "$engine_source/tools/"
cat > "$engine_source/tools/pin-vecta.sh" <<'PIN'
#!/usr/bin/env bash
if [[ -n "${PIN_CHANNEL_PROMOTE_TO:-}" ]]; then
  ZF_ENGINE_CHANNEL_REMOTE="$ZF_ENGINE_CHANNEL_REMOTE" bash "$AUTO_PIN_TEST_REPO/engine/release/channel.sh" \
    promote stable "$PIN_CHANNEL_PROMOTE_TO" 'move channel after selection resolution'
fi
exec "${PIN_VECTA_REAL:?}" "$@"
PIN
chmod +x "$engine_source/tools/pin-vecta.sh"
cp "$repo/engine/engine-pin.sh" "$engine_source/engine/engine-pin.sh"
cp "$repo/engine/lib.d/transport.sh" "$engine_source/engine/lib.d/transport.sh"
cp "$repo/engine/lib.d/gh-key-cache.sh" "$engine_source/engine/lib.d/gh-key-cache.sh"
cp "$repo/engine/release/channel.sh" "$engine_source/engine/release/channel.sh"
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"fixture"}\n' > "$engine_source/.zenoforge/build.json"
printf '#!/usr/bin/env bash\nexit 0\n' > "$engine_source/.zenoforge/build/engine-sync.sh"
chmod +x "$engine_source/.zenoforge/build/engine-sync.sh"
printf '{"fixture":"old"}\n' > "$engine_source/engine/hotfix.json"
cat > "$engine_source/engine/engine-sync.sh" <<'SYNC'
#!/usr/bin/env bash
set -euo pipefail
[[ ${1:-} == --converge ]] || exit 2
engine_sha=$(cat "$ZF_STATE_HOME/engine-pin")
mkdir -p "$AGENT_HOME/engine-versions/$engine_sha/engine"
printf 'zenoforge_sha=%s\n' "$engine_sha" > "$AGENT_HOME/engine-versions/$engine_sha/BUILD-INFO"
ln -sfn "engine-versions/$engine_sha/engine" "$AGENT_HOME/.engine-live.$$.tmp"
mv -Tf "$AGENT_HOME/.engine-live.$$.tmp" "$AGENT_HOME/engine-live"
printf 'converged %s\n' "$*" >> "${PIN_CONVERGE_CALLS:?}"
SYNC
chmod +x "$engine_source/engine/engine-sync.sh"
g -C "$engine_source" add -A
g -C "$engine_source" commit -qm 'fixture: engine baseline'
base_engine=$(git -C "$engine_source" rev-parse HEAD)
g -C "$engine_source" push -q -u origin main
g clone -q "$engine_origin" "$engine_clone"
printf '{"fixture":"new"}\n' > "$engine_source/engine/hotfix.json"
g -C "$engine_source" add -A
g -C "$engine_source" commit -qm 'fixture: engine update'
candidate_engine=$(git -C "$engine_source" rev-parse HEAD)
g -C "$engine_source" push -q origin main
channel_store="$tmp/release-channels.git"
git init --bare -q "$channel_store"
ZF_ENGINE_CHANNEL_REMOTE="$channel_store" bash "$repo/engine/release/channel.sh" init \
  "$base_engine" "$candidate_engine" 'initialize auto-pin channel fixture'

synthetic_target_origin="$tmp/synthetic-target-origin.git"
synthetic_target_checkout="$tmp/agent/synthetic-target-checkout"
git init -q --bare "$synthetic_target_origin"
git init -q --initial-branch=main "$synthetic_target_checkout"
g -C "$synthetic_target_checkout" remote add origin "$synthetic_target_origin"
mkdir -p "$synthetic_target_checkout/.zenoforge/build/pack/scripts/zenoforge-pack"
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$base_engine" \
  > "$synthetic_target_checkout/.zenoforge/build.json"
printf '#!/usr/bin/env bash\nexit 0\n' > "$synthetic_target_checkout/.zenoforge/build/engine-sync.sh"
chmod +x "$synthetic_target_checkout/.zenoforge/build/engine-sync.sh"
cat > "$synthetic_target_checkout/.zenoforge/build/pack/scripts/zenoforge-pack/merge-lane-synthetic-target-gate.test.sh" <<'GATE'
#!/usr/bin/env bash
set -euo pipefail
[[ "$PWD" == "$ZF_REPO_DIR" ]]
[[ "$(jq -r .engine "$ZF_REPO_DIR/.zenoforge/build.json")" == "${PIN_EXPECTED_ENGINE:?}" ]]
printf 'synthetic target gate passed\n' >> "${SYNTHETIC_TARGET_GATE_CALLS:?}"
GATE
chmod +x "$synthetic_target_checkout/.zenoforge/build/pack/scripts/zenoforge-pack/merge-lane-synthetic-target-gate.test.sh"
g -C "$synthetic_target_checkout" add -A
g -C "$synthetic_target_checkout" commit -qm 'fixture: synthetic target baseline'
g -C "$synthetic_target_checkout" push -q -u origin main

cat > "$tmp/bin/engine-sync" <<'SYNC'
#!/usr/bin/env bash
set -euo pipefail
[[ ${ZF_PIN_PATH:-} == 1 ]] || { echo 'engine-sync fixture serves only the pin path (pin-build.sh)' >&2; exit 2; }
case "${1:-}" in
  --build)
    engine_sha=$2
    product_sha=$3
    out_root=$5
    version="$out_root/${engine_sha:0:12}-fixture"
    mkdir -p "$version/engine"
    git -C "${ZF_LOCAL_CLONE:?}" show "$engine_sha:engine/hotfix.json" > "$version/engine/hotfix.json"
    : > "$version/PACK-FILES"
    printf 'zenoforge_sha=%s\nproduct_sha=%s\n' "$engine_sha" "$product_sha" > "$version/BUILD-INFO"
    cat > "$version/engine/engine-sync.sh" <<'PREFLIGHT'
#!/usr/bin/env bash
set -euo pipefail
[[ ${1:-} == --preflight ]]
if [[ ${PIN_FAILURE_MODE:-} == anchor ]]; then
  echo 'engine/example.sh: expected one patch anchor, found 0' >&2
  exit 1
fi
echo 'publish-preflight: OK'
PREFLIGHT
    chmod +x "$version/engine/engine-sync.sh"
    chmod -R a-w "$version"
    ;;
  --check) [[ -f "$2/BUILD-INFO" ]] ;;
  *) echo "unexpected engine-sync mode: ${1:-<none>}" >&2; exit 2 ;;
esac
SYNC
chmod +x "$tmp/bin/engine-sync"

export AGENT_HOME="$tmp/agent" ZF_AUTO_PIN_HOME="$tmp/zenoforge-home" ZF_STATE_HOME="$tmp/zenoforge-state"
export AUTO_PIN_TEST_REPO="$repo"
export PIN_VECTA_REAL="$repo/tools/pin-vecta.sh"
export ZF_AUTO_PIN_CLONE="$engine_clone" ZF_AUTO_PIN_TOOL_CLONE="$tmp/no-tool-clone"
export ZF_AUTO_PIN_IDLE_SECS=0 ZF_AUTO_PIN_RETRY_SECS=0.1 ZF_AUTO_PIN_LOAD_WAIT_SECS=0
export ZF_AUTO_PIN_PSI_FILE="$tmp/cpu-pressure" ZF_ENGINE_SYNC="$tmp/bin/engine-sync"
export ZF_ENGINE_CHANNEL_REMOTE="$channel_store"
export ZF_AUTO_PIN_CHANNEL_REFRESH_SECS=300
export PIN_EXPECTED_ENGINE="$candidate_engine" PIN_CONVERGE_CALLS="$tmp/converge.calls" SYNTHETIC_TARGET_GATE_CALLS="$tmp/gate.calls"
mkdir -p "$AGENT_HOME/engine-versions/$base_engine/engine"
printf 'zenoforge_sha=%s\n' "$base_engine" > "$AGENT_HOME/engine-versions/$base_engine/BUILD-INFO"
ln -s "engine-versions/$base_engine/engine" "$AGENT_HOME/engine-live"
printf 'some avg10=0 avg60=0 avg300=0 total=0\n' > "$ZF_AUTO_PIN_PSI_FILE"
: > "$PIN_CONVERGE_CALLS" "$SYNTHETIC_TARGET_GATE_CALLS"
mkdir -p "$ZF_AUTO_PIN_HOME"
mkdir -p "$AGENT_HOME/engine-versions/$base_engine/engine"
printf 'zenoforge_sha=%s\n' "$base_engine" > "$AGENT_HOME/engine-versions/$base_engine/BUILD-INFO"
ln -s "engine-versions/$base_engine/engine" "$AGENT_HOME/engine-live"
source "$repo/tools/auto-pin.sh"

capture_synthetic_target_state

mv -- "$synthetic_target_checkout" "$tmp/synthetic-target-checkout-hidden"
set +e
timeout 20 bash -c 'source "$AUTO_PIN_TEST_REPO/tools/auto-pin.sh"; auto_pin_pass' > "$tmp/no-touch.out" 2>&1
no_touch_rc=$?
set -e
mv -- "$tmp/synthetic-target-checkout-hidden" "$synthetic_target_checkout"
((no_touch_rc == 0)) || { cat "$tmp/no-touch.out" >&2; fail 'pin touched the absent synthetic target checkout'; }
grep -Fq "PINNED ${candidate_engine:0:12}" "$tmp/no-touch.out" || fail 'pin did not succeed without the synthetic target checkout'
assert_zero_synthetic_target_writes no-touch

cp -- "$tmp/no-touch.out" "$tmp/auto-pin.out"

grep -Fq "PINNED ${candidate_engine:0:12}" "$tmp/auto-pin.out" || fail 'auto-pin did not pin the candidate commit'
[[ "$(cat "$ZF_STATE_HOME/engine-pin")" == "$candidate_engine" ]] || fail 'desired pin was not stored in Zenoforge host state'
[[ "$(jq -r .engine "$ZF_STATE_HOME/engine-pin-configs/$candidate_engine/build.json")" == "$candidate_engine" ]] \
  || fail 'candidate config snapshot was not stored in Zenoforge host state'
[[ "$(jq -r .engine_selection "$ZF_STATE_HOME/engine-pin-configs/$candidate_engine/build.json")" == "$candidate_engine" ]] \
  || fail 'candidate selector was not stored in Zenoforge host state'
[[ "$(cat "$ZF_AUTO_PIN_HOME/auto-pin.last")" == "$candidate_engine" ]] || fail 'auto-pin cursor did not advance'
[[ $(grep -c '^converged ' "$PIN_CONVERGE_CALLS") == 1 ]] || fail 'auto-pin did not converge exactly once'
[[ ! -s "$SYNTHETIC_TARGET_GATE_CALLS" ]] || fail 'synthetic target gate ran in the Zenoforge pin path'
[[ "$(readlink -e "$AGENT_HOME/engine-live")" == "$AGENT_HOME/engine-versions/$candidate_engine/engine" ]] \
  || fail 'the selected engine did not become active'
grep -Eq '^api --method GET --paginate --slurp repos/\{owner\}/\{repo\}/actions/runs\?head_sha=[0-9a-f]{40}&branch=main&per_page=100$' "$GH_CALLS" \
  || fail 'main CI status read did not use the explicit GET fixture route'
assert_zero_synthetic_target_writes success
[[ $(git --git-dir="$synthetic_target_origin" for-each-ref --format='%(refname)' | wc -l | tr -d '[:space:]') == 1 ]] || fail 'a synthetic target remote PR branch was added'

: > "$PIN_CONVERGE_CALLS" "$GH_WRITES"
PIN_CHANNEL_PROMOTE_TO="$candidate_engine" ZF_ENGINE_CHANNEL=stable auto_pin_pass > "$tmp/channel-rollback.out" 2>&1 \
  || { cat "$tmp/channel-rollback.out" >&2; fail 'channel rollback failed'; }
grep -Fq "PINNED ${base_engine:0:12}" "$tmp/channel-rollback.out" || fail 'stable did not select its published SHA'
[[ "$(cat "$ZF_STATE_HOME/engine-pin")" == "$base_engine" ]] || fail 'stable selector did not update host pin state'
[[ "$(jq -r .engine_selection "$ZF_STATE_HOME/engine-pin-configs/$base_engine/build.json")" == stable ]] \
  || fail 'stable selector was not recorded in its host snapshot'
[[ "$(readlink -e "$AGENT_HOME/engine-live")" == "$AGENT_HOME/engine-versions/$base_engine/engine" ]] \
  || fail 'stable selection did not become active'
reported=$(AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" bash "$repo/engine/engine-pin.sh" report)
[[ "$(jq -r .requested_selector <<<"$reported")" == stable ]] || fail 'live report omitted the selected channel'
[[ "$(jq -r .active_sha <<<"$reported")" == "$base_engine" ]] || fail 'live report omitted the active SHA'
[[ "$(ZF_ENGINE_CHANNEL_REMOTE="$channel_store" bash "$repo/engine/release/channel.sh" resolve stable)" == "$candidate_engine" ]] \
  || fail 'channel race fixture did not move stable after selection'
: > "$PIN_CONVERGE_CALLS"
ZF_BUILD_ENGINE= ZF_ENGINE_CHANNEL=stable auto_pin_pass > "$tmp/channel-cache.out" 2>&1 \
  || { cat "$tmp/channel-cache.out" >&2; fail 'throttled channel poll failed'; }
[[ "$(cat "$ZF_STATE_HOME/engine-pin")" == "$base_engine" ]] || fail 'auto-pin installed a release before polling the shared resolver again'
[[ ! -s "$PIN_CONVERGE_CALLS" ]] || fail 'throttled channel poll needlessly converged the engine'
ZF_ENGINE_CHANNEL_REMOTE="$channel_store" bash "$repo/engine/release/channel.sh" promote stable "$base_engine" 'restore channel race fixture'
assert_zero_synthetic_target_writes channel-rollback

: > "$PIN_CONVERGE_CALLS" "$GH_WRITES"
ZF_BUILD_ENGINE="$base_engine" auto_pin_pass > "$tmp/same-sha-selector.out" 2>&1 \
  || { cat "$tmp/same-sha-selector.out" >&2; fail 'same-SHA selector update failed'; }
grep -Fq "recorded selector=$base_engine for active=$base_engine" "$tmp/same-sha-selector.out" \
  || fail 'auto-pin did not record a selector change when the active SHA stayed the same'
reported=$(AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" bash "$repo/engine/engine-pin.sh" report)
[[ "$(jq -r .requested_selector <<<"$reported")" == "$base_engine" ]] || fail 'live report omitted the updated exact-SHA selector'
[[ "$(jq -r .active_sha <<<"$reported")" == "$base_engine" ]] || fail 'live report changed the active SHA during selector update'
[[ "$(jq -r .engine_selection "$ZF_STATE_HOME/engine-pin-configs/$base_engine/build.json")" == "$base_engine" ]] \
  || fail 'same-SHA selector update did not refresh its host snapshot'
[[ ! -s "$PIN_CONVERGE_CALLS" ]] || fail 'same-SHA selector update needlessly converged the engine'
assert_zero_synthetic_target_writes same-sha-selector

channel_refresh=$(auto_pin_channel_cache_file stable)
printf '0\n' > "$channel_refresh"
ZF_ENGINE_CHANNEL_REMOTE="$channel_store" bash "$repo/engine/release/channel.sh" promote stable "$candidate_engine" 'expire auto-pin channel poll fixture'
: > "$PIN_CONVERGE_CALLS" "$GH_WRITES"
ZF_BUILD_ENGINE= ZF_ENGINE_CHANNEL=stable auto_pin_pass > "$tmp/channel-refresh.out" 2>&1 \
  || { cat "$tmp/channel-refresh.out" >&2; fail 'expired channel poll failed'; }
grep -Fq "PINNED ${candidate_engine:0:12}" "$tmp/channel-refresh.out" || fail 'expired channel poll did not read the shared resolver'
[[ "$(cat "$ZF_STATE_HOME/engine-pin")" == "$candidate_engine" ]] || fail 'expired channel poll did not install the newly selected SHA'
reported=$(AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" bash "$repo/engine/engine-pin.sh" report)
[[ "$(jq -r .requested_selector <<<"$reported")" == stable ]] || fail 'refreshed live report omitted the channel selector'
[[ "$(jq -r .active_sha <<<"$reported")" == "$candidate_engine" ]] || fail 'refreshed live report omitted the selected SHA'
ZF_ENGINE_CHANNEL_REMOTE="$channel_store" bash "$repo/engine/release/channel.sh" promote stable "$base_engine" 'restore auto-pin channel fixture'
: > "$PIN_CONVERGE_CALLS" "$GH_WRITES"
ZF_BUILD_ENGINE="$base_engine" auto_pin_pass > "$tmp/restore-base.out" 2>&1 \
  || { cat "$tmp/restore-base.out" >&2; fail 'exact-SHA restore after channel refresh failed'; }
[[ "$(cat "$ZF_STATE_HOME/engine-pin")" == "$base_engine" ]] || fail 'exact-SHA restore did not restore host pin state'
assert_zero_synthetic_target_writes channel-refresh

ln -sfn "engine-versions/$candidate_engine/engine" "$AGENT_HOME/.engine-live-rollback.tmp"
mv -Tf "$AGENT_HOME/.engine-live-rollback.tmp" "$AGENT_HOME/engine-live"
reported=$(AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" bash "$repo/engine/engine-pin.sh" report)
[[ "$(jq -r .requested_selector <<<"$reported")" == stable ]] || fail 'rollback report lost the previous selector'
[[ "$(jq -r .active_sha <<<"$reported")" == "$candidate_engine" ]] || fail 'rollback report did not follow engine-live'
before_invalid_pin=$(cat "$ZF_STATE_HOME/engine-pin")
before_invalid_clone=$(git -C "$engine_clone" rev-parse HEAD)
if ZF_ENGINE_CHANNEL=preview auto_pin_pass > "$tmp/invalid-channel.out" 2>&1; then fail 'auto-pin accepted an unknown channel'; fi
[[ "$(cat "$ZF_STATE_HOME/engine-pin")" == "$before_invalid_pin" ]] || fail 'invalid channel changed desired pin state'
[[ "$(git -C "$engine_clone" rev-parse HEAD)" == "$before_invalid_clone" ]] || fail 'invalid channel changed the engine checkout'
assert_zero_synthetic_target_writes invalid-channel

next_engine_commit() {
  local fixture=$1
  printf '{"fixture":"%s"}\n' "$fixture" > "$engine_source/engine/hotfix.json"
  g -C "$engine_source" add engine/hotfix.json
  g -C "$engine_source" commit -qm "fixture: engine $fixture"
  g -C "$engine_source" push -q origin main
  git -C "$engine_source" rev-parse HEAD
}

: > "$ZF_AUTO_PIN_HOME/pin-fail-triage.stop"
export ZF_ALERTS_FILE="$tmp/head-watch.alerts"
: > "$ZF_ALERTS_FILE" "$GH_WRITES"
patch_anchor_engine=$(next_engine_commit patch-anchor)
export PIN_FAILURE_MODE=anchor
capture_synthetic_target_state
run_failed_auto_pin patch-anchor "$tmp/patch-anchor.out"
assert_zero_synthetic_target_writes patch-anchor
[[ $(wc -l < "$ZF_ALERTS_FILE" | tr -d '[:space:]') == 1 ]] || fail 'patch-anchor refusal did not append exactly one alert'
grep -Eq " PIN-ANCHOR-FIX local sha=$patch_anchor_engine detail=.*expected one patch anchor, found 0$" "$ZF_ALERTS_FILE" \
  || fail 'patch-anchor refusal alert did not identify the candidate and refusal'
unset PIN_FAILURE_MODE

base_override_blob=$(git -C "$engine_source" rev-parse "$candidate_engine:engine/hotfix.json")
jq -c --arg engine "$candidate_engine" '.engine = $engine' "$synthetic_target_checkout/.zenoforge/build.json" > "$tmp/build.json"
mv -- "$tmp/build.json" "$synthetic_target_checkout/.zenoforge/build.json"
mkdir -p "$synthetic_target_checkout/.zenoforge/build/pack/scripts/agent"
printf 'hotfix.json\t%s\tPACK\toverride\n' "$base_override_blob" > "$synthetic_target_checkout/.zenoforge/build/overrides.tsv"
git -C "$engine_source" show "$candidate_engine:engine/hotfix.json" > "$synthetic_target_checkout/.zenoforge/build/pack/scripts/agent/hotfix.json"
printf '{"fixture":"pack-local"}\n' > "$synthetic_target_checkout/.zenoforge/build/pack/scripts/agent/hotfix.json"
g -C "$synthetic_target_checkout" add -A
g -C "$synthetic_target_checkout" commit -qm 'fixture: synthetic target override'
g -C "$synthetic_target_checkout" push -q origin main
rm -rf -- "$ZF_STATE_HOME/engine-pin-configs/$candidate_engine"
mkdir -p "$ZF_STATE_HOME/engine-pin-configs/$candidate_engine"
cp -a -- "$synthetic_target_checkout/.zenoforge/." "$ZF_STATE_HOME/engine-pin-configs/$candidate_engine/"
conflict_engine=$(next_engine_commit merge-conflict)
: > "$GH_WRITES"
export PIN_FAILURE_MODE=conflict
capture_synthetic_target_state
run_failed_auto_pin merge-conflict "$tmp/merge-conflict.out"
assert_zero_synthetic_target_writes merge-conflict
grep -Fq 'three-way merge conflicts' "$tmp/merge-conflict.out" || fail 'merge-conflict refusal was not reported'
unset PIN_FAILURE_MODE

printf 'auto-pin-zero-vecta-writes.test.sh: PASS\n'
