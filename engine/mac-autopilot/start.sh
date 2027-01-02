#!/usr/bin/env bash
# autopilot 启动：发布 commit-pinned 代码版本 → 起常驻 loop（scheduler/bell/zombie）。
#   --sync-only  只发布版本与默认 config，不启动任何 loop（接管/预演用）。
# 已安装 systemd 用户单元（ops/host-units/zenoforge-autopilot-*.service）时交给 systemd 托管，
# 否则回退 nohup。看板只打印绝对路径，不自动打开桌面窗口。
set -euo pipefail
# Capture the caller's ZF_ENGINE_DIR before runtime-env.sh (platform-env.sh) derives an internal one;
# the branch detection below must react to what the caller set, not to that derivation.
ZF_ENGINE_DIR_EXTERNAL="${ZF_ENGINE_DIR:-}"
SRC="$(cd "$(dirname "$0")" && pwd -P)"
source "$SRC/runtime-env.sh"
ZF_ENGINE_REPO_DIR_EXTERNAL="${ZF_ENGINE_REPO_DIR:-}"
RUN="$MAC_AUTOPILOT_SUPERVISOR_DIR"
A="$MAC_AUTOPILOT_RUNTIME_DIR"
LIVE="$RUN/autopi-live"
VERSIONS="$RUN/autopi-versions"
# --sync-only 从 loop 的 sync_from_main 每拍重跑（loop.sh），失败时只写 loop.out；调度器日志必须点名失败的
# 步骤（10-30 起 immutable 部署的同步每拍静默失败，.synced-head 四天不动）。EXIT trap 是唯一的失败日志点，
# SYNC_STEP 由各阶段推进；成功路径不写。CLI 发布阶段在同一 trap 里追加 stage 清理。
SYNC_STEP=init
sync_fail() { # rc → 一行进 scheduler.log 并回显到 stderr（loop.out 收 stderr）
  printf '[%s] SYNC-FAIL step=%s rc=%s pin=%s; live stays at %s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$SYNC_STEP" "$1" "${head:-unknown}" "${previous:-none}" \
    | scheduler_log_tee "$A/scheduler.log" >&2
}
sync_fail_on_exit() {
  local rc=$?
  if (( rc != 0 )); then sync_fail "$rc"; fi
}
trap 'sync_fail_on_exit' EXIT
SYNC_ONLY=0
[[ "${1:-}" == "--sync-only" ]] && SYNC_ONLY=1
mkdir -p "$A/alerts" "$VERSIONS"
# The pin is a worktree of the engine repository: the target checkout by default, or ZF_ENGINE_REPO_DIR when set.
# Keep discovering the repository from an externally supplied engine directory for existing deployments.
# An engine outside every git work tree is an immutable version directory (engine-versions/<id>/engine, Line B): there is
# nothing to pin, the directory is the pin. Its engine-sync entry checks the version before the live pointer follows it.
# The zenoforge CLI is the other non-git case: it links ~/.zenoforge/engine/<version> into the checkout as engine/
# (untracked), so git has nothing to archive. CLI_LINK pins by that version's directory name and copies the linked version.
ENGINE_REPO="${ZF_ENGINE_REPO_DIR_EXTERNAL:-${ZF_REPO_DIR:-$MAC_AUTOPILOT_ROOT}}" ENGINE_REL=engine IMMUTABLE=0 CLI_LINK=0
engine_dir="${ZF_ENGINE_DIR_EXTERNAL:-$(cd "$SRC/.." && pwd -P)}"
if [[ -L "$MAC_AUTOPILOT_ROOT/engine" && -z "$ZF_ENGINE_DIR_EXTERNAL" ]]; then
  # The installed version can itself sit below an unrelated Git checkout.
  # The checkout's engine link is authoritative, not Git's ancestor discovery.
  CLI_LINK=1
elif ! git -C "$engine_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  IMMUTABLE=1 ENGINE_REL=. ZF_ENGINE_DIR="$engine_dir"
  export ZF_ENGINE_DIR
elif [[ -n "$ZF_ENGINE_DIR_EXTERNAL" ]]; then
  ENGINE_REPO="${ZF_ENGINE_REPO_DIR_EXTERNAL:-$(git -C "$ZF_ENGINE_DIR" rev-parse --show-toplevel)}"
  ENGINE_REL="$(git -C "$ZF_ENGINE_DIR" rev-parse --show-prefix)"; ENGINE_REL="${ENGINE_REL%/}"
  export ZF_ENGINE_DIR # the pin self-check runs the scheduler in child shells
fi
ZF_ENGINE_REPO_DIR="$ENGINE_REPO"
export ZF_ENGINE_REPO_DIR
if (( IMMUTABLE )); then
  head="$(basename "$(dirname "$(readlink -f "$engine_dir")")")" version="$engine_dir" # the version id
else
  if (( CLI_LINK )); then head="$(basename -- "$engine_dir")"; else head="$(git -C "$ENGINE_REPO" rev-parse HEAD)"; fi
  version="$VERSIONS/$head"
fi
if (( ! IMMUTABLE )) && [[ ! -d "$version" ]]; then
  SYNC_STEP=publish
  if (( CLI_LINK )); then
    # CLI install: engine/ is an untracked link to an engine version, so a worktree of this checkout would not
    # contain it. Copy the linked version, and the skills its checkout keeps next to engine/.
    stage="$(mktemp -d "$VERSIONS/.stage.XXXXXX")"
    trap 'rc=$?; rm -rf -- "$stage"; if (( rc != 0 )); then sync_fail "$rc"; fi' EXIT
    mkdir "$stage/engine"
    tar -c -C "$MAC_AUTOPILOT_ROOT/engine/" . | tar -x -C "$stage/engine"
    skills="$(cd -P "$MAC_AUTOPILOT_ROOT/engine/.." && pwd)/.agents/skills"
    [[ -d "$skills" ]] && { mkdir -p "$stage/.agents"; cp -R "$skills" "$stage/.agents/skills"; }
    mv "$stage" "$version"
    trap 'sync_fail_on_exit' EXIT
  else
    # Full-tree pinned worktree, objects shared with the live checkout; no copy list can miss files
    # again (10-29: the archive list missed verification-plan-runtime.sh, #4618, and
    # engine/ci/pr-required-aggregate.mjs, 8fb5cdbc3 — ~2h with zero merges). --lock, and the reason
    # names the scheduler unit: worktree-lifecycle's reaper releases bare locks after 24h but never
    # a lock owned by the live unit (10-25 the lane deleted three unlocked detached worker worktrees).
    git -C "$ENGINE_REPO" worktree add --detach --lock \
      --reason "autopi pin: unit=${UNIT_PREFIX}-autopilot-scheduler.service" "$version" "$head"
  fi
fi
active_engine_sha=''
if (( IMMUTABLE )); then
  SYNC_STEP=build
  active_engine_sha="$(bash "$engine_dir/engine-pin.sh" current)" || exit 1
  product_sha="$(git -C "$MAC_AUTOPILOT_ROOT" rev-parse HEAD)" || exit 1
  engine_versions="$AGENT_HOME/engine-versions"
  mkdir -p "$engine_versions"
  if ! build_output="$(env ZF_REPO_DIR="$MAC_AUTOPILOT_ROOT" ZF_BUILD_ENGINE="$active_engine_sha" \
    ZF_ENGINE_SELECTION="$active_engine_sha" ZF_ENGINE_SYNC_ACTIVE_PIN=1 \
    "$engine_dir/engine-sync.sh" --build "$active_engine_sha" "$product_sha" --out "$engine_versions" 2>&1)"; then
    printf '%s\n' "$build_output" >&2
    exit 1
  fi
  version="$(awk '
    /^pin-build: / {
      result = $0
      sub(/^pin-build: (built )?/, "", result)
      sub(/ exists$/, "", result)
    }
    /^engine-sync: built / {
      result = $0
      sub(/^engine-sync: built /, "", result)
      sub(/ \([^)]*\); report .*$/, "", result)
    }
    END { print result }
  ' <<<"$build_output")"
  [[ -n "$version" && -d "$version/engine" && -f "$version/BUILD-INFO" ]] \
    || { printf 'runtime build did not report a complete version directory; last hook output: %s\n' \
      "$(tail -n 1 <<<"$build_output")" >&2; exit 1; }
  version="$(cd -- "$version" && pwd -P)"
  built_engine_sha="$(sed -n 's/^zenoforge_sha=//p' "$version/BUILD-INFO" | head -n1)"
  built_pack_tree="$(sed -n 's/^pack_tree=//p' "$version/BUILD-INFO" | head -n1)"
  [[ "$built_engine_sha" == "$active_engine_sha" && -n "$built_pack_tree" ]] \
    || { echo 'runtime build metadata does not match the active engine pin and pack' >&2; exit 1; }
  engine_dir="$version/engine"
  ENGINE_REL=engine
  head="$(basename "$version")"
  ZF_ENGINE_DIR="$engine_dir"
  export ZF_ENGINE_DIR
fi
code="$version/$ENGINE_REL/mac-autopilot"
SYNC_STEP=config-reconcile
source "$code/config-reconcile.sh"
# The runtime template is deployment data: target config first, then the pack, then the copy shipped
# beside this script. config.sh resolves it the same way the scheduler's tick reconcile does.
template="$( ( source "$SRC/../config.sh" && zf_config_file mac-autopilot/config.template.json ) 2>/dev/null || true)"
[[ -n "$template" ]] || template="$code/config.template.json"
reconcile_event="$(reconcile_runtime_config "$template" "$A/config.json" "${ZF_ENGINE_DIR:-$MAC_AUTOPILOT_ROOT/engine}/lib.sh")"
if [[ -n "$reconcile_event" ]]; then
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$reconcile_event" | scheduler_log_tee "$A/scheduler.log"
fi
[[ -f "$A/units.json" ]] || echo '{"units":[]}' > "$A/units.json"
# 终态单元退休归档（与 scheduler.sh 的引导一致）：只增不删，历史读者合并读取。
[[ -f "$A/units-archive.json" ]] || echo '{"units":[]}' > "$A/units-archive.json"
previous="$(readlink "$LIVE" || true)"
# 切 live 指针前先让新 pin 里的 scheduler 自检（10-29 两次事故都是 pin 缺文件）。复用 scheduler
# 的 library 模式（scheduler suites 同一入口）：完整 source 四个 lib 文件，再核对 scheduler.sh
# 代码里每个 $HERE 相对引用（含 ../../ci/* 与 source 的 lib 文件）在新 pin 内真实存在。
# 文件齐全 ≠ census 可用：10-29 --latest-checks 的输出在 64 KiB 管道边界被截断，存在性检查全过。
# 所以再用 live 打开 PR 集合在新 pin 里跑一遍合并车道同一条 census 链，结果不是对象即拒绝切换；零个打开 PR 是合法的空 census（{}），读失败或格式错才是不可用。
pin_scheduler_self_check() { # version-dir → 0 = 该 pin 可以切 live
  local code="$1/$ENGINE_REL/mac-autopilot" ref
  AUTOPI_TEST_LIBRARY_ONLY=true bash "$code/scheduler.sh" || return 1
  while IFS= read -r ref; do
    [[ -e "$code/${ref#\$HERE/}" ]] || { echo "pin self-check: $1 lacks $ref" >&2; return 1; }
  done < <(grep -vE '^[[:space:]]*#' "$code/scheduler.sh" | grep -hoE '\$HERE/[A-Za-z0-9._/-]+' | sort -u)
  ( cd "$MAC_AUTOPILOT_ROOT" && AUTOPI_TEST_LIBRARY_ONLY=true bash -c '
      set -o pipefail
      source "$1/scheduler.sh"   # $HERE 落在新 pin 内，census 链用的 aggregate/jqf 都是 pin 里的这份
      A= tick_prs | pr_census_by_number | jqf -e "type == \"object\"" >/dev/null # A empty: a live read, not the 60 s shared census file (it passed a failed read, main red 2026-11-22)
    ' _ "$code" ) || { echo "pin self-check: live merge census unusable in $1" >&2; return 1; }
}
# 0 = 两个已解析的 mac-autopilot 目录跑的是同一份 engine 内容。版本目录旁的 BUILD-INFO zenoforge_sha 标识
# 构建 engine 的来源（产品 main 每动一次都会改版本 id 里的 pack/skill 分量，engine 分量不变：2026-11-03 20:01Z
# 这样一次内容未变的 engine-live 切换打断了演示 harness）。没有 BUILD-INFO 的部署退回逐文件比较。
engine_content_same() { # live-mac-autopilot new-mac-autopilot
  local live_engine new_engine live_sha new_sha live_pack new_pack
  live_engine="$(dirname -- "$1")" new_engine="$(dirname -- "$2")"
  [[ "$live_engine" == "$new_engine" ]] && return 0
  live_sha="$(sed -n 's/^zenoforge_sha=//p' "$(dirname -- "$live_engine")/BUILD-INFO" 2>/dev/null | head -n1)"
  new_sha="$(sed -n 's/^zenoforge_sha=//p' "$(dirname -- "$new_engine")/BUILD-INFO" 2>/dev/null | head -n1)"
  live_pack="$(sed -n 's/^pack_tree=//p' "$(dirname -- "$live_engine")/BUILD-INFO" 2>/dev/null | head -n1)"
  new_pack="$(sed -n 's/^pack_tree=//p' "$(dirname -- "$new_engine")/BUILD-INFO" 2>/dev/null | head -n1)"
  if [[ -n "$live_sha" && -n "$new_sha" && "$live_sha" != "$new_sha" ]]; then return 1; fi
  if [[ -n "$live_pack" && -n "$new_pack" && "$live_pack" != "$new_pack" ]]; then return 1; fi
  [[ -z "$live_sha" || -z "$new_sha" || -z "$live_pack" || -z "$new_pack" ]] || return 0
  diff -r -q "$live_engine" "$new_engine" >/dev/null 2>&1
}
if (( IMMUTABLE )); then
  # engine-sync dispatches to the target repository's build hook (build.json). An immutable engine sits in a version
  # directory, so config.sh derives ZF_REPO_DIR from that directory, not from the checkout: without the checkout's
  # path every --check dies at "build.json not found" and the loop re-runs the sync each tick (10-30 onward).
  # MAC_AUTOPILOT_ROOT is the checkout the loop runs start.sh from; hand it over explicitly.
  self_check=(env ZF_REPO_DIR="$MAC_AUTOPILOT_ROOT" ZF_BUILD_ENGINE="$active_engine_sha" \
    ZF_ENGINE_SELECTION="$active_engine_sha" ZF_ENGINE_SYNC_ACTIVE_PIN=1 \
    "$engine_dir/engine-sync.sh" --check "$version")
else
  self_check=(pin_scheduler_self_check "$version")
fi
SYNC_STEP=self-check
if ! "${self_check[@]}"; then
  exit 1 # the EXIT trap logs the one SYNC-FAIL line naming this step
fi
target="autopi-versions/$head/$ENGINE_REL/mac-autopilot"
(( ! IMMUTABLE )) || target="$version/$ENGINE_REL/mac-autopilot"
# 切 live 指针前一步：immutable 部署里产品 main 每动一次就重发布一个版本 id 并挪 engine-live，即使 engine
# 内容逐字节相同。内容未变就不切（指针保持原样，SYNC-SKIP 记一行），退出仍为 0，让 loop 记录 head 不再重跑。
skip_swap=0
if (( IMMUTABLE )) && [[ -n "$previous" ]]; then
  resolved_live="$(readlink -e -- "$LIVE" 2>/dev/null || true)"
  resolved_target="$(readlink -e -- "$target" 2>/dev/null || true)"
  if [[ -n "$resolved_live" && -n "$resolved_target" ]] \
    && engine_content_same "$resolved_live" "$resolved_target"; then
    skip_swap=1
    printf '[%s] SYNC-SKIP engine content unchanged; live stays at %s\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$resolved_live" | scheduler_log_tee "$A/scheduler.log" >&2
  fi
fi
SYNC_STEP=switch-live
if (( ! skip_swap )); then
  # Publish only a complete version; retain the prior tick's sibling files until the next switch.
  ln -sfn "$target" "$RUN/.autopi-live.$$"
  mv -Tf "$RUN/.autopi-live.$$" "$LIVE"
fi
ln -sfn ../autopi-live/dashboard.html "$A/dashboard.html"
if (( ! IMMUTABLE )) && [[ "$previous" != "$target" ]]; then
  previous="${previous#autopi-versions/}"; previous="${previous%%/*}"
  for old in "$VERSIONS"/*; do
    [[ -d "$old" && "$old" != "$version" && "${old##*/}" != "$previous" ]] || continue
    if git -C "$ENGINE_REPO" worktree list --porcelain | grep -Fxq "worktree $old"; then
      # Pinned worktrees go through unlock+remove; rm -rf would leave a stale record that
      # breaks the next pin of the same SHA.
      git -C "$ENGINE_REPO" worktree unlock "$old" 2>/dev/null || true
      git -C "$ENGINE_REPO" worktree remove "$old" 2>/dev/null || true
    else
      rm -rf -- "$old"  # archive-based copy from before full-tree pins; no worktree record exists
    fi
  done
fi
# Keep legacy code copies in autopi/ until the operator switches the installed units.
echo "synced autopilot runtime: $LIVE ($head)"
echo "dashboard: $A/dashboard.html"
(( SYNC_ONLY )) && exit 0

SYNC_STEP=units
if autopilot_manual_pause_is_valid; then
  echo "paused, not restarting"
  exit 0
fi

conflicts="$(jq -er '(.startup.conflicting_units // []) | if type=="array" and all(.[]; type=="string" and test("^[a-zA-Z0-9_@.-]+[.](service|timer)$")) then join(" ") else error("invalid startup.conflicting_units") end' "$A/config.json")"
read -ra conflicting_units <<<"$conflicts ${ZF_AUTOPILOT_CONFLICT_UNITS:-}"
for unit in "${conflicting_units[@]}"; do
  [[ "$unit" =~ ^[a-zA-Z0-9_@.-]+\.(service|timer)$ ]] || { echo "invalid conflicting unit: $unit" >&2; exit 1; }
  if systemctl --user is-active --quiet "$unit"; then
    echo "native startup refused: drain the conflicting dispatcher $unit first" >&2
    exit 1
  else
    status=$?
    [[ "$status" == 3 || "$status" == 4 ]] || { echo "cannot check conflicting dispatcher $unit" >&2; exit 1; }
  fi
done
unit_templates=("$code/../systemd/templates/"*-autopilot-*.service.in)
UNITS=() UNIT_ENTRIES=()
for template in "${unit_templates[@]}"; do
  [[ -f "$template" ]] || continue
  unit_name="${template##*/}"
  unit_name="${unit_name%.service.in}"
  [[ "$unit_name" != zenoforge-* ]] || unit_name="${UNIT_PREFIX}-${unit_name#zenoforge-}"
  unit_entry="$(sed -n 's/^ExecStart=//p' "$template" | tail -n 1)"
  [[ -n "$unit_entry" && "$unit_entry" == *@LIVE@* ]] || { echo "native unit template has no live entrypoint: $template" >&2; exit 1; }
  UNITS+=("$unit_name.service")
  UNIT_ENTRIES+=("${unit_entry//@LIVE@/$LIVE}")
done
systemd_unit_ok() {
  local unit="$1" entry="$2" require_running="$3" info fragment exec_start active substate main_pid
  info="$(systemctl --user show "$unit" -p FragmentPath -p ExecStart -p ActiveState -p SubState -p MainPID 2>/dev/null)" || return 1
  fragment="$(sed -n 's/^FragmentPath=//p' <<<"$info")"
  exec_start="$(sed -n 's/^ExecStart=//p' <<<"$info")"
  [[ -n "$fragment" && "$fragment" != *"/systemd/transient/"* && -f "$fragment" ]] || return 1
  [[ "$exec_start" == *"path=$entry ; argv[]=$entry ;"* ||
     "$exec_start" == *"path=/bin/bash ; argv[]=/bin/bash $entry ;"* ||
     "$exec_start" == *"path=/usr/bin/bash ; argv[]=/usr/bin/bash $entry ;"* ]] || return 1
  [[ "$require_running" == 1 ]] || return 0
  active="$(sed -n 's/^ActiveState=//p' <<<"$info")"
  substate="$(sed -n 's/^SubState=//p' <<<"$info")"
  main_pid="$(sed -n 's/^MainPID=//p' <<<"$info")"
  [[ "$active" == active && "$substate" == running && "$main_pid" =~ ^[1-9][0-9]*$ ]] \
    && kill -0 "$main_pid" 2>/dev/null
}
if ((${#UNITS[@]} > 0)) && command -v systemctl >/dev/null 2>&1; then
  native_found=0
  native_missing=()
  for unit in "${UNITS[@]}"; do
    if systemctl --user cat "$unit" >/dev/null 2>&1; then
      native_found=$((native_found + 1))
    else
      native_missing+=("$unit")
    fi
  done
  if (( native_found > 0 )); then
    ((${#native_missing[@]} == 0)) || { echo "native systemd unit set is incomplete: ${native_missing[*]}" >&2; exit 1; }
    for ((i = 0; i < ${#UNITS[@]}; i++)); do
      unit="${UNITS[$i]}"; unit_entry="${UNIT_ENTRIES[$i]}"
      systemd_unit_ok "$unit" "$unit_entry" 0 \
        || { echo "native systemd unit is temporary or uses a conflicting entrypoint: $unit expected $unit_entry" >&2; exit 1; }
    done
    systemctl --user restart "${UNITS[@]}" \
      || { echo "native systemd unit restart failed: ${UNITS[*]}" >&2; exit 1; }
    for ((i = 0; i < ${#UNITS[@]}; i++)); do
      unit="${UNITS[$i]}"; unit_entry="${UNIT_ENTRIES[$i]}"
      systemd_unit_ok "$unit" "$unit_entry" 1 \
        || { echo "native systemd unit failed startup verification: $unit expected $unit_entry" >&2; exit 1; }
    done
    echo "restarted and verified systemd units: ${UNITS[*]}"
    exit 0
  fi
fi
if [[ "${ZF_RUNNER:-}" == systemd && "${#conflicting_units[@]}" -gt 0 ]]; then
  echo "native systemd units missing, refusing a second scheduler" >&2
  exit 1
fi
for loop in loop.sh bell-loop.sh zombie-loop.sh; do
  pkill -f "autopi(-live)?/${loop//./[.]}" 2>/dev/null || true  # legacy autopi/ copies too, until they are removed
done
sleep 1
for loop in loop.sh bell-loop.sh; do
  [[ -f "$LIVE/$loop" ]] || { echo "$loop not in $LIVE: not started" >&2; continue; }
  nohup bash "$LIVE/$loop" >/dev/null 2>&1 </dev/null &
  echo "$!" > "$A/${loop%.sh}.pid"
  echo "$loop pid $!"
done
zombie_loop=""
if declare -F zf_config_file >/dev/null; then
  zombie_loop="$(zf_config_file mac-autopilot/zombie-loop.sh 2>/dev/null || true)"
fi
[[ -n "$zombie_loop" ]] || zombie_loop="$LIVE/zombie-loop.sh"
if [[ -f "$zombie_loop" ]]; then
  nohup bash "$zombie_loop" >/dev/null 2>&1 </dev/null &
  echo "$!" > "$A/zombie-loop.pid"
  echo "zombie-loop.sh pid $!"
else
  echo "zombie-loop.sh not found: not started" >&2
fi
