#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/matt-skills.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/scheduler.d/reports.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/scheduler.d/review-fixes.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/scheduler.d/clones.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/scheduler.d/review-rules.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/scheduler.d/worker-command.sh"

fail() { echo "reviewer-fixes.test.sh: $*" >&2; exit 1; }

report="$test_env_root/review.md"
cat >"$report" <<'REPORT'
VERDICT: READY

```review-findings
  {"findings":[{"id":"F1","severity":"P1","file":"src/example.ts","line":8,"rule":"Defect","status":"fixed-in-review","summary":"The empty value is not handled.","introduced_by":"candidate","base_evidence":"The base lacks this guard.","commit_sha":"1111111111111111111111111111111111111111","test":{"path":"src/example.test.mjs","name":"rejects an empty value"}}],"dispositions":[]}
```
REPORT

parsed="$(findings_block_of "$report")" || fail 'fixed-in-review finding with commit SHA and test was rejected'
[[ "$(jq -r '.findings[0].status' <<<"$parsed")" == fixed-in-review ]] || fail 'fixed-in-review status was lost'
[[ "$(jq -r '.findings[0].commit_sha' <<<"$parsed")" == 1111111111111111111111111111111111111111 ]] || fail 'fixed commit SHA was lost'
[[ "$(jq -r '.findings[0].test.path' <<<"$parsed")" == src/example.test.mjs ]] || fail 'test path was lost'
sed "s#src/example.test.mjs#src/example.test.ts#" "$report" > "$test_env_root/review-ts.md"
parsed_ts="$(findings_block_of "$test_env_root/review-ts.md")" || fail "fixed-in-review finding with a .test.ts path was rejected"
[[ "$(jq -r ".findings[0].test.path" <<<"$parsed_ts")" == src/example.test.ts ]] || fail "ts test path was lost"

jqf() { jq "$@"; }
unit_field() {
  case "$2" in
    .pr) printf '7\n' ;;
    '.branch // empty') printf '%s\n' "$TEST_BRANCH" ;;
    '.lane // empty') printf 'pr\n' ;;
    *) printf 'false\n' ;;
  esac
}
tick_pr_head() { printf '%s\n' "$TEST_REMOTE_HEAD"; }
ENGINE_ROOT="$(git rev-parse --show-toplevel)"
CODEX_ENV_ARGS=()
CODEX_PLUGINS_OFF_ARGS=()
CFG='{"models":[["gpt-6-luna","max"]]}'
SESSION_RE='^[0-9a-f-]{36}$'
provider_of() { case "$1" in claude-*) printf 'claude\n' ;; glm-*|GLM-*) printf 'zcode\n' ;; *) printf 'codex\n' ;; esac; }
worker_rules() { :; }
codex_mcp_disable_args() { :; }
session_role() { printf 'review\n'; }
session_usage_for_id() { printf '{"raw":1}\n'; }
session_file_for_id() { printf '/dev/null\n'; }
zf_zcode_bin_argv() { printf '%s\n' "$test_env_bin/zcode"; }
readonly_units="$test_env_root/readonly-units.json"
UNITS="$readonly_units"
printf '%s\n' '{"units":[{"id":"readonly-review","lane":"pr","branch":"agent/reviewer","session_ids":{"review":"123e4567-e89b-12d3-a456-426614174000"}}]}' > "$readonly_units"
readonly_repo="$test_env_root/readonly-repo"
git init -q -b agent/reviewer "$readonly_repo"
review_command=""
build_codex_command review gpt-6-luna max readonly-review 'review prompt' '' "$readonly_repo" codex
review_command=" ${CODEX_COMMAND[*]} "
[[ "$review_command" == *' -s read-only '* ]] || fail 'Codex review did not use a read-only sandbox'
[[ "$review_command" == *'本次评审工作目录只读'* ]] || fail 'Codex review prompt did not forbid edits and pushes'
build_codex_command rereview gpt-6-luna max readonly-review 'rereview prompt' '' "$readonly_repo" codex
[[ " ${CODEX_COMMAND[*]} " == *' -s read-only resume '* ]] || fail 'Codex rereview resume left the read-only sandbox'
build_codex_command review GLM-5.3 max readonly-review 'review prompt' '' "$readonly_repo" zcode
[[ " ${CODEX_COMMAND[*]} " == *'--mode plan '* ]] || fail 'ZCode review did not use plan mode'
[[ " ${CODEX_COMMAND[*]} " == *'不要调用 ExitPlanMode'*'含唯一一行 VERDICT'* ]] || fail 'ZCode review prompt does not ask for the full report as the final answer'
TEST_BRANCH=agent/reviewer
build_codex_command review claude-sonnet-5-5 high readonly-review 'review prompt' '' "$readonly_repo" claude
[[ " ${CODEX_COMMAND[*]} " == *'--permission-mode plan'* ]] || fail 'Claude review did not use plan mode'
[[ " ${CODEX_COMMAND[*]} " == *'--disallowedTools'* ]] || fail 'Claude review did not deny write and test commands'
[[ " ${CODEX_COMMAND[*]} " == *'Edit,Write,'* \
  && " ${CODEX_COMMAND[*]} " == *'Bash(git push:*)'* \
  && " ${CODEX_COMMAND[*]} " == *'Bash(bash *.test.sh)'* ]] \
  || fail 'Claude review did not explicitly deny edits, pushes, and test runs'
[[ " ${CODEX_COMMAND[*]} " == *'本次评审只读'* \
  && " ${CODEX_COMMAND[*]} " == *'保持 finding 为 open'* ]] \
  || fail 'Claude review prompt did not prohibit edits and keep findings open'
SUP="$test_env_root/supervisor"
mkdir -p "$SUP"
review_contract_rule() { printf 'review contract'; }
pr_review_prompt="$(review_prompt 7 title 1111111111111111111111111111111111111111 review-7.md pr)"
[[ "$pr_review_prompt" == *'所有 lane 的评审均为只读'* \
  && "$pr_review_prompt" == *'不得编辑代码、创建提交、推送分支或运行测试'* \
  && "$pr_review_prompt" == *'明确的 owner/head 决策'* \
  && "$pr_review_prompt" == *'`owner-waived` disposition'* \
  && "$pr_review_prompt" == *'`resolved` 状态'* \
  && "$pr_review_prompt" == *'否则发现保持 status `open`'* \
  && "$pr_review_prompt" != *'就地修复'* \
  && "$pr_review_prompt" != *'提交一个直接基于当前 head 的 commit'* ]] \
  || fail 'PR-lane review prompt invited edits, commits, pushes, or test runs'

checkout_remote="$test_env_root/checkout-remote.git"
checkout_seed="$test_env_root/checkout-seed"
checkout_repo="$test_env_root/checkout-repo"
git init -q --bare "$checkout_remote"
git init -q -b main "$checkout_seed"
git -C "$checkout_seed" config user.name Implementer
git -C "$checkout_seed" config user.email implementer@example.invalid
printf '%s\n' base > "$checkout_seed/source.sh"
git -C "$checkout_seed" add source.sh
git -C "$checkout_seed" commit -q -m base
checkout_base="$(git -C "$checkout_seed" rev-parse HEAD)"
git -C "$checkout_seed" remote add origin "$checkout_remote"
git -C "$checkout_seed" push -q origin main
git --git-dir="$checkout_remote" symbolic-ref HEAD refs/heads/main
git --git-dir="$checkout_remote" update-ref refs/pull/91/head "$checkout_base"
git clone -q "$checkout_remote" "$checkout_repo"
git -C "$checkout_repo" checkout -q -b agent/reviewer "$checkout_base"
checkout_pr_head "$checkout_repo" 91 "$checkout_base" "$checkout_base" agent/reviewer \
  || fail 'PR review checkout did not attach to its branch'
[[ "$(git -C "$checkout_repo" symbolic-ref --short HEAD)" == agent/reviewer ]] \
  || fail 'PR review checkout left the reviewer detached'
git -C "$checkout_repo" config user.name Reviewer
git -C "$checkout_repo" config user.email reviewer@example.invalid
git -C "$checkout_repo" commit -q --allow-empty -m unpushed
checkout_unpushed="$(git -C "$checkout_repo" rev-parse HEAD)"
if checkout_pr_head "$checkout_repo" 91 "$checkout_base" "$checkout_base" agent/reviewer; then
  fail 'PR review checkout reset an unpushed branch commit'
fi
[[ "$(git -C "$checkout_repo" rev-parse HEAD)" == "$checkout_unpushed" ]] \
  || fail 'PR review checkout lost an unpushed branch commit'

make_review_repo() {
  local dir="$1" branch="$2" source="$3" test_file="$4" large="${5:-false}" base_sha fix_sha
  mkdir -p "$dir/src" "$dir/engine"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.name Implementer
  git -C "$dir" config user.email implementer@example.invalid
  printf '%s\n' 'value() { printf "%s\\n" "$1"; }' > "$dir/$source"
  git -C "$dir" add "$source"
  git -C "$dir" commit -q -m base
  base_sha="$(git -C "$dir" rev-parse HEAD)"
  git -C "$dir" checkout -q -b "$branch"
  if [[ "$large" == true ]]; then
    {
      printf '%s\n' '#!/usr/bin/env bash'
      for n in $(seq 1 24); do printf 'value_%s=1\n' "$n"; done
    } > "$dir/$source"
  else
    cat > "$dir/$source" <<'SOURCE'
value() { [[ -n "$1" ]] && printf '%s\n' "$1" || printf 'empty\n'; }
SOURCE
  fi
  cat > "$dir/$test_file" <<'TEST'
#!/usr/bin/env bash
set -euo pipefail
[[ "$(bash -c 'source src/example.sh; value ""')" == empty ]]
TEST
  git -C "$dir" add "$source" "$test_file"
  reviewer_git_identity_configure "$dir" claude reviewer-test-model || fail 'reviewer identity was not configured'
  git -C "$dir" commit -q -m 'review: fix empty value handling'
  fix_sha="$(git -C "$dir" rev-parse HEAD)"
  printf '%s\n%s\n' "$base_sha" "$fix_sha"
}

write_fixed_report() {
  local path="$1" sha="$2" source="$3" test_file="$4"
  jq -cn --arg sha "$sha" --arg source "$source" --arg test "$test_file" \
    '{findings:[{id:"F1",severity:"P1",file:$source,line:1,rule:"Defect",status:"fixed-in-review",summary:"An empty value was not handled.",introduced_by:"candidate",base_evidence:"The base prints an empty value without the required behavior.",commit_sha:$sha,test:{path:$test,name:"returns the empty-value result"}}],dispositions:[]}' > "$path.block"
  {
    printf 'VERDICT: READY\n\n```review-findings\n'
    cat "$path.block"
    printf '```\n'
  } > "$path"
  rm -f "$path.block"
}

small_repo="$test_env_root/small"
readarray -t small_heads < <(make_review_repo "$small_repo" agent/small src/example.sh engine/example.test.sh)
small_base="${small_heads[0]}"; small_head="${small_heads[1]}"
small_report="$SUP/review-small.md"
write_fixed_report "$small_report" "$small_head" src/example.sh engine/example.test.sh
TEST_BRANCH=agent/small; TEST_REMOTE_HEAD="$small_base"
w="$(jq -cn --arg dir "$small_repo" --arg sha "$small_base" --arg head "$small_base" \
  '{workdir:$dir,sha:$sha,pr_head:$head,provider:"claude",model:"reviewer-test-model"}')"
v=; wsha=; wprhead=; report=review-small.md; rep="$small_report"
review_harvest_gate "$w" "$small_report" unit-small review || fail 'un-pushed review fix refusal failed'
[[ "$v" == NOT_READY ]] || fail 'an un-pushed reviewer fix was approved'
TEST_REMOTE_HEAD="$small_head"
v=; wsha=; wprhead=; report=review-small.md; rep="$small_report"
review_harvest_gate "$w" "$small_report" unit-small review || fail 'small review fix gate failed'
[[ "$v" == READY && "$wsha" == "$small_head" && "$wprhead" == "$small_head" ]] \
  || fail "small fixed-in-review finding did not reach the normal approve path on its commit (verdict=$v sha=$wsha head=$wprhead report=$report detail=$(sed -n '1,8p' "$rep" | tr '\n' ' '))"
[[ "$(jqf -r '.sha' <<<"$w")" == "$small_head" && "$(jqf -r '.pr_head' <<<"$w")" == "$small_head" ]] \
  || fail 'approved fix SHA was not carried into harvest state'

small_no_fix_report="$SUP/review-small-no-fixed-finding.md"
cat > "$small_no_fix_report" <<'REPORT'
VERDICT: READY

```review-findings
{"findings":[{"id":"F1","severity":"P1","file":"src/example.sh","line":1,"rule":"Defect","status":"open","summary":"The empty value is not handled.","introduced_by":"candidate","base_evidence":"The base prints an empty value without the required behavior.","rerun_command":"bash engine/example.test.sh","rerun_output":"the empty-value assertion failed"}],"dispositions":[]}
```
REPORT
TEST_BRANCH=agent/small; TEST_REMOTE_HEAD="$small_head"
w="$(jq -cn --arg dir "$small_repo" --arg sha "$small_base" --arg head "$small_base" \
  '{workdir:$dir,sha:$sha,pr_head:$head,provider:"claude",model:"reviewer-test-model"}')"
v=; wsha=; wprhead=; report=review-small-no-fixed-finding.md; rep="$small_no_fix_report"
review_harvest_gate "$w" "$small_no_fix_report" unit-small review || fail 'unauthorized reviewer edit refusal failed'
[[ "$v" == NOT_READY && "$report" == review-fix-refused-unit-small-*.md ]] \
  || fail 'a reviewer commit without fixed-in-review was approved'
denied_findings="$(findings_block_of "$rep")" || fail 'reviewer edit refusal report lost its findings block'
[[ "$(jqf -r 'any(.findings[]; .id=="RF1" and .status=="open")' <<<"$denied_findings")" == true ]] \
  || fail 'reviewer edit refusal report omitted its open gate finding'
[[ "$(git -C "$small_repo" rev-parse HEAD)" == "$small_head" ]] \
  || fail 'the unauthorized reviewer commit fixture no longer reproduces the moved head'

large_repo="$test_env_root/large"
readarray -t large_heads < <(make_review_repo "$large_repo" agent/large src/example.sh engine/example.test.sh true)
large_base="${large_heads[0]}"; large_head="${large_heads[1]}"
large_report="$SUP/review-large.md"
write_fixed_report "$large_report" "$large_head" src/example.sh engine/example.test.sh
TEST_BRANCH=agent/large; TEST_REMOTE_HEAD="$large_head"
w="$(jq -cn --arg dir "$large_repo" --arg sha "$large_base" --arg head "$large_base" \
  '{workdir:$dir,sha:$sha,pr_head:$head,provider:"claude",model:"reviewer-test-model"}')"
v=; wsha=; wprhead=; report=review-large.md; rep="$large_report"
review_harvest_gate "$w" "$large_report" unit-large review || fail 'large review fix refusal failed'
[[ "$v" == NOT_READY && "$report" == review-fix-refused-unit-large-*.md ]] \
  || fail 'large fixed-in-review finding did not become request-changes'
large_gate="$(findings_block_of "$rep")" || fail 'large fix refusal did not keep a machine-readable finding'
[[ "$(jq -r '.findings[0].status' <<<"$large_gate")" == open \
  && "$(jq -r '.findings[0].summary' <<<"$large_gate")" == *'limit 20'* ]] \
  || fail 'the refused large finding was not reopened with the scope reason'

identity_report_one="$SUP/review-identity-one.md"
cat >"$identity_report_one" <<'REPORT'
VERDICT: NOT_READY

```review-findings
{"findings":[{"id":"F1","severity":"P1","file":"src/service.sh","line":12,"rule":"Defect","status":"open","summary":"The service accepts an empty token.","introduced_by":"candidate","base_evidence":"The base has no token guard.","rerun_command":"grep -n token src/service.sh","rerun_output":"12: token is used without a guard"},{"id":"F2","severity":"P2","file":"src/service.sh","line":20,"rule":"Maintainability","status":"open","summary":"The helper is hard to read.","introduced_by":"candidate","base_evidence":"The helper was added on the candidate.","rerun_command":"sed -n '20p' src/service.sh","rerun_output":"20: helper"}],"dispositions":[]}
```
REPORT
STAMP=2026-12-02T00:00:00Z
identity_update="$(review_findings_update "$identity_report_one" review-identity-one.md '{}')"
identity_unit_one="$(jq -c ". $identity_update" <<<'{"history":[],"review_findings":[]}')"
[[ "$(jq -r '.review_findings[0].findings | map(.id) | join(",")' <<<"$identity_unit_one")" == F1 ]] \
  || fail 'the first repair round did not keep only the P1 finding in routing'
[[ "$(jq -r '.review_findings[0].all_findings | map(.id) | join(",")' <<<"$identity_unit_one")" == F1,F2 ]] \
  || fail 'the first repair round did not retain the P2 finding in history'

owner_waiver_repair="$SUP/repair-owner-waiver.md"
cat >"$owner_waiver_repair" <<'REPORT'
```review-findings
{"findings":[{"id":"F1","severity":"P1","file":"src/service.sh","line":12,"rule":"Defect","class":"null-guard","status":"resolved","summary":"The accepted risk remains.","introduced_by":"candidate","base_evidence":"The base has no token guard.","rerun_command":"grep -n token src/service.sh","rerun_output":"12: token is used without a guard"}],"dispositions":[{"id":"F1","disposition":"owner-waived","reason":"Owner/head decision: supervisor ruling says waive F1 for this PR."}]}
```
REPORT
owner_waiver_update="$(review_dispositions_update "$owner_waiver_repair" "$identity_unit_one")"
owner_waiver_unit="$(jq -c ". $owner_waiver_update" <<<"$identity_unit_one")"
jq -e '.review_findings[-1].disposition_block == "incomplete" and .review_findings[-1].dispositions == []' \
  <<<"$owner_waiver_unit" >/dev/null \
  || fail 'the production repair disposition path accepted a reviewer owner waiver'

identity_repair="$SUP/repair-identity-one.md"
cat >"$identity_repair" <<'REPORT'
```review-findings
{"findings":[{"id":"F1","severity":"P1","file":"src/service.sh","line":12,"rule":"Defect","status":"open","summary":"The service accepts an empty token.","introduced_by":"candidate","base_evidence":"The base has no token guard.","rerun_command":"grep -n token src/service.sh","rerun_output":"12: token is used without a guard"},{"id":"F2","severity":"P2","file":"src/service.sh","line":20,"rule":"Maintainability","status":"open","summary":"The helper is hard to read.","introduced_by":"candidate","base_evidence":"The helper was added on the candidate.","rerun_command":"sed -n '20p' src/service.sh","rerun_output":"20: helper"}],"dispositions":[{"id":"F1","disposition":"fixed","reason":"The guard was added."},{"id":"F2","disposition":"out-of-scope","reason":"The helper is unchanged."}]}
```
REPORT
identity_disposition_update="$(review_dispositions_update "$identity_repair" "$identity_unit_one")"
identity_unit_one="$(jq -c ". $identity_disposition_update" <<<"$identity_unit_one")"

identity_report_two="$SUP/review-identity-two.md"
cat >"$identity_report_two" <<'REPORT'
VERDICT: NOT_READY

```review-findings
{"findings":[{"id":"R7","severity":"P1","file":"src/service.sh","line":12,"rule":"Defect","status":"resolved","summary":"The service accepts an empty token.","introduced_by":"candidate","base_evidence":"The base has no token guard.","rerun_command":"grep -n token src/service.sh","rerun_output":"12: token is guarded now"}],"dispositions":[]}
```
REPORT
identity_update="$(review_findings_update "$identity_report_two" review-identity-two.md '{}')"
identity_unit_two="$(jq -c ". $identity_update" <<<"$identity_unit_one")"
[[ "$(jq -r '.review_findings | map(.findings[].id) | join(",")' <<<"$identity_unit_two")" == F1,F1 ]] \
  || fail 'the same finding did not retain one identity across repair rounds'
[[ "$(jq -r '.review_findings[-1].all_findings[0].attempts | length' <<<"$identity_unit_two")" == 2 \
  && "$(jq -r '.review_findings[-1].all_findings[0].attempts[0].rerun_command' <<<"$identity_unit_two")" == 'grep -n token src/service.sh' \
  && "$(jq -r '.review_findings[-1].all_findings[0].attempts[0].rerun_output' <<<"$identity_unit_two")" == '12: token is used without a guard' \
  && "$(jq -r '.review_findings[-1].all_findings[0].attempts[0].status' <<<"$identity_unit_two")" == open \
  && "$(jq -r '.review_findings[-1].all_findings[0].attempts[0].disposition' <<<"$identity_unit_two")" == fixed \
  && "$(jq -r '.review_findings[-1].all_findings[0].attempts[1].rerun_output' <<<"$identity_unit_two")" == '12: token is guarded now' \
  && "$(jq -r '.review_findings[-1].all_findings[0].attempts[1].status' <<<"$identity_unit_two")" == resolved ]] \
  || fail 'the same finding did not retain ordered rerun evidence and disposition'

identity_report_three="$SUP/review-identity-three.md"
cat >"$identity_report_three" <<'REPORT'
VERDICT: NOT_READY

```review-findings
{"findings":[{"id":"F1","severity":"P1","file":"src/service.sh","line":13,"rule":"Defect","status":"open","summary":"The service accepts an empty token.","introduced_by":"candidate","base_evidence":"The base has no token guard.","rerun_command":"grep -n token src/service.sh","rerun_output":"13: token is used without a guard"}],"dispositions":[]}
```
REPORT
identity_update="$(review_findings_update "$identity_report_three" review-identity-three.md '{}')"
identity_unit_three="$(jq -c ". $identity_update" <<<"$identity_unit_two")"
[[ "$(jq -r '.review_findings[-1].all_findings[0].id' <<<"$identity_unit_three")" == F3 \
  && "$(jq -r '.review_findings[0].all_findings[0].id' <<<"$identity_unit_three")" == F1 \
  && "$(jq -r '.review_findings | length' <<<"$identity_unit_three")" == 3 ]] \
  || fail 'a changed production call site did not allocate a new identity or retain history'

escape_report="$SUP/review-escape.md"
cat >"$escape_report" <<'REPORT'
VERDICT: NOT_READY

```review-findings
{"findings":[{"id":"F1","severity":"P1","file":"src/service.sh","line":12,"rule":"Defect","status":"open","summary":"grep -E 'a\\s+b' & sed drop the match.","introduced_by":"candidate","base_evidence":"The base has no grep.","rerun_command":"grep -nE 'a\\s' src/service.sh","rerun_output":"12: a  b & c"}],"dispositions":[]}
```
REPORT
escape_update="$(review_findings_update "$escape_report" review-escape.md '{}')"
escape_unit="$(jq -c ". $escape_update" <<<'{"history":[],"review_findings":[]}')" \
  || fail 'a finding with a backslash or & broke the review_findings filter'
[[ "$(jq -r '.review_findings[0].all_findings[0].summary' <<<"$escape_unit")" == "grep -E 'a\\s+b' & sed drop the match." ]] \
  || fail 'review_findings_update changed a backslash or & in finding text'
escape_repair="$SUP/repair-escape.md"
cat >"$escape_repair" <<'REPORT'
```review-findings
{"findings":[{"id":"F1","severity":"P1","file":"src/service.sh","line":12,"rule":"Defect","status":"open","summary":"grep -E 'a\\s+b' & sed drop the match.","introduced_by":"candidate","base_evidence":"The base has no grep.","rerun_command":"grep -nE 'a\\s' src/service.sh","rerun_output":"12: a  b & c"}],"dispositions":[{"id":"F1","disposition":"fixed","reason":"Matched a\\s+b & guarded it."}]}
```
REPORT
escape_disposition="$(review_dispositions_update "$escape_repair" "$escape_unit")"
escape_unit="$(jq -c ". $escape_disposition" <<<"$escape_unit")" \
  || fail 'a disposition with a backslash or & broke the review_dispositions filter'
[[ "$(jq -r '.review_findings[-1].dispositions[0].reason' <<<"$escape_unit")" == 'Matched a\s+b & guarded it.' ]] \
  || fail 'review_dispositions_update changed a backslash or & in a disposition reason'

echo 'reviewer-fixes.test.sh: PASS (review gate and finding history)'
