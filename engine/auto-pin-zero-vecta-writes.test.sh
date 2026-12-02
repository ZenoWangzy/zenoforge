#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/auto-pin-zero-vecta-writes.XXXXXXXX")
test_env_prior_exit=$(trap -p EXIT)
cleanup_zero_vecta_test() {
  chmod -R u+w -- "$tmp" 2>/dev/null || :
  rm -rf -- "$tmp"
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_zero_vecta_test EXIT
mkdir -p "$tmp/bin" "$tmp/tmp"
export TMPDIR="$tmp/tmp" PATH="$tmp/bin:$PATH"
fail() { echo "auto-pin-zero-vecta-writes.test.sh: $*" >&2; exit 1; }
g() { git -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
git_manifest() {
  find "$1/.git" -printf '%y %p %s %T@\n' | LC_ALL=C sort
  find "$1/.git" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
}
capture_target_state() {
  before_head=$(git -C "$target" rev-parse HEAD)
  before_refs=$(git -C "$target" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)
  before_manifest=$(git_manifest "$target")
}
assert_target_unchanged() {
  local label=$1
  [[ "$(git -C "$target" rev-parse HEAD)" == "$before_head" ]] || fail "$label changed target HEAD"
  [[ "$(git -C "$target" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)" == "$before_refs" ]] \
    || fail "$label changed target refs"
  [[ "$(git_manifest "$target")" == "$before_manifest" ]] || fail "$label changed target Git files"
  [[ "$(GIT_OPTIONAL_LOCKS=0 git -C "$target" status --porcelain --untracked-files=all)" == '' ]] || fail "$label dirtied target"
}
run_failed_auto_pin() {
  local output=$1 pass
  auto_pin_pass > "$output" 2>&1 & pass=$!
  for _ in {1..200}; do
    grep -q 'PIN-FAILED' "$output" 2>/dev/null && break
    sleep 0.05
  done
  if ! grep -q 'PIN-FAILED' "$output" 2>/dev/null; then
    : > "$ZF_AUTO_PIN_HOME/auto-pin.stop"
    wait "$pass" || :
    fail 'auto-pin did not report PIN-FAILED'
  fi
  : > "$ZF_AUTO_PIN_HOME/auto-pin.stop"
  wait "$pass" || fail 'failed pin pass returned nonzero'
  grep -q 'PIN-FAILED' "$output" || fail 'auto-pin did not report PIN-FAILED'
}

export GH_CALLS="$tmp/gh.calls" GH_WRITES="$tmp/gh.writes" PIN_CALLS="$tmp/pin.calls"
: > "$GH_CALLS" "$GH_WRITES" "$PIN_CALLS"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$GH_CALLS"
if [[ ${1:-} == api && $# == 4 && ${2:-} == --paginate && ${3:-} == --slurp \
  && ${4:-} == 'repos/ZenoWangzy/zenoforge/actions/runs?head_sha='* ]]; then
  printf '%s\n' '[{"workflow_runs":[]}]'
  exit 0
fi
printf '%s\n' "$*" >> "$GH_WRITES"
exit 91
GH
chmod +x "$tmp/bin/gh"
export GH="$tmp/bin/gh"

origin="$tmp/engine-origin.git"
source_repo="$tmp/engine-source"
clone="$tmp/engine-clone"
git init -q --bare "$origin"
git init -q --initial-branch=main "$source_repo"
g -C "$source_repo" remote add origin "$origin"
mkdir -p "$source_repo/tools" "$source_repo/engine"
cp "$repo/tools/auto-pin.sh" "$repo/tools/pin-fail-triage.sh" "$source_repo/tools/"
cp "$repo/engine/engine-pin.sh" "$source_repo/engine/engine-pin.sh"
cat > "$source_repo/tools/pin-vecta.sh" <<'PIN'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$PIN_CALLS"
"$GH" api --paginate --slurp "repos/ZenoWangzy/zenoforge/actions/runs?head_sha=$1&branch=main&per_page=100" >/dev/null
if [[ ${PIN_FAIL:-0} == 1 ]]; then
  echo "pin-vecta: refusing pin sha=$1 build_status=0 check_status=0 preflight_status=1" >&2
  exit 1
fi
printf '%s\n' "$1" > "$ZF_STATE_HOME/engine-pin"
PIN
cat > "$source_repo/engine/engine-sync.sh" <<'SYNC'
#!/usr/bin/env bash
set -euo pipefail
[[ ${1:-} == --converge && ${2:-} == "$AGENT_HOME" ]] || exit 2
[[ ${ZF_PIN_PATH:-} == 1 && -z ${ZF_REPO_DIR:-} && -z ${ZF_CONFIG_ROOT:-} ]] || exit 3
printf '%s\n' "$ZF_BUILD_ENGINE" >> "$PIN_CONVERGE_CALLS"
SYNC
chmod +x "$source_repo/tools/pin-vecta.sh" "$source_repo/engine/engine-sync.sh"
printf 'base\n' > "$source_repo/engine/file"
g -C "$source_repo" add .
g -C "$source_repo" commit -qm base
base=$(git -C "$source_repo" rev-parse HEAD)
g -C "$source_repo" push -q -u origin main
g clone -q "$origin" "$clone"
printf 'candidate\n' > "$source_repo/engine/file"
g -C "$source_repo" add engine/file
g -C "$source_repo" commit -qm candidate
candidate=$(git -C "$source_repo" rev-parse HEAD)
g -C "$source_repo" push -q origin main

target="$tmp/agent/checkout"
target_origin="$tmp/product-origin.git"
git init -q --bare "$target_origin"
git init -q --initial-branch=main "$target"
g -C "$target" remote add origin "$target_origin"
mkdir -p "$target/.zenoforge/build/pack/scripts/agent"
printf '{"engine":"%s","hook":".zenoforge/build/hook.sh"}\n' "$base" > "$target/.zenoforge/build.json"
printf 'target hook\n' > "$target/.zenoforge/build/hook.sh"
printf 'target pack\n' > "$target/.zenoforge/build/pack/scripts/agent/pack.sh"
printf 'target policy\n' > "$target/.zenoforge/build/overrides.tsv"
g -C "$target" add .
g -C "$target" commit -qm product
g -C "$target" push -q -u origin main

export AGENT_HOME="$tmp/agent" ZF_AUTO_PIN_HOME="$tmp/auto-pin-home" ZF_STATE_HOME="$tmp/host-state"
export ZF_AUTO_PIN_CLONE="$clone" ZF_AUTO_PIN_TOOL_CLONE="$tmp/missing-tool-clone"
export ZF_AUTO_PIN_IDLE_SECS=0 ZF_AUTO_PIN_RETRY_SECS=0.1 ZF_AUTO_PIN_LOAD_WAIT_SECS=0
export ZF_AUTO_PIN_PSI_FILE="$tmp/cpu-pressure" ZF_ENGINE_SYNC="$clone/engine/engine-sync.sh"
export PIN_CONVERGE_CALLS="$tmp/converge.calls"
mkdir -p "$ZF_AUTO_PIN_HOME" "$ZF_STATE_HOME" "$AGENT_HOME/engine-versions/$base/engine"
printf 'zenoforge_sha=%s\n' "$base" > "$AGENT_HOME/engine-versions/$base/BUILD-INFO"
ln -s "engine-versions/$base/engine" "$AGENT_HOME/engine-live"
printf '%s\n' "$base" > "$ZF_STATE_HOME/engine-pin"
printf '%s\n' "$base" > "$ZF_AUTO_PIN_HOME/auto-pin.last"
printf 'some avg10=0 avg60=0 avg300=0 total=0\n' > "$ZF_AUTO_PIN_PSI_FILE"
: > "$PIN_CONVERGE_CALLS"
source "$repo/tools/auto-pin.sh"

capture_target_state
mv -- "$target" "$tmp/product-checkout-hidden"
auto_pin_pass > "$tmp/pin.out" 2>&1
mv -- "$tmp/product-checkout-hidden" "$target"
grep -Fq "PINNED ${candidate:0:12}" "$tmp/pin.out" || fail 'auto-pin did not pin the engine candidate without a product checkout'
[[ "$(cat "$ZF_STATE_HOME/engine-pin")" == "$candidate" ]] || fail 'auto-pin did not store the selected engine SHA'
[[ ! -e "$ZF_STATE_HOME/engine-pin-configs" ]] || fail 'auto-pin created target config snapshots'
[[ "$(cat "$ZF_AUTO_PIN_HOME/auto-pin.last")" == "$candidate" ]] || fail 'auto-pin cursor did not advance'
[[ "$(cat "$PIN_CONVERGE_CALLS")" == "$candidate" ]] || fail 'engine convergence did not receive the desired SHA'
[[ ! -s "$GH_WRITES" ]] || fail 'auto-pin attempted a GitHub write'
assert_target_unchanged success

printf '%s\n' "$candidate" > "$ZF_AUTO_PIN_HOME/auto-pin.last"
printf 'next\n' > "$source_repo/engine/file"
g -C "$source_repo" add engine/file
g -C "$source_repo" commit -qm next
next=$(git -C "$source_repo" rev-parse HEAD)
g -C "$source_repo" push -q origin main
cat > "$source_repo/tools/pin-vecta.sh.tmp" <<'PIN'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$PIN_CALLS"
echo 'pin-vecta: refusing pin build_status=0 check_status=0 preflight_status=1' >&2
exit 1
PIN
mv "$source_repo/tools/pin-vecta.sh.tmp" "$source_repo/tools/pin-vecta.sh"
chmod +x "$source_repo/tools/pin-vecta.sh"
g -C "$source_repo" add tools/pin-vecta.sh
g -C "$source_repo" commit -qm 'fixture failure'
next=$(git -C "$source_repo" rev-parse HEAD)
g -C "$source_repo" push -q origin main
g -C "$clone" fetch -q origin main
printf '%s\n' "$candidate" > "$ZF_AUTO_PIN_HOME/auto-pin.last"
touch "$ZF_AUTO_PIN_HOME/pin-fail-triage.stop"
capture_target_state
mv -- "$target" "$tmp/product-checkout-hidden"
PIN_FAIL=1 run_failed_auto_pin "$tmp/fail.out"
mv -- "$tmp/product-checkout-hidden" "$target"
grep -Fq "PIN-FAILED ${next:0:12}" "$tmp/fail.out" || fail 'failed engine pin did not report its SHA'
[[ ! -s "$GH_WRITES" ]] || fail 'failed pin attempted a GitHub write'
assert_target_unchanged failure

printf 'auto-pin-zero-vecta-writes.test.sh: PASS\n'
