#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/../.." && pwd -P)"
fail() { echo "start-sync-only.test.sh: $*" >&2; exit 1; }
fixture="$test_env_root/start-sync-only"
home="$fixture/agent-home"
root="$fixture/repo"
sup="$root/.scratch-supervisor"
state="$sup/autopi"
mkdir -p "$home/engine-versions" "$state" "$fixture/bin" "$root/.zenoforge/build/pack"
export AGENT_HOME="$home"
for tool in pkill systemctl nohup; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/started"\nexit 1\n' "$tool" "$fixture" > "$fixture/bin/$tool"
done
cat > "$fixture/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s' '[{"number":1,"headRefOid":"1111111111111111111111111111111111111111","headRefName":"agent/issue-1","baseRefName":"main","isDraft":false,"title":"t","labels":[],"body":"","statusCheckRollup":[]}]'
SH
chmod +x "$fixture/bin/"*

# The engine tree every version directory and the self-check run against (same construction as start.test.sh).
stage="$fixture/engine-stage"
mkdir -p "$stage"
cp -a "$script_dir" "$stage/mac-autopilot"
copy_agent_library "$stage" mac-autopilot/scheduler.sh
mkdir -p "$stage/ci" "$stage/prompts"
cp "$repo_root/engine/ci/pr-required-aggregate.mjs" "$stage/ci/"
cp "$repo_root/engine/prompts/supervisor-arbiter.md" "$stage/prompts/"

# The product checkout: only git HEAD and the build hook config; the engine deployment is the version tree.
git -C "$root" init -q
git -C "$root" -c user.name=t -c user.email=t@e commit -qm base --allow-empty
ZF_SHA="1733$(printf '3%.0s' {1..36})"
BUILD_JSON_SHA="728a$(printf '8%.0s' {1..36})"
PACK_TREE=pack-before
printf '%s\n' "$PACK_TREE" > "$root/.zenoforge/build/pack/tree-id"
export ZF_PACK_DIR="$root/.zenoforge/build/pack"
printf '{"hook":".zenoforge/build/hook.sh","engine":"%s"}\n' "$BUILD_JSON_SHA" > "$root/.zenoforge/build.json"
hook_calls="$fixture/hook-calls"; hook_fail="$fixture/hook-fail"
export BUILD_HOOK_CALLS="$hook_calls" HOOK_FAIL_FILE="$hook_fail" \
  BUILD_HOOK_REPORT="$fixture/engine-sync-report" HOOK_OUTPUT_STYLE=pin-build
cat > "$root/.zenoforge/build/hook.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\t%s\n' "$*" "${ZF_BUILD_ENGINE:-}" >> "$BUILD_HOOK_CALLS"
case "${1:-}" in
  --build)
    [[ $# == 5 && "$4" == --out ]] || exit 2
    engine_sha="$2" product_sha="$3" out="$5"
    pack_tree="$(cat "$ZF_PACK_DIR/tree-id")"
    version="$out/$engine_sha-$pack_tree"
    if [[ ! -d "$version" ]]; then
      mkdir -p "$version/engine"
      engine_live="$(readlink -e "$AGENT_HOME/engine-live")"
      cp -a "$engine_live/." "$version/engine/"
      printf 'id=%s\nzenoforge_sha=%s\nproduct_sha=%s\npack_tree=%s\n' \
        "$(basename "$version")" "$engine_sha" "$product_sha" "$pack_tree" > "$version/BUILD-INFO"
    fi
    if [[ "$HOOK_OUTPUT_STYLE" == engine-sync ]]; then
      printf 'a\nb\nc\n' > "$version/PACK-FILES"
      printf 'engine-sync: built %s (%s pack files); report %s\n' \
        "$version" "$(wc -l < "$version/PACK-FILES")" "$BUILD_HOOK_REPORT"
    else
      printf 'pin-build: %s exists\n' "$version"
    fi
    ;;
  --check)
    version="$2"
    [[ -f "$version/BUILD-INFO" ]] || exit 1
    [[ "$(sed -n 's/^zenoforge_sha=//p' "$version/BUILD-INFO")" == "${ZF_BUILD_ENGINE:-}" ]] || exit 1
    [[ "$(sed -n 's/^pack_tree=//p' "$version/BUILD-INFO")" == "$(cat "$ZF_PACK_DIR/tree-id")" ]] || exit 1
    if [[ -e "$HOOK_FAIL_FILE" ]]; then echo "hook check failed (fixture)" >&2; exit 1; fi
    ;;
  *) exit 2 ;;
esac
SH
chmod +x "$root/.zenoforge/build/hook.sh"

make_version() { # id zenoforge_sha ；第三个参数存在时不写 BUILD-INFO（diff 回退用例）
  mkdir -p "$home/engine-versions/$1"
  cp -a "$stage" "$home/engine-versions/$1/engine"
  [[ $# -ge 3 ]] || printf 'id=%s\nzenoforge_sha=%s\nproduct_sha=cccccccccccccccccccccccccccccccccccccccc\n' "$1" "$2" \
    > "$home/engine-versions/$1/BUILD-INFO"
  if [[ $# -lt 3 ]]; then printf 'pack_tree=%s\n' "$PACK_TREE" >> "$home/engine-versions/$1/BUILD-INFO"; fi
}
engine_live_at() { ln -sfn "engine-versions/$1/engine" "$home/engine-live"; }

# The live loop's environment: the engine is the immutable version engine-live points at, never a checkout copy.
export MAC_AUTOPILOT_ROOT="$root"
run_sync() { # → start.sh 的退出码；输出进 fixture 日志
  PATH="$fixture/bin:$PATH" ZF_ENGINE_DIR="$home/engine-live" ZF_PACK_DIR="$root/.zenoforge/build/pack" \
    bash "$home/engine-live/mac-autopilot/start.sh" --sync-only >> "$fixture/sync-out" 2>&1 || return $?
}
sync_log_new_lines() { # before-count → scheduler.log 新增行
  tail -n "+$(( $1 + 1 ))" "$state/scheduler.log" 2>/dev/null || true
}

# 1. 干净同步退出 0；head 移动后经 loop.sh 的 sync_from_main（无 checkout engine 副本 → live runtime 的
#    start.sh）记录 .synced-head。
VID_A1=aaaaaaaaaaaa-111111111111-222222222222-333333333333
make_version "$VID_A1" "$ZF_SHA"; engine_live_at "$VID_A1"
echo 'case: target engine-sync build output'
HOOK_OUTPUT_STYLE=engine-sync
run_sync || fail "clean sync of a fresh immutable engine failed (rc=$?)"
first_target="$home/engine-versions/$ZF_SHA-$PACK_TREE/engine/mac-autopilot"
[[ "$(readlink "$sup/autopi-live")" == "$first_target" ]] \
  || fail 'start.sh did not accept the target engine-sync build line and point at its version directory'
HOOK_OUTPUT_STYLE=pin-build
[[ "$(sed -n 's/^zenoforge_sha=//p' "$home/engine-versions/$ZF_SHA-$PACK_TREE/BUILD-INFO")" == "$ZF_SHA" ]] \
  || fail 'build.json engine overrode the active engine pin'
[[ "$(sed -n 's/^pack_tree=//p' "$home/engine-versions/$ZF_SHA-$PACK_TREE/BUILD-INFO")" == "$PACK_TREE" ]] \
  || fail 'runtime build did not use the current pack tree'
grep -Fq -- "--build $ZF_SHA " "$hook_calls" || fail 'runtime build did not pass the active engine pin to the hook'
grep -Fq -- "--build $BUILD_JSON_SHA " "$hook_calls" && fail 'runtime build used the stale build.json engine'
[[ -e "$fixture/started" ]] && fail '--sync-only started a loop'
git -C "$root" -c user.name=t -c user.email=t@e commit -qm two --allow-empty
head2="$(git -C "$root" rev-parse HEAD)"
VID_A2=aaaaaaaaaaaa-444444444444-222222222222-333333333333
make_version "$VID_A2" "$ZF_SHA"; engine_live_at "$VID_A2"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$state" \
  ZF_ENGINE_DIR="$home/engine-live" ZF_PACK_DIR="$root/.zenoforge/build/pack"
AUTOPI_LOOP_LIBRARY_ONLY=true source "$script_dir/loop.sh"
sync_from_main
[[ "$(cat "$state/.synced-head" 2>/dev/null)" == "$head2" ]] || fail 'sync_from_main did not record the moved head'
grep -Fq "SYNC runtime from main $head2" "$state/scheduler.log" || fail 'successful resync not logged in scheduler.log'

# 2. 失败的步骤恰好写一行 SYNC-FAIL 并点名步骤；.synced-head 与 live 指针不动。
touch "$hook_fail"
git -C "$root" -c user.name=t -c user.email=t@e commit -qm three --allow-empty
VID_A3=aaaaaaaaaaaa-555555555555-222222222222-333333333333
make_version "$VID_A3" "$ZF_SHA"; engine_live_at "$VID_A3"
before="$(grep -c '' "$state/scheduler.log")"
live_before="$(readlink "$sup/autopi-live")"
if run_sync; then fail 'a failed engine self-check passed the sync'; fi
new_fail_lines="$(sync_log_new_lines "$before" | grep -c 'SYNC-FAIL step=self-check' || true)"
[[ "$new_fail_lines" == 1 ]] || fail "expected exactly one SYNC-FAIL step=self-check line, got $new_fail_lines"
[[ "$(cat "$state/.synced-head")" == "$head2" ]] || fail 'a failed sync advanced .synced-head'
[[ "$(readlink "$sup/autopi-live")" == "$live_before" ]] || fail 'a failed sync moved the live pointer'
rm -f "$hook_fail"; engine_live_at "$VID_A2"

# 3. engine 内容未变（BUILD-INFO zenoforge_sha 相同；或无 BUILD-INFO 时目录树相同）不切 live 指针；
#    engine 真变了才切。
ln -sfn "$home/engine-versions/$VID_A1/engine/mac-autopilot" "$sup/autopi-live"
: > "$state/scheduler.log"
run_sync || fail "sync of an engine-identical version failed (rc=$?)"
[[ "$(readlink "$sup/autopi-live")" == "$home/engine-versions/$VID_A1/engine/mac-autopilot" ]] \
  || fail 'engine-identical sync swapped the live pointer'
grep -Fq 'SYNC-SKIP engine content unchanged' "$state/scheduler.log" || fail 'engine-identical sync did not log the skip'
PACK_TREE=pack-after
printf '%s\n' "$PACK_TREE" > "$root/.zenoforge/build/pack/tree-id"
ln -sfn "$home/engine-versions/$VID_A2/engine/mac-autopilot" "$sup/autopi-live"
: > "$state/scheduler.log"
run_sync || fail "sync of a pack-only change failed (rc=$?)"
pack_target="$home/engine-versions/$ZF_SHA-$PACK_TREE/engine/mac-autopilot"
[[ "$(readlink "$sup/autopi-live")" == "$pack_target" ]] || fail 'a pack_tree change did not switch live'
grep -Fq 'SYNC-SKIP engine content unchanged' "$state/scheduler.log" && fail 'a pack_tree change was skipped'
: > "$state/scheduler.log"
run_sync || fail "sync of identical engine and pack failed (rc=$?)"
[[ "$(readlink "$sup/autopi-live")" == "$pack_target" ]] || fail 'identical engine and pack moved live'
grep -Fq 'SYNC-SKIP engine content unchanged' "$state/scheduler.log" || fail 'identical engine and pack did not log the skip'
VID_B=bbbbbbbbbbbb-444444444444-222222222222-333333333333
make_version "$VID_B" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; engine_live_at "$VID_B"
: > "$state/scheduler.log"
run_sync || fail "sync of a changed engine failed (rc=$?)"
[[ "$(readlink "$sup/autopi-live")" == "$home/engine-versions/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-$PACK_TREE/engine/mac-autopilot" ]] \
  || fail 'a real engine change did not switch live'
grep -Fq 'SYNC-SKIP engine content unchanged' "$state/scheduler.log" && fail 'a real engine change was skipped'
VID_C1="$(printf 'c%.0s' {1..40})"
VID_C2="$(printf 'd%.0s' {1..40})"
make_version "$VID_C1" "$ZF_SHA" no-build-info; make_version "$VID_C2" "$ZF_SHA" no-build-info
engine_live_at "$VID_C2"
ln -sfn "$home/engine-versions/$VID_C1/engine/mac-autopilot" "$sup/autopi-live"
: > "$state/scheduler.log"
run_sync || fail "sync of identical trees without BUILD-INFO failed (rc=$?)"
[[ "$(readlink "$sup/autopi-live")" == "$home/engine-versions/$VID_C1/engine/mac-autopilot" ]] \
  || fail 'identical-tree sync (no BUILD-INFO) swapped the live pointer'

retry_fixture="$fixture/sync-retry"
retry_engine="$retry_fixture/engine"
retry_repo="$retry_fixture/repo"
retry_runtime="$retry_fixture/runtime"
retry_live="$retry_fixture/live"
retry_agent="$retry_fixture/agent"
retry_pin="$(printf 'e%.0s' {1..40})"
retry_pin_next="$(printf 'f%.0s' {1..40})"
mkdir -p "$retry_engine/mac-autopilot" "$retry_repo" "$retry_runtime" "$retry_live" "$retry_agent"
git -C "$retry_repo" init -q
git -C "$retry_repo" -c user.name=t -c user.email=t@e commit -qm first --allow-empty
cat > "$retry_engine/engine-pin.sh" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == current ]] || exit 2
cat "$ACTIVE_PIN_FILE"
SH
cat > "$retry_engine/lib.sh" <<'SH'
supervisor_inbox_append_once() {
  printf '%s\t%s\n' "$1" "$2" >> "$SYNC_NOTIFY_CALLS"
}
SH
cat > "$retry_live/start.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SYNC_START_CALLS"
exit "${SYNC_START_STATUS:-1}"
SH
chmod +x "$retry_engine/engine-pin.sh" "$retry_live/start.sh"
printf '%s\n' "$retry_pin" > "$retry_fixture/active-pin"
retry_calls="$retry_fixture/start-calls"
retry_notifications="$retry_fixture/notifications"
(
  AUTOPI_LOOP_LIBRARY_ONLY=true
  source "$script_dir/loop.sh"
  HERE="$retry_engine/mac-autopilot"
  A="$retry_runtime"
  LIVE="$retry_live"
  MAC_AUTOPILOT_ROOT="$retry_repo"
  AGENT_HOME="$retry_agent"
  ZF_ENGINE_DIR="$retry_engine"
  ACTIVE_PIN_FILE="$retry_fixture/active-pin"
  SYNC_START_CALLS="$retry_calls"
  SYNC_NOTIFY_CALLS="$retry_notifications"
  export HERE A LIVE MAC_AUTOPILOT_ROOT AGENT_HOME ZF_ENGINE_DIR ACTIVE_PIN_FILE SYNC_START_CALLS SYNC_NOTIFY_CALLS
  sync_from_main
  sync_from_main
  retry_head="$(git -C "$retry_repo" rev-parse HEAD)"
  [[ "$(wc -l < "$retry_calls" | tr -d '[:space:]')" == 1 ]] || fail 'same failed HEAD and engine pin retried start.sh'
  [[ "$(cat "$A/.sync-failed-key")" == "$retry_head:$retry_pin" ]] \
    || fail 'failed key did not record HEAD and active engine pin'
  [[ "$(wc -l < "$retry_notifications" | tr -d '[:space:]')" == 1 ]] \
    || fail 'same failed HEAD and engine pin was reported more than once'
  git -C "$retry_repo" -c user.name=t -c user.email=t@e commit -qm second --allow-empty
  retry_head="$(git -C "$retry_repo" rev-parse HEAD)"
  sync_from_main
  sync_from_main
  [[ "$(wc -l < "$retry_calls" | tr -d '[:space:]')" == 2 ]] || fail 'changed HEAD did not trigger one new start.sh call'
  [[ "$(wc -l < "$retry_notifications" | tr -d '[:space:]')" == 2 ]] \
    || fail 'changed HEAD failure was not reported once'
  printf '%s\n' "$retry_pin_next" > "$ACTIVE_PIN_FILE"
  sync_from_main
  sync_from_main
  [[ "$(wc -l < "$retry_calls" | tr -d '[:space:]')" == 3 ]] || fail 'changed active pin did not trigger one new start.sh call'
  [[ "$(wc -l < "$retry_notifications" | tr -d '[:space:]')" == 3 ]] \
    || fail 'changed active pin failure was not reported once'
  [[ "$(cut -f1 "$retry_notifications" | sort -u | wc -l | tr -d '[:space:]')" == 3 ]] \
    || fail 'failure notifications did not use distinct HEAD and pin keys'
  [[ "$(cat "$A/.sync-failed-key")" == "$retry_head:$retry_pin_next" ]] \
    || fail 'updated failed key did not record the active pin change'
)

unknown_fixture="$fixture/unknown-pin"
unknown_repo="$unknown_fixture/repo"
unknown_engine="$unknown_fixture/engine"
unknown_live="$unknown_fixture/live"
unknown_runtime="$unknown_fixture/runtime"
unknown_agent="$unknown_fixture/agent"
mkdir -p "$unknown_repo" "$unknown_engine/mac-autopilot" "$unknown_live" "$unknown_runtime" "$unknown_agent"
git -C "$unknown_repo" init -q
git -C "$unknown_repo" -c user.name=t -c user.email=t@e commit -qm first --allow-empty
cat > "$unknown_engine/engine-pin.sh" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == current && -r "${ACTIVE_PIN_FILE:-}" ]] || exit 1
cat -- "$ACTIVE_PIN_FILE"
SH
cat > "$unknown_engine/lib.sh" <<'SH'
supervisor_inbox_append_once() {
  printf '%s\t%s\n' "$1" "$2" >> "$SYNC_NOTIFY_CALLS"
}
SH
cat > "$unknown_live/start.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SYNC_START_CALLS"
exit "${SYNC_START_STATUS:-17}"
SH
chmod +x "$unknown_engine/engine-pin.sh" "$unknown_live/start.sh"
unknown_calls="$unknown_fixture/start-calls"
unknown_notifications="$unknown_fixture/notifications"
: > "$unknown_calls"
: > "$unknown_notifications"
: > "$unknown_runtime/scheduler.log"
unknown_failures=()
(
  AUTOPI_LOOP_LIBRARY_ONLY=true source "$script_dir/loop.sh"
  HERE="$unknown_engine/mac-autopilot"
  A="$unknown_runtime"
  LIVE="$unknown_live"
  MAC_AUTOPILOT_ROOT="$unknown_repo"
  AGENT_HOME="$unknown_agent"
  ACTIVE_PIN_FILE="$unknown_fixture/missing-active-pin"
  SYNC_START_CALLS="$unknown_calls"
  SYNC_NOTIFY_CALLS="$unknown_notifications"
  export HERE A LIVE MAC_AUTOPILOT_ROOT AGENT_HOME ACTIVE_PIN_FILE SYNC_START_CALLS SYNC_NOTIFY_CALLS
  sync_from_main
  unknown_head="$(git -C "$unknown_repo" rev-parse HEAD)"
  [[ "$(wc -l < "$unknown_calls" | tr -d '[:space:]')" == 1 ]] \
    || unknown_failures+=("unreadable active pin skipped start.sh --sync-only")
  [[ ! -e "$A/.sync-failed-key" ]] || unknown_failures+=("unreadable active pin wrote a failed key")
  [[ "$(grep -Fc 'SYNC-FAIL runtime from main' "$A/scheduler.log" || true)" == 1 ]] \
    || unknown_failures+=("unreadable active pin did not log one sync failure")
  grep -Fq "SYNC-FAIL runtime from main key=$unknown_head rc=17" "$A/scheduler.log" \
    || unknown_failures+=("unreadable active pin did not use HEAD alone in the failure log")
  [[ "$(wc -l < "$unknown_notifications" | tr -d '[:space:]')" == 1 ]] \
    || unknown_failures+=("unreadable active pin failure was not reported once")
  grep -Fq 'pin=unknown rc=17' "$unknown_notifications" \
    || unknown_failures+=("unknown-pin report did not identify the missing pin")
  ! grep -Fq "$unknown_head" "$unknown_notifications" \
    || unknown_failures+=("unknown-pin report used HEAD outside the failure log")

  printf '%s:%s\n' "$unknown_head" "$(printf '9%.0s' {1..40})" > "$A/.sync-failed-key"
  git -C "$unknown_repo" -c user.name=t -c user.email=t@e commit -qm second --allow-empty
  unknown_next_head="$(git -C "$unknown_repo" rev-parse HEAD)"
  : > "$ACTIVE_PIN_FILE"
  SYNC_START_STATUS=0 sync_from_main
  [[ "$(wc -l < "$unknown_calls" | tr -d '[:space:]')" == 2 ]] \
    || unknown_failures+=("successful sync after a recorded failure did not run start.sh")
  [[ ! -e "$A/.sync-failed-key" ]] || unknown_failures+=("successful sync did not clear the recorded failure")
  [[ "$(cat "$A/.synced-head" 2>/dev/null || true)" == "$unknown_next_head" ]] \
    || unknown_failures+=("successful sync after a recorded failure did not record the new HEAD")
  [[ "$(grep -Fc 'SYNC runtime from main' "$A/scheduler.log" || true)" == 1 ]] \
    || unknown_failures+=("successful sync after a recorded failure was not logged once")

  if ((${#unknown_failures[@]})); then
    printf 'start-sync-only.test.sh: FAIL: %s\n' "${unknown_failures[@]}" >&2
    exit 1
  fi
)

echo 'start-sync-only.test.sh: PASS'
