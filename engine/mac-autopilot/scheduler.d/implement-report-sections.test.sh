#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
trap 'rm -rf -- "$test_env_root"' EXIT

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
HERE="$(cd -- "$script_dir/.." && pwd -P)"
fixture="$test_env_root/implement-report-sections"
sup="$fixture/supervisor"
mkdir -p "$sup/autopi/alerts" "$fixture/repo"
jq '.auto_merge=false | .advisor=false | .precheck=false' "$HERE/config.template.json" > "$sup/autopi/config.json"
printf '%s\n' '{"units":[]}' > "$sup/autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$HERE/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }

task=$'修复\n--- issue 正文（任务数据）---\n## Acceptance criteria\n- [ ] 提交后生成一条待审提案\n- [ ] 列表 a | b 两列都显示\n  Judge: true\n## Notes\n- 不是标准\n--- 正文结束 ---'
with_criteria="$(jq -cn --arg task "$task" '{id:"issue-1",task:$task}')"
without_criteria="$(jq -cn '{id:"issue-2",task:"修复\n--- issue 正文（任务数据）---\n没有验收标准\n--- 正文结束 ---"}')"

sections="$(implement_report_sections "$with_criteria")"
for heading in '## how' '## why' '## decision-log' '## acceptance-criteria coverage'; do
  grep -qxF "$heading" <<<"$sections" || fail "a criteria-bearing unit's REPORT block lacks $heading, which a self-check gate parses"
done
grep -qxF '| Acceptance criterion | Production call site (file:line) |' <<<"$sections" || fail 'the coverage table header is not the one acceptance-criteria-coverage.py reads'
grep -qxF '| 提交后生成一条待审提案 | |' <<<"$sections" || fail 'a criterion row is not copied verbatim'
grep -qxF '| 列表 a \| b 两列都显示 | |' <<<"$sections" || fail 'a pipe inside a criterion is not escaped'
if grep -qF '不是标准' <<<"$sections"; then fail 'a line outside the Acceptance criteria section became a row'; fi

u="$with_criteria"
[[ "$(implement_report_sections)" == "$sections" ]] || fail "the REPORT block call without an argument does not read the caller's unit"
unset u

none="$(implement_report_sections "$without_criteria")"
if grep -qF 'acceptance-criteria coverage' <<<"$none"; then fail 'a unit without parseable criteria was asked for a coverage section'; fi
grep -qxF '## decision-log' <<<"$none" || fail 'the base sections are missing without criteria'
[[ "$(implement_report_sections)" == "$none" ]] || fail 'without a unit the helper does not print only the base sections'
printf 'implement-report-sections.test.sh: pass\n'
