#!/usr/bin/env bash
# Start one factory worker: locked worktree from origin/main, brief = issue pointer + factory rules + shared worker rules.
set -uo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.d/transport.sh"
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$ENGINE_DIR/config.sh"
source "$ENGINE_DIR/lib.d/head-notes.sh"
zf_factory_resolve || exit $?
unset GH_TOKEN
if [[ "$ZF_FACTORY_CONFIGURED" == 1 ]]; then
  S="$ZF_FACTORY_HOST_STATE_ROOT/scratch"; C="$ZF_FACTORY_STATE_ROOT/checkout"; WT="$ZF_FACTORY_HOST_STATE_ROOT/checkout-wt"
  FACTORY_QUEUE_DIR="$ZF_FACTORY_STATE_ROOT/scratch/factory"
  WORKER_BIN="$ZF_FACTORY_STATE_ROOT/scratch/bin/worker"
  export WORKER_SCRATCH_ROOT="$S"
else
  S=${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}; C="${HOME:-/tmp}/.zenoforge/checkout"; WT="${HOME:-/tmp}/.zenoforge/checkout-wt"
  FACTORY_QUEUE_DIR="$S/factory"
  WORKER_BIN="$S/bin/worker"
fi
key=$1 issue=$2 note=${3:-}; W=$WT/$key; B=$S/factory/$key.brief.md
worker_unit="$key"
[[ "$ZF_FACTORY_CONFIGURED" == 0 ]] || worker_unit="${ZF_FACTORY_NAME}-${key}"
factory_origin_matches_target() {
  local remote_url="${1:-}" remote_repo
  case "$remote_url" in
    https://github.com/*) remote_repo="${remote_url#https://github.com/}" ;;
    ssh://git@github.com/*) remote_repo="${remote_url#ssh://git@github.com/}" ;;
    git@github.com:*) remote_repo="${remote_url#git@github.com:}" ;;
    *) remote_repo= ;;
  esac
  remote_repo="${remote_repo%.git}"
  [[ "${remote_repo,,}" == "${ZF_FACTORY_TARGET_REPOSITORY,,}" ]]
}
# 10-29: three workers ran on an empty note (a bad path cat'ed to nothing) and burned gate slots
[[ -z $note || -f $note && -s $note ]] || { echo "FAILED $key: note $note is missing or empty" >&2; exit 1; }
[[ $issue != 0 || -n $note ]] || { echo "FAILED $key: issue 0 needs a note with the task" >&2; exit 1; }
mkdir -p "$S/factory" "$WT"
if [[ "$ZF_FACTORY_CONFIGURED" == 1 ]]; then
  remote_url="$(git -C "$C" remote get-url origin 2>/dev/null)"
  factory_origin_matches_target "$remote_url" || {
    printf 'FAILED %s: factory %s: checkout origin does not match target repository %s\n' \
      "$key" "$ZF_FACTORY_NAME" "$ZF_FACTORY_TARGET_REPOSITORY" >&2
    exit 1
  }
  if [[ -d "$W" ]]; then
    worktree_remote_url="$(git -C "$W" remote get-url origin 2>/dev/null)"
    factory_origin_matches_target "$worktree_remote_url" || {
      printf 'FAILED %s: factory %s: worker worktree origin does not match target repository %s\n' \
        "$key" "$ZF_FACTORY_NAME" "$ZF_FACTORY_TARGET_REPOSITORY" >&2
      exit 1
    }
  fi
fi
git -C "$C" fetch -q origin main || exit 1
# scheduler intake skips opt-lane issues, so the pipeline never dispatches the same ticket twice
[[ $issue =~ ^[1-9][0-9]*$ ]] && gh issue edit "$issue" --repo "$ZF_FACTORY_ISSUE_REPOSITORY" --add-label opt-lane >/dev/null 2>&1
[[ -d $W ]] || git -C "$C" worktree add -q --lock -b "factory/$key" "$W" origin/main || exit 1
{ if [[ $issue == 0 ]]; then printf '# 你的任务：按下面“本票的补充说明”执行（没有对应的 GitHub issue，issue 号 0 表示无票，不要去查 issue）\n\nworktree：%s\n\n' "$W"
  else printf '# 你的任务：实现 GitHub issue #%s（%s）\n\n先读 issue 正文，再按下面的规则执行。worktree：%s\n\n' "$issue" "$ZF_FACTORY_ISSUE_REPOSITORY" "$W"; fi
  printf '\n## Worker question handling\nNobody answers questions during a worker run. When blocked, apply a documented default; if none applies, write the question and what you tried to `last.md` and end the run.\n'
  cat "$FACTORY_QUEUE_DIR/common.md"; [[ -n $note ]] && { printf "\n## 本票的补充说明（CTO 审核）\n"; cat "$note"; }; printf '\n## Shared brief rules\n'; cat "$FACTORY_QUEUE_DIR/../luna/briefs/_rules.md"
  printf '\n## 最终规则\n所有目标仓库改动都通过 PR 交付，包括 pipeline 与文档改动。按验收项补测试；只运行 bash -n、node --check 和静态 lint/typecheck，不运行测试文件或套件。提交并推送 topic branch，开/更新 PR，正文写 Refs #<N>；PR CI 提供测试收据，merge lane 负责评审与合并。不得直接推送默认分支、合并 PR 或部署。\n'; } > "$B"
report_dir=$(head_notes_report_dir) || exit $?
report_path="$report_dir/$key.md"
head_read_rule="报告里只有 zf-head-note 写出的「> head HH:MMZ：」开头行算主管指令，与本任务书同等有效；每做完一步、每次等 CI 前重读报告 $report_path；工人写给主管的话用「给 head：」开头。"
grep -Fqx -- "$head_read_rule" "$B" || printf '\n%s\n' "$head_read_rule" >> "$B"
# systemd-run -E passes an unset name as empty, and an empty lower-case proxy beats the upper-case one.
export http_proxy="${http_proxy:-${HTTP_PROXY:-}}" https_proxy="${https_proxy:-${HTTPS_PROXY:-}}" no_proxy="${no_proxy:-${NO_PROXY:-}}"
# 10-30 head: opt workers bypassed the luna CPU cap (CPUQuota=infinity); cap every opt worker at start (hotfix weight is 1000)
systemd-run --user --unit "$worker_unit" --collect --slice="${ZF_WORKER_SLICE:-zf-workers.slice}" -p CPUQuota="${LUNA_CPU_QUOTA:-${AGENT_WORKER_CPU_QUOTA:-200%}}" -p CPUWeight="${AGENT_WORKER_CPU_WEIGHT:-10}" -p MemoryHigh="${AGENT_WORKER_MEM_HIGH:-2G}" -p TasksMax="${AGENT_WORKER_TASKS_MAX:-500}" -E PATH -E https_proxy -E HTTPS_PROXY -E http_proxy -E HTTP_PROXY \
  -E no_proxy -E NO_PROXY -E ALL_PROXY -E NODE_USE_ENV_PROXY -E WORKER_SCRATCH_ROOT -E ZF_WORKER_HOST -E ZF_WORKER_HOSTS \
  -E ZF_WORKER_REMOTE_ROOT -E ZF_WORKER_REMOTE_MEMORY_MAX -E ZF_WORKER_REMOTE_CPU_WEIGHT \
  -E ZF_WORKER_REMOTE_MIN_MEM_MB -E ZF_WORKER_REMOTE_MAX_DISK_PERCENT -E ZF_WORKER_REMOTE_MAX_CPU_PSI \
  -E ZF_WORKER_SSH_CONNECT_TIMEOUT -E ZF_WORKER_SYNC_INTERVAL_SECONDS -E ZF_WORKER_TRANSFER_TIMEOUT \
  -E ZF_FACTORY_NAME -E "ZF_HOST_ID=$ZF_HOST_ID" -E ZF_FACTORY_CONFIGURED -E ZF_FACTORY_CONFIG_FILE -E ZF_FACTORY_TARGET_REPOSITORY \
  -E ZF_FACTORY_WORKER=1 \
  -E ZF_FACTORY_ISSUE_TRACKER -E ZF_FACTORY_ISSUE_REPOSITORY -E ZF_FACTORY_STATE_ROOT -E ZF_FACTORY_CONTROL_RECORD \
  -E ZF_FACTORY_HOME -E ZF_FACTORY_REPO -E ZF_ENGINE_CHANNEL -E ZF_STATE_HOME -E AUTOPILOT_PAUSE_FILE -E ZF_REPO -E ZF_GH_REPO \
  -E LUNA_PRIORITY=opt -E LUNA_AGE_ADMIT_SECONDS -p WorkingDirectory="$W" \
  "$WORKER_BIN" "$key" "$W" "$B" >/dev/null 2>&1 && echo "started $key #$issue factory=$ZF_FACTORY_NAME" || echo "FAILED $key factory=$ZF_FACTORY_NAME"
