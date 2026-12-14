#!/usr/bin/env bash
# A touched package's registered escape test runs in the pre-review self-check,
# and its result is included in the review report.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
trap 'rm -rf "$test_env_root"' EXIT

repo_root="$MAC_AUTOPILOT_ENV_ROOT"
HERE="$repo_root/engine/mac-autopilot"
ROOT="$test_env_root/product"
SUP="$test_env_root/sup"
export PNPM_LOG="$test_env_root/pnpm.log"
mkdir -p "$ROOT/scripts/ci" "$ROOT/scripts/checks" "$ROOT/engine" "$ROOT/packages/fruit/tests" "$ROOT/packages/fruit/src" "$ROOT/.zenoforge/state" "$SUP"
source "$HERE/scheduler.d/self-check.sh"
source "$HERE/scheduler.d/review-rules.sh"
source "$HERE/scheduler.d/reports.sh"
jqf() { command jq "$@"; }
unit_field() { printf '%s' "$SUP/self-check.log"; }
test_evidence_has_pass() { return 1; }
test_evidence_record_pass() { :; }

judge_parsing_task=$'## Acceptance criteria\n- [ ] The whole inline-code span is parsed as a command.\n  Judge: `test -f "report file.txt"`\n- [ ] A plain Judge command is preserved.\n  Judge: test -s report.txt\n- [ ] A Judge command with embedded backticks is preserved.\n  Judge: printf `literal`\n- [ ] Two inline-code spans with a fullwidth semicolon are parsed as separate commands.\n  Judge: `printf first`；`printf second`\n- [ ] Two inline-code spans with an ASCII semicolon are parsed as separate commands.\n  Judge: `printf third`; `printf fourth`'
parsed_judge_commands="$(python3 "$HERE/scheduler.d/acceptance-criteria-coverage.py" --judge-commands <<<"$judge_parsing_task")"
jqf -e '.[0] == "test -f \"report file.txt\""' <<<"$parsed_judge_commands" >/dev/null \
  || { printf '%s\n' "$parsed_judge_commands" >&2; echo 'escape-suite-self-check.test.sh: whole_inline_code_judge_span retained its markup' >&2; exit 1; }
jqf -e '.[1] == "test -s report.txt"' <<<"$parsed_judge_commands" >/dev/null \
  || { printf '%s\n' "$parsed_judge_commands" >&2; echo 'escape-suite-self-check.test.sh: plain_judge_value changed during parsing' >&2; exit 1; }
jqf -e '.[2] == "printf `literal`"' <<<"$parsed_judge_commands" >/dev/null \
  || { printf '%s\n' "$parsed_judge_commands" >&2; echo 'escape-suite-self-check.test.sh: embedded_backtick_judge_value changed during parsing' >&2; exit 1; }
jqf -e '.[3] == "printf first" and .[4] == "printf second"' <<<"$parsed_judge_commands" >/dev/null \
  || { printf '%s\n' "$parsed_judge_commands" >&2; echo 'escape-suite-self-check.test.sh: two_inline_code_spans_fullwidth_semicolon were not parsed separately' >&2; exit 1; }
jqf -e '.[5] == "printf third" and .[6] == "printf fourth"' <<<"$parsed_judge_commands" >/dev/null \
  || { printf '%s\n' "$parsed_judge_commands" >&2; echo 'escape-suite-self-check.test.sh: two_inline_code_spans_ascii_semicolon were not parsed separately' >&2; exit 1; }

malformed_judge_task=$'## Acceptance criteria\n- [ ] An unpaired leading backtick Judge is rejected.\n  Judge: `printf unpaired'
malformed_judge_output=''
malformed_judge_rc=0
if malformed_judge_output="$(python3 "$HERE/scheduler.d/acceptance-criteria-coverage.py" --judge-commands <<<"$malformed_judge_task" 2>&1)"; then :; else malformed_judge_rc=$?; fi
[[ "$malformed_judge_rc" != 0 && "$malformed_judge_output" == *'acceptance-criteria coverage check failed'* && "$malformed_judge_output" == *'line 3:   Judge: `printf unpaired'* ]] \
  || { printf '%s\n' "$malformed_judge_output" >&2; echo 'escape-suite-self-check.test.sh: malformed_leading_backtick_judge was not refused with its source line' >&2; exit 1; }

cat > "$test_env_bin/pnpm" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PNPM_LOG"
exit 0
EOF
chmod +x "$test_env_bin/pnpm"
cat > "$test_env_root/cihost-exec" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
repo="$1"
shift
[[ "$1" == -- ]]
shift
cd "$repo"
exec "$@"
EOF
chmod +x "$test_env_root/cihost-exec"
export ZF_CIHOST_EXEC="$test_env_root/cihost-exec"

cat > "$ROOT/scripts/ci/touched-package-selection.mjs" <<'EOF'
console.log(JSON.stringify({rootNames:["fruit"],affectedNames:["fruit"],affectedPaths:["packages/fruit"]}));
EOF
cat > "$ROOT/scripts/checks/authenticated-origin-contract-packages.mjs" <<'EOF'
export {};
EOF
cat > "$ROOT/engine/lesson-lints.mjs" <<'EOF'
console.log('lesson lint fixture');
EOF
cat > "$ROOT/packages/fruit/package.json" <<'EOF'
{"name":"fruit","scripts":{"test":"true"}}
EOF
cat > "$ROOT/packages/fruit/schema.json" <<'EOF'
{"properties":{"tenantTimezone":{"type":"string"}}}
EOF
cat > "$ROOT/packages/fruit/tests/tenant-timezone.test.sh" <<'EOF'
#!/usr/bin/env bash
grep -q '"tenantTimezone"' packages/fruit/schema.json
EOF
cat > "$ROOT/.zenoforge/state/escape-suites.json" <<'EOF'
{"version":1,"packages":{"packages/fruit":[{"test":"packages/fruit/tests/tenant-timezone.test.sh","command":["bash","packages/fruit/tests/tenant-timezone.test.sh"]}]}}
EOF

git init -q "$ROOT"
git -C "$ROOT" config user.name fixture
git -C "$ROOT" config user.email fixture@example.invalid
git -C "$ROOT" add .
git -C "$ROOT" commit -qm base
git -C "$ROOT" update-ref refs/remotes/origin/main HEAD

printf 'export const changed = true;\n' > "$ROOT/packages/fruit/src/config.js"
git -C "$ROOT" add packages/fruit/src/config.js
git -C "$ROOT" commit -qm 'touch fruit package'
green_head="$(git -C "$ROOT" rev-parse HEAD)"
green_output=''
green_rc=0
if green_output="$(self_check_run "$ROOT" "$green_head" pr main 2>&1)"; then :; else green_rc=$?; fi
[[ "$green_rc" == 0 ]] || { printf '%s\n' "$green_output" >&2; echo 'escape-suite-self-check.test.sh: green escape test made pre-review self-check red' >&2; exit 1; }
grep -q '^self-check: test fruit delegated to Touched packages PR gate ' <<<"$green_output" \
  || { printf '%s\n' "$green_output" >&2; echo 'escape-suite-self-check.test.sh: default PR self-check did not delegate package tests' >&2; exit 1; }
if grep -Fxq -- '--filter fruit --if-present run test' "$PNPM_LOG"; then
  echo 'escape-suite-self-check.test.sh: default PR self-check ran a delegated package test' >&2; exit 1
fi
grep -q '^escape-suite: package=packages/fruit test=packages/fruit/tests/tenant-timezone.test.sh rc=0 ' <<<"$green_output" \
  || { printf '%s\n' "$green_output" >&2; echo 'escape-suite-self-check.test.sh: pre-review self-check did not report the registered test and rc=0' >&2; exit 1; }
grep -q '^risk-review-check: lesson-lints rc=0$' <<<"$green_output" \
  || { printf '%s\n' "$green_output" >&2; echo 'escape-suite-self-check.test.sh: pre-review self-check omitted the deterministic lint result' >&2; exit 1; }

judge_body=$'## Acceptance criteria\n- [ ] The first Judge failure is reported.\n  Judge: printf \'judge fixture output first\'; exit 7\n- [ ] The second Judge still runs.\n  Judge: printf \'judge fixture output second\\n\'; exit 8'
judge_unit="$(jq -cn --arg task "$judge_body" '{id:"issue-2098",issue:2098,task:$task}')"
judge_output=''
judge_rc=0
if judge_output="$(self_check_run "$ROOT" "$green_head" pr main issue-2098 "" "" "$judge_unit" 2>&1)"; then :; else judge_rc=$?; fi
[[ "$judge_rc" != 0 ]] || { printf '%s\n' "$judge_output" >&2; echo 'escape-suite-self-check.test.sh: failing Judge command passed pre-review self-check' >&2; exit 1; }
[[ "$(grep -Fc 'self-check: Judge red ticket=#2098 command=printf' <<<"$judge_output")" == 2 ]] \
  || { printf '%s\n' "$judge_output" >&2; echo 'escape-suite-self-check.test.sh: Judge failures omitted a ticket or command' >&2; exit 1; }
grep -Fq 'judge fixture output first' <<<"$judge_output" && grep -Fq 'judge fixture output second' <<<"$judge_output" \
  || { printf '%s\n' "$judge_output" >&2; echo 'escape-suite-self-check.test.sh: a Judge failure omitted command output or stopped later commands' >&2; exit 1; }

js() { jq -Rn --arg value "$1" '$value'; }
set_unit() { REPAIR_ID="$1"; REPAIR_PATCH="$2"; }
JUDGE_SCHEDULER_LOG="$SUP/judge-scheduler.log"
say() { printf '%s\n' "$*" >> "$JUDGE_SCHEDULER_LOG"; }
printf '%s\n' "$judge_output" > "$SUP/judge-red.log"
> "$JUDGE_SCHEDULER_LOG"
self_check_log_judge_failures "$SUP/judge-red.log"
[[ "$(wc -l < "$JUDGE_SCHEDULER_LOG" | tr -d ' ')" == 2 ]] \
  || { cat "$JUDGE_SCHEDULER_LOG" >&2; echo 'escape-suite-self-check.test.sh: Judge failures were not logged individually' >&2; exit 1; }
[[ "$(grep -Fc 'self-check: Judge red ticket=#2098 command=printf' "$JUDGE_SCHEDULER_LOG")" == 2 ]] \
  || { cat "$JUDGE_SCHEDULER_LOG" >&2; echo 'escape-suite-self-check.test.sh: scheduler log omitted a Judge ticket or command' >&2; exit 1; }
REPAIR_ID=''; REPAIR_PATCH=''
self_check_red_to_repair issue-2098 "$SUP/judge-red.log"
[[ "$REPAIR_ID" == issue-2098 && "$REPAIR_PATCH" == *'command=printf'* && "$REPAIR_PATCH" == *'judge fixture output first'* && "$REPAIR_PATCH" == *'judge fixture output second'* && "$REPAIR_PATCH" == *'repair-pending'* ]] \
  || { printf '%s\n' "$REPAIR_PATCH" >&2; echo 'escape-suite-self-check.test.sh: Judge command and output did not reach the repair worker' >&2; exit 1; }

passing_task=$'## Acceptance criteria\n- [ ] The Judge passes.\n  Judge: printf \'judge fixture pass output\\n\''
passing_unit="$(jq -cn --arg task "$passing_task" '{id:"issue-2098",issue:2098,task:$task}')"
passing_output=''
passing_rc=0
if passing_output="$(self_check_run "$ROOT" "$green_head" pr main issue-2098 "" "" "$passing_unit" 2>&1)"; then :; else passing_rc=$?; fi
[[ "$passing_rc" == 0 ]] || { printf '%s\n' "$passing_output" >&2; echo 'escape-suite-self-check.test.sh: passing Judge command made pre-review self-check red' >&2; exit 1; }
grep -Fq 'self-check: Judge passed ticket=#2098 command=printf' <<<"$passing_output" \
  || { printf '%s\n' "$passing_output" >&2; echo 'escape-suite-self-check.test.sh: passing Judge command was not reported' >&2; exit 1; }

plain_task=$'## Notes\n- [ ] A Judge line outside acceptance criteria is ignored.\n  Judge: printf \'must not run\\n\'; exit 7\n## Acceptance criteria\n- [ ] The criterion has no Judge command.'
plain_unit="$(jq -cn --arg task "$plain_task" '{id:"issue-2098",issue:2098,task:$task}')"
plain_output=''
plain_rc=0
if plain_output="$(self_check_run "$ROOT" "$green_head" pr main issue-2098 "" "" "$plain_unit" 2>&1)"; then :; else plain_rc=$?; fi
[[ "$plain_rc" == 0 && "$plain_output" != *'Judge'* ]] \
  || { printf '%s\n' "$plain_output" >&2; echo 'escape-suite-self-check.test.sh: a criterion without Judge changed self-check behavior' >&2; exit 1; }

# Opting in runs the touched package's normal test target and records the step duration.
: > "$PNPM_LOG"
on_output=''
on_rc=0
if on_output="$(SELF_CHECK_RUN_TESTS_ON_MAIN_PR=1 self_check_run "$ROOT" "$green_head" pr main 2>&1)"; then :; else on_rc=$?; fi
[[ "$on_rc" == 0 ]] || { printf '%s\n' "$on_output" >&2; echo 'escape-suite-self-check.test.sh: opted-in package test made pre-review self-check red' >&2; exit 1; }
grep -Fxq -- '--filter fruit --if-present run test' "$PNPM_LOG" \
  || { printf '%s\n' "$on_output" >&2; echo 'escape-suite-self-check.test.sh: opting in did not run the touched package test target' >&2; exit 1; }
grep -q '^self-check: test duration=[0-9][0-9]*s$' <<<"$on_output" \
  || { printf '%s\n' "$on_output" >&2; echo 'escape-suite-self-check.test.sh: self-check did not log test duration' >&2; exit 1; }

# The review prompt must carry the exact test and rc from the self-check log.
printf '%s\n' "$green_output" > "$SUP/self-check.log"
review_wt="$test_env_root/review"
git init -q "$review_wt"
git -C "$review_wt" config user.name fixture
git -C "$review_wt" config user.email fixture@example.invalid
printf 'fixture\n' > "$review_wt/tracked"
git -C "$review_wt" add tracked
git -C "$review_wt" commit -qm fixture
unit="$(jq -cn --arg log "$SUP/self-check.log" '{self_check_output:$log}')"
review_input="$(review_inputs_rule "$unit" "$review_wt" "$green_head")"
[[ "$review_input" == *'## escape-suite'* && "$review_input" == *'packages/fruit/tests/tenant-timezone.test.sh'* && "$review_input" == *'rc=0'* ]] \
  || { printf '%s\n' "$review_input" >&2; echo 'escape-suite-self-check.test.sh: review prompt omitted the escape test result' >&2; exit 1; }
review_report="$SUP/review-report.md"
printf 'VERDICT: READY\nReview findings: none\n' > "$review_report"
review_report_harvest "$review_report" test-unit
grep -q '^## escape-suite$' "$review_report" \
  && grep -q '^escape-suite: package=packages/fruit test=packages/fruit/tests/tenant-timezone.test.sh rc=0 ' "$review_report" \
  || { cat "$review_report" >&2; echo 'escape-suite-self-check.test.sh: review report omitted the test and its rc' >&2; exit 1; }

# Plant the schema regression: the same package test must make implement's self-check red.
sed -i '/tenantTimezone/d' "$ROOT/packages/fruit/schema.json"
git -C "$ROOT" add packages/fruit/schema.json
git -C "$ROOT" commit -qm 'plant tenant timezone schema regression'
red_head="$(git -C "$ROOT" rev-parse HEAD)"
red_output=''
red_rc=0
if red_output="$(self_check_run "$ROOT" "$red_head" pr main 2>&1)"; then :; else red_rc=$?; fi
[[ "$red_rc" != 0 ]] || { printf '%s\n' "$red_output" >&2; echo 'escape-suite-self-check.test.sh: planted tenantTimezone regression passed pre-review self-check' >&2; exit 1; }
grep -q '^escape-suite: package=packages/fruit test=packages/fruit/tests/tenant-timezone.test.sh rc=1 ' <<<"$red_output" \
  || { printf '%s\n' "$red_output" >&2; echo 'escape-suite-self-check.test.sh: planted regression did not report the escape test rc=1' >&2; exit 1; }

echo 'ok - touched-package escape test runs before review, reports its rc, and catches the planted schema regression'
