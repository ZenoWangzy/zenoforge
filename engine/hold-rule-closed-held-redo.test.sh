#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/hold-rule-closed-held-redo"
mkdir -p "$fixture/repo" "$fixture/sup/autopi/alerts" "$AGENT_HOME/state"
git -C "$fixture/repo" init -q
cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$fixture/sup/autopi/config.json"
printf '%s\n' '{"workers":[]}' > "$fixture/sup/autopi/workers.json"
export ZF_REPO=test/repo REPO=test/repo ZF_REPO_DIR="$fixture/repo" ZF_ENGINE_DIR="$SCRIPT_DIR"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/sup" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/sup/autopi"
export OPEN_ISSUE_BLOCKER_GRAPH_JSON='[]' AGENT_DRY_RUN=0
export PATH="$test_env_bin:$PATH"
cat > "$test_env_bin/gh" <<'EOT'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  'api user --jq .login') printf '%s\n' repo-owner ;;
  'api repos/test/repo --jq .owner.login') printf '%s\n' repo-owner ;;
  'api repos/test/repo/issues/comments/9901') printf '%s\n' '{"issue_url":"https://api.github.com/repos/test/repo/issues/7968","author_association":"OWNER","html_url":"https://github.com/test/repo/issues/7968#issuecomment-9901","user":{"login":"repo-owner"},"body":"Accept the 800 line rework."}' ;;
  *'/issues/7968 --jq .state'|*'/issues/7969 --jq .state') printf '%s\n' open ;;
  *'/issues/7968/comments?'*|*'/issues/7969/comments?'*) printf '%s\n' '[]' ;;
  *'/issues/7968') printf '%s\n' '{"number":7968,"state":"open","created_at":"2026-12-01T00:00:00Z","labels":[],"assignees":[],"body":""}' ;;
  *'/issues/7969') printf '%s\n' '{"number":7969,"state":"open","created_at":"2026-12-01T00:00:00Z","labels":[],"assignees":[],"body":""}' ;;
  *'/pulls/8415') printf 'HTTP/1.1 200 OK\n\n%s\n' '{"number":8415,"state":"closed","merged_at":null,"draft":false,"head":{"sha":"1111111111111111111111111111111111111111","ref":"agent/issue-7968"},"base":{"ref":"main"},"labels":[]}' ;;
  *'/pulls/8416') printf 'HTTP/1.1 200 OK\n\n%s\n' '{"number":8416,"state":"closed","merged_at":null,"draft":false,"head":{"sha":"2222222222222222222222222222222222222222","ref":"agent/issue-7969"},"base":{"ref":"main"},"labels":[]}' ;;
  *) exit 0 ;;
esac
EOT
chmod +x "$test_env_bin/gh"
source "$SCRIPT_DIR/lib.sh"
jq -cn '{units:[
  {id:"issue-7968",issue:7968,pr:8415,lane:"pr",branch:"agent/issue-7968",stage:"closed",task:"redo work",history:[{stage:"review-request-changes"},{stage:"pr-closed"}]},
  {id:"issue-7969",issue:7969,pr:8416,lane:"pr",branch:"agent/issue-7969",stage:"closed",task:"leave closed",history:[{stage:"pr-closed"}]}
]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
jq -cn '{state:"on-hold",recut_rounds:3,hold:{holder:"supervisor",kind:"recut-loop",created_at:"2026-12-01T00:00:00Z",expires_at:"2026-12-02T00:00:00Z",stage_before:"ready-for-agent",durable_record:true,release_condition:"recut loop size ruling"}}' > "$AGENT_HOME/state/7968.json"
jq -cn '{state:"on-hold",hold:{holder:"supervisor",kind:"unlisted-hold",stage_before:"ready-for-agent"}}' > "$AGENT_HOME/state/7969.json"
check_output="$(hold_rule_cli issue-7968 --requeue --size-waiver 800 --check --author repo-owner 2>&1)" || {
  printf '%s\n' "$check_output" >&2
  exit 1
}
[[ "$check_output" == 'would-apply hold.sh --rule issue-7968 --requeue' ]] || { printf 'FAIL: --check output was <%q>\n' "$check_output" >&2; exit 1; }
jq -e '.state == "on-hold" and .hold.kind == "recut-loop" and .recut_rounds == 3' "$AGENT_HOME/state/7968.json" >/dev/null || { echo 'FAIL: --check changed issue state' >&2; exit 1; }
jq -e '.units[0].stage == "closed" and .units[0].pr == 8415' "$MAC_AUTOPILOT_RUNTIME_DIR/units.json" >/dev/null || { echo 'FAIL: --check changed the closed unit' >&2; exit 1; }
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
route_check_output=''
rc=0
route_check_output="$(rule_entry issue-7968 requeue u 'Accept the 800 line rework.' '' 800 repo-owner check true 2>&1)" || rc=$?
[[ "$rc" == 0 && "$route_check_output" == 'would-apply scheduler.sh --rule issue-7968 --requeue' ]] || { printf '%s\n' "$route_check_output" >&2; exit 1; }
rc=0
rule_entry issue-7969 requeue u '' '' 800 repo-owner check true > "$fixture/unlisted.out" 2>&1 || rc=$?
[[ "$rc" != 0 ]] || { echo 'FAIL: a closed unit with a nonallowlisted hold passed the projected check' >&2; exit 1; }
hold_rule_cli issue-7968 --requeue --size-waiver 800 --comment 9901 > "$fixture/apply.out" 2>&1 || { cat "$fixture/apply.out" "$AGENT_HOME/state/7968.json" >&2; exit 1; }
jq -e '.state == "ready-for-agent" and .hold == null and .recut_rounds == 0 and .hold_release_rulings[0].kind == "recut-loop"' "$AGENT_HOME/state/7968.json" >/dev/null || { echo 'FAIL: apply did not release the allowlisted hold and reset its recut count' >&2; cat "$AGENT_HOME/state/7968.json" >&2; exit 1; }
jq -e '
  .units[0] as $unit
  | $unit.stage == "implement-pending" and $unit.pr == null
    and ($unit.branch | startswith("agent/issue-7968-fresh-"))
    and $unit.size_waiver.max_lines == 800
    and $unit.size_waiver.by == "repo-owner"
    and any($unit.history[]; .stage == "size-waiver")
    and any($unit.history[]; .stage == "supervisor-redo-from-main")
' "$MAC_AUTOPILOT_RUNTIME_DIR/units.json" >/dev/null || { echo 'FAIL: the size-waiver closed-PR requeue did not restart from main' >&2; cat "$MAC_AUTOPILOT_RUNTIME_DIR/units.json" >&2; exit 1; }
printf '%s\n' 'ok - hold --check and requeue project allowlisted release state and redo a closed PR from main with its waiver'
