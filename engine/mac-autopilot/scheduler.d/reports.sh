source "${BASH_SOURCE[0]%/*}/../../lib.d/bot-comment-markers.sh"

final_message_of() { awk '/^tokens used$/{getline; buf=""; f=1; next} f{buf=buf $0 "\n"} END{printf "%s", buf}' "$1" 2>/dev/null; }
tokens_of() { awk '/tokens used/{getline; if (match($0, /[0-9][0-9,]*/)) { n=substr($0, RSTART, RLENGTH); gsub(/,/, "", n); print n }; exit}' "$1" 2>/dev/null; }

write_state() { # 用法: jqf ... "$1" | write_state "$1"   stdin=新内容 $1=目标文件
  local dst="$1" _t valid=false _units_shape transition_snapshots="" factory_stage_rows="" transition_payload transition_status
  _t="$(mktemp "${dst}.tmp.XXXXXX")" || return 1
  cat > "$_t"
  # Identical bytes are no write: validation reads two multi-MB files, the .bak copy and the mtime bump drop every cached ledger view.
  # About one ledger write in three in a 2026-11-07 full tick left the content unchanged (13 of 36 in harvest, 5 of 14 in dispatch).
  if [[ -s "$_t" ]] && cmp -s "$_t" "$dst"; then rm -f "$_t"; return 0; fi
  if [[ "$dst" == "$UNITS" ]]; then
    # No unit leaves the system through this scheduler: a write may only drop ids that
    # are already persisted in the retirement archive (retire_terminal_units writes the
    # archive before trimming the ledger, so a crash keeps the row in both places).
    # Clone cleanup and worker-ledger trimming below remain legitimate; neither may
    # erase registered unit IDs.
    # -s: a state file must be exactly one document. A top-level comma in a hand edit (10-29 06:32Z) wrote three
    # concatenated copies; per-document -e accepted every later write and each copy drifted apart.
    _units_shape='length==1 and (.[0] |
      type=="object" and (.units|type)=="array"
      and all(.units[]; type=="object" and (.id|type)=="string" and (.id|length)>0 and (.stage|type)=="string")
      and ([.units[].id]|length)==([.units[].id]|unique|length)'
    if jq -e -s --slurpfile old "$dst" "$_units_shape and ((\$old[0].units|map(.id)) - [.units[].id] | length)==0)" "$_t" >/dev/null 2>&1; then
      valid=true
    elif [[ -s "${UNITS_ARCHIVE:-}" ]] && jq -e -s --slurpfile old "$dst" --slurpfile arch "$UNITS_ARCHIVE" --argjson terminal "$UNIT_RETIRE_STAGES" "$_units_shape
      and ((.units|map(.id)) as \$kept | (\$arch[0].units|map(.id)) as \$archived
      | all(\$old[0].units[]; .id as \$i | (\$kept|index(\$i)) != null
          or ((\$archived|index(\$i)) != null and (.stage as \$s | \$terminal|index(\$s)) != null))))" "$_t" >/dev/null 2>&1; then
      valid=true
    fi
  elif [[ "$dst" == "$WORKERS" ]]; then
    jq -e -s 'length==1 and (.[0] | type=="object" and (.workers|type)=="array"
      and all(.workers[]; type=="object" and (.pid|type)=="number" and .pid>0 and (.unit|type)=="string"))' \
      "$_t" >/dev/null 2>&1 && valid=true
  else
    jq -e -s 'length==1 and (.[0]|type=="object")' "$_t" >/dev/null 2>&1 && valid=true
  fi
  if [[ -s "$_t" && "$valid" == true ]]; then
    if [[ "$dst" == "$UNITS" ]] && declare -F unit_transition_observe_ledger >/dev/null; then
      transition_status=0
      transition_payload="$(unit_transition_observe_ledger "$dst" "$_t" "${UNIT_TRANSITION_CALLER:-${FUNCNAME[1]:-top}}" \
        "${UNIT_TRANSITION_UNIT_ID:-}" "${UNIT_TRANSITION_FROM:-}" "${UNIT_TRANSITION_STAGE_WRITE:-false}" "${UNIT_TRANSITION_ELIGIBLE_AT:-}")" || transition_status=$?
      transition_snapshots="$(jq -r '.snapshots // ""' <<<"$transition_payload")" || transition_snapshots=""
      factory_stage_rows="$(jq -r '.rows // ""' <<<"$transition_payload")" || factory_stage_rows=""
      if (( transition_status != 0 )); then
        unit_task_state_rollback "$transition_snapshots" || say 'task-state rollback failed after a unit transition write error'
        rm -f "$_t"
        say 'unit ledger write refused: transition refused or task-state write failed'
        return 1
      fi
    fi
    cp "$dst" "$dst.bak" 2>/dev/null || true
    if ! mv "$_t" "$dst"; then
      unit_task_state_rollback "$transition_snapshots" || say 'task-state rollback failed after a unit ledger commit error'
      rm -f "$_t"
      return 1
    fi
    if [[ -n "$factory_stage_rows" ]] && ! declare -F efficiency_metrics_append_rows >/dev/null; then
      source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/efficiency-metrics-sink.sh" || say 'factory stage metrics sink unavailable'
    fi
    if [[ -n "$factory_stage_rows" ]] && ! efficiency_metrics_append_rows "$factory_stage_rows"; then
      say 'factory stage transition metrics append failed after ledger commit'
    fi
    if [[ "$dst" == "$WORKERS" ]]; then LIVE_WORKER_CACHE_UNTIL=0; fi
    return 0
  else
    rm -f "$_t"; say "write_state guard: invalid shape or missing unit IDs for $dst, keep old"
    return 1
  fi
}

has_dropped_blocking_finding() {
  jqf -e 'any(.dropped_findings[]; .severity=="P0" or .severity=="P1")' <<<"$1" >/dev/null 2>&1
}
# 评审结论：整文件扫「VERDICT token + 取值」并规范化旧别名（review-contract.md 的 verdict）。
# 11-04 根因（一晚 9 个单元两次转 supervisor）：结论行写法带加粗/前缀/行内备注——`**VERDICT: READY**（备注）`、
# `## 结论：VERDICT: READY`、复原终答里的 `结论 **VERDICT: READY**。`——整行锚定正则一概不认。取值只在含
# VERDICT 的行内计数，且该行必须有一个紧跟 token 的锚定取值（散文里的裸取值不产生结论）；锚定行上
# 取值只从 VERDICT 后面开始计数；同行第二个状态词（如 `VERDICT: READY（…否则应改判 NOT_READY）`）仍是真歧义。
verdict_of() {
  local found findings
  found="$(awk '
    {
      line = toupper($0)
      if (!match(line, /VERDICT[[:space:]]*:[[:space:]]*/)) next
      line = substr(line, RSTART + RLENGTH)
      if (line !~ /^(READY|NOT_READY|INPUT_INCOMPLETE|APPROVE|REQUEST-CHANGES|BLOCK)([^A-Z0-9_-]|$)/) next
      while (match(line, /(READY|NOT_READY|INPUT_INCOMPLETE|APPROVE|REQUEST-CHANGES|BLOCK)([^A-Z0-9_-]|$)/)) {
        value = substr(line, RSTART, RLENGTH)
        sub(/[^A-Z0-9_-]$/, "", value)
        print value; line = substr(line, RSTART + RLENGTH)
      }
    }' "$1" 2>/dev/null \
    | sed -e 's/^APPROVE$/READY/' -e 's/^REQUEST-CHANGES$/NOT_READY/' -e 's/^BLOCK$/INPUT_INCOMPLETE/' | sort -u)"
  # 10-28：约 1/5 的评审写「## Verdict」标题、下一行裸写 NOT_READY，缺 `VERDICT:` 前缀，被当成无结论重跑。
  if [[ -z "$found" ]]; then
    found="$(awk 'h && NF { line=toupper($0); gsub(/[*`]/, "", line); if (line ~ /^[[:space:]]*(READY|NOT_READY|INPUT_INCOMPLETE)[[:space:]]*$/) { gsub(/[[:space:]]/, "", line); print line }; exit }
      toupper($0) ~ /^#+[[:space:]]*VERDICT[[:space:]]*$/ { h = 1 }' "$1" 2>/dev/null)"
  fi
  if [[ -n "$found" ]]; then
    [[ "$(wc -l <<<"$found")" -eq 1 ]] || return 1
    if findings="$(findings_block_of "$1")"; then
      if [[ "$found" == READY || "$found" == NOT_READY ]] && has_dropped_blocking_finding "$findings"; then
        return 0
      elif jqf -e 'any(.findings[]; .status=="unverified" and (.severity=="P0" or .severity=="P1"))' \
        <<<"$findings" >/dev/null 2>&1; then
        printf 'NOT_READY'
      else
        printf '%s' "$found"
      fi
    elif grep -Eq '^(```|~~~)review-findings[[:space:]]*$' "$1"; then
      printf 'NOT_READY'
    else
      printf '%s' "$found"
    fi
    return 0
  fi
  findings="$(findings_block_of "$1")" || return 1
  has_dropped_blocking_finding "$findings" && return 0
  jqf -e 'any(.findings[]; (.status=="open" or .status=="unverified") and (.severity=="P0" or .severity=="P1"))' <<<"$findings" >/dev/null 2>&1 \
    && printf 'NOT_READY'
}

# 10-28..11-08: a reviewer whose Bash the permission mode refused reports INPUT_INCOMPLETE without judging the code.
review_tools_denied() { # report-path → 0 when the report blames a denied tool (don't-ask mode / 权限模式)
  grep -qiE "don.t.ask|权限模式" "$1" 2>/dev/null
}
proof_no_candidate() {
  local rep line
  rep="$(jqf -r '.implementation_report // .report // empty' <<<"$1")"
  [[ -z "$rep" || "$rep" == /* ]] || rep="$SUP/$rep"
  line="$(grep -a -m1 -E '^Proof:[[:space:]]' "$rep" 2>/dev/null || true)"
  [[ "$line" =~ ^Proof:[[:space:]]+unavailable && "$line" == *candidate* ]]
}
proof_review_gate() {
  local unit="$1" w="$2" wsha="$3" reviewed="$4" result status ids reasons producer
  result="$(review_proof_result "$(harvest_unit_snapshot "$unit")" "$(jqf -r '.workdir // empty' <<<"$w")" "$wsha")"
  review_proof_blocks "$result" || return 1
  status="$(jqf -r '.status' <<<"$result")"
  ids="$(jqf -r '.matched | join(",")' <<<"$result")"
  reasons="$(jqf -r '.reasons | join("; ")' <<<"$result")"
  producer="$(jqf -r '.producer // empty' <<<"$result")"
  if [[ "$status" == missing ]] && proof_no_candidate "$(harvest_unit_snapshot "$unit")"; then
    set_unit "$unit" "$(hist proof-waiting-candidate "$wsha no candidate target serves this head") | $reviewed | .approved_sha=null | .stage=\"waiting-candidate\""
    say "proof-waiting-candidate unit=$unit head=$wsha: no candidate target serves this head; parked, no repair dispatched"
    return 0
  fi
  if [[ "$(unit_history_count "$unit" proof-missing "^$wsha")" == 0 ]]; then
    set_unit "$unit" "$(hist proof-missing "$wsha $status features=$ids") | $reviewed | .approved_sha=null | .repair_hint=$(js "Review needs a valid real-product proof for head $wsha: status $status ($reasons). Mapped features: $ids. Run node $producer --feature $ids --target <base-url> --json against a candidate target that already serves this head, save the JSON, and record 'Proof: <path>' in the report. With no candidate target, record 'Proof: unavailable <reason>'; that counts as missing.") | .stage=\"repair-pending\""
    say "proof-missing unit=$unit head=$wsha status=$status features=$ids: READY not accepted, routed to repair"
  else
    set_unit "$unit" "$(hist proof-missing "$wsha $status features=$ids") | $reviewed | .approved_sha=null"
    to_supervisor "$unit" "proof is still $status for head $wsha after one repair round (features $ids: $reasons)"
  fi
  return 0
}
harvest_input_incomplete() { # unit report-path report-name head reviewed-filter: an INPUT_INCOMPLETE review never leads to a commit repair
  local unit="$1" rep="$2" report="$3" wsha="$4" reviewed="$5" bdep event stage_update=""
  bdep="$(blocked_on_of "$rep" || :)"
  if [[ -z "$bdep" ]] && review_tools_denied "$rep"; then
    # The reviewer's own tools were refused: the code was never judged. One re-review per head, then the supervisor.
    set_unit "$unit" "$(hist review-block "$wsha") | $reviewed | .approved_sha=null"
    if [[ "$(unit_history_count "$unit" review-tools-denied "^$wsha")" == 0 ]]; then
      set_unit "$unit" "$(hist review-tools-denied "$wsha $report") | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"review-pending\""
      say "review-tools-denied unit=$unit report=$report: re-reviewing the same head once"
    else
      to_supervisor "$unit" "review tools were denied twice on head $wsha (report $report)"
    fi
    return 0
  fi
  if [[ -n "$bdep" ]]; then
    event="$(hist review-block "$wsha")"
  else
    event="$(hist_blocked review-block '' review-report "$wsha")"
    stage_update=' | .stage="blocked-external"'
  fi
  set_unit "$unit" "$event | $reviewed | .approved_sha=null | .blocked_main_sha=$(js "$MAIN_HEAD")$stage_update"
  [[ -z "$bdep" ]] || park_blocked "$unit" "$bdep" review-report
  cancel_unit_runs "$unit" "review blocked"
}

verification_plan_for_state() { # checkout state-json → advisory feature plan from declared paths
  local checkout="$1" state="$2" entry_surface expected_paths
  entry_surface="$(jqf -r '.entry_surface // empty' <<<"$state")"
  expected_paths="$(jqf -c '[.expected_paths[]?] | unique' <<<"$state")"
  build_verification_intent_plan_json "$checkout" "$HERE/.." "$entry_surface" "$expected_paths"
}

verification_plan_brief() { # plan-json → worker-facing structured feature evidence
  jq -c '
    {
      feature_ids:(.matched_features // []),
      unmapped_paths:(.unmapped_paths // []),
      plan_status:(.status // "unavailable"),
      producer:(.producer // null),
      verify_command:(if ((.matched_features // []) | length) > 0 and ((.producer // "") | type) == "string" and ((.producer // "") | length) > 0
        then "node \(.producer) --feature \((.matched_features // []) | join(",")) --target <base-url> --json"
        else null end)
    }
  ' <<<"$1"
}

# review-contract.md owns the review-findings object. Legacy arrays remain readable for reports already on disk.
# A canonical finding without a non-blank rerun_command and rerun_output is dropped, not rejected: it never reaches
# findings, and `dropped` / `dropped_findings` keep the count and reasons visible.
findings_block_of() { # report → stdout: {findings:[...],dispositions:[...]}
  local raw normalized
  # 11-08：gpt-6-luna 评审员把块写成 ~~~review-findings（合法的 CommonMark 围栏），旧 awk 只认反引号，两份报告都记 block=missing。
  # 收栏必须与开栏同一围栏字符。
  # 11-14 issue-6638：产品测试是 .test.ts，旧扩展名表 sh|mjs|py 把合法块整块丢成 block=missing（findings_missing_pct 20%）。
  raw="$(awk '/^(```|~~~)review-findings[[:space:]]*$/{on=1;buf="";last="";f=substr($0,1,3);next} on&&$0 ~ ("^" f "[[:space:]]*$"){last=buf;on=0;next} on{buf=buf $0 "\n"} END{printf "%s", last}' "$1" 2>/dev/null)"
  [[ -n "${raw//[[:space:]]/}" ]] || return 1
  normalized="$(jq -ce '
    def test_case: type=="object" and keys==["name","path"]
      and (.name|type)=="string" and (.name|test("\\S")) and (.name|test("^[^\\r\\n]+$"))
      and (.path|type)=="string" and (.path|test("\\S")) and (.path|test("^[^/].*\\.test\\.(sh|mjs|py|ts|tsx|js)$"))
      and ((.path|split("/"))|all(.[]; .!=".." and .!="."));
    def finding($legacy): type=="object"
      and (.id|type)=="string" and (.id|length)>0
      and (.severity|IN("P0","P1","P2","P3"))
      and (.file|type)=="string" and (.file|length)>0
      and (.line|type)=="number" and .line==(.line|floor) and .line>0
      and (.status|IN("open","unverified","resolved","inherited","fixed-in-review"))
      and (if .status=="fixed-in-review" then (.commit_sha|type)=="string" and (.commit_sha|test("^[0-9a-f]{40}$")) and (.test|test_case) else true end)
      and ((has("introduced_by")|not and $legacy) or (.introduced_by|IN("candidate","pre_existing","unknown")))
      and ((has("base_evidence")|not and $legacy) or ((.base_evidence|type)=="string" and (.base_evidence|test("\\S"))))
      and (if $legacy then true elif .status=="fixed-in-review" then del(.class,.rerun_command,.rerun_output)|keys==["base_evidence","commit_sha","file","id","introduced_by","line","rule","severity","status","summary","test"] else del(.class,.rerun_command,.rerun_output)|keys==["base_evidence","file","id","introduced_by","line","rule","severity","status","summary"] end)
      and ((has("rule")|not) or (.rule|type)=="string")
      and ((has("summary")|not) or (.summary|type)=="string")
      and (if $legacy then true else (.rule|length)>0 and (.summary|length)>0 end);
    def evidence_gap: if .status=="fixed-in-review" then [] else [("rerun_command","rerun_output") as $k | select((.[$k]|type)!="string" or (.[$k]|test("\\S")|not)) | $k] end;
    def normalized_finding: {id,severity,file,line,rule:(.rule // null),status,summary:(.summary // null),introduced_by:(.introduced_by // null),base_evidence:(.base_evidence // null)}
      + (if (.class|type)=="string" and (.class|test("^[a-z0-9][a-z0-9-]{0,49}$")) then {class} else {} end)
      + (if .status=="fixed-in-review" then {commit_sha,test} else {} end);
    def decision_log_flag: type=="object" and keys==["entry","reason"]
      and (.entry|type)=="string" and (.entry|test("\\S")) and (.entry|test("^[^\\r\\n]+$"))
      and (.reason|type)=="string" and (.reason|test("\\S")) and (.reason|test("^[^\\r\\n]+$"));
    def nested_flags_array: (has("decision_log_flags")|not) or (.decision_log_flags|type)=="array";
    def unique_flags: reduce .[] as $flag ([]; if index($flag)==null then . + [$flag] else . end);
    def disposition: type=="object" and (.id|type)=="string" and (.id|length)>0
      and (.disposition|IN("fixed","disproved","intentional","out-of-scope","owner-waived"))
      and (.reason|type)=="string" and (.reason|test("\\S")) and (.reason|test("^[^\\r\\n]+$"))
      and (if .disposition=="owner-waived" then (.reason|test("^Owner/head decision: \\S")) else true end)
      and keys==["disposition","id","reason"];
    if type=="array" and all(.[]; finding(true) and nested_flags_array) then
      . as $legacy
      | ([$legacy[] | .decision_log_flags[]?] | unique_flags) as $flags
      | if all($flags[]; decision_log_flag) then
          {findings:($legacy|map(del(.decision_log_flags)|normalized_finding)),dispositions:[],decision_log_flags:$flags,legacy:true,dropped:0,dropped_findings:[]}
        else empty end
    elif type=="object" and (keys==["dispositions","findings"] or keys==["decision_log_flags","dispositions","findings"]) and (.findings|type)=="array" and (.dispositions|type)=="array"
      and ((has("decision_log_flags")|not) or (.decision_log_flags|type)=="array")
      and all(.findings[]; nested_flags_array) then
      . as $block
      | ([($block.decision_log_flags // [])[], ($block.findings[] | .decision_log_flags[]?)] | unique_flags) as $flags
      | ($block | .findings |= map(del(.decision_log_flags)) | .decision_log_flags=$flags) as $normalized
      | if all($normalized.findings[]; finding(false)) and all($normalized.dispositions[]; disposition)
          and all($normalized.dispositions[]; . as $disposition
            | if .disposition=="owner-waived" then
                ([$normalized.findings[] | select(.id==$disposition.id)] | length)==1
                and any($normalized.findings[]; .id==$disposition.id and .status=="resolved")
              else true end)
          and all($normalized.decision_log_flags[]; decision_log_flag) then
          {findings:($normalized.findings|map(select(evidence_gap==[])|normalized_finding)),dispositions:$normalized.dispositions,decision_log_flags:$normalized.decision_log_flags,legacy:false,
           dropped:([$normalized.findings[]|select(evidence_gap!=[])]|length),
           dropped_findings:[$normalized.findings[]|select(evidence_gap!=[])|{id,severity,status,reason:("no rerunnable evidence: missing "+(evidence_gap|join(", ")))}]}
        else empty end
    else empty end' <<<"$raw" 2>/dev/null)" || return 1
  if declare -F review_verdict_record >/dev/null 2>&1; then
    review_verdict_record "$normalized"
  else
    printf '%s\n' "$normalized"
  fi
}
review_decision_log_flags_append() {
  local report="$1" unit="$2" now="${3:-${STAMP:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}}" parsed flags ledger
  parsed="$(findings_block_of "$report")" || return 0
  flags="$(jq -c '.decision_log_flags[]?' <<<"$parsed")"
  [[ -n "$flags" ]] || return 0
  mkdir -p "$SUP"
  ledger="$SUP/decision-log-flags.jsonl"
  (
    local lock_fd tmp flag
    exec {lock_fd}>>"$ledger.lock" || exit 1
    flock -x "$lock_fd" || exit 1
    tmp="$(mktemp "${ledger}.XXXXXX")" || exit 1
    chain_exit_trap 'rm -- "$tmp" 2>/dev/null || true'
    if [[ -f "$ledger" ]]; then
      python3 - "$ledger" "$tmp" "$now" <<'PY' || exit 1
import datetime, json, sys
source_path, target_path, now_text=sys.argv[1:]
utc=datetime.timezone.utc
now=datetime.datetime.fromisoformat(now_text.replace("Z","+00:00"))
if now.tzinfo is None: now=now.replace(tzinfo=utc)
cutoff=now.astimezone(utc)-datetime.timedelta(days=365)
with open(source_path, encoding="utf-8") as source, open(target_path,"w",encoding="utf-8") as target:
    for line in source:
        try:
            record=json.loads(line)
            at=record.get("at") if isinstance(record,dict) else None
            if isinstance(at,str):
                recorded_at=datetime.datetime.fromisoformat(at.replace("Z","+00:00"))
                if recorded_at.tzinfo is None: recorded_at=recorded_at.replace(tzinfo=utc)
                if recorded_at.astimezone(utc)<cutoff: continue
        except (json.JSONDecodeError,ValueError,OverflowError): pass
        target.write(line if line.endswith("\n") else line+"\n")
PY
    fi
    while IFS= read -r flag; do
      jq -cn --arg at "${STAMP:-}" --arg unit "$unit" --arg report "${report##*/}" --argjson flag "$flag" \
        '{at:$at,unit:$unit,report:$report,entry:$flag.entry,reason:$flag.reason}' >>"$tmp" || exit 1
    done <<<"$flags"
    mv -- "$tmp" "$ledger"
  )
}
review_escape_suite_append() { # review report unit → append the pre-review escape test results to the report
  local report="$1" unit="$2" log results line missing=0
  [[ -s "$report" ]] || return 0
  log="$(unit_field "$unit" '.self_check_output // empty')"
  [[ -n "$log" && -s "$log" ]] || return 0
  results="$(grep -a '^escape-suite: ' "$log" || true)"
  [[ -n "$results" ]] || return 0
  while IFS= read -r line; do grep -Fxq -- "$line" "$report" || missing=1; done <<<"$results"
  (( missing )) || return 0
  if grep -qE '^## escape-suite[[:space:]]*$' "$report"; then
    printf '\n%s\n' "$results" >> "$report"
  else
    printf '\n\n## escape-suite\n%s\n' "$results" >> "$report"
  fi
}
review_same_provider_append() { # report unit worker-json → surface a reviewer running on the implementer's provider
  local report="$1" unit="$2" worker="$3" author_provider reviewer_provider model line
  [[ -s "$report" ]] || return 0
  author_provider="$(unit_field "$unit" '(.implement_identity // .implement_provider // .implement_backend // empty) | split(":")[0]')"
  reviewer_provider="$(jqf -r '.provider // empty' <<<"$worker")"
  if [[ -z "$reviewer_provider" ]]; then
    model="$(jqf -r '.model // empty' <<<"$worker")"
    reviewer_provider="$(provider_of "$model" 2>/dev/null || true)"
  fi
  [[ "$author_provider" =~ ^(codex|zcode|claude)$ && "$reviewer_provider" == "$author_provider" ]] || return 0
  line="Reviewer shares the implementer's provider: $reviewer_provider."
  grep -Fxq -- "$line" "$report" || printf '\n%s\n' "$line" >> "$report"
}
review_report_harvest() { # report unit [worker-json] → attach review context and record decision-log flags
  local worker="${3:-}"
  [[ -n "$worker" ]] || worker='{}'
  review_same_provider_append "$1" "$2" "$worker"
  review_escape_suite_append "$1" "$2" || say "review escape-suite results could not be appended unit=$2 report=${1##*/}"
  review_decision_log_flags_append "$1" "$2"
}
# Actionable blocking findings provide a concrete target for the repair worker.
review_findings_hint_update() {
  local findings hint
  findings="$(findings_block_of "$1")" || return 0
  hint="$(jqf -r '[.findings[] | select((.status=="open" or .status=="unverified" or .status=="fixed-in-review") and (.severity=="P0" or .severity=="P1"))
    | "\(.id) \(.file):\(.line) — \(.summary // .id)"] | join("\n")' <<<"$findings")"
  [[ -n "$hint" ]] || return 0
  printf ' | .repair_hint=%s' "$(js "$hint")"
}

# 打回但发现块不可解析时的同 head 重问段（harvest 的 review-findings-missing 路径派发时附带）。
# 11-03 根因：Claude 评审员把文件级发现写成 line:0，一个不合 schema 的 finding 废掉整块，
# REQUEST-CHANGES 带零发现进了修复。重问点名上一份报告与契约要点，评审员据此重交合规报告。
findings_reask_rule() { # unit-json → prompt 片段
  local prev
  prev="$(jqf -r '.review_report // empty' <<<"$1")"
  printf '\n【发现块重问】上一份评审报告 %s 的结论是打回，但其 review-findings 块缺失或不符合 schema，流水线无法把发现交给修复，请重做这次评审并重新交付完整报告。机器可读块是报告最后一个 fence、恰好一个，围栏用三个反引号写成 ```review-findings（不用 ~~~），正文与块所述一致；每个 finding 的字段与取值以 %s 为准：line 必须是正整数（文件级发现写 1，不是 0），file 用仓库相对路径，severity 取 P0-P3，introduced_by 与 base_evidence 必填非空；发现 ID 沿用上一份报告的编号。\n' \
    "${prev:-上一份报告}" "$REVIEW_CONTRACT_MD"
}
# 结论行不可解析时的同 head 格式重问段（harvest 的 verdict-missing 路径派发时附带）。
# 11-04 根因：结论行格式不合契约时旧路径整场重评，重评照样写歪，两次后转 supervisor——每个格式失败烧一个人工槽。
# 重问只谈格式：评审员读回自己的上一份报告，原样重交并补一行独立 VERDICT 行，不重新展开评审。
verdict_reask_rule() { # unit-json → prompt 片段
  local prev findings dropped=""
  prev="$(jqf -r '.review_report // empty' <<<"$1")"
  findings=""
  if [[ -n "$prev" && -n "${SUP:-}" ]]; then
    findings="$(findings_block_of "$SUP/${prev##*/}" 2>/dev/null || true)"
  fi
  if [[ -n "$findings" ]]; then
    dropped="$(jqf -r '[.dropped_findings[]? | select(.severity=="P0" or .severity=="P1") | "\(.id|@json) (\(.status)): \(.reason)"] | join("; ")' <<<"$findings")"
  fi
  if [[ -n "$dropped" ]]; then
    printf '\n【评审证据格式重问】上一份报告 %s 中以下 P0/P1 findings 因 rerun evidence 缺失被丢弃：%s。请补齐各项所列出的非空 rerun 字段并重新提交完整报告，保留原 verdict 与其他 findings；不重新评审。review-findings 字段格式以 %s 为准。\n' \
      "${prev:-上一份报告}" "$dropped" "$REVIEW_CONTRACT_MD"
  else
    printf '\n【结论行重问】上一份评审报告 %s 没有单一可解析的 VERDICT 行。请读取该报告并把它原样重交为一份完整报告（沿用其中的结论、发现与 review-findings 块，不重新评审），只把结论改为一行独立结论行：整行仅有 `VERDICT: READY`、`VERDICT: NOT_READY` 或 `VERDICT: INPUT_INCOMPLETE` 三者之一——不加粗、不写成标题、不带「结论：」之类前缀、同一行不写任何备注或第二个取值。取值沿用你上一份报告的结论。结论行格式以 %s 为准。\n' \
      "${prev:-上一份报告}" "$REVIEW_CONTRACT_MD"
  fi
}
# 一次打回在 .review_findings 里追加一条：round 是它在 history 里的第几次打回，findings 只含阻断级（P0/P1，
# 含 resolved 状态，由复发规则排除）；块缺失或畸形记 block=missing（node_health 的 review.findings_missing_pct 数它）。
# 不追加 history：分类附在已有的打回事件上，顾问仍按最后一条 stage 识别 REQUEST-CHANGES。
review_findings_update() {
  local rec block reason prompt_version worker
  worker="${3-}"
  [[ -n "$worker" ]] || worker='{}'
  prompt_version="$(jqf -r --arg report "$2" 'if (.type == "review" or .type == "rereview") and .report == $report and (.prompt_version | type == "string" and test("^[0-9a-f]{64}$")) then .prompt_version else empty end' <<<"$worker")"
  if block="$(findings_block_of "$1")"; then
    rec="$(jq -c '{block:"ok", findings:[.findings[] | select(.severity=="P0" or .severity=="P1")], all_findings:.findings, dispositions:[], dropped, dropped_findings}' <<<"$block")"
  else
    rec='{"block":"missing","findings":[],"dispositions":[]}'
  fi
  if [[ -n "$prompt_version" ]]; then
    rec="$(jqf --arg version "$prompt_version" '. + {prompt:"engine/prompts/review-contract.md",prompt_version:$version}' <<<"$rec")"
  fi
  reason="$(jq -r '([.findings[0].rule?, .findings[0].severity?] | map(select(type=="string" and length>0)) | first // "")[:48]' <<<"$rec")"
  printf ' | .review_findings = ((.review_findings // []) + [{round:((.history // []) | map(select(.stage=="review-request-changes")) | length), at:%s, report:%s} + %s])' \
    "$(js "$STAMP")" "$(js "$2")" "$rec"
  if [[ -n "$reason" ]]; then printf ' | .history[-1].reason=%s' "$(js "$reason")"; fi
}

unit_prompt_update() {
  local unit="$1" worker="$2" type prompt stage version expected
  type="$(jqf -r '.type // empty' <<<"$worker")"
  prompt="$(jqf -r '.prompt // empty' <<<"$worker")"
  stage="$(jqf -r '.prompt_stage // empty' <<<"$worker")"
  version="$(jqf -r '.prompt_version // empty' <<<"$worker")"
  case "$type" in
    implement) expected="engine/mac-autopilot/scheduler.d/dispatch-queue.sh"; [[ "$stage" == implement ]] || { printf '.'; return 0; } ;;
    *) printf '.'; return 0 ;;
  esac
  [[ "$prompt" == "$expected" && "$version" =~ ^[0-9a-f]{64}$ ]] || { printf '.'; return 0; }
  jqf -e '.stage == "review-pending"' <<<"$unit" >/dev/null || { printf '.'; return 0; }
  if [[ "$type" == implement ]] \
    && jqf -e '.prompt_stage == "implement" and (.prompt // "") != ""' <<<"$unit" >/dev/null; then printf '.'; return 0; fi
  printf '.prompt=%s | .prompt_stage=%s | .prompt_version=%s' "$(js "$prompt")" "$(js "$stage")" "$(js "$version")"
}

# 同一发现类别的复现计数（只记 NOT_READY 的阻断级发现；合成门禁报告不记）。失败只记日志，下一次评审重试。
review_class_recurrence_record() { # report-path unit: never blocks the harvest
  local block repo="${REPO:-${ZF_REPO:-}}"
  [[ "${1##*/}" =~ ^(incident|engine-override)-gate- ]] && return 0
  block="$(findings_block_of "$1")" || return 0
  ( export ZF_GH_REPO="$repo" ZF_REPO="$repo"
    review_findings_record_classes "$(jq -c '.findings' <<<"$block")" "${REVIEW_CLASS_STATE:-$SUP/review-class-state.json}" \
      "${REVIEW_CLASS_UPSERT:-$HERE/../pipeline-issue-upsert.sh}" "$2" ) \
    || say "review class recurrence: rule ticket write failed unit=$2; retried on the next review"
  return 0
}

review_dispositions_context() { # unit-json → persisted author dispositions for targeted re-review
  jqf -r '(.review_findings // [] | last) as $latest
    | if $latest == null then empty
      elif $latest.disposition_block == "ok" then
        "\nAuthor dispositions from unit history (re-review these IDs; do not repeat the original debate):\n" +
        ([$latest.dispositions[] | "- \(.id): \(.disposition) — \(.reason)"] | join("\n"))
      elif $latest.disposition_block == "incomplete" then "\nAuthor dispositions from unit history are incomplete; re-review the listed findings and identify any missing ID."
      elif $latest.disposition_block == "missing" then "\nThe repair report did not record author dispositions; use the prior findings and current diff."
      else empty end' <<<"$1"
}

# 改动文件扫描：首次打回之后，每次返工与复审都按此前的阻断发现类别（rule + 一句话）检查本 PR 全部改动文件，不只被点名的文件。
# 顾问裁决/仲裁评审之后重新计类别；没有打回过的单元不带这一段。输出为提示片段，无类别时为空。
sweep_rule() { # unit-json [head-sha]
  local classes
  classes="$(jqf -r '(.history // []) as $h
    | ([$h | to_entries[] | select(.value.stage | IN("advisor-ruling","arbiter-review")) | .key] | max // -1) as $i
    | ([$h[:($i + 1)][] | select(.stage=="review-request-changes")] | length) as $k
    | [(.review_findings // [])[] | select(.block=="ok" and .round > $k) | .findings[] | select((.severity=="P0" or .severity=="P1") and .status!="resolved")
        | "- [\(.rule // "?")] \(.summary // .id)（\(.file):\(.line)）"] | unique | .[]' <<<"$1" 2>/dev/null)"
  [[ -n "$classes" ]] || return 0
  printf '\n改动文件扫描（此前打回过）：下列是此前的阻断发现类别。对本 PR 全部改动文件（git diff --name-only origin/main...HEAD；以 head %s 为准，不限于被点名的文件）逐类搜同类实例，一并处理或在报告里逐类写出：是否又发现更多同类实例、各几处（发现块里新实例用同一 rule 记 open）。\n%s\n' "${2:-当前 head}" "$classes"
}

# 人工 PR 评审反馈（#119）：上次派发（write-start）之后的人工评审与行内评论。机器人与引擎自己的评论（带 vecta-agent-comment）不算。
human_feedback_items() { # pr since-iso → JSON 数组（时间升序）；gh 失败返回 1
  local pr="$1" since="$2" reviews comments
  if declare -F tick_pr_reviews >/dev/null 2>&1; then
    reviews="$(tick_pr_reviews "$pr")" || { say "human feedback pr=$pr: could not list reviews"; return 1; }
  else
    reviews="$(gh api --paginate "repos/{owner}/{repo}/pulls/$pr/reviews" 2>/dev/null)" || { say "human feedback pr=$pr: could not list reviews"; return 1; }
  fi
  set -- api --paginate "repos/{owner}/{repo}/pulls/$pr/comments${since:+?since=$since}"
  comments="$(gh "$@" 2>/dev/null)" || { say "human feedback pr=$pr: could not list review comments"; return 1; }
  jq -n --arg since "$since" --arg bot_marker_legacy "$BOT_COMMENT_MARKER_LEGACY" --arg bot_marker_neutral "$BOT_COMMENT_MARKER_NEUTRAL" --argjson r "$(jq -s 'add // []' <<<"$reviews")" --argjson c "$(jq -s 'add // []' <<<"$comments")" '
    def is_bot_comment($body): ($body | contains($bot_marker_legacy)) or ($body | contains($bot_marker_neutral));
    def human: .user.type != "Bot" and ((.user.login // "") | endswith("[bot]") | not) and (is_bot_comment(.body // "") | not);
    def text: (.body // "") | gsub("\\s+"; " ") | .[0:500];
    ([$r[] | select(human and (.submitted_at // "") >= $since and (((.body // "") | test("\\S")) or .state == "CHANGES_REQUESTED"))
        | {at:.submitted_at, kind:("review " + .state), who:(.user.login // "?"), text:text, url:(.html_url // "")}]
     + [$c[] | select(human and (.created_at // "") >= $since and ((.body // "") | test("\\S")))
        | {at:.created_at, kind:("line comment " + (.path // "")), who:(.user.login // "?"), text:text, url:(.html_url // "")}])
    | sort_by(.at)'
}
human_feedback_block() { # pr since-iso → 提示片段：最新 8 条带链接；无反馈或 PR 号非法则为空；gh 读失败返回 1（调用方须失败关闭）
  local items
  [[ "$1" =~ ^[0-9]+$ ]] || return 0
  items="$(human_feedback_items "$1" "$2")" || return 1
  jqf -r 'if length == 0 then empty else
    "\n人工 PR 评审反馈（上次派发之后共 \(length) 条，列出最新 \(if length > 8 then 8 else length end) 条；逐条处理，完整内容见链接）：\n"
    + ([.[-8:][] | "- [\(.kind)] \(.who) \(.at)：\(.text) \(.url)"] | join("\n")) end' <<<"$items"
}
supervisor_ruling_body() {
  jqf -r '(.history // []) as $history
    | ([$history | to_entries[] | select(.value.stage == "write-start") | .key] | last // -1) as $write_start
    | ([$history | to_entries[]
        | select(.key > $write_start
          and (.value.stage | IN("supervisor-requeue", "supervisor-reroute"))
          and ((.value.decision.owner // "") == "supervisor"
            or ((.value.result // "") | tostring | startswith("supervisor ruling "))))]
      | last) as $ruling
    | if $ruling == null then empty
      else
        ($ruling.value.result // "") as $result
        | (if ($result | type) == "string" and ($result | test("\\S"))
           then $result
           else ($ruling.value.decision // "") end) as $body
        | (if ($body | type) == "string" then $body else ($body | tojson) end)
        | if test("\\S") then .[0:2000] else empty end
      end' <<<"$1"
}
repair_context_block() {
  local unit="$1" feedback="$2" hint='' ruling
  ruling="$(supervisor_ruling_body "$unit")"
  [[ -z "$ruling" ]] || hint=$'\n主管裁定指令（优先执行；与旧阻断或评审报告冲突时以本裁定为准）：\n'"$ruling"
  hint+="$(jqf -r '.repair_hint // empty' <<<"$unit")"
  hint+="$feedback"
  [[ -n "$hint" ]] || return 0
  printf '\n本轮额外阻断（优先处理；评审报告若已 READY，只需处理这一条）：%s' "$hint"
}
last_dispatch_at() { jqf -r '[(.history // [])[] | select(.stage == "write-start") | .at] | last // ""' <<<"$1"; }
ready_changes_requested_sweep() {
  local id pr since items requested
  [[ -n "${TICK_PRS:-}" ]] || return 0
  while IFS=$'\t' read -r id pr since; do
    if declare -F aged_pr_admission_yield_requested >/dev/null 2>&1 && aged_pr_admission_yield_requested; then break; fi
    [[ "$pr" =~ ^[0-9]+$ ]] || continue
    if declare -F aged_pr_reserved >/dev/null 2>&1 && aged_pr_reserved "$pr" ""; then continue; fi
    requested="$(tick_pr_has_changes_requested "$pr")" || { say "ready unit=$id pr=$pr: human feedback unreadable, retry next tick"; continue; }
    [[ "$requested" == true ]] || continue
    items="$(human_feedback_items "$pr" "$since")" || { say "ready unit=$id pr=$pr: human feedback unreadable, retry next tick"; continue; }
    jqf -e 'any(.[]; .kind == "review CHANGES_REQUESTED")' <<<"$items" >/dev/null || continue
    set_unit "$id" "$(hist review-changes-requested "PR#$pr human changes requested") | .approved_sha=null | .repair_hint=$(js "PR#$pr 有人工请求修改的评审，见评审反馈。") | .stage=\"repair-pending\""
    say "ready unit=$id pr=$pr: human changes requested -> repair-pending"
  done < <(jqf -r '.units[] | select(.stage == "ready-to-merge" and (.pr // null) != null)
    | [.id, (.pr | tostring), ([(.history // [])[] | select(.stage == "write-start") | .at] | last // "")] | @tsv' "$UNITS")
  return 0
}
