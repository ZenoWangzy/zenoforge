#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export ZF_REPO_DIR="$test_env_root/project" ZF_CONFIG_ROOT="$test_env_root/project/.zenoforge"
git init -q -b main "$ZF_REPO_DIR"
cd "$ZF_REPO_DIR"
git config user.email fixture@example.invalid
git config user.name fixture
mkdir -p .zenoforge/state "$AGENT_HOME/state" scripts
jq '.switches["roadmap-order"]=false | .roles.advisor={provider:"subagent",model:"fixture-agent",disabled:false}' "$engine/model-policy.default.json" > "$AGENT_HOME/model-policy.json"
source "$engine/lib.sh"
source "$engine/advisor-core.sh"
declare -A ADVISOR_TICKET_LOCK_FDS=() BATCH_SELECTION_GATES=()
printf '{"rulings":[{"id":"nonproduct-lane-routing","membership":{"labels":["tooling"]}}]}\n' > .zenoforge/state/rulings.json
printf '{"advisor":{"provider":"subagent"}}\n' > .zenoforge/night.json
for name in export.py export.test.py audit.test.py replacement.py; do echo before > "scripts/$name"; done
commit() {
  git add . && git commit -qm "$1"
  git update-ref refs/remotes/origin/main HEAD
}
commit initial
evidence=.zenoforge/evidence
prefix="$evidence/guarded-review/41"
objects="$AGENT_HOME/delivery-evidence/objects"
mkdir -p "$objects" "$prefix/2" "$evidence/triage/41" "$evidence/advisor/41"
ticket="$test_env_root/ticket"
scope="$test_env_root/scope"
state="$(state_file 41)"
export PATH="$test_env_bin:$PATH"
printf '%s\n' "${ALL_STATE_LABELS[@]}" > "$test_env_root/labels"
echo '{"number":41,"state":"OPEN","title":"Export","body":"Verify totals","comments":[],"author":{"login":"reporter"},"createdAt":"2026-01-04T00:00:00Z","updatedAt":"2026-01-04T00:00:00Z","labels":[{"name":"ready-for-agent"},{"name":"session-owned"}]}' > "$ticket"
echo '{"paths":["scripts/export.py","scripts/export.test.py"],"required_test_paths":["scripts/export.test.py"]}' > "$scope"
cat > "$test_env_bin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
dir="$ZF_AGENT_TEST_ROOT"
case "$*" in
  "pr view 42 "*) printf 'OPEN\t%s\t\n' "$head" ;;
  "issue view 41 "*) cat "$dir/ticket" ;;
  *"/issues/41/labels "*) jq '[.labels]' "$dir/ticket" ;;
  *"pulls?state=closed"*) echo '[]' ;;
  *"pulls?state=open"*) echo '[[]]' ;;
  *"/issues/41/timeline"*|*sub_issues*) echo '[]' ;;
  *"/git/ref/heads/main"*)
    if [[ -f "$dir/moved" ]]; then printf '%040d\n' 1; else git -C "$ZF_REPO_DIR" rev-parse HEAD; fi ;;
  "api graphql "*)
    if [[ -f "$dir/drift" && -f "$dir/seen" ]]; then touch "$dir/moved"; fi
    if [[ -f "$dir/take" && -f "$dir/seen" ]]; then
      mkdir -p "$ZF_REPO_DIR/.scratch-supervisor/autopi"
      echo '{"units":[{"issue":41,"stage":"implement"}]}' > "$ZF_REPO_DIR/.scratch-supervisor/autopi/units.json"
    fi
    if [[ -f "$dir/take" || -f "$dir/drift" ]]; then touch "$dir/seen"; fi
    if [[ -f "$dir/census" ]]; then cat "$dir/census"; else
      echo '[{"data":{"repository":{"pullRequests":{"totalCount":0,"nodes":[],"pageInfo":{"hasNextPage":false}}}}}]'
    fi
    if [[ -f "$dir/race" ]]; then cp "$dir/race" "$dir/census"; fi ;;
  "label list "*) cat "$dir/labels" ;;
  "issue edit 41 "*)
    [[ ! -e "$dir/fail" ]] || exit 1
    case "$*" in *"--add-label needs-advisor"*) stage=needs-advisor ;; *) stage=ready-for-agent ;; esac
    jq --arg stage "$stage" '.labels[0].name=$stage' "$dir/ticket" > "$dir/next"
    mv "$dir/next" "$dir/ticket" ;;
  "issue comment 41 "*) echo "https://github.com/$ZF_REPO/issues/41#issuecomment-37"; echo posted >> "$dir/comments" ;;
  "variable get "*) echo 2 ;;
  *"/pulls/42")
    if [[ -s "$dir/merged" ]]; then cat "$dir/merged"; exit; fi
    jq -n --arg head "$head" --arg main "$(git -C "$ZF_REPO_DIR" rev-parse main)" --arg repo "$ZF_REPO" '
    {number:42,state:"open",body:"Refs #41",user:{login:"worker"},base:{sha:$main,ref:"main",repo:{full_name:$repo}},head:{sha:$head,repo:{full_name:$repo}}}' ;;
  *"/issues/41") echo '{"state":"open","number":41,"labels":[{"name":"session-owned"},{"name":"ready-for-agent"}]}' ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac
SH
printf '#!/usr/bin/env bash\nexit 0\n' > "$test_env_bin/systemctl"
chmod +x "$test_env_bin/gh" "$test_env_bin/systemctl"
save() {
  local key
  key="$(sha256sum <"$1" | cut -d' ' -f1)"
  cp "$1" "$objects/$key"
  printf '%s' "$key"
}
deny() {
  if "$@" > "$test_env_root/out" 2>&1; then echo "unexpected acceptance: $*" >&2; exit 1; fi
}
triage() { AGENT_DRY_RUN=0 bash "$engine/run-triage.sh" "$@" "$scope" 41; }
advisor() { AGENT_DRY_RUN=0 bash "$engine/run-advisor.sh" "$@" 41; }
request="$test_env_root/request"
result="$test_env_root/result"
approve() {
  local kind="$1" role="$2" actor="$3" path
  path="$evidence/$kind/41/$episode.json"
  jq --arg input "$(save "$request")" --arg output "$(save "$result")" --arg role "$role" --arg actor "$actor" '
    {version,repo,issue,episode,base,model,request_sha256:$input,result_sha256:$output,requester_sha256:("a"*64),
      ($role+"_sha256"):($actor*64),approver_sha256:("c"*64),expires_at:"2099-01-01T00:00:00Z"}' "$request" > "$path"
  commit "$kind"
}
measure() {
  jq '{state:"ready-for-agent",category:"bug",risk_class:"P2",level:"L4",brief_md:"Check export isolation at abcdef7",notes_md:"",
    entry_surface:"CLI",acceptor:"maintainer",advisor_reason:"security",expected_packages:.paths,expected_paths:.paths,related:[],
    suspected_shared_cause:null,estimated_changed_lines:40,external_deliverable:{required:true,location:"test host",reason:"check deployment"}}' "$scope" > "$result"
  approve triage worker "$1"
}
advise() {
  advisor --prepare-subagent > "$request"
  jq '{verdict:"advised",recut_md:"",founder_question_md:"",founder_subject:"",risk_class:"P2",level:"L4",
    reasoning_md:"The export must bind the tenant.",decision_md:"Use the existing export key from abcdef7.",merge_conditions_md:"Check isolation.",
    required_test_paths,expected_packages_addendum:[],plan:{changes:[{file:"scripts/export.py",symbol:"export",change:"Verify tenant"}],
    tests_fail_first:.required_test_paths,non_goals:["Imports"],candidate_problems:[],selected_problem:null}}' "$scope" > "$result"
  approve advisor advisor "$1"
  if [[ "$episode" == 2 ]]; then
    cp "$state" "$test_env_root/pending"
    cp "$ticket" "$test_env_root/normal"
    jq '.labels+=[{name:"tooling"}]' "$test_env_root/normal" > "$ticket"
    deny advisor
    cmp "$state" "$test_env_root/pending"
    cp "$test_env_root/normal" "$ticket"
    jq '.[0].data.repository.pullRequests.nodes[0] |= (.title="Refs #41" | .files.nodes[0].path="unrelated.py")' "$test_env_root/cross" > "$test_env_root/census"
    deny advisor
    cmp "$state" "$test_env_root/pending"
    rm "$test_env_root/census"
    for event in take drift; do
      touch "$test_env_root/$event"
      deny advisor
      cmp "$state" "$test_env_root/pending"
      if [[ "$event" == take ]]; then
        test -e "$ZF_REPO_DIR/.scratch-supervisor/autopi/units.json"
        rm "$ZF_REPO_DIR/.scratch-supervisor/autopi/units.json"
        rmdir "$ZF_REPO_DIR/.scratch-supervisor/autopi" "$ZF_REPO_DIR/.scratch-supervisor"
      else
        test -e "$test_env_root/moved"
      fi
      rm -f "$test_env_root/$event" "$test_env_root/moved" "$test_env_root/seen"
    done
  fi
  advisor
  jq -e --argjson episode "$episode" '.guarded and .state=="ready-for-agent" and .advisor_episode_seq==$episode' "$state" >/dev/null
}
assignment() {
  jq --arg author "$1" --arg repo "$REPO" '{version:1,$repo,issue:41,author_sha256:($author*64),approver_sha256:("c"*64),
    guarded_at,brief_md,merge_conditions_md,expected_packages,required_test_paths,advisor_episode_seq}' "$state"
}
episode=1
triage --prepare-manual > "$request"
measure b
triage --apply-manual
jq '.advisor_episode_seq=2' "$state" > "$test_env_root/reasked"
ordinary_assignment 41 "$(cat "$test_env_root/reasked")"
python3 -I -B "$engine/advisor-subagent.py" prepare "$REPO" 41 "$(git rev-parse HEAD)" "$ZF_REPO_DIR" "$AGENT_HOME" \
  subagent:fixture-agent 3<"$ticket" 4<"$test_env_root/reasked" | jq -e '.episode==2 and (has("manual_triage") | not)' >/dev/null
advise d
assignment f > "$test_env_root/first"
old_scope="$(save "$test_env_root/first")"
echo "$old_scope" > "$prefix/scope.sha256"
commit assignment
old_state="$(save "$state")"
ordinary_assignment 41 "$(state_read 41)"
advisor_batch_claim_ticket 41
unlock_fd "${ADVISOR_TICKET_LOCK_FDS[41]}"
unset 'ADVISOR_TICKET_LOCK_FDS[41]'
jq '.body="## What to build\nVerify totals"' "$ticket" > "$test_env_root/precut"
cp "$test_env_root/precut" "$ticket"
episode=2
jq -n --arg repo "$REPO" --arg base "$(git rev-parse HEAD)" --arg old "$old_scope" --arg saved "$old_state" '
  {version:1,$repo,issue:41,episode:2,$base,previous_scope_sha256:$old,previous_state_sha256:$saved,
    released_by_sha256:("f"*64),author_sha256:("f"*64),
    required_tests:{"scripts/audit.test.py":"The same export writes the audit record in one transaction."}}' > "$test_env_root/handoff"
jq --arg handoff "$(save "$test_env_root/handoff")" '
  {version,repo,issue,episode,base,handoff_sha256:$handoff,approver_sha256:("c"*64),
    expires_at:"2099-01-01T00:00:00Z"}' "$test_env_root/handoff" > "$test_env_root/grant"
grant="$(save "$test_env_root/grant")"
jq --arg grant "$grant" '.paths+=["scripts/audit.test.py"] | .required_test_paths+=["scripts/audit.test.py"] | .supplement_sha256=$grant' "$scope" > "$test_env_root/new"
cp "$test_env_root/new" "$scope"
deny triage --prepare-manual
echo "$grant" > "$prefix/2/supplement.sha256"
commit release
deny ordinary_assignment 41 "$(cat "$state")"
git update-ref refs/remotes/origin/main HEAD^
deny ordinary_assignment 41 "$(cat "$state")"
git update-ref refs/remotes/origin/main HEAD
touch "$test_env_root/moved"
deny ordinary_assignment 41 "$(cat "$state")"
rm "$test_env_root/moved"
triage --prepare-manual > "$request"
jq -e --arg grant "$grant" '.episode==2 and .scope.supplement_sha256==$grant' "$request" >/dev/null
raw() {
  python3 -I -B "$engine/manual-triage.py" prepare "$REPO" 41 "$(git rev-parse HEAD)" "$ZF_REPO_DIR" "$AGENT_HOME" \
    "$(jq -r .model "$request")" "$scope" "$request" "$request" "$state" ready-for-agent needs-advisor on-hold 3<"$ticket" 4<<<'[]'
}
raw >/dev/null
for change in '.paths|=.[1:]' '.required_test_paths|=.[1:]' '.paths+=["scripts/replacement.py"]' '.supplement_sha256="a"*64'; do
  jq "$change" "$test_env_root/new" > "$scope"
  deny raw
done
cp "$test_env_root/new" "$scope"
for change in '.hold="blocked"' '.run={outcome:"rejected"}' '.advisor_episode_seq=2' '.advisor_decision="replacement"'; do
  jq "$change" "$objects/$old_state" > "$state"
  deny raw
done
cp "$objects/$old_state" "$state"
for bad in '.released_by_sha256="8"*64' '.author_sha256="c"*64' '.required_tests={"scripts/replacement.py":"Coverage"}' '.required_tests={"scripts/audit.test.sql":"Coverage"}'; do
  git switch -q --detach main^
  jq "$bad" "$test_env_root/handoff" > "$test_env_root/invalid"
  jq --arg handoff "$(save "$test_env_root/invalid")" '.handoff_sha256=$handoff' "$test_env_root/grant" > "$test_env_root/invalid-grant"
  wrong="$(save "$test_env_root/invalid-grant")"
  mkdir -p "$prefix/2"
  echo "$wrong" > "$prefix/2/supplement.sha256"
  git add "$prefix/2/supplement.sha256"
  git commit -qm invalid
  jq --arg wrong "$wrong" '.supplement_sha256=$wrong' "$test_env_root/new" > "$scope"
  deny raw
  git switch -q main
done
cp "$test_env_root/new" "$scope"
echo '[{"data":{"repository":{"pullRequests":{"totalCount":1,"nodes":[{"number":45,"title":"Another change","body":"","headRefName":"other","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","changedFiles":1,"files":{"totalCount":1,"nodes":[{"path":"scripts/audit.test.py","changeType":"MODIFIED"}]}}],"pageInfo":{"hasNextPage":false}}}}}]' > "$test_env_root/race"
cp "$test_env_root/race" "$test_env_root/cross"
measure 7
deny triage --apply-manual
cmp "$objects/$old_state" "$state"
grep -F 'overlaps assignment' "$test_env_root/out"
rm "$test_env_root/race" "$test_env_root/census"
touch "$test_env_root/fail"
deny triage --apply-manual
cmp "$objects/$old_state" "$state"
rm "$test_env_root/fail"
triage --apply-manual
jq -e --arg grant "$grant" '.state=="needs-advisor" and .advisor_episode_seq==2 and .manual_triage.supplement_sha256==$grant and
  (has("guarded") or has("advisor_plan") or has("advisor_decision") or has("advisor_last_verdict") or has("advisor_ruled_at")|not)
  and .merge_conditions_md=="Check isolation." and .ops_acceptance_after_release.status=="pending"
  and (.brief_md|contains("[object-id-redacted]"))' "$state" >/dev/null
deny raw
deny advisor
deny advisor_batch_claim_ticket 41
[[ "${BATCH_SELECTION_GATES[41]}" == guarded-supplement && -z "${ADVISOR_TICKET_LOCK_FDS[41]:-}" ]]
flock -n "$(advisor_ticket_lock_file 41)" true
jq -e '.precut and .ops_acceptance_after_release.status=="pending"' "$state" >/dev/null
advisor_batch_member_state_changed 41 "$(cat "$state")" "$(cat "$ticket")"
[[ "$ADVISOR_BATCH_MEMBER_STALE_REASON" == guarded-supplement ]]
advise 8
cmp "$prefix/scope.sha256" <(echo "$old_scope")
jq -e --arg grant "$grant" '.episode==2 and .manual_triage.supplement_sha256==$grant' "$request" >/dev/null
echo 'ok - new measurement and independent advice, no stale guarded state, overlapping writer, replay or partial transition'
export head
scope2="$prefix/2/scope.sha256"
second="$test_env_root/second"
assignment f | jq --slurpfile current "$state" --arg advisor "$(git rev-parse main)" \
  '. + {manual_triage:$current[0].manual_triage,advisor_approval:$advisor}' > "$second"
new_scope="$(save "$second")"
candidate() {
  git switch -q -c "$1"
  echo corrected > scripts/export.test.py
  echo corrected > scripts/audit.test.py
  git commit -qam coverage
  head="$(git rev-parse HEAD)"
  git switch -q main
}
review() {
  local base index
  base="$(git merge-base main "$head")"
  printf -- '- Fixed point: %s\n- Head: %s\nVERDICT: READY\n' "$base" "$head" > "$test_env_root/review"
  index="$prefix/42/$head.json"
  mkdir -p "$prefix/42"
  jq -n --arg repo "$REPO" --arg head "$head" --arg base "$base" --arg scope "$new_scope" --arg review "$(save "$test_env_root/review")" \
    --arg login "$(printf worker | sha256sum | cut -d' ' -f1)" '
    {version:1,$repo,issue:41,pr:42,$head,$base,expires_at:"2099-01-01T00:00:00Z",author_sha256:("f"*64),
      reviewer_sha256:("9"*64),approver_sha256:("c"*64),pr_author_sha256:$login,scope_sha256:$scope,review_sha256:$review}' > "$index"
  commit review
  jq -n --arg head "$head" '[{data:{repository:{pullRequests:{totalCount:1,nodes:[{number:42,headRefOid:$head,changedFiles:2,
    files:{totalCount:2,nodes:[]}}],pageInfo:{hasNextPage:false}}}}}]' > "$test_env_root/census"
}
check() { AGENT_DRY_RUN=0 bash "$engine/guarded-review.sh" "$1" 41 42 "$head"; }
candidate early
review
deny check admit
echo "$new_scope" > "$scope2"
commit new-assignment
deny check admit
git switch -q early
git merge -q --no-ff -m refresh main
head="$(git rev-parse HEAD)"
git switch -q main
review
deny check admit
candidate fresh
review
deny guarded_review_effect 41 42 "$head" "$(git rev-parse main)" "" "" invalid unexpected merge -- false
grep -F 'missing second episode receipt' "$test_env_root/out"
RELEASE_PR_CACHE[42]='{"number":42,"merged":true,"base":{"ref":"main"},"merge_commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}'
deny merged_pr_main_row 42 41
jq -e '.run == null' "$state" >/dev/null
unset 'RELEASE_PR_CACHE[42]'
check check | jq -e '.status=="eligible"' >/dev/null
cp "$state" "$test_env_root/fresh"
for change in 'del(.manual_triage)' '.manual_triage.supplement_sha256="a"*64' '.advisor_episode_seq=1' '.advisor_decision="stale"'; do
  jq "$change" "$test_env_root/fresh" > "$state"
  deny check admit
done
cp "$test_env_root/fresh" "$state"
check admit | jq -e '.status=="admitted"' >/dev/null
check admit | jq -e '.status=="unchanged"' >/dev/null
git switch -q -c revoked
cp "$prefix/42/$head.json" "$test_env_root/fixed"
git rm -q "$prefix/42/$head.json"
commit withdraw-head
cp "$test_env_root/fixed" "$prefix/42/$head.json"
commit restore-head
deny check admit
git switch -q -c replaced main
git rm -q "$prefix/2/supplement.sha256"
commit revoke-handoff
deny ordinary_assignment 41 "$(cat "$objects/$old_state")"
git switch -q -c original main
echo withdrawn > "$prefix/scope.sha256"
commit revoke
deny check admit
echo "$old_scope" > "$prefix/scope.sha256"
commit rewrite
deny check admit
git switch -q main
git merge -q --squash fresh
commit merged
gh api "repos/$REPO/pulls/42" | jq --arg sha "$(git rev-parse main)" --arg now "$(date -u +%FT%TZ)" \
  '. + {state:"closed",merged:true,merge_commit_sha:$sha,merged_at:$now}' > "$test_env_root/merged.next"
mv "$test_env_root/merged.next" "$test_env_root/merged"
cp "$state" "$test_env_root/admitted"
mv "$state" "$test_env_root/lost-state"
deny merged_pr_main_row 42 41
[[ ! -e "$state" ]]
deny guarded_review_effect 41 42 "$head" "$(git rev-parse main^)" "" "$(git rev-parse main)" invalid unexpected merge -- false
grep -F 'missing second episode receipt' "$test_env_root/out"
mv "$test_env_root/lost-state" "$state"
jq 'del(.run.evidence.guarded_review)' "$test_env_root/admitted" > "$state"
deny merged_pr_main_row 42 41
cp "$test_env_root/admitted" "$state"
merged_pr_main_row 42 41 | grep -F "$(git rev-parse main)"
echo 'ok - fresh scope must precede every candidate parent and bind both reviews, including retries and revocation'
