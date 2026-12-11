#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$MODEL_POLICY_TEST_REPO/tools/merge-pr.sh"
class="$MODEL_POLICY_TEST_REPO/tools/pr-runtime-class.sh"
fail() { printf 'pr-runtime-class.test.sh: %s\n' "$*" >&2; exit 1; }

expect() {
  local out
  out="$(printf '%s\n' "$3" | bash "$class")" || :
  [[ "$out" == "$2"* ]] || fail "$1: expected $2, got: $out"
}
hdr() { printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1,2 +1,2 @@\n' "$1" "$1" "$1" "$1"; }

expect 'docs only' non-runtime "$(hdr docs/guide.txt; printf -- '-old\n+new')"
expect 'markdown only' non-runtime "$(hdr engine/README.md; printf -- '-old\n+new')"
expect 'test only' non-runtime "$(hdr engine/foo.test.sh; printf -- '-echo a\n+echo b')
$(hdr engine/bar.test.mjs; printf -- '+assert(1)')"
expect 'shell comment only' non-runtime "$(hdr engine/foo.sh; printf -- ' echo hi\n-# old why\n+# new why\n+\n')"
expect 'js comment only' non-runtime "$(hdr engine/foo.mjs; printf -- '+// note\n+/* a\n+ * b\n+ */')"
expect 'docs plus comment' non-runtime "$(hdr docs/a.md; printf -- '+x')
$(hdr tools/x.sh; printf -- '+  # why')"
expect 'one code line' runtime "$(hdr engine/foo.sh; printf -- '-echo a\n+echo b')"
expect 'comment plus code' runtime "$(hdr engine/foo.sh; printf -- '+# why\n+echo b')
$(hdr docs/a.md; printf -- '+x')"
expect 'shebang change' runtime "$(hdr engine/foo.sh; printf -- '-#!/bin/sh\n+#!/bin/bash')"
expect 'json is code' runtime "$(hdr engine/x.json; printf -- '+# not a comment')"
expect 'code beside a test' runtime "$(hdr engine/foo.test.sh; printf -- '+x')
$(hdr engine/foo.sh; printf -- '+echo b')"
expect 'rename of code' runtime 'diff --git a/engine/a.sh b/engine/b.sh
similarity index 100%
rename from engine/a.sh
rename to engine/b.sh'
expect 'mode change' runtime 'diff --git a/engine/a.sh b/engine/a.sh
old mode 100644
new mode 100755'
expect 'binary' runtime 'diff --git a/engine/a.png b/engine/a.png
Binary files a/engine/a.png and b/engine/a.png differ'
expect 'empty diff' runtime ''

sha=0123456789abcdef0123456789abcdef01234567
view() {
  jq -cn --arg s "$1" --arg g "$2" --arg h "$3" '{headRefOid:$h, statusCheckRollup:[
    {__typename:"CheckRun",workflowName:"engine-tests",name:"select",status:"COMPLETED",conclusion:$s,startedAt:"2026-12-11T10:00:00Z"},
    {__typename:"CheckRun",workflowName:"public-text",name:"guard",status:"COMPLETED",conclusion:$g,startedAt:"2026-12-11T10:00:00Z"},
    {__typename:"CheckRun",workflowName:"engine-tests",name:"suites (0)",status:"IN_PROGRESS",conclusion:"",startedAt:"2026-12-11T10:00:00Z"}]}'
}
[[ "$(view SUCCESS SUCCESS $sha | merge_pr_light_checks_ok $sha)" == 2 ]] || fail 'green light checks with pending suites were not accepted'
view FAILURE SUCCESS $sha | merge_pr_light_checks_ok $sha >/dev/null && fail 'failed select accepted'
view SUCCESS SUCCESS ffffffffffffffffffffffffffffffffffffffff | merge_pr_light_checks_ok $sha >/dev/null && fail 'other head accepted'
jq -c '.statusCheckRollup |= map(select(.name != "guard"))' <<<"$(view SUCCESS SUCCESS $sha)" | merge_pr_light_checks_ok $sha >/dev/null && fail 'missing guard accepted'

pr_diff_text=''; pr_paths='["engine/foo.sh"]'
gh() { case "$*" in 'pr diff '*) printf '%s\n' "$pr_diff_text" ;; 'pr view '*) view SUCCESS SUCCESS $sha ;; *) return 1 ;; esac; }
merge_pr_view() { jq -cn --argjson p "$pr_paths" '{body:"", commits:[], files:($p | map({path:.}))}'; }
merge_pr_ci_green_check_count() { printf 'pending checks: suites\n'; return 1; }
merge_pr_refuse() { printf 'refused: %s\n' "$2" >&2; return 1; }
pr_diff_text="$(hdr engine/foo.sh; printf -- '+# why')"
merge_pr_test_receipt_ok 5 true $sha 2>"$test_env_root/light.err" || fail "comment-only PR was refused: $(cat "$test_env_root/light.err")"
grep -q 'non-runtime PR, 2 light checks green' "$test_env_root/light.err" || fail 'light receipt not logged'
pr_diff_text="$(hdr engine/foo.sh; printf -- '+echo b')"
merge_pr_test_receipt_ok 5 true $sha 2>/dev/null && fail 'runtime PR skipped the suites receipt'
pr_diff_text="$(hdr tools/merge-pr.sh; printf -- '+# why')"; pr_paths='["tools/merge-pr.sh"]'
merge_pr_test_receipt_ok 5 true $sha 2>/dev/null && fail 'gate file skipped the suites receipt'
echo 'pr-runtime-class.test.sh: ok'
