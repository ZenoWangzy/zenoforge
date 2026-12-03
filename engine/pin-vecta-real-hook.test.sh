#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

repo_root="$MODEL_POLICY_TEST_REPO"
fixture="$test_env_root/pin-real-hook"
engine_repo="$fixture/engine"
state="$fixture/state"
agent="$fixture/agent"
live="$agent/engine-live"
capture_root="$fixture/version"
mkdir -p "$fixture/bin" "$fixture/tmp" "$engine_repo" "$state" "$agent/engine-versions" "$capture_root"
export TMPDIR="$fixture/tmp" PATH="$fixture/bin:$PATH"
test_env_prior_exit=$(trap -p EXIT)
cleanup_fixture() {
  chmod -R u+w "$fixture" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_fixture EXIT
fail() { printf 'pin-vecta-real-hook.test.sh: %s\n' "$*" >&2; exit 1; }

cp -a "$repo_root/engine" "$engine_repo/engine"
mkdir -p "$engine_repo/.agents/skills"
cp -a "$repo_root/.agents/skills/code-review" "$engine_repo/.agents/skills/"
mkdir -p "$engine_repo/.agents/skills/web-advisor-provider"
printf '%s\n' 'name: web-advisor-provider' > "$engine_repo/.agents/skills/web-advisor-provider/SKILL.md"
printf '%s\n' 'module.exports = {}' > "$engine_repo/.agents/skills/web-advisor-provider/ask.cjs"
mkdir -p "$engine_repo/engine/mac-autopilot" "$engine_repo/engine/prompts"
cat > "$engine_repo/engine/mac-autopilot/engine-canary.sh" <<'CANARY'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CANARY_CALLS:?}"
CANARY
chmod +x "$engine_repo/engine/mac-autopilot/engine-canary.sh"
git init -q -b main "$engine_repo"
git -C "$engine_repo" config user.name fixture
git -C "$engine_repo" config user.email fixture@example.invalid
printf '#!/usr/bin/env bash\nexit 97\n' > "$engine_repo/engine/engine-sync.sh"
cp "$repo_root/engine/config.sh" "$engine_repo/engine/"
git -C "$engine_repo" add .
git -C "$engine_repo" commit -qm 'engine baseline'
old_engine=$(git -C "$engine_repo" rev-parse HEAD)
git clone -q --bare "$engine_repo" "$fixture/engine-origin.git"
git -C "$engine_repo" remote add origin "$fixture/engine-origin.git"
git -C "$engine_repo" fetch -q origin main:refs/remotes/origin/main
cp "$repo_root/engine/engine-sync.sh" "$engine_repo/engine/engine-sync.sh"
printf 'candidate triage prompt\n' > "$engine_repo/engine/prompts/triage.md"
git -C "$engine_repo" add engine/engine-sync.sh engine/prompts/triage.md
git -C "$engine_repo" commit -qm candidate
new_engine=$(git -C "$engine_repo" rev-parse HEAD)

mkdir -p "$agent/engine-versions/$old_engine"
git -C "$engine_repo" archive "$old_engine" engine .agents/skills | tar -x -C "$agent/engine-versions/$old_engine"
printf 'zenoforge_sha=%s\nid=%s\n' "$old_engine" "$old_engine" > "$agent/engine-versions/$old_engine/BUILD-INFO"
printf 'supervisor_inbox_append_once() { printf "%%s\\n" "$2" >> "$AGENT_HOME/supervisor-inbox"; }\n' \
  > "$agent/engine-versions/$old_engine/engine/lib.sh"
ln -s "engine-versions/$old_engine/engine" "$live"
printf '%s\n' "$old_engine" > "$state/engine-pin"

cat > "$fixture/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' '[{"workflow_runs":[]}]'
GH
cat > "$fixture/bin/systemd-run" <<'SYSTEMD'
#!/usr/bin/env bash
set -uo pipefail
while (($#)) && [[ "$1" != -- ]]; do shift; done
shift
args=("$@")
rc=0
"${args[@]}" || rc=$?
if [[ ${args[4]:-} == --build && -n ${PIN_CAPTURE_VERSION:-} ]]; then
  version="${args[7]}/${args[5]}"
  mkdir -p "$PIN_CAPTURE_VERSION"
  cp -a -- "$version" "$PIN_CAPTURE_VERSION/"
fi
exit "$rc"
SYSTEMD
chmod +x "$fixture/bin/gh" "$fixture/bin/systemd-run"

output="$fixture/pin.log"
if ! AGENT_HOME="$agent" ZF_STATE_HOME="$state" ZF_LOCAL_CLONE="$engine_repo" GH="$fixture/bin/gh" \
  ZF_REPO_DIR="$fixture/missing-target" ZF_CONFIG_ROOT="$fixture/missing-target/.zenoforge" \
  PIN_CAPTURE_VERSION="$capture_root" \
  bash "$repo_root/tools/pin-vecta.sh" "$new_engine" >"$output" 2>&1; then
  cat "$output" >&2
  fail 'real engine artifact pin preparation failed without target config'
fi

grep -Fq "pin-vecta: prepared pin sha=$new_engine" "$output" || fail 'pin preparation omitted its selected SHA'
[[ ! -e "$fixture/missing-target" ]] || fail 'pin preparation created a target checkout'
[[ "$(cat "$state/engine-pin")" == "$old_engine" ]] || fail 'preparation changed desired pin state without the engine-pin option'
[[ ! -e "$state/engine-pin-configs" ]] || fail 'preparation created target config snapshots'
capture="$capture_root/$new_engine"
[[ -d "$capture/engine" && -f "$capture/BUILD-INFO" ]] || fail 'captured engine artifact is incomplete'
[[ ! -e "$capture/build" && ! -e "$capture/pack" && ! -e "$capture/PACK-FILES" ]] || fail 'engine artifact contains product build files'
[[ -f "$capture/.agents/skills/code-review/SKILL.md" ]] || fail 'engine review skill is missing'
[[ -f "$capture/.agents/skills/web-advisor-provider/ask.cjs" ]] || fail 'engine advisor provider is missing'
grep -Fq "id=$new_engine" "$capture/BUILD-INFO" || fail 'artifact identity does not match selected SHA'

AGENT_HOME="$agent" ZF_STATE_HOME="$state" bash "$repo_root/engine/engine-pin.sh" write "$new_engine"
mkdir -p "$fixture/runtime" "$agent/eval/accepted-old"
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
  env -u ZF_REPO_DIR -u ZF_CONFIG_ROOT -u ZF_PIN_SNAPSHOT \
    AGENT_HOME="$home" ZF_STATE_HOME="$state" ZF_BUILD_ENGINE= ZF_PIN_PATH=1 \
    ZF_LOCAL_CLONE="$engine_repo" CANARY_CALLS="$fixture/canary-calls" \
    MAC_AUTOPILOT_RUNTIME_DIR="$fixture/runtime" ZF_EVAL_GATE="$fixture/gate.sh" GATE_ENGINE="$new_engine" \
    GATE_CALLS="$fixture/gate-calls" GATE_VERDICT="$fixture/verdict" \
    bash "$repo_root/engine/engine-sync.sh" --converge "$home" >"$fixture/converge.log" 2>&1
}
wait_for_report() {
  local home="$1" i
  for i in $(seq 1 100); do
    [[ -s "$home/engine-versions/.eval-on-pin-$new_engine.report.json" ]] && return 0
    sleep 0.1
  done
  cat "$fixture/converge.log" >&2
  fail 'the pin eval did not produce a report'
}
setup_live() {
  local home="$1"
  mkdir -p "$home/engine-versions"
  cp -a "$agent/engine-versions/$old_engine" "$home/engine-versions/"
  ln -s "engine-versions/$old_engine/engine" "$home/engine-live"
}

if run_converge "$agent"; then fail 'pending eval did not hold converge'; fi
[[ "$(readlink -e -- "$live")" == "$agent/engine-versions/$old_engine/engine" ]] || fail 'pending eval flipped engine-live'
wait_for_report "$agent"
run_converge "$agent" || { cat "$fixture/converge.log" >&2; fail 'passing eval did not converge'; }
[[ ! -e "$fixture/missing-target" ]] || fail 'converge created a target checkout'
live_now=$(readlink -e -- "$live")
[[ "$live_now" == "$agent/engine-versions/$new_engine/engine" ]] || fail "engine-live did not flip to the new artifact: $live_now"
[[ "$(jq -r --arg id "$new_engine" '.[$id]' "$agent/engine-versions/.eval-baselines.json")" == "pin-$new_engine" ]] \
  || fail 'passing eval did not record the accepted baseline'
grep -Fq 'record-swap' "$fixture/canary-calls" || fail 'converge did not record the engine swap'

missing_agent="$fixture/agent-missing"
setup_live "$missing_agent"
printf '{"status":"waiting-baseline"}\n' > "$missing_agent/engine-versions/.eval-on-pin-$new_engine.json"
run_converge "$missing_agent" || { cat "$fixture/converge.log" >&2; fail 'missing baseline held the engine pin'; }
[[ "$(readlink -e -- "$missing_agent/engine-live")" == "$missing_agent/engine-versions/$new_engine/engine" ]] \
  || fail 'missing baseline did not flip engine-live'
grep -Fq "EVAL-SKIP engine $new_engine: accepted baseline" "$fixture/runtime/scheduler.log" \
  || fail 'missing baseline did not log EVAL-SKIP'

failed_agent="$fixture/agent-failed"
setup_live "$failed_agent"
mkdir -p "$failed_agent/eval/accepted-old"
printf '{"results":[]}\n' > "$failed_agent/eval/accepted-old/results.json"
printf '{"%s":"accepted-old"}\n' "$old_engine" > "$failed_agent/engine-versions/.eval-baselines.json"
printf 'fail\n' > "$fixture/verdict"
if run_converge "$failed_agent"; then fail 'pending rejection did not hold the engine pin'; fi
wait_for_report "$failed_agent"
if run_converge "$failed_agent"; then fail 'rejected eval did not hold the engine pin'; fi
[[ "$(readlink -e -- "$failed_agent/engine-live")" == "$failed_agent/engine-versions/$old_engine/engine" ]] \
  || fail 'rejected eval flipped engine-live'
[[ -e "$failed_agent/engine-versions/.failed-$new_engine" ]] || fail 'rejected eval did not mark the engine artifact failed'

echo 'pin-vecta-real-hook.test.sh: PASS'
