#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/merge-result-check.sh"
export REPO=fixture/product ZF_ENGINE_REPO=fixture/engine ZF_PACK_REL=tools/pack
export PROBE="$test_env_root/probe"
repo="$test_env_root/product"
git init -q -b main "$repo"
git -C "$repo" remote add origin "$repo"
cd "$repo"
git config user.email fixture@example.invalid
git config user.name fixture
mkdir -p .zenoforge/state tools/pack
echo base >input
echo '{}' >.zenoforge/state/focused-test-map.json
echo 'test "$(cat input)" = update && echo mapped >"$PROBE"' >tools/pack/check.test.sh
git add . && git commit -qm base
git switch -qc topic
echo update >input
echo '{"pack_root":"tools/pack","related_tests":{"input":["tools/pack/check.test.sh"]}}' >.zenoforge/state/focused-test-map.json
git commit -qam update
check() {
  git update-ref refs/pull/42/head HEAD
  merge_result_focused_tests "$repo" 42 "$(git rev-parse HEAD)"
  [[ "$MERGE_RESULT_FOCUSED_MAIN" == "$(git rev-parse refs/heads/main)" ]]
}
check
grep -qx mapped "$PROBE"
rm "$PROBE"
mkdir -p engine
echo 'import { writeFileSync } from "node:fs"; writeFileSync(process.env.PROBE, "selector");' >engine/focused-test-paths.mjs
git add engine && git commit -qm selector
check
grep -qx mapped "$PROBE"
REPO=fixture/engine
check
grep -qx selector "$PROBE"
echo 'ok - target mapping runs through the installed selector, engine changes test their own selector'
