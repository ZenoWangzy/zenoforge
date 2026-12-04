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
capture_vecta_state() {
  before_target_head=$(git -C "$vecta_checkout" rev-parse HEAD)
  before_target_refs=$(git -C "$vecta_checkout" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)
  before_target_commits=$(git -C "$vecta_checkout" rev-list --all | LC_ALL=C sort)
  before_target_manifest=$(git_manifest "$vecta_checkout")
  before_remote_refs=$(git --git-dir="$vecta_origin" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)
  before_remote_commits=$(git --git-dir="$vecta_origin" rev-list --all | LC_ALL=C sort)
}
assert_vecta_unchanged() {
  local label=$1
  [[ "$(git -C "$vecta_checkout" rev-parse HEAD)" == "$before_target_head" ]] || fail "$label: VectA checkout HEAD changed"
  [[ "$(git -C "$vecta_checkout" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)" == "$before_target_refs" ]] \
    || fail "$label: VectA checkout refs changed"
  [[ "$(git -C "$vecta_checkout" rev-list --all | LC_ALL=C sort)" == "$before_target_commits" ]] || fail "$label: VectA checkout gained commits"
  [[ "$(git --git-dir="$vecta_origin" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)" == "$before_remote_refs" ]] \
    || fail "$label: VectA fixture remote refs changed"
  [[ "$(git --git-dir="$vecta_origin" rev-list --all | LC_ALL=C sort)" == "$before_remote_commits" ]] || fail "$label: VectA fixture remote gained commits"
  [[ "$(GIT_OPTIONAL_LOCKS=0 git -C "$vecta_checkout" status --porcelain)" == '' ]] || fail "$label: VectA checkout is dirty"
  [[ "$(git_manifest "$vecta_checkout")" == "$before_target_manifest" ]] || fail "$label: VectA local Git files changed"
}
assert_zero_vecta_writes() {
  local label=$1
  [[ ! -s "$GH_WRITES" ]] || fail "$label: auto-pin attempted a GitHub write"
  assert_vecta_unchanged "$label"
}
run_failed_auto_pin() {
  local label=$1 output=$2 pass
  rm -f -- "$ZF_AUTO_PIN_HOME/auto-pin.stop" "$output"
  auto_pin_pass > "$output" 2>&1 &
  pass=$!
  for _ in {1..200}; do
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
if [[ ${1:-} == api && $# == 4 && ${2:-} == --paginate && ${3:-} == --slurp \
  && ${4:-} == 'repos/ZenoWangzy/zenoforge/actions/runs?head_sha='* ]]; then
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
mkdir -p "$engine_source/tools" "$engine_source/engine/lib.d" "$engine_source/engine"
cp "$repo/tools/auto-pin.sh" "$repo/tools/pin-vecta.sh" "$repo/tools/pin-fail-triage.sh" "$engine_source/tools/"
cp "$repo/engine/engine-pin.sh" "$engine_source/engine/engine-pin.sh"
cp "$repo/engine/lib.d/transport.sh" "$engine_source/engine/lib.d/transport.sh"
cp "$repo/engine/lib.d/gh-key-cache.sh" "$engine_source/engine/lib.d/gh-key-cache.sh"
printf '{"fixture":"old"}\n' > "$engine_source/engine/hotfix.json"
cat > "$engine_source/engine/engine-sync.sh" <<'SYNC'
#!/usr/bin/env bash
set -euo pipefail
[[ ${1:-} == --converge ]] || exit 2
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

vecta_origin="$tmp/vecta-origin.git"
vecta_checkout="$tmp/agent/checkout"
git init -q --bare "$vecta_origin"
git init -q --initial-branch=main "$vecta_checkout"
g -C "$vecta_checkout" remote add origin "$vecta_origin"
mkdir -p "$vecta_checkout/.zenoforge/build/pack/scripts/zenoforge-pack"
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$base_engine" \
  > "$vecta_checkout/.zenoforge/build.json"
printf '#!/usr/bin/env bash\nexit 0\n' > "$vecta_checkout/.zenoforge/build/engine-sync.sh"
chmod +x "$vecta_checkout/.zenoforge/build/engine-sync.sh"
cat > "$vecta_checkout/.zenoforge/build/pack/scripts/zenoforge-pack/merge-lane-vecta-gate.test.sh" <<'GATE'
#!/usr/bin/env bash
set -euo pipefail
[[ "$PWD" == "$ZF_REPO_DIR" ]]
[[ "$(jq -r .engine "$ZF_REPO_DIR/.zenoforge/build.json")" == "${PIN_EXPECTED_ENGINE:?}" ]]
printf 'gate passed\n' >> "${PIN_GATE_CALLS:?}"
GATE
chmod +x "$vecta_checkout/.zenoforge/build/pack/scripts/zenoforge-pack/merge-lane-vecta-gate.test.sh"
g -C "$vecta_checkout" add -A
g -C "$vecta_checkout" commit -qm 'fixture: VectA baseline'
g -C "$vecta_checkout" push -q -u origin main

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
export ZF_AUTO_PIN_CLONE="$engine_clone" ZF_AUTO_PIN_TOOL_CLONE="$tmp/no-tool-clone"
export ZF_AUTO_PIN_IDLE_SECS=0 ZF_AUTO_PIN_RETRY_SECS=0.1 ZF_AUTO_PIN_LOAD_WAIT_SECS=0
export ZF_AUTO_PIN_PSI_FILE="$tmp/cpu-pressure" ZF_ENGINE_SYNC="$tmp/bin/engine-sync"
export PIN_EXPECTED_ENGINE="$candidate_engine" PIN_CONVERGE_CALLS="$tmp/converge.calls" PIN_GATE_CALLS="$tmp/gate.calls"
mkdir -p "$AGENT_HOME/engine-versions/$base_engine/engine"
printf 'zenoforge_sha=%s\n' "$base_engine" > "$AGENT_HOME/engine-versions/$base_engine/BUILD-INFO"
ln -s "engine-versions/$base_engine/engine" "$AGENT_HOME/engine-live"
printf 'some avg10=0 avg60=0 avg300=0 total=0\n' > "$ZF_AUTO_PIN_PSI_FILE"
: > "$PIN_CONVERGE_CALLS" "$PIN_GATE_CALLS"
mkdir -p "$ZF_AUTO_PIN_HOME"
mkdir -p "$ZF_STATE_HOME/engine-pin-configs/$base_engine"
cp -a -- "$vecta_checkout/.zenoforge/." "$ZF_STATE_HOME/engine-pin-configs/$base_engine/"
printf '%s\n' "$base_engine" > "$ZF_STATE_HOME/engine-pin"
printf '%s\n' "$base_engine" > "$ZF_AUTO_PIN_HOME/auto-pin.last"
source "$repo/tools/auto-pin.sh"

capture_vecta_state

mv -- "$vecta_checkout" "$tmp/vecta-checkout-hidden"
set +e
timeout 20 bash -c 'source "$AUTO_PIN_TEST_REPO/tools/auto-pin.sh"; auto_pin_pass' > "$tmp/no-touch.out" 2>&1
no_touch_rc=$?
set -e
mv -- "$tmp/vecta-checkout-hidden" "$vecta_checkout"
((no_touch_rc == 0)) || { cat "$tmp/no-touch.out" >&2; fail 'pin touched the absent VectA checkout'; }
grep -Fq "PINNED ${candidate_engine:0:12}" "$tmp/no-touch.out" || fail 'pin did not succeed without the VectA checkout'
assert_zero_vecta_writes no-touch

cp -- "$tmp/no-touch.out" "$tmp/auto-pin.out"

grep -Fq "PINNED ${candidate_engine:0:12}" "$tmp/auto-pin.out" || fail 'auto-pin did not pin the candidate commit'
[[ "$(cat "$ZF_STATE_HOME/engine-pin")" == "$candidate_engine" ]] || fail 'desired pin was not stored in Zenoforge host state'
[[ "$(jq -r .engine "$ZF_STATE_HOME/engine-pin-configs/$candidate_engine/build.json")" == "$candidate_engine" ]] \
  || fail 'candidate config snapshot was not stored in Zenoforge host state'
[[ "$(cat "$ZF_AUTO_PIN_HOME/auto-pin.last")" == "$candidate_engine" ]] || fail 'auto-pin cursor did not advance'
[[ $(grep -c '^converged ' "$PIN_CONVERGE_CALLS") == 1 ]] || fail 'auto-pin did not converge exactly once'
[[ ! -s "$PIN_GATE_CALLS" ]] || fail 'target gate ran in the Zenoforge pin path'
[[ -s "$GH_CALLS" ]] || fail 'CI status read did not go through the fixture gh command'
assert_zero_vecta_writes success
[[ $(git --git-dir="$vecta_origin" for-each-ref --format='%(refname)' | wc -l | tr -d '[:space:]') == 1 ]] || fail 'a VectA remote PR branch was added'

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
capture_vecta_state
run_failed_auto_pin patch-anchor "$tmp/patch-anchor.out"
assert_zero_vecta_writes patch-anchor
[[ $(wc -l < "$ZF_ALERTS_FILE" | tr -d '[:space:]') == 1 ]] || fail 'patch-anchor refusal did not append exactly one alert'
grep -Eq " PIN-ANCHOR-FIX local sha=$patch_anchor_engine detail=.*expected one patch anchor, found 0$" "$ZF_ALERTS_FILE" \
  || fail 'patch-anchor refusal alert did not identify the candidate and refusal'
unset PIN_FAILURE_MODE

base_override_blob=$(git -C "$engine_source" rev-parse "$candidate_engine:engine/hotfix.json")
jq -c --arg engine "$candidate_engine" '.engine = $engine' "$vecta_checkout/.zenoforge/build.json" > "$tmp/build.json"
mv -- "$tmp/build.json" "$vecta_checkout/.zenoforge/build.json"
mkdir -p "$vecta_checkout/.zenoforge/build/pack/scripts/agent"
printf 'hotfix.json\t%s\tPACK\toverride\n' "$base_override_blob" > "$vecta_checkout/.zenoforge/build/overrides.tsv"
git -C "$engine_source" show "$candidate_engine:engine/hotfix.json" > "$vecta_checkout/.zenoforge/build/pack/scripts/agent/hotfix.json"
printf '{"fixture":"pack-local"}\n' > "$vecta_checkout/.zenoforge/build/pack/scripts/agent/hotfix.json"
g -C "$vecta_checkout" add -A
g -C "$vecta_checkout" commit -qm 'fixture: VectA override'
g -C "$vecta_checkout" push -q origin main
rm -rf -- "$ZF_STATE_HOME/engine-pin-configs/$candidate_engine"
mkdir -p "$ZF_STATE_HOME/engine-pin-configs/$candidate_engine"
cp -a -- "$vecta_checkout/.zenoforge/." "$ZF_STATE_HOME/engine-pin-configs/$candidate_engine/"
conflict_engine=$(next_engine_commit merge-conflict)
: > "$GH_WRITES"
export PIN_FAILURE_MODE=conflict
capture_vecta_state
run_failed_auto_pin merge-conflict "$tmp/merge-conflict.out"
assert_zero_vecta_writes merge-conflict
grep -Fq 'three-way merge conflicts' "$tmp/merge-conflict.out" || fail 'merge-conflict refusal was not reported'
unset PIN_FAILURE_MODE

printf 'auto-pin-zero-vecta-writes.test.sh: PASS\n'
