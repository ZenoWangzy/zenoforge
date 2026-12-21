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
  "$snapshot/skills/synthetic-code-review" "$snapshot/skills/web-advisor-provider" \
  "$agent/engine-versions" "$agent/checkout/scripts"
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
cp "$repo_root/engine/config.sh" "$engine_repo/engine/"
git -C "$engine_repo" add .
git -C "$engine_repo" commit -qm old
old_engine=$(git -C "$engine_repo" rev-parse HEAD)
cp "$repo_root/engine/engine-sync.sh" "$repo_root/engine/pin-build.sh" "$engine_repo/engine/"
mkdir -p "$engine_repo/engine/lib.d" "$engine_repo/engine/mac-autopilot" "$engine_repo/.agents/skills/ask-zeno"
mkdir -p "$engine_repo/engine/eval" "$engine_repo/engine/prompts"
cp "$repo_root/engine/eval/decision-stages.sh" "$engine_repo/engine/eval/"
cp "$repo_root/engine/lib.d/scheduler-log.sh" "$engine_repo/engine/lib.d/"
printf 'candidate triage prompt\n' > "$engine_repo/engine/prompts/triage.md"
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
printf 'synthetic review skill\n' > "$snapshot/skills/synthetic-code-review/SKILL.md"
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
  bash "$repo_root/tools/pin-vecta.sh" "$new_engine" "$fixture/target-not-mounted" >"$output" 2>&1; then
  cat "$output" >&2
  fail 'real snapshot hook pin build failed'
fi

grep -Fq "pin-vecta: selected sha=$new_engine active sha=$old_engine desired sha=$old_engine" "$output" \
  || fail 'pin preparation did not report selected and active full SHAs'
[[ ! -e "$fixture/target-not-mounted" ]] || fail 'pin preparation created a target checkout'
[[ ! -e "$fixture/hook-called" ]] || fail 'the snapshot synthetic-code-review hook was executed'
capture=$(find "$capture_root" -mindepth 1 -maxdepth 1 -type d -print -quit)
[[ -d "$capture/engine" && -s "$capture/PACK-FILES" ]] || fail 'captured version is incomplete'
[[ -f "$capture/.agents/skills/synthetic-code-review/SKILL.md" ]] || fail 'synthetic review skill missing from version'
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
git -C "$engine_repo" checkout -q --detach "$old_engine"
mkdir -p "$fixture/runtime" "$agent/eval/accepted-old"
printf '{"engine":{"eval_on_pin":{"stages":["triage","end-to-end"]}}}\n' > "$fixture/runtime/config.json"
printf '{"results":[]}\n' > "$agent/eval/accepted-old/results.json"
printf '{"%s":"accepted-old"}\n' "$old_engine" > "$agent/engine-versions/.eval-baselines.json"
printf 'pass\n' > "$fixture/verdict"
cat > "$fixture/gate.sh" <<'GATE'
#!/usr/bin/env bash
set -euo pipefail
repo='' sha='' tree='' label='' baseline='' stages='' output=''
while (($#)); do
  case "$1" in
    --repo) repo="$2"; shift 2 ;;
    --sha) sha="$2"; shift 2 ;;
    --tree) tree="$2"; shift 2 ;;
    --label) label="$2"; shift 2 ;;
    --baseline) baseline="$2"; shift 2 ;;
    --stages) stages="$2"; shift 2 ;;
    --output) output="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[[ "$sha" == "$GATE_ENGINE" && "$(git -C "$repo" rev-parse HEAD)" == "$sha" ]]
[[ "$(git -C "$repo" rev-parse "$sha^{tree}")" == "$tree" ]]
[[ "$ZF_REPO_DIR" == "$repo" && "$ZF_ENGINE_DIR" == "$repo/engine" ]]
[[ "$baseline" == accepted-old && "$stages" == triage,end-to-end ]]
printf '%s\n' "$sha" >> "$GATE_CALLS"
if [[ "$(cat "$GATE_VERDICT")" == pass ]]; then
  printf '{"status":"passed","label":"%s","baseline":"%s"}\n' "$label" "$baseline" > "$output"
else
  printf '{"status":"failed","regressions":["triage/rejected"]}\n' > "$output"
fi
GATE
chmod +x "$fixture/gate.sh"

run_converge() {
  local home="$1"
  AGENT_HOME="$home" ZF_STATE_HOME="$state" ZF_ENGINE_PIN_CONFIG_ROOT="$state/engine-pin-configs" ZF_BUILD_ENGINE= \
    ZF_REPO_DIR="$converge_snapshot" ZF_CONFIG_ROOT="$converge_snapshot" ZF_PIN_PATH=1 ZF_PIN_BASE_ENGINE="$new_engine" \
    ZF_LOCAL_CLONE="$engine_repo" HOOK_CALLED="$fixture/hook-called" CANARY_CALLS="$fixture/canary-calls" \
    MAC_AUTOPILOT_RUNTIME_DIR="$fixture/runtime" ZF_EVAL_GATE="$fixture/gate.sh" GATE_ENGINE="$new_engine" \
    GATE_CALLS="$fixture/gate-calls" GATE_VERDICT="$fixture/verdict" \
    bash "$repo_root/engine/engine-sync.sh" --converge "$converge_snapshot" "$home" >"$fixture/converge.log" 2>&1
}

wait_for_report() {
  local home="$1" i
  for i in $(seq 1 100); do
    [[ -s "$home/engine-versions/.eval-on-pin-$version_id.report.json" ]] && return 0
    sleep 0.1
  done
  cat "$fixture/converge.log" >&2
  cat "$home/engine-versions/.eval-on-pin-$version_id.log" >&2 || :
  fail 'the pin eval did not produce a report'
}

setup_live() {
  local home="$1"
  mkdir -p "$home/engine-versions/$old_engine/engine" "$home/checkout/scripts"
  printf 'zenoforge_sha=%s\nid=%s\n' "$old_engine" "$old_engine" > "$home/engine-versions/$old_engine/BUILD-INFO"
  printf 'supervisor_inbox_append_once() { printf "%%s\\n" "$2" >> "$AGENT_HOME/supervisor-inbox"; }\n' \
    > "$home/engine-versions/$old_engine/engine/lib.sh"
  ln -s "engine-versions/$old_engine/engine" "$home/engine-live"
}

if run_converge "$agent"; then fail 'pending eval did not hold converge'; fi
[[ "$(readlink -e -- "$live")" == "$agent/engine-versions/$old_engine/engine" ]] || fail 'pending eval flipped engine-live'
wait_for_report "$agent"
run_converge "$agent" || { cat "$fixture/converge.log" >&2; fail 'passing eval did not converge'; }
[[ ! -e "$fixture/hook-called" ]] || fail 'converge executed the snapshot synthetic-code-review hook'
live_now=$(readlink -e -- "$live")
[[ "$live_now" == "$agent/engine-versions/${new_engine:0:12}-"*/engine ]] || fail "engine-live did not flip to the new version: $live_now"
[[ "$(jq -r --arg id "$version_id" '.[$id]' "$agent/engine-versions/.eval-baselines.json")" == "pin-$version_id" ]] \
  || fail 'passing eval did not record the accepted baseline'
grep -Fq 'record-swap' "$fixture/canary-calls" || fail 'converge did not record the swap for the canary'

missing_agent="$fixture/agent-missing"
setup_live "$missing_agent"
printf '{"status":"waiting-baseline"}\n' > "$missing_agent/engine-versions/.eval-on-pin-$version_id.json"
run_converge "$missing_agent" || { cat "$fixture/converge.log" >&2; fail 'missing baseline held the pin'; }
[[ "$(readlink -e -- "$missing_agent/engine-live")" == "$missing_agent/engine-versions/$version_id/engine" ]] \
  || fail 'missing baseline did not flip engine-live'
grep -Fq "EVAL-SKIP engine $version_id: accepted baseline" "$fixture/runtime/scheduler.log" \
  || fail 'missing baseline did not log EVAL-SKIP'

failed_agent="$fixture/agent-failed"
setup_live "$failed_agent"
mkdir -p "$failed_agent/eval/accepted-old"
printf '{"results":[]}\n' > "$failed_agent/eval/accepted-old/results.json"
printf '{"%s":"accepted-old"}\n' "$old_engine" > "$failed_agent/engine-versions/.eval-baselines.json"
printf 'fail\n' > "$fixture/verdict"
if run_converge "$failed_agent"; then fail 'pending rejection did not hold converge'; fi
wait_for_report "$failed_agent"
if run_converge "$failed_agent"; then fail 'rejected eval did not hold converge'; fi
[[ "$(readlink -e -- "$failed_agent/engine-live")" == "$failed_agent/engine-versions/$old_engine/engine" ]] \
  || fail 'rejected eval flipped engine-live'
[[ -e "$failed_agent/engine-versions/.failed-$version_id" ]] || fail 'rejected eval did not mark the version id'
if ! AGENT_HOME="$agent" ZF_STATE_HOME="$state" ZF_ENGINE_PIN_CONFIG_ROOT="$state/engine-pin-configs" ZF_BUILD_ENGINE= \
  ZF_REPO_DIR="$converge_snapshot" ZF_CONFIG_ROOT="$converge_snapshot" ZF_PIN_PATH=1 ZF_PIN_BASE_ENGINE="$old_engine" \
  ZF_LOCAL_CLONE="$engine_repo" HOOK_CALLED="$fixture/hook-called" CANARY_CALLS="$fixture/canary-calls" \
  bash "$repo_root/engine/engine-sync.sh" --converge "$converge_snapshot" "$agent" >"$fixture/converge.log" 2>&1; then
  cat "$fixture/converge.log" >&2
  fail 'converge from a non-git pin snapshot failed'
fi
[[ ! -e "$fixture/hook-called" ]] || fail 'converge executed the snapshot synthetic-code-review hook'
live_now=$(readlink -e -- "$live")
[[ "$live_now" == "$agent/engine-versions/${new_engine:0:12}-"*/engine ]] || fail "engine-live did not flip to the new version: $live_now"
grep -Fq 'record-swap' "$fixture/canary-calls" || fail 'converge did not record the swap for the canary'
printf 'pin-vecta-real-hook.test.sh: PASS\n'
