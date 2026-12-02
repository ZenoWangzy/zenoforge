#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

repo_root="$MODEL_POLICY_TEST_REPO"
fixture="$test_env_root/pin-real-hook"
engine_repo="$fixture/engine"
snapshot="$fixture/snapshot"
state="$fixture/state"
agent="$fixture/agent"
live="$agent/engine-live"
capture_root="$fixture/version"
mkdir -p "$fixture/bin" "$fixture/tmp" "$engine_repo/engine" "$snapshot/build/pack/scripts/agent" \
  "$snapshot/skills/vecta-code-review" "$snapshot/skills/web-advisor-provider" \
  "$agent/engine-versions"
export TMPDIR="$fixture/tmp" PATH="$fixture/bin:$PATH"

cleanup_fixture() {
  chmod -R u+w "$fixture" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_fixture EXIT

fail() { printf 'pin-vecta-real-hook.test.sh: %s\n' "$*" >&2; exit 1; }

git init -q -b main "$engine_repo"
git -C "$engine_repo" config user.name fixture
git -C "$engine_repo" config user.email fixture@example.invalid
printf '#!/usr/bin/env bash\nexit 97\n' > "$engine_repo/engine/engine-sync.sh"
git -C "$engine_repo" add .
git -C "$engine_repo" commit -qm old
old_engine=$(git -C "$engine_repo" rev-parse HEAD)
cp "$repo_root/engine/engine-sync.sh" "$repo_root/engine/pin-build.sh" "$engine_repo/engine/"
mkdir -p "$engine_repo/engine/mac-autopilot" "$engine_repo/.agents/skills/ask-zeno"
printf 'router\n' > "$engine_repo/.agents/skills/ask-zeno/SKILL.md"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "${CANARY_CALLS:?}"\n' > "$engine_repo/engine/mac-autopilot/engine-canary.sh"
chmod +x "$engine_repo/engine/engine-sync.sh" "$engine_repo/engine/pin-build.sh" "$engine_repo/engine/mac-autopilot/engine-canary.sh"
git -C "$engine_repo" add .
git -C "$engine_repo" commit -qm candidate
new_engine=$(git -C "$engine_repo" rev-parse HEAD)

printf '{\"hook\":\".zenoforge/build/engine-sync.sh\",\"engine\":\"%s\"}\n' "$old_engine" > "$snapshot/build.json"
cat > "$snapshot/build/engine-sync.sh" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
hook_called=${HOOK_CALLED:?}
printf '%s\n' called > "$hook_called"
PACK_DIR=${ZF_TARGET_CHECKOUT:-$(cd -- "$(dirname -- "$0")/../.." && pwd -P)}
case "${1:-}" in
  --build) git -C "$PACK_DIR" rev-parse "$3^{commit}" >/dev/null ;;
  --check) [[ -f "$2/BUILD-INFO" ]] ;;
  --preflight) git -C "$PACK_DIR" show "$3:.zenoforge/build.json" >/dev/null ;;
  *) exit 2 ;;
esac
HOOK
chmod +x "$snapshot/build/engine-sync.sh"
printf 'printf pack\n' > "$snapshot/build/pack/scripts/agent/pack.sh"
printf '# Layout\nZF_HOME="%s/zf-home"\n# Identity and host literals\nZF_SECRET_NAME="x"\n' "$HOME" > "$snapshot/build/engine.env.flip"
printf 'KEEP-DEPLOY\tLEGACY_HOME\tZF_HOME\n' > "$snapshot/build/runtime-deploy-identities.tsv"
printf 'review skill\n' > "$snapshot/skills/vecta-code-review/SKILL.md"
printf 'advisor skill\n' > "$snapshot/skills/web-advisor-provider/SKILL.md"
printf 'module.exports = {};\n' > "$snapshot/skills/web-advisor-provider/ask.cjs"

mkdir -p "$state/engine-pin-configs/$old_engine"
cp -a "$snapshot/." "$state/engine-pin-configs/$old_engine/"
printf '%s\n' "$old_engine" > "$state/engine-pin"
mkdir -p "$agent/engine-versions/$old_engine/engine"
printf 'zenoforge_sha=%s\nid=%s\n' "$old_engine" "$old_engine" > "$agent/engine-versions/$old_engine/BUILD-INFO"
ln -s "engine-versions/$old_engine/engine" "$live"
cat > "$live/engine-sync.sh" <<'LIVE'
#!/usr/bin/env bash
set -euo pipefail
[[ "${ZF_PIN_PATH:-}" != 1 ]] || exit 97
exit 97
LIVE
chmod +x "$live/engine-sync.sh"

cat > "$fixture/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' '[{"workflow_runs":[]}]'
GH
chmod +x "$fixture/bin/gh"
cat > "$fixture/bin/systemd-run" <<'SYSTEMD'
#!/usr/bin/env bash
set -euo pipefail
while (($#)) && [[ "$1" != -- ]]; do shift; done
shift
if [[ ${1:-} == timeout ]]; then shift 2; fi
"$@"
rc=$?
if [[ ${2:-} == --build && -n ${PIN_CAPTURE_VERSION:-} ]]; then
  out=${6:-}
  version=$(find "$out" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -print -quit)
  if [[ -n "$version" ]]; then
    mkdir -p "$PIN_CAPTURE_VERSION"
    cp -a "$version" "$PIN_CAPTURE_VERSION/"
  fi
fi
exit "$rc"
SYSTEMD
chmod +x "$fixture/bin/systemd-run"

output="$fixture/pin.log"
if ! AGENT_HOME="$agent" ZF_STATE_HOME="$state" ZF_ENGINE_PIN_CONFIG_ROOT="$state/engine-pin-configs" \
  ZF_ENGINE_SYNC="$live/engine-sync.sh" ZF_LOCAL_CLONE="$engine_repo" GH="$fixture/bin/gh" \
  HOOK_CALLED="$fixture/hook-called" PIN_CAPTURE_VERSION="$capture_root" \
  bash "$repo_root/tools/pin-vecta.sh" "$new_engine" "$snapshot" >"$output" 2>&1; then
  cat "$output" >&2
  fail 'real snapshot hook pin build failed'
fi

grep -Fq 'pin-vecta: prepared pin sha=' "$output" || fail 'pin preparation did not report the prepared SHA'
[[ ! -e "$fixture/hook-called" ]] || fail 'the snapshot VectA hook was executed'
capture=$(find "$capture_root" -mindepth 1 -maxdepth 1 -type d -print -quit)
[[ -d "$capture/engine" && -s "$capture/PACK-FILES" ]] || fail 'captured version is incomplete'
[[ -f "$capture/.agents/skills/vecta-code-review/SKILL.md" ]] || fail 'review skill missing from version'
[[ -f "$capture/.agents/skills/web-advisor-provider/SKILL.md" ]] || fail 'advisor skill missing from version'
[[ -f "$capture/.agents/skills/web-advisor-provider/ask.cjs" ]] || fail 'advisor provider missing from version'
version_id=$(basename "$capture")
[[ "$version_id" =~ ^[0-9a-f]{12}-[0-9a-f]{12}-[0-9a-f]{12}-[0-9a-f]{12}$ ]] || fail "unexpected version id: $version_id"
grep -Fq "id=$version_id" "$capture/BUILD-INFO" || fail 'BUILD-INFO id does not match version directory'
grep -Fq $'scripts/agent/pack.sh\tpack.sh' "$capture/PACK-FILES" || fail 'pack mapping is missing'
[[ -f "$capture/.agents/skills/ask-zeno/SKILL.md" ]] || fail 'engine skills at the pinned SHA are missing from version'
grep -Fqx 'export LEGACY_HOME="${LEGACY_HOME:-$HOME/zf-home}"' "$capture/engine/deploy.env" || fail 'deploy.env does not carry the layout from engine.env.flip'
! grep -Fq ZF_SECRET_NAME "$capture/engine/deploy.env" || fail 'deploy.env carries an identity literal'

converge_snapshot="$state/engine-pin-configs/$new_engine"
mkdir -p "$converge_snapshot"
cp -a "$snapshot/." "$converge_snapshot/"
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$new_engine" > "$converge_snapshot/build.json"
printf '%s\n' "$new_engine" > "$state/engine-pin"
if ! AGENT_HOME="$agent" ZF_STATE_HOME="$state" ZF_ENGINE_PIN_CONFIG_ROOT="$state/engine-pin-configs" ZF_BUILD_ENGINE= \
  ZF_REPO_DIR="$converge_snapshot" ZF_CONFIG_ROOT="$converge_snapshot" ZF_PIN_PATH=1 ZF_PIN_BASE_ENGINE="$old_engine" \
  ZF_LOCAL_CLONE="$engine_repo" HOOK_CALLED="$fixture/hook-called" CANARY_CALLS="$fixture/canary-calls" \
  bash "$repo_root/engine/engine-sync.sh" --converge "$converge_snapshot" "$agent" >"$fixture/converge.log" 2>&1; then
  cat "$fixture/converge.log" >&2
  fail 'converge from a non-git pin snapshot failed'
fi
[[ ! -e "$fixture/hook-called" ]] || fail 'converge executed the snapshot VectA hook'
live_now=$(readlink -e -- "$live")
[[ "$live_now" == "$agent/engine-versions/${new_engine:0:12}-"*/engine ]] || fail "engine-live did not flip to the new version: $live_now"
grep -Fq 'record-swap' "$fixture/canary-calls" || fail 'converge did not record the swap for the canary'
printf 'pin-vecta-real-hook.test.sh: PASS\n'
