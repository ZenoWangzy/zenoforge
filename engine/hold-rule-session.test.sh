#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/hold-rule-session"
engine_repo="$fixture/engine-repo"
target_repo="$fixture/target-repo"
runtime="$fixture/runtime"
supervisor="$fixture/supervisor"
bin="$fixture/bin"
gh_calls="$fixture/gh.calls"
mkdir -p "$engine_repo" "$target_repo" "$runtime" "$supervisor" "$bin" "$AGENT_HOME/state"
git -C "$engine_repo" init -q
git -C "$engine_repo" remote add origin https://github.com/fixture/engine.git
git -C "$target_repo" init -q
git -C "$target_repo" remote add origin https://github.com/fixture/target.git
mkdir -p "$target_repo/.zenoforge"
printf '%s\n' '{"env_prefix":"TARGET_"}' > "$target_repo/.zenoforge/config.json"
printf 'ZF_CONFIG_ROOT=%s/.zenoforge\nTARGET_REPO=fixture/target\nTARGET_CI_RUNNER_PREFIX=fixture-ci\nTARGET_CI_RUNNER_USER=fixture-runner\nTARGET_CI_SUITES_LANE=fixture-suites\nGH_TOKEN=fixture-secret-value\n' \
  "$target_repo" > "$AGENT_HOME/engine.env"
cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$runtime/config.json"
printf '%s\n' '{"units":[{"id":"issue-86","issue":86,"stage":"supervisor-review","task":"repair task","branch":"agent/issue-86","lane":"pr","history":[{"stage":"review-request-changes"}]}]}' > "$runtime/units.json"
printf '%s\n' '{"workers":[]}' > "$runtime/workers.json"
printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss","kind":"conclusion","created_at":"before"},"recut_children":[]}' > "$AGENT_HOME/state/86.json"
cat > "$bin/gh" <<'EOT'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALLS"
if [[ "${1:-}" == api ]]; then
  case "${2:-}" in
    repos/*/issues/comments/9)
      repo="${2#repos/}"
      repo="${repo%/issues/comments/9}"
      printf '{"issue_url":"https://api.github.com/repos/%s/issues/86","author_association":"OWNER","html_url":"https://github.com/%s/issues/86#issuecomment-9","body":"requeue","user":{"login":"fixture-owner"}}\n' "$repo" "$repo"
      ;;
    repos/fixture/target/issues/86)
      if [[ "${GH_FAIL_TARGET_REFRESH:-0}" == 1 && " $* " != *' --jq .state '* ]]; then exit 1; fi
      if [[ " $* " == *' --jq .state '* ]]; then
        printf 'open\n'
      else
        printf '%s\n' '{"number":86,"title":"fixture issue","body":"","state":"open","labels":[{"name":"on-hold"}],"assignees":[]}'
      fi
      ;;
    repos/fixture/engine/issues/86)
      [[ " $* " == *' --jq .state '* ]] || exit 1
      printf 'open\n'
      ;;
    *) exit 64 ;;
  esac
elif [[ "${1:-} ${2:-}" == 'label list' ]]; then
  printf '%s\n' ready-for-agent on-hold tracker needs-advisor needs-triage needs-info ready-for-human needs-owner checks-blocked duplicate finish-first wontfix concluded released awaiting-release awaiting-pipeline-sync awaiting-pipeline-health needs-recut in-progress
elif [[ "${1:-} ${2:-}" == 'label create' || "${1:-} ${2:-}" == 'issue edit' ]]; then
  :
else
  printf 'unexpected gh call: %s\n' "$*" >&2
  exit 97
fi
EOT
chmod +x "$bin/gh"

export GH_CALLS="$gh_calls"
direct_state="$(PATH="$bin:$PATH" gh api repos/fixture/target/issues/86 --jq .state)"
[[ "$direct_state" == open ]] || { printf 'FAIL: direct gh API fixture did not return the issue state\n' >&2; exit 1; }
export AGENT_DRY_RUN=0 OPEN_ISSUE_BLOCKER_GRAPH_JSON='[]'
rc=0
env -u REPO -u ZF_REPO -u ZF_CI_RUNNER_PREFIX -u ZF_CI_RUNNER_USER -u ZF_CI_SUITES_LANE \
  AGENT_HOME="$AGENT_HOME" ZF_REPO_DIR="$engine_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" \
  MAC_AUTOPILOT_ROOT="$target_repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$runtime" PATH="$bin:$PATH" GH_CALLS="$gh_calls" \
  bash "$SCRIPT_DIR/hold.sh" --rule issue-86 --requeue --comment 9 \
  > "$fixture/hold.out" 2> "$fixture/hold.err" || rc=$?
[[ "$rc" == 0 ]] \
  && grep -Fq 'api repos/fixture/target/issues/86' "$gh_calls" \
  && ! grep -Fq 'api repos/fixture/engine/issues/86' "$gh_calls" \
  && jq -e '.state == "ready-for-agent" and .hold == null' "$AGENT_HOME/state/86.json" >/dev/null \
  && jq -e '.units[0].stage != "supervisor-review"' "$runtime/units.json" >/dev/null \
  && ! grep -Fq 'fixture-secret-value' "$fixture/hold.out" "$fixture/hold.err" \
  || {
    printf 'FAIL: hold.sh --rule did not use the target repo from its isolated engine.env fixture (rc=%s)\n' "$rc" >&2
    cat "$fixture/hold.out" "$fixture/hold.err" >&2
    cat "$gh_calls" >&2
    exit 1
  }
printf 'ok - hold.sh --rule reads target config through the isolated engine.env path and refreshes the target issue\n'

printf '%s\n' '{"units":[{"id":"issue-86","issue":86,"stage":"supervisor-review","task":"repair task","branch":"agent/issue-86","lane":"pr","history":[{"stage":"review-request-changes"}]}]}' > "$runtime/units.json"
printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss","kind":"conclusion","created_at":"before"},"recut_children":[]}' > "$AGENT_HOME/state/86.json"
: > "$gh_calls"
export GH_FAIL_TARGET_REFRESH=1
direct_state="$(PATH="$bin:$PATH" gh api repos/fixture/target/issues/86 --jq .state)"
[[ "$direct_state" == open ]] || { printf 'FAIL: direct gh API fixture did not return the issue state\n' >&2; exit 1; }
rc=0
env -u REPO AGENT_HOME="$AGENT_HOME" ZF_REPO=fixture/target ZF_CI_SUITES_LANE=fixture-suites \
  ZF_REPO_DIR="$target_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" MAC_AUTOPILOT_ROOT="$target_repo" \
  MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$runtime" \
  OPEN_ISSUE_BLOCKER_GRAPH_JSON='[]' PATH="$bin:$PATH" GH_CALLS="$gh_calls" \
  bash "$SCRIPT_DIR/mac-autopilot/scheduler.sh" --rule issue-86 requeue \
  'https://github.com/fixture/target/issues/86#issuecomment-9' requeue '' '' fixture-owner \
  > "$fixture/scheduler-rule.out" 2> "$fixture/scheduler-rule.err" || rc=$?
[[ "$rc" == 1 ]] \
  && grep -Fq 'issue #86 could not be refreshed for requeue' "$fixture/scheduler-rule.err" \
  && grep -Fq 'issue #86 could not be refreshed for requeue' "$runtime/scheduler.log" \
  && jq -e '.state == "on-hold" and .hold.holder == "scheduler-stop-loss"' "$AGENT_HOME/state/86.json" >/dev/null \
  && jq -e '.units[0].stage == "supervisor-review"' "$runtime/units.json" >/dev/null \
  || {
    printf 'FAIL: scheduler --rule did not return its refresh refusal reason on stderr (rc=%s)\n' "$rc" >&2
    cat "$fixture/scheduler-rule.out" "$fixture/scheduler-rule.err" "$runtime/scheduler.log" >&2
    exit 1
  }
printf 'ok - scheduler --rule reports its refresh refusal reason to stderr\n'
