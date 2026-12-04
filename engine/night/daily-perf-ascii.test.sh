#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$SCRIPT_DIR/daily-perf-report.sh"

ZF_COMMS_PROFILE="$TMPDIR/comms-profile.json"
printf '%s\n' '{"maintainer":{"language":"zh-CN","timezone":"Asia/Shanghai","timezone_label":"北京时间"}}' > "$ZF_COMMS_PROFILE"
export ZF_COMMS_PROFILE
export MAC_AUTOPILOT_RUNTIME_DIR="$TMPDIR/runtime"
export ZF_FACTORY_HOME="$AGENT_HOME"
mkdir -p "$MAC_AUTOPILOT_RUNTIME_DIR" "$AGENT_HOME" "$TMPDIR/repo"
: > "$AGENT_HOME/PAUSE"
printf '%s\n' '{"generated":"2026-11-24T17:16:22Z","metrics":[{"id":"ci.red_after_approve_pct","status":"UNHEALTHY","desc":"CI red after approve"}]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/node-health.json"

node --input-type=module - "$SCRIPT_DIR" "$AGENT_HOME" <<'JS'
const { appendMetricRecord, compareDailyMetrics } = await import(`${process.argv[2]}/efficiency-regression.mjs`);
const names = [
  ['Never Seen release gate', 'main', 1000],
  ['Pinned engine pack PR gate', 'pr', 900],
  ['Pipeline suites focused (post-land)', 'main', 800],
];
const check = (name, cohort, seconds) => ({
  key: `ci:${cohort}:${name}`, name, cohort, category: 'ci', label: name,
  run: { samples: 5, mean_seconds: seconds }, queue: { samples: 5, mean_seconds: 1 },
  status_samples: 5, fail_cancel_rate: 0,
});
const row = (day, baseline) => ({
  record_type: 'daily', event_id: `daily:${day}`, day, ts: `${day}T00:00:00Z`, nodes: { status: 'available', stages: [] },
  checks: { ci: names.map(([name, cohort, seconds]) => check(name, cohort, baseline ? 10 : seconds)), local: [] },
});
appendMetricRecord(process.argv[3], compareDailyMetrics(row('2026-11-28', false), [row('2026-11-27', true)]));
JS

maintainer_health_mail_release_lines() { :; }
maintainer_health_mail_work_counts() { printf '%s\n' '{"active":0,"queued":0}'; }
maintainer_health_mail_efficiency_block() { printf '效率数据已统计。\n'; }
maintainer_health_mail_no_launch_reason() { printf '本期没有上线'; }
maintainer_health_mail_no_work_reason() { :; }
daily_perf_report_guard_section() { printf '守护项已统计。\n'; }

if ! report="$(daily_perf_report_build "$AGENT_HOME" "$TMPDIR/repo" 2026-11-28 '{}' 1 2>"$TMPDIR/report-error")"; then
  cat "$TMPDIR/report-error" >&2
  cat "$AGENT_HOME/logs/daily-perf-2026-11-28.rejected.md" >&2
  exit 1
fi
now="$(date +%s)"
maintainer_health_mail_report_contract "$report" "$now"
[[ "$report" == *'主线其他检查（新检查）'* && "$report" == *'明显变慢：主线其他检查（新检查）'* ]] \
  || { printf 'not ok - unknown check label in report:\n%s\n' "$report" >&2; exit 1; }
[[ "$report" == *'最慢检查：其他检查（新检查）运行'* ]] \
  || { printf 'not ok - unknown slowest check in report:\n%s\n' "$report" >&2; exit 1; }
[[ "$report" == *'合并请求固定引擎包检查'* && "$report" == *'主线合并后重点自动化测试'* ]] \
  || { printf 'not ok - known check labels in report:\n%s\n' "$report" >&2; exit 1; }
[[ "$report" == *'已暂停样本，采样于 2026年11月25日 01:16'* && "$report" != *'Never Seen release gate'* ]] \
  || { printf 'not ok - localized sample time in report:\n%s\n' "$report" >&2; exit 1; }

printf '%s\n' '{"maintainer":{"language":"zh-CN","timezone":"America/Los_Angeles","timezone_label":"洛杉矶时间"}}' > "$ZF_COMMS_PROFILE"
anomalies="$(maintainer_health_mail_current_anomalies "$AGENT_HOME" "$now")"
[[ "$anomalies" == *'采样于 2026年11月24日 09:16'* ]] \
  || { printf 'not ok - sample time in maintainer timezone: %s\n' "$anomalies" >&2; exit 1; }
printf '%s\n' '{"maintainer":{"language":"zh-CN","timezone":"Asia/Shanghai","timezone_label":"北京时间"}}' > "$ZF_COMMS_PROFILE"
printf '%s\n' '{"generated":"2026-01-01T00:00:00Z","metrics":[{"id":"ci.red_after_approve_pct","status":"UNHEALTHY"}]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/node-health.json"
if ! new_year_report="$(daily_perf_report_build "$AGENT_HOME" "$TMPDIR/repo" 2026-11-28 '{}' 1 2>"$TMPDIR/new-year-error")"; then
  cat "$TMPDIR/new-year-error" >&2
  exit 1
fi
[[ "$new_year_report" == *'采样于 2026年01月01日 08:00'* ]] \
  || { printf 'not ok - January 1 sample in report:\n%s\n' "$new_year_report" >&2; exit 1; }
if epoch_errors="$(maintainer_health_mail_report_contract '1970年01月01日 08:00' "$now")"; then
  printf 'not ok - epoch placeholder passed the report contract\n' >&2
  exit 1
fi
[[ "$epoch_errors" == *'epoch-date'* ]] || { printf 'not ok - epoch guard: %s\n' "$epoch_errors" >&2; exit 1; }
if ! new_year_day_report="$(daily_perf_report_build "$AGENT_HOME" "$TMPDIR/repo" 2027-01-01 '{}' 1 2>"$TMPDIR/new-year-day-error")"; then
  cat "$TMPDIR/new-year-day-error" >&2
  exit 1
fi
[[ "$new_year_day_report" == *'今日汇总（2027年01月01日）'* ]] \
  || { printf 'not ok - January 1 reporting day:\n%s\n' "$new_year_day_report" >&2; exit 1; }
printf 'ok - daily perf mail localizes unknown checks and sample times and passes the output contract\n'
