#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/test-scheduler-gates-fixture.sh"

fail() { echo "review-verdict.test.sh: $*" >&2; exit 1; }
units() { printf '%s\n' "$1" > "$UNITS"; echo '{"workers":[]}' > "$WORKERS"; }
field() { jq -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }
r="$fixture/review-verdict.md"

# Redacted from the 2026-11-03/04 reports: bold verdicts with same-line explanations.
printf '# Review report\n\n**VERDICT: READY** (no candidate P0/P1 blockers)\n' > "$r"
[[ "$(verdict_of "$r")" == READY ]] || fail 'bold verdict with a trailing remark was not parsed'
printf '**VERDICT: NOT_READY** — 3 candidate P1 blockers\n' > "$r"
[[ "$(verdict_of "$r")" == NOT_READY ]] || fail 'bold not-ready verdict with a trailing remark was not parsed'

# Normalization covers case, punctuation and code fences around an otherwise clear verdict.
printf 'verdict: ready.\n' > "$r"
[[ "$(verdict_of "$r")" == READY ]] || fail 'lowercase verdict with trailing punctuation was not normalized'
printf '```text\nVERDICT: BLOCK.\n```\n' > "$r"
[[ "$(verdict_of "$r")" == INPUT_INCOMPLETE ]] || fail 'fenced verdict with trailing punctuation was not parsed'

# Redacted translated labels and recovered final-message shapes.
printf '## 结论：VERDICT: READY\n' > "$r"
[[ "$(verdict_of "$r")" == READY ]] || fail 'verdict after a translated label heading was not parsed'
printf '**结论：VERDICT: READY** (no candidate blockers)\n' > "$r"
[[ "$(verdict_of "$r")" == READY ]] || fail 'verdict after a translated bold label was not parsed'
printf '# 结论\n\n**结论：`VERDICT: READY`** — note\n' > "$r"
[[ "$(verdict_of "$r")" == READY ]] || fail 'inline-code verdict behind a translated label was not parsed'
printf 'Review complete; report saved, verdict **VERDICT: READY**.\n' > "$r"
[[ "$(verdict_of "$r")" == READY ]] || fail 'mid-line verdict in a recovered final message was not parsed'
printf '增量评审完成，**VERDICT: READY**，报告已写入 `<the same path>`。\n' > "$r"
[[ "$(verdict_of "$r")" == READY ]] || fail 'the exact recovered Zcode final message did not parse as READY'
printf '增量评审完成，**VERDICT: READY**，但若有阻塞则应为 NOT_READY；报告已写入 `<the same path>`。\n' > "$r"
[[ -z "$(verdict_of "$r" || true)" ]] || fail 'a recovered final message with two verdict values was not treated as ambiguous'
printf '## verdict\nnot_ready\n' > "$r"
[[ "$(verdict_of "$r")" == NOT_READY ]] || fail 'lowercase verdict heading and value were not normalized'

# A second distinct value remains ambiguous, even when the findings block would imply NOT_READY.
ambiguity_block='{"findings":[{"id":"F1","severity":"P1","file":"src/a.ts","line":42,"rule":"Defect","status":"open","summary":"x","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"pnpm test","rerun_output":"FAIL"}],"dispositions":[]}'
{ printf '**结论：VERDICT: READY** (if blocked, change to NOT_READY)\n\n```review-findings\n%s\n```\n' "$ambiguity_block"; } > "$r"
[[ -z "$(verdict_of "$r" || true)" ]] || fail 'two different values on the verdict line were not treated as ambiguous'

dedup_block='{"findings":[
{"id":"F-DUP","severity":"P2","file":"src/a.ts","line":42,"rule":"Defect","status":"open","summary":"The write path can lose the update.","introduced_by":"candidate","base_evidence":"The base path does not lose the update.","rerun_command":"git show HEAD:src/a.ts","rerun_output":"The write path is reachable."},
{"id":"F-DUP","severity":"P0","file":"src/a.ts","line":42,"rule":"Defect","status":"resolved","summary":"The write path is now guarded.","introduced_by":"candidate","base_evidence":"The base path does not lose the update.","rerun_command":"git show HEAD:src/a.ts","rerun_output":"The guard is present."},
{"id":"F-DUP","severity":"P1","file":"src/b.ts","line":42,"rule":"Defect","status":"open","summary":"The read path can lose the update.","introduced_by":"candidate","base_evidence":"The base path does not lose the update.","rerun_command":"git show HEAD:src/b.ts","rerun_output":"The read path is reachable."}
],"dispositions":[
{"id":"F-DUP","disposition":"intentional","reason":"The first observation was reviewed."},
{"id":"F-DUP","disposition":"fixed","reason":"The latest observation was fixed."}
]}'
{ printf 'VERDICT: NOT_READY\n\n```review-findings\n%s\n```\n' "$dedup_block"; } > "$r"
dedup_record="$(findings_block_of "$r")" || fail 'duplicate finding observations were rejected'
jq -e '.findings | length == 2' <<<"$dedup_record" >/dev/null || fail 'duplicate call-site observations were not collapsed'
jq -e 'any(.findings[]; .id == "F-DUP" and .file == "src/a.ts" and .line == 42 and .severity == "P0" and .status == "resolved" and .observation_count == 2)' <<<"$dedup_record" >/dev/null \
  || fail 'the merged row did not keep the highest severity, latest status, and count'
jq -e 'any(.findings[]; .id == "F-DUP" and .file == "src/b.ts" and .line == 42 and .observation_count == 1)' <<<"$dedup_record" >/dev/null \
  || fail 'the same finding at a distinct call site was collapsed'
jq -e '.dispositions | length == 1 and .[0].id == "F-DUP" and .[0].disposition == "fixed" and .[0].reason == "The latest observation was fixed."' <<<"$dedup_record" >/dev/null \
  || fail 'the merged row did not keep the latest disposition'

# A missing verdict receives one format-only retry that names the prior report; a repeat escalates.
alive() { [[ " ${ALIVE_PIDS:-} " == *" $1 "* ]]; }
tick_prs_changed() { :; }
tick_prs_prime() { :; }
H1=1111111111111111111111111111111111111111
units '{"units":[{"id":"pr-abstain","pr":7,"stage":"review","history":[]}]}'
cat > "$sup/review-abstain-T1.md" <<'REPORT'
# Incremental review incomplete

No verdict was produced because the required read-only review input was unavailable.
REPORT
jq -n --arg sha "$H1" '{workers:[{pid:4244,unit:"pr-abstain",type:"review",log:"x.log",report:"review-abstain-T1.md",sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-abstain .stage)" == review-pending \
  && "$(field pr-abstain '.history[-1].stage')" == verdict-missing \
  && "$(field pr-abstain .review_report)" == review-abstain-T1.md ]] \
  || fail 'a missing verdict did not receive exactly one retry'
verdict_reask="$(verdict_reask_rule "$(jq -c --arg id pr-abstain '.units[] | select(.id==$id)' "$UNITS")")"
[[ "$verdict_reask" == *review-abstain-T1.md* && "$verdict_reask" == *"$REVIEW_CONTRACT_MD"* \
  && "$verdict_reask" == *'不重新评审'* && "$verdict_reask" == *VERDICT* ]] \
  || fail 'format-only retry omitted the previous report or contract instruction'

units '{"units":[{"id":"pr-abstain","pr":7,"stage":"review","history":[{"stage":"verdict-missing"}]}]}'
jq -n --arg sha "$H1" '{workers:[{pid:4244,unit:"pr-abstain",type:"review",log:"x.log",report:"review-abstain-T1.md",sha:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-abstain .stage)" == supervisor-review ]] || fail 'a second missing verdict did not escalate'

dropped_findings='{"findings":[
{"id":"F-OPEN","severity":"P1","file":"src/a.ts","line":42,"rule":"Defect","status":"open","summary":"x","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"pnpm test","rerun_output":""},
{"id":"F-RESOLVED","severity":"P1","file":"src/b.ts","line":8,"rule":"Defect","status":"resolved","summary":"y","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"","rerun_output":"FAIL"},
{"id":"F-UNVERIFIED-DROPPED","severity":"P1","file":"src/f.ts","line":15,"rule":"Defect","status":"unverified","summary":"z","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"pnpm test","rerun_output":""}
],"dispositions":[]}'
{ printf 'VERDICT: READY\n\n```review-findings\n%s\n```\n' "$dropped_findings"; } > "$sup/review-dropped-ready-T1.md"
units '{"units":[{"id":"pr-dropped-ready","pr":7,"stage":"review","history":[]}]}'
jq -n --arg sha "$H1" '{workers:[{pid:4244,unit:"pr-dropped-ready",type:"review",log:"x.log",report:"review-dropped-ready-T1.md",sha:$sha,pr_head:$sha}]}' > "$WORKERS"
[[ -z "$(verdict_of "$sup/review-dropped-ready-T1.md")" ]] || fail 'READY with a dropped P1 was accepted as a verdict'
harvest_workers || :
[[ "$(field pr-dropped-ready .stage)" == review-pending \
  && "$(field pr-dropped-ready '.history[-1].stage')" == verdict-missing ]] \
  || fail 'READY with dropped P1 findings did not receive a format re-ask'
dropped_reask="$(verdict_reask_rule "$(jq -c --arg id pr-dropped-ready '.units[] | select(.id==$id)' "$UNITS")")"
[[ "$dropped_reask" == *F-OPEN* && "$dropped_reask" == *rerun_output* \
  && "$dropped_reask" == *F-RESOLVED* && "$dropped_reask" == *rerun_command* \
  && "$dropped_reask" == *F-UNVERIFIED-DROPPED* ]] \
  || fail 'format re-ask omitted a dropped finding id or missing rerun field'

{ printf 'VERDICT: READY\n\n```review-findings\n%s\n```\n' "$dropped_findings"; } > "$sup/review-dropped-ready-T2.md"
jq -n --arg sha "$H1" '{workers:[{pid:4244,unit:"pr-dropped-ready",type:"review",log:"x.log",report:"review-dropped-ready-T2.md",sha:$sha,pr_head:$sha}]}' > "$WORKERS"
harvest_workers || :
[[ "$(field pr-dropped-ready .stage)" == supervisor-review ]] || fail 'a second dropped P1 report did not use the existing re-ask bound'

dropped_only='{"findings":[{"id":"F-NO-TARGET","severity":"P1","file":"src/c.ts","line":11,"rule":"Defect","status":"open","summary":"z","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"pnpm test","rerun_output":""}],"dispositions":[]}'
{ printf 'VERDICT: NOT_READY\n\n```review-findings\n%s\n```\n' "$dropped_only"; } > "$sup/review-dropped-not-ready-T1.md"
units '{"units":[{"id":"pr-dropped-not-ready","pr":8,"stage":"review","history":[]}]}'
jq -n --arg sha "$H1" '{workers:[{pid:4244,unit:"pr-dropped-not-ready",type:"review",log:"x.log",report:"review-dropped-not-ready-T1.md",sha:$sha,pr_head:$sha}]}' > "$WORKERS"
[[ -z "$(verdict_of "$sup/review-dropped-not-ready-T1.md")" ]] || fail 'NOT_READY with only a dropped P1 was accepted as a verdict'
harvest_workers || :
[[ "$(field pr-dropped-not-ready .stage)" == review-pending ]] \
  || fail 'NOT_READY with only dropped P1 findings dispatched repair without targets'

p2_drop='{"findings":[
{"id":"F-P2","severity":"P2","file":"src/d.ts","line":5,"rule":"Minor","status":"open","summary":"minor","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"","rerun_output":""},
{"id":"F-P3","severity":"P3","file":"src/g.ts","line":3,"rule":"Minor","status":"open","summary":"minor","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"","rerun_output":""}
],"dispositions":[]}'
{ printf 'VERDICT: READY\n\n```review-findings\n%s\n```\n' "$p2_drop"; } > "$sup/review-dropped-p2-T1.md"
[[ "$(verdict_of "$sup/review-dropped-p2-T1.md")" == READY ]] || fail 'a dropped P2 changed the verdict'
{ printf 'VERDICT: INPUT_INCOMPLETE\n\n```review-findings\n%s\n```\n' "$dropped_only"; } > "$sup/review-dropped-incomplete-T1.md"
[[ "$(verdict_of "$sup/review-dropped-incomplete-T1.md")" == INPUT_INCOMPLETE ]] \
  || fail 'a dropped P1 changed INPUT_INCOMPLETE'

unverified_p1='{"findings":[{"id":"F-UNVERIFIED","severity":"P1","file":"src/e.ts","line":9,"rule":"Defect","status":"unverified","summary":"x","introduced_by":"candidate","base_evidence":"absent in base","rerun_command":"pnpm test","rerun_output":"FAIL"}],"dispositions":[]}'
{ printf 'VERDICT: READY\n\n```review-findings\n%s\n```\n' "$unverified_p1"; } > "$sup/review-unverified-p1-T1.md"
[[ "$(verdict_of "$sup/review-unverified-p1-T1.md")" == NOT_READY ]] || fail 'an unverified P1 no longer forced NOT_READY'

# A Zcode/Claude stdout capture must not replace a report the reviewer wrote at the prompted path.
units '{"units":[{"id":"pr-report-capture","lane":"pr","history":[]}]}'
report_capture="$sup/review-preserved.md"
final_reply='增量评审完成，**VERDICT: READY**，报告已写入 `<the same path>`。'
printf '# Reviewer report\n\nVERDICT: READY\n' > "$report_capture"
LIVE_WORKER_CACHE_UNTIL=0
coord_scheduler_live_worker() { return 1; }
coord_unit_key() { printf 'unit:%s\n' "$1"; }
coord_new_owner() { printf 'fixture-owner\n'; }
coord_acquire() { return 0; }
coord_assert_owned() { return 0; }
coord_process_start_ticks() { printf '1\n'; }
coord_renew() { return 0; }
build_codex_command() {
  CODEX_MODE=fresh CODEX_PATH_REASON=initial CODEX_SESSION_ID=""
  CODEX_USAGE_START='{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0}'
  WORKER_STDOUT_REPORT=1
  CODEX_COMMAND=(bash -c 'printf "%s\\n" "$1"' _ "$final_reply")
}
dispatch review zcode-fixture max pr-report-capture review-preserved.worker.log \
  review-preserved.md fixture-prompt '' "$fixture/repo" '' fixture-prompt zcode
capture_pid="$(jq -r '.workers[-1].pid' "$WORKERS")"
wait "$capture_pid" || fail 'stdout report capture worker failed'
[[ "$(cat "$report_capture")" == $'# Reviewer report\n\nVERDICT: READY' ]] \
  || fail 'the final chat message replaced the reviewer-written report'
[[ "$(cat "$report_capture.final-message")" == "$final_reply" ]] \
  || fail 'the final chat message was not preserved in its separate capture file'
echo 'review-verdict.test.sh: PASS (parse, ambiguity, dropped P0/P1 re-ask, zero-target repair prevention, P2/P3 drops, unverified P1, retry bound)'
