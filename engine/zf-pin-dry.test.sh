#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

repo_root="$MODEL_POLICY_TEST_REPO"
fixture="$test_env_root/pin-dry"
engine_repo="$fixture/engine"
target="$fixture/target"
live="$fixture/live"
state="$fixture/state"
mkdir -p "$fixture/bin" "$live" "$engine_repo/engine/mac-autopilot" "$engine_repo/tools"
export GIT_AUTHOR_NAME='pin dry fixture' GIT_AUTHOR_EMAIL='pin-dry@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export PATH="$fixture/bin:$PATH" GH="$fixture/bin/gh" AGENT_HOME="$fixture/agent-home"
mkdir -p "$AGENT_HOME" && printf 'ZF_CI_SUITES_LANE=fixture\n' > "$AGENT_HOME/engine.env"
fail() { printf 'zf-pin-dry.test.sh: %s\n' "$*" >&2; exit 1; }
git_manifest() {
  find "$1/.git" -printf '%y %p %s %T@\n' | LC_ALL=C sort
  find "$1/.git" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
}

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
[[ "${1:-}" == --preflight ]]
grep -qx 'ZF_CI_SUITES_LANE=fixture' "$AGENT_HOME/engine.env" || { echo 'preflight: Missing target configuration: CI_SUITES_LANE' >&2; exit 1; }
[[ "${PIN_DRY_NO_CONFIG_CHANGE:-0}" == 1 ]] && exit 0
if [[ -n "${3:-}" ]] && grep -q '^mac-autopilot/health-standards.json' "$3"; then exit 0; fi
hash=$(sha256sum "$2/engine/mac-autopilot/health-standards.json")
printf 'resolved-config-check: CHANGED mac-autopilot/health-standards.json: live engine old -> new engine new %s\n' "${hash:0:12}" >&2
exit 1
PREFLIGHT
    ;;
  --check) exit 0 ;;
  *) exit 2 ;;
esac
SH
chmod +x "$fixture/bin/systemd-run" "$fixture/bin/gh" "$live/engine-sync.sh"
cp "$repo_root/tools/pin-vecta.sh" "$engine_repo/tools/pin-vecta.sh"
cp "$repo_root/engine/engine-pin.sh" "$engine_repo/engine/engine-pin.sh"
printf '{"value":"old"}\n' > "$engine_repo/engine/mac-autopilot/health-standards.json"
git init -q -b main "$engine_repo"
git -C "$engine_repo" add .
git -C "$engine_repo" commit -qm 'fixture engine base'
old_engine=$(git -C "$engine_repo" rev-parse HEAD)
printf 'zenoforge_sha=%s\n' "$old_engine" > "$fixture/BUILD-INFO"
git clone -q --bare "$engine_repo" "$fixture/engine-origin.git"
git -C "$engine_repo" remote add origin "$fixture/engine-origin.git"
git -C "$engine_repo" fetch -q origin main:refs/remotes/origin/main
git -C "$engine_repo" checkout -qb candidate
printf '{"value":"new"}\n' > "$engine_repo/engine/mac-autopilot/health-standards.json"
git -C "$engine_repo" add engine/mac-autopilot/health-standards.json
git -C "$engine_repo" commit -qm 'fixture resolved config change'
head=$(git -C "$engine_repo" rev-parse HEAD)
git -C "$engine_repo" push -q origin candidate

git init -q -b main "$target"
mkdir -p "$target/.zenoforge/build"
printf '{"engine":"%s","hook":".zenoforge/build/engine-sync.sh"}\n' "$old_engine" > "$target/.zenoforge/build.json"
printf 'exit 0\n' > "$target/.zenoforge/build/engine-sync.sh"
git -C "$target" add .
git -C "$target" commit -qm 'fixture target base'
mkdir -p "$state/engine-pin-configs/$old_engine"
cp -a "$target/.zenoforge/." "$state/engine-pin-configs/$old_engine/"
printf '%s\n' "$old_engine" > "$state/engine-pin"

target_manifest=$(git_manifest "$target")
mv "$target" "$fixture/target-hidden"
if ! ZF_PIN_DRY_SOURCE_STATE="$state" bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" 2037 "$target" "$live" > "$fixture/pass.log" 2>&1; then
  cat "$fixture/pass.log" >&2
  fail 'pin dry run failed without a target checkout'
fi
mv "$fixture/target-hidden" "$target"
grep -Fq '.zenoforge/build.json' "$fixture/pass.log" || fail 'pin dry output omitted the pin manifest'
grep -Fq '.zenoforge/build/intended-changes.tsv' "$fixture/pass.log" || fail 'pin dry output omitted intended changes'
[[ "$(git_manifest "$target")" == "$target_manifest" ]] || fail 'pin dry run changed the target Git files'

: > "$fixture/pass.log"
if ! PIN_DRY_NO_CONFIG_CHANGE=1 ZF_PIN_DRY_SOURCE_STATE="$state" bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" 2037 "$fixture/missing-target" "$live" > "$fixture/build-only.log" 2>&1; then
  cat "$fixture/build-only.log" >&2
  fail 'build-only pin dry run failed without a target checkout'
fi
grep -Fq '.zenoforge/build.json' "$fixture/build-only.log" || fail 'build-only output omitted the pin manifest'

printf 'ok - pin dry preparation uses Zenoforge state without touching a target\n'
