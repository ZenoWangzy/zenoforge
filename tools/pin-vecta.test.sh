#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../engine" && pwd -P)/test-env.sh"

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
engine_dir=$(cd -- "$script_dir/../engine" && pwd -P)
pin_script="$script_dir/pin-vecta.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pin-vecta-test.XXXXXXXX")
cleanup_pin_vecta_test() {
  chmod -R u+w -- "$tmp" 2>/dev/null || :
  rm -rf -- "$tmp"
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_pin_vecta_test EXIT
mkdir -p "$tmp/bin" "$tmp/tmp" "$tmp/non-repo"
unset GH_REPO
export TMPDIR="$tmp/tmp" PATH="$tmp/bin:$PATH"

fail() { echo "pin-vecta.test.sh: $*" >&2; exit 1; }
ok() { echo "pin-vecta.test.sh: $*"; }
target_manifest() {
  local target=$1
  find "$target/.git" -printf '%y %p %s %T@\n' | LC_ALL=C sort
  find "$target/.git" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
}
assert_target_unchanged() {
  local target=$1 bare=$2 before_head=$3 before_refs=$4 before_remote=$5 before_manifest=$6
  [[ "$(git -C "$target" rev-parse HEAD)" == "$before_head" ]] || fail 'target HEAD changed'
  [[ "$(git -C "$target" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)" == "$before_refs" ]] \
    || fail 'target refs changed'
  [[ "$(git --git-dir="$bare" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)" == "$before_remote" ]] \
    || fail 'fixture VectA remote refs changed'
  [[ "$(GIT_OPTIONAL_LOCKS=0 git -C "$target" status --porcelain)" == '' ]] || fail 'target checkout is dirty'
  [[ "$(target_manifest "$target")" == "$before_manifest" ]] || fail 'target .git files changed'
}

cat > "$tmp/bin/systemd-run" <<'SYSTEMD'
#!/usr/bin/env bash
set -euo pipefail
printf 'scope:%s\n' "$*" >> "${PIN_SCOPE_CALLS:?}"
while (($#)) && [[ "$1" != -- ]]; do shift; done
[[ $# -gt 1 ]] || exit 2
shift
exec "$@"
SYSTEMD
chmod +x "$tmp/bin/systemd-run"

cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf 'repo=%s %s\n' "${GH_REPO:-<unset>}" "$*" >> "${PIN_GH_CALLS:?}"
[[ ${1:-} == api && ${2:-} == --method && ${3:-} == GET && ${4:-} == --paginate \
  && ${5:-} == --slurp && $# -eq 6 ]] \
  || { echo "unexpected gh command: $*" >&2; exit 90; }
if [[ -z ${GH_REPO:-} ]] && ! git rev-parse --show-toplevel >/dev/null 2>&1; then
  echo 'unable to expand placeholder in path: failed to run git: fatal: not a git repository' >&2
  exit 1
fi
if [[ ${PIN_GH_FAIL:-0} == 1 ]]; then echo 'fixture GitHub API unavailable' >&2; exit 1; fi
printf '%s\n' '[{"workflow_runs":[]}]'
GH
chmod +x "$tmp/bin/gh"
export GH="$tmp/bin/gh"
: > "$tmp/gh.stub.calls"
assert_gh_stub_refuses_method_override() {
  local override=$1
  shift
  if PIN_GH_CALLS="$tmp/gh.stub.calls" "$tmp/bin/gh" api --method GET --paginate --slurp \
    'repos/{owner}/{repo}/actions/runs?head_sha=sha&branch=main&per_page=100' "$@" \
    >"$tmp/gh.stub.out" 2>&1; then
    fail "gh stub accepted method override '$override' appended to a GET call"
  fi
  grep -Fq 'unexpected gh command:' "$tmp/gh.stub.out" \
    || fail "gh stub did not identify method override '$override' as an unexpected command"
  grep -Fq -- "$override" "$tmp/gh.stub.calls" \
    || fail "gh stub case did not make method override '$override' call"
  ok "GitHub stub refuses method override '$override' after GET"
}
assert_gh_stub_refuses_method_override '-X POST' -X POST
assert_gh_stub_refuses_method_override '-XPOST' -XPOST
assert_gh_stub_refuses_method_override '-X=POST' -X=POST
assert_gh_stub_refuses_method_override '--method POST' --method POST
assert_gh_stub_refuses_method_override '--method=POST' --method=POST

engine_repo="$tmp/engine"
git init -q --initial-branch=main "$engine_repo"
git -C "$engine_repo" config user.name 'pin-vecta test'
git -C "$engine_repo" config user.email 'pin-vecta@example.invalid'
mkdir -p "$engine_repo/engine/hotfix" "$engine_repo/.zenoforge/build/pack/scripts/agent" \
  "$engine_repo/.zenoforge/build/pack/scripts/zenoforge-pack" "$engine_repo/tools"
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"fixture"}\n' > "$engine_repo/.zenoforge/build.json"
printf '#!/usr/bin/env bash\nexit 0\n' > "$engine_repo/.zenoforge/build/engine-sync.sh"
chmod +x "$engine_repo/.zenoforge/build/engine-sync.sh"
cp "$pin_script" "$engine_repo/tools/pin-vecta.sh"
cp "$engine_dir/engine-pin.sh" "$engine_repo/engine/engine-pin.sh"
printf 'echo old one\necho shared line\n' > "$engine_repo/engine/hotfix/one.sh"
printf 'echo old two\n' > "$engine_repo/engine/hotfix/two.sh"
printf '{"value":"old"}\n' > "$engine_repo/engine/hotfix.json"
git -C "$engine_repo" add -A
git -C "$engine_repo" commit -qm 'fixture: old engine'
old_engine=$(git -C "$engine_repo" rev-parse HEAD)
old_blob=$(git -C "$engine_repo" rev-parse HEAD:engine/hotfix/one.sh)
printf 'echo engine-only line\necho shared line\n' > "$engine_repo/engine/hotfix/one.sh"
printf 'echo engine-only line\n' > "$engine_repo/engine/hotfix/two.sh"
printf '{"value":"new"}\n' > "$engine_repo/engine/hotfix.json"
git -C "$engine_repo" add -A
git -C "$engine_repo" commit -qm 'fixture: engine changes'
new_engine=$(git -C "$engine_repo" rev-parse HEAD)
git init -q --bare "$tmp/engine-origin.git"
git -C "$engine_repo" remote add origin "$tmp/engine-origin.git"
git -C "$engine_repo" push -q -u origin main
git -C "$engine_repo" update-ref refs/remotes/origin/main "$new_engine"
channel_store="$tmp/channel-store.git"
git init --bare -q "$channel_store"
ZF_ENGINE_CHANNEL_REMOTE="$channel_store" bash "$script_dir/../engine/release/channel.sh" init \
  "$new_engine" "$old_engine" 'initialize pin-vecta channel fixture'

cat > "$tmp/bin/engine-sync" <<'SYNC'
#!/usr/bin/env bash
set -euo pipefail
printf 'dispatcher:%s\n' "$*" >> "${PIN_CALLS:?}"
case "${1:-}" in
  --build)
    engine_sha=$2
    [[ "${ZF_BUILD_ENGINE:-}" == "$engine_sha" ]] || { echo 'engine-sync did not receive the resolved engine SHA' >&2; exit 1; }
    [[ "${ZF_ENGINE_SELECTION:-}" == "${PIN_EXPECTED_SELECTION:-$engine_sha}" ]] \
      || { echo 'engine-sync did not receive the requested selector' >&2; exit 1; }
    if [[ -n "${PIN_CAPTURE_BUILD:-}" ]]; then cp -- "$ZF_CONFIG_ROOT/build.json" "$PIN_CAPTURE_BUILD"; fi
    product_sha=$3
    out_root=$5
    version="$out_root/${engine_sha:0:12}-fixture"
    mkdir -p "$version/engine/hotfix"
    mkdir -p "$out_root/zf-pin-hash.fixture"
    git -C "${ZF_LOCAL_CLONE:?}" show "$engine_sha:engine/hotfix.json" > "$version/engine/hotfix.json"
    git -C "${ZF_LOCAL_CLONE:?}" show "$engine_sha:engine/hotfix/one.sh" > "$version/engine/hotfix/one.sh"
    : > "$version/PACK-FILES"
    printf 'id=%s\nzenoforge_sha=%s\nproduct_sha=%s\n' "${version##*/}" "$engine_sha" "$product_sha" > "$version/BUILD-INFO"
    cat > "$version/engine/engine-sync.sh" <<'PREFLIGHT'
#!/usr/bin/env bash
set -euo pipefail
printf 'candidate:%s\n' "$*" >> "${PIN_CALLS:?}"
if [[ "${PIN_PREFLIGHT_CHANGED:-0}" == 1 ]]; then
  if [[ -n "${3:-}" ]] && awk -F '\t' '$1 == "hotfix.json" && $2 ~ /^engine pin / && $3 ~ /^sha256:/ { found=1 } END { exit !found }' "$3"; then
    echo 'publish-preflight: OK'
    exit 0
  fi
  echo 'resolved-config-check: CHANGED hotfix.json: live engine aaaaaaaaaaaa -> new engine bbbbbbbbbbbb 123456789012' >&2
  echo 'publish-preflight: resolved-config check failed' >&2
  exit 1
fi
if [[ "${PIN_PREFLIGHT_FAIL:-0}" == 1 ]]; then
  echo 'publish-preflight: fixture refusal' >&2
  exit 1
fi
echo 'publish-preflight: OK'
PREFLIGHT
    chmod +x "$version/engine/engine-sync.sh"
    chmod -R a-w "$version"
    echo "engine-sync: built $version"
    ;;
  --check)
    [[ -f "$2/BUILD-INFO" ]] || exit 1
    echo "engine-sync: check OK $2"
    ;;
  --converge)
    printf 'converge:%s\n' "$*" >> "${PIN_CALLS:?}"
    ;;
  *) echo "unexpected engine-sync mode: ${1:-<none>}" >&2; exit 2 ;;
esac
SYNC
chmod +x "$tmp/bin/engine-sync"

setup_target() {
  local name=$1 with_gate=${2:-yes} bare="$tmp/$1-origin.git" target="$tmp/$1-target"
  git init -q --bare "$bare"
  git init -q --initial-branch=main "$target"
  git -C "$target" config user.name 'pin-vecta fixture'
  git -C "$target" config user.email 'pin-vecta@example.invalid'
  mkdir -p "$target/.zenoforge/build/pack/scripts/agent/hotfix" "$target/.zenoforge/build/pack/scripts/zenoforge-pack"
  printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$old_engine" > "$target/.zenoforge/build.json"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$target/.zenoforge/build/engine-sync.sh"
  chmod +x "$target/.zenoforge/build/engine-sync.sh"
  if [[ "$with_gate" == yes ]]; then
    cat > "$target/.zenoforge/build/pack/scripts/zenoforge-pack/merge-lane-vecta-gate.test.sh" <<'GATE'
#!/usr/bin/env bash
set -euo pipefail
printf 'gate:%s|%s|%s\n' "$PWD" "$(jq -r .engine "$ZF_REPO_DIR/.zenoforge/build.json")" "${PIN_EXPECTED_ENGINE:?}" >> "${PIN_CALLS:?}"
[[ "$PWD" == "$ZF_REPO_DIR" ]]
[[ "$(jq -r .engine "$ZF_REPO_DIR/.zenoforge/build.json")" == "$PIN_EXPECTED_ENGINE" ]]
if [[ -n "${PIN_CAPTURE_PACK:-}" ]]; then
  cat "$ZF_REPO_DIR/.zenoforge/build/pack/scripts/agent/hotfix/one.sh" > "$PIN_CAPTURE_PACK"
fi
echo 'VectA merge-lane gate: fixture passed'
exit "${PIN_VECTA_GATE_STATUS:-0}"
GATE
    chmod +x "$target/.zenoforge/build/pack/scripts/zenoforge-pack/merge-lane-vecta-gate.test.sh"
  fi
  git -C "$target" add -A
  git -C "$target" commit -qm 'fixture: initial VectA state'
  git -C "$target" remote add origin "$bare"
  git -C "$target" push -q -u origin main
  printf '%s\n' "$target"
}

setup_agent() {
  local name=$1 agent="$tmp/$1-agent"
  mkdir -p "$agent/engine-versions/$old_engine/engine"
  printf 'zenoforge_sha=%s\n' "$old_engine" > "$agent/engine-versions/$old_engine/BUILD-INFO"
  ln -s "engine-versions/$old_engine/engine" "$agent/engine-live"
  printf '%s\n' "$agent"
}

state_home_for() { printf '%s/zenoforge-state/%s\n' "$tmp" "$1"; }
run_pin() {
  local calls=$1 scopes=$2 agent=$3 target=$4 pin_argument=${PIN_CONFIG_ARGUMENT:-$4} name=${3##*/}
  name=${name%-agent}
  local engine_sha=${PIN_ENGINE_SHA:-$new_engine}
  local engine_selection=${PIN_ENGINE_SELECTION:-$engine_sha}
  local preflight_changed=${PIN_PREFLIGHT_CHANGED:-0} preflight_fail=${PIN_PREFLIGHT_FAIL:-0}
  local gate_status=${PIN_VECTA_GATE_STATUS:-0} capture_pack=${PIN_CAPTURE_PACK:-} capture_build=${PIN_CAPTURE_BUILD:-}
  local state_home=$(state_home_for "$name")
  if [[ ${PIN_SKIP_STATE_SEED:-0} != 1 ]]; then
    mkdir -p "$state_home/engine-pin-configs/$old_engine"
    cp -a -- "$target/.zenoforge/." "$state_home/engine-pin-configs/$old_engine/"
    printf '%s\n' "$old_engine" > "$state_home/engine-pin"
  fi
  shift 4
  PIN_CALLS="$calls" PIN_SCOPE_CALLS="$scopes" PIN_GH_CALLS="$tmp/gh.calls" \
    AGENT_HOME="$agent" ZF_STATE_HOME="$state_home" ZF_ENGINE_CHANNEL_REMOTE="$channel_store" \
    ZF_ENGINE_SYNC="$tmp/bin/engine-sync" PIN_EXPECTED_ENGINE="$engine_sha" \
    ZF_OVERRIDE_CHANGE_CONTEXT="${ZF_OVERRIDE_CHANGE_CONTEXT:-}" \
    ZF_OVERRIDE_CHANGE_BASE="${ZF_OVERRIDE_CHANGE_BASE:-}" \
    PIN_PREFLIGHT_CHANGED="$preflight_changed" PIN_PREFLIGHT_FAIL="$preflight_fail" \
    PIN_VECTA_GATE_STATUS="$gate_status" PIN_CAPTURE_PACK="$capture_pack" PIN_CAPTURE_BUILD="$capture_build" ZF_LOCAL_CLONE="$engine_repo" \
    bash "$pin_script" "$engine_selection" "$pin_argument" "$@"
}
baseline() {
  local target=$1 bare=$2
  BEFORE_HEAD=$(git -C "$target" rev-parse HEAD)
  BEFORE_REFS=$(git -C "$target" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)
  BEFORE_REMOTE=$(git --git-dir="$bare" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)
  BEFORE_MANIFEST=$(target_manifest "$target")
}

gate_fail_target=$(setup_target gate-fail)
gate_fail_agent=$(setup_agent gate-fail)
gate_fail_calls="$tmp/gate-fail.calls"
gate_fail_scopes="$tmp/gate-fail.scopes"
: > "$gate_fail_calls"
: > "$gate_fail_scopes"
: > "$tmp/gh.calls"
baseline "$gate_fail_target" "$tmp/gate-fail-origin.git"
if ! PIN_VECTA_GATE_STATUS=1 run_pin "$gate_fail_calls" "$gate_fail_scopes" "$gate_fail_agent" "$gate_fail_target" --land > "$tmp/gate-fail.out" 2>&1; then
  cat "$tmp/gate-fail.out" >&2
  fail 'target gate status blocked the Zenoforge pin'
fi
grep -Fq "pin-vecta: result=pin-state-updated sha=$new_engine" "$tmp/gate-fail.out" \
  || fail 'pin did not complete without a target gate'
! grep -q '^gate:' "$gate_fail_calls" || fail 'target gate ran during pin preparation'
assert_target_unchanged "$gate_fail_target" "$tmp/gate-fail-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'pin preparation does not run a target gate'

dry_target=$(setup_target synthetic-dry)
dry_agent=$(setup_agent synthetic-dry)
dry_calls="$tmp/synthetic-dry.calls"
dry_scopes="$tmp/synthetic-dry.scopes"
: > "$dry_calls"
: > "$dry_scopes"
: > "$tmp/gh.calls"
if ! (cd "$tmp/non-repo" && run_pin "$dry_calls" "$dry_scopes" "$dry_agent" "$dry_target" > "$tmp/synthetic-dry.out" 2>&1); then
  cat "$tmp/synthetic-dry.out" >&2
  fail 'dry-run pin preparation failed outside a checkout'
fi
[[ ! -s "$tmp/gh.calls" ]] || fail 'dry-run queried main CI for its synthetic merge SHA'
grep -Fq "pin-vecta: main CI status unknown: skipped for dry-run SHA $new_engine" "$tmp/synthetic-dry.out" \
  || fail 'dry run did not report that main CI is unknown for its synthetic SHA'
ok 'dry-run pin preparation skips main CI for a synthetic SHA'

context_target=$(setup_target api-context)
context_agent=$(setup_agent api-context)
context_calls="$tmp/api-context.calls"
context_scopes="$tmp/api-context.scopes"
: > "$context_calls"
: > "$context_scopes"
: > "$tmp/gh.calls"
if ! (cd "$tmp/non-repo" && run_pin "$context_calls" "$context_scopes" "$context_agent" "$context_target" --engine-pin > "$tmp/api-context.out" 2>&1); then
  cat "$tmp/api-context.out" >&2
  fail 'main CI lookup refused outside a checkout'
fi
grep -Fq 'repo=ZenoWangzy/zenoforge api --method GET --paginate --slurp repos/{owner}/{repo}/actions/runs?' "$tmp/gh.calls" \
  || fail 'main CI lookup did not pass the Zenoforge repository explicitly'
grep -Fq "pin-vecta: main CI status unknown: no main CI runs for $new_engine" "$tmp/api-context.out" \
  || fail 'empty main CI results were not reported as unknown'
ok 'main CI lookup uses an explicit repository outside a checkout'

unavailable_target=$(setup_target api-unavailable)
unavailable_agent=$(setup_agent api-unavailable)
unavailable_calls="$tmp/api-unavailable.calls"
unavailable_scopes="$tmp/api-unavailable.scopes"
: > "$unavailable_calls"
: > "$unavailable_scopes"
: > "$tmp/gh.calls"
if ! (cd "$tmp/non-repo" && PIN_GH_FAIL=1 run_pin "$unavailable_calls" "$unavailable_scopes" "$unavailable_agent" "$unavailable_target" --engine-pin > "$tmp/api-unavailable.out" 2>&1); then
  cat "$tmp/api-unavailable.out" >&2
  fail 'an unavailable main CI lookup blocked pin preparation'
fi
grep -Fq "pin-vecta: main CI status unknown: could not read runs for $new_engine" "$tmp/api-unavailable.out" \
  || fail 'an unavailable main CI lookup did not report unknown'
ok 'an unreadable main CI result does not refuse pin preparation'

direct_target=$(setup_target direct)
direct_agent=$(setup_agent direct)
direct_calls="$tmp/direct.calls"
direct_scopes="$tmp/direct.scopes"
: > "$direct_calls"
: > "$direct_scopes"
: > "$tmp/gh.calls"
baseline "$direct_target" "$tmp/direct-origin.git"
if ! run_pin "$direct_calls" "$direct_scopes" "$direct_agent" "$direct_target" > "$tmp/direct.out" 2>&1; then
  cat "$tmp/direct.out" >&2
  fail 'pin preparation failed'
fi
direct_worktree=$(sed -n 's/^pin-vecta: worktree=//p' "$tmp/direct.out" | tail -1)
direct_out=$(sed -n 's/^pin-vecta: out=//p' "$tmp/direct.out" | tail -1)
[[ -n "$direct_worktree" && ! -e "$direct_worktree" ]] || fail 'temporary target clone remained after pin preparation'
[[ -n "$direct_out" && ! -e "$direct_out" ]] || fail 'temporary build output remained after pin preparation'
grep -Fq 'pin-vecta: result=prepared landed=no' "$tmp/direct.out" || fail 'pin did not stop after preparation'
grep -Fq "pin-vecta: selected sha=$new_engine active sha=$old_engine desired sha=$old_engine" "$tmp/direct.out" \
  || fail 'pin did not report the selected and active full SHAs'
[[ "$(sed -n 's/^zenoforge_sha=//p' "$direct_agent/engine-versions/$old_engine/BUILD-INFO")" == "$old_engine" ]] \
  || fail 'successful preparation changed the active pin'
grep -Eq "^pin-vecta: prepared pin sha=${new_engine} head=[0-9a-f]{40}$" "$tmp/direct.out" \
  || fail 'pin omitted the legacy prepared-pin receipt'
grep -Eq "^pin-vecta: prepared pin sha=${new_engine} selector=${new_engine} head=[0-9a-f]{40}$" "$tmp/direct.out" \
  || fail 'pin omitted the selector-bearing prepared-pin receipt'
build_line=$(grep -n '^dispatcher:--build ' "$direct_calls" | cut -d: -f1)
check_line=$(grep -n '^dispatcher:--check ' "$direct_calls" | cut -d: -f1)
preflight_line=$(grep -n '^candidate:--preflight ' "$direct_calls" | head -1 | cut -d: -f1)
[[ -n "$build_line" && -n "$check_line" && -n "$preflight_line" ]] \
  || fail 'build, check, or publish preflight was skipped'
((build_line < check_line && check_line < preflight_line)) || fail 'pin preflight steps ran out of order'
[[ $(wc -l < "$direct_scopes" | tr -d '[:space:]') == 3 ]] || fail 'bounded steps did not include build, check, and preflight'
! grep -q '^gate:' "$direct_calls" || fail 'target gate ran during pin preparation'
assert_target_unchanged "$direct_target" "$tmp/direct-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
! grep -Eq '(^| )(pr|issue) (create|merge)|-X (POST|PATCH|DELETE)' "$tmp/gh.calls" || fail 'pin invoked a GitHub write'
ok 'pin preparation builds and checks a scratch target without changing VectA'

prefix_target=$(setup_target prefix)
prefix_agent=$(setup_agent prefix)
prefix_state=$(state_home_for prefix)
set +e
PIN_ENGINE_SHA=${new_engine:0:12} run_pin "$tmp/prefix.calls" "$tmp/prefix.scopes" "$prefix_agent" "$prefix_target" \
  > "$tmp/prefix.out" 2>&1
prefix_status=$?
set -e
((prefix_status == 2)) || fail 'abbreviated engine SHA was accepted'
grep -Fq 'engine SHA must be a full commit SHA' "$tmp/prefix.out" || fail 'short SHA refusal omitted its reason'
[[ "$(cat "$prefix_state/engine-pin")" == "$old_engine" ]] || fail 'short SHA refusal changed desired pin state'
[[ "$(cat "$prefix_agent/engine-versions/$old_engine/BUILD-INFO")" == "zenoforge_sha=$old_engine" ]] \
  || fail 'short SHA refusal changed active pin state'
ok 'pin preparation refuses abbreviated SHAs without changing pin state'

missing_sha_target=$(setup_target missing-sha)
missing_sha_agent=$(setup_agent missing-sha)
missing_sha_state=$(state_home_for missing-sha)
set +e
PIN_ENGINE_SHA=$old_blob run_pin "$tmp/missing-sha.calls" "$tmp/missing-sha.scopes" "$missing_sha_agent" "$missing_sha_target" \
  > "$tmp/missing-sha.out" 2>&1
missing_sha_status=$?
set -e
((missing_sha_status == 2)) || fail 'a full-length non-commit SHA was accepted'
grep -Fq "pin-vecta: refusing pin selected sha=$old_blob active sha=$old_engine reason=engine commit is unavailable in the checkout" \
  "$tmp/missing-sha.out" || fail 'unavailable commit refusal omitted its selected SHA or reason'
[[ "$(cat "$missing_sha_state/engine-pin")" == "$old_engine" ]] || fail 'unavailable commit refusal changed desired pin state'
[[ "$(cat "$missing_sha_agent/engine-versions/$old_engine/BUILD-INFO")" == "zenoforge_sha=$old_engine" ]] \
  || fail 'unavailable commit refusal changed active pin state'
ok 'pin preparation refuses an unavailable full commit SHA without changing pin state'

unmounted_target=$(setup_target unmounted)
unmounted_agent=$(setup_agent unmounted)
unmounted_state=$(state_home_for unmounted)
mkdir -p "$unmounted_state/engine-pin-configs/$old_engine"
cp -a -- "$unmounted_target/.zenoforge/." "$unmounted_state/engine-pin-configs/$old_engine/"
printf '%s\n' "$old_engine" > "$unmounted_state/engine-pin"
mkdir -p "$unmounted_agent/engine-versions/$old_engine/engine/scripts/release"
printf 'MIGRATION_GATE_LOADED=active\n' \
  > "$unmounted_agent/engine-versions/$old_engine/engine/scripts/release/lib-migration-gate.sh"
printf '{"migration":{"gate":"scripts/release/lib-migration-gate.sh"}}\n' \
  > "$unmounted_state/engine-pin-configs/$old_engine/release.json"
unmounted_head=$(git -C "$unmounted_target" rev-parse HEAD)
unmounted_refs=$(git -C "$unmounted_target" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)
unmounted_remote=$(git --git-dir="$tmp/unmounted-origin.git" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort)
unmounted_manifest=$(target_manifest "$unmounted_target")
mv "$unmounted_target" "$tmp/unmounted-target-hidden"
if ! PIN_SKIP_STATE_SEED=1 PIN_CONFIG_ARGUMENT="$tmp/no-target-checkout" \
  run_pin "$tmp/unmounted.calls" "$tmp/unmounted.scopes" "$unmounted_agent" "$tmp/no-target-checkout" --engine-pin \
  > "$tmp/unmounted.out" 2>&1; then
  cat "$tmp/unmounted.out" >&2
  fail 'pin preparation required a mounted target checkout'
fi
grep -Fq "pin-vecta: selected sha=$new_engine active sha=$old_engine desired sha=$old_engine" "$tmp/unmounted.out" \
  || fail 'targetless pin preparation omitted its selected or active SHA'
grep -Fq 'MIGRATION_GATE_LOADED=active' "$unmounted_state/engine-pin-configs/$new_engine/scripts/release/lib-migration-gate.sh" \
  || fail 'pin preparation did not use the host active engine gate'
[[ ! -e "$tmp/no-target-checkout" ]] || fail 'pin preparation created a target checkout'
mv "$tmp/unmounted-target-hidden" "$unmounted_target"
assert_target_unchanged "$unmounted_target" "$tmp/unmounted-origin.git" \
  "$unmounted_head" "$unmounted_refs" "$unmounted_remote" "$unmounted_manifest"
ok 'pin preparation uses host state and the engine checkout with no target mounted'

state_target=$(setup_target state)
printf '{"migration":{"gate":"scripts/release/lib-migration-gate.sh"}}\n' \
  > "$state_target/.zenoforge/release.json"
state_agent=$(setup_agent state)
mkdir -p "$state_agent/engine-live/scripts/release"
printf 'MIGRATION_GATE_LOADED=yes\n' \
  > "$state_agent/engine-live/scripts/release/lib-migration-gate.sh"
git -C "$state_target" add -A
git -C "$state_target" commit -qm 'fixture: migration gate config'
git -C "$state_target" push -q origin main
state_calls="$tmp/state.calls"
state_scopes="$tmp/state.scopes"
: > "$state_calls"
: > "$state_scopes"
: > "$tmp/gh.calls"
baseline "$state_target" "$tmp/state-origin.git"
if ! PIN_CAPTURE_BUILD="$tmp/state-build.json" run_pin "$state_calls" "$state_scopes" "$state_agent" "$state_target" --engine-pin > "$tmp/state.out" 2>&1; then
  cat "$tmp/state.out" >&2
  fail 'external engine pin state update failed'
fi
[[ "$(jq -r .engine "$tmp/state-build.json")" == "$new_engine" ]] || fail 'pin snapshot build.json names the wrong engine'
[[ "$(jq -r .engine_selection "$tmp/state-build.json")" == "$new_engine" ]] || fail 'pin snapshot build.json lost the engine selection'
[[ "$(jq -r .seed "$tmp/state-build.json")" == "$(git -C "$state_target" log -1 --format=%H -- .zenoforge)" ]] \
  || fail 'pin snapshot build.json lost the seed commit'
state_home=$(state_home_for state)
grep -Fq "pin-vecta: result=pin-state-updated sha=$new_engine location=$state_home/engine-pin" "$tmp/state.out" \
  || fail 'pin did not report the Zenoforge host state path'
[[ "$(cat "$state_home/engine-pin")" == "$new_engine" ]] || fail 'host pin state has the wrong SHA'
[[ "$(cat "$state_home/engine-selections/$new_engine")" == "$new_engine" ]] || fail 'host state has the wrong selector'
[[ "$(jq -r .engine "$state_home/engine-pin-configs/$new_engine/build.json")" == "$new_engine" ]] \
  || fail 'host config snapshot has the wrong engine SHA'
gate_snapshot="$state_home/engine-pin-configs/$new_engine"
gate_module="$gate_snapshot/scripts/release/lib-migration-gate.sh"
[[ -f "$gate_module" ]] || fail 'pin config snapshot omitted the configured migration gate'
gate_result=$(ZF_ENGINE_DIR="$engine_dir" ZF_REPO_DIR="$gate_snapshot" ZF_CONFIG_ROOT="$gate_snapshot" ZF_PACK_DIR='' \
  bash -c 'source "$ZF_ENGINE_DIR/config.sh"; gate=$(zf_migration_gate_file) || exit 1; source "$gate"; printf "%s|%s" "$gate" "${MIGRATION_GATE_LOADED:-}"')
[[ "$gate_result" == "$gate_module|yes" ]] || fail 'timer migration gate did not resolve from the pin config snapshot'
[[ ! -e "$state_agent/engine-pin" && ! -e "$state_agent/engine-pin-configs" ]] || fail 'new pin state was written under the agent home'
assert_target_unchanged "$state_target" "$tmp/state-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'engine pin and config snapshot live in Zenoforge host state'

same_target=$(setup_target same-sha)
same_agent=$(setup_agent same-sha)
same_state=$(state_home_for same-sha)
same_source="$tmp/same-sha-source"
mkdir -p "$same_source"
cp -a -- "$same_target/.zenoforge/." "$same_source/"
same_calls="$tmp/same-sha.calls"
same_scopes="$tmp/same-sha.scopes"
: > "$same_calls"
: > "$same_scopes"
: > "$tmp/gh.calls"
baseline "$same_target" "$tmp/same-sha-origin.git"
if ! PIN_CALLS="$same_calls" PIN_SCOPE_CALLS="$same_scopes" PIN_GH_CALLS="$tmp/gh.calls" \
  AGENT_HOME="$same_agent" ZF_STATE_HOME="$same_state" ZF_ENGINE_PIN_SOURCE_CONFIG="$same_source" \
  ZF_ENGINE_CHANNEL_REMOTE="$channel_store" ZF_ENGINE_SYNC="$tmp/bin/engine-sync" \
  PIN_EXPECTED_ENGINE="$old_engine" PIN_EXPECTED_SELECTION=candidate ZF_LOCAL_CLONE="$engine_repo" \
  bash "$pin_script" candidate "$same_target" --engine-pin > "$tmp/same-sha.out" 2>&1; then
  cat "$tmp/same-sha.out" >&2
  fail 'same-SHA channel selection did not record host pin state'
fi
[[ "$(cat "$same_state/engine-pin")" == "$old_engine" ]] || fail 'same-SHA install did not persist the active SHA'
[[ "$(jq -r .engine_selection "$same_state/engine-pin-configs/$old_engine/build.json")" == candidate ]] \
  || fail 'same-SHA install did not persist the channel selector in its host snapshot'
[[ "$(cat "$same_state/engine-selections/$old_engine")" == candidate ]] || fail 'same-SHA install did not persist its selector'
same_report=$(AGENT_HOME="$same_agent" ZF_STATE_HOME="$same_state" bash "$script_dir/../engine/engine-pin.sh" report)
[[ "$(jq -r .requested_selector <<<"$same_report")" == candidate ]] || fail 'same-SHA live report omitted the requested channel'
[[ "$(jq -r .active_sha <<<"$same_report")" == "$old_engine" ]] || fail 'same-SHA live report omitted the active SHA'
[[ ! -s "$same_calls" ]] || fail 'same-SHA install needlessly ran engine build hooks'
assert_target_unchanged "$same_target" "$tmp/same-sha-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'a same-SHA channel selection records host state without touching the target repository'

fresh_target=$(setup_target fresh-host)
fresh_agent=$(setup_agent fresh-host)
fresh_state=$(state_home_for fresh-host)
fresh_source="$tmp/fresh-host-source"
mkdir -p "$fresh_source"
cp -a -- "$fresh_target/.zenoforge/." "$fresh_source/"
cp -a -- "$fresh_source/." "$engine_repo/.zenoforge/"
fresh_calls="$tmp/fresh-host.calls"
fresh_scopes="$tmp/fresh-host.scopes"
: > "$fresh_calls"
: > "$fresh_scopes"
: > "$tmp/gh.calls"
baseline "$fresh_target" "$tmp/fresh-host-origin.git"
[[ ! -e "$fresh_state/engine-pin" ]] || fail 'fresh host fixture unexpectedly has a pin file'
if ! PIN_CALLS="$fresh_calls" PIN_SCOPE_CALLS="$fresh_scopes" PIN_GH_CALLS="$tmp/gh.calls" \
  AGENT_HOME="$fresh_agent" ZF_STATE_HOME="$fresh_state" \
  ZF_ENGINE_CHANNEL_REMOTE="$channel_store" ZF_ENGINE_SYNC="$tmp/bin/engine-sync" \
  PIN_EXPECTED_ENGINE="$new_engine" PIN_EXPECTED_SELECTION=stable ZF_LOCAL_CLONE="$engine_repo" \
  bash "$pin_script" stable "$fresh_target" --engine-pin > "$tmp/fresh-host.out" 2>&1; then
  cat "$tmp/fresh-host.out" >&2
  fail 'channel install failed on a host without an engine-pin file'
fi
[[ "$(cat "$fresh_state/engine-pin")" == "$new_engine" ]] || fail 'fresh host did not store the resolved engine SHA'
[[ "$(jq -r .engine "$fresh_state/engine-pin-configs/$new_engine/build.json")" == "$new_engine" ]] \
  || fail 'fresh host snapshot did not resolve the selected channel to its SHA'
[[ "$(jq -r .engine_selection "$fresh_state/engine-pin-configs/$new_engine/build.json")" == stable ]] \
  || fail 'fresh host snapshot did not record the channel selector'
[[ "$(cat "$fresh_state/engine-selections/$new_engine")" == stable ]] || fail 'fresh host did not record the channel selector'
[[ ! -e "$fresh_agent/engine-pin" && ! -e "$fresh_agent/engine-pin-configs" ]] \
  || fail 'fresh host pin state was written under the agent home'
assert_target_unchanged "$fresh_target" "$tmp/fresh-host-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'a fresh host installs the selected release using only the host snapshot'

invalid_target=$(setup_target invalid-selection)
invalid_agent=$(setup_agent invalid-selection)
invalid_calls="$tmp/invalid-selection.calls"
invalid_scopes="$tmp/invalid-selection.scopes"
: > "$invalid_calls"
: > "$invalid_scopes"
: > "$tmp/gh.calls"
baseline "$invalid_target" "$tmp/invalid-selection-origin.git"
if PIN_ENGINE_SELECTION=preview run_pin "$invalid_calls" "$invalid_scopes" "$invalid_agent" "$invalid_target" --engine-pin \
  > "$tmp/invalid-selection.out" 2>&1; then
  fail 'pin-vecta accepted an unknown selector'
fi
[[ "$(cat "$(state_home_for invalid-selection)/engine-pin")" == "$old_engine" ]] \
  || fail 'invalid selector changed host pin state'
[[ ! -s "$tmp/gh.calls" ]] || fail 'invalid selector reached the GitHub CI lookup'
assert_target_unchanged "$invalid_target" "$tmp/invalid-selection-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'an invalid selector refuses before changing host or target state'

unpublished_tree=$(git -C "$engine_repo" rev-parse "$new_engine^{tree}")
unpublished_sha=$(printf 'unpublished fixture commit\n' | git -C "$engine_repo" -c user.name=fixture -c user.email=fixture@example.invalid \
  commit-tree "$unpublished_tree" -p "$new_engine")
unpublished_target=$(setup_target unpublished-selection)
unpublished_agent=$(setup_agent unpublished-selection)
unpublished_calls="$tmp/unpublished-selection.calls"
unpublished_scopes="$tmp/unpublished-selection.scopes"
: > "$unpublished_calls"
: > "$unpublished_scopes"
: > "$tmp/gh.calls"
baseline "$unpublished_target" "$tmp/unpublished-selection-origin.git"
if PIN_ENGINE_SHA="$unpublished_sha" PIN_ENGINE_SELECTION="$unpublished_sha" \
  run_pin "$unpublished_calls" "$unpublished_scopes" "$unpublished_agent" "$unpublished_target" --engine-pin \
  > "$tmp/unpublished-selection.out" 2>&1; then
  fail 'pin-vecta accepted an unpublished local engine SHA'
fi
[[ "$(cat "$(state_home_for unpublished-selection)/engine-pin")" == "$old_engine" ]] \
  || fail 'unpublished SHA changed host pin state'
[[ ! -s "$tmp/gh.calls" ]] || fail 'unpublished SHA reached the GitHub CI lookup'
assert_target_unchanged "$unpublished_target" "$tmp/unpublished-selection-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'an unpublished local SHA refuses before changing host or target state'
product_gate_target=$(setup_target product-gate)
printf '{"migration":{"gate":"scripts/release/lib-migration-gate.sh"}}\n' \
  > "$product_gate_target/.zenoforge/release.json"
mkdir -p "$product_gate_target/scripts/release"
printf 'MIGRATION_GATE_LOADED=product\n' \
  > "$product_gate_target/scripts/release/lib-migration-gate.sh"
product_gate_agent=$(setup_agent product-gate)
ln -s "$product_gate_target" "$product_gate_agent/checkout"
git -C "$product_gate_target" add -A
git -C "$product_gate_target" commit -qm 'fixture: product migration gate'
git -C "$product_gate_target" push -q origin main
product_gate_calls="$tmp/product-gate.calls"
product_gate_scopes="$tmp/product-gate.scopes"
: > "$product_gate_calls" "$product_gate_scopes" "$tmp/gh.calls"
baseline "$product_gate_target" "$tmp/product-gate-origin.git"
product_gate_home=$(state_home_for product-gate)
if ! PIN_CONFIG_ARGUMENT="$product_gate_home/engine-pin-configs/$new_engine" \
  run_pin "$product_gate_calls" "$product_gate_scopes" "$product_gate_agent" "$product_gate_target" --engine-pin \
  > "$tmp/product-gate.out" 2>&1; then
  cat "$tmp/product-gate.out" >&2
  fail 'product migration gate was not recovered from the target checkout'
fi
[[ ! -e "$product_gate_home/engine-pin-configs/$old_engine/scripts/release/lib-migration-gate.sh" ]] \
  || fail 'product migration gate fixture unexpectedly started in the pin config snapshot'
product_gate_module="$product_gate_home/engine-pin-configs/$new_engine/scripts/release/lib-migration-gate.sh"
[[ -f "$product_gate_module" ]] || fail 'pin config snapshot omitted the target migration gate'
cmp -s "$product_gate_target/scripts/release/lib-migration-gate.sh" "$product_gate_module" \
  || fail 'pin config snapshot has the wrong target migration gate'
product_gate_result=$(ZF_ENGINE_DIR="$engine_dir" ZF_REPO_DIR="${product_gate_module%/scripts/release/lib-migration-gate.sh}" \
  ZF_CONFIG_ROOT="${product_gate_module%/scripts/release/lib-migration-gate.sh}" ZF_PACK_DIR='' \
  bash -c 'source "$ZF_ENGINE_DIR/config.sh"; gate=$(zf_migration_gate_file) || exit 1; source "$gate"; printf "%s|%s" "$gate" "${MIGRATION_GATE_LOADED:-}"')
[[ "$product_gate_result" == "$product_gate_module|product" ]] \
  || fail 'timer migration gate did not resolve from the product gate in the pin snapshot'
assert_target_unchanged "$product_gate_target" "$tmp/product-gate-origin.git" \
  "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'configured product migration gate is staged from the target checkout'


rm -rf -- "$product_gate_home/engine-pin-configs/$new_engine"
printf '%s\n' "$old_engine" > "$product_gate_home/engine-pin"
old_live_dry_agent="$tmp/old-live-dry-agent"
old_live_dry_state="$old_live_dry_agent/state"
old_live_dry_engine="$tmp/old-live-dry-engine"
old_live_engine=$(cd -- "$product_gate_agent/engine-live" && pwd -P)
cp "$tmp/bin/engine-sync" "$old_live_engine/engine-sync.sh"
chmod +x "$old_live_engine/engine-sync.sh"
mkdir -p "$old_live_dry_state/engine-pin-configs/$old_engine"
cp -a -- "$product_gate_home/engine-pin-configs/$old_engine/." "$old_live_dry_state/engine-pin-configs/$old_engine/"
printf '%s\n' "$old_engine" > "$old_live_dry_state/engine-pin"
ln -s "$old_live_engine" "$old_live_dry_agent/engine-live"
git clone -q --shared "$engine_repo" "$old_live_dry_engine"
[[ ! -e "$old_live_dry_agent/checkout" ]] || fail 'old live dry-run fixture unexpectedly has a scratch checkout link'
if ! PIN_CALLS="$product_gate_calls" PIN_SCOPE_CALLS="$product_gate_scopes" PIN_GH_CALLS="$tmp/gh.calls" \
  AGENT_HOME="$old_live_dry_agent" ZF_STATE_HOME="$old_live_dry_state" \
  ZF_ENGINE_PIN_CONFIG_ROOT="$old_live_dry_state/engine-pin-configs" \
  ZF_ENGINE_PIN_SOURCE_CONFIG="$old_live_dry_state/engine-pin-configs/$old_engine" \
  ZF_ENGINE_SYNC="$old_live_engine/engine-sync.sh" ZF_LOCAL_CLONE="$old_live_dry_engine" \
  GH="$tmp/bin/gh" bash "$pin_script" "$new_engine" "$old_live_dry_state/engine-pin-configs/$new_engine" --engine-pin \
  > "$tmp/product-gate-old-live.out" 2>&1; then
  cat "$tmp/product-gate-old-live.out" >&2
  fail 'pin preparation did not recover the migration gate through the old live dry-run context'
fi
old_live_gate="$old_live_dry_state/engine-pin-configs/$new_engine/scripts/release/lib-migration-gate.sh"
[[ -f "$old_live_gate" ]] || fail 'old live dry-run context omitted the target migration gate'
cmp -s "$product_gate_target/scripts/release/lib-migration-gate.sh" "$old_live_gate" \
  || fail 'old live dry-run context staged the wrong migration gate'
[[ "$(cat "$old_live_dry_state/engine-pin")" == "$new_engine" ]] || fail 'scratch pin state was not updated by pin preparation'
[[ "$(cat "$product_gate_home/engine-pin")" == "$old_engine" ]] || fail 'old live dry run changed the source host pin'
[[ ! -e "$product_gate_home/engine-pin-configs/$new_engine" ]] || fail 'old live dry run published a source host snapshot'
assert_target_unchanged "$product_gate_target" "$tmp/product-gate-origin.git" \
  "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'pin preparation stages the target-only gate with the old live dry-run call shape'

changed_target=$(setup_target resolved-config)
changed_agent=$(setup_agent resolved-config)
changed_calls="$tmp/resolved-config.calls"
changed_scopes="$tmp/resolved-config.scopes"
: > "$changed_calls"
: > "$changed_scopes"
: > "$tmp/gh.calls"
baseline "$changed_target" "$tmp/resolved-config-origin.git"
if ! PIN_PREFLIGHT_CHANGED=1 run_pin "$changed_calls" "$changed_scopes" "$changed_agent" "$changed_target" --engine-pin > "$tmp/resolved-config.out" 2>&1; then
  cat "$tmp/resolved-config.out" >&2
  fail 'engine-owned changed config was not accepted with a host snapshot row'
fi
changed_state=$(state_home_for resolved-config)
grep -Fq 'pin-vecta: recorded verified engine changes in the pin config snapshot:' "$tmp/resolved-config.out" \
  || fail 'resolved config row was not recorded in host state'
grep -Fq "engine pin $new_engine changes resolved config" "$changed_state/engine-pin-configs/$new_engine/build/intended-changes.tsv" \
  || fail 'resolved config row was not included in the snapshot'
[[ ! -e "$changed_target/.zenoforge/build/intended-changes.tsv" ]] || fail 'resolved config row was written to VectA'
assert_target_unchanged "$changed_target" "$tmp/resolved-config-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'verified intended config rows are stored with the Zenoforge snapshot'

fail_target=$(setup_target preflight-fail)
fail_agent=$(setup_agent preflight-fail)
fail_calls="$tmp/preflight-fail.calls"
fail_scopes="$tmp/preflight-fail.scopes"
: > "$fail_calls"
: > "$fail_scopes"
: > "$tmp/gh.calls"
baseline "$fail_target" "$tmp/preflight-fail-origin.git"
set +e
PIN_PREFLIGHT_FAIL=1 run_pin "$fail_calls" "$fail_scopes" "$fail_agent" "$fail_target" --land > "$tmp/preflight-fail.out" 2>&1
fail_status=$?
set -e
((fail_status == 1)) || fail 'failed preflight did not refuse the pin'
grep -Fq 'pin-vecta: refusing pin' "$tmp/preflight-fail.out" || fail 'failed preflight did not report a pin refusal'
! grep -Fq 'add this row to' "$tmp/preflight-fail.out" || fail 'preflight suggested editing VectA intended changes'
[[ "$(cat "$(state_home_for preflight-fail)/engine-pin")" == "$old_engine" ]] || fail 'failed preflight changed host pin state'
[[ "$(sed -n 's/^zenoforge_sha=//p' "$fail_agent/engine-versions/$old_engine/BUILD-INFO")" == "$old_engine" ]] \
  || fail 'failed preflight changed active pin state'
assert_target_unchanged "$fail_target" "$tmp/preflight-fail-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'failed preflight leaves both host pin and VectA unchanged'

override_target=$(setup_target override)
printf 'hotfix/one.sh\t%s\tPACK\toverride\n' "$old_blob" > "$override_target/.zenoforge/build/overrides.tsv"
printf 'echo old one\necho shared line\necho local pack line\n' \
  > "$override_target/.zenoforge/build/pack/scripts/agent/hotfix/one.sh"
git -C "$override_target" add -A
git -C "$override_target" commit -qm 'fixture: local pack override'
git -C "$override_target" push -q origin main
override_calls="$tmp/override.calls"
override_scopes="$tmp/override.scopes"
: > "$override_calls"
: > "$override_scopes"
: > "$tmp/gh.calls"
baseline "$override_target" "$tmp/override-origin.git"
if ! run_pin "$override_calls" "$override_scopes" "$(setup_agent override)" "$override_target" --engine-pin > "$tmp/override.out" 2>&1; then
  cat "$tmp/override.out" >&2
  fail 'clean three-way override merge failed in scratch target'
fi
grep -Fq 'pin-vecta: merged override hotfix/one.sh' "$tmp/override.out" || fail 'clean override merge was not reported'
override_snapshot="$(state_home_for override)/engine-pin-configs/$new_engine"
grep -Fq 'echo engine-only line' "$override_snapshot/build/pack/scripts/agent/hotfix/one.sh" || fail 'engine edit was missing from the pin snapshot'
grep -Fq 'echo local pack line' "$override_snapshot/build/pack/scripts/agent/hotfix/one.sh" || fail 'local pack edit was missing from the pin snapshot'
assert_target_unchanged "$override_target" "$tmp/override-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'clean override merge is preflighted in scratch and leaves VectA unchanged'

git -C "$engine_repo" checkout -q --detach "$new_engine"
printf 'echo candidate engine line\necho shared line\n' > "$engine_repo/engine/hotfix/one.sh"
git -C "$engine_repo" add engine/hotfix/one.sh
git -C "$engine_repo" commit -qm 'fixture: PR changes overridden file A'
override_change_a=$(git -C "$engine_repo" rev-parse HEAD)
override_change_a_blob=$(git -C "$engine_repo" rev-parse "$override_change_a:engine/hotfix/one.sh")
git -C "$engine_repo" checkout -q --detach "$new_engine"
printf 'echo unrelated engine line\n' > "$engine_repo/engine/hotfix/two.sh"
git -C "$engine_repo" add engine/hotfix/two.sh
git -C "$engine_repo" commit -qm 'fixture: PR changes unrelated file B'
override_change_b=$(git -C "$engine_repo" rev-parse HEAD)
git -C "$engine_repo" checkout -q main

setup_stale_override_target() {
  local name=$1 target
  target=$(setup_target "$name")
  printf 'hotfix/one.sh\t%s\tPACK\toverride\n' "$old_blob" > "$target/.zenoforge/build/overrides.tsv"
  printf 'echo pack-only line\necho shared line\n' \
    > "$target/.zenoforge/build/pack/scripts/agent/hotfix/one.sh"
  git -C "$target" add -A
  git -C "$target" commit -qm 'fixture: already-red local pack override'
  git -C "$target" push -q origin main
  printf '%s\n' "$target"
}

stale_a_target=$(setup_stale_override_target stale-alert-a)
stale_a_agent=$(setup_agent stale-alert-a)
stale_a_calls="$tmp/stale-alert-a.calls"
stale_a_scopes="$tmp/stale-alert-a.scopes"
: > "$stale_a_calls"
: > "$stale_a_scopes"
: > "$tmp/gh.calls"
set +e
ZF_OVERRIDE_CHANGE_CONTEXT='PR #9221' PIN_ENGINE_SHA="$override_change_a" \
  run_pin "$stale_a_calls" "$stale_a_scopes" "$stale_a_agent" "$stale_a_target" --override-check \
  > "$tmp/stale-alert-a.out" 2>&1
stale_a_status=$?
set -e
((stale_a_status == 1)) || fail 'already-red override A did not refuse the changed engine PR'
grep -Fq "pin-vecta: alert: stale override base file=hotfix/one.sh recorded_base=$old_blob new_blob=$override_change_a_blob change=PR #9221" \
  "$tmp/stale-alert-a.out" || fail 'engine PR change to already-red override A did not report its stale base and new blob'
ok 'engine PR change to an already-red override reports file, base, new blob and PR'

stale_b_target=$(setup_stale_override_target stale-alert-b)
stale_b_agent=$(setup_agent stale-alert-b)
stale_b_calls="$tmp/stale-alert-b.calls"
stale_b_scopes="$tmp/stale-alert-b.scopes"
: > "$stale_b_calls"
: > "$stale_b_scopes"
: > "$tmp/gh.calls"
set +e
ZF_OVERRIDE_CHANGE_CONTEXT='PR #9222' PIN_ENGINE_SHA="$override_change_b" \
  run_pin "$stale_b_calls" "$stale_b_scopes" "$stale_b_agent" "$stale_b_target" --override-check \
  > "$tmp/stale-alert-b.out" 2>&1
stale_b_status=$?
set -e
((stale_b_status == 1)) || fail 'already-red override fixture did not remain red for unrelated file B'
! grep -Fq 'pin-vecta: alert: stale override base' "$tmp/stale-alert-b.out" \
  || fail 'unrelated engine change to file B raised a stale override alert for file A'
ok 'unrelated engine change to file B raises no stale override alert for already-red file A'

reseed_target=$(setup_target reseed)
printf 'policy v1\n' > "$reseed_target/.zenoforge/policy.txt"
git -C "$reseed_target" add -A
git -C "$reseed_target" commit -qm 'fixture: policy v1'
git -C "$reseed_target" push -q origin main
reseed_agent=$(setup_agent reseed)
reseed_state=$(state_home_for reseed)
mkdir -p "$reseed_state/engine-pin-configs/$old_engine/.scratch-supervisor"
cp -a -- "$reseed_target/.zenoforge/." "$reseed_state/engine-pin-configs/$old_engine/"
printf 'engine-written\n' > "$reseed_state/engine-pin-configs/$old_engine/.scratch-supervisor/marker"
printf '%s\n' "$old_engine" > "$reseed_state/engine-pin"
printf 'policy v2\n' > "$reseed_target/.zenoforge/policy.txt"
git -C "$reseed_target" commit -qam 'fixture: policy v2'
git -C "$reseed_target" push -q origin main
reseed_calls="$tmp/reseed.calls"
reseed_scopes="$tmp/reseed.scopes"
: > "$reseed_calls"
: > "$reseed_scopes"
: > "$tmp/gh.calls"
baseline "$reseed_target" "$tmp/reseed-origin.git"
if ! PIN_SKIP_STATE_SEED=1 run_pin "$reseed_calls" "$reseed_scopes" "$reseed_agent" "$reseed_target" --engine-pin > "$tmp/reseed.out" 2>&1; then
  cat "$tmp/reseed.out" >&2
  fail 'pin with a changed target .zenoforge failed'
fi
grep -Fq "pin-vecta: result=pin-state-updated sha=$new_engine" "$tmp/reseed.out" || fail 'changed target pin did not update pin state'
reseed_snapshot="$reseed_state/engine-pin-configs/$new_engine"
grep -Fxq 'policy v2' "$reseed_snapshot/policy.txt" || fail 'target .zenoforge change did not reach the next pin snapshot'
grep -Fxq 'engine-written' "$reseed_snapshot/.scratch-supervisor/marker" || fail 'engine-written snapshot file was lost on re-seed'
assert_target_unchanged "$reseed_target" "$tmp/reseed-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'target .zenoforge change reaches the next pin snapshot and keeps engine-written files'

pin_reseed="$script_dir/pin-reseed.sh"
reseed_seed=$(git -C "$reseed_target" log -1 --format=%H -- .zenoforge)
[[ "$(jq -r .seed "$reseed_snapshot/build.json")" == "$reseed_seed" ]] || fail 'pin did not record the target .zenoforge seed commit in build.json'
ok 'pin records the target .zenoforge seed commit'
drift_snapshot="$reseed_snapshot"
drift_alerts="$tmp/drift.alerts"
drift_env=(AGENT_HOME="$reseed_agent" ZF_STATE_HOME="$reseed_state" ZF_ALERTS_FILE="$drift_alerts")
: > "$drift_alerts"
if ! env "${drift_env[@]}" bash "$pin_reseed" --check "$new_engine" "$reseed_target" > "$tmp/drift-quiet.out" 2>&1; then
  cat "$tmp/drift-quiet.out" >&2
  fail 'drift check failed on a matching snapshot'
fi
[[ ! -s "$drift_alerts" ]] || fail 'drift alert fired on a matching snapshot with engine-written files'
printf 'policy v3\n' > "$reseed_target/.zenoforge/policy.txt"
git -C "$reseed_target" commit -qam 'fixture: policy v3'
git -C "$reseed_target" push -q origin main
baseline "$reseed_target" "$tmp/reseed-origin.git"
if ! env "${drift_env[@]}" bash "$pin_reseed" --dry-run "$new_engine" "$reseed_target" > "$tmp/drift-dry.out" 2>&1; then
  cat "$tmp/drift-dry.out" >&2
  fail 'pin re-seed dry run failed'
fi
grep -Fxq 'would-change policy.txt' "$tmp/drift-dry.out" || fail 'dry run did not report the changed prompt'
grep -Fxq 'policy v2' "$drift_snapshot/policy.txt" || fail 'dry run changed the pin snapshot'
[[ ! -s "$drift_alerts" ]] || fail 'dry run wrote a drift alert'
if ! env "${drift_env[@]}" bash "$pin_reseed" --check "$new_engine" "$reseed_target" > "$tmp/drift-check.out" 2>&1; then
  cat "$tmp/drift-check.out" >&2
  fail 'drift check failed on a changed prompt'
fi
grep -Fq "PIN-SNAPSHOT-DRIFT sha=$new_engine paths=policy.txt" "$drift_alerts" || fail 'drift alert did not name the changed prompt'
if ! env "${drift_env[@]}" bash "$pin_reseed" "$new_engine" "$reseed_target" > "$tmp/drift-apply.out" 2>&1; then
  cat "$tmp/drift-apply.out" >&2
  fail 'pin re-seed apply failed'
fi
grep -Fxq 'policy v3' "$drift_snapshot/policy.txt" || fail 're-seed did not copy the changed prompt'
grep -Fxq 'engine-written' "$drift_snapshot/.scratch-supervisor/marker" || fail 're-seed removed an engine-written file'
[[ "$(jq -r .seed "$drift_snapshot/build.json")" == "$(git -C "$reseed_target" log -1 --format=%H -- .zenoforge)" ]] \
  || fail 're-seed did not update the seed record'
assert_target_unchanged "$reseed_target" "$tmp/reseed-origin.git" "$BEFORE_HEAD" "$BEFORE_REFS" "$BEFORE_REMOTE" "$BEFORE_MANIFEST"
ok 'pin re-seed dry run, drift alert and apply keep engine-written files'

printf 'pin-vecta.test.sh: PASS\n'
