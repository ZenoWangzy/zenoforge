#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
cleanup_engine_sync_test() {
  chmod -R u+w -- "$test_env_root" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_engine_sync_test EXIT
rollback_agent="$test_env_root/rollback-host"
rollback_versions="$rollback_agent/engine-versions"
rollback_old_sha=$(printf 'a%.0s' {1..40})
rollback_selected_sha=$(printf 'b%.0s' {1..40})
rollback_missing_sha=$(printf 'c%.0s' {1..40})
rollback_invalid_sha=$(printf 'd%.0s' {1..40})
rollback_old_id="${rollback_old_sha:0:12}-old"
rollback_selected_id="${rollback_selected_sha:0:12}-selected"
rollback_invalid_id="${rollback_invalid_sha:0:12}-invalid"
rollback_make_artifact() {
  local id="$1" sha="$2" valid="${3:-1}" version="$rollback_versions/$1"
  mkdir -p "$version/engine" "$version/.agents/skills/test-code-review" \
    "$version/.agents/skills/web-advisor-provider"
  printf 'true\n' > "$version/engine/engine-sync.sh"
  printf 'id=%s\nzenoforge_sha=%s\n' "$id" "$sha" > "$version/BUILD-INFO"
  if [[ "$valid" == 1 ]]; then
    : > "$version/PACK-FILES"
    printf 'skill\n' > "$version/.agents/skills/test-code-review/SKILL.md"
    printf 'skill\n' > "$version/.agents/skills/web-advisor-provider/SKILL.md"
    printf 'process.exit(0)\n' > "$version/.agents/skills/web-advisor-provider/ask.cjs"
  fi
  chmod -R a-w "$version"
}
rollback_make_artifact "$rollback_old_id" "$rollback_old_sha"
rollback_make_artifact "$rollback_selected_id" "$rollback_selected_sha"
mkdir -p "$rollback_agent"
ln -s "engine-versions/$rollback_old_id/engine" "$rollback_agent/engine-live"
rollback_output=$(env -i PATH="$PATH" HOME="$test_env_root/rollback-home" AGENT_HOME="$rollback_agent" \
  "$here/engine-sync.sh" --rollback "$rollback_selected_sha" 2>&1)
[[ "$(readlink -e "$rollback_agent/engine-live")" == "$rollback_versions/$rollback_selected_id/engine" ]] \
  || { echo 'FAIL: rollback did not switch engine-live to the selected artifact' >&2; exit 1; }
[[ "$rollback_output" == *"old_sha=$rollback_old_sha"* && "$rollback_output" == *"selected_sha=$rollback_selected_sha"* ]] \
  || { printf 'FAIL: rollback did not report both SHAs: %s\n' "$rollback_output" >&2; exit 1; }
jq -e -s --arg old "$rollback_old_sha" --arg selected "$rollback_selected_sha" \
  'any(.[]; .old_sha == $old and .selected_sha == $selected)' "$rollback_versions/.swap-history.jsonl" >/dev/null \
  || { echo 'FAIL: rollback did not record both SHAs in swap history' >&2; exit 1; }
rollback_factory_host="$test_env_root/rollback-factory-host"
rollback_factory_state="$test_env_root/rollback-factory-state"
mkdir -p "$rollback_factory_host" "$rollback_factory_state/engine-versions"
cp -a "$rollback_versions/$rollback_old_id" "$rollback_versions/$rollback_selected_id" \
  "$rollback_factory_state/engine-versions/"
ln -s "engine-versions/$rollback_old_id/engine" "$rollback_factory_state/engine-live"
jq -n --arg state "$rollback_factory_state" --arg control "$rollback_factory_state/PAUSE" \
  '{schema_version:1,factories:[{name:"rollback",target_repository:"owner/unmounted-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"stable",state_root:$state,control_record:$control}]}' \
  > "$rollback_factory_host/factories.json"
rollback_factory_output=$(env -i PATH="$PATH" HOME="$test_env_root/rollback-factory-home" \
  AGENT_HOME="$rollback_factory_host" ZF_FACTORY_CONFIG_FILE="$rollback_factory_host/factories.json" \
  ZF_FACTORY_NAME=rollback ZF_HOST_ID=host-one \
  "$here/engine-sync.sh" --rollback "$rollback_selected_sha" 2>&1)
[[ "$(readlink -e "$rollback_factory_state/engine-live")" == \
  "$rollback_factory_state/engine-versions/$rollback_selected_id/engine" ]] \
  || { echo 'FAIL: rollback did not use the selected factory host state without a target checkout' >&2; exit 1; }
[[ ! -e "$rollback_factory_host/engine-live" ]] \
  || { echo 'FAIL: rollback changed host-level state instead of the selected factory state' >&2; exit 1; }
if rollback_output=$(env -i PATH="$PATH" HOME="$test_env_root/rollback-home" AGENT_HOME="$rollback_agent" \
  "$here/engine-sync.sh" --rollback "$rollback_missing_sha" 2>&1); then
  echo 'FAIL: rollback accepted a missing release artifact' >&2
  exit 1
fi
[[ "$rollback_output" == *'no immutable engine release artifact'* ]] \
  || { printf 'FAIL: missing artifact refusal had no reason: %s\n' "$rollback_output" >&2; exit 1; }
[[ "$(readlink -e "$rollback_agent/engine-live")" == "$rollback_versions/$rollback_selected_id/engine" ]] \
  || { echo 'FAIL: missing artifact changed engine-live' >&2; exit 1; }
rollback_make_artifact "$rollback_invalid_id" "$rollback_invalid_sha" 0
if rollback_output=$(env -i PATH="$PATH" HOME="$test_env_root/rollback-home" AGENT_HOME="$rollback_agent" \
  "$here/engine-sync.sh" --rollback "$rollback_invalid_sha" 2>&1); then
  echo 'FAIL: rollback accepted an invalid release artifact' >&2
  exit 1
fi
[[ "$rollback_output" == *'verification failed'* ]] \
  || { printf 'FAIL: invalid artifact refusal had no reason: %s\n' "$rollback_output" >&2; exit 1; }
[[ "$(readlink -e "$rollback_agent/engine-live")" == "$rollback_versions/$rollback_selected_id/engine" ]] \
  || { echo 'FAIL: invalid artifact changed engine-live' >&2; exit 1; }
grep -Fq 'diff --no-renames --name-only' "$here/engine-sync.sh" \
  || { echo 'FAIL: engine pin diff can omit a renamed source path' >&2; exit 1; }
target=$test_env_root/target
engine_sha=$(printf 'a%.0s' {1..40})
candidate_sha=$(printf 'c%.0s' {1..40})
mkdir -p "$target/.zenoforge" "$target/bin"
printf '{"hook":"bin/build", "engine":"%s"}\n' "$engine_sha" > "$target/.zenoforge/build.json"
cat > "$target/bin/build" <<'HOOK'
#!/usr/bin/env bash
printf '%s\n' "$ZF_BUILD_ENGINE" "${ZF_ENGINE_SELECTION:-}" "$@" >> "${SYNC_CALLS:?}"
printf '%s\n' "$ZF_BUILD_ENGINE" "${ZF_ENGINE_SELECTION:-}" "$@"
HOOK
chmod +x "$target/bin/build"
export SYNC_CALLS="$test_env_root/sync.calls"
: > "$SYNC_CALLS"
for mode in --build --check --converge; do
  result=$(ZF_REPO_DIR="$target" "$here/engine-sync.sh" "$mode" 'argument with spaces')
  [[ $result == "$(printf '%s\n%s\n%s\nargument with spaces' "$engine_sha" "$engine_sha" "$mode")" ]]
done
channel_store="$test_env_root/channel-store.git"
channel_sha=$(printf '5%.0s' {1..40})
git init --bare -q "$channel_store"
ZF_ENGINE_CHANNEL_REMOTE="$channel_store" bash "$here/release/channel.sh" init \
  "$channel_sha" "$channel_sha" 'initialize engine sync fixture'
result=$(AGENT_HOME="$test_env_root/channel-agent" ZF_STATE_HOME="$test_env_root/channel-state" \
  ZF_BUILD_ENGINE= ZF_ENGINE_CHANNEL=stable ZF_ENGINE_CHANNEL_REMOTE="$channel_store" ZF_REPO_DIR="$target" \
  "$here/engine-sync.sh" --build)
[[ "$result" == "$(printf '%s\nstable\n--build' "$channel_sha")" ]]
fixed_sha=$(printf '6%.0s' {1..40})
result=$(AGENT_HOME="$test_env_root/channel-agent" ZF_STATE_HOME="$test_env_root/channel-state" \
  ZF_BUILD_ENGINE="$fixed_sha" ZF_ENGINE_CHANNEL=stable ZF_ENGINE_SELECTION=stable ZF_ENGINE_CHANNEL_REMOTE="$channel_store" \
  ZF_REPO_DIR="$target" "$here/engine-sync.sh" --build)
[[ "$result" == "$(printf '%s\nstable\n--build' "$fixed_sha")" ]]
before_invalid_calls=$(cat "$SYNC_CALLS")
if AGENT_HOME="$test_env_root/channel-agent" ZF_STATE_HOME="$test_env_root/channel-state" \
  ZF_BUILD_ENGINE=preview ZF_ENGINE_CHANNEL_REMOTE="$channel_store" ZF_REPO_DIR="$target" \
  "$here/engine-sync.sh" --build >/dev/null 2>&1; then
  echo 'FAIL: engine sync accepted an unknown engine selector' >&2
  exit 1
fi
[[ "$(cat "$SYNC_CALLS")" == "$before_invalid_calls" ]]
if AGENT_HOME="$test_env_root/channel-agent" ZF_STATE_HOME="$test_env_root/channel-state" \
  ZF_ENGINE_CHANNEL=preview ZF_ENGINE_CHANNEL_REMOTE="$channel_store" ZF_REPO_DIR="$target" \
  "$here/engine-sync.sh" --build >/dev/null 2>&1; then
  echo 'FAIL: engine sync accepted an unknown channel' >&2
  exit 1
fi
pin_agent="$test_env_root/pin-agent"
pin_old=$(printf '1%.0s' {1..40})
pin_next=$(printf '2%.0s' {1..40})
pin_state="$pin_agent/state"
pin_config="$pin_state/engine-pin-configs/$pin_next"
mkdir -p "$pin_agent/engine-versions/$pin_old/engine" "$pin_agent/engine-versions/$pin_next/engine" "$pin_config/build"
printf 'zenoforge_sha=%s\n' "$pin_old" > "$pin_agent/engine-versions/$pin_old/BUILD-INFO"
printf 'zenoforge_sha=%s\n' "$pin_next" > "$pin_agent/engine-versions/$pin_next/BUILD-INFO"
ln -s "engine-versions/$pin_old/engine" "$pin_agent/engine-live"
printf '%s\n' "$pin_next" > "$pin_state/engine-pin"
printf '{"hook":".zenoforge/build/engine-sync.sh","engine":"%s"}\n' "$pin_next" > "$pin_config/build.json"
cat > "$pin_config/build/engine-sync.sh" <<'HOOK'
#!/usr/bin/env bash
printf '%s|%s\n' "$ZF_BUILD_ENGINE" "$ZF_CONFIG_ROOT"
HOOK
chmod +x "$pin_config/build/engine-sync.sh"
mv -- "$target" "$test_env_root/target-hidden"
result=$(AGENT_HOME="$pin_agent" ZF_STATE_HOME="$pin_state" ZF_REPO_DIR="$pin_config" ZF_CONFIG_ROOT="$pin_config" \
  ZF_PIN_PATH=1 "$here/engine-sync.sh" --converge 2>&1 || true)
mv -- "$test_env_root/target-hidden" "$target"
[[ "$result" != *"$pin_next|$pin_config"* ]]
explicit_config="$test_env_root/explicit-pin-config"
mkdir -p "$explicit_config"
printf '{"hook":"bin/build","engine":"%s"}\n' "$pin_old" > "$explicit_config/build.json"
result=$(AGENT_HOME="$pin_agent" ZF_STATE_HOME="$pin_state" ZF_CONFIG_ROOT="$explicit_config" ZF_REPO_DIR="$target" \
  "$here/engine-sync.sh" --converge)
[[ "$result" == "$(printf '%s\n%s\n--converge' "$pin_next" "$pin_next")" ]]
stage_root="$test_env_root/stage-leak"
mkdir -p "$stage_root/target/.zenoforge" "$stage_root/target/bin" "$stage_root/agent/engine-versions/live/engine" \
  "$stage_root/agent/engine-versions/.build.earlier"
ln -s "engine-versions/live/engine" "$stage_root/agent/engine-live"
printf '{"hook":"bin/build","engine":"%s"}\n' "$pin_next" > "$stage_root/target/.zenoforge/build.json"
printf '#!/usr/bin/env bash\nmktemp -d "$AGENT_HOME/engine-versions/.build.XXXXXX" >/dev/null\nexit 1\n' > "$stage_root/target/bin/build"
chmod +x "$stage_root/target/bin/build"
if AGENT_HOME="$stage_root/agent" ZF_STATE_HOME="$stage_root/state" ZF_REPO_DIR="$stage_root/target" \
  ZF_CONFIG_ROOT="$stage_root/target/.zenoforge" "$here/engine-sync.sh" --converge >/dev/null 2>&1; then
  echo 'FAIL: converge hid the failed hook status' >&2; exit 1
fi
[[ "$(find "$stage_root/agent/engine-versions" -maxdepth 1 -name '.build.*' | wc -l | tr -d '[:space:]')" == 1 \
  && -d "$stage_root/agent/engine-versions/.build.earlier" ]] \
  || { echo 'FAIL: failed hook build left its .build.* staging dir' >&2; exit 1; }
build_stage_root="$test_env_root/build-stage-leak"
build_stage_versions="$build_stage_root/custom-out"
mkdir -p "$build_stage_root/target/.zenoforge" "$build_stage_root/target/bin" "$build_stage_root/agent" \
  "$build_stage_versions/.build.earlier"
printf '{"hook":"bin/build","engine":"%s"}\n' "$pin_next" > "$build_stage_root/target/.zenoforge/build.json"
cat > "$build_stage_root/target/bin/build" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
stage="$(mktemp -d "${5:?}/.build.XXXXXX")"
printf '%s\n' "$STAGING_OUTCOME" > "$stage/output"
printf '%s\n' "$stage"
[[ "$STAGING_OUTCOME" != fail ]] || exit 1
HOOK
chmod +x "$build_stage_root/target/bin/build"
build_stage_failure_status=0
if STAGING_OUTCOME=fail AGENT_HOME="$build_stage_root/agent" ZF_STATE_HOME="$build_stage_root/state" \
  ZF_REPO_DIR="$build_stage_root/target" ZF_CONFIG_ROOT="$build_stage_root/target/.zenoforge" \
  "$here/engine-sync.sh" --build "$pin_next" "$pin_next" --out "$build_stage_versions" \
  > "$build_stage_root/failure.log" 2>&1; then
  echo 'FAIL: --build hid the failed hook status' >&2; exit 1
else
  build_stage_failure_status=$?
fi
[[ "$build_stage_failure_status" == 1 ]] || { echo "FAIL: --build returned $build_stage_failure_status after hook failure" >&2; exit 1; }
build_stage_dirs=("$build_stage_versions"/.build.*)
[[ "${#build_stage_dirs[@]}" == 1 && "${build_stage_dirs[0]}" == "$build_stage_versions/.build.earlier" ]] \
  || { echo 'FAIL: failed --build hook left new staging or removed pre-existing staging' >&2; exit 1; }
build_race_root="$test_env_root/build-stage-race"
build_race_out="$build_race_root/out"
mkdir -p "$build_race_root/target/.zenoforge" "$build_race_root/target/bin" "$build_race_root/agent" "$build_race_out"
printf '{"hook":"bin/build","engine":"%s"}\n' "$pin_next" > "$build_race_root/target/.zenoforge/build.json"
cat > "$build_race_root/target/bin/build" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
case "$RACE_CALL" in
  first)
    mkdir -p "$RACE_OUT/.build.first"
    : > "$RACE_FIRST_STARTED"
    while [[ ! -e "$RACE_SECOND_CREATED" && ! -e "$RACE_FIRST_RELEASE" ]]; do sleep 0.01; done
    exit 23
    ;;
  second)
    mkdir -p "$RACE_OUT/.build.second"
    : > "$RACE_SECOND_CREATED"
    ;;
  *) exit 2 ;;
esac
HOOK
chmod +x "$build_race_root/target/bin/build"
build_race_first_started="$build_race_root/first-started"
build_race_second_created="$build_race_root/second-created"
build_race_first_release="$build_race_root/first-release"
RACE_CALL=first RACE_OUT="$build_race_out" RACE_FIRST_STARTED="$build_race_first_started" \
  RACE_SECOND_CREATED="$build_race_second_created" RACE_FIRST_RELEASE="$build_race_first_release" \
  AGENT_HOME="$build_race_root/agent" ZF_STATE_HOME="$build_race_root/state" \
  ZF_REPO_DIR="$build_race_root/target" ZF_CONFIG_ROOT="$build_race_root/target/.zenoforge" \
  "$here/engine-sync.sh" --build "$pin_next" "$pin_next" --out "$build_race_out" \
  > "$build_race_root/first.log" 2>&1 &
build_race_first_pid=$!
for _ in $(seq 1 500); do [[ -e "$build_race_first_started" ]] && break; sleep 0.01; done
if [[ ! -e "$build_race_first_started" ]]; then
  touch "$build_race_first_release"
  wait "$build_race_first_pid" 2>/dev/null || :
  echo 'FAIL: first racing build hook did not start' >&2
  exit 1
fi
RACE_CALL=second RACE_OUT="$build_race_out" RACE_FIRST_STARTED="$build_race_first_started" \
  RACE_SECOND_CREATED="$build_race_second_created" RACE_FIRST_RELEASE="$build_race_first_release" \
  AGENT_HOME="$build_race_root/agent" ZF_STATE_HOME="$build_race_root/state" \
  ZF_REPO_DIR="$build_race_root/target" ZF_CONFIG_ROOT="$build_race_root/target/.zenoforge" \
  "$here/engine-sync.sh" --build "$pin_next" "$pin_next" --out "$build_race_out" \
  > "$build_race_root/second.log" 2>&1 &
build_race_second_pid=$!
for _ in $(seq 1 200); do [[ -e "$build_race_second_created" ]] && break; sleep 0.01; done
[[ -e "$build_race_second_created" ]] || touch "$build_race_first_release"
build_race_first_status=0
if wait "$build_race_first_pid"; then build_race_first_status=0; else build_race_first_status=$?; fi
build_race_second_status=0
if wait "$build_race_second_pid"; then build_race_second_status=0; else build_race_second_status=$?; fi
[[ "$build_race_first_status" == 23 ]] \
  || { echo "FAIL: first racing build returned $build_race_first_status instead of hook status 23" >&2; exit 1; }
[[ "$build_race_second_status" == 0 ]] \
  || { echo "FAIL: second racing build returned $build_race_second_status" >&2; exit 1; }
[[ -d "$build_race_out/.build.second" ]] \
  || { echo 'FAIL: failed first build removed the second build staging dir' >&2; exit 1; }
build_stage_success_output=$(STAGING_OUTCOME=success AGENT_HOME="$build_stage_root/agent" ZF_STATE_HOME="$build_stage_root/state" \
  ZF_REPO_DIR="$build_stage_root/target" ZF_CONFIG_ROOT="$build_stage_root/target/.zenoforge" \
  "$here/engine-sync.sh" --build "$pin_next" "$pin_next" --out "$build_stage_versions")
build_stage_success_dir="$(tail -n 1 <<<"$build_stage_success_output")"
[[ -d "$build_stage_success_dir" && "$(cat "$build_stage_success_dir/output")" == success ]] \
  || { echo 'FAIL: successful --build hook lost its staging output' >&2; exit 1; }
check_stage_root="$test_env_root/check-stage-leak"
check_stage_versions="$check_stage_root/agent/engine-versions"
mkdir -p "$check_stage_root/target/.zenoforge" "$check_stage_root/target/bin" "$check_stage_versions"
printf '{"hook":"bin/build","engine":"%s"}\n' "$pin_next" > "$check_stage_root/target/.zenoforge/build.json"
cat > "$check_stage_root/target/bin/build" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --check)
    : > "$CHECK_STARTED"
    while [[ ! -e "$CHECK_RELEASE" ]]; do sleep 0.01; done
    exit 23
    ;;
  --build)
    mkdir -p "$AGENT_HOME/engine-versions/.build.no-out"
    exit 23
    ;;
esac
HOOK
chmod +x "$check_stage_root/target/bin/build"
check_started="$check_stage_root/check-started"
check_release="$check_stage_root/check-release"
env AGENT_HOME="$check_stage_root/agent" ZF_STATE_HOME="$check_stage_root/state" \
  ZF_REPO_DIR="$check_stage_root/target" ZF_CONFIG_ROOT="$check_stage_root/target/.zenoforge" \
  CHECK_STARTED="$check_started" CHECK_RELEASE="$check_release" \
  "$here/engine-sync.sh" --check "$check_stage_root/target/.zenoforge" \
  > "$check_stage_root/check.log" 2>&1 &
check_pid=$!
for _ in $(seq 1 500); do [[ -e "$check_started" ]] && break; sleep 0.01; done
if [[ ! -e "$check_started" ]]; then
  touch "$check_release"
  wait "$check_pid" 2>/dev/null || :
  echo 'FAIL: --check hook did not start' >&2
  exit 1
fi
mkdir -p "$check_stage_versions/.build.concurrent"
touch "$check_stage_versions/.build.concurrent/output"
touch "$check_release"
check_status=0
if wait "$check_pid"; then check_status=0; else check_status=$?; fi
[[ "$check_status" == 23 ]] || { echo "FAIL: --check returned $check_status after hook failure" >&2; exit 1; }
[[ -d "$check_stage_versions/.build.concurrent" ]] \
  || { echo 'FAIL: failed --check removed staging created after it started' >&2; exit 1; }
if AGENT_HOME="$check_stage_root/agent" ZF_STATE_HOME="$check_stage_root/state" \
  ZF_REPO_DIR="$check_stage_root/target" ZF_CONFIG_ROOT="$check_stage_root/target/.zenoforge" \
  "$here/engine-sync.sh" --build "$pin_next" "$pin_next" >/dev/null 2>&1; then
  echo 'FAIL: --build without --out hid the failed hook status' >&2
  exit 1
fi
[[ -d "$check_stage_versions/.build.no-out" ]] \
  || { echo 'FAIL: --build without --out cleaned the default staging root' >&2; exit 1; }
mkdir -p "$test_env_root/agent/engine-versions/live/engine" "$test_env_root/new-version/engine"
ln -s "$test_env_root/agent/engine-versions/live/engine" "$test_env_root/agent/engine-live"
echo '{"pipeline_suite_roots":[]}' > "$target/.zenoforge/ci.json"
git -C "$target" init -q && git -C "$target" config user.email test && git -C "$target" config user.name test
git -C "$target" add -A && git -C "$target" commit -qm initial
preflight() { ZF_REPO_DIR="$target" AGENT_HOME="$test_env_root/agent" "$here/engine-sync.sh" --preflight "$test_env_root/new-version"; }
# Without BUILD-INFO the live target commit is unknown: preflight refuses instead of comparing HEAD with itself.
if preflight >/dev/null 2>&1; then echo 'FAIL: preflight ran without the live target commit' >&2; exit 1; fi
# The new version may lack BUILD-INFO (falls back to HEAD). product_sha wins over pack_sha in any order: the pack
# commit here does not exist, so reading it would fail the preflight.
printf 'pack_sha=%s:.zenoforge/build/pack\nproduct_sha=%s\n' "$(printf '0%.0s' {1..40})" "$(git -C "$target" rev-parse HEAD)" \
  > "$test_env_root/agent/engine-versions/live/BUILD-INFO"
result=$(preflight)
grep -q 'publish-preflight: OK' <<<"$result"
printf 'pack_sha=%s:.zenoforge/build/pack\n' "$(git -C "$target" rev-parse HEAD)" > "$test_env_root/agent/engine-versions/live/BUILD-INFO"
printf 'product_sha=%s\n' "$(git -C "$target" rev-parse HEAD)" > "$test_env_root/new-version/BUILD-INFO"
result=$(preflight)
grep -q 'publish-preflight: OK' <<<"$result"

make_swap_fixture() {
  local name="$1"
  CF_ROOT="$test_env_root/$name"
  CF_TARGET="$CF_ROOT/target"
  CF_AGENT="$CF_ROOT/agent"
  CF_SUP="$CF_AGENT/supervisor"
  CF_RUNTIME="$CF_SUP/autopi"
  CF_LOADAVG="$CF_ROOT/proc/loadavg"
  CF_MEMORY_PRESSURE="$CF_ROOT/proc/pressure/memory"
  mkdir -p "$CF_TARGET/.zenoforge" "$CF_TARGET/bin" "$CF_RUNTIME" \
    "$CF_ROOT/proc/pressure" \
    "$CF_AGENT/engine-versions/old/engine" "$CF_AGENT/engine-versions/$candidate_sha/engine" \
    "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot" \
    "$CF_SUP/autopi-versions/old/engine/mac-autopilot" \
    "$CF_SUP/autopi-versions/$candidate_sha/engine/mac-autopilot"
  cp "$here/mac-autopilot/engine-canary.sh" "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot/"
  cp "$here/mac-autopilot/config-reconcile.sh" "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot/"
  cp "$here/mac-autopilot/runtime-env.sh" "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot/"
  cp "$here/mac-autopilot/runtime-paths.sh" "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot/"
  mkdir -p "$CF_AGENT/engine-versions/$candidate_sha/engine/lib.d"
  cp "$here/lib.d/scheduler-log.sh" "$CF_AGENT/engine-versions/$candidate_sha/engine/lib.d/"
  cp "$here/lib.d/repo-state-scope.sh" "$CF_AGENT/engine-versions/$candidate_sha/engine/lib.d/"
  cp "$here/platform-env.sh" "$CF_AGENT/engine-versions/$candidate_sha/engine/"
  cp "$here/proc.sh" "$CF_AGENT/engine-versions/$candidate_sha/engine/"
  cp "$here/config.sh" "$CF_AGENT/engine-versions/$candidate_sha/engine/"
  printf '{"hook":"bin/build", "engine":"%s"}\n' "$candidate_sha" > "$CF_TARGET/.zenoforge/build.json"
  printf '{"engine":{"canary_ticks":2}}\n' > "$CF_RUNTIME/config.json"
  cat > "$CF_TARGET/bin/build" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --converge)
    printf 'converge\n' >> "$AGENT_HOME/hook.calls"
    ln -sfn "$AGENT_HOME/engine-versions/$ZF_BUILD_ENGINE/engine" "$AGENT_HOME/.engine-live.$$"
    mv -Tf "$AGENT_HOME/.engine-live.$$" "$AGENT_HOME/engine-live"
    ln -sfn "$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi-versions/$ZF_BUILD_ENGINE/engine/mac-autopilot" \
      "$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.$$"
    mv -Tf "$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.$$" "$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi-live"
    ;;
  --check) printf 'check\n' >> "$AGENT_HOME/hook.calls" ;;
  *) printf '%s\n' "$*" ;;
esac
HOOK
  chmod +x "$CF_TARGET/bin/build"
  cat > "$CF_AGENT/engine-versions/old/engine/lib.sh" <<'LIB'
supervisor_inbox_append_once() {
  local key="$1"
  grep -Fq -- "$key" "$AGENT_HOME/supervisor-inbox" 2>/dev/null && return 0
  printf '%s\n' "$2" >> "$AGENT_HOME/supervisor-inbox"
}
LIB
  cat > "$CF_AGENT/engine-versions/old/engine/engine-sync.sh" <<'CHECK'
#!/usr/bin/env bash
[[ "$#" == 2 && "$1" == --check && -d "$2" ]]
CHECK
  chmod +x "$CF_AGENT/engine-versions/old/engine/engine-sync.sh"
  ln -s "$CF_AGENT/engine-versions/old/engine" "$CF_AGENT/engine-live"
  ln -s "$CF_SUP/autopi-versions/old/engine/mac-autopilot" "$CF_SUP/autopi-live"
  : > "$CF_RUNTIME/scheduler.log"
  : > "$CF_RUNTIME/loop.out"
  printf '0.1 0.1 0.1 1/1 1\n' > "$CF_LOADAVG"
  printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$CF_MEMORY_PRESSURE"
}

canary() {
  AGENT_HOME="$CF_AGENT" ZF_REPO_DIR="$CF_TARGET" MAC_AUTOPILOT_ROOT="$CF_TARGET" \
    MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" MAC_AUTOPILOT_RUNTIME_DIR="$CF_RUNTIME" \
    ZF_CANARY_PROC_LOADAVG="$CF_LOADAVG" ZF_CANARY_PROC_MEMORY_PRESSURE="$CF_MEMORY_PRESSURE" \
    bash "$here/mac-autopilot/engine-canary.sh" "$@"
}

slow_tick() {
  canary tick-begin
  if [[ -n "${1:-}" ]]; then
    printf '[2026-11-02T00:00:00Z] %s\n' "$1" >> "$CF_RUNTIME/scheduler.log"
    printf '%s\n' "$1" >> "$CF_RUNTIME/loop.out"
  fi
  printf '[2026-11-02T00:00:01Z] tick done units=0\n' >> "$CF_RUNTIME/scheduler.log"
  canary tick-complete
}

# A first new jqf function/return-code signature rolls both live links back and marks the bad version.
make_swap_fixture canary-failure
for n in 1 2 3 4 5 6 7; do mkdir -p "$CF_AGENT/engine-versions/stale-$n"; touch -d "2020-01-0$n" "$CF_AGENT/engine-versions/stale-$n"; done
slow_tick
slow_tick
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
[[ ! -e "$CF_AGENT/engine-versions/stale-1" && -d "$CF_AGENT/engine-versions/stale-7" && -d "$CF_AGENT/engine-versions/old" ]] \
  || { echo 'FAIL: converge did not prune old engine versions' >&2; exit 1; }
slow_tick 'jqf error (rc=5) in f: invalid regular expression'
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/old/engine" ]] \
  || { echo 'FAIL: new jqf signature did not roll engine-live back' >&2; exit 1; }
[[ "$(readlink -e "$CF_SUP/autopi-live")" == "$CF_SUP/autopi-versions/old/engine/mac-autopilot" ]] \
  || { echo 'FAIL: canary rollback did not restore autopi-live' >&2; exit 1; }
[[ -e "$CF_AGENT/engine-versions/.failed-$candidate_sha" ]] \
  || { echo 'FAIL: canary rollback did not mark the failed engine' >&2; exit 1; }
grep -Fq "ROLLBACK engine $candidate_sha -> old: jqf error (rc=5) in f" "$CF_RUNTIME/scheduler.log" \
  || { echo 'FAIL: rollback event missing from scheduler.log' >&2; exit 1; }
grep -Fq "ROLLBACK engine $candidate_sha -> old: jqf error (rc=5) in f" "$CF_AGENT/supervisor-inbox" \
  || { echo 'FAIL: rollback event missing from supervisor inbox' >&2; exit 1; }
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
[[ "$(wc -l < "$CF_AGENT/hook.calls" | tr -d '[:space:]')" == 1 ]] \
  || { echo 'FAIL: converge re-flipped a previously failed engine' >&2; exit 1; }

make_swap_fixture autopi-follow
cat > "$CF_TARGET/bin/build" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --converge)
    ln -sfn "$AGENT_HOME/engine-versions/$ZF_BUILD_ENGINE/engine" "$AGENT_HOME/.engine-live.$$"
    mv -Tf "$AGENT_HOME/.engine-live.$$" "$AGENT_HOME/engine-live"
    ;;
esac
HOOK
cat > "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot/start.sh" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == --sync-only ]] || exit 2
ln -sfn "$ZF_ENGINE_DIR/mac-autopilot" "$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.$$"
mv -Tf "$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.$$" "$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi-live"
STUB
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
[[ "$(readlink -e "$CF_SUP/autopi-live")" == "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot" ]] \
  || { echo 'FAIL: converge left autopi-live behind engine-live' >&2; exit 1; }
[[ "$(tail -n1 "$CF_AGENT/engine-versions/.swap-history.jsonl" | jq -r .new_autopi_target)" == "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot" ]] \
  || { echo 'FAIL: swap record lost the new autopi target' >&2; exit 1; }

make_swap_fixture autopi-pin-path
CF_PIN_SUP="$CF_AGENT/checkout/.scratch-supervisor"
mkdir -p "$CF_AGENT/checkout" "$CF_ROOT/snapshot" "$CF_ROOT/pin-engine"
mv "$CF_SUP" "$CF_PIN_SUP"
ln -sfn "$CF_PIN_SUP/autopi-versions/old/engine/mac-autopilot" "$CF_PIN_SUP/autopi-live"
for entry in "$here"/*; do ln -s "$entry" "$CF_ROOT/pin-engine/${entry##*/}"; done
rm "$CF_ROOT/pin-engine/engine-sync.sh" "$CF_ROOT/pin-engine/pin-build.sh"
cp "$here/engine-sync.sh" "$CF_ROOT/pin-engine/engine-sync.sh"
cat > "$CF_ROOT/pin-engine/pin-build.sh" <<'STUB'
#!/usr/bin/env bash
ln -sfn "$AGENT_HOME/engine-versions/$ZF_BUILD_ENGINE/engine" "$AGENT_HOME/.engine-live.$$"
mv -Tf "$AGENT_HOME/.engine-live.$$" "$AGENT_HOME/engine-live"
STUB
chmod +x "$CF_ROOT/pin-engine/pin-build.sh"
cat > "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot/start.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s|%s\n' "$MAC_AUTOPILOT_SUPERVISOR_DIR" "${ZF_PIN_PATH-unset}" > "$AGENT_HOME/start.env"
ln -sfn "$ZF_ENGINE_DIR/mac-autopilot" "$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.$$"
mv -Tf "$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.$$" "$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi-live"
STUB
printf '{"hook":"bin/build","engine":"%s"}\n' "$candidate_sha" > "$CF_ROOT/snapshot/build.json"
env -u MAC_AUTOPILOT_SUPERVISOR_DIR -u MAC_AUTOPILOT_RUNTIME_DIR AGENT_HOME="$CF_AGENT" ZF_STATE_HOME="$CF_ROOT/state" \
  ZF_REPO_DIR="$CF_ROOT/snapshot" ZF_CONFIG_ROOT="$CF_ROOT/snapshot" ZF_PIN_PATH=1 ZF_BUILD_ENGINE="$candidate_sha" \
  bash "$CF_ROOT/pin-engine/engine-sync.sh" --converge "$CF_ROOT/snapshot" "$CF_AGENT" >/dev/null
[[ "$(readlink -e "$CF_PIN_SUP/autopi-live")" == "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot" ]] \
  || { echo 'FAIL: pin converge left autopi-live behind engine-live' >&2; exit 1; }
[[ "$(cat "$CF_AGENT/start.env")" == "$CF_PIN_SUP|unset" ]] \
  || { echo 'FAIL: pin converge ran start.sh with the wrong supervisor dir or pin-only variables' >&2; exit 1; }
[[ "$(tail -n1 "$CF_AGENT/engine-versions/.swap-history.jsonl" | jq -r '.old_autopi_target + "|" + .new_autopi_target')" == "$CF_PIN_SUP/autopi-versions/old/engine/mac-autopilot|$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot" ]] \
  || { echo 'FAIL: pin converge swap record has empty autopi targets' >&2; exit 1; }

keep_fixture() {
  make_swap_fixture "$1"
  for n in 1 2 3 4 5; do mkdir -p "$CF_AGENT/engine-versions/new-$n"; touch -d "2021-01-0$n" "$CF_AGENT/engine-versions/new-$n"; done
  mkdir -p "$CF_AGENT/engine-versions/autopi-keep/engine/mac-autopilot"
  touch -d '2020-01-01' "$CF_AGENT/engine-versions/autopi-keep"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot/start.sh"
  chmod +x "$CF_AGENT/engine-versions/$candidate_sha/engine/mac-autopilot/start.sh"
}
keep_check() {
  [[ ! -e "$CF_AGENT/engine-versions/new-1" ]] || { echo 'FAIL: prune did not run' >&2; exit 1; }
  [[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/$candidate_sha/engine" ]] \
    || { echo 'FAIL: converge did not flip engine-live' >&2; exit 1; }
  [[ "$(readlink -e "$1")" == "$CF_AGENT/engine-versions/autopi-keep/engine/mac-autopilot" ]] \
    || { echo 'FAIL: prune dropped the version autopi-live points at' >&2; exit 1; }
}
keep_fixture autopi-keep
ln -sfn "$CF_AGENT/engine-versions/autopi-keep/engine/mac-autopilot" "$CF_SUP/autopi-live"
cat > "$CF_TARGET/bin/build" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --converge)
    ln -sfn "$AGENT_HOME/engine-versions/$ZF_BUILD_ENGINE/engine" "$AGENT_HOME/.engine-live.$$"
    mv -Tf "$AGENT_HOME/.engine-live.$$" "$AGENT_HOME/engine-live"
    ;;
esac
HOOK
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
keep_check "$CF_SUP/autopi-live"

keep_fixture autopi-keep-pin
CF_PIN_SUP="$CF_AGENT/checkout/.scratch-supervisor"
mkdir -p "$CF_AGENT/checkout" "$CF_ROOT/snapshot" "$CF_ROOT/pin-engine"
mv "$CF_SUP" "$CF_PIN_SUP"
ln -sfn "$CF_AGENT/engine-versions/autopi-keep/engine/mac-autopilot" "$CF_PIN_SUP/autopi-live"
for entry in "$here"/*; do ln -s "$entry" "$CF_ROOT/pin-engine/${entry##*/}"; done
rm "$CF_ROOT/pin-engine/engine-sync.sh" "$CF_ROOT/pin-engine/pin-build.sh"
cp "$here/engine-sync.sh" "$CF_ROOT/pin-engine/engine-sync.sh"
cat > "$CF_ROOT/pin-engine/pin-build.sh" <<'STUB'
#!/usr/bin/env bash
ln -sfn "$AGENT_HOME/engine-versions/$ZF_BUILD_ENGINE/engine" "$AGENT_HOME/.engine-live.$$"
mv -Tf "$AGENT_HOME/.engine-live.$$" "$AGENT_HOME/engine-live"
STUB
chmod +x "$CF_ROOT/pin-engine/pin-build.sh"
printf '{"hook":"bin/build","engine":"%s"}\n' "$candidate_sha" > "$CF_ROOT/snapshot/build.json"
env -u MAC_AUTOPILOT_SUPERVISOR_DIR -u MAC_AUTOPILOT_RUNTIME_DIR AGENT_HOME="$CF_AGENT" ZF_STATE_HOME="$CF_ROOT/state" \
  ZF_REPO_DIR="$CF_ROOT/snapshot" ZF_CONFIG_ROOT="$CF_ROOT/snapshot" ZF_PIN_PATH=1 ZF_BUILD_ENGINE="$candidate_sha" \
  bash "$CF_ROOT/pin-engine/engine-sync.sh" --converge "$CF_ROOT/snapshot" "$CF_AGENT" >/dev/null
keep_check "$CF_PIN_SUP/autopi-live"

# Repeating a signature already seen in the equal pre-swap window passes the full canary.
make_swap_fixture canary-repeat
known='jqf error (rc=5) in f: previously seen'
slow_tick "$known"
slow_tick "$known"
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
slow_tick "$known"
slow_tick "$known"
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/$candidate_sha/engine" ]] \
  || { echo 'FAIL: repeated pre-existing signature caused rollback' >&2; exit 1; }
[[ "$(jq -r '.status' "$CF_AGENT/engine-versions/.swap-record.json")" == passed ]] \
  || { echo 'FAIL: repeated-signature canary did not complete its configured ticks' >&2; exit 1; }
[[ ! -e "$CF_AGENT/engine-versions/.failed-$candidate_sha" ]] \
  || { echo 'FAIL: repeated pre-existing signature marked the engine failed' >&2; exit 1; }

# A tick skipped on .scheduler.lock never ran: not a failure, not a pass; a real tick that dies without
# 'tick done' still rolls back.
make_swap_fixture canary-skipped-tick
slow_tick
slow_tick
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
canary tick-begin
printf '[2026-11-05T08:01:07Z] scheduler tick skipped: another tick holds .scheduler.lock\n' >> "$CF_RUNTIME/scheduler.log"
canary tick-complete
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/$candidate_sha/engine" ]] \
  || { echo 'FAIL: tick skipped on the lock rolled the engine back' >&2; exit 1; }
[[ "$(jq -r '"\(.status) \(.remaining_ticks)"' "$CF_AGENT/engine-versions/.swap-record.json")" == 'pending 2' ]] \
  || { echo 'FAIL: tick skipped on the lock changed the canary state' >&2; exit 1; }
[[ ! -e "$CF_AGENT/engine-versions/.failed-$candidate_sha" && ! -e "$CF_RUNTIME/.engine-canary-tick.json" ]] \
  || { echo 'FAIL: tick skipped on the lock left a failure marker or a tick record' >&2; exit 1; }
canary tick-begin
canary tick-complete
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/old/engine" ]] \
  || { echo 'FAIL: a real tick without tick done did not roll back' >&2; exit 1; }
grep -Fq "ROLLBACK engine $candidate_sha -> old: no tick done within tick limit" "$CF_RUNTIME/scheduler.log" \
  || { echo 'FAIL: no-tick-done rollback event missing' >&2; exit 1; }

# A REFILL-TIMEOUT stamped before the swap came from a process started on the old engine: it must not roll the new one back.
make_swap_fixture canary-prestart
slow_tick
slow_tick
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
canary tick-begin
printf '[2000-01-01T00:00:00Z] REFILL-TIMEOUT stop: ledger lock wait stopped at 285s\n' >> "$CF_RUNTIME/scheduler.log"
printf '[2000-01-01T00:00:01Z] tick done units=0\n' >> "$CF_RUNTIME/scheduler.log"
canary tick-complete
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/$candidate_sha/engine" ]] \
  || { echo 'FAIL: line stamped before the swap rolled the new engine back' >&2; exit 1; }
[[ "$(jq -r '"\(.status) \(.remaining_ticks)"' "$CF_AGENT/engine-versions/.swap-record.json")" == 'pending 1' ]] \
  || { echo 'FAIL: line stamped before the swap did not count the tick as a pass' >&2; exit 1; }

# The same line stamped after the swap is the new engine's own failure: it still rolls back.
make_swap_fixture canary-postswap
slow_tick
slow_tick
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
canary tick-begin
printf '[2999-01-01T00:00:00Z] REFILL-TIMEOUT stop: ledger lock wait stopped at 285s\n' >> "$CF_RUNTIME/scheduler.log"
printf '[2999-01-01T00:00:01Z] tick done units=0\n' >> "$CF_RUNTIME/scheduler.log"
canary tick-complete
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/old/engine" ]] \
  || { echo 'FAIL: REFILL-TIMEOUT stamped after the swap did not roll back' >&2; exit 1; }

# A chronic REFILL-TIMEOUT on the engine before the old one (old has no rows) is pre-existing within the 1 h baseline window.
seed_history() { # engine id, completed epoch, signature
  printf '{"engine_id":"%s","completed_at":"%s","signatures":["%s"]}\n' "$1" "$(date -u -d "@$2" +%Y-%m-%dT%H:%M:%SZ)" "$3" \
    >> "$CF_AGENT/engine-versions/.canary-ticks.jsonl"
}
make_swap_fixture canary-window-baseline
seed_history engine-a "$(( $(date +%s) - 1200 ))" REFILL-TIMEOUT
slow_tick
slow_tick
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
slow_tick 'REFILL-TIMEOUT stop: ledger lock wait stopped at 285s'
slow_tick 'REFILL-TIMEOUT stop: ledger lock wait stopped at 285s'
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/$candidate_sha/engine" ]] \
  || { echo 'FAIL: chronic REFILL-TIMEOUT from 20 min before the swap rolled the new pin back' >&2; exit 1; }
[[ "$(jq -r '.status' "$CF_AGENT/engine-versions/.swap-record.json")" == passed ]] \
  || { echo 'FAIL: chronic-window canary did not complete its configured ticks' >&2; exit 1; }

# The same signature 7 h before the swap is outside the chronic window (ZF_CANARY_CHRONIC_HOURS, default 6): it still rolls the new pin back.
make_swap_fixture canary-window-expired
seed_history engine-a "$(( $(date +%s) - 25200 ))" REFILL-TIMEOUT
slow_tick
slow_tick
ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
  "$here/engine-sync.sh" --converge >/dev/null
slow_tick 'REFILL-TIMEOUT stop: ledger lock wait stopped at 285s'
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/old/engine" ]] \
  || { echo 'FAIL: REFILL-TIMEOUT seen 7 h before the swap was treated as pre-existing' >&2; exit 1; }

# Tick rows of the old engine carry no signatures, yet a chronic REFILL-TIMEOUT logged 20 min before the swap is baseline:
# a post-swap REFILL-TIMEOUT must not roll back, while a signature first seen after the swap still does.
window_stamp() {
  local now
  now=$(date +%s)
  date -u -d "@$(( now + $1 ))" +%Y-%m-%dT%H:%M:%SZ
}
chronic_baseline_fixture() { # name
  make_swap_fixture "$1"
  printf '[%s] REFILL-TIMEOUT stop: ledger lock wait stopped at 285s\n' "$(window_stamp -1200)" >> "$CF_RUNTIME/scheduler.log"
  printf '{"engine_id":"old","completed_at":"%s","signatures":[]}\n' "$(window_stamp -1200)" >> "$CF_AGENT/engine-versions/.canary-ticks.jsonl"
  printf '{"engine_id":"old","completed_at":"%s","signatures":[]}\n' "$(window_stamp -600)" >> "$CF_AGENT/engine-versions/.canary-ticks.jsonl"
  ZF_REPO_DIR="$CF_TARGET" AGENT_HOME="$CF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" \
    "$here/engine-sync.sh" --converge >/dev/null
  canary tick-begin
}
chronic_baseline_fixture canary-log-window-baseline
printf '[%s] REFILL-TIMEOUT stop: ledger lock wait stopped at 285s\n' "$(window_stamp 5)" >> "$CF_RUNTIME/scheduler.log"
printf '[%s] tick done units=0\n' "$(window_stamp 6)" >> "$CF_RUNTIME/scheduler.log"
canary tick-complete
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/$candidate_sha/engine" ]] \
  || { echo 'FAIL: post-swap REFILL-TIMEOUT rolled back though the same signature was logged 20 min before the swap' >&2; exit 1; }
[[ "$(jq -r '"\(.status) \(.remaining_ticks)"' "$CF_AGENT/engine-versions/.swap-record.json")" == 'pending 1' ]] \
  || { echo 'FAIL: chronic REFILL-TIMEOUT tick did not count as a pass' >&2; exit 1; }
chronic_baseline_fixture canary-log-window-novel
printf '[%s] jqf error (rc=5) in f: never seen before the swap\n' "$(window_stamp 5)" >> "$CF_RUNTIME/scheduler.log"
printf '[%s] tick done units=0\n' "$(window_stamp 6)" >> "$CF_RUNTIME/scheduler.log"
canary tick-complete
[[ "$(readlink -e "$CF_AGENT/engine-live")" == "$CF_AGENT/engine-versions/old/engine" ]] \
  || { echo 'FAIL: signature first seen after the swap did not roll back with a pre-swap baseline present' >&2; exit 1; }

# A product pin rollback to a previously-live version skips only config/ref comparisons.
return_root="$test_env_root/previously-live"
return_target="$return_root/target"
return_agent="$return_root/agent"
return_version_sha=$(printf 'd%.0s' {1..40})
mkdir -p "$return_target/.zenoforge" "$return_target/bin" \
  "$return_target/.zenoforge/mac-autopilot" \
  "$return_agent/engine-versions/current/engine" "$return_agent/engine-versions/$return_version_sha/engine"
printf '{"hook":"bin/build", "engine":"%s"}\n' "$return_version_sha" > "$return_target/.zenoforge/build.json"
cat > "$return_target/bin/build" <<'HOOK'
#!/usr/bin/env bash
printf 'check %s\n' "$ZF_BUILD_ENGINE"
HOOK
chmod +x "$return_target/bin/build"
printf '{"pipeline_suite_roots":[]}\n' > "$return_target/.zenoforge/ci.json"
printf '{"config":"old"}\n' > "$return_target/.zenoforge/mac-autopilot/config.template.json"
git -C "$return_target" init -q
git -C "$return_target" config user.email test
git -C "$return_target" config user.name test
git -C "$return_target" add -A
git -C "$return_target" commit -qm old-config
old_ref="$(git -C "$return_target" rev-parse HEAD)"
printf '{"config":"new"}\n' > "$return_target/.zenoforge/mac-autopilot/config.template.json"
git -C "$return_target" add -A
git -C "$return_target" commit -qm new-config
new_ref="$(git -C "$return_target" rev-parse HEAD)"
for version in current "$return_version_sha"; do
  printf 'value="$(zf_config_file mac-autopilot/config.template.json)"\n' \
    > "$return_agent/engine-versions/$version/engine/config-reader.sh"
done
printf 'product_sha=%s\n' "$new_ref" > "$return_agent/engine-versions/current/BUILD-INFO"
printf 'product_sha=%s\n' "$old_ref" > "$return_agent/engine-versions/$return_version_sha/BUILD-INFO"
ln -s "$return_agent/engine-versions/current/engine" "$return_agent/engine-live"
printf '{"old_id":"%s","new_id":"current","swapped_at":"2026-11-02T00:00:00Z"}\n' "$return_version_sha" \
  > "$return_agent/engine-versions/.swap-history.jsonl"
result="$(ZF_REPO_DIR="$return_target" AGENT_HOME="$return_agent" \
  "$here/engine-sync.sh" --preflight "$return_agent/engine-versions/$return_version_sha" 2>&1)"
grep -Fq 'skipping resolved-config and dropped-file-refs comparisons' <<<"$result" \
  || { echo 'FAIL: previously-live preflight exception was not selected' >&2; exit 1; }
grep -Fq 'publish-preflight: skipping resolved-config comparison' <<<"$result" \
  || { echo 'FAIL: resolved-config comparison was not skipped' >&2; exit 1; }
grep -Fq 'publish-preflight: skipping dropped-file-refs comparison' <<<"$result" \
  || { echo 'FAIL: dropped-file-refs comparison was not skipped' >&2; exit 1; }
grep -Fq 'publish-preflight: checking unit paths' <<<"$result" \
  && grep -Fq 'publish-preflight: checking suite set' <<<"$result" \
  || { echo 'FAIL: previously-live preflight skipped retained checks' >&2; exit 1; }
grep -Fq 'publish-preflight: OK' <<<"$result" \
  || { echo 'FAIL: previously-live preflight did not pass: '"$result" >&2; exit 1; }
check_result="$(ZF_REPO_DIR="$return_target" AGENT_HOME="$return_agent" "$here/engine-sync.sh" --check)"
[[ "$check_result" == "check $return_version_sha" ]] \
  || { echo 'FAIL: previously-live rollback path stopped delegating --check' >&2; exit 1; }

# ---- eval on pin: a new engine id is evaluated before engine-live flips ----
export ENGINE_SYNC="$here/engine-sync.sh"

make_gate_fixture() { # name, then the paths the pin's commit touches
  local name="$1" diff_path version dir
  shift
  GF_ROOT="$test_env_root/$name"
  GF_TARGET="$GF_ROOT/target"
  GF_AGENT="$GF_ROOT/agent"
  GF_SUP="$GF_AGENT/supervisor"
  GF_RUNTIME="$GF_SUP/autopi"
  GF_OLD="$GF_AGENT/engine-versions/old"
  GF_CAND="$GF_AGENT/engine-versions/$candidate_sha"
  mkdir -p "$GF_TARGET/.zenoforge/mac-autopilot" "$GF_TARGET/bin" "$GF_RUNTIME" \
    "$GF_OLD/engine/mac-autopilot" "$GF_CAND/engine/mac-autopilot" \
    "$GF_SUP/autopi-versions/old/engine/mac-autopilot" "$GF_SUP/autopi-versions/candidate/engine/mac-autopilot" \
    "$GF_AGENT/eval/accepted-old"
  printf '{"hook":"bin/build", "engine":"%s"}\n' "$candidate_sha" > "$GF_TARGET/.zenoforge/build.json"
  printf '{"pipeline_suite_roots":[]}' > "$GF_TARGET/.zenoforge/ci.json"
  printf '{"config":"stable"}\n' > "$GF_TARGET/.zenoforge/mac-autopilot/config.template.json"
  git -C "$GF_TARGET" init -q && git -C "$GF_TARGET" config user.email test && git -C "$GF_TARGET" config user.name test
  git -C "$GF_TARGET" add -A && git -C "$GF_TARGET" commit -qm base
  GF_OLD_REF="$(git -C "$GF_TARGET" rev-parse HEAD)"
  for diff_path in "$@"; do
    mkdir -p "$(dirname "$GF_TARGET/$diff_path")"
    printf 'changed\n' > "$GF_TARGET/$diff_path"
  done
  git -C "$GF_TARGET" add -A && git -C "$GF_TARGET" commit -qm pin-change
  GF_NEW_REF="$(git -C "$GF_TARGET" rev-parse HEAD)"
  for version in old "$candidate_sha"; do
    dir="$GF_AGENT/engine-versions/$version"
    mkdir -p "$dir/engine/eval" "$dir/engine/lib.d"
    cp "$here/mac-autopilot/engine-canary.sh" "$dir/engine/mac-autopilot/"
    cp "$here/mac-autopilot/config-reconcile.sh" "$dir/engine/mac-autopilot/"
    cp "$here/mac-autopilot/runtime-env.sh" "$dir/engine/mac-autopilot/"
    cp "$here/mac-autopilot/runtime-paths.sh" "$dir/engine/mac-autopilot/"
    cp "$here/lib.d/scheduler-log.sh" "$dir/engine/lib.d/"
    cp "$here/lib.d/repo-state-scope.sh" "$dir/engine/lib.d/"
    cp "$here/eval/decision-stages.sh" "$dir/engine/eval/"
    cp "$here/platform-env.sh" "$dir/engine/"
    cp "$here/proc.sh" "$dir/engine/"
    cp "$here/config.sh" "$dir/engine/"
    printf 'value="$(zf_config_file mac-autopilot/config.template.json)"\n' > "$dir/engine/config-reader.sh"
    cat > "$dir/engine/lib.sh" <<'LIB'
supervisor_inbox_append_once() {
  local key="$1"
  grep -Fq -- "$key" "$AGENT_HOME/supervisor-inbox" 2>/dev/null && return 0
  printf '%s\n' "$2" >> "$AGENT_HOME/supervisor-inbox"
}
LIB
  done
  printf 'product_sha=%s\n' "$GF_OLD_REF" > "$GF_OLD/BUILD-INFO"
  printf 'product_sha=%s\n' "$GF_NEW_REF" > "$GF_CAND/BUILD-INFO"
  ln -s "$GF_OLD/engine" "$GF_AGENT/engine-live"
  ln -s "$GF_SUP/autopi-versions/old/engine/mac-autopilot" "$GF_SUP/autopi-live"
  printf '{"engine":{"canary_ticks":2,"eval_on_pin":{"enabled":true,"stages":null,"timeout_minutes":45}}}\n' \
    > "$GF_RUNTIME/config.json"
  printf '{"results":[]}\n' > "$GF_AGENT/eval/accepted-old/results.json"
  printf '{"old":"accepted-old"}\n' > "$GF_AGENT/engine-versions/.eval-baselines.json"
  printf 'pass\n' > "$GF_ROOT/verdict"
  : > "$GF_ROOT/gate-calls"
  : > "$GF_RUNTIME/scheduler.log"
  : > "$GF_RUNTIME/loop.out"
  cat > "$GF_TARGET/bin/build" <<HOOK
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
  --converge)
    printf 'converge\n' >> "\$AGENT_HOME/hook.calls"
    # documented hook contract: preflight after building and checking, before the flip
    bash "\$ENGINE_SYNC" --preflight "$GF_CAND"
    ln -sfn "$GF_CAND/engine" "\$AGENT_HOME/.engine-live.\$\$"
    mv -Tf "\$AGENT_HOME/.engine-live.\$\$" "\$AGENT_HOME/engine-live"
    ln -sfn "$GF_SUP/autopi-versions/candidate/engine/mac-autopilot" "\$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.\$\$"
    mv -Tf "\$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.\$\$" "\$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi-live"
    ;;
  --check) printf 'check %s\n' "\$ZF_BUILD_ENGINE" ;;
  *) printf '%s\n' "\$*" ;;
esac
HOOK
  chmod +x "$GF_TARGET/bin/build"
  cat > "$GF_ROOT/gate-stub.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
label='' output='' stages='' baseline=''
while (($#)); do
  case "$1" in
    --label) label="$2"; shift 2 ;;
    --output) output="$2"; shift 2 ;;
    --stages) stages="$2"; shift 2 ;;
    --baseline) baseline="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'label=%s stages=%s baseline=%s\n' "$label" "$stages" "$baseline" >> "$GATE_CALLS"
verdict="$(cat "$GATE_VERDICT")"
case "$verdict" in
  pass) printf '{"status":"passed","label":"%s","baseline":"%s"}\n' "$label" "$baseline" > "$output" ;;
  fail:*) printf '{"status":"failed","label":"%s","regressions":["%s"]}\n' "$label" "${verdict#fail:}" > "$output" ;;
  *) printf '{"status":"error","error":"stub cannot run"}\n' > "$output" ;;
esac
STUB
  chmod +x "$GF_ROOT/gate-stub.sh"
}

gate_converge() {
  ZF_REPO_DIR="$GF_TARGET" AGENT_HOME="$GF_AGENT" MAC_AUTOPILOT_SUPERVISOR_DIR="$GF_SUP" \
  MAC_AUTOPILOT_ROOT="$GF_TARGET" MAC_AUTOPILOT_RUNTIME_DIR="$GF_RUNTIME" \
  ZF_EVAL_GATE="$GF_ROOT/gate-stub.sh" GATE_VERDICT="$GF_ROOT/verdict" GATE_CALLS="$GF_ROOT/gate-calls" \
  bash "$here/engine-sync.sh" --converge
}

gate_wait_for_report() {
  local i
  for i in $(seq 1 100); do
    [[ -s "$GF_AGENT/engine-versions/.eval-on-pin-$candidate_sha.report.json" ]] && return 0
    sleep 0.1
  done
  echo "FAIL: the eval gate stub never wrote its report: $(cat "$GF_ROOT/converge.out" 2>/dev/null || true)" >&2
  return 1
}

# A gate that reports a regression holds the flip, marks the engine failed and does not retry it.
make_gate_fixture gate-reject 'engine/prompts/triage.md'
printf 'fail:triage/zf-4186/run-1\n' > "$GF_ROOT/verdict"
gate_converge >"$GF_ROOT/converge.out" 2>&1 || true
[[ "$(readlink -e "$GF_AGENT/engine-live")" == "$GF_OLD/engine" ]] \
  || { echo 'FAIL: pending eval gate did not hold the flip on its first tick' >&2; exit 1; }
gate_wait_for_report
gate_converge >/dev/null 2>&1 || true
[[ "$(readlink -e "$GF_AGENT/engine-live")" == "$GF_OLD/engine" ]] \
  || { echo 'FAIL: eval-rejected engine was flipped live' >&2; exit 1; }
[[ -e "$GF_AGENT/engine-versions/.failed-$candidate_sha" ]] \
  || { echo 'FAIL: eval reject did not mark the failed engine' >&2; exit 1; }
grep -Fq "EVAL-REJECT engine $candidate_sha: triage/zf-4186/run-1" "$GF_RUNTIME/scheduler.log" \
  || { echo 'FAIL: EVAL-REJECT missing from scheduler.log' >&2; exit 1; }
grep -Fq "EVAL-REJECT engine $candidate_sha: triage/zf-4186/run-1" "$GF_AGENT/supervisor-inbox" \
  || { echo 'FAIL: EVAL-REJECT missing from the supervisor inbox' >&2; exit 1; }
gate_converge >/dev/null 2>&1 || true
[[ "$(wc -l < "$GF_AGENT/hook.calls" | tr -d '[:space:]')" == 2 ]] \
  || { echo 'FAIL: converge retried an eval-rejected engine' >&2; exit 1; }

# A passing gate flips on the tick after the verdict and stores the pin label as the baseline.
make_gate_fixture gate-pass 'engine/prompts/triage.md' 'engine/prompts/retro.md'
gate_converge >/dev/null 2>&1 || true
[[ "$(readlink -e "$GF_AGENT/engine-live")" == "$GF_OLD/engine" ]] \
  || { echo 'FAIL: flip was not held until the gate verdict existed' >&2; exit 1; }
gate_wait_for_report
gate_converge >/dev/null
[[ "$(readlink -e "$GF_AGENT/engine-live")" == "$GF_CAND/engine" ]] \
  || { echo 'FAIL: gate-passing engine did not flip on the next tick' >&2; exit 1; }
[[ "$(jq -r --arg id "$candidate_sha" '.[$id]' "$GF_AGENT/engine-versions/.eval-baselines.json")" == "pin-$candidate_sha" ]] \
  || { echo 'FAIL: passing gate label was not stored as the accepted baseline' >&2; exit 1; }
[[ "$(head -n1 "$GF_ROOT/gate-calls")" == "label=pin-$candidate_sha stages=triage,end-to-end,retro baseline=accepted-old" ]] \
  || { echo "FAIL: gate ran with unexpected inputs: $(head -n1 "$GF_ROOT/gate-calls")" >&2; exit 1; }
[[ ! -e "$GF_AGENT/engine-versions/.failed-$candidate_sha" ]] \
  || { echo 'FAIL: passing gate still wrote a failure marker' >&2; exit 1; }

# A diff that touches only tests and docs skips the eval and flips in the same tick.
make_gate_fixture gate-docdiff 'engine/engine-sync.test.sh' 'docs/release-note.md'
gate_converge >/dev/null
[[ "$(readlink -e "$GF_AGENT/engine-live")" == "$GF_CAND/engine" ]] \
  || { echo 'FAIL: doc-only pin did not flip' >&2; exit 1; }
grep -Fq "EVAL-SKIP engine $candidate_sha: diff touches no stage prompt or stage code" "$GF_RUNTIME/scheduler.log" \
  || { echo 'FAIL: doc-only pin did not log EVAL-SKIP' >&2; exit 1; }
[[ ! -s "$GF_ROOT/gate-calls" ]] \
  || { echo 'FAIL: eval ran on a doc-only diff' >&2; exit 1; }
[[ ! -e "$GF_AGENT/engine-versions/.eval-on-pin-$candidate_sha.json" ]] \
  || { echo 'FAIL: doc-only pin left eval gate state behind' >&2; exit 1; }
[[ "$(jq -r --arg id "$candidate_sha" '.[$id]' "$GF_AGENT/engine-versions/.eval-baselines.json")" == accepted-old ]] \
  || { echo 'FAIL: doc-only pin did not carry the accepted baseline forward' >&2; exit 1; }

# A return to a previously live id never runs the gate (#162 rollback path).
make_gate_fixture gate-return 'engine/prompts/triage.md'
printf '{"old_id":"%s","new_id":"old","swapped_at":"2026-11-02T00:00:00Z"}\n' "$candidate_sha" \
  > "$GF_AGENT/engine-versions/.swap-history.jsonl"
gate_converge >/dev/null
[[ "$(readlink -e "$GF_AGENT/engine-live")" == "$GF_CAND/engine" ]] \
  || { echo 'FAIL: return to a previously live engine did not flip' >&2; exit 1; }
grep -Fq "EVAL-SKIP engine $candidate_sha: returning to a previously live engine" "$GF_RUNTIME/scheduler.log" \
  || { echo 'FAIL: previously-live return did not log EVAL-SKIP' >&2; exit 1; }
[[ ! -s "$GF_ROOT/gate-calls" ]] \
  || { echo 'FAIL: eval ran on a return to a previously live engine' >&2; exit 1; }
[[ ! -e "$GF_AGENT/engine-versions/.eval-on-pin-$candidate_sha.json" ]] \
  || { echo 'FAIL: previously-live return left eval gate state behind' >&2; exit 1; }

factory_host="$test_env_root/factory-host"
alpha_state="$test_env_root/factory-alpha"
beta_state="$test_env_root/factory-beta"
alpha_target="$alpha_state/checkout"
beta_target="$beta_state/checkout"
alpha_old=$(printf 'a%.0s' {1..40})
alpha_new=$(printf 'b%.0s' {1..40})
beta_old=$(printf 'c%.0s' {1..40})
factory_registry="$factory_host/factories.json"
export ZF_REPO=ZenoWangzy/zenoforge
factory_supervisor="$alpha_state/.scratch-supervisor"
factory_host_state="$alpha_state/hosts/host-one"
factory_runtime="$factory_host_state/.scratch-supervisor/autopi"
factory_loadavg="$test_env_root/factory-proc/loadavg"
factory_memory_pressure="$test_env_root/factory-proc/pressure/memory"
mkdir -p "$factory_host" "$alpha_target/.zenoforge" "$alpha_target/bin" "$beta_target" "$factory_runtime" \
  "$test_env_root/factory-proc/pressure" "$alpha_state/engine-versions/$alpha_old/engine" \
  "$alpha_state/engine-versions/$alpha_new/engine/mac-autopilot" \
  "$factory_supervisor/autopi-versions/$alpha_old/engine/mac-autopilot" \
  "$factory_supervisor/autopi-versions/$alpha_new/engine/mac-autopilot" \
  "$beta_state/engine-versions/$beta_old/engine"
git init -q "$alpha_target"
git -C "$alpha_target" remote add origin git@github.com:owner/alpha-target.git
git init -q "$beta_target"
git -C "$beta_target" remote add origin git@github.com:owner/beta-target.git
printf '{"hook":"bin/build","engine":"%s"}\n' "$alpha_new" > "$alpha_target/.zenoforge/build.json"
jq -n --arg alpha "$alpha_state" --arg beta "$beta_state" --arg alpha_engine "$alpha_new" \
  '{schema_version:1,factories:[
    {name:"alpha",target_repository:"owner/alpha-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:$alpha_engine,state_root:$alpha,control_record:($alpha+"/PAUSE")},
    {name:"beta",target_repository:"owner/beta-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"stable",state_root:$beta,control_record:($beta+"/PAUSE")}]}' \
  > "$factory_registry"
cp "$here/mac-autopilot/engine-canary.sh" "$alpha_state/engine-versions/$alpha_new/engine/mac-autopilot/"
cp "$here/mac-autopilot/config-reconcile.sh" "$alpha_state/engine-versions/$alpha_new/engine/mac-autopilot/"
cp "$here/mac-autopilot/runtime-env.sh" "$alpha_state/engine-versions/$alpha_new/engine/mac-autopilot/"
cp "$here/mac-autopilot/runtime-paths.sh" "$alpha_state/engine-versions/$alpha_new/engine/mac-autopilot/"
mkdir -p "$alpha_state/engine-versions/$alpha_new/engine/lib.d"
cp "$here/lib.d/scheduler-log.sh" "$alpha_state/engine-versions/$alpha_new/engine/lib.d/"
cp "$here/lib.d/repo-state-scope.sh" "$alpha_state/engine-versions/$alpha_new/engine/lib.d/"
cp "$here/platform-env.sh" "$alpha_state/engine-versions/$alpha_new/engine/"
cp "$here/proc.sh" "$alpha_state/engine-versions/$alpha_new/engine/"
cp "$here/config.sh" "$alpha_state/engine-versions/$alpha_new/engine/"
cat > "$alpha_state/engine-versions/$alpha_old/engine/lib.sh" <<'LIB'
supervisor_inbox_append_once() {
  local key="$1"
  grep -Fq -- "$key" "$AGENT_HOME/supervisor-inbox" 2>/dev/null && return 0
  printf '%s\n' "$2" >> "$AGENT_HOME/supervisor-inbox"
}
LIB
cat > "$alpha_state/engine-versions/$alpha_old/engine/engine-sync.sh" <<'CHECK'
#!/usr/bin/env bash
[[ "$#" == 2 && "$1" == --check && -d "$2" ]]
CHECK
chmod +x "$alpha_state/engine-versions/$alpha_old/engine/engine-sync.sh"
printf '{"engine":{"canary_ticks":2}}\n' > "$factory_runtime/config.json"
cat > "$alpha_target/bin/build" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --converge)
    printf 'converge\n' >> "$AGENT_HOME/hook.calls"
    ln -sfn "engine-versions/$ZF_BUILD_ENGINE/engine" "$AGENT_HOME/.engine-live.$$"
    mv -Tf "$AGENT_HOME/.engine-live.$$" "$ZF_ENGINE_LIVE"
    ln -sfn "$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi-versions/$ZF_BUILD_ENGINE/engine/mac-autopilot" \
      "$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.$$"
    mv -Tf "$MAC_AUTOPILOT_SUPERVISOR_DIR/.autopi-live.$$" "$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi-live"
    ;;
  --check) printf 'check\n' >> "$AGENT_HOME/hook.calls" ;;
esac
HOOK
chmod +x "$alpha_target/bin/build"
ln -s "engine-versions/$alpha_old/engine" "$alpha_state/engine-live"
ln -s "autopi-versions/$alpha_old/engine/mac-autopilot" "$factory_supervisor/autopi-live"
ln -s "engine-versions/$beta_old/engine" "$beta_state/engine-live"
printf '0.1 0.1 0.1 1/1 1\n' > "$factory_loadavg"
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' \
  > "$factory_memory_pressure"
factory_runtime_env() {
  local name="$1" state="$2"
  env HOME="$factory_host/home" AGENT_HOME="$factory_host" ZF_FACTORY_CONFIG_FILE="$factory_registry" \
    ZF_HOST_ID=host-one ZF_FACTORY_NAME="$name" ZF_ENGINE_DIR="$here" bash -c \
    'source "$1/mac-autopilot/runtime-env.sh"; printf "%s|%s|%s|%s|%s|%s|%s" \
      "$ZF_ENGINE_CHANNEL" "$ZF_STATE_HOME" "$ZF_ENGINE_DIR" "$ZF_REPO_DIR" "$MAC_AUTOPILOT_SUPERVISOR_DIR" \
      "$MAC_AUTOPILOT_RUNTIME_DIR" "$AUTOPILOT_PAUSE_FILE"' _ "$here"
}
alpha_runtime="$(factory_runtime_env alpha "$alpha_state")"
beta_runtime="$(factory_runtime_env beta "$beta_state")"
[[ "$alpha_runtime" == "$alpha_new|$alpha_state|$alpha_state/engine-live|$alpha_target|$alpha_state/.scratch-supervisor|$factory_runtime|$alpha_state/PAUSE" ]] \
  || { printf 'FAIL: alpha runtime did not resolve through alpha identity: %s\n' "$alpha_runtime" >&2; exit 1; }
[[ "$beta_runtime" == "stable|$beta_state|$beta_state/engine-live|$beta_state/checkout|$beta_state/.scratch-supervisor|$beta_state/hosts/host-one/.scratch-supervisor/autopi|$beta_state/PAUSE" ]] \
  || { printf 'FAIL: beta runtime did not resolve through beta identity: %s\n' "$beta_runtime" >&2; exit 1; }
if factory_output="$(env HOME="$factory_host/home" AGENT_HOME="$factory_host" ZF_HOST_ID=host-one ZF_FACTORY_NAME=alpha \
  ZF_FACTORY_CONFIG_FILE="$factory_registry" ZF_CONFIG_ROOT="$beta_target/.zenoforge" \
  bash -c 'source "$1/mac-autopilot/runtime-env.sh"' _ "$here" 2>&1)"; then
  printf 'FAIL: runtime accepted a config root from another factory\n' >&2
  exit 1
fi
[[ "$factory_output" == *'runtime config root does not match selected factory checkout'* ]] \
  || { printf 'FAIL: mismatched runtime config root refusal was unclear: %s\n' "$factory_output" >&2; exit 1; }
if factory_output="$(env -u ZF_FACTORY_NAME HOME="$factory_host/home" AGENT_HOME="$factory_host" \
  ZF_FACTORY_CONFIG_FILE="$factory_registry" "$here/engine-sync.sh" --converge 2>&1)"; then
  printf 'FAIL: engine sync accepted a missing factory identity\n' >&2
  exit 1
fi
[[ "$factory_output" == *'factory <unset>: identity is required'* ]] \
  || { printf 'FAIL: missing factory identity refusal was unclear: %s\n' "$factory_output" >&2; exit 1; }
git -C "$alpha_target" remote set-url origin git@github.com:owner/beta-target.git
if factory_output="$(env HOME="$factory_host/home" AGENT_HOME="$factory_host" ZF_HOST_ID=host-one ZF_FACTORY_NAME=alpha \
  ZF_FACTORY_CONFIG_FILE="$factory_registry" "$here/engine-sync.sh" --converge 2>&1)"; then
  printf 'FAIL: engine sync accepted a checkout for another factory target\n' >&2
  exit 1
fi
[[ "$factory_output" == *'factory alpha: target checkout does not match configured repository owner/alpha-target'* ]] \
  || { printf 'FAIL: mismatched target refusal was unclear: %s\n' "$factory_output" >&2; exit 1; }
[[ "$(readlink "$alpha_state/engine-live")" == engine-versions/$alpha_old/engine && ! -e "$alpha_state/hook.calls" ]] \
  || { echo 'FAIL: mismatched target reached the build hook or changed alpha live state' >&2; exit 1; }
git -C "$alpha_target" remote set-url origin git@github.com:owner/alpha-target.git
if factory_output="$(env HOME="$factory_host/home" AGENT_HOME="$factory_host" ZF_HOST_ID=host-one ZF_FACTORY_NAME=alpha \
  ZF_FACTORY_CONFIG_FILE="$factory_registry" ZF_BUILD_ENGINE="$beta_old" "$here/engine-sync.sh" --converge 2>&1)"; then
  printf 'FAIL: engine sync accepted an engine selection outside alpha identity\n' >&2
  exit 1
fi
[[ "$factory_output" == *'factory alpha: requested engine does not match selector'* ]] \
  || { printf 'FAIL: mismatched engine refusal was unclear: %s\n' "$factory_output" >&2; exit 1; }
[[ "$(readlink "$alpha_state/engine-live")" == engine-versions/$alpha_old/engine && ! -e "$alpha_state/hook.calls" ]] \
  || { echo 'FAIL: mismatched engine selector reached the build hook or changed alpha live state' >&2; exit 1; }
multi_canary() {
  env HOME="$factory_host/home" AGENT_HOME="$alpha_state" ZF_FACTORY_NAME=alpha \
    ZF_HOST_ID=host-one ZF_FACTORY_CONFIG_FILE="$factory_registry" ZF_CANARY_PROC_LOADAVG="$factory_loadavg" \
    ZF_CANARY_PROC_MEMORY_PRESSURE="$factory_memory_pressure" \
    bash "$here/mac-autopilot/engine-canary.sh" "$@"
}
multi_slow_tick() {
  multi_canary tick-begin
  if [[ -n "${1:-}" ]]; then
    printf '[2026-12-03T00:00:00Z] %s\n' "$1" >> "$factory_runtime/scheduler.log"
    printf '%s\n' "$1" >> "$factory_runtime/loop.out"
  fi
  printf '[2026-12-03T00:00:01Z] tick done units=0\n' >> "$factory_runtime/scheduler.log"
  multi_canary tick-complete
}
multi_slow_tick
multi_slow_tick
env HOME="$factory_host/home" AGENT_HOME="$factory_host" ZF_HOST_ID=host-one ZF_FACTORY_NAME=alpha \
  ZF_FACTORY_CONFIG_FILE="$factory_registry" "$here/engine-sync.sh" --converge >/dev/null
multi_slow_tick 'jqf error (rc=5) in f: invalid regular expression'
[[ "$(readlink -e "$alpha_state/engine-live")" == "$alpha_state/engine-versions/$alpha_old/engine" ]] \
  || { echo 'FAIL: alpha rollback did not restore alpha engine-live' >&2; exit 1; }
[[ "$(readlink -e "$beta_state/engine-live")" == "$beta_state/engine-versions/$beta_old/engine" ]] \
  || { echo 'FAIL: alpha rollback changed beta engine-live' >&2; exit 1; }
[[ -e "$alpha_state/engine-versions/.failed-$alpha_new" && ! -e "$beta_state/engine-versions/.failed-$alpha_new" ]] \
  || { echo 'FAIL: alpha rollback state was not isolated from beta' >&2; exit 1; }
mkdir -p "$beta_target/.zenoforge" "$beta_target/bin"
printf '{"hook":"bin/build","engine":"%s"}\n' "$alpha_new" > "$beta_target/.zenoforge/build.json"
cat > "$beta_target/bin/build" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s|%s|%s\n' "$ZF_BUILD_ENGINE" "${ZF_ENGINE_SELECTION:-}" "$*" >> "$AGENT_HOME/runtime-pin-build.calls"
HOOK
chmod +x "$beta_target/bin/build"
if ! runtime_pin_build_output="$(env HOME="$factory_host/home" AGENT_HOME="$factory_host" ZF_HOST_ID=host-one \
  ZF_FACTORY_NAME=beta ZF_FACTORY_CONFIG_FILE="$factory_registry" ZF_ENGINE_SYNC_ACTIVE_PIN=1 \
  ZF_BUILD_ENGINE="$beta_old" "$here/engine-sync.sh" --build "$beta_old" "$beta_old" \
  --out "$test_env_root/runtime-pin-build" 2>&1)"; then
  printf 'FAIL: runtime build refused the active pin under a factory alias: %s\n' "$runtime_pin_build_output" >&2
  exit 1
fi
grep -Fqx "$beta_old|$beta_old|--build $beta_old $beta_old --out $test_env_root/runtime-pin-build" \
  "$beta_state/runtime-pin-build.calls" \
  || { echo 'FAIL: factory alias runtime build did not use the active engine pin' >&2; exit 1; }
echo 'engine-sync.test.sh: canary, rollback, factory isolation and eval-on-pin PASS'
