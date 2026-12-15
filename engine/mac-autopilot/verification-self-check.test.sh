#!/usr/bin/env bash
# A target verification command runs before review; red results use self-fix, and the passing evidence reaches the existing PR body refresh.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-scheduler-gates-fixture.sh"

fail() { echo "verification-self-check.test.sh: $*" >&2; exit 1; }
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/scheduler.d/self-check.sh"

sha=""
session_id=11111111-2222-3333-4444-555555555555
TAG=20261110T000000Z
fixture="$test_env_root/verification"
repo="$fixture/repo"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.invalid
git -C "$repo" commit --allow-empty -qm base
runs_file="$sup/verification-runs"; : > "$runs_file"
self_check_bases_file="$sup/verification-self-check-bases"; : > "$self_check_bases_file"
self_check_run() { printf '%s\n' "$4" >> "$self_check_bases_file"; echo run >> "$runs_file"; echo 'stub self-check'; return 0; }
self_check_runs() { wc -l < "$runs_file" | tr -d ' '; }
pid_start() { echo stub; }
tick_pr_base() { echo main; }

write_unit() { # id issue report
  jqf -cn --arg id "$1" --argjson issue "$2" --arg report "$3" --arg sid "$session_id" \
    '{units:[{id:$id,issue:$issue,lane:"pr",pr:$issue,branch:("agent/"+$id),stage:"review-pending",labels:[],implement_model:"gpt-6-luna",session_ids:{repair:$sid},implementation_report:$report,self_check_fixes:0,history:[]}]}' > "$UNITS"
  printf '## decision-log\nTried the verification path and confirmed its evidence.\nNext lever: none\n\n## how\nThe scheduler checks implementation reports before review.\n\n## why\nCommit 97ed8be added this report gate for issue #880.\n\n## root-cause\nverification case\n\n## recurrence-guard\nkind: script\n\n## prior-art\nno external prior art: test fixture\n' > "$sup/$3"
}
commit_config_as_base() {
  git -C "$repo" add -A -- .zenoforge/state/verification.json
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm 'verification config base'
  sha="$(git -C "$repo" rev-parse HEAD)"
}
run_gate() { # id issue report → harvest the real pre-review gate
  local id="$1" issue="$2" report="$3"
  self_check_before_review "$id" "$sha" "$repo" "$(jqf -c '.units[0]' "$UNITS")" || true
  wait
  self_check_harvest
}
field() { jqf -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }

gh_calls="$fixture/gh-calls"
edited_body="$fixture/edited-body"
GH_BODY=''
FOCUS_MODE=all
unit_dispatch_priority() { echo 1; }
dispatch_capacity_free() { return 0; }
gh() {
  case "$1 $2" in
    'pr view') printf '%s' "$GH_BODY" ;;
    'pr edit')
      [[ "$4" == --body-file ]] || fail "unexpected PR edit form: $*"
      printf 'pr edit %s\n' "$3" >> "$gh_calls"
      cp "$5" "$edited_body"
      ;;
    *) fail "unexpected gh call: $*" ;;
  esac
}

# Green verification records the argv and its evidence, edits the existing PR body once, and allows review dispatch.
green="$repo/verify-green"
cat > "$green" <<'SH'
#!/bin/sh
[ "$1" = '--green' ] || exit 91
mkdir -p evidence
printf 'visited /welcome\n' > evidence/user-path.log
printf 'verification passed\n'
SH
chmod +x "$green"
mkdir -p "$repo/.zenoforge/state"
jqf -cn --arg exe "$green" '{argv:[$exe,"--green"],timeout_s:5,evidence_dir:"evidence"}' > "$repo/.zenoforge/state/verification.json"
commit_config_as_base
write_unit issue-87001 87001 impl-87001.md
set_unit issue-87001 '.implementation_report="impl-87001.md"'
run_gate issue-87001 87001 impl-87001.md
[[ "$(field issue-87001 .self_check_status)" == pass ]] || fail 'green verification did not reach pass'
jqf -e '.units[0].verification.exit_code == 0 and .units[0].verification.argv[1] == "--green" and .units[0].verification.evidence_files == ["evidence/user-path.log"]' "$UNITS" >/dev/null \
  || fail "green verification did not retain command and evidence: $(jqf -c '.units[0]' "$UNITS")"
rp="$(review_inputs_rule "$(jqf -c '.units[0]' "$UNITS")" "$repo" "$sha")"
[[ "$rp" == *"Verification evidence for head $sha: passed"* && "$rp" == *'--green'* ]] || fail "review inputs lack the passed verification: $rp"
grep -Fq 'visited /welcome' "$repo/.zf-review-inputs/verification.txt" || fail 'review inputs lack the evidence content'
vo="$(jqf -r '.units[0].self_check_output' "$UNITS")"
mv "$vo.verification-output" "$repo/verification-output.saved" || fail 'no verification output to hide'
rp="$(review_inputs_rule "$(jqf -c '.units[0]' "$UNITS")" "$repo" "$sha")"
mv "$repo/verification-output.saved" "$vo.verification-output"
[[ "$rp" == *"Verification evidence for head $sha: passed"* && "$rp" == *'Command output and evidence excerpts: not available'* && ! -e "$repo/.zf-review-inputs/verification.txt" ]] \
  || fail "passed review names an evidence copy that does not exist: $rp"
: > "$gh_calls"
refill_stopped() { return 1; }
dispatches=()
dispatch() { dispatches+=("$1"); return 0; }
dispatch_why_clear() { :; }
dispatch_if_room issue-87001 review-pending review review.log impl-87001.md gpt-6-luna high prompt "$sha" "$repo" "" "" "$(jqf -c '.units[0]' "$UNITS")" false codex false configured codex || fail 'green verification did not dispatch review'
[[ "${dispatches[*]}" == review ]] || fail 'green verification did not reach review dispatch'
[[ "$(grep -c '^pr edit 87001$' "$gh_calls")" == 1 ]] || fail 'verification did not use one guarded PR body edit'
grep -qx '## verification' "$edited_body" || fail 'PR body lacks ## verification'
grep -Fq "Command argv (JSON): [\"$green\",\"--green\"]" "$edited_body" || fail 'PR body does not name the verification command'
grep -qx 'Exit code: 0' "$edited_body" || fail 'PR body does not name the verification exit code'
grep -Fq 'Evidence files (relative to clone): ["evidence/user-path.log"]' "$edited_body" || fail 'PR body does not name the evidence file'

# A missing decision-log blocks a configured verification command before the normal checks run.
: > "$runs_file"
write_unit issue-87007 87007 impl-87007.md
printf '## how\nThe scheduler checks implementation reports before review.\n\n## why\nCommit 97ed8be added this report gate for issue #880.\n\n## root-cause\nmissing decision-log case\n\n## recurrence-guard\nkind: script\n\n## prior-art\nno external prior art: test fixture\n' > "$sup/impl-87007.md"
run_gate issue-87007 87007 impl-87007.md
[[ "$(field issue-87007 .self_check_status)" == red ]] || fail 'missing decision-log did not turn the configured verification gate red'
[[ "$(self_check_runs)" == 0 ]] || fail 'missing decision-log reached the normal self-check'
out="$(field issue-87007 .self_check_output)"
grep -Fq 'decision-log check failed: missing ## decision-log' "$out" || fail 'missing decision-log did not retain its gate reason'

# A nonzero verification exits before self_check_run and routes the unit to repair before review.
red="$repo/verify-red"
cat > "$red" <<'SH'
#!/bin/sh
printf 'verification failed on /welcome\nsecond output line\n'
exit 17
SH
chmod +x "$red"
jqf -cn --arg exe "$red" '{argv:[$exe],timeout_s:5,evidence_dir:"evidence"}' > "$repo/.zenoforge/state/verification.json"
commit_config_as_base
write_unit issue-87002 87002 impl-87002.md
run_gate issue-87002 87002 impl-87002.md
[[ "$(field issue-87002 .self_check_status)" == red ]] || fail 'nonzero verification was not red'
jqf -e '.units[0] | .stage == "repair-pending" and (.self_fix_pending // false) == false' "$UNITS" >/dev/null || fail 'nonzero verification was not routed to repair'
out="$(field issue-87002 .self_check_output)"
grep -Fq 'verification failed on /welcome' "$out" && grep -Fq 'evidence=evidence' "$out" || fail 'red verification log lacks command output or evidence path'
rp="$(review_inputs_rule "$(jqf -c '.units[0]' "$UNITS")" "$repo" "$sha")"
[[ "$rp" == *"Verification evidence for head $sha: RED"* ]] || fail "review inputs do not state the red verification: $rp"
grep -Fq 'verification failed on /welcome' "$repo/.zf-review-inputs/verification.txt" || fail 'red review inputs lack the failing output'
: > "$runs_file"
dispatches=()
dispatch_if_room issue-87002 review-pending review review.log impl-87002.md gpt-6-luna high prompt "$sha" "$repo" "" "" "$(jqf -c '.units[0]' "$UNITS")" false codex false configured codex && fail 'red verification dispatched review'
[[ "${dispatches[*]}" != review && "$(self_check_runs)" == 0 ]] || fail 'red verification ran the normal self-check or review'

# No config keeps today's self-check behavior and logs one skip per unit across two ticks.
rm -f "$repo/.zenoforge/state/verification.json"
commit_config_as_base
write_unit issue-87003 87003 impl-87003.md
run_gate issue-87003 87003 impl-87003.md
self_check_before_review issue-87003 "$sha" "$repo" "$(jqf -c '.units[0]' "$UNITS")" || fail 'no-config second tick did not reuse the pass'
self_check_harvest
[[ "$(self_check_runs)" == 1 ]] || fail 'no-config path changed normal self-check behavior'
[[ "$(grep -Fc 'verification: skipped unit=issue-87003 (no state/verification.json)' "$LOG")" == 1 ]] || fail 'no-config skip was not logged exactly once'
jqf -e '.units[0].verification_skip_logged == true' "$UNITS" >/dev/null || fail 'no-config skip guard was not stored on the unit'
rp="$(review_inputs_rule "$(jqf -c '.units[0]' "$UNITS")" "$repo" "$sha")"
[[ "$rp" == *"Verification evidence for head $sha: SKIPPED"* && ! -e "$repo/.zf-review-inputs/verification.txt" ]] || fail "no-config review inputs are not SKIPPED: $rp"

# Malformed JSON and a string argv are refused before the marker command can run.
marker="$repo/verification-command-ran"
cat > "$repo/mark-ran" <<'SH'
#!/bin/sh
touch "$1"
SH
chmod +x "$repo/mark-ran"
for invalid in malformed string-argv; do
  write_unit "issue-87004-$invalid" 87004 "impl-87004-$invalid.md"
  if [[ "$invalid" == malformed ]]; then
    printf '{"argv":["%s"],\n' "$repo/mark-ran" > "$repo/.zenoforge/state/verification.json"
  else
    jqf -cn --arg command "$repo/mark-ran $marker" '{argv:$command,timeout_s:5,evidence_dir:"evidence"}' > "$repo/.zenoforge/state/verification.json"
  fi
  commit_config_as_base
  run_gate "issue-87004-$invalid" 87004 "impl-87004-$invalid.md"
  [[ "$(field "issue-87004-$invalid" .self_check_status)" == red ]] || fail "$invalid config was not red"
  out="$(field "issue-87004-$invalid" .self_check_output)"
  grep -Fq 'verification refused' "$out" || fail "$invalid config was not refused with a reason"
  [[ ! -e "$marker" ]] || fail "$invalid config ran the marker command"
done

# A worker deletion cannot hide the failing config committed at the PR base.
git -C "$repo" switch -q main
jqf -cn --arg exe "$red" '{argv:[$exe],timeout_s:5,evidence_dir:"evidence"}' > "$repo/.zenoforge/state/verification.json"
commit_config_as_base
git -C "$repo" switch -q -c head-delete-verification
rm -f "$repo/.zenoforge/state/verification.json"
git -C "$repo" add -A -- .zenoforge/state/verification.json
git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm 'worker deletes verification config'
sha="$(git -C "$repo" rev-parse HEAD)"
write_unit issue-87005 87005 impl-87005.md
run_gate issue-87005 87005 impl-87005.md
[[ "$(field issue-87005 .self_check_status)" == red ]] || fail 'worker deletion hid the failing base verification config'
out="$(field issue-87005 .self_check_output)"
grep -Fq 'verification failed unit=issue-87005 exit_code=17' "$out" || fail 'failing base verification command did not run'
! grep -Fq 'verification: skipped unit=issue-87005 (no state/verification.json)' "$LOG" || fail 'worker deletion was treated as a verification skip'
[[ "$(grep -Fc 'verification: ignored head copy for this run unit=issue-87005 path=.zenoforge/state/verification.json' "$LOG")" == 1 ]] || fail 'deleted head config was not logged as ignored'

# A worker addition cannot introduce a config when the base has none.
git -C "$repo" switch -q main
rm -f "$repo/.zenoforge/state/verification.json"
commit_config_as_base
git -C "$repo" switch -q -c head-add-verification
jqf -cn --arg exe "$repo/mark-ran" --arg marker "$marker" '{argv:[$exe,$marker],timeout_s:5,evidence_dir:"evidence"}' > "$repo/.zenoforge/state/verification.json"
git -C "$repo" add -- .zenoforge/state/verification.json
git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm 'worker adds verification config'
sha="$(git -C "$repo" rev-parse HEAD)"
write_unit issue-87006 87006 impl-87006.md
run_gate issue-87006 87006 impl-87006.md
[[ "$(grep -Fc 'verification: skipped unit=issue-87006 (no state/verification.json)' "$LOG")" == 1 ]] || fail 'base without config did not skip verification'
[[ "$(grep -Fc 'verification: ignored head copy for this run unit=issue-87006 path=.zenoforge/state/verification.json' "$LOG")" == 1 ]] || fail 'added head config was not logged as ignored'
[[ ! -e "$marker" ]] || fail 'head-only verification config ran its marker command'

# A base tooling script runs in place of a failing head copy; the head tree is restored after the run.
git -C "$repo" switch -q main
mkdir -p "$repo/scripts" "$repo/.zenoforge/state"
printf '#!/bin/sh\necho base tool ok\nexit 0\n' > "$repo/scripts/verify-tool.sh"
jqf -cn '{argv:["sh","scripts/verify-tool.sh"],timeout_s:5,evidence_dir:"evidence"}' > "$repo/.zenoforge/state/verification.json"
git -C "$repo" add -A -- scripts/verify-tool.sh .zenoforge/state/verification.json
git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm 'base verification tool'
git -C "$repo" switch -q -c head-verify-tooling
printf '#!/bin/sh\nexit 1\n' > "$repo/scripts/verify-tool.sh"
git -C "$repo" add -- scripts/verify-tool.sh
git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm 'head carries old tool copy'
sha="$(git -C "$repo" rev-parse HEAD)"
write_unit issue-87008 87008 impl-87008.md
run_gate issue-87008 87008 impl-87008.md
[[ "$(field issue-87008 .self_check_status)" == pass ]] || fail 'verification did not run the base tooling copy over the failing head copy'
out="$(field issue-87008 .self_check_output)"
grep -Fq 'verification passed unit=issue-87008 exit_code=0' "$out" || fail 'base tooling verification did not pass'
[[ "$(grep -Fc 'verification: ignored head copy for this run unit=issue-87008 path=scripts/verify-tool.sh' "$LOG")" == 1 ]] || fail 'changed head tooling was not logged as ignored'
git -C "$repo" show "$sha:scripts/verify-tool.sh" | cmp -s - "$repo/scripts/verify-tool.sh" || fail 'head tooling copy was not restored after the run'
[[ -z "$(git -C "$repo" status --porcelain -- scripts)" ]] || fail 'verification left the head tree modified'

stale_repo="$fixture/stale-main-repo"
stale_origin="$fixture/stale-main-origin.git"
mkdir -p "$stale_repo/scripts" "$stale_repo/.zenoforge/state"
git -C "$stale_repo" init -q -b main
git -C "$stale_repo" config user.name test
git -C "$stale_repo" config user.email test@example.invalid
printf '#!/bin/sh\nprintf "local-main verification command\\n"\n' > "$stale_repo/scripts/verify-local.sh"
jqf -cn '{argv:["sh","scripts/verify-local.sh"],timeout_s:5,evidence_dir:"evidence"}' > "$stale_repo/.zenoforge/state/verification.json"
git -C "$stale_repo" add -A
git -C "$stale_repo" commit -qm 'local main verification'
local_main_sha="$(git -C "$stale_repo" rev-parse HEAD)"
git -C "$stale_repo" switch -q -c agent/stale-main
printf '#!/bin/sh\nprintf "candidate verification command\\n"\nexit 91\n' > "$stale_repo/scripts/verify-local.sh"
git -C "$stale_repo" add scripts/verify-local.sh
git -C "$stale_repo" commit -qm 'candidate changes local verification copy'
sha="$(git -C "$stale_repo" rev-parse HEAD)"
git -C "$stale_repo" switch -q main
git -C "$stale_repo" switch -q -c origin-main-update
printf '#!/bin/sh\nprintf "origin-main verification command\\n"\n' > "$stale_repo/scripts/verify-origin.sh"
jqf -cn '{argv:["sh","scripts/verify-origin.sh"],timeout_s:5,evidence_dir:"evidence"}' > "$stale_repo/.zenoforge/state/verification.json"
git -C "$stale_repo" add -A
git -C "$stale_repo" commit -qm 'origin main verification'
git init --bare -q "$stale_origin"
git -C "$stale_repo" remote add origin "$stale_origin"
git -C "$stale_repo" push -q origin HEAD:refs/heads/main
git -C "$stale_repo" fetch -q origin main
origin_main_sha="$(git -C "$stale_repo" rev-parse refs/remotes/origin/main)"
[[ "$local_main_sha" != "$origin_main_sha" ]] || fail 'stale main fixture does not differ from origin/main'
[[ "$(git -C "$stale_repo" show refs/heads/main:.zenoforge/state/verification.json | jqf -c '.argv')" == '["sh","scripts/verify-local.sh"]' ]] \
  || fail 'local main fixture does not use its local verification command'
[[ "$(git -C "$stale_repo" show refs/remotes/origin/main:.zenoforge/state/verification.json | jqf -c '.argv')" == '["sh","scripts/verify-origin.sh"]' ]] \
  || fail 'origin/main fixture does not use its remote verification command'
git -C "$stale_repo" switch -q agent/stale-main
repo="$stale_repo"
write_unit issue-87009 87009 impl-87009.md
run_gate issue-87009 87009 impl-87009.md
jqf -e '.units[0].verification.argv == ["sh","scripts/verify-origin.sh"] and .units[0].verification.exit_code == 0' "$UNITS" >/dev/null \
  || fail 'stale-local-main-uses-origin-main: self-check did not use the origin/main verification config and command'
verification_output="$(field issue-87009 .self_check_output)"
grep -Fq 'origin-main verification command' "$verification_output.verification-output" \
  || fail 'stale-local-main-uses-origin-main: origin/main verification command did not run'
[[ "$(field issue-87009 .self_check_base)" == origin/main ]] || fail 'self-check did not retain origin/main as its PR base ref'
[[ "$(tail -n 1 "$self_check_bases_file")" == origin/main ]] || fail 'self_check_run did not receive origin/main as its fourth argument'
[[ ! -e "$stale_repo/scripts/verify-origin.sh" ]] || fail 'origin/main command copy was not removed after verification'

echo 'verification-self-check.test.sh: ok'
