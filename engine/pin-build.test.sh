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
mkdir -p "$engine_repo/engine/lib.d" "$engine_repo/.agents/skills/code-review" \
  "$engine_repo/.agents/skills/web-advisor-provider" "$snapshot/build/pack/scripts/agent" \
  "$snapshot/skills/code-review" "$snapshot/skills/web-advisor-provider" "$old_engine" \
  "$agent"
printf '{}\n' > "$snapshot/config.json"
printf '# Layout\nZF_CI_RUNNER_PREFIX="deploy-ci"\n# Identity and host literals\n' > "$snapshot/build/engine.env.flip"
: > "$snapshot/build/runtime-deploy-identities.tsv"
printf 'skill\n' > "$snapshot/skills/code-review/SKILL.md"
printf 'skill\n' > "$snapshot/skills/web-advisor-provider/SKILL.md"
printf 'export {}\n' > "$snapshot/skills/web-advisor-provider/ask.cjs"
cp "$here/engine-sync.sh" "$here/pin-build.sh" "$here/engine-pin.sh" \
  "$here/ci-target-config.mjs" "$here/pack-dir.mjs" "$engine_repo/engine/"
cp "$here/lib.d/scheduler-log.sh" "$engine_repo/engine/lib.d/"
cp -a "$here/publish-preflight" "$engine_repo/engine/"
printf 'name: code-review\n' > "$engine_repo/.agents/skills/code-review/SKILL.md"
printf 'name: web-advisor-provider\n' > "$engine_repo/.agents/skills/web-advisor-provider/SKILL.md"
printf 'module.exports = {}\n' > "$engine_repo/.agents/skills/web-advisor-provider/ask.cjs"
chmod +x "$engine_repo/engine/engine-sync.sh" "$engine_repo/engine/pin-build.sh"
git -C "$engine_repo" init -q --initial-branch=main
git -C "$engine_repo" config user.name 'pin build fixture'
git -C "$engine_repo" config user.email 'pin-build@example.invalid'
git -C "$engine_repo" add engine .agents/skills
git -C "$engine_repo" commit -qm initial
engine_sha=$(git -C "$engine_repo" rev-parse HEAD)
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$engine_sha" > "$snapshot/build.json"
printf 'zenoforge_sha=%s\n' "$engine_sha" > "$agent/engine-versions/live/BUILD-INFO"
ln -s engine-versions/live/engine "$agent/engine-live"
mkdir -p "$tmp/eval-runtime"
printf '{"engine":{"eval_on_pin":{"enabled":false}}}\n' > "$tmp/eval-runtime/config.json"
export MAC_AUTOPILOT_RUNTIME_DIR="$tmp/eval-runtime"
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\n' > "$agent/engine.env"
if output=$(env -u ZF_CI_RUNNER_PREFIX -u ZF_CI_SUITES_LANE \
  AGENT_HOME="$agent" \
  ZF_BUILD_ENGINE="$engine_sha" \
  ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$engine_repo" \
  ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$agent" 2>&1); then
  echo 'FAIL: converge flipped to an engine missing CI_SUITES_LANE' >&2
  exit 1
fi
grep -Fq 'CI_SUITES_LANE' <<<"$output" || { echo 'FAIL: missing target value was not logged' >&2; exit 1; }
[[ "$(readlink -e "$agent/engine-live")" == "$old_engine" ]] || { echo 'FAIL: missing target value did not hold the engine flip' >&2; exit 1; }
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\nZF_CI_SUITES_LANE=unit-suites\n' > "$agent/engine.env"
if ! env -u ZF_CI_RUNNER_PREFIX -u ZF_CI_SUITES_LANE \
  AGENT_HOME="$agent" \
  ZF_BUILD_ENGINE="$engine_sha" \
  ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$engine_repo" \
  ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$agent" > "$tmp/converge.out" 2>&1; then
  cat "$tmp/converge.out" >&2
  echo 'FAIL: converge did not read target values from the unit environment file' >&2
  exit 1
fi
[[ "$(readlink -e "$agent/engine-live")" != "$old_engine" ]] || { echo 'FAIL: unit values did not allow the engine flip' >&2; exit 1; }
preflight_version="$agent/engine-versions/$engine_sha"
intended_changes="$tmp/intended-changes.tsv"
: > "$intended_changes"
if output=$(env -u ZF_REPO_DIR -u ZF_CONFIG_ROOT -u ZF_PIN_SNAPSHOT \
  ZF_BUILD_ENGINE="$engine_sha" ZF_PIN_PATH=1 AGENT_HOME="$agent" \
  ZF_STATE_HOME="$tmp/state" ZF_LOCAL_CLONE="$engine_repo" \
  bash "$preflight_version/engine/engine-sync.sh" --preflight "$preflight_version" "$intended_changes" 2>&1); then
  :
else
  printf '%s\n' "$output" >&2
  echo 'FAIL: pin preflight rejected the optional intended-change list passed by pin-vecta' >&2
  exit 1
fi
grep -Fq 'publish-preflight: OK' <<<"$output" || { echo 'FAIL: pin preflight did not pass its engine-owned gates' >&2; exit 1; }
legacy_version="$tmp/legacy-version"
cp -a "$preflight_version" "$legacy_version"
chmod u+w "$legacy_version" "$legacy_version/BUILD-INFO"
mkdir "$legacy_version/pack"
: > "$legacy_version/PACK-FILES"
printf 'product_sha=%s\npack_sha=snapshot:%s\n' "$engine_sha" "$engine_sha" >> "$legacy_version/BUILD-INFO"
if output=$(env -u ZF_REPO_DIR -u ZF_CONFIG_ROOT -u ZF_PIN_SNAPSHOT \
  ZF_BUILD_ENGINE="$engine_sha" ZF_PIN_PATH=1 AGENT_HOME="$agent" \
  ZF_STATE_HOME="$tmp/state" ZF_LOCAL_CLONE="$engine_repo" \
  bash "$legacy_version/engine/engine-sync.sh" --preflight "$legacy_version" "$intended_changes" 2>&1); then
  :
else
  printf '%s\n' "$output" >&2
  echo 'FAIL: pin preflight refused the legacy artifact passed by the landing gate' >&2
  exit 1
fi
grep -Fq 'publish-preflight: OK' <<<"$output" || { echo 'FAIL: legacy pin preflight did not pass its engine-owned gates' >&2; exit 1; }
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\n' > "$agent/engine.env"
printf '# Layout\nZF_CI_RUNNER_PREFIX="target-ci"\n# Identity and host literals\n' > "$snapshot/build/engine.env.flip"
printf 'ZF_CI_RUNNER_PREFIX=deploy-ci\nZF_CI_SUITES_LANE=deploy-suites\n' > "$engine_repo/engine/deploy.env"
printf 'revision two\n' > "$engine_repo/engine/revision"
git -C "$engine_repo" add engine/revision engine/deploy.env
git -C "$engine_repo" commit -qm 'fixture revision two'
engine_sha=$(git -C "$engine_repo" rev-parse HEAD)
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$engine_sha" > "$snapshot/build.json"
if ! env -u ZF_CI_RUNNER_PREFIX -u ZF_CI_SUITES_LANE \
  AGENT_HOME="$agent" \
  ZF_BUILD_ENGINE="$engine_sha" \
  ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$engine_repo" \
  ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$agent" > "$tmp/deploy-env-converge.out" 2>&1; then
  cat "$tmp/deploy-env-converge.out" >&2
  echo 'FAIL: converge did not read a required target value from the candidate deploy environment' >&2
  exit 1
fi
candidate_version=$(dirname -- "$(readlink -e "$agent/engine-live")")
grep -Fqx "zenoforge_sha=$engine_sha" "$candidate_version/BUILD-INFO" || { echo 'FAIL: candidate deploy environment did not allow the engine flip' >&2; exit 1; }
echo 'pin-build.test.sh: missing unit value holds converge; unit and candidate deploy values allow the flip PASS'
