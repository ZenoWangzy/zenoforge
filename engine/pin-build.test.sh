#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp="$test_env_root/pin-build"
engine_repo="$tmp/engine-repo"
snapshot="$tmp/snapshot"
agent="$tmp/agent"
old_engine="$agent/engine-versions/live/engine"
unit_environment_file="$HOME/.zenoforge/engine.env"
mkdir -p "$engine_repo/engine" "$snapshot/build/pack/scripts/agent" \
  "$snapshot/skills/code-review" "$snapshot/skills/web-advisor-provider" "$old_engine" \
  "$(dirname -- "$unit_environment_file")"
printf '{}\n' > "$snapshot/config.json"
printf 'skill\n' > "$snapshot/skills/code-review/SKILL.md"
printf 'skill\n' > "$snapshot/skills/web-advisor-provider/SKILL.md"
printf 'export {}\n' > "$snapshot/skills/web-advisor-provider/ask.cjs"
cp "$here/engine-sync.sh" "$here/pin-build.sh" "$here/ci-target-config.mjs" "$here/pack-dir.mjs" "$engine_repo/engine/"
chmod +x "$engine_repo/engine/engine-sync.sh" "$engine_repo/engine/pin-build.sh"
git -C "$engine_repo" init -q --initial-branch=main
git -C "$engine_repo" config user.name 'pin build fixture'
git -C "$engine_repo" config user.email 'pin-build@example.invalid'
git -C "$engine_repo" add engine
git -C "$engine_repo" commit -qm initial
engine_sha=$(git -C "$engine_repo" rev-parse HEAD)
ln -s engine-versions/live/engine "$agent/engine-live"
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\n' > "$unit_environment_file"
if output=$(env \
  AGENT_HOME="$agent" \
  ZF_BUILD_ENGINE="$engine_sha" \
  ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$engine_repo" \
  ZF_CI_RUNNER_PREFIX=caller-ci \
  ZF_CI_SUITES_LANE=caller-suites \
  ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$snapshot" "$agent" 2>&1); then
  echo 'FAIL: converge flipped to an engine missing CI_SUITES_LANE' >&2
  exit 1
fi
grep -Fq 'CI_SUITES_LANE' <<<"$output" || { echo 'FAIL: missing target value was not logged' >&2; exit 1; }
[[ "$(readlink -e "$agent/engine-live")" == "$old_engine" ]] || { echo 'FAIL: missing target value did not hold the engine flip' >&2; exit 1; }
printf 'ZF_CI_RUNNER_PREFIX=unit-ci\nZF_CI_SUITES_LANE=unit-suites\n' > "$unit_environment_file"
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
echo 'pin-build.test.sh: missing unit value holds converge and unit values allow the flip PASS'
