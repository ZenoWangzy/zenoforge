#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

root="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
guard="$root/engine/pre-push-guard.sh"
tmp="$test_env_root"

repo="$tmp/repo"
remote="$tmp/origin.git"
engine_repo_identity='example-owner/engine-fixture'
mkdir -p "$repo" "$tmp/bin" "$tmp/home"
git init -q --initial-branch=main "$repo"
git -C "$repo" config user.name 'Push Guard Test'
git -C "$repo" config user.email 'push-guard@example.test'
mkdir -p "$repo/engine/ci"
cp "$root/engine/land-admit.sh" "$repo/engine/land-admit.sh"
cp "$root/engine/ci/pr-required-aggregate.mjs" "$repo/engine/ci/pr-required-aggregate.mjs"
printf 'base\n' > "$repo/file.js"
git -C "$repo" add file.js engine/land-admit.sh engine/ci/pr-required-aggregate.mjs
git -C "$repo" commit -qm base
base_sha="$(git -C "$repo" rev-parse HEAD)"
git init -q --bare --initial-branch=main "$remote"
git -C "$repo" remote add origin "$remote"
git -C "$repo" push -q origin main
git -C "$repo" fetch -q origin main
git -C "$repo" checkout -qb agent/issue-123
printf 'local\n' >> "$repo/file.js"
git -C "$repo" commit -qam local
local_sha="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -qb agent/issue-docs "$base_sha"
printf 'docs\n' > "$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" -c user.name='Push Guard Test' -c user.email=push-guard@example.test commit -qm docs
docs_sha="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q agent/issue-123
git -C "$repo" checkout -qb remote-fixture "$base_sha"
printf 'remote\n' >> "$repo/file.js"
git -C "$repo" commit -qam remote
diverged_sha="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin "$diverged_sha:refs/heads/agent/issue-123"
git -C "$repo" checkout -q agent/issue-123

cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${PUSH_GUARD_CALLER_LOG:-}" ]]; then printf '%s\n' "${ZF_GH_CALLER:-unwrapped}" >> "$PUSH_GUARD_CALLER_LOG"; fi
if [[ "${PUSH_GUARD_API_DOWN:-0}" == 1 ]]; then
  echo 'fixture API offline' >&2
  exit 1
fi
case "${1:-} ${2:-}" in
  'pr view')
    jq -cn --arg sha "$PUSH_GUARD_REMOTE_SHA" \
      '{number:123,headRefName:"agent/issue-123",headRefOid:$sha,baseRefName:"main"}'
    ;;
  'pr list')
    jq -cn --arg sha "$PUSH_GUARD_REMOTE_SHA" --arg mergeable "$PUSH_GUARD_MERGEABLE" \
      '[{number:123,headRefName:"agent/issue-123",headRefOid:$sha,baseRefName:"main",mergeable:$mergeable,isDraft:false}]'
    ;;
  'pr checks')
    printf '%s\n' "$PUSH_GUARD_CHECKS"
    [[ "${PUSH_GUARD_CHECK_EXIT:-0}" == 0 ]] || exit "$PUSH_GUARD_CHECK_EXIT"
    ;;
  *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export HOME="$tmp/home" PATH="$tmp/bin:$PATH" ZF_PUSH_GUARD_LOG="$tmp/push-guard.log" ZF_ENGINE_DIR="$root/engine" ZF_ENGINE_REPO="$engine_repo_identity"

link='https://github.com/example-maintainer/example-repo/actions/runs/999/job/1000'
pass_checks="$(jq -cn --arg link "$link" '[{name:"CI",bucket:"pass",completedAt:"2026-10-10T00:00:00Z",link:$link}]')"
fail_checks="$(jq -cn --arg link "$link" '[{name:"CI",bucket:"fail",completedAt:"2026-10-10T00:00:00Z",link:$link}]')"

set_remote_head() {
  local sha="$1"
  git --git-dir="$remote" update-ref refs/heads/agent/issue-123 "$sha"
  export PUSH_GUARD_REMOTE_SHA="$sha"
}

run_guard() {
  local remote_sha="$1" branch="${2:-agent/issue-123}" pushed_sha="${3:-$local_sha}" ci_only="${4:-1}" status=0
  (cd "$repo" && printf 'refs/heads/%s %s refs/heads/%s %s\n' "$branch" "$pushed_sha" "$branch" "$remote_sha" \
    | ZF_TESTS_CI_ONLY="$ci_only" "$guard" origin "$remote" > "$tmp/stdout" 2> "$tmp/stderr") || status=$?
  return "$status"
}

common="$(git -C "$repo" rev-parse --git-common-dir)"
[[ "$common" == /* ]] || common="$repo/$common"
set_remote_head "$base_sha"
export PUSH_GUARD_MERGEABLE=CONFLICTING PUSH_GUARD_CHECKS="$pass_checks" PUSH_GUARD_CHECK_EXIT=0
git -C "$repo" checkout -qb duplicate-rule-anchors "$local_sha"
mkdir -p "$repo/docs"
cat > "$repo/docs/enforced-rules.md" <<'EOF'
| Rule | Enforcer |
|---|---|
| <a name="rule-duplicate"></a> First rule | `first` |
| <a name="rule-duplicate"></a> Second rule | `second` |
EOF
git -C "$repo" add docs/enforced-rules.md
git -C "$repo" -c user.name='Push Guard Test' -c user.email=push-guard@example.test commit -qm 'duplicate enforced-rule anchor'
duplicate_anchor_sha="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q agent/issue-123
set_remote_head "$base_sha"
if run_guard "$base_sha" agent/issue-123 "$duplicate_anchor_sha"; then
  echo 'not ok - duplicate enforced-rule anchor allowed a worker push' >&2
  exit 1
fi
grep -Fq 'duplicate rule anchor rule-duplicate' "$tmp/stderr" || { cat "$tmp/stderr" >&2; echo 'not ok - duplicate anchor refusal omitted the rule key' >&2; exit 1; }
echo 'ok - duplicate enforced-rule anchor refuses a worker push'

if run_guard "$base_sha" agent/issue-123 "$local_sha" 0; then echo 'not ok - manual code push without a local receipt' >&2; exit 1; fi
grep -Fq 'no test receipt' "$tmp/stderr"
echo 'ok - manual code push requires a local receipt'
mkdir -p "$common/zf-test-receipts"
printf '0\tbash engine/example.test.sh\n' > "$common/zf-test-receipts/$local_sha"
if ! run_guard "$base_sha" agent/issue-123 "$local_sha" 0; then cat "$tmp/stderr" >&2; echo 'not ok - green manual receipt' >&2; exit 1; fi
echo 'ok - green manual receipt allows a code push'
printf '0\tbash engine/example.test.sh\n1\tbash engine/example.test.sh\n' > "$common/zf-test-receipts/$local_sha"
if run_guard "$base_sha" agent/issue-123 "$local_sha" 0; then echo 'not ok - failed manual receipt allows a code push' >&2; exit 1; fi
grep -Fq 'is not green' "$tmp/stderr"
echo 'ok - failed manual receipt refuses a code push'
rm -f -- "$common/zf-test-receipts/$local_sha"
if ! run_guard "$base_sha"; then cat "$tmp/stderr" >&2; echo 'not ok - code push without a local receipt' >&2; exit 1; fi
echo 'ok - code push does not require a local receipt'
mkdir -p "$common/zf-test-receipts"
printf '0\tbash engine/example.test.sh\n1\tbash engine/example.test.sh\n' > "$common/zf-test-receipts/$local_sha"
if ! run_guard "$base_sha"; then cat "$tmp/stderr" >&2; echo 'not ok - failed local receipt blocked a code push' >&2; exit 1; fi
echo 'ok - local receipt contents do not gate a code push'
printf '0\tbash engine/example.test.sh\n' > "$common/zf-test-receipts/$base_sha"
printf '0\tbash engine/example.test.sh\n' > "$common/zf-test-receipts/$diverged_sha"
if ! run_guard "$base_sha" agent/issue-other "$diverged_sha"; then cat "$tmp/stderr" >&2; echo 'not ok - another branch push without a local receipt' >&2; exit 1; fi
echo 'ok - local receipts do not gate a push to another branch'
if ! run_guard "$base_sha" agent/issue-docs "$docs_sha" 0; then cat "$tmp/stderr" >&2; echo 'not ok - documentation-only push exemption' >&2; exit 1; fi
echo 'ok - documentation-only push remains exempt'
git -C "$repo" remote set-url origin "https://github.com/$engine_repo_identity.git"
if ! run_guard "$base_sha" agent/issue-123 "$local_sha" 0; then cat "$tmp/stderr" >&2; echo 'not ok - engine-origin push exemption' >&2; exit 1; fi
echo 'ok - engine-origin push remains exempt'
rm -f -- "$common/zf-test-receipts/$local_sha"
git -C "$repo" remote set-url origin https://github.com/example-maintainer/example-repo.git
if run_guard "$base_sha" agent/issue-123 "$local_sha" 0; then echo 'not ok - non-engine code push without a local receipt' >&2; exit 1; fi
grep -Fq 'no test receipt' "$tmp/stderr"
echo 'ok - non-engine code push requires a local receipt'
git -C "$repo" remote set-url origin "$remote"
: > "$ZF_PUSH_GUARD_LOG"

set_remote_head "$diverged_sha"
export PUSH_GUARD_MERGEABLE=MERGEABLE PUSH_GUARD_CHECKS="$pass_checks" PUSH_GUARD_CHECK_EXIT=0
if run_guard "$diverged_sha"; then echo 'not ok - Rule A refuses green non-fast-forward push' >&2; exit 1; fi
grep -Fq 'Keep this head for the scheduler merge lane' "$tmp/stderr"
echo 'ok - Rule A refuses green mergeable non-fast-forward push'

export PUSH_GUARD_MERGEABLE=CONFLICTING ZF_PUSH_GUARD_OVERRIDE_REASON=conflict-sweeper-conflicting-pr
if ! run_guard "$diverged_sha"; then cat "$tmp/stderr" >&2; echo 'not ok - conflict sweeper override' >&2; exit 1; fi
grep -Fq 'conflict-sweeper-conflicting-pr' "$ZF_PUSH_GUARD_LOG"
unset ZF_PUSH_GUARD_OVERRIDE_REASON
echo 'ok - Rule A allows and logs conflict sweeper override'

set_remote_head "$base_sha"
export PUSH_GUARD_MERGEABLE=MERGEABLE PUSH_GUARD_CHECKS="$fail_checks" PUSH_GUARD_CHECK_EXIT=1
if ! run_guard "$base_sha"; then cat "$tmp/stderr" >&2; echo 'not ok - repair push without local test receipt' >&2; exit 1; fi
echo 'ok - Rule B allows repair pushes without a local test receipt'

main_red_link='https://github.com/example-maintainer/example-repo/actions/runs/888/job/1000'
main_red_checks="$(jq -cn --arg link "$main_red_link" '[{name:"CI",bucket:"fail",completedAt:"2026-10-10T00:00:00Z",link:$link}]')"
set_remote_head "$base_sha"
export PUSH_GUARD_CHECKS="$main_red_checks" ZF_PUSH_GUARD_OVERRIDE_REASON=main-red-stale-shared-failure
if ! (cd "$repo" && bash "$guard" --record-override 123 888 "$main_red_link"); then
  echo 'not ok - main-red override record' >&2
  exit 1
fi
if ! run_guard "$base_sha"; then cat "$tmp/stderr" >&2; echo 'not ok - guard must consume main-red override event' >&2; exit 1; fi
echo 'ok - guard consumes exact main-red override event for matching PR head and failed run'

set_remote_head "$diverged_sha"
if run_guard "$diverged_sha"; then echo 'not ok - main-red override must not authorize a different remote head' >&2; exit 1; fi
grep -Fq 'invalid-main-red-override' "$ZF_PUSH_GUARD_LOG"
unset ZF_PUSH_GUARD_OVERRIDE_REASON
echo 'ok - main-red override does not authorize different remote head'

set_remote_head "$diverged_sha"
export PUSH_GUARD_API_DOWN=1 PUSH_GUARD_MERGEABLE=MERGEABLE PUSH_GUARD_CHECKS="$pass_checks"
if ! run_guard "$diverged_sha"; then cat "$tmp/stderr" >&2; echo 'not ok - API outage must fail open' >&2; exit 1; fi
grep -Fq 'GitHub API unavailable; allowing push' "$tmp/stderr"
grep -Fq 'api-unavailable' "$ZF_PUSH_GUARD_LOG"
unset PUSH_GUARD_API_DOWN
echo 'ok - GitHub API outage fails open and logs'

export ZF_PUSH_GUARD_OVERRIDE_REASON=main-red-stale-shared-failure
if ! (cd "$repo" && bash "$guard" --record-override 123 999 "$link"); then
  echo 'not ok - main-red override logger' >&2
  exit 1
fi
grep -Fq 'main-red-stale-shared-failure' "$ZF_PUSH_GUARD_LOG"
unset ZF_PUSH_GUARD_OVERRIDE_REASON
echo 'ok - main-red stale update override validates and logs'
jq -se 'map(.event) == ["refusal","override","override","override","refusal","api-unavailable","override"]' \
  "$ZF_PUSH_GUARD_LOG" >/dev/null
echo 'ok - each refusal, override and API fail-open appends one event line'

installer="$root/engine/install-pre-push-guard.sh"
install_repo="$tmp/install-repo"
install_remote="$tmp/install-origin.git"
install_home="$tmp/install-home"
mkdir -p "$install_repo/engine" "$install_home/night"
git init -q --initial-branch=main "$install_repo"
git -C "$install_repo" config user.name 'Push Guard Install Test'
git -C "$install_repo" config user.email 'push-guard-install@example.test'
cp "$guard" "$install_repo/engine/pre-push-guard.sh"
cp "$installer" "$install_repo/engine/install-pre-push-guard.sh"
git -C "$install_repo" add engine
git -C "$install_repo" commit -qm 'land guard fixture'
git init -q --bare --initial-branch=main "$install_remote"
git -C "$install_repo" remote add origin "$install_remote"
git -C "$install_repo" push -q origin main
git -C "$install_repo" fetch -q origin main
install_common="$(git -C "$install_repo" rev-parse --git-common-dir)"
if [[ "$install_common" != /* ]]; then install_common="$install_repo/$install_common"; fi
install_hook="$install_common/hooks/pre-push"
install_log="$install_home/night/night.log"
installed_caller_log="$tmp/installed-gh-callers"
run_installed_hook() (
  cd "$install_repo"
  export AGENT_HOME="$install_home" ZF_PUSH_GUARD_LOG="$install_log"
  export ZF_REPO=example-maintainer/example-repo ZF_GH_CALLER=
  unset ZF_ENGINE_DIR ZF_EXECUTION_MODULE_DIR
  export PUSH_GUARD_CALLER_LOG="$installed_caller_log" PUSH_GUARD_REMOTE_SHA="$install_sha"
  export ZF_PUSH_GUARD_OVERRIDE_REASON=main-red-stale-shared-failure
  bash "$install_hook" --record-override 123 999 "$link"
)
AGENT_HOME="$install_home" ZF_PUSH_GUARD_LOG="$install_log" bash "$installer" "$install_repo" 2> "$tmp/install.stderr"
cmp -s "$install_hook" "$install_repo/engine/pre-push-guard.sh"
[[ "$(git -C "$install_repo" config --local --get zenoforge.engine-dir)" == "$root/engine" ]] || { echo 'not ok - installer did not record transport module path' >&2; exit 1; }
echo 'ok - installer records the transport module path for installed hooks'
git -C "$install_repo" checkout -qb agent/issue-123
install_sha="$(git -C "$install_repo" rev-parse HEAD)"
: > "$installed_caller_log"
run_installed_hook > "$tmp/installed-hook.stdout" 2> "$tmp/installed-hook.stderr" || { cat "$tmp/installed-hook.stderr" >&2; exit 1; }
[[ -s "$installed_caller_log" ]] || { cat "$tmp/installed-hook.stderr" >&2; echo 'not ok - installed hook did not call gh' >&2; exit 1; }
! grep -Fxq unwrapped "$installed_caller_log" || { cat "$tmp/installed-hook.stderr" >&2; echo 'not ok - installed hook skipped the transport wrapper' >&2; exit 1; }
echo 'ok - installed hook loads transport from the engine module path'
git -C "$install_repo" config --local --unset zenoforge.engine-dir
: > "$installed_caller_log"
if run_installed_hook > "$tmp/unavailable-hook.stdout" 2> "$tmp/unavailable-hook.stderr"; then
  echo 'not ok - installed hook allowed push without transport' >&2
  exit 1
fi
[[ ! -s "$installed_caller_log" ]] || { echo 'not ok - installed hook called gh without transport' >&2; exit 1; }
grep -Fq 'transport wrapper unavailable' "$tmp/unavailable-hook.stderr" || { cat "$tmp/unavailable-hook.stderr" >&2; echo 'not ok - missing transport refusal was not reported' >&2; exit 1; }
echo 'ok - installed hook refuses to run without the transport wrapper'
bad_engine="$tmp/bad-engine"
mkdir -p "$bad_engine/lib.d"
printf 'false\n' > "$bad_engine/lib.d/transport.sh"
git -C "$install_repo" config --local zenoforge.engine-dir "$bad_engine"
: > "$installed_caller_log"
if run_installed_hook > "$tmp/failed-source-hook.stdout" 2> "$tmp/failed-source-hook.stderr"; then
  echo 'not ok - installed hook allowed push after transport source failed' >&2
  exit 1
fi
[[ ! -s "$installed_caller_log" ]] || { echo 'not ok - installed hook called gh after transport source failed' >&2; exit 1; }
grep -Fq 'transport wrapper failed to load' "$tmp/failed-source-hook.stderr" || { cat "$tmp/failed-source-hook.stderr" >&2; echo 'not ok - transport source failure was not reported' >&2; exit 1; }
echo 'ok - installed hook refuses when loading the transport wrapper fails'
echo 'ok - dispatcher installer installs exact guard version present on origin/main'

printf '# drift\n' >> "$install_hook"
AGENT_HOME="$install_home" ZF_PUSH_GUARD_LOG="$install_log" bash "$installer" "$install_repo" 2> "$tmp/install.stderr"
cmp -s "$install_hook" "$install_repo/engine/pre-push-guard.sh"
echo 'ok - installer removes and replaces hook that drifted from origin/main'

printf '\n# not landed\n' >> "$install_repo/engine/pre-push-guard.sh"
AGENT_HOME="$install_home" ZF_PUSH_GUARD_LOG="$install_log" bash "$installer" "$install_repo" 2> "$tmp/install.stderr"
[[ ! -e "$install_hook" ]]
git -C "$install_repo" checkout -q -- engine/pre-push-guard.sh
AGENT_HOME="$install_home" ZF_PUSH_GUARD_LOG="$install_log" bash "$installer" "$install_repo" 2> "$tmp/install.stderr"
cmp -s "$install_hook" "$install_repo/engine/pre-push-guard.sh"
echo 'ok - unlanded guard edit disables hook instead of installing ahead of main'

printf '# runtime drift\n' >> "$install_hook"
if ! (cd "$install_repo" && printf '' | AGENT_HOME="$install_home" ZF_PUSH_GUARD_LOG="$install_log" \
  bash "$install_hook" origin "$install_remote" 2> "$tmp/install.stderr"); then
  cat "$tmp/install.stderr" >&2
  echo 'not ok - stale installed hook should self-remove and fail open' >&2
  exit 1
fi
[[ ! -e "$install_hook" ]]
echo 'ok - installed hook self-removes and fails open when its body differs from origin/main'

grep -Fq 'hook-drift-removed' "$install_log"
if grep -Fq 'install-pre-push-guard.sh' "$root/engine/night/dispatch.sh"; then
  echo 'ok - dispatcher invokes landed-only hook installer'
else
  echo 'not ok - dispatcher does not invoke hook installer' >&2
  exit 1
fi

source "$root/engine/mac-autopilot/scheduler.d/size-admission.sh"
SIZE_ADMISSION_LINES=800
size_repo="$tmp/size-repo"
size_remote="$tmp/size-origin.git"
mkdir -p "$size_repo/engine/mac-autopilot/scheduler.d"
git init -q --initial-branch=main "$size_repo"
git -C "$size_repo" config user.name 'Push Guard Size Test'
git -C "$size_repo" config user.email 'push-guard-size@example.test'
cp "$guard" "$size_repo/engine/pre-push-guard.sh"
cp "$root/engine/install-pre-push-guard.sh" "$size_repo/engine/install-pre-push-guard.sh"
cp "$root/engine/mac-autopilot/scheduler.d/size-admission.sh" "$size_repo/engine/mac-autopilot/scheduler.d/size-admission.sh"
cp "$root/engine/land-admit.sh" "$size_repo/engine/land-admit.sh"
mkdir -p "$size_repo/tools"
printf '%s\n' 'tools/comment-baseline.txt linguist-generated' > "$size_repo/.gitattributes"
printf 'base\n' > "$size_repo/base.txt"
git -C "$size_repo" add .
git -C "$size_repo" commit -qm base
git init -q --bare --initial-branch=main "$size_remote"
git -C "$size_repo" remote add origin "$size_remote"
git -C "$size_repo" push -q origin main
source "$root/engine/mac-autopilot/scheduler.d/worker-command.sh"
source "$root/engine/mac-autopilot/scheduler.d/clones.sh"
export ZF_AGENT_GIT_USER_NAME='Push Guard Test' ZF_AGENT_GIT_USER_EMAIL=push-guard@example.test
jqf() { command jq "$@"; }
say() { :; }
: > "$tmp/product-lane-skills"
setup_size_worker() {
  local id="$1" branch="$2" unit_json="$3"
  local ROOT="$size_repo" WT_ROOT="$tmp/size-workers" UNITS="$tmp/size-units.json"
  local MAIN_HEAD="$(git -C "$size_repo" rev-parse HEAD)" SHA_RE='^[0-9a-f]{40,64}$'
  local STAMP=test TAG=test ZF_REPO=example/zenoforge ZF_PACK_REL=engine
  local CFG='{"size_admission":{}}' SIZE_ADMISSION_LINES=800 PRODUCT_LANE_SKILLS="$tmp/product-lane-skills"
  printf '%s\n' "$(jqf -cn --argjson unit "$unit_json" '{units:[$unit]}')" > "$UNITS"
  ensure_clone "$id" "$branch"
}
size_worker="$(setup_size_worker issue-801 agent/issue-801 '{"id":"issue-801","lane":"pr"}')"
mkdir -p "$size_worker/src"
awk 'BEGIN { for (i = 0; i < 801; i++) print "line" }' > "$size_worker/src/change.ts"
git -C "$size_worker" add src/change.ts
git -C "$size_worker" commit -qm oversized
size_record="$(changed_lines_in_checkout "$size_worker" main)"
IFS=$'\t' read -r size_count generated_count <<< "$size_record"
[[ "$size_count" == 801 && "$generated_count" == 0 ]] || { echo "not ok - size admission counted $size_record instead of 801 and 0" >&2; exit 1; }
if size_output="$(ZF_TESTS_CI_ONLY=1 git -C "$size_worker" push origin agent/issue-801 2>&1)"; then
  echo 'not ok - 801-line worker push passed' >&2
  exit 1
fi
grep -Fq 'SPLIT' <<<"$size_output" || { printf '%s\n' "$size_output" >&2; echo 'not ok - size refusal omitted SPLIT' >&2; exit 1; }
grep -Fq "$size_count changed lines" <<<"$size_output" || { printf '%s\n' "$size_output" >&2; echo 'not ok - push check count differed from changed_lines_in_checkout' >&2; exit 1; }
echo 'ok - worker push refuses 801 changed lines, reports SPLIT, and uses changed_lines_in_checkout count'

awk 'BEGIN { for (i = 0; i < 800; i++) print "line" }' > "$size_worker/src/change.ts"
git -C "$size_worker" add src/change.ts
git -C "$size_worker" commit -qm 'trim to admitted size'
if ! ZF_TESTS_CI_ONLY=1 git -C "$size_worker" push -q origin agent/issue-801; then
  echo 'not ok - 800-line worker push was refused' >&2
  exit 1
fi
echo 'ok - worker push admits 800 changed lines'

generated_worker="$(setup_size_worker issue-803 agent/issue-803 '{"id":"issue-803","lane":"pr"}')"
mkdir -p "$generated_worker/tools" "$generated_worker/src"
seq 1 1890 > "$generated_worker/tools/comment-baseline.txt"
seq 1 532 > "$generated_worker/src/handwritten.ts"
git -C "$generated_worker" add tools/comment-baseline.txt src/handwritten.ts
git -C "$generated_worker" commit -qm 'generated baseline and handwritten change'
size_record="$(changed_lines_in_checkout "$generated_worker" main)"
IFS=$'\t' read -r size_count generated_count <<< "$size_record"
[[ "$size_count" == 532 && "$generated_count" == 1890 ]] || { echo "not ok - generated worker size record was $size_record" >&2; exit 1; }
if ! ZF_TESTS_CI_ONLY=1 git -C "$generated_worker" push -q origin agent/issue-803; then
  echo 'not ok - attributed generated lines blocked a 532-line worker push' >&2
  exit 1
fi
echo 'ok - worker push excludes attributed generated lines and keeps their count separate'

unmarked_worker="$(setup_size_worker issue-804 agent/issue-804 '{"id":"issue-804","lane":"pr"}')"
mkdir -p "$unmarked_worker/tools" "$unmarked_worker/src"
seq 1 1890 > "$unmarked_worker/tools/unmarked-comment-baseline.txt"
seq 1 532 > "$unmarked_worker/src/handwritten.ts"
git -C "$unmarked_worker" add tools/unmarked-comment-baseline.txt src/handwritten.ts
git -C "$unmarked_worker" commit -qm 'unmarked baseline and handwritten change'
size_record="$(changed_lines_in_checkout "$unmarked_worker" main)"
IFS=$'\t' read -r size_count generated_count <<< "$size_record"
[[ "$size_count" == 2422 && "$generated_count" == 0 ]] || { echo "not ok - unmarked worker size record was $size_record" >&2; exit 1; }
if size_output="$(ZF_TESTS_CI_ONLY=1 git -C "$unmarked_worker" push origin agent/issue-804 2>&1)"; then
  echo 'not ok - unmarked 1,890-line worker push passed' >&2
  exit 1
fi
grep -Fq 'SPLIT' <<< "$size_output" || { printf '%s\n' "$size_output" >&2; echo 'not ok - unmarked generated file refusal omitted SPLIT' >&2; exit 1; }
grep -Fq '2422 changed lines' <<< "$size_output" || { printf '%s\n' "$size_output" >&2; echo 'not ok - unmarked generated lines were not counted' >&2; exit 1; }
echo 'ok - worker push counts generated-looking files without the attribute'

size_waived_worker="$(setup_size_worker issue-802 agent/issue-802 '{"id":"issue-802","lane":"pr","size_waiver":{"max_lines":1000}}')"
mkdir -p "$size_waived_worker/src"
awk 'BEGIN { for (i = 0; i < 801; i++) print "line" }' > "$size_waived_worker/src/change.ts"
git -C "$size_waived_worker" add src/change.ts
git -C "$size_waived_worker" commit -qm 'waived size'
if ! ZF_TESTS_CI_ONLY=1 git -C "$size_waived_worker" push -q origin agent/issue-802; then
  echo 'not ok - waived 801-line worker push was refused' >&2
  exit 1
fi
echo 'ok - worker push admits an 801-line diff with the unit size waiver'

