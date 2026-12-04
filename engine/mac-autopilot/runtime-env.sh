#!/usr/bin/env bash
# autopilot 运行环境：解析路径、补 PATH、提供可移植的时间/通知/OOM 证据工具。
# repo、commit-pinned 版本与过渡期的旧 autopi 副本都可 source；
# 环境变量显式给出的路径优先（测试与 systemd 单元用）。
_ap_here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
_ap_factory_config_file="${ZF_FACTORY_CONFIG_FILE:-${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}/factories.json}"
_ap_repo_dir_was_set="${ZF_REPO_DIR+x}"
_ap_repo_dir_value="${ZF_REPO_DIR-}"
_ap_config_root_was_set="${ZF_CONFIG_ROOT+x}"
_ap_config_root_value="${ZF_CONFIG_ROOT-}"
_ap_config_root_was_derived=0
[[ -z "${_AGENT_CONFIG_ROOT_DERIVED:-}" || "${ZF_CONFIG_ROOT:-}" != "$_AGENT_CONFIG_ROOT_DERIVED" ]] || _ap_config_root_was_derived=1
if [[ -f "$_ap_here/../deploy.env" || -n "${ZF_FACTORY_CONFIG_FILE:-}" || -e "$_ap_factory_config_file" \
  || ( -n "${ZF_FACTORY_NAME:-}" && "$ZF_FACTORY_NAME" != default ) ]]; then
  _ap_engine_dir_was_set="${ZF_ENGINE_DIR+x}"
  _ap_engine_dir_value="${ZF_ENGINE_DIR-}"
  source "$_ap_here/../config.sh"
  if [[ -z "$_ap_engine_dir_was_set" ]]; then unset ZF_ENGINE_DIR; else ZF_ENGINE_DIR="$_ap_engine_dir_value"; fi
  zf_factory_resolve || return $?
else
  ZF_FACTORY_NAME=default
  ZF_FACTORY_CONFIGURED=0
  export ZF_FACTORY_NAME ZF_FACTORY_CONFIGURED
fi
if [[ "$ZF_FACTORY_CONFIGURED" == 1 ]]; then
  _ap_factory_checkout="$(zf_factory_checkout)" || return $?
  if [[ -n "$_ap_repo_dir_was_set" && "$_ap_repo_dir_value" != "$_ap_factory_checkout" ]]; then
    zf_factory_config_error "$ZF_FACTORY_NAME" 'runtime target path does not match selected factory checkout'
    return 1
  fi
  if [[ -n "$_ap_config_root_was_set" && "$_ap_config_root_was_derived" != 1 \
    && "$_ap_config_root_value" != "$_ap_factory_checkout/.zenoforge" ]]; then
    zf_factory_config_error "$ZF_FACTORY_NAME" 'runtime config root does not match selected factory checkout'
    return 1
  fi
  zf_factory_validate_target_repository "$_ap_factory_checkout" || return $?
  ZF_REPO_DIR="$_ap_factory_checkout"
  ZF_CONFIG_ROOT="$ZF_REPO_DIR/.zenoforge"
  ZF_ENGINE_LIVE="$ZF_FACTORY_STATE_ROOT/engine-live"
  ZF_ENGINE_DIR="$ZF_ENGINE_LIVE"
  MAC_AUTOPILOT_ROOT="$ZF_REPO_DIR"
  export ZF_REPO_DIR ZF_CONFIG_ROOT ZF_ENGINE_LIVE ZF_ENGINE_DIR MAC_AUTOPILOT_ROOT
fi
unset _ap_factory_config_file _ap_engine_dir_was_set _ap_engine_dir_value _ap_repo_dir_was_set _ap_repo_dir_value \
  _ap_config_root_was_set _ap_config_root_value _ap_config_root_was_derived _ap_factory_checkout
if [[ -z "${MAC_AUTOPILOT_ROOT:-}" ]]; then
  case "$_ap_here" in
    */.scratch-supervisor/autopi-versions/*/engine/mac-autopilot) MAC_AUTOPILOT_ROOT="${_ap_here%/.scratch-supervisor/autopi-versions/*}" ;;
    */.scratch-supervisor/autopi) MAC_AUTOPILOT_ROOT="${_ap_here%/.scratch-supervisor/autopi}" ;;
    */engine/mac-autopilot) MAC_AUTOPILOT_ROOT="${_ap_here%/engine/mac-autopilot}" ;;
    *) MAC_AUTOPILOT_ROOT="${ZF_REPO_DIR:-$_ap_here}" ;; # engine outside the target checkout: the target is ZF_REPO_DIR
  esac
fi
if [[ "$ZF_FACTORY_CONFIGURED" == 1 ]]; then
  MAC_AUTOPILOT_SUPERVISOR_DIR="$ZF_FACTORY_STATE_ROOT/.scratch-supervisor"
  MAC_AUTOPILOT_RUNTIME_DIR="$ZF_FACTORY_HOST_STATE_ROOT/.scratch-supervisor/autopi"
else
  MAC_AUTOPILOT_SUPERVISOR_DIR="${MAC_AUTOPILOT_SUPERVISOR_DIR:-$MAC_AUTOPILOT_ROOT/.scratch-supervisor}"
  MAC_AUTOPILOT_RUNTIME_DIR="${MAC_AUTOPILOT_RUNTIME_DIR:-$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi}"
fi
export MAC_AUTOPILOT_ROOT MAC_AUTOPILOT_SUPERVISOR_DIR MAC_AUTOPILOT_RUNTIME_DIR
# Linux/systemd keeps its existing PATH; macOS resolves the GNU toolchain before the shared process helpers load.
source "$_ap_here/../platform-env.sh"; platform_require
source "$_ap_here/../proc.sh"
# Same setting lib.sh resolves; the autopilot scripts source this file, not lib.sh.
UNIT_PREFIX="${ZF_UNIT_PREFIX:-zenoforge}"
UNIT_PREFIX_TRANSIENT="${ZF_UNIT_PREFIX:-zf}"
# 状态根（PAUSE、计量开关）：与 lib.sh/config.sh 同一优先级，部署环境（导出后 ZF_HOME）不改代码即可移走。
AGENT_HOME="${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}"
if [[ "$ZF_FACTORY_CONFIGURED" == 1 ]]; then
  STATE_DIR="$ZF_FACTORY_HOST_STATE_ROOT/state"
  unset ZF_STATE_REPO_SCOPE
else
  STATE_DIR="${STATE_DIR:-$AGENT_HOME/state}"
  if [[ -n "${ZF_STATE_REPO_SCOPE:-}" && "${ZF_STATE_REPO_HOME:-}" != "$AGENT_HOME" ]]; then
    STATE_DIR="$AGENT_HOME/state"
    unset ZF_STATE_REPO_SCOPE
  fi
fi
REPO="${ZF_REPO:-$(git -C "${ZF_REPO_DIR:-$MAC_AUTOPILOT_ROOT}" remote get-url origin 2>/dev/null | sed -E 's#^(git@[^:]+:|[a-z+]+://([^/@]+@)?[^/]+/)##; s#\.git$##' || true)}"
export ZF_REPO="$REPO"
source "$_ap_here/../lib.d/repo-state-scope.sh"
_ap_state_scope_repo="${REPO,,}"
if [[ "${ZF_STATE_REPO_SCOPE:-}" != "$_ap_state_scope_repo" ]]; then
  if [[ -n "${ZF_STATE_REPO_SCOPE:-}" && "$ZF_FACTORY_CONFIGURED" != 1 ]]; then
    STATE_DIR="$AGENT_HOME/state"
  fi
  zf_repo_state_dir "$STATE_DIR" "$REPO" STATE_DIR || return 1
fi
ZF_STATE_REPO_SCOPE="$_ap_state_scope_repo"
ZF_STATE_REPO_HOME="$AGENT_HOME"
export ZF_STATE_REPO_SCOPE ZF_STATE_REPO_HOME
export REPO STATE_DIR
unset _ap_state_scope_repo
export PATH="$PATH:${HOME:-}/.local/bin:${HOME:-}/.npm-global/bin:/usr/local/bin"
source "$_ap_here/../lib.d/scheduler-log.sh"
# Use the engine's operator-pause validation without loading the full pipeline library.
autopilot_manual_pause_is_valid() (
  PAUSE_FILE="${AUTOPILOT_PAUSE_FILE:-$AGENT_HOME/PAUSE}"
  source "$_ap_here/../lib.d/worktree.sh"
  source "$_ap_here/../lib.d/model-calls.sh"
  manual_pause_is_valid
)
# gh 调用计量窗口：$AGENT_HOME/measure/gh.on 存在时，调度器与它派出的单元经计量 shim 调 gh（engine/gh-measure）。
if [[ -f "$AGENT_HOME/measure/gh.on" && -x "${ZF_ENGINE_DIR:-$MAC_AUTOPILOT_ROOT/engine}/gh-measure/bin/gh" ]]; then
  export PATH="${ZF_ENGINE_DIR:-$MAC_AUTOPILOT_ROOT/engine}/gh-measure/bin:$PATH"
  export ZF_GIT_MEASURE_FILE="${ZF_GIT_MEASURE_FILE:-${ZF_GH_MEASURE_FILE:-$AGENT_HOME/measure/gh-calls.tsv}}"
fi
# WSL 的 /tmp 是 3.9G tmpfs，worker 跑测试的临时目录无人回收会把它写满（2026-10-21 09:10 100%：land 与 #3596 修复
# 都 ENOSPC，修复 worker 自行改用 /var/tmp 绕过）。/tmp 是 tmpfs 时 TMPDIR 改到同盘短路径（postgres socket 不超
# 108 字节），cleanup_tick 回收一天未动的条目。
if [[ "$(uname -s)" == Linux && "$(stat -f -c %T /tmp 2>/dev/null)" == tmpfs && "${TMPDIR:-/tmp}" == /tmp* ]]; then
  AP_TMPDIR="${AP_TMPDIR:-${HOME:-}/.zf-tmp}"
  mkdir -p "$AP_TMPDIR" 2>/dev/null && export AP_TMPDIR TMPDIR="$AP_TMPDIR"
fi

# （zenoforge-pgtest.service，127.0.0.1:5432，the test-database setup notes）。10-17 重装丢了它，
# 集成测试首次运行推迟到批准后的 CI：10-22 一天 146 次返工由批准后 CI 红触发。体检 workers.local_test_db 盯可达性。
export PGTEST_URL="${PGTEST_URL:-postgresql://example@127.0.0.1:5432/postgres}"

# L27：时间解析一律走 python datetime，不用 BSD/GNU date 格式解析。无法解析时输出空串。
ap_iso_epoch() {
  python3 - "${1:-}" <<'PY'
from datetime import datetime, timezone
import sys
try:
    d = datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
    print(int((d if d.tzinfo else d.replace(tzinfo=timezone.utc)).timestamp()))
except Exception:
    print("")
PY
}

ap_mtime_epoch() {
  python3 -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1" 2>/dev/null
}

# worker 死因的内存证据：查内核 OOM 记录。
ap_oom_command() { # minutes
  printf "journalctl -k --since '-%s min' --no-pager 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -20" "$1"
}
ap_oom_evidence() { # minutes
  journalctl -k --since "-$1 min" --no-pager 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -20
}

# 每拍 PR 与 run 快照（pr-run-snapshot.json，scheduler 每拍写一次，运行目录下）：bell、zombie-watch、dashboard 读它，不再各自列 run。
# 它是写它的主机本拍的读缓存，GitHub 没有的它都没有，别的主机自己重建。分区为 null 或文件缺失/格式错 = 不可用，读的人不据此决策；
# 过期只按身份判（run id、head SHA 对不上），不按时钟。
pr_run_snapshot_publish() { # dir prs unfinished main_ci main_suites infra_runs main_head；每个分区不是 JSON 数组就写 null
  local dir="$1" tmp part i; local -a files=()
  tmp="$(mktemp "$dir/.pr-run-snapshot.XXXXXX")" || return 1
  for i in 2 3 4 5 6; do
    part="$(mktemp "$dir/.pr-run-snapshot-part.XXXXXX")" || { rm -f "$tmp" "${files[@]}"; return 1; }
    files+=("$part")
    jq -ce 'select(type=="array")' <<<"${!i:-}" > "$part" 2>/dev/null || true
    [[ -s "$part" ]] || echo null > "$part"
  done
  if jq -n --arg tick "$(date -u +%FT%TZ)" --arg main "${7:-}" \
      --slurpfile prs "${files[0]}" --slurpfile unfinished "${files[1]}" --slurpfile ci "${files[2]}" \
      --slurpfile suites "${files[3]}" --slurpfile infra "${files[4]}" \
      '{schema: 1, tick: $tick, main_head: $main, prs: $prs[0], unfinished_runs: $unfinished[0],
        main_runs: {CI: $ci[0], "Pipeline suites": $suites[0]}, infra_runs: $infra[0]}' > "$tmp" \
    && [[ -s "$tmp" ]] && mv -f "$tmp" "$dir/pr-run-snapshot.json"; then
    rm -f "${files[@]}"; return 0
  fi
  rm -f "$tmp" "${files[@]}"; return 1
}
pr_run_snapshot_section() { # dir jq-path → 该分区的 JSON 数组；不可用返回 1
  jq -ce "select(.schema == 1) | $2 | select(type == \"array\")" "$1/pr-run-snapshot.json" 2>/dev/null
}
