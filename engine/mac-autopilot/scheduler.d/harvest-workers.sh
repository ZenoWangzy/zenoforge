
# ---------- 1. 回收（按 worker.type 分类推进） ----------
workers_update_commit() {
  local rc=0 tmp=""
  if [[ "${HARVEST_CAS_ACTIVE:-false}" == true ]]; then harvest_unit_cas_check "$HARVEST_CAS_UNIT" || rc=1; fi
  if (( rc == 0 )); then
    tmp="$(mktemp "$WORKERS.update.XXXXXX")" || rc=1
    if (( rc == 0 )); then jqf "$@" "$WORKERS" > "$tmp" || rc=$?; fi
    if (( rc == 0 )) && ! cmp -s "$tmp" "$WORKERS"; then write_state "$WORKERS" < "$tmp" || rc=$?; fi
    if (( rc == 0 )) && [[ "${HARVEST_CAS_ACTIVE:-false}" == true ]]; then harvest_worker_cas_advance || rc=$?; fi
  fi
  [[ -z "$tmp" ]] || rm -f -- "$tmp"
  return "$rc"
}
workers_update() {
  local own_lock=false station_lock=false rc=0
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then
    if [[ "${HARVEST_STATION_ACTIVE:-false}" == true ]] && declare -F hs_lock >/dev/null; then
      hs_lock || return 1; own_lock=true; station_lock=true
    elif declare -F acquire_scheduler_lock_wait >/dev/null; then
      acquire_scheduler_lock_wait || return 1; own_lock=true
    fi
  fi
  workers_update_commit "$@" || rc=$?
  if [[ "$own_lock" == true ]]; then
    if [[ "$station_lock" == true ]]; then hs_unlock || rc=1; else release_scheduler_lock || rc=1; fi
  fi
  return "$rc"
}
incident_report_resume_prompt() { # gate reason source report destination report → read-only replacement-report prompt
  local reason="$1" source_report="$2" destination_report="$3" body
  body="$(cat -- "$source_report")" || return 1
  printf 'Continue the same implementer session only to complete its required report sections.\n'
  printf 'The implementation report failed this structural check: %s\n' "$reason"
  printf 'Return a complete replacement report for %s. Preserve existing content and satisfy the check, including non-empty ## how and ## why sections (with a commit SHA or #N issue citation) and a ## decision-log with attempts, failure reasons, final choice, verification, and a last nonblank line of `Next lever: none` or `Next lever: <action> | evidence: <source> | proof: <check>`.\n' "$destination_report"
  printf 'The check accepts exactly these formats: a non-empty `## decision-log`; under `## recurrence-guard`, a line beginning `kind: ` followed by one of architecture, state, script, lint, test; under `## prior-art`, at least one direct https:// URL, plus an `Escalation reference: <https:// URL or #N>` line when escalation is mentioned.\n'
  printf 'Do not edit source, tests, configuration, Git state, or any other file. Do not run tests, commit, push, or call GitHub write operations. The scheduler saves your final answer as the replacement report.\n\n'
  printf '%s\n' 'Existing report:' "$body"
}

report_self_check_resume_filter() {
  local marker
  marker="$(jqf -r 'if has("self_check_report_fix") then if (.self_check_report_fix|type)=="boolean" then .self_check_report_fix else "invalid" end else "missing" end' <<<"$1" 2>/dev/null || printf invalid)"
  case "$marker" in
    true) printf ' | .self_fix_active=false | .self_fix_pending=false | .self_check_status=null' ;;
    false|missing) ;;
    *) printf ' | .self_fix_active=false | .self_fix_pending=false | .self_check_status=null | .stage="repair-pending" | .repair_hint="invalid report self-check marker; full repair required"' ;;
  esac
}

dispatch_incident_report_resume() { # worker-json source-report gate-reason → start one report-only continuation when its existing Codex session is resumable
  local w="$1" source_report="$2" reason="$3" unit provider model effort workdir session_id sha pr_head safe_id output_report output_log prompt context unit_json pending_stage hard route_provider service_tier
  unit="$(jqf -r '.unit // empty' <<<"$w")"
  provider="$(jqf -r '.provider // empty' <<<"$w")"; model="$(jqf -r '.model // empty' <<<"$w")"
  effort="$(jqf -r '.effort // empty' <<<"$w")"; workdir="$(jqf -r '.workdir // empty' <<<"$w")"
  service_tier="$(jqf -r '.service_tier // empty' <<<"$w")"
  session_id="$(jqf -r '.session_id // empty' <<<"$w")"
  sha="$(jqf -r '.sha // empty' <<<"$w")"; pr_head="$(jqf -r '.pr_head // empty' <<<"$w")"
  hard="$(jqf -r '.hard_escalation // false' <<<"$w")"; route_provider="$(jqf -r '.provider // empty' <<<"$w")"
  [[ -n "$provider" ]] || provider="$(provider_of "$model")"
  [[ -n "$route_provider" ]] || route_provider="$provider"
  [[ "$provider" == codex || "$provider" == claude ]] || return 1 # claude sessions resume through build_claude_implement_command, which accepts a failure prompt
  [[ "$session_id" =~ $SESSION_RE && -n "$model" && -n "$workdir" ]] || return 1
  [[ "$(unit_field "$unit" '.sessions.repair.id // empty')" == "$session_id" ]] || return 1
  pending_stage="$(unit_field "$unit" .stage)"
  [[ "$pending_stage" == review-pending || "$pending_stage" == rereview-pending || "$pending_stage" == repair-pending ]] || return 1 # repair-pending: a repair that pushed nothing; the harvest sends the fixed report to rereview
  unit_json="$(harvest_unit_snapshot "$unit")"
  safe_id="$(tr -c 'A-Za-z0-9._-' '-' <<<"$unit" | sed 's/-$//')"
  output_report="incident-report-${safe_id}-${TAG}.md"
  output_log="incident-report-${safe_id}-${TAG}.worker.log"
  prompt="$(incident_report_resume_prompt "$reason" "$SUP/$source_report" "$SUP/$output_report")" || return 1
  context="$(jqf -cn --arg source_type "$(jqf -r '.type' <<<"$w")" --arg source_report "$source_report" --arg service_tier "$service_tier" \
    --arg pending_stage "$pending_stage" --arg session_id "$session_id" \
    '{incident_report_resume:true,incident_report_resume_source_type:$source_type,incident_report_resume_source_report:$source_report,incident_report_resume_pending_stage:$pending_stage,incident_report_resume_session_id:$session_id,incident_report_service_tier:$service_tier}')"
  dispatch_if_room "$unit" repair repair "$output_log" "$output_report" "$model" "$effort" "$prompt" "$sha" "$workdir" "$pr_head" "$prompt" "$unit_json" false "$provider" "$hard" incident-report-resume "$route_provider" "$context" || return 1
  say "report resume dispatched unit=$unit source=$source_report output=$output_report"
}

incident_report_pre_review() { # implement/repair worker-json report-name report-path [harvested-session-id] → start one report-only continuation when needed; rc 1 = one is now running; the row predates harvest, so a fresh run's id comes from the caller
  local w="$1" report_name="$2" report_path="$3" unit wtype incident_unit_json reason n worker_report workdir pr_head
  w="$(jqf --arg sid "${4:-}" 'if (.session_id // "") == "" then .session_id=$sid else . end' <<<"$w")"; wtype="$(jqf -r '.type // empty' <<<"$w")"
  workdir="$(jqf -r '.workdir // empty' <<<"$w")"; pr_head="$(jqf -r '.pr_head // empty' <<<"$w")"
  [[ "$wtype" == implement || "$wtype" == repair ]] || return 0
  [[ "$(jqf -r '.incident_report_resume // false' <<<"$w")" != true ]] || return 0
  unit="$(jqf -r '.unit // empty' <<<"$w")"
  incident_unit_json="$(harvest_unit_snapshot "$unit")"
  worker_report="$report_name"
  report_name="$(incident_report_harvest_target "$unit" "$wtype" "$incident_unit_json" "$worker_report" "$report_path" "$workdir" "$pr_head")"
  reason="$(incident_report_reason "$incident_unit_json" "$SUP/$report_name" "$workdir" "$pr_head")"
  [[ -n "$reason" ]] || { [[ "$(jqf -r 'has("report_gate_fail")' <<<"$incident_unit_json")" == false ]] || set_unit "$unit" 'del(.report_gate_fail)'; return 0; }
  # The same gate reason twice in a row means another repair writes the same kind of report: stop instead of looping (4741).
  n=1; [[ "$(jqf -r '.report_gate_fail.reason // empty' <<<"$incident_unit_json")" != "$reason" ]] || n=$(( $(jqf -r '.report_gate_fail.n // 0' <<<"$incident_unit_json") + 1 ))
  set_unit "$unit" ".report_gate_fail={reason:$(js "$reason"),n:$n}"
  if (( n >= 2 )); then to_supervisor "$unit" "implementation report gate failed ${n} times in a row with the same reason: $reason (report $report_name; worker report $worker_report)"; return 0; fi
  ! dispatch_incident_report_resume "$w" "$report_name" "$reason" || return 1
  say "report resume unavailable unit=$unit; review will use the existing report"
}

harvest_workers() { # [local-only] [pid:unit]: fast refill completes direct-main implement workers locally plus <=2 finished PR-lane implement/review/rereview/repair workers; pid:unit limits the pass to that one worker (harvest station)
  local pr_harvested=0 local_only="${1:-false}" only="${2:-}" worker_snapshot="${3:-}" w pid unit wtype report rep lg session_id tk v msg wmode wsha wprhead role dispatch_usage_count session_usage_count usage_end usage_start accounting started s mins pgid limit_hit stream claude_impl decision incident_unit_json incident_gate_reason original_report gate_id report_resume_source report_resume_stage report_only_requeue_handled hcollected
  while read -r w; do
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]]; then
      pid="$(jqf -r '.pid' <<<"$w")"; unit="$(jqf -r '.unit' <<<"$w")"
      w="$(jqf -c --argjson pid "$pid" --arg unit "$unit" '[.workers[] | select(.pid==$pid and .unit==$unit and .harvested!=true)][0] // empty' "$WORKERS")"
      [[ -n "$w" ]] || continue
    fi
    [[ "$(jqf -r '.harvested // false' <<<"$w")" == "true" ]] && continue
    pid="$(jqf -r .pid <<<"$w")"; unit="$(jqf -r .unit <<<"$w")"; wtype="$(jqf -r .type <<<"$w")"; [[ -z "$only" || "$pid:$unit" == "$only" ]] || continue
    report="$(jqf -r .report <<<"$w")"; rep="$SUP/$report"; lg="$SUP/$(jqf -r .log <<<"$w")"
    # implement/repair rows get their model_not_found observation from the lock-free collect below; the branches
    # that never reach it (eval, supervise) keep the direct call, so no observation is lost.
    [[ "$wtype" == implement || "$wtype" == repair ]] || model_not_found_cache_observe_worker "$w" "$lg" || true
    if [[ "$local_only" == true ]]; then
      if [[ "$wtype" =~ ^(review|rereview|repair)$ || ( "$wtype" == implement && "$(unit_field "$unit" '.lane // empty')" == pr ) ]]; then
        # Finished worker with a report: harvest now so its slot frees and the next stage dispatches in this refill. Land, eval, supervise and report-less deaths stay on the slow tick.
        # At most 2 per refill: these harvests make GitHub calls (census, approval status, run cancel) and the REST quota is shared with releases.
        [[ -s "$rep" ]] && ! harvest_worker_alive "$w" && (( pr_harvested < 2 )) || continue
        pr_harvested=$((pr_harvested + 1))
      else
        [[ "$wtype" == implement && "$(unit_field "$unit" '.lane // empty')" == direct-main ]] || continue
      fi
      # OBSOLETE closes the GitHub issue; leave it for the slow tick to deliver that side effect.
      [[ "$(grep -m1 -v '^[[:space:]]*$' "$rep" 2>/dev/null)" != OBSOLETE:* ]] || continue
    fi
    if [[ "$wtype" == eval ]]; then
      alive "$pid" && continue
      tick_prs_prime
      harvest_prompt_eval "$w"
      continue
    fi
    if [[ "$wtype" == supervise ]]; then
      alive "$pid" && continue
      tick_prs_prime
      harvest_supervisor_arbiter "$w"
      continue
    fi
    # --json 日志：末次累计 turn.completed 的新鲜 token 减去派发时的 token_usage_start（续会话累计计数器）；legacy 日志退回页脚
    claude_impl=false
    [[ "$(jqf -r '.provider // empty' <<<"$w")" == claude && "$wtype" =~ ^(implement|repair)$ ]] && claude_impl=true
    # 慢读让开台账锁（row 898）：整个日志的读取（usage reader、整日志 jq、页脚 grep、会话用量）在
    # phase_yield_lock_batch 的窗口里锁外跑，重取锁并重校验 worker 行（pid+unit+日志名+pid_start 身份）
    # 后才套用；结束 worker 的日志已冻结，读出的值不会过期。键含日志名与 pid_start，行被顶替即弃。
    local hkey hended=false
    hkey="$(harvest_collect_key "$w")"
    if [[ -z "${HARVEST_COLLECT[$hkey]+x}" ]]; then
      harvest_worker_alive "$w" || hended=true
      harvest_slow_yield harvest_worker_collect "$w" "$hended" || return 1
      harvest_row_revalidate "$w" || continue
      HARVEST_COLLECT["$hkey"]="$HARVEST_WORKER_BLOB"
    fi
    hcollected="${HARVEST_COLLECT[$hkey]}"
    # Claude implement logs are stream-json: the result line carries the session, the final answer, usage and any provider fault.
    stream="$(harvest_blob_field "$hcollected" stream)"
    [[ "$(harvest_blob_field "$hcollected" mnf)" != true ]] || model_not_found_cache_record "$(jqf -r '.model // empty' <<<"$w")" || true
    tk="$(jqf -r --argjson s "$([[ "$claude_impl" == true ]] && echo null || jqf -c '.token_usage_start // null' <<<"$w")" --arg m "$(jqf -r '.mode // "fresh"' <<<"$w")" 'if .fresh == null then empty elif $s == null then (if $m == "resume" then empty else .fresh end) else .fresh - ($s | if (.cached_input_tokens|type)=="number" then .input_tokens - .cached_input_tokens + .output_tokens else empty end) | select(. >= 0) end' <<<"$stream")"
    [[ "$tk" =~ ^[0-9]+$ ]] || tk="$(harvest_blob_field "$hcollected" tk_footer)"
    [[ "$tk" =~ ^[0-9]+$ ]] || tk=""  # 读不出来就是 unavailable，不当 0
    # ZCode prints its turn error and then idles with the process alive: stop it so the zero-output path below records the death.
    if harvest_worker_alive "$w" && zcode_turn_failed_hung "$lg"; then
      say "stopping hung worker unit=$unit pid=$pid reason=zcode-turn-failed"
      stuck_worker_stop "$pid" "$(jqf -r '.process_group // empty' <<<"$w")"
    fi
    if harvest_worker_alive "$w"; then
      started="$(jqf -r .started <<<"$w")"
      s="$(ap_iso_epoch "$started")"; [[ "$s" =~ ^[0-9]+$ ]] || s="$NOW_EPOCH"
      mins=$(( (NOW_EPOCH - s) / 60 ))
      if (( mins > $(jqf -r '.waste.slow_worker_minutes // 60' <<<"$CFG") )); then
        echo "[$STAMP] SLOW worker pid=$pid unit=$unit ${mins}min" >> "$A/alerts/waste.md"
      fi
      # 运行多久本身不触发停止（会误杀有进展的长任务）：停止决策在 stuck_worker_disposition，
      # 由 f8 的在制品年龄信号加进展指纹驱动（#4371）。
      if [[ -n "$tk" ]] && (( tk > $(jqf -r '.waste.burn_tokens_no_output // 800000' <<<"$CFG") )); then
        echo "[$STAMP] BURN worker pid=$pid unit=$unit tokens=$tk no-output" >> "$A/alerts/waste.md"
      fi
      continue
    fi

    # The worker ended during the lock-free collect window: the blob was taken in live mode, so collect the
    # ended set now, as this pass did before row 898 (rare; the log is frozen from here on) — through another
    # lock-free window: it is the same whole-log read, and the row is revalidated after the re-take.
    if [[ "$(harvest_blob_field "$hcollected" mode)" != ended ]]; then
      harvest_slow_yield harvest_worker_collect "$w" true || return 1
      harvest_row_revalidate "$w" || continue
      HARVEST_COLLECT["$hkey"]="$HARVEST_WORKER_BLOB"
      hcollected="$HARVEST_WORKER_BLOB"
    fi

    # Older stdout-report workers launched their backend in a separate session,
    # whose group was not recorded. Recheck after a grace period, even if a
    # report has appeared: it might still be in the middle of being written.
    if [[ "$(jqf -r '.process_group // empty' <<<"$w")" == "" && "$(jqf -r '.provider // empty' <<<"$w")" =~ ^(zcode|claude)$ ]]; then
      s="$(jqf -r '.no_output_check_after // 0' <<<"$w")"
      if [[ ! "$s" =~ ^[0-9]+$ ]] || (( s == 0 )); then
        workers_update --argjson pid "$pid" --arg unit "$unit" --argjson after "$((NOW_EPOCH + 300))" \
          '(.workers[] | select(.pid==$pid and .unit==$unit and .harvested != true) | .no_output_check_after)=$after'
        continue
      fi
      (( NOW_EPOCH >= s )) || continue
    fi

    if [[ "$local_only" != true || "$wtype" != implement || "$(unit_field "$unit" '.lane // empty')" != direct-main ]]; then
      case "$wtype" in implement|repair|land) tick_prs_changed ;; esac # Finished workers may have pushed.
      tick_prs_prime
    fi
    # --json 日志先取事件流自身的 session id（thread.started）；legacy 日志退回页脚 grep，再退回台账（resume 派发时已知）。
    # execution 与 session 链都在锁外收好（harvest-collect.sh），这里只取结果。
    local execution
    execution="$(harvest_blob_field "$hcollected" execution)"
    if [[ "$(jqf -r '.reason // empty' <<<"$execution")" == resume-startup-failed ]]; then
      w="$(jqf '.mode="fresh" | .session_id="" | .token_usage_start={input_tokens:0,cached_input_tokens:0,output_tokens:0}' <<<"$w")"
      say "repair fallback unit=$unit mode=fresh reason=resume-startup-failed"
    fi
    session_id="$(harvest_blob_field "$hcollected" session_id)"
    # Persist every run, including runs without a report. Review has its own slot.
    if [[ -n "$session_id" && "$wtype" =~ ^(implement|repair|review|rereview)$ ]]; then
      role="$(session_role "$wtype")"
      local session_model session_provider session_record
      session_model="$(jqf -r '.model // empty' <<<"$w")"
      session_provider="$(jqf -r '.provider // empty' <<<"$w")"
      [[ -n "$session_provider" ]] || session_provider="$(provider_of "$session_model")"
      session_record="$(jqf -cn --arg id "$session_id" --arg provider "$session_provider" --arg model "$session_model" '{id:$id,provider:$provider,model:$model}')"
      set_unit "$unit" ".session_id=$(js "$session_id") | .session_ids[\"$role\"]=$(js "$session_id") | .sessions[\"$role\"]=$session_record"
    fi
    # 原生 turn 事件入库（provider/session/turn 幂等键，重复交付/重扫不重复计数）；legacy 日志无事件，no-op。
    # 入库随 collect 窗口挪到锁外（harvest-collect.sh），幂等键保证重复交付不重复计数。
    if [[ ! -s "$rep" && "$rep" == *-r-* && -s "${rep/-r-/-}" ]]; then
      # 复审 worker 偶尔把报告写成 review-N-<TAG>.md（丢了 -r-）：pr-3972 两次 APPROVE 因此被当成无产出死亡。
      mv -f -- "${rep/-r-/-}" "$rep" && say "report for unit=$unit was written as $(basename "${rep/-r-/-}"); moved to $report"
    fi
    if [[ ! -s "$rep" ]]; then
      msg="$(harvest_blob_field "$hcollected" final_msg)"
      # --json 日志没有页脚：只有全部 turn 都收到 turn.completed 的日志，最后的 agent_message 才是最终答复；
      # 被杀/中断的 worker 只剩旁白，不能当报告（否则绕过无产出计数、重试与限额冷却）
      [[ -n "${msg//[[:space:]]/}" ]] || msg="$(jqf -r 'select(.complete == true) | .message // empty' <<<"$stream")"
      if [[ -n "${msg//[[:space:]]/}" ]]; then
        # 正常结束却没写报告文件：13/83 次"无产出"其实带着结论（issue-2593 BLOCKED-ON 被当死亡重跑）。
        printf '%s\n' "$msg" > "$rep" && say "report for unit=$unit missing; recovered the worker's final message into $report"
      fi
    fi
    if [[ "$claude_impl" == true ]]; then usage_end="$(jqf -c '.usage' <<<"$stream")"; else usage_end="$(harvest_blob_field "$hcollected" usage_raw)"; fi
    usage_start="$(jqf -c '.token_usage_start // null' <<<"$w")"
    accounting="$(jqf -cn --arg start_json "$usage_start" --arg end_json "$usage_end" \
      --arg mode "$(jqf -r '.mode // "fresh"' <<<"$w")" --arg before "$(jqf -r '.session_id // empty' <<<"$w")" --arg after "$session_id" '
      def parsed($value): try ($value | fromjson) catch null;
      def valid: type=="object" and all(.input_tokens,.cached_input_tokens,.output_tokens; type=="number" and .>=0);
      (parsed($start_json)) as $start | (parsed($end_json)) as $end |
      (if ($start|valid|not) then "missing-baseline"
       elif $mode=="resume" and $before!=$after then "session-changed"
       elif ($end|valid|not) then "missing-end"
       elif any(["input_tokens","cached_input_tokens","output_tokens"][]; $end[.] < $start[.]) then "counter-reset"
       else "measured" end) as $status |
      {token_accounting:$status,token_usage_end:$end,dispatch_tokens:
        (if $status=="measured" then ($end.input_tokens - $start.input_tokens + $end.output_tokens - $start.output_tokens) else null end)}
    ')" || return 1
    accounting="$(jqf --arg sid "$session_id" --arg mode "$(jqf -r '.mode // "fresh"' <<<"$w")" \
      --arg reason "$(jqf -r '.reason // empty' <<<"$execution")" '. + {session_id:$sid,mode:$mode,execution_reason:$reason}' <<<"$accounting")" || return 1
    if [[ "$(jqf -r '.reason // empty' <<<"$execution")" == resume-startup-failed ]]; then
      accounting="$(jqf --arg sid "$(jqf -r '.resume_session_id // empty' <<<"$execution")" '.resume_session_id=$sid' <<<"$accounting")"
    fi
    dispatch_usage_count="$(jqf -r '.dispatch_tokens // "unknown"' <<<"$accounting")"
    session_usage_count="$(jqf -r 'if .==null then "unknown" else .input_tokens + .output_tokens end' <<<"$usage_end")"
    if [[ "$dispatch_usage_count" =~ ^[0-9]+$ ]]; then
      set_unit "$unit" ".tokens = ((.tokens // 0) + $dispatch_usage_count)"
    fi
    if [[ ( "$wtype" == implement || "$wtype" == repair ) && "$(jqf -r '.incident_report_resume // false' <<<"$w")" != true ]]; then
      local actual paths_dir
      paths_dir="$(jqf -r '.workdir // empty' <<<"$w")"
      if [[ "$(jqf -r '.lease_expired // false' <<<"$w")" == true ]]; then
        set_unit "$unit" '.footprint=[]'
      else
        if [[ -n "$paths_dir" ]] && actual="$(set -o pipefail; git -C "$paths_dir" diff --name-only origin/main...HEAD | jq -Rsc 'split("\n") | map(select(length>0))')"; then
          set_unit "$unit" "$(STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)" hist write-end "$actual") | .footprint=((.footprint // []) + $actual | unique)"
        else
          say "unit $unit footprint refresh failed; keeping existing footprint"
        fi
      fi
    fi
    if [[ "$(jqf -r '.incident_report_resume // false' <<<"$w")" == true ]]; then
      report_resume_source="$(jqf -r '.incident_report_resume_source_report // empty' <<<"$w")"
      report_resume_stage="$(jqf -r '.incident_report_resume_pending_stage // empty' <<<"$w")"
      [[ "$report_resume_stage" == review-pending || "$report_resume_stage" == rereview-pending ]] || {
        case "$(jqf -r '.incident_report_resume_source_type // empty' <<<"$w")" in
          implement) report_resume_stage=review-pending ;;
          repair) report_resume_stage=rereview-pending ;;
        esac
      }
      incident_unit_json="$(harvest_unit_snapshot "$unit")"
      incident_gate_reason="$(decision_log_gate_reason "$incident_unit_json" "$rep")"
      [[ -n "$incident_gate_reason" ]] || incident_gate_reason="$(how_why_gate_reason "$incident_unit_json" "$rep")"
      [[ -n "$incident_gate_reason" ]] || incident_gate_reason="$(incident_report_gate_reason "$incident_unit_json" "$rep" "$(jqf -r '.workdir // empty' <<<"$w")" "$(jqf -r '.pr_head // empty' <<<"$w")")"
      if [[ -z "$incident_gate_reason" && -s "$rep" ]]; then
        set_unit "$unit" ".implementation_report=$(js "$report") | del(.report_gate_fail) | .stage=$(js "$report_resume_stage")$(report_self_check_resume_filter "$w")"
        say "report resume passed unit=$unit report=$report; sending to review"
      else
        [[ -n "$incident_gate_reason" ]] || incident_gate_reason='resumed session did not produce a report'
        [[ -n "$report_resume_source" ]] && set_unit "$unit" ".implementation_report=$(js "$report_resume_source")"
        set_unit "$unit" ".stage=$(js "$report_resume_stage")$(report_self_check_resume_filter "$w")"
        say "report resume failed unit=$unit reason=$incident_gate_reason; sending to review with the existing report"
      fi
      harvest_scope_stop "$w"
      workers_update --argjson accounting "$accounting" --arg finished "$STAMP" \
        --argjson pid "$pid" --arg unit "$unit" \
        '(.workers[] |= (if .pid==$pid and .unit==$unit and .harvested != true then (. += $accounting | .harvested=true | .finished_at=$finished) else . end))'
      continue
    fi
    if [[ -s "$rep" ]]; then
      v="$(verdict_of "$rep")"
      [[ "$wtype" != review && "$wtype" != rereview ]] || review_report_harvest "$rep" "$unit" "$w"
      review_harvest_gate "$w" "$rep" "$unit" "$wtype" || { v=NOT_READY; say "review-fix gate failed unit=$unit report=$report"; }
      [[ "$wtype" != review && "$wtype" != rereview ]] || review_family_verdict "$(harvest_unit_snapshot "$unit")" "$(jqf -r '[.provider,.model,.effort] | join(":")' <<<"$w")" "$v" || v=REVIEW-SAME-FAMILY
      if [[ "$wtype" == review || "$wtype" == rereview ]] && [[ "$v" == READY ]]; then
        incident_unit_json="$(harvest_unit_snapshot "$unit")"
        incident_gate_reason="$(decision_log_gate_reason "$incident_unit_json")"
        [[ -n "$incident_gate_reason" ]] || incident_gate_reason="$(how_why_gate_reason "$incident_unit_json")"
        [[ -n "$incident_gate_reason" ]] || incident_gate_reason="$(incident_report_gate_reason "$incident_unit_json" "" "$(jqf -r '.workdir // empty' <<<"$w")" "$(jqf -r '.pr_head // empty' <<<"$w")")"
        [[ -z "$incident_gate_reason" ]] || v=NOT_READY
        if [[ "$v" == NOT_READY ]]; then
          original_report="$report"
          gate_id="$(tr -c 'A-Za-z0-9._-' '-' <<<"$unit" | sed 's/-$//')"
          report="report-gate-${gate_id}-${TAG}.md"
          rep="$SUP/$report"
          {
            printf '# Implementation report gate\n\n'
            printf 'The reviewer returned READY in %s, but the implementation report failed the required structural check.\n\n' "$original_report"
            printf 'REQUEST-CHANGES: %s\n\n' "$incident_gate_reason"
            printf 'VERDICT: NOT_READY\n\n```review-findings\n{"findings":[],"dispositions":[]}\n```\n'
          } > "$rep"
          say "implementation report gate requested changes unit=$unit reason=$incident_gate_reason"
        fi
      fi
      if [[ "$wtype" == review || "$wtype" == rereview ]] && [[ "$v" == READY ]]; then
        # 引擎覆盖守卫：评审 READY 也不得放行「覆盖引擎文件」的 diff（无 supervisor 标签时强制 NOT_READY）。
        local override_pr override_wt override_label override_reason override_sha
        override_pr="$(unit_field "$unit" .pr)"
        override_wt="$(jqf -r '.workdir // empty' <<<"$w")"
        override_sha="$(jqf -r '.sha // empty' <<<"$w")"
        override_label="$(engine_override_approved_label "$CFG")"
        override_reason=""
        if [[ "$override_sha" =~ $SHA_RE && -n "$override_wt" ]]; then
          override_reason="$(engine_override_gate_reason "$override_pr" "$override_label" "$override_wt" "$override_sha" || true)"
        fi
        v="$(engine_override_review_verdict "$override_pr" "$override_label" "$override_wt" "$override_sha" "$v")"
        if [[ "$v" == NOT_READY && -n "$override_reason" ]]; then
          original_report="$report"
          gate_id="$(tr -c 'A-Za-z0-9._-' '-' <<<"$unit" | sed 's/-$//')"
          report="engine-override-gate-${gate_id}-${TAG}.md"
          rep="$SUP/$report"
          {
            printf '# Engine override guard\n\n'
            printf 'The reviewer returned READY in %s, but the diff overrides engine-owned files without the %s PR label.\n\n' "$original_report" "$override_label"
            printf 'REQUEST-CHANGES: %s\n\n' "$override_reason"
            printf 'VERDICT: NOT_READY\n\n```review-findings\n%s\n```\n' "$(engine_override_findings_json "$override_wt" "$override_sha")"
          } > "$rep"
          say "engine override guard requested changes unit=$unit"
        fi
      fi
      wmode="$(jqf -r '.mode // "fresh"' <<<"$w")"
      wsha="$(jqf -r '.sha // empty' <<<"$w")"; [[ "$wsha" =~ $SHA_RE ]] || wsha=""
      wprhead="$(jqf -r '.pr_head // empty' <<<"$w")"; [[ "$wprhead" =~ $SHA_RE ]] || wprhead=""
      say "harvest unit=$unit type=$wtype verdict=${v:-none} mode=$wmode tokens=${tk:-unavailable} session_id=${session_id:-none} session_tokens=$dispatch_usage_count session_total_tokens=$session_usage_count"
      report_only_requeue_handled=false
      if ! report_only_pr_requeue_harvest "$unit" "$w" "$report" "$rep" "$wtype"; then
      case "$wtype" in
        review|rereview)
          local reviewed=".reviewed_sha=$(js "$wsha") | .reviewed_pr_head=$(js "$wprhead") | .review_report=$(js "$report")"
          case "$v" in REVIEW-SAME-FAMILY) ;;
            READY)
              # 同时保留审核候选与当时观察到的 GitHub PR head；旧 worker 缺失 PR head 时拒绝批准。
              if proof_review_gate "$unit" "$w" "$wsha" "$reviewed"; then
                :
              elif [[ "$wprhead" =~ $SHA_RE ]]; then
                local eval_stages eval_reason eval_workdir eval_tree eval_label eval_report eval_safe_id eval_stages_json eval_gate
                eval_workdir="$(jqf -r '.workdir // empty' <<<"$w")"
                eval_reason=""
                if eval_stages="$(decision_eval_stages "$eval_workdir" "$wsha")"; then
                  :
                else
                  eval_stages='triage advisor implement review end-to-end'
                  eval_reason='candidate diff unavailable; eval reports every stage'
                fi
                if [[ -n "${eval_stages//[[:space:]]/}" ]]; then
                  eval_tree="$(git -C "$eval_workdir" rev-parse "$wsha^{tree}" 2>/dev/null)" || eval_tree=""
                  if [[ -z "$eval_tree" ]]; then
                    eval_stages='triage advisor implement review end-to-end'
                    eval_reason='candidate tree unavailable; eval reports every stage'
                  fi
                  eval_safe_id="$(tr -c 'A-Za-z0-9._-' '-' <<<"$unit" | sed 's/-$//')"
                  eval_label=""
                  eval_report="eval-gate-${eval_safe_id}-${eval_tree:-pending}.json"
                  [[ -n "$eval_tree" ]] && eval_label="gate-$eval_tree"
                  eval_stages_json="$(jqf -cn --arg stages "$eval_stages" '$stages | split(" ") | map(select(length>0))')"
                  eval_gate="$(jqf -cn --arg sha "$wsha" --arg pr_head "$wprhead" --arg tree "$eval_tree" \
                    --arg label "$eval_label" --arg workdir "$eval_workdir" --arg report "$eval_report" \
                    --arg reason "$eval_reason" --argjson stages "$eval_stages_json" \
                    '{status:"pending",sha:$sha,pr_head:$pr_head,tree:$tree,label:$label,workdir:$workdir,report:$report,stages:$stages} + (if $reason=="" then {} else {reason:$reason} end)')"
                  # #4656（裁决 architecture-ships-evals-alongside）：架构面改动照常批准进 ready-to-merge，
                  # eval_gate 只是并行报告任务的派发凭据，不是交付前置。
                  set_unit "$unit" "$(hist review-approve "$wsha") | $reviewed | .approved_sha=$(js "$wsha") | .stale_base_hop_used=false | del(.behind_main_hops,.stale_hops) | .ready_since=(.ready_since // $NOW_EPOCH) | .eval_gate=$eval_gate | .stage=\"ready-to-merge\""
                  post_approved_status "$unit" "$wprhead"
                  say "review approved unit=$unit sha=$wsha; eval reporting stages=$(tr ' ' ',' <<<"${eval_stages% }") runs alongside delivery"
                else
                  set_unit "$unit" "$(hist review-approve "$wsha") | $reviewed | .approved_sha=$(js "$wsha") | .stale_base_hop_used=false | del(.behind_main_hops,.stale_hops) | .ready_since=(.ready_since // $NOW_EPOCH) | del(.eval_gate) | .stage=\"ready-to-merge\""
                  post_approved_status "$unit" "$wprhead"
                fi
              else
                set_unit "$unit" "$reviewed | .approved_sha=null"
                to_supervisor "$unit" "review worker $report did not record the observed PR head"
              fi ;;
            NOT_READY)
              if findings_block_of "$rep" >/dev/null 2>&1; then
                set_unit "$unit" "$(hist review-request-changes "$wsha") | $reviewed | .approved_sha=null | .stage=\"repair-pending\"$(review_findings_update "$rep" "$report" "$w")$(review_findings_hint_update "$rep") | .author_dispositions_pending=true"
                review_class_recurrence_record "$rep" "$unit"
                cancel_unit_runs "$unit" "review requested changes; head will change"
              else
                # 打回但发现块缺失/畸形（11-03：一个 line:0 的文件级发现废掉整块，修复拿到零发现）。
                # 照记 block=missing（node_health 看得见），但绝不带着零发现进修复：同 head 重问一次
                # （review-pending + history 标记，派发时附契约要点），再失败按评审失败转 supervisor，
                # 不把「无发现」当成一次有效的打回结论。
                set_unit "$unit" "$reviewed | .approved_sha=null$(review_findings_update "$rep" "$report" "$w")"
                if [[ "$(unit_retries "$unit" review-findings-missing)" == 0 ]]; then
                  set_unit "$unit" "$(hist review-findings-missing "$report") | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"review-pending\""
                  say "review-findings-missing unit=$unit report=$report: re-asking once with the findings contract"
                else
                  to_supervisor "$unit" "review report $report is REQUEST-CHANGES without a parseable review-findings block (one re-ask already failed)"
                fi
              fi ;;
            INPUT_INCOMPLETE) harvest_input_incomplete "$unit" "$rep" "$report" "$wsha" "$reviewed" ;;
            *)
              set_unit "$unit" "$reviewed | .approved_sha=null"
              if [[ "$(unit_retries "$unit" verdict-missing)" == 0 ]]; then
                set_unit "$unit" "$(hist verdict-missing "$report") | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"review-pending\""
              else
                to_supervisor "$unit" "review report $report has no single VERDICT line (twice)"
              fi ;;
          esac ;;
        repair)
          if [[ "$(unit_field "$unit" '.self_fix_active // false')" == true ]]; then
            set_unit "$unit" "$(hist self-fix-delivered) | .self_fix_active=false | .self_fix_pending=false | .self_check_sha=null | .self_check_status=null | .stage=.self_check_return_stage"
          else
            local current_unit disposition_update disposition_updated missing_open_ids disposition_ids disposition_note disposition_note_json repair_update repair_hint_clear_filter head_class head_base delivered_head repair_workdir repair_pr repair_state repair_branch repair_pr_head repair_result
            if [[ "$(unit_field "$unit" '.author_dispositions_pending // false')" == true ]]; then
              current_unit="$(harvest_unit_snapshot "$unit")"
              disposition_update="$(review_dispositions_update "$rep" "$current_unit")"
              disposition_updated="$(jqf ".$disposition_update" <<<"$current_unit")" || return 1
              missing_open_ids="$(jqf -c '
                .review_findings[-1] as $latest
                | ($latest.all_findings // $latest.findings) as $findings
                | if ($findings | type) != "array" or ($latest.dispositions | type) != "array" then
                    error("latest review record is missing findings or dispositions")
                  else
                    [$findings[]
                     | select(.status == "open")
                     | .id as $id
                     | select(any($latest.dispositions[]; .id == $id) | not)
                     | $id]
                    | unique
                    | sort
                  end
              ' <<<"$disposition_updated")" || return 1
            else
              disposition_update=""
              missing_open_ids='[]'
            fi
            if [[ -z "${HARVEST_REPAIR_CLS[$hkey]+x}" ]]; then
              harvest_slow_yield harvest_repair_run_collect "$unit" "$(jqf -r '.workdir // empty' <<<"$w")" || return 1
              harvest_row_revalidate "$w" || continue
              HARVEST_REPAIR_CLS["$hkey"]="$HARVEST_SLOW_RESULT"
            fi
            repair_result="${HARVEST_REPAIR_CLS[$hkey]}"
            IFS=$'\t' read -r head_class head_base delivered_head repair_pr repair_state repair_branch repair_pr_head <<<"$repair_result"
            if [[ "$head_class" == changed && "$repair_pr" =~ ^[1-9][0-9]*$ ]] && [[ "$repair_state" != OPEN || "$repair_branch" != "$(unit_field "$unit" '.branch // empty')" || "$repair_pr_head" != "$delivered_head" ]]; then
              set_unit "$unit" "$(repair_pr_delivery_rejected_filter "$unit" "$repair_pr" "$repair_state" "$(unit_field "$unit" '.branch // empty')" "$repair_pr_head" "$delivered_head") $disposition_update"
            else
              repair_update="$(repair_run_filter "$unit" "$head_class" "$head_base" "$tk" "$lg" "$rep" "$delivered_head") $disposition_update"
              repair_hint_clear_filter='if (.repair_hint | type) == "string" then ((.repair_hint | split("\n") | map(select(startswith("缺少 author disposition 的 open finding ID：") | not)) | join("\n")) as $cleaned_hint | .repair_hint=(if $cleaned_hint=="" then null else $cleaned_hint end)) else . end'
              if [[ "$missing_open_ids" != '[]' ]]; then
                disposition_ids="$(jqf -r 'join("、")' <<<"$missing_open_ids")" || return 1
                disposition_note="缺少 author disposition 的 open finding ID：$disposition_ids。请为每个 ID 记录一条处置和一行理由后再交回复审。"
                disposition_note_json="$(js "$disposition_note")"
                set_unit "$unit" "$repair_update
                  | $repair_hint_clear_filter
                  | .stage=\"repair-pending\"
                  | .repair_hint=(if (.repair_hint | type)==\"string\" and .repair_hint!=\"\" then .repair_hint + \"\\n\" + $disposition_note_json else $disposition_note_json end)
                  | .author_dispositions_pending=true"
              else
                set_unit "$unit" "$repair_update
                  | $repair_hint_clear_filter
                  | .author_dispositions_pending=false"
              fi
            fi
          fi
          # f6 复查（#4482）：repair/self-fix 推的新 head 重新过尺寸准入；超线同样转 supervisor 拆分
          local recheck_dir recheck_branch
          recheck_dir="$(jqf -r '.workdir // empty' <<<"$w")"; recheck_branch="$(unit_field "$unit" '.branch // empty')"
          if [[ "$(unit_field "$unit" '.history[-1].stage // empty')" != repair-no-push && "$(unit_field "$unit" '.lane // "pr"')" != direct-main ]] && [[ "$(unit_field "$unit" '.pr // empty')" =~ ^[0-9]+$ ]]; then
            size_admission_recheck "$unit" "$recheck_dir" "$recheck_branch" "on $recheck_branch after repair" "${recheck_dir:+$(git -C "$recheck_dir" rev-parse -q --verify HEAD 2>/dev/null)}" || :
          fi
          # The report check runs before the breaker: a continuation fixing the report is part of this round, so the breaker waits for the next one.
          incident_report_pre_review "$w" "$report" "$rep" "$session_id" && { repair_breaker "$unit" "$rep" || :; } ;;
        land)
          local land_result land_verified_by land_head; land_result="$(head -1 "$rep")"
          land_head="$(jqf -r '.sha // empty' <<<"$w")"
          land_verified_by="$(unit_verification_stamp "$(harvest_unit_snapshot "$unit")" "$land_head" '[]')"
          case "$land_result" in
            LANDED-HEAD-MOVED*)
                     local landed_sha moved_head
                     read -r _ landed_sha moved_head <<<"$land_result"
                     set_unit "$unit" "$(hist land-head-moved "verified_by=$land_verified_by; $land_result") | .verified_by=$(js "$land_verified_by") | .land_sha=$(js "$landed_sha") | .approved_sha=null | .land_pr_head=$(js "$moved_head") | .stage=\"rereview-pending\""
                     echo "[$STAMP] fast-landed-with-new-head unit=$unit $land_result" >> "$A/alerts/events.md" ;;
            LANDED*)
                     set_unit "$unit" "$(hist landed "verified_by=$land_verified_by; $land_result") | .stage=\"landed\" | .verified_by=$(js "$land_verified_by") | .land_sha=$(js "${land_result#LANDED }")"
                     local land_issue; land_issue="$(unit_field "$unit" .issue)"
                     # M5（#4501）：验收块带 live-event 项的票不立即关票，转等待生产事件（live_event_watch）。
                     # 旧票的验收块要从 gh issue view 读（慢）：锁外取回（row 898），关票的 gh issue close 同样让锁。
                     if [[ -n "$land_issue" && -z "$(unit_field "$unit" .pr)" ]]; then
                       local land_stored="" land_collected=false
                       if [[ -z "$(unit_field "$unit" '.acceptance // empty')" ]]; then
                         if [[ -z "${HARVEST_LAND_ACCEPT[$hkey]+x}" ]]; then
                           harvest_slow_yield harvest_land_acceptance_collect "$land_issue" || return 1
                           harvest_row_revalidate "$w" || continue
                           HARVEST_LAND_ACCEPT["$hkey"]="$HARVEST_SLOW_RESULT"
                         fi
                         land_stored="${HARVEST_LAND_ACCEPT[$hkey]}" land_collected=true
                       fi
                       if [[ -z "$(unit_field "$unit" .pr)" ]] \
                         && landed_live_event_wait "$unit" "$land_issue" "${land_result#LANDED }" "$land_collected" "$land_stored"; then
                         harvest_slow_yield harvest_landed_issue_close "$land_issue" "${land_result#LANDED }" || return 1
                         harvest_row_revalidate "$w" || continue
                       fi
                     fi
                     echo "[$STAMP] fast-landed unit=$unit $land_result" >> "$A/alerts/merge.md" ;;
            *"not eligible"*)
              if [[ -z "$(unit_field "$unit" .pr)" ]]; then unit_to_pr_lane "$unit" "NEEDS-PR: $land_result"
              else set_unit "$unit" "$(hist land-refused "$land_result") | .lane=\"pr\" | .stage=\"ready-to-merge\""; fi ;;
            *"head moved"*) set_unit "$unit" "$(hist land-refused "$land_result") | .approved_sha=null | .stage=\"rereview-pending\"" ;;
            FAILED\ POST-LAND*)
              local landed_sha="${land_result##* }"
              if [[ "$landed_sha" =~ $SHA_RE ]]; then
                set_unit "$unit" "$(hist land-post-step-failed "verified_by=$land_verified_by; $land_result") | .verified_by=$(js "$land_verified_by") | .land_sha=$(js "$landed_sha") | .approved_sha=null"
              fi
              to_supervisor "$unit" "直落 main 已完成但 PR 后续处理失败：${land_result}。详情见 $SUP/${report}.land.log。"
              echo "[$STAMP] post-land follow-up failed unit=$unit $land_result" >> "$A/alerts/events.md"
              ;;
            *"push-failed"*|*"fetch"*|*"clone"*)
              # 传输类失败：同一批准 head 重试一次，再失败转人工
              current_unit="$(harvest_unit_snapshot "$unit")"
              if [[ "$(jqf -r '[.history // [] | .[] | select(.stage=="land-retry")] | length' <<<"$current_unit")" == 0 ]]; then
                set_unit "$unit" "$(hist land-retry "$land_result") | .stage=\"ready-to-merge\""
              else
                to_supervisor "$unit" "fast land failed twice: $land_result (log ${report}.land.log)"
              fi ;;
            *) # 冲突、预检失败、落地卡死：改动本身要修，交给 repair 并附落地日志
               set_unit "$unit" "$(hist land-failed "$land_result") | .approved_sha=null | .land_log=$(js "${report}.land.log") | .repair_hint=$(js "直落 main 失败：${land_result}。落地日志 $SUP/${report}.land.log；与 main 冲突就 merge origin/main 解决；检查失败或卡死就修复根因。") | .stage=\"repair-pending\"" ;;
          esac ;;
        implement|triage)
          harvest_implement_worker_result "$unit" "$wtype" "$rep" "$report" "$local_only"
          if [[ "$wtype" == implement && "$(unit_field "$unit" '.stage // empty')" == review-pending &&
            "$(jqf -r '.report // empty' <<<"$w")" == "$report" ]]; then
            local prompt_update
            prompt_update="$(unit_prompt_update "$(harvest_unit_snapshot "$unit")" "$w")"
            [[ "$prompt_update" == '.' ]] || set_unit "$unit" "$prompt_update"
          fi
          ;;
      esac
      fi
      [[ "$wtype" != implement || "$report_only_requeue_handled" == true ]] || incident_report_pre_review "$w" "$report" "$rep" "$session_id" || :
    else
      if [[ "$(jqf -r '.incident_report_resume // false' <<<"$w")" == true ]]; then
        report_resume_source="$(jqf -r '.incident_report_resume_source_report // empty' <<<"$w")"
        report_resume_stage="$(jqf -r '.incident_report_resume_pending_stage // empty' <<<"$w")"
        [[ "$report_resume_stage" == review-pending || "$report_resume_stage" == rereview-pending ]] || {
          case "$(jqf -r '.incident_report_resume_source_type // empty' <<<"$w")" in
            implement) report_resume_stage=review-pending ;;
            repair) report_resume_stage=rereview-pending ;;
          esac
        }
        [[ -n "$report_resume_source" ]] && set_unit "$unit" ".implementation_report=$(js "$report_resume_source")"
        set_unit "$unit" ".stage=$(js "$report_resume_stage")$(report_self_check_resume_filter "$w")"
        say "incident report resume produced no report unit=$unit; sending to review with the existing report"
        harvest_scope_stop "$w"
        workers_update --argjson accounting "$accounting" --arg finished "$STAMP" \
          --argjson pid "$pid" --arg unit "$unit" \
          '(.workers[] |= (if .pid==$pid and .unit==$unit and .harvested != true then (. += $accounting | .harvested=true | .finished_at=$finished) else . end))'
        continue
      fi
      limit_hit="$(harvest_blob_field "$hcollected" limit_hit)"
      rm -f -- "$rep.partial"
      [[ -n "$limit_hit" ]] || limit_hit="$(jqf -r '.limit // empty' <<<"$stream")"
      if [[ -n "$limit_hit" ]]; then
        # 提供方上限：冷却该提供方，不计入无产出、不算失败回合；单元留在原 stage 由孤儿自愈回到 pending。
        local worker_provider
        worker_provider="$(jqf -r '.provider // empty' <<<"$w")"
        [[ -n "$worker_provider" ]] || worker_provider="$(provider_of "$(jqf -r '.model // ""' <<<"$w")")"
        start_cooldown "$worker_provider" "$limit_hit (unit=$unit)"
        # The scheduler does not load lib.sh, so note_provider_quota_exhausted (locks, env faults) is unavailable here: write the hold directly.
        [[ "$worker_provider" != claude ]] || provider_quota_write_until claude "$((NOW_EPOCH + 1800))" || :
        set_unit "$unit" "$(hist worker-provider-limit "$limit_hit")"
        harvest_scope_stop "$w"
        workers_update --argjson accounting "$accounting" --arg finished "$STAMP" --argjson pid "$pid" --arg unit "$unit" '(.workers[] |= (if .pid==$pid and .unit==$unit and .harvested != true then (. += $accounting | .harvested=true | .finished_at=$finished) else . end))'
        continue
      fi
      handle_worker_no_output "$w" "$unit" "$wtype" "$lg" "$pid" "$(jqf -r 'if (.pr_head // "") != "" then .pr_head else .sha // "" end' <<<"$w")"
    fi
    harvest_scope_stop "$w"
    workers_update --argjson accounting "$accounting" --arg finished "$STAMP" --argjson pid "$pid" --arg unit "$unit" '(.workers[] |= (if .pid==$pid and .unit==$unit and .harvested != true then (. += $accounting | .harvested=true | .finished_at=$finished) else . end))'
  done < <(if [[ -n "$worker_snapshot" ]]; then printf '%s\n' "$worker_snapshot"; else jqf -c '.workers[]' "$WORKERS"; fi)
  scheduler_lock_yield_between_units || return 1
}

harvest_worker_alive() { # worker JSON; group survives its leader, and zombies cannot write reports
  local w="$1" pid pgid expected current state processes
  pid="$(jqf -r '.pid // empty' <<<"$w")"
  pgid="$(jqf -r '.process_group // empty' <<<"$w")"
  expected="$(jqf -r '.pid_start // empty' <<<"$w")"
  if [[ "$expected" =~ ^[0-9]+$ ]]; then
    current="$(coord_process_start_ticks "$pid" 2>/dev/null || true)"
    state="$(ps -o stat= -p "$pid" 2>/dev/null | tr -d ' ')"
    [[ "$current" == "$expected" && -n "$state" && "$state" != Z* ]] && return 0
    # A reused leader PID must not make an unrelated group look like this worker.
    [[ -z "$current" || "$current" == "$expected" ]] || return 1
  fi
  if [[ "$pgid" =~ ^[1-9][0-9]*$ ]]; then
    processes="$(ps -eo pgid=,stat=)" || return 0
    awk -v pgid="$pgid" '$1 == pgid && $2 !~ /^Z/ { found=1 } END { exit !found }' <<<"$processes"
  else
    alive "$pid"
  fi
}

# ---------- 1b. 孤儿自愈：worker stage 无未收割 worker 记录时回对应 pending ----------
# 只看记录、不看进程：worker 在 harvest_workers 判活之后、本阶段之前退出（中间隔几十秒），按进程判会再派一个，
# 下一拍又收割原报告，同一单元两条评审/修复链并行（pr-2350 01:30、热修 pr-3588 02:44）。死了未收割的记录交给下一拍收割。
recover_orphans_file_stamp() {
  stat -c '%d:%i:%y:%s' -- "$1" 2>/dev/null || printf 'missing'
}
recover_orphans_reports_stamp() {
  find "$SUP" -maxdepth 1 -type f -printf '%D:%i:%T@:%C@:%s:%f\n' 2>/dev/null | LC_ALL=C sort | cksum
}
recover_orphans_workers_load() {
  local worker_units worker_unit
  declare -gA RECOVER_ORPHANS_ACTIVE_WORKERS=()
  RECOVER_ORPHANS_WORKER_STAMP="$(recover_orphans_file_stamp "$WORKERS")"
  RECOVER_ORPHANS_WORKER_UNITS_VALID=true
  RECOVER_ORPHANS_WORKERS_LOADED=true
  if worker_units="$(jqf -r '.workers[] | select(.harvested != true and (.unit | type) == "string") | .unit' "$WORKERS" 2>/dev/null)"; then
    while IFS= read -r worker_unit; do [[ -z "$worker_unit" ]] || RECOVER_ORPHANS_ACTIVE_WORKERS["$worker_unit"]=1; done <<<"$worker_units"
  else
    RECOVER_ORPHANS_WORKER_UNITS_VALID=false
  fi
}
recover_orphans_workers_refresh() {
  local current_worker_stamp
  current_worker_stamp="$(recover_orphans_file_stamp "$WORKERS")"
  [[ "$current_worker_stamp" == "${RECOVER_ORPHANS_WORKER_STAMP:-}" ]] || recover_orphans_workers_load
}
recover_orphans_helper_inputs() {
  local census="$A/.tick-prs-census.json" epoch='' census_state=missing now
  if [[ -r "$census" ]]; then
    IFS= read -r epoch < "$census" || epoch=''
    if [[ "$epoch" =~ ^[0-9]+$ ]]; then
      now="$(date +%s)"
      if (( now - epoch < 60 )); then census_state=fresh; else census_state=stale; fi
    else
      census_state=invalid
    fi
  fi
  printf '%s\n' \
    "$(recover_orphans_file_stamp "$UNITS")" \
    "$(recover_orphans_file_stamp "$WORKERS")" \
    "$(recover_orphans_file_stamp "$SUP")" \
    "$(recover_orphans_reports_stamp)" \
    "$(recover_orphans_file_stamp "$A/.tick-prs-census.json")" \
    "$(recover_orphans_file_stamp "$A/config.json")" \
    "$(recover_orphans_file_stamp "$HERE/scheduler.d/harvest-workers.sh")" \
    "$(recover_orphans_file_stamp "$HERE/scheduler.d/size-admission.sh")" \
    "$(recover_orphans_file_stamp "$HERE/scheduler.d/tick-census.sh")" \
    "$(recover_orphans_file_stamp "$HERE/scheduler.d/review-rules.sh")" \
    "$(recover_orphans_file_stamp "$HERE/scheduler.d/ci-status.sh")" \
    "$(recover_orphans_file_stamp "$HERE/scheduler.d/orphan-prs.sh")" \
    "$(recover_orphans_file_stamp "$HERE/scheduler.sh")" \
    "$census_state"
}
recover_orphans() {
  local id st held rc=0 rows helper_inputs helper_cache helper_tmp current_stage update
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]] && ! harvest_station_active; then acquire_scheduler_lock_wait || return 1; recover_orphans || rc=$?; release_scheduler_lock; return "$rc"; fi
  recover_orphans_workers_load
  helper_cache="$A/.recover-orphans-helpers"
  helper_inputs="$(recover_orphans_helper_inputs)"
  PR_ADOPT_HELD_EXTERNAL_INPUT=false
  PR_ADOPT_HELD_CENSUS_USABLE=false
  if [[ "$helper_inputs" != "$(cat "$helper_cache" 2>/dev/null || true)" || "${RECOVER_ORPHANS_HELPERS_UNCACHEABLE:-false}" == true ]]; then
    pr_adopt_held_units || return 1
    report_gate_stale_recover
    if [[ "${RECOVER_ORPHANS_HELPERS_UNCACHEABLE:-false}" != true && "$PR_ADOPT_HELD_EXTERNAL_INPUT" != true && "$PR_ADOPT_HELD_CENSUS_USABLE" == true ]]; then
      helper_tmp="$(mktemp "$helper_cache.XXXXXX" 2>/dev/null || true)"
      if [[ -n "$helper_tmp" ]]; then
        if printf '%s\n' "$helper_inputs" > "$helper_tmp" && mv -f -- "$helper_tmp" "$helper_cache"; then :; else rm -f -- "$helper_tmp"; fi
      fi
    fi
  fi
  rows="$(jqf -r '.units[] | select(.stage=="review" or .stage=="rereview" or .stage=="repair" or .stage=="implement") | "\(.id) \(.stage) \(if .pr_open_held.report then "held" else "-" end)"' "$UNITS" 2>/dev/null)" || rows=''
  while read -r id st held; do
    [[ -z "$id" ]] && continue
    scheduler_lock_yield_between_units || return 1
    if harvest_station_active; then
      harvest_station_cas_begin "$id" || continue
      current_stage="$(jqf -r '.stage // empty' <<<"$HARVEST_CAS_UNIT_SNAPSHOT")"
      [[ "$current_stage" == "$st" ]] || { harvest_station_cas_end; continue; }
      held="$(jqf -r 'if .pr_open_held.report then "held" else "-" end' <<<"$HARVEST_CAS_UNIT_SNAPSHOT")"
    elif [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true && "$(unit_field "$id" '.stage // empty')" != "$st" ]]; then continue
    fi
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]]; then recover_orphans_workers_refresh; fi
    if [[ "$RECOVER_ORPHANS_WORKER_UNITS_VALID" == true && -z "${RECOVER_ORPHANS_ACTIVE_WORKERS[$id]:-}" ]]; then
      if [[ "$st" == implement && "$held" == held ]]; then
        harvest_station_cas_end
        if [[ "${PR_OPEN_REFUSED_THIS_TICK:-false}" != true ]]; then pr_open_retry "$id" || return 1; recover_orphans_workers_refresh; fi
        continue
      fi
      if [[ "$(unit_field "$id" '.self_fix_active // false')" == true ]]; then
        update='.self_fix_active=false | .self_fix_pending=false | .stage=.self_check_return_stage'
      else
        update=".stage=\"${st}-pending\""
      fi
      harvest_station_cas_update "$id" "$update" || { rc=$?; harvest_station_cas_end; [[ "$rc" == 2 ]] && continue; return "$rc"; }
      say "orphan-recover unit=$id ${st} -> ${st}-pending"
    fi
    harvest_station_cas_end
  done <<<"$rows"
  scheduler_lock_yield_between_units || return 1
}

stuck_worker_progress_fp() { # worker-json → "<log字节>|<HEAD>|<工作区内容指纹>"
  local wd lg size head dirty path
  wd="$(jqf -r '.workdir // ""' <<<"$1")"; lg="$SUP/$(jqf -r .log <<<"$1")"
  size="$(stat -c %s "$lg" 2>/dev/null || echo 0)"
  if { [[ -d "$wd/.git" ]] || [[ -f "$wd/.git" ]]; }; then
    head="$(git -C "$wd" rev-parse HEAD 2>/dev/null || echo none)"
    dirty="$(
      {
        git -C "$wd" diff --binary HEAD -- 2>/dev/null || true
        while IFS= read -r -d '' path; do
          printf '\0%s\0' "$path"
          git -C "$wd" diff --no-index --binary /dev/null "$path" 2>/dev/null || true
        done < <(git -C "$wd" ls-files --others --exclude-standard -z 2>/dev/null)
      } | cksum | awk '{print $1 ":" $2}'
    )"
  else
    head=nogit; dirty=nogit
  fi
  printf '%s|%s|%s' "$size" "$head" "$dirty"
}
zcode_turn_failed_hung() { # log path: last non-empty line is ZCode's turn error and the log has been quiet for ZCODE_TURN_FAILED_QUIET_SECONDS
  local mt
  mt="$(stat -c %Y -- "$1" 2>/dev/null)" || return 1
  (( NOW_EPOCH - mt >= ZCODE_TURN_FAILED_QUIET_SECONDS )) || return 1
  [[ "$(tail -n 20 -- "$1" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 1)" =~ ^[[:space:]]*Error:\ Turn\ execution\ failed ]]
}
stuck_worker_stop() { # pid [recorded process group]
  local pid="$1" pgid="${2:-}"
  [[ "$pgid" =~ ^[1-9][0-9]*$ ]] || pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
  if [[ "$pgid" == "$pid" ]]; then
    kill -TERM -- "-$pid" 2>/dev/null || true
    for _ in {1..10}; do
      kill -0 -- "-$pid" 2>/dev/null || return 0
      sleep 0.1
    done
    kill -KILL -- "-$pid" 2>/dev/null || true
  else
    kill -TERM "$pid" 2>/dev/null || true
    for _ in {1..10}; do
      alive "$pid" || return 0
      sleep 0.1
    done
    kill -KILL "$pid" 2>/dev/null || true
  fi
}
coord_scheduler_live_worker() { # unit issue -> true if an unharvested worker for this ticket is still alive
  local unit="$1" issue="${2:-}" worker worker_unit worker_issue pid expected_start current_start
  while IFS= read -r worker; do
    worker_unit="$(jqf -r '.unit // empty' <<<"$worker")"
    worker_issue="$(jqf -r '.issue // empty' <<<"$worker")"
    if [[ -z "$worker_issue" && -n "$issue" ]]; then worker_issue="$(unit_field "$worker_unit" '.issue // empty')"; fi
    [[ "$worker_unit" == "$unit" || ( -n "$issue" && "$worker_issue" == "$issue" ) ]] || continue
    harvest_worker_in_grace "$worker" && return 0
    pid="$(jqf -r '.pid // empty' <<<"$worker")"
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    expected_start="$(jqf -r '.pid_start // empty' <<<"$worker")"
    if [[ "$expected_start" =~ ^[0-9]+$ && -z "$(jqf -r '.process_group // empty' <<<"$worker")" ]]; then
      current_start="$(coord_process_start_ticks "$pid" 2>/dev/null || true)"
      [[ "$current_start" == "$expected_start" ]] || continue
    fi
    harvest_worker_alive "$worker" && return 0
  done < <(jqf -cr '.workers[] | select(.harvested != true and .lease_expired != true)' "$WORKERS")
  return 1
}

harvest_worker_in_grace() {
  local after
  after="$(jqf -r '.no_output_check_after // 0' <<<"$1")"
  [[ "$after" =~ ^[0-9]+$ ]] && (( after > NOW_EPOCH ))
}

coord_expiry_with_ledger_lock() {
  local own_lock=false rc=0
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]] && declare -F acquire_scheduler_lock >/dev/null; then
    acquire_scheduler_lock || return 1
    own_lock=true
  fi
  "$@" || rc=$?
  if [[ "$own_lock" == true ]]; then release_scheduler_lock || rc=1; fi
  return "$rc"
}
coord_expiry_commit() {
  local owner="$1" unit="$2" type="$3" update_worker="$4"
  if [[ "$update_worker" == true ]]; then
    workers_update --arg owner "$owner" '(.workers[] |= (if .claim_owner==$owner and .harvested!=true then .lease_expired=true else . end))' || return 1
  fi
  if [[ "$type" == implement || "$type" == repair ]]; then
    [[ -n "$unit" ]] || return 1
    [[ -z "$(unit_field "$unit" .id)" ]] || set_unit "$unit" '.footprint=[]' || return 1
  fi
}
coord_on_expire() { # claim JSON; called under that ticket's claim lock
  local claim="$1" owner unit type worker pid expected_start current_start pgid
  [[ "$(jqf -r '.owner_kind // empty' <<<"$claim")" == scheduler-worker ]] || return 0
  owner="$(jqf -r '.owner // empty' <<<"$claim")"
  unit="$(jqf -r '.unit // empty' <<<"$claim")"
  type="$(jqf -r '.stage // empty' <<<"$claim")"
  worker="$(jqf -c --arg owner "$owner" '[.workers[] | select(.claim_owner==$owner and .harvested!=true)][0] // empty' "$WORKERS")" || return 1
  if [[ -n "$worker" ]]; then
    pid="$(jqf -r '.pid // empty' <<<"$worker")"
    if [[ "$(jqf -r '.process_group // empty' <<<"$worker")" == "" && "$(jqf -r '.provider // empty' <<<"$worker")" =~ ^(zcode|claude)$ ]]; then
      if harvest_worker_alive "$worker"; then
        say "claim expiry cannot stop untracked backend owner=$owner pid=$pid; retaining claim"
        return 1
      fi
      if [[ "$(jqf -r '.no_output_check_after // 0' <<<"$worker")" == 0 ]]; then
        coord_expiry_with_ledger_lock workers_update --arg owner "$owner" --argjson after "$((NOW_EPOCH + 300))" \
          '(.workers[] | select(.claim_owner==$owner and .harvested != true) | .no_output_check_after)=$after' || return 1
        say "claim expiry awaiting worker recheck owner=$owner pid=$pid; retaining claim"
        return 1
      fi
    fi
  else
    pid="$(jqf -r '.pid // empty' <<<"$claim")" || return 1
  fi
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || { [[ -z "$worker$pid" ]] && unit_has_no_worker "$unit" "$owner"; } || { say "claim expiry cannot find worker pid owner=$owner; retaining claim"; return 1; }
  expected_start="$(jqf -r '.pid_start // empty' <<<"$claim")"
  [[ "$expected_start" =~ ^[0-9]+$ ]] || expected_start="$(jqf -r '.pid_start // empty' <<<"$worker")"
  if [[ -n "$worker" ]]; then
    if harvest_worker_in_grace "$worker"; then
      say "claim expiry awaiting worker recheck owner=$owner pid=$pid; retaining claim"
      return 1
    fi
    current_start="$(coord_process_start_ticks "$pid" 2>/dev/null || true)"
    if [[ "$current_start" != "$expected_start" ]] && harvest_worker_alive "$worker"; then
      say "claim expiry backend still alive owner=$owner pid=$pid; retaining claim"
      return 1
    fi
  fi
  if [[ "$expected_start" =~ ^[0-9]+$ ]]; then
    current_start="$(coord_process_start_ticks "$pid" 2>/dev/null || true)"
    if [[ -n "$current_start" && "$current_start" == "$expected_start" ]]; then
      pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
      stuck_worker_stop "$pid" || return 1
      current_start="$(coord_process_start_ticks "$pid" 2>/dev/null || true)"
      [[ "$current_start" != "$expected_start" ]] \
        || { say "claim expiry worker still alive owner=$owner pid=$pid; retaining claim"; return 1; }
      if [[ "$pgid" == "$pid" ]] && kill -0 -- "-$pid" 2>/dev/null; then
        say "claim expiry process group still alive owner=$owner pid=$pid; retaining claim"
        return 1
      fi
    elif [[ -n "$current_start" ]]; then
      say "claim expiry pid was reused owner=$owner pid=$pid; did not stop the new process"
    elif kill -0 "$pid" 2>/dev/null; then
      say "claim expiry cannot verify worker process identity owner=$owner pid=$pid; retaining claim"
      return 1
    fi
  elif kill -0 "$pid" 2>/dev/null; then
    say "claim expiry lacks worker start identity owner=$owner pid=$pid; retaining claim"
    return 1
  fi
  local update_worker=false
  [[ -z "$worker" ]] || update_worker=true
  coord_expiry_with_ledger_lock coord_expiry_commit "$owner" "$unit" "$type" "$update_worker" || return 1
  if [[ "$type" == implement || "$type" == repair ]]; then
    TICK_ACTIVE_FOOTPRINTS_VALID=false
    unset 'TICK_FOOTPRINT_CACHE[$unit]' 'TICK_CHECK_SCOPE_SOURCE[$unit]' 'TICK_CHECK_SCOPE[$unit]'
  fi
  LIVE_WORKER_CACHE_UNTIL=0
  say "claim expired unit=$unit type=$type footprint=$([[ "$type" == implement || "$type" == repair ]] && echo released || echo none)"
}

coord_reconcile_scheduler_workers() { # snapshot workers; check processes unlocked; mutate claims under a short ledger lock
  local worker key owner unit pid harvested expired workers_snapshot unknown=0 rc; RECONCILE_SETTLED=()
  SCHEDULER_LOCK_YIELDED=false
  if coord_remote_enabled; then
    coord_remote_scheduler_call coord_scheduler coord_reconcile_scheduler_workers_snapshot || return 1
  else
    coord_with_scheduler_lock coord_reconcile_scheduler_workers_snapshot || return 1
  fi
  while IFS= read -r worker; do
    key="$(jqf -r '.claim_key // empty' <<<"$worker")"
    owner="$(jqf -r '.claim_owner // empty' <<<"$worker")"
    [[ -n "$key" && -n "$owner" ]] || continue
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]]; then
      worker="$(jqf -c --arg key "$key" --arg owner "$owner" \
        '[.workers[] | select(.claim_key==$key and .claim_owner==$owner and .claim_released!=true
          and (.harvested==true or .lease_expired!=true))][0] // empty' "$WORKERS")"
      [[ -n "$worker" ]] || continue
    fi
    key="$(jqf -r '.claim_key // empty' <<<"$worker")"
    owner="$(jqf -r '.claim_owner // empty' <<<"$worker")"
    unit="$(jqf -r '.unit // empty' <<<"$worker")"
    harvested="$(jqf -r '.harvested // false' <<<"$worker")"
    expired="$(jqf -r '.lease_expired // false' <<<"$worker")"
    if [[ "$harvested" == true ]]; then
      if coord_remote_enabled; then
        coord_remote_scheduler_call coord_scheduler coord_reconcile_scheduler_worker_remote "$worker" release || { rc=$?; (( rc == 3 )) && { unknown=1; say "claim reconciliation deferred unit=$unit"; }; }
      else
        coord_with_scheduler_lock coord_reconcile_scheduler_worker_locked "$worker" release || { rc=$?; (( rc == 3 )) && { unknown=1; say "claim reconciliation deferred unit=$unit"; }; }
      fi
    elif [[ "$expired" != true ]]; then
      pid="$(jqf -r '.pid // empty' <<<"$worker")"
      if [[ "$pid" =~ ^[0-9]+$ ]] && { harvest_worker_alive "$worker" || harvest_worker_in_grace "$worker"; }; then
        if coord_remote_enabled; then
          coord_remote_scheduler_call coord_scheduler coord_reconcile_scheduler_worker_remote "$worker" renew || { rc=$?; (( rc == 3 )) && { unknown=1; say "claim reconciliation deferred unit=$unit"; }; }
        else
          coord_with_scheduler_lock coord_reconcile_scheduler_worker_locked "$worker" renew || { rc=$?; (( rc == 3 )) && { unknown=1; say "claim reconciliation deferred unit=$unit"; }; }
        fi
      fi
    fi
  done <<<"$workers_snapshot"; coord_mark_settled_claims || :
  scheduler_lock_yield_between_units || return 1
  (( unknown == 0 ))
}
coord_reconcile_scheduler_workers_snapshot() {
  workers_snapshot="$(jqf -c '.workers[] | select(.claim_key and .claim_owner and .claim_released != true and (.harvested == true or .lease_expired != true))' "$WORKERS")"
}
source "$(dirname -- "${BASH_SOURCE[0]}")/stuck-workers.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/harvest-collect.sh"
