#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp="$test_env_root/pin-build"
cleanup_pin_build_test() {
  chmod -R u+w -- "$tmp" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_pin_build_test EXIT
engine_repo="$tmp/engine-repo"
snapshot="$tmp/snapshot"
agent="$tmp/agent"
old_engine="$agent/engine-versions/live/engine"
mkdir -p "$engine_repo/engine/lib.d" "$snapshot/build/pack/scripts/agent" \
  "$snapshot/skills/code-review" "$snapshot/skills/web-advisor-provider" "$old_engine" \
  "$agent"
printf '{}\n' > "$snapshot/config.json"
printf '# Layout\nZF_CI_RUNNER_PREFIX="deploy-ci"\n# Identity and host literals\n' > "$snapshot/build/engine.env.flip"
: > "$snapshot/build/runtime-deploy-identities.tsv"
printf 'skill\n' > "$snapshot/skills/code-review/SKILL.md"
printf 'skill\n' > "$snapshot/skills/web-advisor-provider/SKILL.md"
printf 'export {}\n' > "$snapshot/skills/web-advisor-provider/ask.cjs"
cp "$here/engine-sync.sh" "$here/pin-build.sh" "$here/config.sh" "$here/ci-target-config.mjs" "$here/pack-dir.mjs" "$engine_repo/engine/"
cp "$here/lib.d/scheduler-log.sh" "$engine_repo/engine/lib.d/"
chmod +x "$engine_repo/engine/engine-sync.sh" "$engine_repo/engine/pin-build.sh"
git -C "$engine_repo" init -q --initial-branch=main
git -C "$engine_repo" config user.name 'pin build fixture'
git -C "$engine_repo" config user.email 'pin-build@example.invalid'
git -C "$engine_repo" add engine
git -C "$engine_repo" commit -qm initial
engine_sha=$(git -C "$engine_repo" rev-parse HEAD)
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$engine_sha" > "$snapshot/build.json"
printf 'zenoforge_sha=%s\n' "$engine_sha" > "$agent/engine-versions/live/BUILD-INFO"
ln -s engine-versions/live/engine "$agent/engine-live"

checkout="$tmp/checkout"
mkdir -p "$checkout/scripts/ci" "$checkout/scripts/ops" "$checkout/.github"
printf 'selector\n' > "$checkout/scripts/ci/touched-package-selection.mjs"
printf 'target\n' > "$checkout/scripts/ops/employee-runtime-target.sh"
printf 'workflow\n' > "$checkout/.github/README"
printf 'lock\n' > "$checkout/pnpm-lock.yaml"
export ZF_SIBLING_REPO="$checkout"
sibling_out="$tmp/sibling-out"
mkdir -p "$sibling_out"
if ! env ZF_LOCAL_CLONE="$engine_repo" ZF_PIN_SNAPSHOT="$snapshot" ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --build "$engine_sha" "$engine_sha" --out "$sibling_out" > "$tmp/sibling-build.out" 2>&1; then
  cat "$tmp/sibling-build.out" >&2
  echo 'FAIL: pin build refused a target checkout beside the engine' >&2
  exit 1
fi
sibling_version=$(find "$sibling_out" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -print -quit)
for ref in scripts/ci/touched-package-selection.mjs ops/employee-runtime-target.sh scripts/ops/employee-runtime-target.sh .github/README scripts/agent/pin-build.sh; do
  [[ -e "$sibling_version/$ref" ]] || { echo "FAIL: pin-built version lacks sibling $ref" >&2; exit 1; }
done
[[ -e "$sibling_out/pnpm-lock.yaml" ]] || { echo 'FAIL: pin-built versions root lacks the checkout root entry pnpm-lock.yaml' >&2; exit 1; }

hash_snapshot="$tmp/hash-snapshot"
hash_success_tmp="$tmp/hash-success-tmp"
hash_failure_tmp="$tmp/hash-failure-tmp"
hash_interrupt_tmp="$tmp/hash-interrupt-tmp"
hash_fail_bin="$tmp/hash-fail-bin"
hash_interrupt_bin="$tmp/hash-interrupt-bin"
mkdir -p "$hash_snapshot/build/pack/scripts/agent/read-only-dir" \
  "$hash_snapshot/skills/code-review" "$hash_snapshot/skills/web-advisor-provider" \
  "$hash_success_tmp/zf-pin-hash.stale/repo/read-only-dir" \
  "$hash_success_tmp/zf-pin-hash.recent" "$hash_failure_tmp" "$hash_interrupt_tmp" \
  "$hash_fail_bin" "$hash_interrupt_bin"
printf 'read-only file\n' > "$hash_snapshot/build/pack/scripts/agent/read-only-dir/read-only.txt"
printf 'skill\n' > "$hash_snapshot/skills/code-review/SKILL.md"
printf 'skill\n' > "$hash_snapshot/skills/web-advisor-provider/SKILL.md"
printf 'export {}\n' > "$hash_snapshot/skills/web-advisor-provider/ask.cjs"
printf 'stale read-only file\n' > "$hash_success_tmp/zf-pin-hash.stale/repo/read-only-dir/read-only.txt"
chmod -R a-w "$hash_snapshot/build/pack/scripts/agent/read-only-dir"
chmod -R a-w "$hash_success_tmp/zf-pin-hash.stale"
touch -d '2 hours ago' "$hash_success_tmp/zf-pin-hash.stale"
assert_no_hash_scratch() {
  if compgen -G "$1/zf-pin-hash.*" >/dev/null; then
    printf 'FAIL: hash_tree left a scratch copy under %s\n' "$1" >&2
    return 1
  fi
}
if ! env TMPDIR="$hash_success_tmp" ZF_LOCAL_CLONE="$engine_repo" \
  ZF_PIN_SNAPSHOT="$hash_snapshot" ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --build "$engine_sha" "$engine_sha" --out "$hash_success_tmp" \
  > "$tmp/hash-success.out" 2>&1; then
  cat "$tmp/hash-success.out" >&2
  echo 'FAIL: hash_tree did not hash a read-only snapshot tree' >&2
  exit 1
fi
[[ ! -e "$hash_success_tmp/zf-pin-hash.stale" ]] \
  || { echo 'FAIL: hash_tree did not remove stale scratch at startup' >&2; exit 1; }
[[ -d "$hash_success_tmp/zf-pin-hash.recent" ]] \
  || { echo 'FAIL: hash_tree removed recent scratch' >&2; exit 1; }
rm -rf -- "$hash_success_tmp/zf-pin-hash.recent"
assert_no_hash_scratch "$hash_success_tmp"

real_git=$(command -v git)
cat > "$hash_fail_bin/git" <<WRAPPER
#!/usr/bin/env bash
for arg do last=\$arg; done
if [[ \$last == write-tree ]]; then
  echo 'forced git write-tree failure' >&2
  exit 42
fi
exec "$real_git" "\$@"
WRAPPER
chmod +x "$hash_fail_bin/git"
if env PATH="$hash_fail_bin:$PATH" TMPDIR="$hash_failure_tmp" \
  ZF_LOCAL_CLONE="$engine_repo" ZF_PIN_SNAPSHOT="$hash_snapshot" ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --build "$engine_sha" "$engine_sha" --out "$hash_failure_tmp" \
  > "$tmp/hash-failure.out" 2>&1; then
  echo 'FAIL: pin build succeeded after git write-tree failed' >&2
  exit 1
fi
grep -Fq 'forced git write-tree failure' "$tmp/hash-failure.out" \
  || { cat "$tmp/hash-failure.out" >&2; echo 'FAIL: write-tree failure was not observed' >&2; exit 1; }
assert_no_hash_scratch "$hash_failure_tmp"

real_cp=$(command -v cp)
cat > "$hash_interrupt_bin/cp" <<WRAPPER
#!/usr/bin/env bash
if [[ \${1:-} == -a && \${2:-} == "\$ZF_PIN_SNAPSHOT/build/pack/." ]]; then
  "$real_cp" -a "\$ZF_PIN_SNAPSHOT/build/pack/scripts" "\$3"
  : > "\$TMPDIR/hash-tree-copy-half"
  printf '%s\n' "\$PPID" > "\$TMPDIR/hash-tree.pid"
  while [[ ! -e "\$TMPDIR/hash-tree-continue" ]]; do sleep 0.01; done
  exit 0
else
  exec "$real_cp" "\$@"
fi
WRAPPER
chmod +x "$hash_interrupt_bin/cp"
env PATH="$hash_interrupt_bin:$PATH" TMPDIR="$hash_interrupt_tmp" \
  ZF_LOCAL_CLONE="$engine_repo" ZF_PIN_SNAPSHOT="$hash_snapshot" ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --build "$engine_sha" "$engine_sha" --out "$hash_interrupt_tmp" \
  > "$tmp/hash-interrupt.out" 2>&1 &
hash_build_pid=$!
for ((attempt = 0; attempt < 500; attempt++)); do
  [[ -s "$hash_interrupt_tmp/hash-tree.pid" ]] && break
  kill -0 "$hash_build_pid" 2>/dev/null || break
  sleep 0.01
done
if [[ ! -s "$hash_interrupt_tmp/hash-tree.pid" ]]; then
  wait "$hash_build_pid" || :
  cat "$tmp/hash-interrupt.out" >&2
  echo 'FAIL: hash_tree did not reach the controlled copy phase' >&2
  exit 1
fi
hash_tree_pid=$(<"$hash_interrupt_tmp/hash-tree.pid")
if [[ ! "$hash_tree_pid" =~ ^[0-9]+$ || ! -e "$hash_interrupt_tmp/hash-tree-copy-half" ]]; then
  : > "$hash_interrupt_tmp/hash-tree-continue"
  wait "$hash_build_pid" || :
  cat "$tmp/hash-interrupt.out" >&2
  echo 'FAIL: hash_tree copy phase marker is invalid' >&2
  exit 1
fi
if ! kill -TERM "$hash_tree_pid"; then
  : > "$hash_interrupt_tmp/hash-tree-continue"
  wait "$hash_build_pid" || :
  cat "$tmp/hash-interrupt.out" >&2
  echo 'FAIL: could not signal hash_tree during the copy phase' >&2
  exit 1
fi
: > "$hash_interrupt_tmp/hash-tree-continue"
if wait "$hash_build_pid"; then
  cat "$tmp/hash-interrupt.out" >&2
  echo 'FAIL: pin build survived SIGTERM to hash_tree' >&2
  exit 1
fi
assert_no_hash_scratch "$hash_interrupt_tmp"

mkdir -p "$tmp/eval-runtime"
printf '{"engine":{"eval_on_pin":{"enabled":false}}}\n' > "$tmp/eval-runtime/config.json"
export MAC_AUTOPILOT_RUNTIME_DIR="$tmp/eval-runtime"
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\nZF_CI_RUNNER_USER=unit-runner\n' > "$agent/engine.env"
if output=$(env -u ZF_CI_RUNNER_PREFIX -u ZF_CI_SUITES_LANE \
  AGENT_HOME="$agent" \
  ZF_BUILD_ENGINE="$engine_sha" \
  ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$engine_repo" \
  ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$snapshot" "$agent" 2>&1); then
  echo 'FAIL: converge flipped to an engine missing CI_SUITES_LANE' >&2
  exit 1
fi
grep -Fq 'CI_SUITES_LANE' <<<"$output" || { echo 'FAIL: missing target value was not logged' >&2; exit 1; }
[[ "$(readlink -e "$agent/engine-live")" == "$old_engine" ]] || { echo 'FAIL: missing target value did not hold the engine flip' >&2; exit 1; }
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\nZF_CI_SUITES_LANE=unit-suites\n' > "$agent/engine.env"
if output=$(env -u ZF_CI_RUNNER_PREFIX -u ZF_CI_RUNNER_USER -u TARGET_CI_RUNNER_USER -u ZF_CI_SUITES_LANE \
  AGENT_HOME="$agent" \
  ZF_BUILD_ENGINE="$engine_sha" \
  ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$engine_repo" \
  ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$snapshot" "$agent" 2>&1); then
  echo 'FAIL: converge accepted a target missing CI_RUNNER_USER' >&2
  exit 1
fi
grep -Fq 'Missing target configuration: CI_RUNNER_USER' <<<"$output" \
  || { printf 'FAIL: missing runner user was not logged: %s\n' "$output" >&2; exit 1; }
[[ "$(readlink -e "$agent/engine-live")" == "$old_engine" ]] \
  || { echo 'FAIL: missing runner user did not hold the engine flip' >&2; exit 1; }
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\nZF_CI_RUNNER_USER=unit-runner\nZF_CI_SUITES_LANE=unit-suites\n' > "$agent/engine.env"
if ! env -u ZF_CI_RUNNER_PREFIX -u ZF_CI_SUITES_LANE \
  AGENT_HOME="$agent" \
  ZF_BUILD_ENGINE="$engine_sha" \
  ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$engine_repo" \
  ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$snapshot" "$agent" > "$tmp/converge.out" 2>&1; then
  cat "$tmp/converge.out" >&2
  echo 'FAIL: converge did not read target values from the unit environment file' >&2
  exit 1
fi
[[ "$(readlink -e "$agent/engine-live")" != "$old_engine" ]] || { echo 'FAIL: unit values did not allow the engine flip' >&2; exit 1; }
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\n' > "$agent/engine.env"
printf '# Layout\nZF_CI_RUNNER_PREFIX="deploy-ci"\nZF_CI_RUNNER_USER="deploy-runner"\nZF_CI_SUITES_LANE="deploy-suites"\n# Identity and host literals\n' > "$snapshot/build/engine.env.flip"
printf 'revision two\n' > "$engine_repo/engine/revision"
git -C "$engine_repo" add engine/revision
git -C "$engine_repo" commit -qm 'fixture revision two'
engine_sha=$(git -C "$engine_repo" rev-parse HEAD)
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$engine_sha" > "$snapshot/build.json"
if ! env -u ZF_CI_RUNNER_PREFIX -u ZF_CI_SUITES_LANE \
  AGENT_HOME="$agent" \
  ZF_BUILD_ENGINE="$engine_sha" \
  ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$engine_repo" \
  ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$snapshot" "$agent" > "$tmp/deploy-env-converge.out" 2>&1; then
  cat "$tmp/deploy-env-converge.out" >&2
  echo 'FAIL: converge did not read a required target value from the candidate deploy environment' >&2
  exit 1
fi
candidate_version=$(dirname -- "$(readlink -e "$agent/engine-live")")
grep -Fqx "zenoforge_sha=$engine_sha" "$candidate_version/BUILD-INFO" || { echo 'FAIL: candidate deploy environment did not allow the engine flip' >&2; exit 1; }

sync_repo="$engine_repo"
sync_home="$tmp/downstream-home"
sync_log="$tmp/downstream-claude.calls"
sync_matt_one=1111111111111111111111111111111111111111
sync_pstack_one=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
sync_matt_two=2222222222222222222222222222222222222222
sync_pstack_two=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
mkdir -p "$sync_repo/tools" "$sync_repo/.agents/skills/shared" \
  "$sync_repo/engine/vendor/pstack/skills/pstack-shared" "$sync_repo/engine/vendor/ub-mode" \
  "$tmp/bin" "$sync_home"
cp "$here/../tools/sync-downstream-skills.sh" "$sync_repo/tools/"
printf '{"commit":"%s","files":["shared/SKILL.md"]}\n' "$sync_matt_one" > "$sync_repo/.agents/matt-skills.manifest.json"
printf '%s\n' "$sync_matt_one" > "$sync_repo/.agents/skills/shared/SKILL.md"
printf 'sha: %s\n' "$sync_pstack_one" > "$sync_repo/engine/vendor/pstack/UPSTREAM"
printf '{"name":"pstack","version":"0.1.0"}\n' > "$sync_repo/engine/vendor/pstack/plugin.json"
printf '%s\n' "$sync_pstack_one" > "$sync_repo/engine/vendor/pstack/skills/pstack-shared/SKILL.md"
printf '%s\n' '---' 'name: ub-mode' '---' > "$sync_repo/engine/vendor/ub-mode/SKILL.md"
git -C "$sync_repo" add engine .agents tools
git -C "$sync_repo" commit -qm 'fixture downstream skill release one'
sync_engine_one=$(git -C "$sync_repo" rev-parse HEAD)
cat > "$tmp/bin/claude" <<'CLAUDE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$ZF_CLAUDE_LOG"
[[ "${CLAUDE_FAIL:-0}" != 1 ]] || exit 1
if [[ "$*" == 'plugin list --json' ]]; then
  printf '[{"id":"matt-skills@zenoforge-shared"},{"id":"pstack@zenoforge-shared"}]\n'
fi
CLAUDE
chmod +x "$tmp/bin/claude"
export ZF_CLAUDE_LOG="$sync_log"
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\nZF_CI_RUNNER_USER=unit-runner\nZF_CI_SUITES_LANE=unit-suites\n' > "$agent/engine.env"
if ! env PATH="$tmp/bin:$PATH" HOME="$sync_home" AGENT_HOME="$agent" \
  CLAUDE_CONFIG_DIR="$sync_home/.claude" CODEX_HOME="$sync_home/.codex" XDG_DATA_HOME="$sync_home/.local/share" \
  ZF_BUILD_ENGINE="$sync_engine_one" ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$sync_repo" ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$snapshot" "$agent" > "$tmp/downstream-one.out" 2>&1; then
  cat "$tmp/downstream-one.out" >&2
  echo 'FAIL: live pin did not complete with downstream skills synced' >&2
  exit 1
fi
sync_release_one=$(readlink -e "$agent/engine-live")
[[ "$(cat "$sync_home/.codex/skills/shared/SKILL.md")" == "$sync_matt_one" ]] \
  || { echo 'FAIL: synced skill does not come from the selected pin' >&2; exit 1; }
[[ "$(jq -r '.version' "$sync_home/.local/share/zenoforge/claude-marketplace/plugins/matt-skills/.claude-plugin/plugin.json")" == "$sync_matt_one" ]] \
  || { echo 'FAIL: synced Matt plugin version does not match the selected pin' >&2; exit 1; }
[[ "$(jq -r '.version' "$sync_home/.local/share/zenoforge/claude-marketplace/plugins/pstack/.claude-plugin/plugin.json")" == "$sync_pstack_one" ]] \
  || { echo 'FAIL: synced pstack plugin version does not match the selected pin' >&2; exit 1; }
[[ "$(grep -c '^plugin marketplace add ' "$sync_log")" == 1 ]] || { echo 'FAIL: downstream sync did not run exactly once after the flip' >&2; exit 1; }

printf '{"commit":"%s","files":["shared/SKILL.md"]}\n' "$sync_matt_two" > "$sync_repo/.agents/matt-skills.manifest.json"
printf '%s\n' "$sync_matt_two" > "$sync_repo/.agents/skills/shared/SKILL.md"
printf 'sha: %s\n' "$sync_pstack_two" > "$sync_repo/engine/vendor/pstack/UPSTREAM"
printf '%s\n' "$sync_pstack_two" > "$sync_repo/engine/vendor/pstack/skills/pstack-shared/SKILL.md"
git -C "$sync_repo" add engine .agents
git -C "$sync_repo" commit -qm 'fixture downstream skill release two'
sync_engine_two=$(git -C "$sync_repo" rev-parse HEAD)
if ! env PATH="$tmp/bin:$PATH" HOME="$sync_home" AGENT_HOME="$agent" \
  CLAUDE_CONFIG_DIR="$sync_home/.claude" CODEX_HOME="$sync_home/.codex" XDG_DATA_HOME="$sync_home/.local/share" \
  CLAUDE_FAIL=1 ZF_BUILD_ENGINE="$sync_engine_two" ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$sync_repo" ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$snapshot" "$agent" > "$tmp/downstream-failure.out" 2>&1; then
  cat "$tmp/downstream-failure.out" >&2
  echo 'FAIL: downstream sync failure failed the live pin flip' >&2
  exit 1
fi
[[ "$(readlink -e "$agent/engine-live")" != "$sync_release_one" ]] \
  || { echo 'FAIL: downstream sync failure reverted the live pin' >&2; exit 1; }
[[ "$(cat "$sync_home/.codex/skills/shared/SKILL.md")" == "$sync_matt_two" ]] \
  || { echo 'FAIL: synced skill did not follow the second selected pin' >&2; exit 1; }
[[ "$(jq -r '.version' "$sync_home/.local/share/zenoforge/claude-marketplace/plugins/matt-skills/.claude-plugin/plugin.json")" == "$sync_matt_two" ]] \
  || { echo 'FAIL: second Matt plugin version does not match the selected pin' >&2; exit 1; }
[[ "$(jq -r '.version' "$sync_home/.local/share/zenoforge/claude-marketplace/plugins/pstack/.claude-plugin/plugin.json")" == "$sync_pstack_two" ]] \
  || { echo 'FAIL: second pstack plugin version does not match the selected pin' >&2; exit 1; }
[[ "$(grep -c 'warning:' "$tmp/downstream-failure.out")" == 1 ]] \
  || { echo 'FAIL: downstream sync failure did not print exactly one warning' >&2; exit 1; }
grep -Fqx 'engine-sync: warning: downstream skill sync failed after pin flip' "$tmp/downstream-failure.out" \
  || { echo 'FAIL: downstream sync failure warning was not clear' >&2; exit 1; }
[[ "$(grep -c '^plugin marketplace add ' "$sync_log")" == 2 ]] || { echo 'FAIL: downstream sync did not run once per pin flip' >&2; exit 1; }
if ! env PATH="$tmp/bin:$PATH" HOME="$sync_home" AGENT_HOME="$agent" \
  CLAUDE_CONFIG_DIR="$sync_home/.claude" CODEX_HOME="$sync_home/.codex" XDG_DATA_HOME="$sync_home/.local/share" \
  CLAUDE_FAIL=1 ZF_BUILD_ENGINE="$sync_engine_two" ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$sync_repo" ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$snapshot" "$agent" > "$tmp/downstream-noop.out" 2>&1; then
  cat "$tmp/downstream-noop.out" >&2
  echo 'FAIL: converging the selected pin a second time failed' >&2
  exit 1
fi
[[ "$(grep -c '^plugin marketplace add ' "$sync_log")" == 2 ]] || { echo 'FAIL: an unchanged pin triggered another downstream sync' >&2; exit 1; }

release_repo="$tmp/release-repo"
release_root="$tmp/engine-releases"
release_artifact=''
mkdir -p "$release_repo/engine/publish-preflight" \
  "$release_repo/.agents/skills/implement" "$release_repo/.agents/skills/code-review" \
  "$release_repo/.agents/skills/tdd" "$release_repo/build/pack/scripts/agent" "$release_repo/.zenoforge"
cp "$here/pin-build.sh" "$release_repo/engine/pin-build.sh"
cp "$here/publish-preflight/run.sh" "$release_repo/engine/publish-preflight/run.sh"
cp "$here/publish-preflight/gates.tsv" "$release_repo/engine/publish-preflight/gates.tsv"
cp "$here/publish-preflight/pin-gates.tsv" "$release_repo/engine/publish-preflight/pin-gates.tsv"
printf 'true\n' > "$release_repo/engine/release-input.sh"
printf 'skill\n' > "$release_repo/.agents/skills/implement/SKILL.md"
printf 'skill\n' > "$release_repo/.agents/skills/code-review/SKILL.md"
printf 'skill\n' > "$release_repo/.agents/skills/tdd/SKILL.md"
printf 'MIT\n' > "$release_repo/.agents/skills/LICENSE-mattpocock-skills"
printf '{"hook":"product-build"}\n' > "$release_repo/.zenoforge/build.json"
printf 'product pack\n' > "$release_repo/build/pack/scripts/agent/product.sh"
git -C "$release_repo" init -q --initial-branch=main
git -C "$release_repo" config user.name 'release artifact fixture'
git -C "$release_repo" config user.email 'release-artifact@example.invalid'
git -C "$release_repo" add -A
git -C "$release_repo" commit -qm 'engine release fixture'
release_sha=$(git -C "$release_repo" rev-parse HEAD)
release_artifact="$release_root/$release_sha"
artifact_build_output=$(bash "$here/pin-build.sh" --artifact-build "$release_repo" "$release_sha" --out "$release_root" 2>&1) \
  || { printf 'FAIL: artifact build refused: %s\n' "$artifact_build_output" >&2; exit 1; }
grep -Fq "SHA=$release_sha" <<<"$artifact_build_output" \
  || { printf 'FAIL: artifact build did not report its full SHA: %s\n' "$artifact_build_output" >&2; exit 1; }
grep -Fqx "engine_sha=$release_sha" "$release_artifact/BUILD-INFO" \
  || { echo 'FAIL: release artifact omitted its full engine SHA' >&2; exit 1; }
grep -Fqx "zenoforge_sha=$release_sha" "$release_artifact/BUILD-INFO" \
  || { echo 'FAIL: release artifact omitted its Zenoforge SHA' >&2; exit 1; }
[[ -f "$release_artifact/engine/release-input.sh" && -f "$release_artifact/.agents/skills/implement/SKILL.md" \
  && -f "$release_artifact/.agents/skills/LICENSE-mattpocock-skills" ]] \
  || { echo 'FAIL: release artifact omitted engine code or bundled skills' >&2; exit 1; }
cmp -s "$release_repo/.agents/skills/LICENSE-mattpocock-skills" "$release_artifact/.agents/skills/LICENSE-mattpocock-skills" \
  || { echo 'FAIL: release artifact omitted or changed the bundled skill license file' >&2; exit 1; }
[[ ! -e "$release_artifact/build" && ! -e "$release_artifact/.zenoforge" ]] \
  || { echo 'FAIL: release artifact contains product build input' >&2; exit 1; }
[[ ! -w "$release_artifact/engine/release-input.sh" ]] \
  || { echo 'FAIL: release artifact is writable after build' >&2; exit 1; }
check_output=$(env -i PATH="$PATH" bash "$here/pin-build.sh" --artifact-check "$release_artifact" 2>&1) \
  || { printf 'FAIL: targetless artifact check refused: %s\n' "$check_output" >&2; exit 1; }
grep -Fq "SHA=$release_sha" <<<"$check_output" \
  || { printf 'FAIL: artifact check omitted its full SHA: %s\n' "$check_output" >&2; exit 1; }
preflight_output=$(env -i PATH="$PATH" bash "$here/pin-build.sh" --artifact-preflight "$release_artifact" 2>&1) \
  || { printf 'FAIL: targetless artifact preflight refused: %s\n' "$preflight_output" >&2; exit 1; }
grep -Fq "OK SHA=$release_sha" <<<"$preflight_output" \
  || { printf 'FAIL: artifact preflight omitted its full SHA: %s\n' "$preflight_output" >&2; exit 1; }
chmod u+w "$release_artifact/engine/release-input.sh"
printf 'changed\n' >> "$release_artifact/engine/release-input.sh"
chmod a-w "$release_artifact/engine/release-input.sh"
if check_output=$(env -i PATH="$PATH" bash "$here/pin-build.sh" --artifact-check "$release_artifact" 2>&1); then
  echo 'FAIL: artifact check accepted changed engine content' >&2
  exit 1
fi
grep -Fq "SHA=$release_sha" <<<"$check_output" && grep -Fq 'engine tree does not match BUILD-INFO' <<<"$check_output" \
  || { printf 'FAIL: tampered artifact refusal lacked its SHA or reason: %s\n' "$check_output" >&2; exit 1; }
metadata_repo="$tmp/metadata-repo"
mkdir -p "$metadata_repo"
cp -a "$release_artifact/engine/." "$metadata_repo/"
chmod u+w -- "$metadata_repo"
git -C "$metadata_repo" init -q --initial-branch=main
git -C "$metadata_repo" add -A -f
metadata_engine_tree=$(git -C "$metadata_repo" write-tree)
awk -F= -v tree="$metadata_engine_tree" '$1 == "engine_tree" { print "engine_tree=" tree; next } { print }' \
  "$release_artifact/BUILD-INFO" > "$tmp/BUILD-INFO"
chmod u+w "$release_artifact/BUILD-INFO"
cat "$tmp/BUILD-INFO" > "$release_artifact/BUILD-INFO"
chmod a-w "$release_artifact/BUILD-INFO"
if check_output=$(env -i PATH="$PATH" bash "$here/pin-build.sh" --artifact-check "$release_artifact" 2>&1); then
  echo 'FAIL: artifact check accepted matching modified content and tree metadata under the old SHA' >&2
  exit 1
fi
grep -Fq "SHA=$release_sha" <<<"$check_output" && grep -Fq 'source binding does not match the selected SHA' <<<"$check_output" \
  || { printf 'FAIL: source-binding refusal lacked its SHA or reason: %s\n' "$check_output" >&2; exit 1; }
mkdir -p "$release_repo/.agents/skills/missing-skill"
printf 'not a skill\n' > "$release_repo/.agents/skills/missing-skill/README.md"
git -C "$release_repo" add -A
git -C "$release_repo" commit -qm 'engine release fixture with a skill missing SKILL.md'
missing_skill_sha=$(git -C "$release_repo" rev-parse HEAD)
missing_skill_artifact="$release_root/$missing_skill_sha"
artifact_build_output=$(bash "$here/pin-build.sh" --artifact-build "$release_repo" "$missing_skill_sha" --out "$release_root" 2>&1) \
  || { printf 'FAIL: artifact with a skill missing SKILL.md failed during build: %s\n' "$artifact_build_output" >&2; exit 1; }
if check_output=$(env -i PATH="$PATH" bash "$here/pin-build.sh" --artifact-check "$missing_skill_artifact" 2>&1); then
  echo 'FAIL: artifact check accepted a skill directory without SKILL.md' >&2
  exit 1
fi
grep -Fq "SHA=$missing_skill_sha" <<<"$check_output" && grep -Fq "invalid bundled engine skill 'missing-skill'" <<<"$check_output" \
  || { printf 'FAIL: missing SKILL.md refusal lacked its SHA or reason: %s\n' "$check_output" >&2; exit 1; }
git -C "$release_repo" rm -rq .agents/skills/missing-skill
ln -s implement "$release_repo/.agents/skills/linked-skill"
git -C "$release_repo" add -A
git -C "$release_repo" commit -qm 'engine release fixture with a linked skill entry'
linked_skill_sha=$(git -C "$release_repo" rev-parse HEAD)
linked_skill_artifact="$release_root/$linked_skill_sha"
artifact_build_output=$(bash "$here/pin-build.sh" --artifact-build "$release_repo" "$linked_skill_sha" --out "$release_root" 2>&1) \
  || { printf 'FAIL: artifact with a linked skill entry failed during build: %s\n' "$artifact_build_output" >&2; exit 1; }
if check_output=$(env -i PATH="$PATH" bash "$here/pin-build.sh" --artifact-check "$linked_skill_artifact" 2>&1); then
  echo 'FAIL: artifact check accepted a linked skill entry' >&2
  exit 1
fi
grep -Fq "SHA=$linked_skill_sha" <<<"$check_output" && grep -Fq "invalid bundled engine skill 'linked-skill'" <<<"$check_output" \
  || { printf 'FAIL: linked skill refusal lacked its SHA or reason: %s\n' "$check_output" >&2; exit 1; }
if artifact_build_output=$(bash "$here/pin-build.sh" --artifact-build "$release_repo" "${release_sha:0:12}" --out "$release_root" 2>&1); then
  echo 'FAIL: artifact build accepted a short SHA' >&2
  exit 1
fi
grep -Fq "SHA=${release_sha:0:12}" <<<"$artifact_build_output" && grep -Fq 'full engine SHA' <<<"$artifact_build_output" \
  || { printf 'FAIL: short SHA refusal lacked its value or reason: %s\n' "$artifact_build_output" >&2; exit 1; }
git -C "$release_repo" rm engine/publish-preflight/pin-gates.tsv
git -C "$release_repo" commit -qm 'engine release fixture without pin policy'
missing_policy_sha=$(git -C "$release_repo" rev-parse HEAD)
if artifact_build_output=$(bash "$here/pin-build.sh" --artifact-build "$release_repo" "$missing_policy_sha" --out "$release_root" 2>&1); then
  echo 'FAIL: artifact build accepted a missing engine-owned pin policy' >&2
  exit 1
fi
grep -Fq "SHA=$missing_policy_sha" <<<"$artifact_build_output" \
  && grep -Fq 'engine build or pin policy input is missing' <<<"$artifact_build_output" \
  || { printf 'FAIL: missing policy refusal lacked its SHA or reason: %s\n' "$artifact_build_output" >&2; exit 1; }
echo 'pin-build.test.sh: targetless full-SHA engine artifact build, check and preflight; license notice copied; invalid skill entries, product inputs, bad SHA, missing policy and tampering refused PASS'
