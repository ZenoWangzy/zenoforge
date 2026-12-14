#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export ZF_REPO=test/repo ZF_REPO_DIR="$MODEL_POLICY_TEST_REPO" AGENT_DRY_RUN=0
export MAC_AUTOPILOT_ROOT="$test_env_root/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$test_env_root/sup"
export MAC_AUTOPILOT_RUNTIME_DIR="$test_env_root/sup/autopi" AUTOPI_TEST_LIBRARY_ONLY=true
export ZF_ENGINE_DIR="$SCRIPT_DIR" OPEN_ISSUE_BLOCKER_GRAPH_JSON='[]'
export REQUIRED_PR_CHECKS_FILE="$SCRIPT_DIR/mac-autopilot/required-pr-checks.json"
mkdir -p "$MAC_AUTOPILOT_ROOT" "$MAC_AUTOPILOT_RUNTIME_DIR/alerts"
cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
printf '%s\n' '{"units":[{"id":"issue-1202","issue":1202,"stage":"supervisor-review","task":"recut fixture","branch":"agent/issue-1202","history":[{"stage":"review-request-changes"}]}]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
source "$SCRIPT_DIR/lib.sh"
printf '%s\n' '{"switches":{"roadmap-order":false}}' > "$MODEL_POLICY_FILE"
export MODEL_POLICY_FILE
cat > "$test_env_bin/gh" <<'EOT'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}:${2:-}" in
  api:repos/test/repo/issues/comments/9)
    printf '%s\n' '{"issue_url":"https://api.github.com/repos/test/repo/issues/1202","author_association":"OWNER","html_url":"https://github.com/test/repo/issues/1202#issuecomment-9","body":"recut"}'
    ;;
  api:repos/test/repo/issues/1202/sub_issues?per_page=100)
    printf '[]\n'
    ;;
  api:repos/test/repo/issues/1202)
    printf 'open\n'
    ;;
  issue:view)
    state="$(jq -r '.state // "untracked"' "$ISSUE_STATE_FILE" 2>/dev/null || printf 'untracked')"
    if [[ " $* " == *" -q "* ]]; then
      [[ "$state" == on-hold ]] && printf 'on-hold\n'
      exit 0
    fi
    jq -cn --arg state "$state" '{number:1202,state:(if $state == "closed" then "CLOSED" else "OPEN" end),labels:(if $state == "on-hold" then [{name:"on-hold"}] else [{name:$state}] end),body:"",comments:[]}'
    ;;
  issue:edit|label:create)
    exit 0
    ;;
  label:list)
    printf '[]\n'
    ;;
  *)
    printf 'unexpected fake gh call: %s\n' "$*" >&2
    exit 64
    ;;
esac
EOT
chmod +x "$test_env_bin/gh"
source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
ISSUE_STATE_FILE="$(state_file 1202)"
export ISSUE_STATE_FILE

write_hold() {
  local holder="$1" kind="$2"
  mkdir -p "$(dirname -- "$ISSUE_STATE_FILE")"
  jq -cn --arg holder "$holder" --arg kind "$kind" \
    '{state:"on-hold",hold:{holder:$holder,kind:$kind,created_at:"before"},recut_comment_scanned:true}' > "$ISSUE_STATE_FILE"
  printf '%s\n' '{"units":[{"id":"issue-1202","issue":1202,"stage":"supervisor-review","task":"recut fixture","branch":"agent/issue-1202","history":[{"stage":"review-request-changes"}]}]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
}

assert_needs_recut() {
  jq -e '.state == "needs-recut" and .hold == null' "$ISSUE_STATE_FILE" >/dev/null \
    || { echo 'FAIL: recut did not leave the issue needs-recut and unheld' >&2; cat "$ISSUE_STATE_FILE" >&2; exit 1; }
  jq -e '.hold_release_rulings[-1] | .holder == "scheduler-stop-loss" and .kind == "stop-loss" and .comment_id == 9' "$ISSUE_STATE_FILE" >/dev/null \
    || { echo 'FAIL: recut did not record the stop-loss release against the ruling comment' >&2; cat "$ISSUE_STATE_FILE" >&2; exit 1; }
  jq -e '.units[0].stage == "closed" and .units[0].history[-1].stage == "supervisor-recut"' \
    "$MAC_AUTOPILOT_RUNTIME_DIR/units.json" >/dev/null \
    || { echo 'FAIL: recut did not close the ruled unit' >&2; cat "$MAC_AUTOPILOT_RUNTIME_DIR/units.json" >&2; exit 1; }
}

write_hold scheduler-stop-loss stop-loss
rc=0
rule_entry issue-1202 recut 'https://github.com/test/repo/issues/1202#issuecomment-9' recut '' '' '' apply false \
  > "$test_env_root/direct-recut.out" 2>&1 || rc=$?
[ "$rc" = 0 ] || { echo 'FAIL: scheduler recut ruling on a stop-loss hold was refused' >&2; cat "$test_env_root/direct-recut.out" >&2; exit 1; }
assert_needs_recut
printf 'ok - scheduler recut ruling releases a stop-loss hold and routes to needs-recut\n'

write_hold scheduler-stop-loss stop-loss
unset AUTOPI_TEST_LIBRARY_ONLY
rc=0; hold_rule 1202 recut 9 > "$test_env_root/hold-rule-recut.out" 2>&1 || rc=$?
export AUTOPI_TEST_LIBRARY_ONLY=true
[ "$rc" = 0 ] || { echo 'FAIL: hold --rule recut did not complete on a stop-loss hold' >&2; cat "$test_env_root/hold-rule-recut.out" >&2; exit 1; }
assert_needs_recut
printf 'ok - hold --rule recut releases a stop-loss hold and routes to needs-recut in one ruling\n'

for pair in supervisor:production-access head:manual scheduler-stop-loss:dependency; do
  holder="${pair%%:*}"; kind="${pair#*:}"
  write_hold "$holder" "$kind"
  rc=0; hold_rule 1202 recut 9 > "$test_env_root/recut-refused.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] \
    && grep -Fq 'is held by someone other than scheduler-stop-loss' "$test_env_root/recut-refused.out" \
    && jq -e --arg holder "$holder" --arg kind "$kind" '.state == "on-hold" and .hold.holder == $holder and .hold.kind == $kind' "$ISSUE_STATE_FILE" >/dev/null \
    && jq -e '.units[0].stage == "supervisor-review"' "$MAC_AUTOPILOT_RUNTIME_DIR/units.json" >/dev/null \
    || { echo "FAIL: recut did not refuse and preserve the $holder/$kind hold" >&2; cat "$test_env_root/recut-refused.out" >&2; exit 1; }
done
printf 'ok - hold --rule recut refuses production-access, manual and dependency holds\n'
