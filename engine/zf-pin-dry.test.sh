#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

repo_root="$MODEL_POLICY_TEST_REPO"
fixture="$test_env_root/pin-dry"
engine_repo="$fixture/engine"
live_version="$fixture/live-version"
target="$fixture/target"
mkdir -p "$engine_repo" "$live_version" "$target/.zenoforge"
git init -q "$target"
export GIT_AUTHOR_NAME='pin dry fixture' GIT_AUTHOR_EMAIL='pin-dry@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export PATH="$fixture/bin:$PATH" GH="$fixture/bin/gh" AGENT_HOME="$fixture/agent-home"
mkdir -p "$fixture/bin" "$AGENT_HOME"
printf 'ZF_CI_SUITES_LANE=fixture\n' > "$AGENT_HOME/engine.env"
cat > "$fixture/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' '[{"workflow_runs":[]}]'
SH
chmod +x "$fixture/bin/gh"
fail() { printf 'zf-pin-dry.test.sh: %s\n' "$*" >&2; exit 1; }

cp -a "$repo_root/engine" "$engine_repo/"
mkdir -p "$engine_repo/.agents/skills"
cp -a "$repo_root/.agents/skills/code-review" "$engine_repo/.agents/skills/"
mkdir -p "$engine_repo/.agents/skills/web-advisor-provider"
printf '%s\n' 'name: web-advisor-provider' > "$engine_repo/.agents/skills/web-advisor-provider/SKILL.md"
printf '%s\n' 'module.exports = {}' > "$engine_repo/.agents/skills/web-advisor-provider/ask.cjs"
printf 'exit 0\n' > "$target/.zenoforge/build-hook.sh"
printf '{"hook":".zenoforge/build-hook.sh","engine":"product-engine"}\n' > "$target/.zenoforge/build.json"
git -C "$target" add .
git -C "$target" commit -qm 'fixture product config'
git init -q -b main "$engine_repo"
git -C "$engine_repo" add .
git -C "$engine_repo" commit -qm 'fixture engine base'
old_engine=$(git -C "$engine_repo" rev-parse HEAD)
git clone -q --bare "$engine_repo" "$fixture/engine-origin.git"
git -C "$engine_repo" remote add origin "$fixture/engine-origin.git"
git -C "$engine_repo" fetch -q origin main:refs/remotes/origin/main
git -C "$engine_repo" archive "$old_engine" engine .agents/skills | tar -x -C "$live_version"
live="$live_version/engine"
printf 'exit 0\n' > "$engine_repo/engine/pin-fixture.sh"
printf 'fixture policy\n' > "$engine_repo/engine/pin-fixture-policy.txt"
git -C "$engine_repo" add engine/pin-fixture.sh engine/pin-fixture-policy.txt
git -C "$engine_repo" commit -qm 'fixture engine pin candidate'
head=$(git -C "$engine_repo" rev-parse HEAD)

target_manifest=$(git -C "$target" status --porcelain --untracked-files=all)
if ! ZF_REPO_DIR="$target" ZF_CONFIG_ROOT="$target/.zenoforge" \
  bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" 2173 "$live" > "$fixture/pass.log" 2>&1; then
  cat "$fixture/pass.log" >&2
  fail 'engine artifact build, check and preflight failed with the target hidden'
fi
grep -Eq "pin-build: built .*/$head" "$fixture/pass.log" || fail 'pin dry did not build the candidate artifact'
grep -Fq 'pin-build: check OK' "$fixture/pass.log" || fail 'pin dry did not check the candidate artifact'
grep -Fq 'publish-preflight: OK' "$fixture/pass.log" || fail 'pin dry did not run the artifact-owned policy'
grep -Fq "zf-pin-dry: prepared pin sha=$head head=$head" "$fixture/pass.log" || fail 'pin dry omitted selected SHA and head'
[[ "$(git -C "$target" status --porcelain --untracked-files=all)" == "$target_manifest" ]] || fail 'pin dry changed target config'

printf 'resolved-config\n' >> "$engine_repo/engine/publish-preflight/pin-gates.tsv"
git -C "$engine_repo" add engine/publish-preflight/pin-gates.tsv
git -C "$engine_repo" commit -qm 'fixture unsupported product gate'
bad_head=$(git -C "$engine_repo" rev-parse HEAD)
if ZF_REPO_DIR="$target" ZF_CONFIG_ROOT="$target/.zenoforge" \
  bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$bad_head" 2173 "$live" > "$fixture/refuse.log" 2>&1; then
  fail 'product-config policy entry was accepted in the engine pin artifact'
fi
grep -Fq 'unsupported engine pin gate: resolved-config' "$fixture/refuse.log" \
  || fail 'engine-owned policy refusal omitted its gate'
[[ "$(git -C "$target" status --porcelain --untracked-files=all)" == "$target_manifest" ]] || fail 'refused pin changed target config'

printf 'ok - pin dry builds and preflights the engine artifact without target config\n'
