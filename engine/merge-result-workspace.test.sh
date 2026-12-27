#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/merge-result-check.sh"
[[ -d "${test_env_root:?}" && -d "${test_env_bin:?}" ]]
prior_flags="${npm_config_ignore_scripts:-}:${npm_config_offline:-}"
export REPO=fixture/product ZF_ENGINE_REPO=fixture/engine PROBE="$test_env_root/events"
repo="$test_env_root/product"
git init -q -b main "$repo"
git -C "$repo" remote add origin "$repo"
cd "$repo"
git config user.email fixture@example.invalid
git config user.name fixture
mkdir -p .zenoforge/state packages/checks/test packages/source
echo '{"related_tests":{"packages/source/input.ts":["packages/checks/test/behavior.test.mjs","packages/checks/test/native.test.mjs"]}}' >.zenoforge/state/focused-test-map.json
echo 'import { test } from "vitest";' >packages/checks/test/behavior.test.mjs
echo 'import {appendFileSync} from "node:fs"; appendFileSync(process.env.PROBE, "node\n");' >packages/checks/test/native.test.mjs
echo 'if (process.env.npm_config_ignore_scripts !== "true" || process.env.npm_config_offline !== "true") process.exit(2);' >>packages/checks/test/native.test.mjs
echo '{"name":"checks"}' >packages/checks/package.json
echo '{"name":"source"}' >packages/source/package.json
echo 'packages: ["packages/*"]' >pnpm-workspace.yaml
echo 'lockfileVersion: "9.0"' >pnpm-lock.yaml
echo base >packages/source/input.ts
git add . && git commit -qm base
git switch -qc topic
echo reviewed >packages/source/input.ts
git commit -qam update
git update-ref refs/pull/42/head HEAD
mkdir "$test_env_root/original"
ln -s "$test_env_root/original" node_modules
cat >"$test_env_bin/pnpm" <<'PNPM'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == --filter-prod ]]; then
  [[ " $* " == *" --filter-prod {./packages/source}^... "* ]]
  [[ " $* " == *" --filter-prod {./packages/checks}^... "* ]]
  [[ " $* " == *" run build "* ]]
  echo build >>"$PROBE"
  [[ -z "${FAIL_BUILD:-}" ]]
  exit
fi
[[ "$1" == install && ! -e node_modules && ! -L node_modules ]]
for arg in --offline --frozen-lockfile --ignore-scripts --ignore-pnpmfile; do
  [[ " $* " == *" $arg "* ]]
done
echo install >>"$PROBE"
[[ -z "${FAIL_INSTALL:-}" ]] || exit 1
mkdir -p packages/checks/node_modules/.bin
cat >packages/checks/node_modules/.bin/vitest <<'VITEST'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == run && "${!#}" == "${EXPECTED_SUITE:-test/behavior.test.mjs}" && -f "${!#}" ]]
[[ "$(cat ../source/input.ts)" == reviewed ]]
echo vitest >>"$PROBE"
git worktree add -q --detach .wt/child HEAD
git worktree list --porcelain | grep '^worktree ' >"$PROBE.nested"
[[ -z "${FAIL_SUITE:-}" ]]
VITEST
chmod +x packages/checks/node_modules/.bin/vitest
PNPM
chmod +x "$test_env_bin/pnpm"
head="$(git rev-parse HEAD)"
git worktree add -q --detach "$test_env_root/unrelated" HEAD
merge_result_focused_tests "$repo" 42 "$head"
[[ "$(cat "$PROBE")" == $'install\nbuild\nvitest\nnode' ]]
grep -q '/.wt/child$' "$PROBE.nested"
if git worktree list --porcelain | grep -q '/.wt/child$'; then echo "stale child worktree after success" >&2; exit 1; fi
if FAIL_INSTALL=1 merge_result_focused_tests "$repo" 42 "$head"; then exit 1; fi
[[ "$MERGE_RESULT_FOCUSED_FAILURE" == *install* ]]
if FAIL_BUILD=1 merge_result_focused_tests "$repo" 42 "$head"; then exit 1; fi
[[ "$MERGE_RESULT_FOCUSED_FAILURE" == *build* ]]
if FAIL_SUITE=1 merge_result_focused_tests "$repo" 42 "$head"; then exit 1; fi
[[ "$MERGE_RESULT_FOCUSED_FAILURE" == *behavior.test.mjs* ]]
grep -q '/.wt/child$' "$PROBE.nested"
git mv packages/checks/test/behavior.test.mjs packages/checks/test/behavior.test.ts
echo '{"related_tests":{"packages/source/input.ts":["packages/checks/test/behavior.test.ts"]}}' >.zenoforge/state/focused-test-map.json
git commit -qam typescript
git update-ref refs/pull/42/head HEAD
head="$(git rev-parse HEAD)"
: >"$PROBE"
export EXPECTED_SUITE=test/behavior.test.ts
merge_result_focused_tests "$repo" 42 "$head"
[[ "$(cat "$PROBE")" == $'install\nbuild\nvitest' ]]
if FAIL_SUITE=1 merge_result_focused_tests "$repo" 42 "$head"; then exit 1; fi
[[ "$MERGE_RESULT_FOCUSED_FAILURE" == *"behavior.test.ts failed (status=1)"* ]]
echo 'export const unsupported = true;' >packages/checks/test/behavior.test.ts
git commit -qam unsupported
git update-ref refs/pull/42/head HEAD
if merge_result_focused_tests "$repo" 42 "$(git rev-parse HEAD)"; then exit 1; fi
[[ "$MERGE_RESULT_FOCUSED_FAILURE" == "unsupported focused suite on merge result: packages/checks/test/behavior.test.ts" ]]
[[ -f "$test_env_root/unrelated/packages/source/input.ts" ]]
if git worktree list --porcelain | grep -q '/.wt/child$'; then echo "stale child worktree" >&2; exit 1; fi
[[ -L node_modules && -z "$(ls -A "$test_env_root/original")" ]]
[[ "${npm_config_ignore_scripts:-}:${npm_config_offline:-}" == "$prior_flags" ]]
echo 'ok - mapped workspace suites use the merged checkout and fail closed on either failure'
