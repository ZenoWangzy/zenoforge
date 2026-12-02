#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp="$test_env_root/pin-build"
engine_repo="$tmp/engine-repo"
snapshot="$tmp/snapshot"
agent="$tmp/agent"
old_engine="$agent/engine-versions/live/engine"
mkdir -p "$engine_repo/engine" "$snapshot/build/pack/scripts/agent" \
  "$snapshot/skills/code-review" "$snapshot/skills/web-advisor-provider" "$old_engine"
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
if output=$(env -u ZF_CI_SUITES_LANE \
  AGENT_HOME="$agent" \
  ZF_BUILD_ENGINE="$engine_sha" \
  ZF_CONFIG_ROOT="$snapshot" \
  ZF_LOCAL_CLONE="$engine_repo" \
  ZF_CI_RUNNER_PREFIX=fixture-ci \
  ZF_REVIEW_SKILL=code-review \
  bash "$here/pin-build.sh" --converge "$snapshot" "$agent" 2>&1); then
  echo 'FAIL: converge flipped to an engine missing CI_SUITES_LANE' >&2
  exit 1
fi
grep -Fq 'CI_SUITES_LANE' <<<"$output" || { echo 'FAIL: missing target value was not logged' >&2; exit 1; }
[[ "$(readlink -e "$agent/engine-live")" == "$old_engine" ]] || { echo 'FAIL: missing target value did not hold the engine flip' >&2; exit 1; }
echo 'pin-build.test.sh: missing target value refuses converge and holds the flip PASS'
