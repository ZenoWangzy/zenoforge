supervisor_rule() {
  local note r
  note="$(jqf -r '.note // ""' <<<"$1")"
  [[ "$note" == CTO* ]] && printf '\n【supervisor 裁决（必须遵守，不得据此 BLOCK 或打回）】%s' "$note"
  while IFS= read -r r; do
    [[ -n "$r" && "$r" != "$note" ]] && printf '\n【supervisor 裁决（必须遵守，不得据此 BLOCK 或打回）】%s' "$r"
  done < <(jqf -r "$(cto_rulings_norm)[]" <<<"$1")
  # Prerequisites the scheduler released without the issue being closed (.released_deps, dependencies.sh / supervisor-arbiter.sh).
  while IFS= read -r r; do
    printf '\n【调度器放行（必须遵守，不得据此 BLOCK 或返回 INPUT_INCOMPLETE）】%s' "$r"
  done < <(jqf -r '(.released_deps // [])[] | "前置 " + .reason + "。调度器已放行本单元；请只按本单元自身范围评审，不得因 #\(.issue) 返回 INPUT_INCOMPLETE 或 BLOCKED-ON #\(.issue)。"
    + (if .kind == "delivered" then "合并到 main 即算交付：产品 PR 用 Refs，issue 在发布前保持 OPEN 是正常的，不得因 issue 仍 OPEN 判前置未交付。" else "" end)' <<<"$1")
  return 0
}
decision_scope() { # unit-json -> prior decisions in history, for the next implementation worker
  local decisions
  decisions="$(jqf -r '[(.history // [])[] | select(.decision != null) |
    "- \(.at // "") [\(.decision.owner // "")] \(.decision.decision // "")\n  Why: \(.decision.why // "")\n  Evidence: \(.decision.evidence // "")\n  Rejected: \((.decision.rejected // []) | if type == "array" then join(", ") else tostring end)"] | join("\n")' <<<"$1")"
  [[ -n "$decisions" ]] || return 0
  printf 'Decided earlier (do not reopen without new evidence):\n%s' "$decisions"
}
hotpatch_rule() { [[ "$(jqf -r '.hotpatch // false' <<<"$1")" == true ]] && printf '%s' "$HOTPATCH_REVIEW_RULE"; return 0; }
arbiter_rule() { [[ "$(jqf -r '.arbiter // false' <<<"$1")" == true ]] && printf '%s' "$ARBITER_RULE"; return 0; }
incident_rule_for_unit() {
  incident_labels_match_json "$1" "${INCIDENT_LABELS:-$INCIDENT_DEFAULT_LABELS_JSON}" || return 0
  printf '\n%s\n%s' "$(incident_match_line "$1" "${INCIDENT_LABELS:-$INCIDENT_DEFAULT_LABELS_JSON}")" "${INCIDENT_RULE:-$(incident_rule_text)}"
}
incident_worker_prompt() { # worker type unit JSON prompt → prompt with the shared incident rule when applicable
  local type="$1" unit_json="$2" prompt="$3"
  case "$type" in
    implement|repair|review|rereview) prompt+="$(incident_rule_for_unit "$unit_json")" ;;
  esac
  printf '%s' "$prompt"
}
incident_escalation_stated() { # prior-art section on stdin → success when it says an escalation happened; negated mentions ("no escalation was needed") do not count
  local apos="'" aux='(was|were|is|are|be|been|has|have|had|did|does)' before after
  # Negators may be followed only by a short closed filler list, so "was not sure and escalated" still counts as an escalation.
  before="(^|[^[:alpha:]])(no|not|never|without|nothing)([[:space:]]+(further|other|additional|formal|any|an|a|the|need|needed|to|be|have|required))*[[:space:]]+escalat[[:alpha:]]*|(无需|不需要|不必|没有|无|未)[[:space:]]*escalat[[:alpha:]]*"
  after="escalat[[:alpha:]]*[:,]?([[:space:]]+reference)?[:,]?([[:space:]]+$aux)*(([[:space:]]+(not|never|unnecessary|unneeded|moot|none|n/a))|[[:space:]]+[[:alpha:]]+n${apos}t)([^[:alpha:]/]|$)"
  tr '[:upper:]' '[:lower:]' | sed -E "s/$before//g; s#$after#  #g" | grep -Eq '(^|[^[:alpha:]])escalat(e|ed|es|ion|ions|ing)([^[:alpha:]]|$)'
}
incident_escape_test_registered() {
  local test_path="$1" repo_root="${2:-}" ref="${3:-}" engine_dir module
  if [[ -z "$repo_root" || -z "$ref" ]]; then
    repo_root="${dir:-${ROOT:-${MAC_AUTOPILOT_ROOT:-}}}"
    ref=HEAD
  fi
  [[ -n "$repo_root" ]] || return 1
  if [[ -n "${ZF_ENGINE_DIR:-}" ]]; then
    engine_dir="$ZF_ENGINE_DIR"
  elif [[ -n "${HERE:-}" ]]; then
    engine_dir="${HERE%/mac-autopilot}"
  elif [[ -n "${MAC_AUTOPILOT_ENV_ROOT:-}" ]]; then
    engine_dir="$MAC_AUTOPILOT_ENV_ROOT/engine"
  else
    engine_dir=""
  fi
  if [[ -z "$engine_dir" || ! -f "$engine_dir/mac-autopilot/scheduler.d/escape-suite-runner.mjs" ]]; then
    engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
  fi
  module="$engine_dir/mac-autopilot/scheduler.d/escape-suite-runner.mjs"
  node --input-type=module -e '
import { pathToFileURL } from "node:url";
const [repo, ref, test, runner] = process.argv.slice(1);
const { escapeTestIsRegistered } = await import(pathToFileURL(runner));
if (!escapeTestIsRegistered(repo, ref, test)) process.exitCode = 1;
' "$repo_root" "$ref" "$test_path" "$module" 2>/dev/null
}

incident_report_gate_reason() { # incident unit [implementation report path] → missing report requirement or empty
  local unit_json="$1" report="${2:-}" repo_root="${3:-}" pr_head="${4:-}" kind_line kind guard_section prior_art_section missing=() escape_test_line escape_test
  local -a escape_test_lines=()
  if [[ -z "$repo_root" && -z "$pr_head" ]]; then
    repo_root="$(jqf -r '.self_check_workdir // empty' <<<"$unit_json")"
    pr_head="$(jqf -r '.self_check_sha // empty' <<<"$unit_json")"
  fi
  incident_labels_match_json "$unit_json" "${INCIDENT_LABELS:-$INCIDENT_DEFAULT_LABELS_JSON}" || return 0
  if [[ -z "$report" ]]; then
    report="$(jqf -r '.implementation_report // .report // empty' <<<"$unit_json")"
  fi
  if [[ -z "$report" ]]; then
    printf 'missing ## root-cause, ## recurrence-guard, and ## prior-art (incident implementation report is unavailable)'
    return 0
  fi
  [[ "$report" == /* ]] || report="$SUP/$report"
  if [[ ! -s "$report" ]]; then
    printf 'missing ## root-cause, ## recurrence-guard, and ## prior-art (incident implementation report is unavailable: %s)' "${report##*/}"
    return 0
  fi
  grep -qE '^## root-cause[[:space:]]*$' "$report" || missing+=("## root-cause")
  grep -qE '^## recurrence-guard[[:space:]]*$' "$report" || missing+=("## recurrence-guard")
  grep -qE '^## prior-art[[:space:]]*$' "$report" || missing+=("## prior-art")
  if (( ${#missing[@]} > 0 )); then
    printf 'missing %s' "$(IFS=' and '; echo "${missing[*]}")"
    return 0
  fi
  prior_art_section="$(awk '/^## prior-art[[:space:]]*$/{inside=1; next} /^##[[:space:]]/{inside=0} inside {print}' "$report")"
  if ! grep -Eiq 'https?://[^[:space:]<>)]+' <<<"$prior_art_section"; then
    printf 'missing an http(s) source URL in ## prior-art'
    return 0
  fi
  if incident_escalation_stated <<<"$prior_art_section" \
    && ! grep -Eiq '^[[:space:]]*([-*][[:space:]]+)?escalation reference:[[:space:]]*(https?://[^[:space:]]+|#[0-9]+|PR[[:space:]]*#[0-9]+|issue[[:space:]]*#[0-9]+)[[:space:]]*$' <<<"$prior_art_section"; then
    printf 'escalation note in ## prior-art lacks an escalation reference'
    return 0
  fi
  guard_section="$(awk '/^## recurrence-guard[[:space:]]*$/{inside=1; next} /^##[[:space:]]/{inside=0} inside {print}' "$report")"
  kind_line="$(grep -iE '^[[:space:]]*([-*][[:space:]]+|[0-9]+[.)][[:space:]]+)?(guard[[:space:]]+)?kind:[[:space:]]*' <<<"$guard_section" | head -n1 | tr '[:upper:]' '[:lower:]' || true)"
  kind="$(sed -nE 's/^[[:space:]]*([-*][[:space:]]+|[0-9]+[.)][[:space:]]+)?(guard[[:space:]]+)?kind:[[:space:]]*`?([[:alnum:]-]+)`?.*$/\3/p' <<<"$kind_line" | head -n1)"
  case "$kind" in
    architecture|state|script|lint|test) ;;
    prose) printf 'guard kind prose is not allowed'; return 0 ;;
    "") printf 'missing recurrence-guard kind (expected architecture, state, script, lint, or test)'; return 0 ;;
    *) printf 'guard kind %s is not allowed (expected architecture, state, script, lint, or test)' "$kind"; return 0 ;;
  esac
  mapfile -t escape_test_lines < <(grep -E '^[[:space:]]*([-*][[:space:]]+|[0-9]+[.)][[:space:]]+)?escape-test:[[:space:]]*' <<<"$guard_section" || true)
  if [[ "$kind" == test && ${#escape_test_lines[@]} -eq 0 ]]; then
    printf 'recurrence-guard kind test requires an escape-test line'
    return 0
  fi
  for escape_test_line in "${escape_test_lines[@]}"; do
    escape_test="${escape_test_line#*:}"
    escape_test="${escape_test#"${escape_test%%[![:space:]]*}"}"
    escape_test="${escape_test%"${escape_test##*[![:space:]]}"}"
    if [[ -z "$escape_test" ]] || ! incident_escape_test_registered "$escape_test" "$repo_root" "$pr_head"; then
      printf 'escape-test not registered: %s' "$escape_test"
      return 0
    fi
  done
  return 0
}
decision_log_gate_reason() { # unit-json [implementation report] → missing or empty decision-log reason
  local unit_json="$1" report="${2:-}" section last_line next_lever_pattern
  [[ -n "$report" ]] || report="$(jqf -r '.implementation_report // .report // empty' <<<"$unit_json")"
  [[ -n "$report" ]] || { printf 'missing ## decision-log (implementation report is unavailable)'; return 0; }
  [[ "$report" == /* ]] || report="$SUP/$report"
  [[ -s "$report" ]] || { printf 'missing ## decision-log (implementation report is unavailable: %s)' "${report##*/}"; return 0; }
  grep -qE '^## decision-log[[:space:]]*$' "$report" || { printf 'missing ## decision-log'; return 0; }
  section="$(awk '/^## decision-log[[:space:]]*$/{inside=1; next} /^##[[:space:]]/{inside=0} inside {print}' "$report")"
  [[ -n "${section//[[:space:]]/}" ]] || { printf 'empty ## decision-log'; return 0; }
  last_line="$(awk 'NF {line=$0} END {print line}' <<<"$section")"
  next_lever_pattern='^Next lever: [^[:space:]|][^|]* \| evidence: [^[:space:]|][^|]* \| proof: [^[:space:]].*$'
  [[ "$last_line" == 'Next lever: none' || "$last_line" =~ $next_lever_pattern ]] \
    || printf 'missing terminal Next lever instruction'
}
how_why_gate_reason() { # unit-json [implementation report] → missing/empty how or why reason, or missing why citation
  # Row 949 (2026-11-21/22: 4 of 17 GLM-5.3 reports wrote "## how（触及代码目前如何工作）"): a heading may carry a note after
  # the section name in parentheses or after a colon; the section name itself is still required.
  local unit_json="$1" report="${2:-}" how_section why_section note='[[:space:]]*($|（|[(]|:|：)'
  [[ -n "$report" ]] || report="$(jqf -r '.implementation_report // .report // empty' <<<"$unit_json")"
  [[ -n "$report" ]] || { printf 'missing ## how and ## why (implementation report is unavailable)'; return 0; }
  [[ "$report" == /* ]] || report="$SUP/$report"
  [[ -s "$report" ]] || { printf 'missing ## how and ## why (implementation report is unavailable: %s)' "${report##*/}"; return 0; }
  grep -qE "^## how$note" "$report" || { printf 'missing ## how'; return 0; }
  grep -qE "^## why$note" "$report" || { printf 'missing ## why'; return 0; }
  how_section="$(awk -v h="^## how$note" '$0 ~ h {inside=1; next} /^##[[:space:]]/{inside=0} inside {print}' "$report")"
  [[ -n "${how_section//[[:space:]]/}" ]] || { printf 'empty ## how'; return 0; }
  why_section="$(awk -v h="^## why$note" '$0 ~ h {inside=1; next} /^##[[:space:]]/{inside=0} inside {print}' "$report")"
  [[ -n "${why_section//[[:space:]]/}" ]] || { printf 'empty ## why'; return 0; }
  grep -Eq '(^|[^[:xdigit:]])[[:xdigit:]]{7,}([^[:xdigit:]]|$)|#[0-9]+' <<<"$why_section" \
    || printf '## why lacks a commit SHA (7+ hex characters) or #N issue reference'
}
incident_report_reason() { # unit-json report-path → the first report gate reason, empty when the report passes
  local r
  r="$(decision_log_gate_reason "$1" "$2")"
  [[ -n "$r" ]] || r="$(how_why_gate_reason "$1" "$2")"
  [[ -n "$r" ]] || r="$(incident_report_gate_reason "$1" "$2" "${3:-}" "${4:-}")"
  printf '%s' "$r"
}
acceptance_criteria_coverage_check() {
  local unit="$1" repo="$2" base="$3" head="$4" report_name report_path=""
  report_name="$(jqf -r '.implementation_report // .report // empty' <<<"$unit")"
  if [[ -n "$report_name" ]]; then
    if [[ "$report_name" == /* ]]; then report_path="$report_name"; else report_path="$SUP/$report_name"; fi
  fi
  python3 "$(dirname -- "${BASH_SOURCE[0]}")/acceptance-criteria-coverage.py" "$repo" "$base" "$head" "$report_path" <<<"$(jqf -r '.task // empty' <<<"$unit")"
}
self_check_report_fingerprint() {
  local name path hash
  name="$(jqf -r '.implementation_report // .report // empty' <<<"$1")"
  [[ -n "$name" ]] || { printf 'missing'; return 0; }
  path="$SUP/$name"; [[ "$name" != /* ]] || path="$name"
  [[ -f "$path" ]] || { printf 'missing'; return 0; }
  hash="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$path" 2>/dev/null)" || hash=unreadable
  printf '%s' "$hash"
}
acceptance_criteria_coverage_repair_prompt() {
  local report
  report="$(jqf -r '.implementation_report // .report // empty' <<<"$1")"
  printf '\nAcceptance-criteria coverage failed: return a complete replacement of the original report %s with ## acceptance-criteria coverage updated, quote each issue criterion, and cite an existing production call site as file:line. The scheduler saves your final response to %s.' \
    "$SUP/${report:-$2}" "$SUP/$2"
}
incident_report_merge_adopted() { # unit-report fix-note fix-note-path → atomically writes the fix note and original unit report section beside the unit report; prints its name
  local orig="$1" fix="$2" fix_path="$3" orig_base="${1%.md}" original_name="$1" orig_path="$1" orig_path_rel merged tmp marker
  if [[ "$orig_path" == /* ]]; then
    if [[ "$orig_path" == "$SUP/"* ]]; then
      orig_path_rel="${orig_path#"$SUP/"}"
    else
      orig_path_rel="${orig_path##*/}"
    fi
    orig_base="${orig_path_rel%.md}"
    original_name="$orig_path_rel"
  else
    orig_path="$SUP/$orig_path"
  fi
  if [[ "$orig_base" == *-adopted-* ]]; then
    orig_base="${orig_base%%-adopted-*}"
    original_name="$orig_base.md"
  fi
  if [[ "$orig" == *-adopted-* ]] || grep -q '^<!-- unit implementation report:' "$orig_path" 2>/dev/null; then
    marker="$(sed -n 's/^<!-- unit implementation report: \(.*\) -->$/\1/p' "$orig_path" 2>/dev/null | head -n 1)"
    [[ -z "$marker" ]] || original_name="$marker"
  fi
  merged="${orig_base}-adopted-${fix%.md}.md"
  tmp="$SUP/$merged.new"
  if grep -q '^<!-- unit implementation report:' "$orig_path" 2>/dev/null; then
    { cat -- "$fix_path" && printf '\n<!-- unit implementation report: %s -->\n\n' "$original_name" \
      && awk 'copy { print } /^<!-- unit implementation report:/ { copy=1 }' "$orig_path"; } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  else
    { cat -- "$fix_path" && printf '\n<!-- unit implementation report: %s -->\n\n' "$original_name" && cat -- "$orig_path"; } \
      > "$tmp" || { rm -f -- "$tmp"; return 1; }
  fi
  if ! mv -f -- "$tmp" "$SUP/$merged"; then rm -f -- "$tmp"; return 1; fi
  printf '%s' "$merged"
}
incident_report_harvest_target() { # unit-id worker-type unit-json worker-report worker-report-path → report used by the pre-review gate
  local unit="$1" wtype="$2" unit_json="$3" worker_report="$4" worker_report_path="$5" repo_root="${6:-}" pr_head="${7:-}" report="$4" merged
  [[ "$wtype" == repair ]] || { printf '%s' "$report"; return 0; }
  report="$(jqf -r --arg n "$worker_report" '.implementation_report // $n' <<<"$unit_json")"
  # 11-22 (issue-7606 5 rounds, 7619, 7644): a fix note was merged only when it passed the gate alone, so a partial fix
  # note was never read and every round failed on the stale unit report. The gate now judges this repair's delivery
  # (fix note + unit report); the unit pointer still moves only when that passes.
  if [[ "$worker_report" != "$report" ]] && [[ -n "$(incident_report_reason "$unit_json" "$SUP/$report" "$repo_root" "$pr_head")" ]]; then
    merged="$(incident_report_merge_adopted "$report" "$worker_report" "$worker_report_path")" || merged=""
    [[ -n "$merged" ]] || { printf '%s' "$report"; return 0; }
    if [[ -z "$(incident_report_reason "$unit_json" "$SUP/$merged" "$repo_root" "$pr_head")" ]] && set_unit "$unit" ".implementation_report=$(js "$merged")"; then
      say "report adopted unit=$unit from=$worker_report"
    fi
    printf '%s' "$merged"
    return 0
  fi
  printf '%s' "$report"
}
# 11-22 (row 972): units the stale-report gate escalated before it judged the repair's delivery (issue-7606 5 rounds, 7619,
# 7644) go back through the gate once, on the fix note their last escalation names: one history event, no arbiter round.
# Row 977: a recovered unit the repair breaker then parked while the gate still failed (the breaker counted report-only no-push
# rounds) gets one more pass, on its unit report.
report_gate_stale_recover() {
  local id wr uj target next reason hint rc
  while IFS=$'\t' read -r id wr; do
    [[ -n "$id" && -s "$SUP/$wr" ]] || continue
    if harvest_station_active; then
      harvest_station_cas_begin "$id" || continue
      uj="$HARVEST_CAS_UNIT_SNAPSHOT"
      jqf -e --arg wr "$wr" '
        (.stage == "supervisor-review" or .stage == "parked") and
        (([.history[]? | select(.stage == "report-gate-recovered")] | length) == 0
          and (([.history[]? | select(.stage == "supervisor-escalated")] | last | .result // "")
            | test("^implementation report gate failed [0-9]+ times in a row with the same reason: .*; worker report [^)]+\\)$"))
          or (.stage == "parked" and .parked_reason == "repair-breaker" and .report_gate_fail != null and .implementation_report == $wr))
      ' <<<"$uj" >/dev/null || { harvest_station_cas_end; continue; }
    else
      uj="$(harvest_unit_snapshot "$id")"
    fi
    [[ -s "$SUP/$(jqf -r '.implementation_report // empty' <<<"$uj")" ]] || { harvest_station_cas_end; continue; }
    target="$(incident_report_harvest_target "$id" repair "$uj" "$wr" "$SUP/$wr")"
    reason="$(incident_report_reason "$uj" "$SUP/$target")"; next=repair-pending; [[ -n "$reason" ]] || next=rereview-pending
    [[ "$(jqf -r '.parked_reason // ""' <<<"$uj")" != repair-breaker ]] || reason="$(jqf -r '.report_gate_fail.reason' <<<"$uj")" # the gate's reason on the last delivery, not the stale pointer's
    hint="The implementation report gate says: ${reason}. Complete the report sections only (no code change is needed for this); an escalation record from head or the advisor, if any, is in the issue comments: cite its URL as 'Escalation reference: <URL>'."
    harvest_station_cas_update "$id" "$(hist report-gate-recovered "gate re-run on $wr (judged $target): $next") | .stage=$(js "$next") | del(.report_gate_fail) | del(.parked_reason)${reason:+ | .repair_hint=$(js "$hint")}" || { rc=$?; harvest_station_cas_end; [[ "$rc" == 2 ]] && continue; return "$rc"; }
    say "report-gate-recover unit=$id report=$target -> $next"
    harvest_station_cas_end
  done < <(jqf -r '.units[] | select(.stage == "supervisor-review" or .stage == "parked")
    | ([.history[]? | select(.stage == "report-gate-recovered")] | length) as $k
    | ([.history[]? | select(.stage == "supervisor-escalated")] | last | .result // "") as $r
    | if $k == 0 and ($r | test("^implementation report gate failed [0-9]+ times in a row with the same reason: .*; worker report [^)]+\\)$"))
      then "\(.id)\t\($r | capture("; worker report (?<w>[^)]+)\\)$").w)"
      elif $k == 1 and .parked_reason == "repair-breaker" and .report_gate_fail != null and (.implementation_report // "") != ""
      then "\(.id)\t\(.implementation_report)" else empty end' "$UNITS" 2>/dev/null)
}
incident_review_verdict() { # unit READY|other [implementation report] → READY or forced NOT_READY
  local unit_json="$1" verdict="$2" report="${3:-}" reason
  [[ "$verdict" == READY ]] || { printf '%s' "$verdict"; return 0; }
  reason="$(decision_log_gate_reason "$unit_json" "$report")"
  [[ -n "$reason" ]] || reason="$(how_why_gate_reason "$unit_json" "$report")"
  [[ -n "$reason" ]] || reason="$(incident_report_gate_reason "$unit_json" "$report")"
  [[ -z "$reason" ]] && printf 'READY' || printf 'NOT_READY'
}
# 引擎覆盖守卫（2026-11-03：产品 PR 通过 .zenoforge/build/overrides.tsv fork 引擎文件，评审时无人拒绝，只有 converge
# 的 override guard 在合并后才拦截并卡死全部 pin）。评审时用与 converge override guard 相同的引擎文件分类——
# build.json pin 所指引擎树里存在的路径，不维护第二份清单——拒绝「新增/变更 overrides.tsv 行」或「新增 pack 文件遮蔽
# 引擎文件」的 diff；唯一逃生口是 supervisor 的 PR 标签（config engine_override.approved_label）。
engine_override_approved_label() { # config JSON → PR label that skips the engine override guard
  local label
  label="$(jq -r '.engine_override.approved_label // "engine-override-approved"' <<<"$1" 2>/dev/null || true)"
  [[ -n "$label" && "$label" != null ]] || label='engine-override-approved'
  printf '%s' "$label"
}
engine_override_engine_dir() { # → directory of the engine whose tree classifies engine-owned files
  if [[ -n "${ZF_ENGINE_DIR:-}" && -d "${ZF_ENGINE_DIR:-}" ]]; then
    printf '%s' "$ZF_ENGINE_DIR"
  elif [[ -n "${ENGINE_ROOT:-}" && -d "${ENGINE_ROOT:-}" ]]; then
    printf '%s' "$ENGINE_ROOT"
  else
    (cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
  fi
}
engine_override_engine_ships() { # pin rel-path → success when the pinned engine ships the file
  local pin="$1" rel="$2" dir sha_re='^[0-9a-f]{40}$'
  dir="$(engine_override_engine_dir)"
  # The converge override guard verifies each overrides row against the pinned engine's tree; resolve the same
  # pin in a git checkout first, then fall back to the running engine's files when it has no git directory.
  if [[ "$pin" =~ $sha_re ]] \
     && git -C "$dir" cat-file -e "$pin:${ZF_PACK_REL:-engine}/$rel" >/dev/null 2>&1; then
    return 0
  fi
  [[ -f "$dir/$rel" ]]
}
engine_override_pr_has_label() { # pr label → success when the PR carries the label
  local pr="$1" want="$2" prs labels
  [[ "$pr" =~ ^[0-9]+$ ]] || return 1
  if prs="$(tick_prs 2>/dev/null)" \
     && labels="$(jq -r --argjson p "$pr" 'if any(.[]; .number == $p) then ([.[] | select(.number == $p)][0].labels // []) | .[] | .name // empty else "absent" end' <<<"$prs" 2>/dev/null)"; then
    [[ "$labels" == absent ]] && return 1
    grep -Fxq -- "$want" <<<"$labels" && return 0
    return 1
  fi
  labels="$(pr_view "$pr" labels 2>/dev/null | jq -r '.[]? | .name // empty' 2>/dev/null || true)"
  grep -Fxq -- "$want" <<<"$labels"
}
engine_override_scan() { # checkout head → offending rows: kind, file, line, engine path, path, blob, base blob
  local checkout="$1" head="$2" base pin_json hook engine overrides_rel pack_rel line path blob base_blob rel f hook_dir sha_re='^[0-9a-f]{40}$'
  [[ -n "$checkout" && -d "$checkout" ]] || return 0
  base="$(git -C "$checkout" merge-base origin/main "$head" 2>/dev/null)" || return 0
  [[ "$base" =~ $sha_re ]] || return 0
  pin_json="$(git -C "$checkout" show "$head:.zenoforge/build.json" 2>/dev/null)" || return 0
  hook="$(jq -r '.hook // empty | select(type == "string" and length > 0)' <<<"$pin_json" 2>/dev/null || true)"
  engine="$(printf '%s' "$pin_json" | bash "$(dirname -- "${BASH_SOURCE[0]}")/../../engine-pin.sh" candidate 2>/dev/null || true)"
  [[ -n "$hook" && -n "$engine" ]] || return 0
  case "$hook" in */*) hook_dir="${hook%/*}" ;; *) hook_dir="" ;; esac
  overrides_rel="${hook_dir:+$hook_dir/}overrides.tsv"
  pack_rel="${hook_dir:+$hook_dir/}pack"
  if git -C "$checkout" cat-file -e "$head:$overrides_rel" 2>/dev/null; then
    while IFS=$'\t' read -r line path blob; do
      [[ -n "${path:-}" ]] || continue
      base_blob="$( { git -C "$checkout" show "$base:$overrides_rel" 2>/dev/null || true; } \
        | awk -F'\t' -v p="$path" '$1 == p {print $2; exit}')"
      [[ "$base_blob" == "${blob:-}" ]] && continue
      engine_override_engine_ships "$engine" "$path" || continue
      printf 'override-row\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$overrides_rel" "$line" "${ZF_PACK_REL:-engine}/$path" "$path" "${blob:-}" "${base_blob:-absent}"
    done < <(git -C "$checkout" show "$head:$overrides_rel" 2>/dev/null \
      | awk -F'\t' 'NF >= 2 && $1 !~ /^[[:space:]]*#/ {print NR "\t" $1 "\t" $2}')
  fi
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    rel="${f#"$pack_rel"/}"
    [[ "$rel" != "$f" ]] || continue
    engine_override_engine_ships "$engine" "$rel" || continue
    printf 'pack-file\t%s\t1\t%s\t%s\t\t\n' "$f" "${ZF_PACK_REL:-engine}/$rel" "$rel"
  done < <(git -C "$checkout" diff --no-renames --diff-filter=A --name-only "$base" "$head" -- "$pack_rel" 2>/dev/null)
  return 0
}
engine_override_repository() { printf '%s' "${ZF_ENGINE_REPO:-ZenoWangzy/zenoforge}"; }
engine_override_gate_reason() { # pr approved-label checkout head → blocking finding lines, or empty when admitted
  local pr="$1" label="$2" checkout="$3" head="$4" rows kind file line engine_path path blob base_blob repository
  rows="$(engine_override_scan "$checkout" "$head" 2>/dev/null || true)"
  [[ -n "$rows" ]] || return 0
  engine_override_pr_has_label "$pr" "$label" && return 0
  repository="$(engine_override_repository)"
  while IFS=$'\t' read -r kind file line engine_path path blob base_blob; do
    [[ -n "${file:-}" ]] || continue
    if [[ "$kind" == pack-file ]]; then
      printf '%s:%s shadows the engine-owned file %s with a pack copy; engine change: file it on %s\n' \
        "$file" "$line" "$engine_path" "$repository"
    else
      printf '%s:%s overrides the engine-owned file %s (base row blob: %s); engine change: file it on %s\n' \
        "$file" "$line" "$engine_path" "${base_blob:-absent}" "$repository"
    fi
  done <<<"$rows"
}
engine_override_findings_json() { # checkout head → review-findings object, one P1 Standards finding per offending row
  local checkout="$1" head="$2" rows kind file line engine_path path blob base_blob id=0 findings='[]' summary evidence repository
  rows="$(engine_override_scan "$checkout" "$head" 2>/dev/null || true)"
  repository="$(engine_override_repository)"
  while IFS=$'\t' read -r kind file line engine_path path blob base_blob; do
    [[ -n "${file:-}" ]] || continue
    [[ "$line" =~ ^[0-9]+$ ]] || line=1
    id=$((id + 1))
    if [[ "$kind" == pack-file ]]; then
      summary="A new pack file shadows the engine-owned $engine_path; engine change: file it on $repository."
      evidence="The base has no pack file for $path; the candidate adds one over the engine-owned $engine_path."
    else
      summary="An overrides.tsv row overrides the engine-owned $engine_path; engine change: file it on $repository."
      evidence="The base overrides row for $path pins ${base_blob:-nothing}; the candidate pins ${blob:-empty}, and the pinned engine ships $engine_path."
    fi
    findings="$(jq -cn --argjson findings "$findings" --arg id "F$id" --arg file "$file" --argjson line "$line" \
      --arg engine_path "$engine_path" --arg summary "$summary" --arg evidence "$evidence" \
      --arg checkout "$checkout" --arg head "$head" \
      --arg rerun_output "line $line: $(git -C "$checkout" show "$head:$file" 2>/dev/null | sed -n "${line}p" | head -c 200)" \
      '$findings + [{id:$id,severity:"P1",file:$file,line:$line,rule:"Standards",status:"open",summary:$summary,
        introduced_by:"candidate",base_evidence:$evidence,
        rerun_command:("git -C '"'"'" + $checkout + "'"'"' show '"'"'" + $head + ":" + $file + "'"'"'"),rerun_output:$rerun_output}]')"
  done <<<"$rows"
  printf '{"findings":%s,"dispositions":[]}' "$findings"
}
engine_override_review_verdict() { # pr approved-label checkout head READY|other → READY or forced NOT_READY
  local pr="$1" label="$2" checkout="$3" head="$4" verdict="$5" reason
  [[ "$verdict" == READY ]] || { printf '%s' "$verdict"; return 0; }
  reason="$(engine_override_gate_reason "$pr" "$label" "$checkout" "$head" 2>/dev/null || true)"
  if [[ -n "$reason" ]]; then printf 'NOT_READY'; else printf 'READY'; fi
  return 0
}
risk_class_safety_rule() { # checkout → safety prompt for risk classes found by the repository classifier
  local checkout="$1" hits classes paths
  [[ -n "$checkout" && -d "$checkout" ]] || return 0
  hits="$(cd "$checkout" && node "$HERE/../risk-class.mjs" --json origin/main...HEAD 2>/dev/null)" || return 0
  classes="$(jq -r '[.[].kind] | unique | join(", ")' <<<"$hits" 2>/dev/null)"
  [[ -n "$classes" ]] || return 0
  paths="$(jq -r '.[] | "- \(.kind): \(.path)"' <<<"$hits")"
  printf '\nRisk-class paths from the existing classifier (%s):\n%s\n' "$classes" "$paths"
}
subject_of() { # pr issue → 评审/修复对象的称呼（无 PR 的直落单元用 issue 或单元 id）
  if [[ -n "$1" ]]; then printf 'PR #%s' "$1"; elif [[ -n "$2" ]]; then printf 'issue #%s 的本地实现（无 PR）' "$2"; else printf '本地实现（无 PR）'; fi
}
review_fix_prompt_rule() { # lane → read-only review instructions
  printf '%s' '所有 lane 的评审均为只读：评审中不得编辑代码、创建提交、推送分支或运行测试；除非评审上下文包含明确的 owner/head 决策并按契约记录该 finding 的 `owner-waived` disposition 与 `resolved` 状态，否则发现保持 status `open`，交给 repair 阶段处理。'
}
review_prompt() { # pr-or-subject title sha report [lane] [checkout]
  local subject="$1"
  [[ "$subject" =~ ^[0-9]+$ ]] && subject="PR #$subject"
  printf '%s' "你是 the product 流水线的独立代码评审 subagent，进行【增量评审】（diff-scoped，不做全库漫游）。当前目录是隔离 clone，已检出被评审提交，origin/main 为最新 main；本地 diff：git diff origin/main...HEAD。评审 ${subject}（$2）fixed head $3：
评审面：① diff（merge-base..head）与关联 issue 验收条件逐条对照；② 变更文件的直接 import/依赖闭包；③ 可核实的测试与行为证据。
请完整读取并遵守正式评审契约，按其要求评审与交付。$(review_contract_rule)
效率纪律：不重述代码内容；不展开未变更文件的细节；低风险样式性改动一行带过。目标 15-25 分钟内交付。
$(review_fix_prompt_rule "${5:-}")
禁止 merge、评论或改 GitHub 状态。报告写到 $SUP/$4。落盘后交付完即结束。$(risk_class_safety_rule "${6:-}")"
}
review_verification_state() { # unit-json sha → passed/red/skipped
  jqf -r --arg sha "$2" 'if .self_check_status == "red" then "red" elif .self_check_status == "pass" and .verification.exit_code == 0 and .verification.sha == $sha then "passed" else "skipped" end' <<<"$1"
}
unit_verification_stamp() { # unit-json sha PR-checks → evidence/ci/none
  local state
  state="$(review_verification_state "$1" "$2")"
  if [[ "$state" == passed ]]; then echo evidence
  elif jqf -e 'length > 0 and all(.[]; .bucket == "pass" or .bucket == "skipping")' <<<"$3" >/dev/null; then echo ci
  else echo none
  fi
}
review_verification_rule() { # unit-json dir log sha → status paragraph; copies the verification output when the command ran
  local u="$1" dir="$2" log="$3" sha="$4" state ev
  rm -f "$dir/verification.txt" # the clone is reused: never leave an older head's evidence behind
  state="$(review_verification_state "$u" "$sha")"
  [[ "$state" == skipped || -z "$log" || ! -s "$log.verification-output" ]] || cp -f "$log.verification-output" "$dir/verification.txt"
  ev="$dir/verification.txt"; [[ -s "$ev" ]] || ev="not available (verification output was not copied)" # name the copy only when it exists
  case "$state" in
    passed) printf '\nVerification evidence for head %s: passed. Command argv (JSON): %s; exit code 0. Command output and evidence excerpts: %s. Check them against the acceptance criteria; a claimed behaviour the evidence does not show is a finding.' "$sha" "$(jqf -c '.verification.argv' <<<"$u")" "$ev" ;;
    red) printf '\nVerification evidence for head %s: RED. The self-check failed for this head (failing output, when the verification command ran: %s). Treat the claimed behaviour as unproven.' "$sha" "$ev" ;;
    *) printf '\nVerification evidence for head %s: SKIPPED. No verification result is recorded for this head; judge from the diff and the tests alone.' "$sha" ;;
  esac
}
escape_suite_review_rule() { # self-check log → required report content, including each escape test's exit code
  local results
  [[ -s "$1" ]] || return 0
  results="$(grep -a '^escape-suite: ' "$1" || true)"
  [[ -n "$results" ]] || return 0
  printf '\nPre-review escape-suite results to inspect (the scheduler appends these under `## escape-suite` in the report):\n%s' "$results"
}
review_proof_result() {
  local u="$1" wd="$2" sha="$3" rep proof plan_file plan out
  rep="$(jqf -r '.implementation_report // .report // empty' <<<"$u")"
  [[ -z "$rep" || "$rep" == /* ]] || rep="$SUP/$rep"
  proof="$(grep -a -m1 -E '^Proof:[[:space:]]' "$rep" 2>/dev/null | sed -E 's/^Proof:[[:space:]]*//; s/[[:space:]]+$//' || true)"
  [[ -n "$proof" && "$proof" != unavailable* ]] || proof=/dev/null
  [[ "$proof" == /* ]] || proof="$wd/$proof"
  plan="$(build_verification_exact_plan_json "$wd" "$HERE/.." origin/main "$sha" 2>/dev/null)" || plan=''
  if ! jqf -e '.status == "available"' <<<"$plan" >/dev/null 2>&1; then
    printf '{"status":"unavailable","matched":[],"features":{},"reasons":["verification plan unavailable"]}'; return 0
  fi
  plan_file="$(mktemp)" || return 0
  printf '%s' "$plan" > "$plan_file"
  out="$(node "$HERE/../verify-proof-check.mjs" --plan "$plan_file" --proof "$proof" --head "$sha" --base origin/main --repo "$wd")" || out=''
  rm -f "$plan_file"
  jqf -ce --argjson plan "$plan" '. + {matched:($plan.matched_features // []),producer:$plan.producer}' <<<"$out" 2>/dev/null \
    || printf '{"status":"unavailable","matched":[],"features":{},"reasons":["proof checker failed"]}'
}
review_proof_blocks() {
  jqf -e '.status | IN("missing","invalid","stale","over-budget")' <<<"$1" >/dev/null 2>&1
}
review_proof_rule() {
  local r
  r="$(review_proof_result "$1" "$2" "$3")"
  printf '\nProof for head %s: %s. Features: %s. Reasons: %s.' "$3" "$(jqf -r '.status' <<<"$r")" "$(jqf -r '(.matched | join(",")) | if . == "" then "none" else . end' <<<"$r")" "$(jqf -r '(.reasons | join("; ")) | if . == "" then "none" else . end' <<<"$r")"
}
# Reviewers run with no read access under $SUP, so copy the unit's implementation report and latest self-check log into the review
# clone (git-ignored) and name only the copies. Shared by every reviewer provider; a missing input is left out of the prompt.
# The third argument is the head under review; the verification status paragraph is printed after the copies.
review_inputs_rule() { # unit-json workdir [head] → copies the inputs, git-ignores the copy dir, prints the prompt paragraph
  local unit_json="$1" wd="$2" sha dir rep log ex list named=()
  sha="${3:-$(jqf -r '.self_check_sha // empty' <<<"$unit_json")}"
  dir="$wd/.zf-review-inputs"
  rep="$(jqf -r '.implementation_report // .report // empty' <<<"$unit_json")"
  log="$(jqf -r '.self_check_output // empty' <<<"$unit_json")"
  [[ -z "$rep" || "$rep" == /* ]] || rep="$SUP/$rep"
  [[ -z "$log" || "$log" == /* ]] || log="$SUP/$log"
  mkdir -p "$dir"
  if [[ -s "$rep" ]] && cp -f "$rep" "$dir/implementation-report.md"; then named+=("$dir/implementation-report.md（实现报告）"); fi
  if [[ -s "$log" ]] && cp -f "$log" "$dir/self-check.log"; then
    named+=("$dir/self-check.log（最近一次自检日志）")
    escape_suite_review_rule "$dir/self-check.log"
  fi
  review_verification_rule "$unit_json" "$dir" "$log" "$sha"
  review_proof_rule "$unit_json" "$wd" "$sha"
  # The clone's info/exclude is shared by every worktree of it, so append the line only when it is absent.
  ex="$(git -C "$wd" rev-parse --git-path info/exclude 2>/dev/null)" && [[ -n "$ex" ]] || return 0
  [[ "$ex" == /* ]] || ex="$wd/$ex"
  mkdir -p "${ex%/*}"
  grep -qxF '/.zf-review-inputs/' "$ex" 2>/dev/null || printf '%s\n' '/.zf-review-inputs/' >> "$ex"
  (( ${#named[@]} == 0 )) || { list="$(printf '%s；' "${named[@]}")"; printf '\n评审输入（已复制到本评审目录，读取时只用下列路径，不去读其他位置）：%s。' "${list%；}"; }
  return 0
}

ci_red_evidence_rule() { # unit-json head previous-head → tests CI failed on those heads (ci-test-red events carry .head); empty when none
  local u="$1" head="$2" prev="${3:-}" tests
  tests="$(jqf -r --arg h "$head" --arg p "$prev" '[(.history // [])[] | select(.stage == "ci-test-red" and ((.head // "") == $h or ($p != "" and (.head // "") == $p))) | (.tests // [])[]] | unique | join(", ")' <<<"$u" 2>/dev/null)" || return 0
  [[ -n "$tests" ]] || return 0
  printf '\nCI on this head (or the previous head) failed these tests: %s. A red test that the diff'"'"'s files touch is a finding candidate; check it. Infra failures and tests the diff does not touch are not findings.' "$tests"
}
pr_view() { tick_pr_rest_field "$1" "$2" 2>/dev/null; }
tick_pr_head() { # PR → head SHA from this tick's open-PR census, with a direct fallback for a census miss
  local pr="$1" prs="" head=""
  prs="$(tick_prs 2>/dev/null || true)"
  if [[ -n "$prs" ]]; then
    head="$(jqf -r --argjson p "$pr" '[.[] | select(.number == $p) | .headRefOid][0] // empty' <<<"$prs")"
  fi
  [[ "$head" =~ $SHA_RE ]] || head="$(pr_view "$pr" headRefOid)" || return 1
  [[ "$head" =~ $SHA_RE ]] || return 1
  printf '%s\n' "$head"
}
tick_pr_base() { # PR → base branch from this tick's open-PR census, with a direct fallback for a census miss
  local pr="$1" prs="" base=""
  prs="$(tick_prs 2>/dev/null || true)"
  if [[ -n "$prs" ]]; then
    base="$(jqf -r --argjson p "$pr" '[.[] | select(.number == $p) | .baseRefName][0] // empty' <<<"$prs")"
  fi
  [[ -n "$base" ]] || base="$(pr_view "$pr" baseRefName)" || return 1
  [[ -n "$base" ]] || return 1
  printf '%s\n' "$base"
}
tick_pr_branch() { # PR → head branch from this tick's open-PR census, with a direct fallback for a census miss
  local pr="$1" prs="" branch=""
  prs="$(tick_prs 2>/dev/null || true)"
  if [[ -n "$prs" ]]; then
    branch="$(jqf -r --argjson p "$pr" '[.[] | select(.number == $p) | .headRefName][0] // empty' <<<"$prs")"
  fi
  [[ -n "$branch" ]] || branch="$(pr_view "$pr" headRefName)" || return 1
  [[ -n "$branch" ]] || return 1
  printf '%s\n' "$branch"
}
tick_pr_state() { # An open-census hit is OPEN; closed or missing PRs still need a direct lookup.
  local prs state=""
  prs="$(tick_prs 2>/dev/null || true)"
  [[ -z "$prs" ]] || state="$(jqf -r --argjson p "$1" 'if any(.[]; .number == $p) then "OPEN" else empty end' <<<"$prs")"
  [[ -n "$state" ]] || state="$(pr_view "$1" state)" || return 1
  printf '%s\n' "$state"
}
tick_pr_mergeable() { # Missing mergeability and PRs outside the census use the direct lookup.
  local prs state=""
  prs="$(tick_prs 2>/dev/null || true)"
  [[ -z "$prs" ]] || state="$(jqf -r --argjson p "$1" '[.[] | select(.number == $p) | .mergeable][0] // empty' <<<"$prs")"
  [[ -n "$state" && "$state" != UNKNOWN ]] || state="$(pr_view "$1" mergeable)" || return 1
  printf '%s\n' "$state"
}
classify_lane() {
  local files head
  if declare -F scheduler_scope_lib >/dev/null 2>&1; then
    scheduler_scope_lib gh-key-cache || return 1
  elif ! declare -F gh_pr_files_cached >/dev/null 2>&1; then
    source "${SCHEDULER_SCOPE_LIB_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d" && pwd -P)}/gh-key-cache.sh" || return 1
  fi
  if declare -F gh_pr_files_cached >/dev/null 2>&1 && declare -F tick_pr_head >/dev/null 2>&1; then
    head="$(tick_pr_head "$1")" || return 1
    files="$(gh_pr_files_cached "$(gh_key_cache_repo)" "$1" "$head" 2>/dev/null)" || return 1
  else
    files="$(gh api --paginate "repos/{owner}/{repo}/pulls/$1/files?per_page=100" 2>/dev/null)" || return 1
  fi
  jqf -e 'type == "array" and all(.[]; (.filename | type) == "string")' <<<"$files" >/dev/null || return 1
  printf '%s\n' pr
}
lane_policy_blob() { git -C "$ROOT" rev-parse "HEAD:${POLICY_SCRIPT#"$ROOT"/}" 2>/dev/null || echo unknown; }
ensure_lane() {
  local lane policy; lane="$(unit_field "$1" .lane)"
  policy="$(lane_policy_blob)"
  if [[ "$lane" != pr || "$(unit_field "$1" '.lane_policy // empty')" != "$policy" ]]; then
    lane=pr
    set_unit "$1" ".lane=\"$lane\" | .lane_policy=\"$policy\""
  fi
  printf '%s' "$lane"
}
# 评审目标绑定一对 SHA：远端 PR head 是审核时观察到的基线，候选 SHA 可以是该 head 的本地修复后代。
unit_review_target() { # id pr lane branch → <pr-head> <candidate-sha>
  local pr_head
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || return 1
  pr_head="$(tick_pr_head "$2")" || return 1
  printf '%s %s' "$pr_head" "$pr_head"
}
unit_head() { # id pr lane branch → candidate SHA (compatibility helper)
  local target
  target="$(unit_review_target "$1" "$2" "$3" "$4")" || return 1
  printf '%s' "${target#* }"
}

# Queue row 942: reject same-family READY by default; opt-in needs distinct model identities or return the unit for another-family review.
review_family_verdict() { # unit JSON, reviewer identity, verdict -> 1 when a same-family READY is discarded, else 0
  local unit="$1" reviewer="$2" verdict="$3" id author author_family reviewer_family allow_same=false reject=false reviewer_model
  if declare -F scheduler_scope_lib >/dev/null 2>&1; then
    scheduler_scope_lib model-policy || return 1
  elif ! declare -F unit_review_author_identity >/dev/null 2>&1 || ! declare -F review_identity_family >/dev/null 2>&1; then
    source "${SCHEDULER_SCOPE_LIB_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d" && pwd -P)}/model-policy.sh" || return 1
  fi
  [[ "$verdict" == READY ]] || return 0
  unit_same_family_review_enabled && allow_same=true
  id="$(jqf -r '.id // empty' <<<"$unit")"
  author="$(unit_review_author_identity "$unit" 2>/dev/null || true)"
  author_family="$(review_identity_family "$author" 2>/dev/null || true)"
  if [[ -z "$author_family" && "$allow_same" != true ]]; then return 0; fi
  if [[ -z "$author_family" ]]; then reject=true; fi
  reviewer_family="$(review_identity_family "$reviewer" 2>/dev/null || true)"
  if [[ "$reviewer_family" == "$author_family" || ( "$author_family" == claude && -z "$reviewer_family" ) || ( "$allow_same" == true && -z "$reviewer_family" ) ]]; then
    if [[ "$allow_same" == true ]] && review_same_family_model_allowed "$author" "$reviewer"; then
      reviewer_model="${reviewer#*:}"; reviewer_model="${reviewer_model%:*}"
      jqf -e --arg m "$reviewer_model" --arg e "${reviewer##*:}" '.models | any(.review, .review_cross, .review_fallback; type=="array" and .[0]==$m and .[1]==$e)' <<<"$CFG" >/dev/null || reject=true
      model_policy_model_allowed_for_role "$reviewer_model" unit-review-same-family || reject=true
    else
      reject=true
    fi
  fi
  if [[ "$reject" == true ]]; then
    say "review-family verdict discarded unit=$id author=$author_family reviewer=${reviewer_family:-unknown}"
    set_unit "$id" "$(hist review-same-family "author=$author_family reviewer=${reviewer_family:-unknown}") | .approved_sha=null | .reviewed_sha=null | .reviewed_pr_head=null | .reviewer_identity=null | .stage=\"review-pending\""
    return 1
  fi
  [[ "$allow_same" != true || -z "$reviewer" ]] || set_unit "$id" ".reviewer_identity=$(js "$reviewer")" || return 1
  return 0
}

review_family_merge_gate() { # unit JSON -> 1 when a reviewed approval lacks an independent receipt
  local unit="$1" id reviewer decision
  unit_same_family_review_enabled || return 0
  decision="$(jqf -c '[.history[]? | select(.stage=="review-approve" or .stage=="review-skip")][-1] // {}' <<<"$unit")"
  jqf -e '.stage == "review-approve" and (.final_fix // false) != true' <<<"$decision" >/dev/null || return 0
  id="$(jqf -r '.id // empty' <<<"$unit")"
  reviewer="$(jqf -r '.reviewer_identity // empty' <<<"$unit")"
  if [[ -z "$reviewer" ]]; then
    say "review-family merge validation refused unit=$id reason=missing-reviewer-identity"
    set_unit "$id" "$(hist review-family-missing 'approved READY has no reviewer identity') | .approved_sha=null | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"review-pending\""
    return 1
  fi
  review_family_verdict "$unit" "$reviewer" READY
}
