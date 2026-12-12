#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
export NPM_CONFIG_USERCONFIG="$(eval echo "~$(id -un)")/.npmrc"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/.." && pwd -P)"
fixture="$test_env_root/land-merge-result"
runtime="$fixture/runtime"
repo="$fixture/repo"
remote="$fixture/origin.git"
mkdir -p "$runtime"
cp -a "$repo_root/engine" "$runtime/engine"

fail() { printf 'land-merge-result-check.test.sh: %s\n' "$*" >&2; exit 1; }

real_node="$(command -v node)"
mkdir -p "$fixture/bin"
cat > "$fixture/bin/node" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${FIXTURE_RACE_MAIN_SHA:-}" && "${1:-}" == "$FIXTURE_REPO/scripts/branch-delivery-preflight.mjs" ]]; then
  git --git-dir="$FIXTURE_REMOTE" update-ref refs/heads/main "$FIXTURE_RACE_MAIN_SHA"
fi
if [[ -n "${FIXTURE_PREFLIGHT_OUTPUT:-}" && "${1:-}" == "$FIXTURE_REPO/scripts/branch-delivery-preflight.mjs" ]]; then
  printf '%s\n' "$FIXTURE_PREFLIGHT_OUTPUT"
  exit 0
fi
exec "$FIXTURE_REAL_NODE" "$@"
SH
chmod +x "$fixture/bin/node"

export GIT_AUTHOR_NAME='merge-result fixture' GIT_AUTHOR_EMAIL='merge-result@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
command git init -q -b main "$repo"
command git -C "$repo" config user.name "$GIT_AUTHOR_NAME"
command git -C "$repo" config user.email "$GIT_AUTHOR_EMAIL"
mkdir -p "$repo/scripts" "$repo/engine/prompts" "$repo/tools"
cp "$repo_root/tools/source-comments.mjs" "$repo/tools/"
cp "$repo_root/engine/source-comments.mjs" "$repo/engine/"
printf 'budget-fixture.md\t4\n' > "$repo/engine/prompts/byte-budgets.tsv"
printf 'okay' > "$repo/engine/prompts/budget-fixture.md"
cat > "$repo/scripts/branch-delivery-preflight.mjs" <<'JS'
export function before() { return 1; }
// spacer one
// spacer two
// spacer three
// spacer four
// spacer five
export function after() { return 2; }
console.log(`Preflight stage started: ticket=${process.env.ZF_LAND_QUEUE_TICKET} stage=fixture`);
const flow = process.env.FIXTURE_PREFLIGHT_FLOW ?? 'development-system-direct-main';
const lane = process.env.FIXTURE_PREFLIGHT_LANE ?? (flow.endsWith('-direct-main') ? 'direct-main' : 'pr');
console.log(`Push preflight passed: fixture (${flow}). lane=${lane}`);
JS
command git -C "$repo" add scripts/branch-delivery-preflight.mjs engine/prompts engine/source-comments.mjs tools/source-comments.mjs
command git -C "$repo" commit -qm 'fixture base'
mkdir -p "$repo/docs" "$repo/packages/example/tests" "$repo/.zenoforge/mac-autopilot" "$repo/.agents" \
  "$repo/lessons/full" "$repo/lessons/pending"
printf 'Original recommendations\n' > "$repo/docs/operating-recommendations.md"
printf '{"value":"original"}\n' > "$repo/docs/config.template.json"
printf "readFileSync('docs/operating-recommendations.md');\n" > "$repo/packages/example/recommendations.test.mjs"
printf '// docs/operating-recommendations.md\n' > "$repo/packages/example/comment-only.test.mjs"
printf "readFileSync('operating-recommendations.md');\n" > "$repo/packages/example/tests/contracts.mjs"
printf "readFileSync('scripts/agent/mac-autopilot/config.template.json');\n" > "$repo/packages/example/tests/other-config.mjs"
printf '{"engine":"base"}\n' > "$repo/.zenoforge/build.json"
cp "$runtime/engine/model-policy.default.json" "$repo/.zenoforge/model-policy.default.json"
printf "readFileSync('.zenoforge/model-policy.default.json');\n" > "$repo/packages/example/model-policy.test.mjs"
printf 'printf base\n' > "$repo/.zenoforge/guard.sh"
printf "readFileSync('.zenoforge/guard.sh');\n" > "$repo/packages/example/guard.test.mjs"
printf "readFileSync('.zenoforge/other/config.json'); readFileSync('.zenoforge/mac-autopilot/nested/config.json'); readFileSync('.zenoforge/config.json.bak');\n" \
  > "$repo/packages/example/config-boundaries.test.mjs"
printf '{"max_workers":0,"implement_cap":0}\n' > "$repo/.zenoforge/mac-autopilot/config.template.json"
printf "readFileSync('.zenoforge/mac-autopilot/config.template.json');\n" > "$repo/packages/example/factory.test.mjs"
printf 'base pin fixture\n' > "$repo/.agents/pin-fixture.md"
printf "readFileSync('.zenoforge/build.json'); readFileSync('.zenoforge/build/intended-changes.tsv'); readFileSync('.agents/pin-fixture.md');\n" \
  > "$repo/packages/example/pin.test.mjs"
cat > "$repo/scripts/fixture-pin-hook.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == --build ]]; then
  mkdir -p "$5/version/engine"
  printf 'exit 0\n' > "$5/version/engine/engine-sync.sh"
fi
SH
printf '# Rules\n' > "$repo/lessons/RULES.md"
printf '# Catalog\n' > "$repo/lessons/CATALOG.md"
printf 'base full lesson\n' > "$repo/lessons/full/generated.md"
printf '{"id":"generated"}\n' > "$repo/lessons/pending/generated.json"
printf "readFileSync('lessons/RULES.md'); readFileSync('lessons/CATALOG.md'); readFileSync('lessons/full/generated.md'); readFileSync('lessons/pending/generated.json');\n" \
  > "$repo/packages/example/lessons.test.mjs"
command git -C "$repo" add docs packages .zenoforge .agents lessons scripts/fixture-pin-hook.sh
command git -C "$repo" commit -qm 'fixture: seed doc references in tests'
base="$(command git -C "$repo" rev-parse HEAD)"
{ printf 'function runMigrationNumberCheck() { return "main"; }\n'; cat "$repo/scripts/branch-delivery-preflight.mjs"; } > "$fixture/main.mjs"
cp "$fixture/main.mjs" "$repo/scripts/branch-delivery-preflight.mjs"
command git -C "$repo" add scripts/branch-delivery-preflight.mjs
command git -C "$repo" commit -qm 'fixture main addition'
main="$(command git -C "$repo" rev-parse HEAD)"
command git clone -q --bare "$repo" "$remote"
command git -C "$repo" remote add origin "$remote"
command git -C "$repo" update-ref refs/remotes/origin/main "$main"
command git -C "$repo" checkout -q -b agent/issue-771 "$base"
{ cat "$repo/scripts/branch-delivery-preflight.mjs"; printf '\nfunction runMigrationNumberCheck() { return "branch"; }\n'; } > "$fixture/pr.mjs"
cp "$fixture/pr.mjs" "$repo/scripts/branch-delivery-preflight.mjs"
command git -C "$repo" add scripts/branch-delivery-preflight.mjs
command git -C "$repo" commit -qm 'issue #771 fixture duplicate addition'
command git -C "$repo" show "$main:scripts/branch-delivery-preflight.mjs" > "$fixture/main-side.mjs"
command git -C "$repo" show HEAD:scripts/branch-delivery-preflight.mjs > "$fixture/pr-side.mjs"
node --check "$fixture/main-side.mjs" || fail 'main side of the fixture must parse'
node --check "$fixture/pr-side.mjs" || fail 'branch side of the fixture must parse'

run_lander() {
  local -a lander_args=(--preflight-only) ticket_env=(-u ZF_LAND_QUEUE_TICKET)
  if (($#)); then
    ticket_env+=("ZF_LAND_QUEUE_TICKET=$1")
  fi
  if [[ "${FIXTURE_RUN_FULL_LANDER:-0}" == 1 ]]; then
    lander_args=()
  fi
  (
    cd "$repo"
    env "${ticket_env[@]}" \
      PATH="$fixture/bin:$PATH" \
      NODE_PATH="$repo_root/node_modules${NODE_PATH:+:$NODE_PATH}" \
      FIXTURE_REPO="$repo" FIXTURE_REMOTE="$remote" FIXTURE_REAL_NODE="$real_node" \
      AGENT_HOME="$fixture/agent" ZF_AGENT_NAME=direct-main ZF_AGENT_ISSUES='' \
      ZF_ENGINE_DIR="$runtime/engine" ZF_EXECUTION_MODULE_DIR="$runtime/engine" \
      ZF_LAND_CODE_SNAPSHOT="$runtime" ZF_LAND_RESULT_DIR="$fixture/result" \
      ZF_REPO_DIR="$repo" ZF_PACK_REL=engine ZF_LAND_PREFLIGHT_TIMEOUT_SECONDS=30 \
      bash "$runtime/engine/land-direct-main.sh" "${lander_args[@]}"
  )
}

run_skip_ci_policy() {
  (
    cd "$repo"
    land_script_dir="$runtime/engine"
    export ZF_PACK_REL=engine
    export NODE_PATH="$repo_root/node_modules${NODE_PATH:+:$NODE_PATH}"
    source "$runtime/engine/land-direct-main-policy.sh"
    refuse_skip_ci_test_references "$main..HEAD"
  )
}

if run_lander > "$fixture/duplicate.log" 2>&1; then
  cat "$fixture/duplicate.log" >&2
  fail 'land-direct-main accepted a merge result with a duplicate declaration'
fi
grep -Fq 'scripts/branch-delivery-preflight.mjs: SyntaxError: Identifier' "$fixture/duplicate.log" \
  || { cat "$fixture/duplicate.log" >&2; fail 'lander did not report the merge-result SyntaxError'; }
grep -Fq 'refusing push because merge result Node syntax check failed' "$fixture/duplicate.log" \
  || fail 'lander refusal did not clearly identify the blocked push'
if grep -Fq 'Push preflight passed:' "$fixture/duplicate.log"; then
  fail 'lander ran its delivery preflight after detecting the invalid merge result'
fi

command git -C "$repo" checkout -q -B agent/issue-772 "$base"
printf '\nfunction runDifferentCheck() { return true; }\n' >> "$repo/scripts/branch-delivery-preflight.mjs"
command git -C "$repo" add scripts/branch-delivery-preflight.mjs
command git -C "$repo" commit -qm 'issue #772 fixture valid addition'
if ! run_lander > "$fixture/valid.log" 2>&1; then
  cat "$fixture/valid.log" >&2
  fail 'lander refused a merge result that parses'
fi
grep -Fq 'Push preflight passed:' "$fixture/valid.log" \
  || { cat "$fixture/valid.log" >&2; fail 'valid merge did not reach the existing delivery preflight'; }
grep -Fq 'preflight-only passed' "$fixture/valid.log" || fail 'valid merge did not complete the preflight-only landing path'
grep -Fq 'Preflight stage started: ticket=manual stage=fixture' "$fixture/valid.log" \
  || { cat "$fixture/valid.log" >&2; fail 'unset queue ticket did not default the preflight stage line to manual'; }
if ! run_lander queue-entry-key > "$fixture/queue-key.log" 2>&1; then
  cat "$fixture/queue-key.log" >&2
  fail 'preflight-only run failed with a non-numeric queue key'
fi
grep -Fq 'Preflight stage started: ticket=queue-entry-key stage=fixture' "$fixture/queue-key.log" \
  || { cat "$fixture/queue-key.log" >&2; fail 'preflight stage line did not preserve the non-numeric queue key'; }

command git -C "$repo" checkout -q -B agent/issue-773 "$base"
printf 'x' >> "$repo/engine/prompts/budget-fixture.md"
command git -C "$repo" add engine/prompts/budget-fixture.md
command git -C "$repo" commit -qm 'issue #773 fixture over-budget prompt'
if run_lander > "$fixture/prompt-budget.log" 2>&1; then
  cat "$fixture/prompt-budget.log" >&2
  fail 'land-direct-main accepted an over-budget prompt'
fi
grep -Fq 'engine/prompts/budget-fixture.md is 5 bytes, budget 4 bytes' "$fixture/prompt-budget.log" \
  || { cat "$fixture/prompt-budget.log" >&2; fail 'direct-main refusal omitted the prompt size and budget'; }

command git -C "$repo" checkout -q -B agent/issue-1956-basename "$main"
printf '{"value":"updated"}\n' > "$repo/docs/config.template.json"
command git -C "$repo" add docs/config.template.json
command git -C "$repo" commit -qm '[skip ci] docs: update config template'
if ! run_lander > "$fixture/basename-only.log" 2>&1; then
  cat "$fixture/basename-only.log" >&2
  fail 'land-direct-main refused a different path with a shared basename'
fi
grep -Fq 'preflight-only passed' "$fixture/basename-only.log" \
  || { cat "$fixture/basename-only.log" >&2; fail 'shared basename did not pass preflight'; }

command git -C "$repo" checkout -q -B agent/issue-774 "$main"
printf 'Updated recommendations\n' > "$repo/docs/operating-recommendations.md"
command git -C "$repo" add docs/operating-recommendations.md
command git -C "$repo" commit -qm '[skip ci] docs: update recommendations'
if run_lander > "$fixture/referenced-doc.log" 2>&1; then
  cat "$fixture/referenced-doc.log" >&2
  fail 'land-direct-main accepted a [skip ci] doc change referenced by tests'
fi
grep -Fq 'changed file docs/operating-recommendations.md' "$fixture/referenced-doc.log" \
  || { cat "$fixture/referenced-doc.log" >&2; fail 'referenced-doc refusal omitted the changed path'; }
grep -Fq 'packages/example/recommendations.test.mjs' "$fixture/referenced-doc.log" \
  || { cat "$fixture/referenced-doc.log" >&2; fail 'referenced-doc refusal omitted the path-matching test'; }
if grep -Fq 'packages/example/tests/contracts.mjs' "$fixture/referenced-doc.log"; then
  cat "$fixture/referenced-doc.log" >&2
  fail 'referenced-doc refusal included a basename-only match'
fi
grep -Fq 'land without [skip ci] (PR or CI-running commit) instead' "$fixture/referenced-doc.log" \
  || { cat "$fixture/referenced-doc.log" >&2; fail 'referenced-doc refusal omitted the corrective action'; }

skip_variant_index=1
for skip_variant in '[ci skip] docs: update recommendations' '[CI SKIP] docs: update recommendations' \
  '[no ci] docs: update recommendations' 'docs: update recommendations\n\nskip-checks: true'; do
  command git -C "$repo" checkout -q -B "agent/issue-8587-skip-variant-$skip_variant_index" "$main"
  printf 'Updated recommendations, variant %s\n' "$skip_variant_index" > "$repo/docs/operating-recommendations.md"
  command git -C "$repo" add docs/operating-recommendations.md
  printf '%b\n' "$skip_variant" > "$fixture/skip-variant-message.txt"
  command git -C "$repo" commit -qF "$fixture/skip-variant-message.txt"
  if run_lander > "$fixture/skip-variant-$skip_variant_index.log" 2>&1; then
    cat "$fixture/skip-variant-$skip_variant_index.log" >&2
    fail "land-direct-main accepted a test-referenced doc change with skip marker: $skip_variant"
  fi
  grep -Fq 'changed file docs/operating-recommendations.md' "$fixture/skip-variant-$skip_variant_index.log" \
    || { cat "$fixture/skip-variant-$skip_variant_index.log" >&2; fail "skip variant $skip_variant_index refusal omitted the changed path"; }
  skip_variant_index=$((skip_variant_index + 1))
done

command git -C "$repo" checkout -q -B agent/issue-8812-comment-only "$main"
command git -C "$repo" rm -q packages/example/recommendations.test.mjs
printf 'Updated recommendations with an inline sample\n' > "$repo/docs/operating-recommendations.md"
command git -C "$repo" add docs/operating-recommendations.md
command git -C "$repo" commit -qm '[skip ci] docs: update comment-only recommendations'
if ! run_lander > "$fixture/comment-only-doc.log" 2>&1; then
  cat "$fixture/comment-only-doc.log" >&2
  fail 'land-direct-main refused a [skip ci] doc change named only in a test comment'
fi
grep -Fq 'preflight-only passed' "$fixture/comment-only-doc.log" \
  || { cat "$fixture/comment-only-doc.log" >&2; fail 'comment-only doc reference did not pass preflight'; }

command git -C "$repo" checkout -q -B agent/issue-2017-model "$main"
jq '.switches["roadmap-order"] |= not' "$repo/.zenoforge/model-policy.default.json" > "$fixture/model-policy-updated.json"
cp "$fixture/model-policy-updated.json" "$repo/.zenoforge/model-policy.default.json"
command git -C "$repo" add .zenoforge/model-policy.default.json
command git -C "$repo" commit -qm '[skip ci] model policy: update defaults'
if FIXTURE_PREFLIGHT_FLOW=product-pr FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/model-policy.log" 2>&1; then
  fail 'land-direct-main accepted a test-referenced model-policy-only commit'
fi
grep -Fq 'land-direct-main: preflight did not select a direct-main flow' "$fixture/model-policy.log" \
  || { cat "$fixture/model-policy.log" >&2; fail 'model-policy-only direct-main attempt did not report the PR route'; }
command git -C "$repo" show HEAD:.zenoforge/model-policy.default.json > "$fixture/model-policy-branch.json"
cmp -s "$fixture/model-policy-updated.json" "$fixture/model-policy-branch.json" \
  || fail 'model policy change was not retained on its topic branch'
command git --git-dir="$remote" show main:.zenoforge/model-policy.default.json > "$fixture/model-policy-main.json"
command git -C "$repo" show "$main:.zenoforge/model-policy.default.json" > "$fixture/model-policy-base.json"
cmp -s "$fixture/model-policy-base.json" "$fixture/model-policy-main.json" \
  || fail 'model-policy-only direct-main attempt changed main content'
[[ "$(command git --git-dir="$remote" rev-parse refs/heads/main)" == "$main" ]] \
  || fail 'model-policy-only direct-main attempt changed the fixture main branch'

command git -C "$repo" checkout -q -B agent/issue-2017-script "$main"
printf 'printf updated\n' > "$repo/.zenoforge/guard.sh"
command git -C "$repo" add .zenoforge/guard.sh
command git -C "$repo" commit -qm '[skip ci] update guard'
if run_lander > "$fixture/config-script.log" 2>&1; then
  cat "$fixture/config-script.log" >&2
  fail 'land-direct-main accepted a test-referenced script'
fi
grep -Fq 'changed file .zenoforge/guard.sh' "$fixture/config-script.log" \
  || { cat "$fixture/config-script.log" >&2; fail 'script refusal omitted the changed file'; }
grep -Fq 'packages/example/guard.test.mjs' "$fixture/config-script.log" \
  || { cat "$fixture/config-script.log" >&2; fail 'script refusal omitted its test'; }

command git -C "$repo" checkout -q -B agent/issue-2017-mixed "$main"
printf 'printf updated\n' > "$repo/.zenoforge/guard.sh"
cp "$fixture/model-policy-updated.json" "$repo/.zenoforge/model-policy.default.json"
command git -C "$repo" add .zenoforge/guard.sh .zenoforge/model-policy.default.json
command git -C "$repo" commit -qm '[skip ci] update model and guard'
if run_lander > "$fixture/config-mixed.log" 2>&1; then
  cat "$fixture/config-mixed.log" >&2
  fail 'land-direct-main accepted a config and a test-referenced script'
fi
grep -Fq 'changed file .zenoforge/guard.sh' "$fixture/config-mixed.log" \
  || { cat "$fixture/config-mixed.log" >&2; fail 'mixed config refusal omitted the script'; }

command git -C "$repo" checkout -q -B agent/issue-2017-configs "$main"
cp "$fixture/model-policy-updated.json" "$repo/.zenoforge/model-policy.default.json"
printf '{"max_workers":99,"implement_cap":99}\n' > "$repo/.zenoforge/mac-autopilot/config.template.json"
command git -C "$repo" add .zenoforge/model-policy.default.json .zenoforge/mac-autopilot/config.template.json
command git -C "$repo" commit -qm '[SKIP CI] update multiple configs'
if ! run_skip_ci_policy > "$fixture/multiple-configs.log" 2>&1; then
  cat "$fixture/multiple-configs.log" >&2
  fail 'skip-ci policy refused multiple test-referenced config files'
fi

for config_path in .zenoforge/other/config.json .zenoforge/mac-autopilot/nested/config.json .zenoforge/config.json.bak; do
  command git -C "$repo" checkout -q -B agent/issue-2017-outside-config "$main"
  mkdir -p "$repo/${config_path%/*}"
  printf '{}\n' > "$repo/$config_path"
  command git -C "$repo" add "$config_path"
  command git -C "$repo" commit -qm '[skip ci] update another file'
  if run_skip_ci_policy > "$fixture/outside-config.log" 2>&1; then
    cat "$fixture/outside-config.log" >&2
    fail "skip-ci policy exempted $config_path"
  fi
  grep -Fq "changed file $config_path" "$fixture/outside-config.log" \
    || { cat "$fixture/outside-config.log" >&2; fail "refusal omitted $config_path"; }
done

command git -C "$repo" checkout -q -B agent/issue-775 "$main"
printf 'An unreferenced guide\n' > "$repo/docs/unreferenced-guide.md"
command git -C "$repo" add docs/unreferenced-guide.md
command git -C "$repo" commit -qm '[skip ci] docs: add unreferenced guide'
if ! run_lander > "$fixture/unreferenced-doc.log" 2>&1; then
  cat "$fixture/unreferenced-doc.log" >&2
  fail 'land-direct-main refused a [skip ci] doc change that no test names'
fi
grep -Fq 'Push preflight passed:' "$fixture/unreferenced-doc.log" \
  || { cat "$fixture/unreferenced-doc.log" >&2; fail 'unreferenced [skip ci] doc did not reach preflight'; }
grep -Fq 'preflight-only passed' "$fixture/unreferenced-doc.log" \
  || { cat "$fixture/unreferenced-doc.log" >&2; fail 'unreferenced [skip ci] doc did not pass'; }

command git -C "$repo" checkout -q -B agent/issue-777 "$main"
printf '{"engine":"pinned"}\n' > "$repo/.zenoforge/build.json"
command git -C "$repo" add .zenoforge/build.json
command git -C "$repo" commit -qm '[skip ci] chore(engine): pin zenoforge 0123456789abcdef0123456789abcdef01234567'
if ! run_skip_ci_policy > "$fixture/pin-only.log" 2>&1; then
  cat "$fixture/pin-only.log" >&2
  fail 'skip-ci policy refused a pin-only build manifest change'
fi

command git -C "$repo" checkout -q -B agent/issue-2017-pin-intended "$main"
mkdir -p "$repo/.zenoforge/build"
printf '{"engine":"pinned","hook":"scripts/fixture-pin-hook.sh"}\n' > "$repo/.zenoforge/build.json"
printf 'engine/config\tverified engine change\n' > "$repo/.zenoforge/build/intended-changes.tsv"
command git -C "$repo" add .zenoforge/build.json .zenoforge/build/intended-changes.tsv
command git -C "$repo" commit -qm '[skip ci] chore(engine): pin zenoforge 0123456789abcdef0123456789abcdef01234567'
if FIXTURE_PREFLIGHT_FLOW=product-pr FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/pin-intended.log" 2>&1; then
  fail 'land-direct-main accepted a pin with intended changes'
fi
grep -Fq 'land-direct-main: preflight did not select a direct-main flow' "$fixture/pin-intended.log" \
  || { cat "$fixture/pin-intended.log" >&2; fail 'pin-intended direct-main attempt did not report the PR route'; }
command git -C "$repo" show HEAD:.zenoforge/build.json | grep -Fq '"engine":"pinned"' \
  || fail 'pin manifest was not retained on its topic branch'
command git -C "$repo" show HEAD:.zenoforge/build/intended-changes.tsv | grep -Fq 'verified engine change' \
  || fail 'intended changes were not retained on their topic branch'
[[ "$(command git --git-dir="$remote" rev-parse refs/heads/main)" == "$main" ]] \
  || fail 'pin-intended direct-main attempt changed the fixture main branch'

command git -C "$repo" checkout -q -B agent/issue-2017-pin-extra-config "$main"
printf '{"engine":"pinned"}\n' > "$repo/.zenoforge/build.json"
cp "$fixture/model-policy-updated.json" "$repo/.zenoforge/model-policy.default.json"
command git -C "$repo" add .zenoforge/build.json .zenoforge/model-policy.default.json
command git -C "$repo" commit -qm '[skip ci] chore(engine): pin zenoforge 0123456789abcdef0123456789abcdef01234567'
if run_skip_ci_policy > "$fixture/pin-extra-config.log" 2>&1; then
  cat "$fixture/pin-extra-config.log" >&2
  fail 'skip-ci policy exempted a pin with another config file'
fi
grep -Fq 'changed file .zenoforge/build.json' "$fixture/pin-extra-config.log" \
  || { cat "$fixture/pin-extra-config.log" >&2; fail 'extra-config pin refusal omitted the manifest'; }

command git -C "$repo" checkout -q -B agent/issue-2017-pin-extra-file "$main"
mkdir -p "$repo/.zenoforge/build"
printf '{"engine":"pinned"}\n' > "$repo/.zenoforge/build.json"
printf 'engine/config\tverified engine change\n' > "$repo/.zenoforge/build/intended-changes.tsv"
printf 'An unreferenced guide\n' > "$repo/docs/unreferenced-guide.md"
command git -C "$repo" add .zenoforge/build.json .zenoforge/build/intended-changes.tsv docs/unreferenced-guide.md
command git -C "$repo" commit -qm '[skip ci] chore(engine): pin zenoforge 0123456789abcdef0123456789abcdef01234567'
if run_skip_ci_policy > "$fixture/pin-extra-file.log" 2>&1; then
  cat "$fixture/pin-extra-file.log" >&2
  fail 'skip-ci policy exempted a pin with intended changes and an extra file'
fi
grep -Fq 'changed file .zenoforge/build.json' "$fixture/pin-extra-file.log" \
  || { cat "$fixture/pin-extra-file.log" >&2; fail 'extra-file pin refusal omitted the manifest'; }

command git -C "$repo" checkout -q -B agent/issue-2017-pin-no-manifest "$main"
mkdir -p "$repo/.zenoforge/build"
printf 'engine/config\tverified engine change\n' > "$repo/.zenoforge/build/intended-changes.tsv"
command git -C "$repo" add .zenoforge/build/intended-changes.tsv
command git -C "$repo" commit -qm '[skip ci] chore(engine): pin zenoforge 0123456789abcdef0123456789abcdef01234567'
if run_skip_ci_policy > "$fixture/pin-no-manifest.log" 2>&1; then
  cat "$fixture/pin-no-manifest.log" >&2
  fail 'skip-ci policy exempted intended changes without the pin manifest'
fi
grep -Fq 'changed file .zenoforge/build/intended-changes.tsv' "$fixture/pin-no-manifest.log" \
  || { cat "$fixture/pin-no-manifest.log" >&2; fail 'missing-manifest pin refusal omitted intended changes'; }

command git -C "$repo" checkout -q -B agent/issue-778 "$main"
printf '{"engine":"pinned"}\n' > "$repo/.zenoforge/build.json"
printf 'Updated pin fixture\n' > "$repo/.agents/pin-fixture.md"
command git -C "$repo" add .zenoforge/build.json .agents/pin-fixture.md
command git -C "$repo" commit -qm '[skip ci] chore(engine): pin zenoforge 0123456789abcdef0123456789abcdef01234567'
if run_skip_ci_policy > "$fixture/pin-with-other-reference.log" 2>&1; then
  cat "$fixture/pin-with-other-reference.log" >&2
  fail 'skip-ci policy accepted a pin commit with another test-referenced file'
fi
grep -Fq 'changed file .agents/pin-fixture.md' "$fixture/pin-with-other-reference.log" \
  || { cat "$fixture/pin-with-other-reference.log" >&2; fail 'mixed pin refusal omitted the additional file'; }
grep -Fq 'packages/example/pin.test.mjs' "$fixture/pin-with-other-reference.log" \
  || { cat "$fixture/pin-with-other-reference.log" >&2; fail 'mixed pin refusal omitted its test reference'; }

command git -C "$repo" checkout -q -B agent/issue-779 "$main"
printf '# Folded Rules\n' > "$repo/lessons/RULES.md"
printf '# Folded Catalog\n' > "$repo/lessons/CATALOG.md"
printf 'folded full lesson\n' > "$repo/lessons/full/generated.md"
command git -C "$repo" rm -q lessons/pending/generated.json
command git -C "$repo" add lessons/RULES.md lessons/CATALOG.md lessons/full/generated.md
command git -C "$repo" commit -qm '[skip ci] fold merged lesson fragments'
printf '# Folded Catalog by current producer\n' > "$repo/lessons/CATALOG.md"
command git -C "$repo" add lessons/CATALOG.md
command git -C "$repo" commit -qm '[skip ci] fold lesson documentation'
printf '# Assigned Rules\n' > "$repo/lessons/RULES.md"
printf 'assigned full lesson\n' > "$repo/lessons/full/generated.md"
command git -C "$repo" add lessons/RULES.md lessons/full/generated.md
command git -C "$repo" commit -qm '[skip ci] assign merged lesson IDs'
if ! run_skip_ci_policy > "$fixture/lesson-commits.log" 2>&1; then
  cat "$fixture/lesson-commits.log" >&2
  fail 'skip-ci policy refused test-referenced lesson reconciliation commits'
fi

command git -C "$repo" checkout -q -B agent/issue-780 "$main"
printf '# Mixed Rules\n' > "$repo/lessons/RULES.md"
printf 'Updated pin fixture\n' > "$repo/.agents/pin-fixture.md"
command git -C "$repo" add lessons/RULES.md .agents/pin-fixture.md
command git -C "$repo" commit -qm '[skip ci] fold lesson documentation'
if run_skip_ci_policy > "$fixture/lesson-with-other-reference.log" 2>&1; then
  cat "$fixture/lesson-with-other-reference.log" >&2
  fail 'skip-ci policy accepted a lesson fold commit with another test-referenced file'
fi
grep -Fq 'changed file .agents/pin-fixture.md' "$fixture/lesson-with-other-reference.log" \
  || { cat "$fixture/lesson-with-other-reference.log" >&2; fail 'mixed lesson refusal omitted the additional file'; }

command git -C "$repo" checkout -q -B agent/issue-1956-subject "$main"
printf '{"max_workers":99,"implement_cap":99}\n' > "$repo/.zenoforge/mac-autopilot/config.template.json"
command git -C "$repo" add .zenoforge/mac-autopilot/config.template.json
command git -C "$repo" commit -qm '[skip ci] config: resume workers'
if ! run_skip_ci_policy > "$fixture/factory-other-subject.log" 2>&1; then
  cat "$fixture/factory-other-subject.log" >&2
  fail 'skip-ci policy refused factory config with a different subject'
fi

command git -C "$repo" checkout -q -B agent/issue-1956-mixed "$main"
printf '{"max_workers":99,"implement_cap":99}\n' > "$repo/.zenoforge/mac-autopilot/config.template.json"
printf 'An unreferenced guide\n' > "$repo/docs/unreferenced-guide.md"
command git -C "$repo" add .zenoforge/mac-autopilot/config.template.json docs/unreferenced-guide.md
command git -C "$repo" commit -qm '[skip ci] chore(factory): resume workers'
if run_skip_ci_policy > "$fixture/factory-mixed.log" 2>&1; then
  cat "$fixture/factory-mixed.log" >&2
  fail 'skip-ci policy exempted a factory config commit with another file'
fi
grep -Fq 'changed file .zenoforge/mac-autopilot/config.template.json' "$fixture/factory-mixed.log" \
  || { cat "$fixture/factory-mixed.log" >&2; fail 'mixed factory refusal omitted the config'; }

command git -C "$repo" checkout -q -B agent/issue-776 "$main"
printf 'An unreferenced guide\n' > "$repo/docs/unreferenced-guide.md"
command git -C "$repo" add docs/unreferenced-guide.md
command git -C "$repo" commit -qm '[skip ci] docs: add guide before concurrent test'
command git -C "$repo" checkout -q -B fixture-race "$main"
printf "readFileSync('docs/unreferenced-guide.md');\n" > "$repo/packages/example/tests/race.mjs"
command git -C "$repo" add packages/example/tests/race.mjs
command git -C "$repo" commit -qm 'fixture: add a concurrent test reference'
race_main="$(command git -C "$repo" rev-parse HEAD)"
command git -C "$repo" push -q origin "$race_main:refs/heads/fixture-race"
command git -C "$repo" checkout -q agent/issue-776
if FIXTURE_RACE_MAIN_SHA="$race_main" FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/rebase-reference.log" 2>&1; then
  cat "$fixture/rebase-reference.log" >&2
  fail 'land-direct-main accepted a [skip ci] doc after rebasing onto a test reference'
fi
grep -Fq 'changed file docs/unreferenced-guide.md' "$fixture/rebase-reference.log" \
  || { cat "$fixture/rebase-reference.log" >&2; fail 'rebase refusal omitted the changed doc'; }
grep -Fq 'packages/example/tests/race.mjs' "$fixture/rebase-reference.log" \
  || { cat "$fixture/rebase-reference.log" >&2; fail 'rebase refusal omitted the concurrent test'; }

command git --git-dir="$remote" update-ref refs/heads/main "$main"
command git -C "$repo" update-ref refs/remotes/origin/main "$main"
command git -C "$repo" checkout -q -B agent/issue-1956-factory "$main"
printf '{"max_workers":99,"implement_cap":99}\n' > "$repo/.zenoforge/mac-autopilot/config.template.json"
command git -C "$repo" add .zenoforge/mac-autopilot/config.template.json
command git -C "$repo" commit -qm '[skip ci] chore(factory): resume workers'
if FIXTURE_PREFLIGHT_FLOW=product-pr FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/factory-config.log" 2>&1; then
  fail 'land-direct-main accepted a factory-config-only commit'
fi
skip_ci_refusal_sha="$(command git -C "$repo" rev-parse --short HEAD)"
grep -Fq 'land-direct-main: preflight did not select a direct-main flow' "$fixture/factory-config.log" \
  || { cat "$fixture/factory-config.log" >&2; fail 'factory-config direct-main attempt did not report the PR route'; }
[[ "$(command git -C "$repo" show HEAD:.zenoforge/mac-autopilot/config.template.json)" == '{"max_workers":99,"implement_cap":99}' ]] \
  || fail 'factory config was not retained on its topic branch'
[[ "$(command git --git-dir="$remote" rev-parse refs/heads/main)" == "$main" ]] \
  || fail 'factory-config direct-main attempt changed the fixture main branch'

pr_path_refusal='land-direct-main: preflight did not select a direct-main flow; paths outside the pipeline/docs lane go through a PR'
pr_path_hint_for_sha() {
  printf 'land-direct-main: commit %s subject starts with [skip ci]; reword it before opening the PR, or PR CI will not run (GitHub skips workflows for these markers)' "$1"
}
assert_pr_path_refusal_hint() {
  local log="$1" sha="$2"
  grep -Fxq "$pr_path_refusal" "$log" || { cat "$log" >&2; fail 'PR-path refusal text changed'; }
  grep -Fxq "$(pr_path_hint_for_sha "$sha")" "$log" || { cat "$log" >&2; fail 'skip-ci PR-path refusal omitted the CI-skip hint'; }
}
assert_queue_reason_is_pr_path_refusal() {
  local log="$1" reason
  reason="$(bash -c 'source "$1/land-queue.sh"; queue_log_reason "$2"' _ "$runtime/engine" "$log")" \
    || fail 'could not run queue_log_reason on the lander output'
  [[ "$reason" == "$pr_path_refusal" ]] \
    || fail "queue_log_reason returned '$reason' instead of the PR-path refusal"
}
run_factory_refusal_with_message() {
  local name="$1" subject="$2" body="${3:-}" log="$fixture/$1.log" sha
  command git -C "$repo" checkout -q -B "agent/$name" "$main"
  printf '{"max_workers":99,"implement_cap":99}\n' > "$repo/.zenoforge/mac-autopilot/config.template.json"
  command git -C "$repo" add .zenoforge/mac-autopilot/config.template.json
  if [[ -n "$body" ]]; then
    command git -C "$repo" commit -q -m "$subject" -m "$body"
  else
    command git -C "$repo" commit -qm "$subject"
  fi
  sha="$(command git -C "$repo" rev-parse --short HEAD)"
  if FIXTURE_PREFLIGHT_FLOW=product-pr FIXTURE_RUN_FULL_LANDER=1 run_lander > "$log" 2>&1; then
    cat "$log" >&2
    fail "$name change was not refused through the PR route"
  fi
  assert_pr_path_refusal_hint "$log" "$sha"
}

grep -Fq 'land-direct-main: preflight finished' "$fixture/factory-config.log" \
  || { cat "$fixture/factory-config.log" >&2; fail 'factory-config refusal did not reach the push-site gate'; }
assert_pr_path_refusal_hint "$fixture/factory-config.log" "$skip_ci_refusal_sha"
assert_queue_reason_is_pr_path_refusal "$fixture/factory-config.log"

skip_markers=('[ci skip]' '[no ci]' '[skip actions]' '[actions skip]')
marker_index=1
for skip_marker in "${skip_markers[@]}"; do
  run_factory_refusal_with_message "skip-marker-$marker_index" "$skip_marker chore(factory): resume workers"
  marker_index=$((marker_index + 1))
done
run_factory_refusal_with_message skip-marker-body 'chore(factory): resume workers' 'Body marker: [CI SKIP]'

command git -C "$repo" checkout -q -B agent/non-head-skip-marker "$main"
printf '{"max_workers":98,"implement_cap":99}\n' > "$repo/.zenoforge/mac-autopilot/config.template.json"
command git -C "$repo" add .zenoforge/mac-autopilot/config.template.json
command git -C "$repo" commit -qm '[skip ci] chore(factory): resume workers'
printf '{"max_workers":99,"implement_cap":99}\n' > "$repo/.zenoforge/mac-autopilot/config.template.json"
command git -C "$repo" add .zenoforge/mac-autopilot/config.template.json
command git -C "$repo" commit -qm 'chore(factory): resume workers'
if FIXTURE_PREFLIGHT_FLOW=product-pr FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/non-head-skip-marker.log" 2>&1; then
  cat "$fixture/non-head-skip-marker.log" >&2
  fail 'factory config with a non-head skip marker was not refused through the PR route'
fi
grep -Fxq "$pr_path_refusal" "$fixture/non-head-skip-marker.log" \
  || { cat "$fixture/non-head-skip-marker.log" >&2; fail 'non-head skip-marker refusal text changed'; }
if grep -Fq 'subject starts with [skip ci]' "$fixture/non-head-skip-marker.log"; then
  fail 'non-head skip marker emitted a CI-skip hint for a clean head commit'
fi

command git -C "$repo" checkout -q -B agent/main-preflight-refusal "$main"
printf '{"max_workers":99,"implement_cap":99}\n' > "$repo/.zenoforge/mac-autopilot/config.template.json"
command git -C "$repo" add .zenoforge/mac-autopilot/config.template.json
command git -C "$repo" commit -qm '[skip ci] chore(factory): resume workers'
main_preflight_sha="$(command git -C "$repo" rev-parse --short HEAD)"
if FIXTURE_PREFLIGHT_OUTPUT='Push preflight passed: fixture (pull-request).' \
  FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/main-preflight-refusal.log" 2>&1; then
  cat "$fixture/main-preflight-refusal.log" >&2
  fail 'main preflight accepted a pull-request-only result'
fi
grep -Fxq 'Push preflight passed: fixture (pull-request).' "$fixture/main-preflight-refusal.log" \
  || { cat "$fixture/main-preflight-refusal.log" >&2; fail 'main preflight fixture did not report the PR-only result'; }
assert_pr_path_refusal_hint "$fixture/main-preflight-refusal.log" "$main_preflight_sha"
assert_queue_reason_is_pr_path_refusal "$fixture/main-preflight-refusal.log"

command git -C "$repo" checkout -q -B agent/issue-8587-referenced-doc "$main"
printf 'Updated recommendations for CI\n' > "$repo/docs/operating-recommendations.md"
command git -C "$repo" add docs/operating-recommendations.md
command git -C "$repo" commit -qm 'docs: update test-referenced recommendations'
if ! FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/ci-referenced-doc.log" 2>&1; then
  cat "$fixture/ci-referenced-doc.log" >&2
  fail 'land-direct-main refused a CI-running doc change referenced by tests'
fi
grep -Fq 'land-direct-main: pushed agent/issue-8587-referenced-doc to main' "$fixture/ci-referenced-doc.log" \
  || { cat "$fixture/ci-referenced-doc.log" >&2; fail 'test-referenced doc did not reach the main push'; }
ci_doc_main="$(command git --git-dir="$remote" rev-parse refs/heads/main)"
[[ "$(command git --git-dir="$remote" show main:docs/operating-recommendations.md)" == 'Updated recommendations for CI' ]] \
  || fail 'test-referenced doc was not pushed to main'

command git -C "$repo" checkout -q -B agent/issue-8587-unreferenced-doc "$ci_doc_main"
printf 'A second verified recommendations update\n' > "$repo/docs/operating-recommendations.md"
command git -C "$repo" add docs/operating-recommendations.md
command git -C "$repo" commit -qm 'docs: refresh test-referenced recommendations'
printf 'An unreferenced guide without skipped CI\n' > "$repo/docs/unreferenced-guide.md"
command git -C "$repo" add docs/unreferenced-guide.md
command git -C "$repo" commit -qm 'docs: add unreferenced guide'
if FIXTURE_PREFLIGHT_FLOW=product-pr FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/ci-unreferenced-doc.log" 2>&1; then
  cat "$fixture/ci-unreferenced-doc.log" >&2
  fail 'land-direct-main accepted an unreferenced doc without [skip ci]'
fi
grep -Fq 'land-direct-main: preflight did not select a direct-main flow' "$fixture/ci-unreferenced-doc.log" \
  || { cat "$fixture/ci-unreferenced-doc.log" >&2; fail 'preflight PR route did not keep the unreferenced doc off main'; }
[[ "$(command git --git-dir="$remote" rev-parse refs/heads/main)" == "$ci_doc_main" ]] \
  || fail 'unreferenced CI-running doc changed the fixture main branch'

test_pr_path_refusal_warns_for_skip_ci_subject() {
  grep -Fxq "$pr_path_refusal" "$fixture/ci-unreferenced-doc.log" \
    || fail 'normal PR-path refusal text changed'
  if grep -Fq 'subject starts with [skip ci]' "$fixture/ci-unreferenced-doc.log"; then
    fail 'normal PR-path refusal emitted a CI-skip hint'
  fi
}

test_pr_path_refusal_warns_for_skip_ci_subject
command git -C "$repo" checkout -q -B agent/issue-3094-doc-skip-ci "$ci_doc_main"
mkdir -p "$repo/docs/agents"
printf '# Founder product principles\n' > "$repo/docs/agents/founder-product-principles.md"
command git -C "$repo" add docs/agents/founder-product-principles.md
command git -C "$repo" commit -qm '[skip ci] docs: update founder product principles'
if ! FIXTURE_PREFLIGHT_FLOW=documentation-direct-main FIXTURE_RUN_FULL_LANDER=1 run_lander \
  > "$fixture/documentation-direct-main-skip-ci.log" 2>&1; then
  cat "$fixture/documentation-direct-main-skip-ci.log" >&2
  fail 'land-direct-main refused a docs-only [skip ci] commit accepted by documentation preflight'
fi
grep -Fq 'Push preflight passed: fixture (documentation-direct-main).' \
  "$fixture/documentation-direct-main-skip-ci.log" \
  || { cat "$fixture/documentation-direct-main-skip-ci.log" >&2; fail 'preflight did not select documentation-direct-main'; }
grep -Fq 'land-direct-main: pushed agent/issue-3094-doc-skip-ci to main' \
  "$fixture/documentation-direct-main-skip-ci.log" \
  || { cat "$fixture/documentation-direct-main-skip-ci.log" >&2; fail 'documentation-direct-main did not push to the bare remote'; }
[[ "$(command git --git-dir="$remote" show main:docs/agents/founder-product-principles.md)" == '# Founder product principles' ]] \
  || fail 'documentation-direct-main did not land the docs-only [skip ci] commit'

policy_base="$(command git --git-dir="$remote" rev-parse refs/heads/main)"
command git -C "$repo" checkout -q -B agent/issue-9911-development-system-lane "$policy_base"
printf 'Selected by the development-system lane\n' > "$repo/docs/development-system-lane.md"
command git -C "$repo" add docs/development-system-lane.md
command git -C "$repo" commit -qm 'docs: add development-system lane fixture'
if ! FIXTURE_PREFLIGHT_FLOW=development-system-direct-main FIXTURE_PREFLIGHT_LANE=direct-main \
  FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/development-system-lane.log" 2>&1; then
  cat "$fixture/development-system-lane.log" >&2
  fail 'land-direct-main refused development-system-direct-main with lane=direct-main'
fi
grep -Fq 'Push preflight passed: fixture (development-system-direct-main). lane=direct-main' \
  "$fixture/development-system-lane.log" \
  || { cat "$fixture/development-system-lane.log" >&2; fail 'preflight output did not include the direct-main lane'; }
grep -Fq 'land-direct-main: pushed agent/issue-9911-development-system-lane to main' \
  "$fixture/development-system-lane.log" \
  || { cat "$fixture/development-system-lane.log" >&2; fail 'development-system-direct-main did not push to the bare remote'; }
[[ "$(command git --git-dir="$remote" show main:docs/development-system-lane.md)" == \
  'Selected by the development-system lane' ]] \
  || fail 'development-system-direct-main did not land its change'

policy_main="$(command git --git-dir="$remote" rev-parse refs/heads/main)"
command git -C "$repo" checkout -q -B agent/issue-9912-target-selected-lane "$policy_main"
printf 'Selected by a new target policy flow\n' > "$repo/docs/new-target-flow.md"
command git -C "$repo" add docs/new-target-flow.md
command git -C "$repo" commit -qm 'docs: add target-selected lane fixture'
if ! FIXTURE_PREFLIGHT_FLOW=target-selected-direct-main FIXTURE_PREFLIGHT_LANE=direct-main \
  FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/target-selected-lane.log" 2>&1; then
  cat "$fixture/target-selected-lane.log" >&2
  fail 'land-direct-main refused an unlisted flow with lane=direct-main'
fi
grep -Fq 'land-direct-main: pushed agent/issue-9912-target-selected-lane to main' \
  "$fixture/target-selected-lane.log" \
  || { cat "$fixture/target-selected-lane.log" >&2; fail 'unlisted direct-main flow did not push to the bare remote'; }
[[ "$(command git --git-dir="$remote" show main:docs/new-target-flow.md)" == \
  'Selected by a new target policy flow' ]] \
  || fail 'unlisted direct-main flow did not land its change'

policy_main="$(command git --git-dir="$remote" rev-parse refs/heads/main)"
command git -C "$repo" checkout -q -B agent/issue-9913-pr-lane "$policy_main"
printf 'Must stay on the PR lane\n' > "$repo/docs/pr-lane.md"
command git -C "$repo" add docs/pr-lane.md
command git -C "$repo" commit -qm 'docs: add PR lane fixture'
if FIXTURE_PREFLIGHT_FLOW=development-system-direct-main FIXTURE_PREFLIGHT_LANE=pr \
  FIXTURE_RUN_FULL_LANDER=1 run_lander > "$fixture/pr-lane.log" 2>&1; then
  cat "$fixture/pr-lane.log" >&2
  fail 'land-direct-main accepted a preflight result with lane=pr'
fi
grep -Fq 'Push preflight passed: fixture (development-system-direct-main). lane=pr' \
  "$fixture/pr-lane.log" \
  || { cat "$fixture/pr-lane.log" >&2; fail 'PR-lane fixture did not report lane=pr'; }
grep -Fq 'land-direct-main: preflight did not select a direct-main flow' "$fixture/pr-lane.log" \
  || { cat "$fixture/pr-lane.log" >&2; fail 'PR-lane result was not refused by the lander'; }
[[ "$(command git --git-dir="$remote" rev-parse refs/heads/main)" == "$policy_main" ]] \
  || fail 'PR-lane result changed the fixture main branch'

printf 'land-merge-result-check.test.sh: PASS\n'
