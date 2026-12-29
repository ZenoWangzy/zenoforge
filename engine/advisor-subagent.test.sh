#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
trap 'rm -rf -- "$test_env_root"' EXIT
export ZF_REPO_DIR="$test_env_root/target" ZF_CONFIG_ROOT="$test_env_root/target/.zenoforge"
git init -q -b main "$ZF_REPO_DIR"
cd "$ZF_REPO_DIR"
git config user.email fixture@example.invalid
git config user.name fixture
mkdir -p .zenoforge "$AGENT_HOME"
jq '.switches["roadmap-order"]=false | .roles.advisor={provider:"subagent",model:"fixture-agent",disabled:false}' "$engine/model-policy.default.json" > "$AGENT_HOME/model-policy.json"
source "$engine/lib.sh"
source "$engine/advisor-config.sh"
[[ "$(model_policy identity advisor)" == subagent:fixture-agent ]]
if advisor_provider_ready; then exit 1; fi
printf 'ok - single-ticket subagent identity does not enable web dispatch\n'
policy_root="$test_env_root/policy-test"
mkdir -p "$policy_root/.zenoforge" "$policy_root/agent"
printf '{"advisor":{"provider":"subagent"}}\n' > "$policy_root/.zenoforge/night.json"
policy_result() {
  local expected="$1" observed
  observed="$(AGENT_HOME="$policy_root/agent" ZF_CONFIG_ROOT="$policy_root/.zenoforge" ZF_ENGINE_DIR="$engine" MODEL_POLICY_READ_ONLY=1 \
    bash -euc 'source "$1/lib.sh"; source "$1/advisor-config.sh"
      role="$(model_policy identity advisor 2>/dev/null || echo refused)"
      if advisor_provider_ready single 2>/dev/null; then printf "%s %s" "$role" "$ADVISOR_SUBAGENT_ID"
      else printf "%s refused" "$role"; fi' _ "$engine")"
  [[ "$observed" == "$expected $expected" ]] || { echo "expected $expected, got $observed" >&2; return 1; }
}
target_policy="$policy_root/.zenoforge/model-policy.default.json"
host_policy="$policy_root/agent/model-policy.json"
jq 'del(.switches)' "$AGENT_HOME/model-policy.json" > "$target_policy"
for edit in '.roles.advisor.disabled=true' '.roles.advisor.model="other"' '.roles.advisor.provider="web-advisor-provider"' 'del(.roles.advisor)' '.roles.advisor.disabled="false"'; do
  jq ".roles.review=.roles.work | $edit" "$target_policy" > "$host_policy"
  policy_result refused
done
jq '.roles.review=.roles.work | del(.roles.advisor.disabled)' "$target_policy" > "$host_policy"
policy_result subagent:fixture-agent
rm "$host_policy"
policy_result refused
cp "$AGENT_HOME/model-policy.json" "$target_policy"
for edit in '.roles.advisor.model="other"' 'del(.roles.advisor.model)' '.roles.advisor.disabled=true'; do
  jq "$edit" "$target_policy" > "$host_policy"
  policy_result refused
done
cp "$target_policy" "$host_policy"
policy_result subagent:fixture-agent
jq '.roles.advisor.disabled=true' "$host_policy" > "$target_policy"
policy_result refused
cp "$AGENT_HOME/model-policy.json" "$target_policy"
printf '{"roles":{"advisor":{"provider":"subagent","model":"fixture-agent","disabled":true,"disabled":false}}}\n' > "$host_policy"
policy_result refused
printf 'ok - current and stale policies require a matching, enabled host role\n'
git commit -qm base --allow-empty
base="$(git rev-parse HEAD)"
issue='{"number":41,"state":"OPEN","title":"Export","body":"Verify totals","comments":[],"labels":[{"name":"needs-advisor"}]}'
state='{"attempts":1,"state":"needs-advisor","advisor_episode_seq":3,"risk_class":"P2","level":"L4","expected_packages":["scripts/export.py","scripts/export.test.py"],"brief_md":"Verify totals and isolation"}'
objects="$AGENT_HOME/delivery-evidence/objects"
index=.zenoforge/evidence/advisor/41/3.json
mkdir -p "$objects" "$(dirname "$index")"
check() {
  python3 -I "$engine/advisor-subagent.py" "$1" "$REPO" 41 "$(git rev-parse HEAD)" "$REPO_DIR" "$AGENT_HOME" subagent:fixture-agent 3<<<"$issue" 4<<<"$state"
}
save() {
  local digest
  digest="$(sha256sum <"$1" | cut -d' ' -f1)"
  cp "$1" "$objects/$digest"
  printf '%s\n' "$digest"
}
check prepare > "$test_env_root/request"
input="$(save "$test_env_root/request")"
cat > "$test_env_root/decision" <<'JSON'
{"verdict":"advised","recut_md":"","founder_question_md":"","founder_subject":"","risk_class":"P2","level":"L4","reasoning_md":"The export must bind the tenant.","decision_md":"Use the existing export key.","merge_conditions_md":"Check isolation.","required_test_paths":["scripts/export.test.py"],"expected_packages_addendum":[],"plan":{"changes":[{"file":"scripts/export.py","symbol":"export","change":"Verify tenant"}],"tests_fail_first":["scripts/export.test.py"],"non_goals":["Imports"],"candidate_problems":[],"selected_problem":null}}
JSON
result="$(save "$test_env_root/decision")"
receipt="$(jq -cn --arg base "$base" --arg repo "$REPO" --arg input "$input" --arg result "$result" '
  {version:1,repo:$repo,issue:41,episode:3,base:$base,model:"subagent:fixture-agent",request_sha256:$input,result_sha256:$result,requester_sha256:("a"*64),advisor_sha256:("b"*64),approver_sha256:("c"*64),expires_at:"2099-01-01T00:00:00Z"}')"
commit_index() {
  printf '%s\n' "$1" > "$index"
  git add "$index"
  git commit -qm receipt
}
mkdir -p "$AGENT_HOME/state" .zenoforge/state
printf '%s\n' "$state" > "$(state_file 41)"
printf '%s\n' "$issue" > "$test_env_root/ticket"
printf '{"advisor":{"provider":"subagent"}}\n' > .zenoforge/night.json
printf '{"rulings":[{"id":"nonproduct-lane-routing","membership":{"labels":["tooling"]}}]}\n' > .zenoforge/state/rulings.json
cat > "$test_env_bin/gh" <<'GH'
#!/usr/bin/env bash
advance_episode() {
  jq '.advisor_episode_seq += 1 | .expected_packages = ["scripts/new.py"] | del(.pending_advisor_verdict)' "$TEST_STATE_PATH" > "$TEST_STATE_PATH.next"
  mv "$TEST_STATE_PATH.next" "$TEST_STATE_PATH"
}
case "$*" in
  "issue comment 41 "*) echo "https://github.com/$ZF_REPO/issues/41#issuecomment-37"; echo comment >> "$ZF_AGENT_TEST_ROOT/writes" ;;
  "issue edit 41 "*)
    if [[ -f "$ZF_AGENT_TEST_ROOT/fail-label" ]]; then echo "network unavailable" >&2; exit 1; fi
    echo edit >> "$ZF_AGENT_TEST_ROOT/writes" ;;
  *"/issues/41/labels "*) echo '[[{"name":"needs-advisor"}]]' ;;
  *"/issues/41/timeline"*)
    if [[ -f "$ZF_AGENT_TEST_ROOT/change-before-admit" ]]; then advance_episode; fi
    echo '[]' ;;
  "issue view 41 "*) cat "$ZF_AGENT_TEST_ROOT/ticket" ;;
  "api repos/"*"/git/ref/heads/main"*)
    if [[ -f "$ZF_AGENT_TEST_ROOT/change-on-verify" ]]; then
      if [[ -e "$ZF_AGENT_TEST_ROOT/first-view" ]]; then advance_episode; else touch "$ZF_AGENT_TEST_ROOT/first-view"; fi
    fi
    git -C "$ZF_REPO_DIR" rev-parse HEAD ;;
  *sub_issues*) echo '[]' ;;
  "variable get "*) echo 2 ;;
  "label list "*) exit 1 ;;
  *) printf '%s\n' "$*" >> "$ZF_AGENT_TEST_ROOT/other";exit 1 ;;
esac
GH
chmod +x "$test_env_bin/gh"
bash "$engine/run-advisor.sh" --prepare-subagent 41 > "$test_env_root/frozen"
cmp "$test_env_root/frozen" "$test_env_root/request"
commit_index "$receipt"
check verify | jq -e --slurpfile decision "$test_env_root/decision" '. == $decision[0]' >/dev/null
printf 'ok - main approval binds the exact issue, episode and decision\n'
bash "$engine/run-advisor.sh" --dry-run 41 > "$test_env_root/dry" || { cat "$test_env_root/other" 2>/dev/null || true; exit 1; }
grep -Fx 'verdict (effective): guarded' "$test_env_root/dry"
[[ ! -e "$test_env_root/other" && ! -e "$test_env_root/writes" ]]
export TEST_STATE_PATH="$(state_file 41)"
source "$engine/advisor-core.sh"
for race in change-on-verify change-before-admit; do
  printf '%s\n' "$state" > "$TEST_STATE_PATH"
  advisor_persist_pending 41 3 "$(cat "$test_env_root/decision")" "$issue" subagent:fixture-agent "$state"
  touch "$test_env_root/$race"
  if AGENT_DRY_RUN=0 bash "$engine/run-advisor.sh" 41; then echo "accepted stale pending during $race" >&2; exit 1; fi
  rm -f "$test_env_root/$race"
  state_read 41 | jq -e '.advisor_episode_seq > 3 and .expected_packages==["scripts/new.py"] and .state=="needs-advisor" and
    (.pending_advisor_verdict == null and .advisor_plan == null and .advisor_decision == null and .required_test_paths == null)' >/dev/null
  [[ ! -e "$test_env_root/writes" ]]
done
printf 'ok - resumed approval checks live inputs before guarded effects\n'
for change in '.required_test_paths=["scripts/new.test.py"]' '.merge_conditions_md="Run isolation checks"'; do
  jq "$change" <<<"$state" > "$TEST_STATE_PATH"
  if AGENT_DRY_RUN=0 bash "$engine/run-advisor.sh" 41; then echo "accepted changed triage" >&2; exit 1; fi
  [[ ! -e "$test_env_root/writes" ]]
done
printf 'ok - changing a test or condition invalidates prior approval\n'
printf '%s\n' "$state" > "$TEST_STATE_PATH"
touch "$test_env_root/fail-label"
if AGENT_DRY_RUN=0 bash "$engine/run-advisor.sh" 41; then echo 'label failure ignored' >&2; exit 1; fi
rm "$test_env_root/fail-label"
state_read 41 | jq -e --argjson triage "$state" '.state=="needs-advisor" and .brief_md==$triage.brief_md and .advisor_plan==null and .advisor_decision==null
  and .pending_advisor_verdict.effects.advisor_comment.confirmed_id=="37"' >/dev/null
[[ "$(cat "$test_env_root/writes")" == comment ]]
state_read 41 | jq -r '.pending_advisor_verdict.effects.advisor_comment.confirmed_body' > "$test_env_root/body"
jq --rawfile body "$test_env_root/body" '.comments=[{body:($body|rtrimstr("\n")),url:"https://example.invalid/issues/41#issuecomment-37"}]' <<< "$issue" > "$test_env_root/ticket"
AGENT_DRY_RUN=0 bash "$engine/run-advisor.sh" 41 || { cat "$test_env_root/other" 2>/dev/null || true; exit 1; }
state_read 41 | jq -e '.guarded and .state=="ready-for-agent" and .required_test_paths==["scripts/export.test.py"] and .advisor_model_used=="subagent:fixture-agent" and .pending_advisor_verdict == null' >/dev/null
[[ "$(cat "$test_env_root/writes")" == $'comment\nedit\ncomment' ]]
state_read 41 | jq -e '.advisor_decision != null and .advisor_plan != null and (.brief_md|split("advisor-plan:start")|length)==2' >/dev/null
printf 'ok - label rollback preserves the original request and retries without a duplicate comment\n'
cp "$test_env_root/writes" "$test_env_root/after"
if AGENT_DRY_RUN=0 bash "$engine/run-advisor.sh" 41; then echo 'accepted replay' >&2; exit 1; fi
cmp "$test_env_root/after" "$test_env_root/writes"
deny() {
  if check verify > /dev/null 2> "$test_env_root/refusal"; then echo "unexpected approval" >&2; exit 1; fi
  grep -Fq "$1" "$test_env_root/refusal" || { cat "$test_env_root/refusal"; exit 1; }
}
issue="$(jq -c '.comments += [{body:"Changed request"}]' <<<"$issue")" deny 'request changed'
state="$(jq -c '.expected_packages += ["other"]' <<<"$state")" deny 'request changed'
state="$(jq -c '.advisor_episode_seq = 4' <<<"$state")" deny 'missing approval'
state="$(jq -c '.state="ready-for-agent"' <<<"$state")" deny 'expected open advisor issue'
state="$(jq -c '.hold={"reason":"pause"}' <<<"$state")" deny 'expected open advisor issue'
printf ' ' >> "$objects/$result"
deny 'evidence changed'
save "$test_env_root/decision" >/dev/null
commit_index "$(jq -c '.requester_sha256=.approver_sha256' <<<"$receipt")"
deny 'independent approval required'
commit_index "$(jq -c '.expires_at="2020-01-01T00:00:00Z"' <<<"$receipt")"
deny 'approval expired'
commit_index "$(jq -c '.model="subagent:other"' <<<"$receipt")"
deny 'wrong approval scope'
commit_index "$(jq -c '.issue=40' <<<"$receipt")"
deny 'wrong approval scope'
jq '.required_test_paths=["scripts/other.test.py"]' "$test_env_root/decision" > "$test_env_root/expanded"
commit_index "$(jq -c --arg other "$(save "$test_env_root/expanded")" '.result_sha256=$other' <<<"$receipt")"
deny 'outside the authorized footprint'
state="$(jq -c '.expected_packages+=["scripts/original.test.py"] | .required_test_paths=["scripts/original.test.py"]' <<<"$state")"
check prepare > "$test_env_root/with-tests"
commit_index "$(jq -c --arg base "$(git rev-parse HEAD)" --arg input "$(save "$test_env_root/with-tests")" '.base=$base | .request_sha256=$input' <<< "$receipt")"
deny 'missing existing test'
state="$(jq -c 'del(.required_test_paths) | .merge_conditions_md="Preserve negative cases."' <<<"$state")"
check prepare > "$test_env_root/with-conditions"
commit_index "$(jq -c --arg base "$(git rev-parse HEAD)" --arg input "$(save "$test_env_root/with-conditions")" '.base=$base | .request_sha256=$input' <<< "$receipt")"
deny 'missing existing condition'
commit_index "$receipt"
echo drift > changed; git add changed; git commit -qm drift
deny 'refresh the request'
printf 'ok - stale, tampered and unauthorized submissions refused\n'
