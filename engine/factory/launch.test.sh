#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
root="$test_env_root/factory-launch"
fake_bin="$root/bin"
systemd_args="$root/systemd-args"
git_args="$root/git-args"
gh_args="$root/gh-args"
mkdir -p "$fake_bin" "$root"
export SYSTEMD_ARGS="$systemd_args" GIT_ARGS="$git_args" GH_ARGS="$gh_args"
cat > "$fake_bin/systemd-run" <<'SH'
#!/usr/bin/env bash
printf 'WORKER_SCRATCH_ROOT=%s\n' "$WORKER_SCRATCH_ROOT" >> "$SYSTEMD_ARGS"
printf 'ZF_FACTORY_ISSUE_REPOSITORY=%s\nZF_REPO=%s\nZF_GH_REPO=%s\n' \
  "$ZF_FACTORY_ISSUE_REPOSITORY" "$ZF_REPO" "$ZF_GH_REPO" >> "$SYSTEMD_ARGS"
printf '<%s>' "$@" >> "$SYSTEMD_ARGS"
printf '\n' >> "$SYSTEMD_ARGS"
SH
cat > "$fake_bin/git" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GIT_ARGS"
if [[ "${1:-}" == -C && "${3:-}" == remote && "${4:-}" == get-url && "${5:-}" == origin ]]; then
  if [[ "$2" == */checkout-wt/* ]]; then
    printf '%s\n' "${GIT_WORKTREE_REMOTE_URL:-$GIT_REMOTE_URL}"
  else
    printf '%s\n' "$GIT_REMOTE_URL"
  fi
fi
SH
cat > "$fake_bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_ARGS"
SH
chmod +x "$fake_bin/systemd-run" "$fake_bin/git" "$fake_bin/gh"
export PATH="$fake_bin:$PATH"

host="$root/host"
alpha_state="$root/alpha-state"
alpha_host_state="$alpha_state/hosts/host-one"
tracker_repository=owner/alpha-issues
mkdir -p "$host" "$alpha_state/checkout" "$alpha_state/scratch/factory" "$alpha_state/scratch/luna/briefs" "$alpha_host_state/scratch/factory"
printf '%s\n' 'factory note' > "$root/note.md"
: > "$alpha_state/scratch/factory/common.md"
cat "$engine/factory/common.md" > "$alpha_state/scratch/factory/common.md"
: > "$alpha_state/scratch/luna/briefs/_rules.md"
jq -n --arg state "$alpha_state" --arg tracker "$tracker_repository" \
  '{schema_version:1,factories:[{name:"alpha",target_repository:"owner/alpha-target",issue_tracker:{provider:"github",repository:$tracker},engine_selector:"candidate",state_root:$state,control_record:($state+"/PAUSE")}]}' \
  > "$host/factories.json"
runtime="$(env HOME="$root/home" AGENT_HOME="$host" ZF_HOST_ID=host-one ZF_FACTORY_NAME=alpha ZF_FACTORY_CONFIG_FILE="$host/factories.json" \
  ZF_REPO="$tracker_repository" GIT_REMOTE_URL='git@github.com:owner/alpha-target.git' ZF_ENGINE_DIR="$engine" \
  bash -c 'source "$1/mac-autopilot/runtime-env.sh"; printf "%s|%s|%s|%s" "$ZF_FACTORY_NAME" "$ZF_ENGINE_CHANNEL" "$MAC_AUTOPILOT_RUNTIME_DIR" "$AUTOPILOT_PAUSE_FILE"' _ "$engine")"
[[ "$runtime" == "alpha|candidate|$alpha_host_state/.scratch-supervisor/autopi|$alpha_state/PAUSE" ]]
output="$(env HOME="$root/home" AGENT_HOME="$host" ZF_HOST_ID=host-one ZF_FACTORY_NAME=alpha ZF_FACTORY_CONFIG_FILE="$host/factories.json" \
  ZF_REPO="$tracker_repository" GIT_REMOTE_URL='git@github.com:owner/alpha-target.git' WORKER_SCRATCH_ROOT="$root/wrong-scratch" PATH="$PATH" \
  bash "$engine/factory/launch.sh" worker-2210 2210 "$root/note.md")"
[[ "$output" == *'factory=alpha'* ]] || { printf 'launch did not log the selected identity: %s\n' "$output" >&2; exit 1; }
brief="$alpha_host_state/scratch/factory/worker-2210.brief.md"
question_rule='Nobody answers questions during a worker run. When blocked, apply a documented default; if none applies, write the question and what you tried to `last.md` and end the run.'
[[ $(grep -Fxc -- "$question_rule" "$brief") == 1 ]] || { printf 'generated zf-launch brief does not contain the no-question rule exactly once\n' >&2; exit 1; }
report_path="$alpha_state/work/reports/worker-2210.md"
head_read_rule="报告里只有 zf-head-note 写出的「> head HH:MMZ：」开头行算主管指令，与本任务书同等有效；每做完一步、每次等 CI 前重读报告 $report_path；工人写给主管的话用「给 head：」开头。"
[[ $(grep -Fxc -- "$head_read_rule" "$brief") == 1 ]] || { printf 'generated zf-launch brief does not contain the head-note read rule exactly once\n' >&2; exit 1; }
grep -Fq -- "-C $alpha_state/checkout fetch -q origin main" "$git_args"
grep -Fq -- "-C $alpha_state/checkout worktree add" "$git_args"
grep -Fq -- 'issue edit 2210 --repo owner/alpha-issues --add-label opt-lane' "$gh_args"
grep -Fq '<--unit><alpha-worker-2210>' "$systemd_args"
grep -Fq '<-E><ZF_FACTORY_NAME>' "$systemd_args"
grep -Fq '<-E><ZF_FACTORY_WORKER=1>' "$systemd_args"
grep -Fq '<-E><ZF_HOST_ID=host-one>' "$systemd_args"
grep -Fq '<-E><ZF_FACTORY_CONFIG_FILE>' "$systemd_args"
grep -Fq '<-E><ZF_FACTORY_TARGET_REPOSITORY>' "$systemd_args"
grep -Fq '<-E><ZF_FACTORY_ISSUE_REPOSITORY>' "$systemd_args"
grep -Fq "WORKER_SCRATCH_ROOT=$alpha_host_state/scratch" "$systemd_args"
grep -Fq 'ZF_FACTORY_ISSUE_REPOSITORY=owner/alpha-issues' "$systemd_args"
grep -Fq "<$alpha_state/scratch/bin/worker>" "$systemd_args"
if output="$(env HOME="$root/home" AGENT_HOME="$host" ZF_HOST_ID=host-one ZF_FACTORY_NAME=alpha ZF_FACTORY_CONFIG_FILE="$host/factories.json" \
  ZF_REPO="$tracker_repository" GIT_REMOTE_URL='git@github.com:owner/beta-target.git' PATH="$PATH" \
  bash "$engine/factory/launch.sh" worker-2210-mismatch 2210 "$root/note.md" 2>&1)"; then
  printf 'launch accepted a checkout for another factory repository\n' >&2
  exit 1
fi
[[ "$output" == *'factory alpha: checkout origin does not match target repository owner/alpha-target'* ]] || {
  printf 'launch mismatch did not name the selected factory and target: %s\n' "$output" >&2
  exit 1
}
! grep -Fq 'worker-2210-mismatch' "$systemd_args"
mkdir -p "$alpha_host_state/checkout-wt/worker-2210-stale"
if output="$(env HOME="$root/home" AGENT_HOME="$host" ZF_HOST_ID=host-one ZF_FACTORY_NAME=alpha ZF_FACTORY_CONFIG_FILE="$host/factories.json" \
  ZF_REPO="$tracker_repository" GIT_REMOTE_URL='git@github.com:owner/alpha-target.git' GIT_WORKTREE_REMOTE_URL='git@github.com:owner/beta-target.git' PATH="$PATH" \
  bash "$engine/factory/launch.sh" worker-2210-stale 2210 "$root/note.md" 2>&1)"; then
  printf 'launch accepted an existing worker worktree for another repository\n' >&2
  exit 1
fi
[[ "$output" == *'factory alpha: worker worktree origin does not match target repository owner/alpha-target'* ]] || {
  printf 'worktree mismatch did not name the selected factory and target: %s\n' "$output" >&2
  exit 1
}
! grep -Fq 'worker-2210-stale' "$systemd_args"

legacy_home="$root/legacy-home"
legacy_scratch="$root/legacy-scratch"
mkdir -p "$legacy_home/.zenoforge/checkout-wt/legacy-worker" "$legacy_home/.zenoforge/checkout" \
  "$legacy_scratch/factory" "$legacy_scratch/luna/briefs"
: > "$legacy_scratch/factory/common.md"
: > "$legacy_scratch/luna/briefs/_rules.md"
: > "$git_args" "$gh_args" "$systemd_args"
output="$(env -u ZF_FACTORY_NAME -u ZF_FACTORY_CONFIG_FILE -u ZF_REPO -u ZF_GH_REPO HOME="$legacy_home" WORKER_SCRATCH_ROOT="$legacy_scratch" \
  PATH="$PATH" bash "$engine/factory/launch.sh" legacy-worker 2211 "$root/note.md")"
[[ "$output" == *'factory=default'* ]] || { printf 'legacy launch did not log its default identity: %s\n' "$output" >&2; exit 1; }
grep -Fq -- "-C $legacy_home/.zenoforge/checkout fetch -q origin main" "$git_args"
grep -Fq -- 'issue edit 2211 --repo ZenoWangzy/zenoforge --add-label opt-lane' "$gh_args"
grep -Fq '<--unit><legacy-worker>' "$systemd_args"
grep -Fq '<-E><ZF_FACTORY_WORKER=1>' "$systemd_args"
grep -Fq "WORKER_SCRATCH_ROOT=$legacy_scratch" "$systemd_args"
grep -Fq 'ZF_FACTORY_ISSUE_REPOSITORY=ZenoWangzy/zenoforge' "$systemd_args"
grep -Fq 'ZF_REPO=ZenoWangzy/zenoforge' "$systemd_args"
grep -Fq 'ZF_GH_REPO=ZenoWangzy/zenoforge' "$systemd_args"
grep -Fq "<$legacy_scratch/bin/worker>" "$systemd_args"
printf 'launch.test.sh: ok\n'
