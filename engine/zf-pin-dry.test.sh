#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

repo_root="$MODEL_POLICY_TEST_REPO"
fixture="$test_env_root/pin-dry"
engine_repo="$fixture/engine"
target="$fixture/target"
live="$fixture/live"
mkdir -p "$fixture/bin" "$live" "$engine_repo/engine/mac-autopilot" "$engine_repo/tools"
export GIT_AUTHOR_NAME='pin dry fixture' GIT_AUTHOR_EMAIL='pin-dry@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export PIN_DRY_TRACE="$fixture/landers.log"
export PIN_DRY_WRITE_GUARD="$repo_root/engine/write-guard.sh"
export PATH="$fixture/bin:$PATH"
export GH="$fixture/bin/gh"
fail() { printf 'zf-pin-dry.test.sh: %s\n' "$*" >&2; exit 1; }

cat > "$fixture/bin/systemd-run" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
while (($#)) && [[ "$1" != -- ]]; do shift; done
shift
exec "$@"
SH
cat > "$fixture/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' '[{"workflow_runs":[]}]'
SH
cat > "$live/engine-sync.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  --build)
    version="$5/version"
    mkdir -p "$version/engine/mac-autopilot"
    git -C "$ZF_LOCAL_CLONE" show "$2:engine/mac-autopilot/health-standards.json" > "$version/engine/mac-autopilot/health-standards.json"
    : > "$version/PACK-FILES"
    cat > "$version/engine/engine-sync.sh" <<'PREFLIGHT'
#!/usr/bin/env bash
set -euo pipefail
[[ "${PIN_DRY_NO_CONFIG_CHANGE:-0}" != 1 ]] || exit 0
if [[ "${3:-}" != '' ]] && grep -q '^mac-autopilot/health-standards.json' "$3"; then exit 0; fi
hash=$(sha256sum "$2/engine/mac-autopilot/health-standards.json")
printf 'resolved-config-check: CHANGED mac-autopilot/health-standards.json: live engine old -> new engine new %s\n' "${hash:0:12}" >&2
exit 1
PREFLIGHT
    ;;
  --check) exit 0 ;;
  *) exit 2 ;;
esac
SH
cat > "$live/land-direct-main.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == --preflight-only ]]
# The real lander runs the write guard at lib.sh init with its own guard root; the stub does the same check.
env -u ZF_AGENT_TEST_MODE _AGENT_WRITE_GUARD_SOURCE_ROOT="$AGENT_HOME/checkout" bash -c 'source "$1"; agent_pipeline_write_guard "live lander" "$AGENT_HOME"' _ "$PIN_DRY_WRITE_GUARD"
[[ "$(git config --local user.name)" == 'target identity' && "$(git config --local user.email)" == 'target@example.invalid' ]]
[[ "$(git config --local --get credential.helper)" == 'cache --timeout=10' ]]
[[ "$(git config --local --get remote.pin-source.proxy)" == 'fixture-proxy' ]]
printf 'live %s\n' "$(git rev-parse HEAD)" >> "$PIN_DRY_TRACE"
if [[ "${PIN_DRY_ADVANCE_TARGET:-0}" == 1 ]]; then git --git-dir="$PIN_DRY_TARGET_REMOTE" update-ref refs/heads/main "$PIN_DRY_TARGET_NEXT"; fi
files=$(git diff-tree --no-commit-id --name-only -r HEAD)
if [[ "${PIN_DRY_REFUSE_LIVE:-1}" == 1 && "$files" != '.zenoforge/build.json' ]]; then
  printf 'land-direct-main: refusing [skip ci] pin: intended changes are referenced by a test\n' >&2
  exit 1
fi
SH
chmod +x "$fixture/bin/systemd-run" "$fixture/bin/gh" "$live/engine-sync.sh" "$live/land-direct-main.sh"
cp "$repo_root/tools/pin-vecta.sh" "$engine_repo/tools/pin-vecta.sh"
cat > "$engine_repo/engine/land-direct-main.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == --preflight-only ]]
[[ -z "${ZF_LAND_CODE_SNAPSHOT:-}" ]]
env -u ZF_AGENT_TEST_MODE _AGENT_WRITE_GUARD_SOURCE_ROOT="$AGENT_HOME/checkout" bash -c 'source "$1"; agent_pipeline_write_guard "candidate lander" "$AGENT_HOME"' _ "$PIN_DRY_WRITE_GUARD"
[[ "$(git config --local user.name)" == 'target identity' && "$(git config --local user.email)" == 'target@example.invalid' ]]
printf 'candidate %s\n' "$(git rev-parse HEAD)" >> "$PIN_DRY_TRACE"
[[ "${PIN_DRY_REFUSE_CANDIDATE:-0}" == 0 ]] || { printf 'candidate lander refused\n' >&2; exit 1; }
SH
printf 'zf_config_file mac-autopilot/health-standards.json\n' > "$engine_repo/engine/reader.sh"
printf '{"value":"old"}\n' > "$engine_repo/engine/mac-autopilot/health-standards.json"
git init -q -b main "$engine_repo"
git -C "$engine_repo" add .
git -C "$engine_repo" commit -qm 'fixture engine base'
old_engine=$(git -C "$engine_repo" rev-parse HEAD)
git clone -q --bare "$engine_repo" "$fixture/engine-origin.git"
git -C "$engine_repo" remote add origin "$fixture/engine-origin.git"
git -C "$engine_repo" fetch -q origin main:refs/remotes/origin/main
git -C "$engine_repo" checkout -qb candidate
printf '{"value":"new"}\n' > "$engine_repo/engine/mac-autopilot/health-standards.json"
git -C "$engine_repo" add engine/mac-autopilot/health-standards.json
git -C "$engine_repo" commit -qm 'fixture resolved config change'
head=$(git -C "$engine_repo" rev-parse HEAD)

git init -q -b main "$target"
git -C "$target" config --local user.name 'target identity'
git -C "$target" config --local user.email 'target@example.invalid'
git -C "$target" config --local credential.helper 'cache --timeout=10'
mkdir -p "$target/.zenoforge/build" "$target/scripts" "$target/tests"
printf '.worktrees/\n' > "$target/.gitignore"
printf '{"engine":"%s","hook":".zenoforge/build/engine-sync.sh"}\n' "$old_engine" > "$target/.zenoforge/build.json"
printf 'exit 0\n' > "$target/.zenoforge/build/engine-sync.sh"
printf 'console.log("eligible");\n' > "$target/scripts/branch-delivery-policy.mjs"
printf 'readFileSync(".zenoforge/build/intended-changes.tsv");\n' > "$target/tests/pin.test.mjs"
git -C "$target" add .
git -C "$target" commit -qm 'fixture target base'
git clone -q --bare "$target" "$fixture/target-origin.git"
git -C "$target" remote add origin ../target-origin.git
git -C "$target" config --local remote.origin.proxy fixture-proxy
git -C "$target" fetch -q origin main:refs/remotes/origin/main

: > "$PIN_DRY_TRACE"
if bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" 2037 "$target" "$live" > "$fixture/refusal.log" 2>&1; then
  fail 'live lander refusal allowed the pin'
fi
grep -Fq '.zenoforge/build.json' "$fixture/refusal.log" || fail 'refusal omitted the pin manifest'
grep -Fq '.zenoforge/build/intended-changes.tsv' "$fixture/refusal.log" || fail 'refusal omitted intended changes'
grep -Fq 'land-direct-main: refusing [skip ci] pin: intended changes are referenced by a test' "$fixture/refusal.log" || fail 'refusal omitted the live lander message'
[[ $(wc -l < "$PIN_DRY_TRACE") == 2 ]] || fail 'both landers did not inspect the pin'
candidate_sha=$(awk '$1 == "candidate" { print $2 }' "$PIN_DRY_TRACE")
live_sha=$(awk '$1 == "live" { print $2 }' "$PIN_DRY_TRACE")
[[ -n "$candidate_sha" && "$candidate_sha" == "$live_sha" ]] || fail 'landers inspected different commits'

: > "$PIN_DRY_TRACE"
if ! PIN_DRY_NO_CONFIG_CHANGE=1 bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" 2037 "$target" "$live" > "$fixture/build-only.log" 2>&1; then
  cat "$fixture/build-only.log" >&2
  fail 'live build-only lander refused a build-only pin'
fi
grep -Fxq 'zf-pin-dry: both landers accepted pin file set: .zenoforge/build.json' "$fixture/build-only.log" \
  || fail 'build-only control did not inspect the expected file set'

: > "$PIN_DRY_TRACE"
if ! PIN_DRY_REFUSE_LIVE=0 bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" 2037 "$target" "$live" > "$fixture/pass.log" 2>&1; then
  cat "$fixture/pass.log" >&2
  fail 'both landers accepted the pin but the dry run failed'
fi
[[ $(wc -l < "$PIN_DRY_TRACE") == 2 ]] || fail 'successful dry run skipped a lander'

: > "$PIN_DRY_TRACE"
if PIN_DRY_REFUSE_CANDIDATE=1 PIN_DRY_REFUSE_LIVE=0 bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" 2037 "$target" "$live" > "$fixture/candidate-refusal.log" 2>&1; then
  fail 'candidate lander refusal allowed the pin'
fi
grep -Fq 'candidate lander refused' "$fixture/candidate-refusal.log" || fail 'candidate refusal message was lost'

if PIN_DRY_REFUSE_CANDIDATE=1 PIN_DRY_REFUSE_LIVE=1 bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" 2037 "$target" "$live" > "$fixture/both-refused.log" 2>&1; then
  fail 'two lander refusals allowed the pin'
fi
first_refusal=$(grep -m1 'zf-pin-dry: .* lander refused' "$fixture/both-refused.log")
[[ "$first_refusal" == *'live lander refused'* && "$first_refusal" == *'land-direct-main: refusing [skip ci] pin'* ]] \
  || fail 'the live lander message did not lead the refusal'

git -C "$target" checkout -qb target-advance
printf 'new reference\n' >> "$target/tests/pin.test.mjs"
git -C "$target" add tests/pin.test.mjs
git -C "$target" commit -qm 'fixture target advances'
export PIN_DRY_TARGET_NEXT="$(git -C "$target" rev-parse HEAD)" PIN_DRY_TARGET_REMOTE="$fixture/target-origin.git"
git --git-dir="$PIN_DRY_TARGET_REMOTE" fetch -q "$target" "$PIN_DRY_TARGET_NEXT"
git -C "$target" checkout -q main
if PIN_DRY_ADVANCE_TARGET=1 PIN_DRY_REFUSE_LIVE=0 bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" 2037 "$target" "$live" > "$fixture/advanced.log" 2>&1; then
  fail 'target main advanced during the dry run but the pin was accepted'
fi
grep -Fq 'target main changed during the pin dry run' "$fixture/advanced.log" || fail 'target advance was not explained'
printf 'ok - pin dry run checks the prepared commit with both landers\n'
