#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export ZF_REPO_DIR="$test_env_root/target" ZF_CONFIG_ROOT="$test_env_root/target/.zenoforge"
git init -q -b main "$ZF_REPO_DIR"
cd "$ZF_REPO_DIR"
git config user.email fixture@example.invalid
git config user.name fixture
mkdir -p .zenoforge/state "$AGENT_HOME/state"
jq '.switches["roadmap-order"]=false | .roles.advisor={provider:"subagent",model:"fixture-agent",disabled:false}' "$engine/model-policy.default.json" > "$AGENT_HOME/model-policy.json"
source "$engine/lib.sh"
printf '{"rulings":[{"id":"nonproduct-lane-routing","membership":{"labels":["tooling"]}}]}\n' > .zenoforge/state/rulings.json
git add .zenoforge
git commit -qm base
base="$(git rev-parse HEAD)"
git update-ref refs/remotes/origin/main "$base"
ticket="$test_env_root/ticket"
issue='{"number":41,"state":"OPEN","title":"Export","body":"Verify totals","comments":[],"author":{"login":"reporter"},"createdAt":"2026-01-04T00:00:00Z","updatedAt":"2026-01-04T00:00:00Z","labels":[{"name":"ready-for-agent"},{"name":"session-owned"}]}'
printf '%s\n' "$issue" > "$ticket"
scope="$test_env_root/scope"
printf '%s\n' '{"paths":["scripts/export.py","scripts/export.test.py"],"required_test_paths":["scripts/export.test.py"]}' > "$scope"
printf '%s\n' "${ALL_STATE_LABELS[@]}" | grep -vx needs-advisor > "$test_env_root/labels"
cat > "$test_env_bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  "issue view 41 "*) cat "$ZF_AGENT_TEST_ROOT/ticket" ;;
  *"/issues/41/labels "*) jq '[.labels]' "$ZF_AGENT_TEST_ROOT/ticket" ;;
  *"/issues/41/timeline"*|*sub_issues*) echo '[]' ;;
  *"pulls?state=open"*)
    [[ ! -e "$ZF_AGENT_TEST_ROOT/no-census" ]] || exit 1
    jq -nc --arg sha "$(cat "$ZF_AGENT_TEST_ROOT/pr-head")" --argjson extra "$(test -f "$ZF_AGENT_TEST_ROOT/new-pr" && echo true || echo false)" '
      [[{number:221,title:"Refs #41",draft:true,head:{ref:"rewrite",sha:$sha},base:{ref:"main"}}
        | ., (select($extra) | .number=222)]]' ;;
  *"pulls?state=closed"*)
    jq -nc '[range(0;75)|{number:.,body:("x"*2000),updated_at:"2026-01-05T07:00:00Z",head:{ref:"branch"},base:{ref:"main"}}]' ;;
  "api repos/"*"/git/ref/heads/main"*)
    if [[ -e "$ZF_AGENT_TEST_ROOT/change-head" ]]; then printf '%040d\n' 2 > "$ZF_AGENT_TEST_ROOT/pr-head"; fi
    if [[ -e "$ZF_AGENT_TEST_ROOT/add-pr" ]]; then touch "$ZF_AGENT_TEST_ROOT/new-pr"; fi
    if [[ -e "$ZF_AGENT_TEST_ROOT/add-owner" ]]; then
      mkdir -p "$ZF_REPO_DIR/.scratch-supervisor/autopi"
      echo '{"units":[{"issue":41,"stage":"implement"}]}' > "$ZF_REPO_DIR/.scratch-supervisor/autopi/units.json"
    fi
    if [[ -e "$ZF_AGENT_TEST_ROOT/drift" ]]; then
      if [[ -e "$ZF_AGENT_TEST_ROOT/seen" ]]; then
        jq '.advisor_episode_seq+=1' "$TEST_STATE" > "$TEST_STATE.next"
        mv "$TEST_STATE.next" "$TEST_STATE"
      fi
      touch "$ZF_AGENT_TEST_ROOT/seen"
    fi
    git -C "$ZF_REPO_DIR" rev-parse HEAD ;;
  "label list "*) echo list >> "$ZF_AGENT_TEST_ROOT/label-checks"; cat "$ZF_AGENT_TEST_ROOT/labels" ;;
  "label create "*) echo "$3" >> "$ZF_AGENT_TEST_ROOT/label-checks"; echo "$3" >> "$ZF_AGENT_TEST_ROOT/labels" ;;
  "issue edit 41 "*)
    [[ ! -f "$ZF_AGENT_TEST_ROOT/fail-label" ]] || exit 1
    echo edit >> "$ZF_AGENT_TEST_ROOT/label-checks"
    echo "$*" >> "$ZF_AGENT_TEST_ROOT/writes" ;;
  "variable get "*) echo 2 ;;
  *) printf '%s\n' "$*" >> "$ZF_AGENT_TEST_ROOT/other"; exit 1 ;;
esac
GH
printf '#!/usr/bin/env bash\nexit 0\n' > "$test_env_bin/systemctl"
chmod +x "$test_env_bin/gh" "$test_env_bin/systemctl"
triage() { AGENT_DRY_RUN=0 bash "$engine/run-triage.sh" "$@" "$scope" 41; }
reject() {
  if triage "$@" > "$test_env_root/refusal" 2>&1; then echo "unexpected success: $*"; cat "$test_env_root/refusal"; exit 1; fi
}
objects="$AGENT_HOME/delivery-evidence/objects"
index=.zenoforge/evidence/triage/41/1.json
mkdir -p "$objects" "$(dirname "$index")"
save() {
  local digest
  digest="$(sha256sum <"$1" | cut -d' ' -f1)"
  cp "$1" "$objects/$digest"
  printf '%s\n' "$digest"
}
prepare() {
  triage --prepare-manual > "$test_env_root/request"
  jq -e --arg base "$base" '.base == $base and .episode == 1 and .issue==41 and (.prompt|contains("Verify totals")) and (.schema.required|index("expected_paths"))' "$test_env_root/request" >/dev/null
  input="$(save "$test_env_root/request")"
  receipt="$(jq -cn --arg base "$base" --arg repo "$REPO" --arg model "$(model_policy dispatch-identity work)" --arg input "$input" --arg result "$result" '
    {version:1,repo:$repo,issue:41,episode:1,base:$base,model:$model,request_sha256:$input,result_sha256:$result,requester_sha256:("a"*64),worker_sha256:("b"*64),approver_sha256:("c"*64),expires_at:"2099-01-01T00:00:00Z"}')"
}
commit_index() {
  printf '%s\n' "$1" > "$index"
  git add "$index"
  git commit -qm receipt
  git update-ref refs/remotes/origin/main HEAD
}
cat > "$test_env_root/result" <<'JSON'
{"state":"ready-for-agent","category":"bug","risk_class":"P2","level":"L4","brief_md":"Check export isolation","notes_md":"","entry_surface":"CLI","acceptor":"maintainer","advisor_reason":"security","expected_packages":["scripts/export.py","scripts/export.test.py"],"expected_paths":["scripts/export.py","scripts/export.test.py"],"related":[],"suspected_shared_cause":null,"estimated_changed_lines":40,"external_deliverable":{"required":true,"location":"test host","reason":"check deployment"}}
JSON
result="$(save "$test_env_root/result")"
printf '%040d\n' 1 > "$test_env_root/pr-head"
prepare
[[ ! -e "$(state_file 41)" && ! -e "$test_env_root/writes" ]]
reject --apply-manual
commit_index "$(jq '.approver_sha256=.worker_sha256' <<<"$receipt")"
reject --apply-manual
commit_index "$receipt"
triage --dry-run --apply-manual | grep -Fx 'state: needs-advisor'
[[ ! -e "$(state_file 41)" && ! -e "$test_env_root/writes" ]]
jq '.title="Unrelated"' <<<"$issue" > "$ticket"
reject --apply-manual
printf '%s\n' "$issue" > "$ticket"
for race in change-head add-pr add-owner no-census; do
  touch "$test_env_root/$race"
  reject --apply-manual
  [[ ! -e "$(state_file 41)" && ! -e "$test_env_root/writes" ]]
  rm -f "$test_env_root/$race" "$test_env_root/new-pr" "$ZF_REPO_DIR/.scratch-supervisor/autopi/units.json"
  rmdir "$ZF_REPO_DIR/.scratch-supervisor/autopi" 2>/dev/null || true
  printf '%040d\n' 1 > "$test_env_root/pr-head"
done
echo 'ok - large PR pages work and a failed census, changed head, new PR or scheduler owner blocks application'
[[ ! -e "$test_env_root/label-checks" ]]
touch "$test_env_root/fail-label"
reject --apply-manual
[[ ! -e "$(state_file 41)" && ! -e "$test_env_root/writes" ]]
rm "$test_env_root/fail-label"
triage --apply-manual
[[ "$(cat "$test_env_root/label-checks")" == $'list\nneeds-advisor\nlist\nedit' ]]
state_read 41 | jq -e --arg result "$result" '.state=="needs-advisor" and .advisor_episode_seq==1 and .manual_triage.result_sha256==$result and .required_test_paths==["scripts/export.test.py"] and .ops_acceptance_after_release.status=="pending"' >/dev/null
reject --apply-manual
[[ "$(wc -l < "$test_env_root/writes")" == 1 ]]
echo 'ok - fresh session creates one reviewed episode and failed labels leave no partial measurement'

export TEST_STATE="$(state_file 41)"
deferred="$(jq -nc '
  {is_error:true,model_output_present:false,codex_exit_status:75,result:"execution admission deferred: operator PAUSE"} as $error
  | {status:75,role:"work",step:"work",stage:"triage",unit:"triage",transition:"advisor",
     evidence:("exit_status=75\n--- raw model call output ---\n"+($error|tojson))} as $failure
  | {state:"needs-advisor",attempts:1,advisor_episode_seq:1,state_changed_at:"2026-01-04T00:01:00Z",state_changed_from:"",
     model_policy:{step:"advisor",unit:"triage",resume_stage:"triage",failure:$failure,failures:[$failure]}}')"
jq '.labels=[{name:"needs-advisor"},{name:"auto-filed"}]' <<< "$issue" > "$ticket"
printf '%s\n' "$deferred" > "$TEST_STATE"
base="$(git rev-parse HEAD)"
prepare
commit_index "$receipt"
touch "$test_env_root/drift"
reject --apply-manual
state_read 41 | jq -e '.advisor_episode_seq==2 and (has("risk_class")|not)' >/dev/null
rm "$test_env_root/drift"
reject --prepare-manual
jq '.model_policy.failure.evidence|=sub("false";"true") | .model_policy.failures=[.model_policy.failure]' <<< "$deferred" > "$TEST_STATE"
reject --prepare-manual
jq '.hold={reason:"investigating"}' <<< "$deferred" > "$TEST_STATE"
reject --prepare-manual
printf '%s\n' "$deferred" > "$TEST_STATE"
jq '.expected_paths+=["scripts/extra.py"]' "$test_env_root/result" > "$test_env_root/moved"
commit_index "$(jq --arg result "$(save "$test_env_root/moved")" '.result_sha256=$result' <<< "$receipt")"
reject --apply-manual
jq 'del(.entry_surface)' "$test_env_root/result" > "$test_env_root/missing"
commit_index "$(jq --arg result "$(save "$test_env_root/missing")" '.result_sha256=$result' <<< "$receipt")"
reject --apply-manual
jq 'del(.external_deliverable)' "$test_env_root/result" > "$test_env_root/ops"
commit_index "$(jq --arg result "$(save "$test_env_root/ops")" '.result_sha256=$result' <<< "$receipt")"
reject --apply-manual
commit_index "$receipt"
triage --apply-manual
state_read 41 | jq -e --argjson old "$deferred" '.state=="needs-advisor" and .advisor_episode_seq==1 and .attempts==1 and .risk_class=="P2" and .level=="L4" and .model_policy.step==null and .model_policy.history[0].failure==$old.model_policy.failure' >/dev/null
reject --apply-manual
[[ "$(wc -l < "$test_env_root/writes")" == 1 ]]
echo 'ok - deferred work retains the first episode, preserves the failure and rejects changed evidence'
