declare -F hand_priority_state_file >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/../../dispatch-load-guard.sh"
declare -F ticket_stage_is_label >/dev/null 2>&1 || source "${SCHEDULER_SCOPE_LIB_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d" && pwd -P)}/issue-state.sh"

recover_orphan_landing() { # landing 无活 land worker（被杀/重启）→ 回 ready-to-merge 重试
  local id wp has_live
  for id in $(jqf -r '.units[] | select(.stage=="landing") | .id' "$UNITS"); do
    scheduler_lock_yield_between_units || return 1
    [[ "${SCHEDULER_LOCK_YIELDED:-false}" != true || "$(unit_field "$id" '.stage // empty')" == landing ]] || continue
    has_live=false
    for wp in $(jqf -r --arg u "$id" '.workers[] | select(.unit==$u and .harvested != true) | .pid' "$WORKERS"); do
      alive "$wp" && has_live=true && break
    done
    [[ "$has_live" == true ]] || { set_unit "$id" "$(hist orphan-recover 'landing worker missing; retry merge') | .stage=\"ready-to-merge\""; say "orphan-recover unit=$id landing -> ready-to-merge"; }
  done
  scheduler_lock_yield_between_units || return 1
}

# 失败回合数：只数返工/阻断/回退/无产出，不数正常推进（批准、合并不算）。
loop_rounds() { # 只数最近一次 supervisor 裁决（requeue/approve）或仲裁之后的失败回合（裁决后重新给满额度）
  # supervisor-approve 以前不算：issue-3560 获批后 CI 测试红转 repair，旧的 5 轮被重算，没修就直接转人工（05:13）。
  jqf -r '(.history // []) as $h | ([$h | to_entries[] | select(.value.stage | IN("supervisor-requeue","supervisor-approve","supervisor-cap-budget-refill","arbiter-review")) | .key] | max // -1) as $i | [$h[($i + 1):][] | select(.stage=="review-request-changes" or .stage=="review-block" or .stage=="merge-reverted" or .stage=="worker-no-output")] | length' <<<"$1"
}

# 止损预算（#4363）：自最近一次裁决（supervisor requeue/approve 或顾问裁决）起，
# 已花费的 implement/repair 轮数（每个有效 write-start 一轮）与第一轮至今的墙钟。经记录确认的空发现、同 head 无推送修复和测试 shim 拒绝不计轮；
# 裁决重置预算，让既有顾问收敛通道完整跑完；没有任何裁决拦得住的单元才止损转 supervisor。
# 预算内输出空；超轮数输出 "rounds N of B"，超墙钟输出 "wall Xmin of Ymin after N rounds"。
effective_write_starts_since_ruling() { # unit-json ruling-stages-json → billable starts, excluding empty no-ops and shim refusals
  jqf -c --argjson ruling_stages "$2" '
    def empty_findings_noop($index; $history; $records):
      ([$history | to_entries[]
        | select(.key < $index and ((.value.stage // "") | if type == "string" then startswith("review-") else false end))] | last // null) as $review
      | if $review == null or $review.value.stage != "review-request-changes" then false
        else
          ([$history | to_entries[]
            | select(.key <= $review.key and .value.stage == "review-request-changes")] | length) as $round
          | ([$records[] | select(.round == $round)] | last // null) as $findings
          | ([$history | to_entries[] | select(.key > $index and .value.stage == "repair-no-push")] | first // null) as $no_push
          | ([$history | to_entries[] | select(.key > $index and .value.stage == "write-start")] | first // null) as $next_write
          | (if $no_push == null then ""
             else try ($no_push.value.result | capture("^head (?<sha>[0-9a-f]{40}) unchanged after repair$").sha) catch ""
             end) as $same_head
          | $findings != null and $findings.block == "ok"
            and ($findings.findings | type) == "array" and ($findings.findings | length) == 0
            and ($findings.all_findings | type) == "array" and ($findings.all_findings | length) == 0
            and $same_head != "" and $review.value.result == $same_head
            and ($next_write == null or $no_push.key < $next_write.key)
        end;
    (.history // []) as $history
    | (.review_findings // []) as $records
    | ([$history | to_entries[]
        | select(.value.stage as $stage | ($ruling_stages | index($stage)) != null)
        | .key] | max // -1) as $ruling
    | [$history | to_entries[]
      | select(.key > $ruling and .value.stage == "write-start" and .value.worker_guard_refused != true)
      | select(.value.work_type != "repair" or (empty_findings_noop(.key; $history; $records) | not))
      | .value]
  ' <<<"$1"
}

ticket_budget_reason() { # unit-json
  # An approval or ci-ready also starts the round count over (repair after approval gets its own rounds); the wall still resets on rulings only.
  local rounds ruling_stages='["supervisor-requeue","supervisor-approve","supervisor-cap-budget-refill","advisor-ruling"]'
  local round_stages='["supervisor-requeue","supervisor-approve","supervisor-cap-budget-refill","advisor-ruling","review-approve","ci-ready"]'
  rounds="$(effective_write_starts_since_ruling "$1" "$round_stages")" || return 1
  # The wall counts time a worker held the unit: 2295 read 1688min after 1 round, nearly all of it queue.
  jqf -r --argjson rounds "$rounds" --argjson ruling_stages "$ruling_stages" --arg prefix "$STOP_LOSS_FRESH_PREFIX" --argjson round_budget "$TICKET_ROUND_BUDGET" --argjson wall_budget "$TICKET_WALL_BUDGET_SECONDS" --argjson now "$NOW_EPOCH" '
    def epoch: sub("\\.[0-9]+"; "") | fromdateiso8601;
    def sched_fresh: .stage == "supervisor-requeue" and ((.result // "") | startswith($prefix));
    def test_red: .stage | IN("ci-test-red", "ci-red", "self-check-red");
    (.history // []) as $h
    | ([$h | to_entries[] | select(.value.stage | IN($ruling_stages[])) | .key] | max // -1) as $ruling
    # Per-class counts ignore scheduler fresh-signal requeues, which otherwise restart the total write budget.
    | ([$h | to_entries[] | select((.value.stage as $stage | ($ruling_stages | index($stage)) != null) and (.value | sched_fresh | not)) | .key] | max // -1) as $class_ruling
    | $h[($class_ruling + 1):] as $class_window
    | ([$class_window[] | select(.stage == "merge-conflict")] | length) as $conflicts
    | ([$class_window[] | select(test_red)] | length) as $test_reds
    | (reduce ($h[($ruling + 1):][] | select(.at != null)) as $e ({open: null, next_row: null, secs: 0};
        ($e.at | epoch) as $t
        | if $e.stage == "write-start" or $e.stage == "write-end" then
            # A write with no end stopped at the first row after it: the worker expired and the gap to the next start is queue.
            (if .open != null then .secs += ([(if $e.stage == "write-end" then $t else .next_row // $t end) - .open, 0] | max) else . end)
            | .open = (if $e.stage == "write-start" then $t else null end) | .next_row = null
          elif .open != null then .next_row //= $t
          else . end)) as $work
    | ($work.secs + (if $work.open == null then 0
        elif (.stage // "" | IN("implement", "repair")) then [$now - $work.open, 0] | max
        elif $work.next_row != null then [$work.next_row - $work.open, 0] | max
        else 0 end)) as $worker_secs
    | if $conflicts >= $round_budget then "merge-conflict rounds \($conflicts) of \($round_budget)"
      elif $test_reds >= $round_budget then "test-red rounds \($test_reds) of \($round_budget)"
      elif ($rounds | length) >= $round_budget
      then "rounds \($rounds | length) of \($round_budget)"
      else select($worker_secs > $wall_budget)
        | "wall \(($worker_secs / 60) | floor)min of \(($wall_budget / 60) | floor)min after \($rounds | length) rounds"
      end' <<<"$1" 2>/dev/null
}

# 同一失败重复（行 90：24h 内 37 次 stop-loss 转 arbiter，前面是同一个 self-check-red/ci-test-red 的，requeue 交付 0 of 4）：
# 自最近一次裁决（与 ticket_budget_reason 同一组 ruling 阶段）起，单元最前面的事件是红（ci-test-red/ci-red/self-check-red），
# 且它的 (阶段, 规整后的 result) 与更早一轮的红相同。规整同 ~/.zenoforge/state/work/90/v2.py：长十六进制串和数字都换成 N。
# The scheduler's own fresh-signal requeue (stop_loss_fresh_requeue) is not a ruling here: the window runs on across it, so the same signal
# coming back after that requeue is a repeat. A merge conflict or a review request-changes repeats when the requeue named it.
STOP_LOSS_FRESH_PREFIX='scheduler fresh-signal requeue: '
STOP_LOSS_FRESH_METRIC=supervisor.fresh_requeue_delivery_24h
STOP_LOSS_WINDOW_JQ='
    def sched: .stage == "supervisor-requeue" and ((.result // "") | startswith($prefix));
    def norm: tostring | gsub("\\b(?=[0-9a-f]*[0-9])[0-9a-f]{7,40}\\b"; "N") | gsub("[0-9]+"; "N") | gsub("\\s+"; " ");
    def red: .stage | IN("ci-test-red", "ci-red", "self-check-red");
    (.history // []) as $h
    | ([$h | to_entries[] | select((.value.stage | IN("supervisor-requeue", "supervisor-approve", "supervisor-cap-budget-refill", "advisor-ruling")) and (.value | sched | not)) | .key] | max // -1) as $ruling
    | $h[($ruling + 1):] as $w
    | ([$w[] | select(.stage | IN("ci-test-red", "ci-red", "self-check-red", "merge-conflict", "review-request-changes", "review-block", "review-approve", "ci-ready",
        "repair-no-push", "worker-no-output", "implement-no-push", "implement-no-changes", "size-recut"))] | last // null) as $front
    | ([$w[] | select(red) | [.stage, (.result | norm), (.result // "" | tostring | gsub("\\s+"; " "))]]) as $reds'
stop_loss_failure_round_reason() { # unit-json → repeated conflict or test-red count at the configured round bound
  jqf -er --arg prefix "$STOP_LOSS_FRESH_PREFIX" --argjson bound "$TICKET_ROUND_BUDGET" "$STOP_LOSS_WINDOW_JQ"'
    | ([$w[] | select(.stage == "merge-conflict")] | length) as $conflicts
    | ([$w[] | select(red)] | length) as $test_reds
    | if $conflicts >= $bound then "merge-conflict rounds \($conflicts) of \($bound)"
      elif $test_reds >= $bound then "test-red rounds \($test_reds) of \($bound)"
      else empty end' <<<"$1" 2>/dev/null
}

stop_loss_same_failure() { # unit-json → repeated check label or conflict/test-red class at its bound; rc 1 otherwise
  local failure_rounds
  if failure_rounds="$(stop_loss_failure_round_reason "$1")"; then
    printf '%s\n' "$failure_rounds"
    return 0
  fi
  jqf -er --arg prefix "$STOP_LOSS_FRESH_PREFIX" "$STOP_LOSS_WINDOW_JQ"'
    | select($front != null and (if $front | red then ($reds[-1]) as $c | $reds[:-1] | any(.[0] == $c[0] and .[1] == $c[1])
        else ($front.stage | IN("merge-conflict", "review-request-changes")) and any($w[] | select(sched); (.result | ltrimstr($prefix)) == $front.stage) end))
    | if $front | red then $reds[-1][2] else $front.stage end' <<<"$1" 2>/dev/null
}

stop_loss_self_check_environment_class() {
  local red reason result class
  red="$(jqf -c '[(.history // [])[] | select(.stage == "self-check-red" or .stage == "self-check-pass")] | last // empty' <<<"$1")" || return 1
  [[ -n "$red" ]] || return 1
  [[ "$(jqf -r '.stage' <<<"$red")" == self-check-red ]] || return 1
  reason="$(jqf -r '.reason // empty' <<<"$red")" || return 1
  class="$(self_check_environment_class "$reason" 2>/dev/null || true)"
  [[ -z "$class" ]] || { printf '%s\n' "$class"; return 0; }
  result="$(jqf -r '.result // empty' <<<"$red")" || return 1
  [[ "$result" == "$SUP"/self-check-*.log && -r "$result" ]] || return 1
  class="$(self_check_failure_class "$result")" || return 1
  class="$(self_check_environment_class "$class")" || return 1
  printf '%s\n' "$class"
}

stop_loss_environment_fix_named() {
  local failure="$1" guidance action subject
  guidance="$(tr '[:upper:]' '[:lower:]' <<<"$2")"
  action='(fix|repair|install|reinstall|upgrade|replace|configure|restore|provide|create|recreate|provision|add|generate|write|attach|start|serve|supply|enable|unblock|set up|make .{0,20} available)'
  case "$failure" in
    "target missing") subject='target' ;;
    "browser unavailable") subject='(browser|playwright|chromium|chrome)' ;;
    "proof environment unavailable") subject='(proof|environment|browser|runner)' ;;
    "implementation report unavailable") subject='(implementation report|report)' ;;
    *) return 1 ;;
  esac
  [[ "$guidance" =~ $subject && "$guidance" =~ $action ]]
}

stop_loss_environment_hold() {
  local id="$1" from="$2" unit="$3" class="$4" pr head failed_sha condition engine_pin engine_pin_patch
  [[ "$from" != supervisor-review && "$from" != parked ]] || from=repair-pending
  engine_pin="$(bash "$(dirname -- "${BASH_SOURCE[0]}")/../../engine-pin.sh" current 2>/dev/null || true)"
  [[ "$engine_pin" =~ $SHA_RE ]] || engine_pin=""
  if [[ -n "$engine_pin" ]]; then engine_pin_patch=" | .stop_loss_environment_pin=$(js "$engine_pin")"
  else engine_pin_patch=' | del(.stop_loss_environment_pin)'; fi
  pr="$(jqf -r '.pr // empty' <<<"$unit")"
  failed_sha="$(jqf -r '.self_check_sha // empty' <<<"$unit")"
  if [[ "$failed_sha" =~ $SHA_RE ]]; then head="$failed_sha"
  elif [[ "$pr" =~ ^[0-9]+$ ]]; then head="$(tick_pr_head "$pr" 2>/dev/null || true)"; fi
  condition="self-check environment failure: $class"
  set_unit "$id" ".stage=\"parked\" | .parked_reason=$(js "$condition") | .unpark_condition=$(js "$condition") | .parked_from_stage=$(js "$from") | .stop_loss_park_head=$(js "$head") | .note=$(js "$condition")$engine_pin_patch | del(.stop_loss_park_epoch,.stop_loss_park_main,.stop_loss_timed_requeue,.parked_main_red_sha,.stop_loss_wait)" \
    && say "stop-loss environment park unit=$id class=$class head=${head:-unavailable}"
}

stop_loss_environment_pin_change_reason() {
  local unit="$1" engine_pin="${2:-}" stored_pin
  if [[ -z "$engine_pin" ]]; then engine_pin="$(bash "$(dirname -- "${BASH_SOURCE[0]}")/../../engine-pin.sh" current 2>/dev/null || true)"; fi
  [[ "$engine_pin" =~ $SHA_RE ]] || return 1
  stored_pin="$(jqf -r '.stop_loss_environment_pin // empty' <<<"$unit")" || return 1
  [[ "$stored_pin" == "$engine_pin" ]] && return 1
  printf 'engine pin changed from %s to %s\n' "${stored_pin:-unknown}" "$engine_pin"
}

stop_loss_environment_condition_changed() {
  local unit="$1" class="$2" pr head failed_sha
  pr="$(jqf -r '.pr // empty' <<<"$unit")" || return 1
  failed_sha="$(jqf -r '.self_check_sha // empty' <<<"$unit")" || return 1
  if [[ "$pr" =~ ^[0-9]+$ && "$failed_sha" =~ $SHA_RE ]]; then
    head="$(tick_pr_head "$pr" 2>/dev/null || true)"
    [[ ! "$head" =~ $SHA_RE || "$head" == "$failed_sha" ]] || return 0
  fi
  [[ "$class" == "implementation report unavailable" ]] || return 1
  stop_loss_environment_report_restored "$unit"
}

stop_loss_environment_report_restored() {
  local unit="$1" report_name report_path old_report_hash new_report_hash
  report_name="$(jqf -r '.implementation_report // .report // empty' <<<"$unit")" || return 1
  report_path="$report_name"; [[ -z "$report_path" || "$report_path" == /* ]] || report_path="$SUP/$report_path"
  old_report_hash="$(jqf -r '.self_check_report_hash // empty' <<<"$unit")" || return 1
  new_report_hash="$(self_check_report_fingerprint "$unit")" || return 1
  [[ -n "$report_path" && -s "$report_path" && "$new_report_hash" =~ ^[a-f0-9]{64}$ && "$new_report_hash" != "$old_report_hash" ]]
}

# A fresh signal (a first-time red check, a merge conflict, a review request-changes) at the round budget: row 90 saw the arbiter requeue 30 of 31
# of them and 16 of 22 delivered, so the scheduler requeues without a model run, at most twice since the last real ruling (a repeat of the first
# signal is stop_loss_same_failure, the other route). While the fresh requeues' own delivery rate sits under 50% over the last 6 decided outcomes
# within 7 days, they go back to the arbiter. Fewer than 6 decided in 7 days: the scorecard value is null, the rate reads empty and this
# stays fail-open (requeues on) on purpose; an unreadable node-health.json fails open the same way. rc 0 when it requeued.
stop_loss_fresh_requeue() { # id unit-json budget-reason
  local id="$1" signal count rate
  [[ "$3" == rounds* ]] && ! stop_loss_same_failure "$2" >/dev/null || return 1
  IFS=$'\t' read -r signal count < <(jqf -er --arg prefix "$STOP_LOSS_FRESH_PREFIX" "$STOP_LOSS_WINDOW_JQ"'
    | select($front != null and (($front.stage | IN("ci-test-red", "ci-red", "self-check-red", "merge-conflict"))
        or ($front.stage == "review-request-changes" and ([$w[] | select(.stage == "review-request-changes")] | length) == 1)))
    | [(if $front | red then $reds[-1][0] + " " + $reds[-1][2][0:100] else $front.stage end), ([$w[] | select(sched)] | length)] | @tsv' <<<"$2" 2>/dev/null) || return 1
  (( count < 2 )) || return 1
  rate="$(jqf -r --arg id "$STOP_LOSS_FRESH_METRIC" '.metrics[]? | select(.id == $id) | .value // empty' "$A/node-health.json" 2>/dev/null || true)"
  [[ -z "$rate" ]] || jqf -en --argjson rate "$rate" '$rate >= 50' >/dev/null 2>&1 || return 1
  set_unit "$id" "$(hist supervisor-requeue "$STOP_LOSS_FRESH_PREFIX$signal")" && say "stop-loss fresh signal unit=$id requeued once in the scheduler: $signal"
}

# A repeated failure whose check is red on main belongs to main, not to the unit (main-red units come from health-release; their SHAs'
# failed checks are fetched once per SHA per tick by main_red_failed_checks). label → the active main-red SHA, rc 1 when none.
stop_loss_main_red_sha() { # check-label (ci-* result: names joined by ", ")
  local sha checks
  while read -r sha; do
    [[ "$sha" =~ $SHA_RE ]] || continue
    checks="$(main_red_failed_checks "$sha")" || continue
    jqf -en --arg label "$1" --argjson main "$checks" '($label | split(", ")) as $names | any($names[]; . as $n | $main | index($n) != null)' >/dev/null 2>&1 \
      && { printf '%s\n' "$sha"; return 0; }
  done < <(jqf -r '.units[] | select(.main_red == true and ((.ci_sha // "") | test("^[0-9a-f]{40}$")) and ((.stage // "") | IN("closed","landed","merged","done") | not)) | .ci_sha' "$UNITS" | sort -u)
  return 1
}

# Both exits of a same-failure stop-loss land here. The wait (check red on main) reuses the main-red park fields; the park (unit's own failure)
# reads exactly "stop-loss same failure: <check>". Each records the PR head so stop_loss_unpark_sweep can requeue when it changes.
stop_loss_same_failure_hold() { # id from-stage label [main-red-sha]
  local id="$1" from="$2" label="$3" red_sha="${4:-}" pr head="" set unit environment_class
  unit="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0] // empty' "$UNITS")" || return 1
  if environment_class="$(stop_loss_self_check_environment_class "$unit")"; then
    stop_loss_environment_hold "$id" "$from" "$unit" "$environment_class"
    return $?
  fi
  pr="$(unit_field "$id" '.pr // empty')"
  [[ ! "$pr" =~ ^[0-9]+$ ]] || head="$(tick_pr_head "$pr" 2>/dev/null || true)"
  if [[ -n "$red_sha" ]]; then
    set="$(hist ci-main-red-park "stop-loss same failure: ${label:0:80} also failed on main $red_sha") | .stage=\"parked\" | .parked_reason=\"main-red\" | .unpark_condition=\"the same checks pass on main\" | .parked_main_red_sha=$(js "$red_sha") | .stop_loss_wait=true"
  else
    [[ "$(unit_field "$id" '.stage // empty')" == parked ]] || return 0
    set=".parked_reason=$(js "stop-loss same failure: ${label:0:80}") | .unpark_condition=$(js "$([[ -n "$pr" ]] && echo 'the PR head changes' || echo 'a supervisor decision')")"
  fi
  # One timed retry per unit: a unit already requeued by it parks again with the PR-head exit only.
  if [[ -z "$red_sha" && -n "$head" && "$(unit_field "$id" '.stop_loss_timed_requeue // empty')" != true && "$MAIN_HEAD" =~ $SHA_RE ]]; then
    set="$set | .stop_loss_park_epoch=${NOW_EPOCH:-$(date +%s)} | .stop_loss_park_main=$(js "$MAIN_HEAD")"
  fi
  set_unit "$id" "$set | .parked_from_stage=$(js "$from") | .stop_loss_park_head=$(js "$head")" && say "stop-loss same failure unit=$id: $([[ -n "$red_sha" ]] && echo "waits for main green ($red_sha)" || echo parked)"
}

stop_loss_pr_heads_collect() {
  local pr
  for pr in "$@"; do pr_heads[$pr]="$(tick_pr_head "$pr" 2>/dev/null || true)"; done
}
stop_loss_unpark_sweep() { # requeue (refilled budget) when the PR head changed or the main red the unit waited on turned green
  local id from head red_sha pr park_epoch park_main cur resolved why timed parked_prs unit environment_class environment_pin breaker_head env_pin breaker_evidence_patch stored_environment_pin
  local -A pr_heads=()
  environment_pin="$(bash "$(dirname -- "${BASH_SOURCE[0]}")/../../engine-pin.sh" current 2>/dev/null || true)"
  [[ "$environment_pin" =~ $SHA_RE ]] || environment_pin=""
  parked_prs="$(jqf -r '.units[] | select(.stage == "parked" and .stop_loss_park_head != null and ((.pr // "") | tostring | test("^[0-9]+$"))) | .pr' "$UNITS" | sort -u | tr '\n' ' ')"
  if [[ -n "$parked_prs" ]]; then slow_call_yield stop_loss_unpark_sweep stop_loss_pr_heads_collect $parked_prs || return 1; fi
  while IFS=$'\t' read -r id from head red_sha pr park_epoch park_main env_pin; do
    [[ -n "$id" ]] || continue
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]] \
      && ! jqf -e --arg id "$id" --arg head "$head" --arg from "$from" --arg red "$red_sha" \
        --arg pr "$pr" --arg epoch "$park_epoch" --arg main "$park_main" --arg env_pin "$env_pin" \
        'any(.units[]; .id==$id and .stage=="parked"
          and ((.stop_loss_park_head | if .=="" then "-" else . end)==$head)
          and (.parked_from_stage // "-")==$from and (.parked_main_red_sha // "-")==$red
          and ((.pr // "-") | tostring)==$pr
          and ((.stop_loss_park_epoch // "-") | tostring)==$epoch
          and ((.stop_loss_park_main // "-") | tostring)==$main
          and (.stop_loss_environment_pin // "-")==$env_pin)' "$UNITS" >/dev/null; then
      continue
    fi
    why=""
    cur=""
    if [[ "$pr" =~ ^[0-9]+$ && "$head" =~ $SHA_RE ]]; then
      cur="${pr_heads[$pr]:-}"
      [[ ! "$cur" =~ $SHA_RE || "$cur" == "$head" ]] || why="PR head changed to ${cur:0:9}"
    fi
    unit="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0] // empty' "$UNITS")" || return 1
    environment_class="$(stop_loss_self_check_environment_class "$unit" 2>/dev/null || true)"
    if [[ -z "$why" && -n "$environment_class" \
      && "$(jqf -r '.parked_reason // empty' <<<"$unit")" == "self-check environment failure: $environment_class" \
      && -n "$environment_pin" ]]; then
      stored_environment_pin="$(jqf -r '.stop_loss_environment_pin // empty' <<<"$unit")"
      if [[ "$stored_environment_pin" != "$environment_pin" ]]; then
        why="$(stop_loss_environment_pin_change_reason "$unit" "$environment_pin")" || why=""
      fi
    fi
    breaker_head="$(jqf -r '.repair_breaker_head // .stop_loss_park_head // empty' <<<"$unit")"
    if [[ "$(jqf -r '.repair_breaker_pending // false' <<<"$unit")" == true ]]; then
      if [[ ! "$pr" =~ ^[0-9]+$ ]]; then cur="$(jqf -r '.self_check_sha // empty' <<<"$unit")"; fi
      if [[ "$cur" =~ $SHA_RE && "$breaker_head" =~ $SHA_RE && "$cur" != "$breaker_head" ]]; then
        [[ -n "$why" ]] || why="new head ${cur:0:9}"
      fi
    fi
    if [[ -z "$why" && "$environment_class" == "implementation report unavailable" ]] \
      && stop_loss_environment_report_restored "$unit"; then
      why="implementation report restored"
    fi
    if [[ -z "$why" && -z "$environment_class" && "$red_sha" =~ $SHA_RE ]]; then
      resolved="$(jqf -r --arg red "$red_sha" 'first(.units[] | select(.main_red==true and .ci_sha==$red and .stage=="closed" and ((.resolved_main_sha // "") | test("^[0-9a-f]{40}$"))) | .resolved_main_sha) // empty' <(units_history_doc))"
      [[ ! "$resolved" =~ $SHA_RE ]] || why="main green at ${resolved:0:9}"
    fi
    # Backoff retry, once: parked past STOP_LOSS_PARK_RETRY_SECONDS (24 h) and main has advanced since the park. The branch is brought up to the new main
    # through ci_update_branch (the one server-side rebase path); a refused update still requeues, and the redispatched worker starts from the latest main.
    timed=""
    if [[ -z "$why" && -z "$environment_class" && "$park_epoch" =~ ^[0-9]+$ && "$park_main" =~ $SHA_RE && "$MAIN_HEAD" =~ $SHA_RE && "$MAIN_HEAD" != "$park_main" ]] \
      && (( ${NOW_EPOCH:-$(date +%s)} - park_epoch >= ${STOP_LOSS_PARK_RETRY_SECONDS:-86400} )); then
      cur="${pr_heads[$pr]:-}"
      if [[ "$cur" =~ $SHA_RE ]] && ci_update_branch "$pr" "$cur"; then why="parked over 24 h and main advanced to ${MAIN_HEAD:0:9}: branch updated onto it"
      else why="parked over 24 h and main advanced to ${MAIN_HEAD:0:9}: branch update not applied, the worker starts from the latest main"; fi
      timed=" | .stop_loss_timed_requeue=true"
    fi
    [[ -n "$why" ]] || continue
    [[ "$from" != - ]] || from=repair-pending
    breaker_evidence_patch=""
    if [[ "$(jqf -r '.repair_breaker_pending // false' <<<"$unit")" == true \
      && "$cur" =~ $SHA_RE && "$breaker_head" =~ $SHA_RE && "$cur" != "$breaker_head" ]]; then
      breaker_evidence_patch="$(hist repair-breaker-evidence "new head $cur") | del(.repair_breaker_pending,.repair_breaker_head,.repair_breaker_waiting_for_evidence) | "
    fi
    set_unit "$id" "${breaker_evidence_patch}$(hist supervisor-requeue "stop-loss same failure: unparked, $why; budget refilled") | .stage=$(js "$from") | .note=null$timed | del(.stop_loss_park_epoch,.stop_loss_park_main,.parked_reason,.unpark_condition,.parked_main_red_sha,.parked_from_stage,.stop_loss_park_head,.stop_loss_wait,.stop_loss_environment_pin)" \
      && say "stop-loss same failure unit=$id requeued at $from: $why"
  done < <(jqf -r '.units[] | select(.stage == "parked" and .stop_loss_park_head != null)
    | [.id, (.parked_from_stage // "-"), (.stop_loss_park_head | if . == "" then "-" else . end), (.parked_main_red_sha // "-"), (.pr // "-"), (.stop_loss_park_epoch // "-"), (.stop_loss_park_main // "-"), (.stop_loss_environment_pin // "-")] | @tsv' "$UNITS")
  scheduler_lock_yield_between_units || return 1
}

# Token spend gate. Every finished worker log is one `spend_runs` record on its unit (spend_ledger.py; fresh tokens come from the
# dashboard's own unit_spend, so this gate and `workorders` agree). Lifetime fresh tokens past the soft line park the unit once and
# send it to one arbiter decision whose prompt carries the per-run table and a class; the first return to dispatch after that is the
# single refill (a `token-refill` event). Past the hard line no ruling kind (supervisor-requeue, cap-budget-refill, advisor-ruling,
# arbiter) can refill the unit: the check reads only spend. Its issue leaves through the budget-recut path (route to needs-recut, PR
# closed, unit closed; the children start with no spend); where that falls back the unit stays parked, and an issue that already
# hard-parked in the last 7 days goes to the arbiter once instead of a second recut. The head hears of it once through the inbox.
record_run_spend() { # → one spend_runs record on the unit of each finished worker log not yet recorded; one ledger write for the lot
  local out rc=0 err
  err="$(mktemp "$A/.spend-sweep.XXXXXX")" || return 0
  out="$(timeout 120 python3 "$HERE/spend_ledger.py" sweep "$SUP" "$UNITS" 500 2>"$err")" || rc=$?
  # A failed sweep used to vanish (2>/dev/null) and left the gate summing zero: say it, the liveness metric then names the gap.
  (( rc == 0 )) || { say "spend ledger sweep failed rc=$rc: $(tail -n 1 "$err" | cut -c1-200)"; rm -f -- "$err"; return 0; }
  rm -f -- "$err"
  [[ -n "$out" ]] || return 0
  units_update --slurpfile runs <(printf '%s\n' "$out") 'reduce $runs[] as $r (.;
    (.units[] | select(.id == $r.unit)) |= (.spend_runs = (if any((.spend_runs // [])[]; .log == $r.run.log) then .spend_runs else (.spend_runs // []) + [$r.run] end)
      | .history = [(.history // [])[] | if .stage == "write-start" and .attempt == $r.run.log then . + {fresh_tokens: $r.run.fresh_tokens, raw_tokens: $r.run.raw_tokens} else . end]))' \
    && say "spend ledger recorded $(grep -c . <<<"$out") run(s)" || say "spend ledger write failed"
}

unit_fresh_tokens() { jqf -r '(.spend_runs // []) as $runs
  | if all($runs[]; if (.fresh_tokens | type) == "number" then .fresh_tokens >= 0 and .fresh_tokens == (.fresh_tokens | floor) else false end)
    then ([$runs[].fresh_tokens] | add // 0) else "unknown" end' <<<"$1"; }

token_spend_verdict() {
  local total
  if (( $# > 1 )); then total="$2"; else total="$(unit_fresh_tokens "$1")"; fi
  [[ "$total" =~ ^[0-9]+$ ]] || { echo unknown; return 0; }
  if (( total >= TOKEN_PARK_HARD_TOKENS )); then echo hard
  elif (( total >= TOKEN_PARK_SOFT_TOKENS )); then
    jqf -r '(.history // []) as $h
      | if any($h[]; .stage == "token-refill") then "ok"
        elif any($h[]; .stage == "token-park" and ((.result // "") | startswith("soft"))) then "refill"
        else "soft" end' <<<"$1"
  else echo ok; fi
}

token_spend_unknown() {
  local id="$1" unit_json="$2"
  if jqf -e 'any((.history // [])[]; .stage == "supervisor-escalated" and ((.result // "") | startswith("unknown worker spend:")))' <<<"$unit_json" >/dev/null 2>&1; then
    return 0
  fi
  to_supervisor "$id" "unknown worker spend: lifetime fresh-token spend cannot be measured; dispatch is held until the run ledger is corrected" \
    'Resolve unknown worker spend before dispatch' \
    'the token gate cannot prove lifetime fresh-token spend' \
    'one or more worker runs has missing, null, or invalid fresh_tokens' \
    '["Review and correct the run ledger before dispatch"]'
}

token_park_class() { # unit-json → report-gate-loop | hot-file-churn | undersized | unclassified
  jqf -r '
    (.history // []) as $h
    | ([(.review_findings // [])[] | select((.report // "") | test("^(incident|engine-override)-gate-"))] | length) as $gates
    | ([$h[] | if .stage == "merge-conflict" then ((.conflict_files // "") | sub(" count=[0-9]+$"; "") | split(",") | unique[])
               elif .stage == "ci-test-red" then ((.tests // []) | unique[])
               else empty end
        | select(type == "string" and length > 0 and (startswith("unavailable") | not) and (startswith("none") | not))]
       | group_by(.) | map(length) | max // 0) as $same_file
    | if $gates >= 2 then "report-gate-loop"
      elif $same_file >= 2 then "hot-file-churn"
      elif any($h[]; .stage == "size-recut" or .stage == "size-split-admitted"
                     or (.stage == "supervisor-escalated" and ((.result // "") | startswith("size admission:")))) then "undersized"
      else "unclassified" end' <<<"$1"
}

token_park_context() { # unit-json → the arbiter prompt block for a unit parked at the soft line; empty otherwise
  jqf -r 'select((.token_park.level // "") == "soft") | .token_park as $t
    | "## Token-spend park (scheduler)\nThis unit passed \($t.fresh_tokens) lifetime fresh tokens (uncached input + output) and was parked for this one decision. Class: \($t.class) (report-gate-loop = repeated incident/report gate overrides; hot-file-churn = repeated merge-conflict or ci-test-red on the same shared file; undersized = size recheck escalation after implement; unclassified = none of these). A ruling that sends the unit back to work refills it once; past the hard line no ruling refills it, so prefer recut, close or park when the class says the loop will repeat.\nPer-run spend (start, phase, backend, minutes, fresh tokens):\n"
      + ([$t.runs[] | "\(.start)\t\(.phase)\t\(.backend)\t\(.minutes)\t\(.fresh_tokens)"] | join("\n"))' <<<"$1"
}

token_spend_park() { # id unit-json soft|hard
  local id="$1" u="$2" level="$3" total class rec note ev="" repeat
  if (( $# > 3 )); then total="$4"; else total="$(unit_fresh_tokens "$u")"; fi
  class="$(token_park_class "$u")"
  note="$level token line: $total lifetime fresh tokens (class $class)"
  # The table is built inside the filter from the unit's own records: a unit with many runs must not ride on a command line.
  rec="(.spend_runs // []) as \$r | {level:$(js "$level"), class:$(js "$class"), fresh_tokens:$total, at:$(js "$STAMP"), runs:[\$r | sort_by(.start)[] | {start, phase, backend, minutes, fresh_tokens}]}"
  if [[ "$level" == soft ]]; then
    set_unit "$id" "$(hist token-park "soft: $note") | .token_park=($rec)" || return 1
    to_supervisor "$id" "token park: $note" 'Park at the soft token line for one arbiter decision' \
      'lifetime fresh tokens passed the soft line' "$total fresh tokens against the $TOKEN_PARK_SOFT_TOKENS line, class $class" \
      '["Dispatch another worker round at the same scope"]'
    return 0
  fi
  cancel_unit_runs "$id" "parked at the hard token line"
  repeat=false; ! token_hard_park_recent "$u" || repeat=true # read before this park writes its own event
  # The park event is recorded once per unit: a later requeue that the gate parks again only repeats the state, not the count.
  jqf -e 'any((.history // [])[]; .stage == "token-park" and ((.result // "") | startswith("hard")))' <<<"$u" >/dev/null 2>&1 || ev="$(hist token-park "hard: $note") | "
  hard_inbox() { (source "$SCHEDULER_AGENT_LIB"; supervisor_inbox_append_once "token-hard-park:$id" "token-hard-park unit=$id: $total lifetime fresh tokens passed the hard line $TOKEN_PARK_HARD_TOKENS (class $class); no ruling refills it") \
    || say "token hard park unit=$id: inbox entry not delivered"; }
  # Same issue already hard-parked in the last 7 days: another recut would spend the same tokens again, so the arbiter decides, once per unit.
  if [[ "$repeat" == true && "$(unit_field "$id" 'any((.history // [])[]; .stage == "supervisor-escalated" and ((.result // "") | startswith("token hard park repeat")))')" != true ]]; then
    set_unit "$id" "${ev}.token_park=($rec)" || return 1
    say "token hard park unit=$id fresh=$total line=$TOKEN_PARK_HARD_TOKENS class=$class: repeat, to the arbiter"
    hard_inbox
    to_supervisor "$id" "token hard park repeat: $note; issue #$(jqf -r '.issue' <<<"$u") already hard-parked in the last 7 days, so no second recut" \
      'Arbiter decides: a second recut of this issue would spend the same tokens again' 'the same issue passed the hard token line twice within 7 days' \
      "$total fresh tokens against the $TOKEN_PARK_HARD_TOKENS line, class $class; a requeue re-parks at once because the token gate stays hard, so the options are a recut with narrower scope, or close" '["Recut the issue again"]'
    return 0
  fi
  set_unit "$id" "${ev}.token_park=($rec) | .stage=\"parked\" | .note=$(js "token hard park: $note") | $(park_fields token-hard-park 'never: no ruling refills a unit past the hard token line')" || return 1
  say "token hard park unit=$id fresh=$total line=$TOKEN_PARK_HARD_TOKENS class=$class"
  hard_inbox
  [[ "$repeat" != true ]] || return 0
  if token_hard_infra_approved "$u"; then say "token hard park unit=$id: PR approved on its current head and the only red is runner infra; no recut, the unit stays hard-parked"; return 0; fi
  # First hard park of the issue: leave the park through the budget-recut path (its fallbacks park the unit, so the park above stays the safe state).
  supervisor_budget_recut "$id" "token hard park: $note" null "token hard park could not recut" "token hard park" supervisor-budget-park supervisor-budget-recut true false
  if [[ "$(unit_field "$id" '.stage // empty')" == closed ]]; then set_unit "$id" 'del(.parked_reason, .unpark_condition)'
  else set_unit "$id" "$(park_fields token-hard-park 'never: no ruling refills a unit past the hard token line')"; fi
}

# An approved head whose only red is runner infra is no reason to close its PR.
# No existing helper reads "approved on this head" alone (approved_ci_repair_unchanged also wants repair-delivered), so this mirrors its jq and land-lane.sh:31.
# ci_infra_red makes gh calls, as the park path already does (cancel_unit_runs, the PR close); an unreadable head or run list means no exemption.
token_hard_infra_approved() { # unit-json → 0 when the PR is approved on its current head and every failed step on that head is runner infra
  local pr head; pr="$(jqf -r '.pr // empty' <<<"$1")"
  [[ "$pr" =~ ^[0-9]+$ ]] && head="$(tick_pr_head "$pr" 2>/dev/null)" && [[ "$head" =~ $SHA_RE ]] || return 1
  jqf -e --arg head "$head" '(.history // []) as $h
    | ([$h | to_entries[] | select(.value.stage | IN("review-approve", "review-request-changes", "review-block")) | .key] | max // -1) as $i
    | .reviewed_pr_head == $head and $i >= 0 and $h[$i].stage == "review-approve" and $h[$i].result == .reviewed_sha' <<<"$1" >/dev/null || return 1
  ci_infra_red "$head"
}

token_hard_park_recent() { # unit-json → 0 when any unit of its issue (ledger and archive) hard-parked within 7 days
  local issue; issue="$(jqf -r '.issue // empty' <<<"$1")"
  [[ "$issue" =~ ^[0-9]+$ ]] || return 1
  jqf -e --argjson n "$issue" --argjson now "${NOW_EPOCH:-$(date +%s)}" 'any(.units[] | select(.issue == $n) | (.history // [])[];
    .stage == "token-park" and ((.result // "") | startswith("hard")) and ((try (.at | fromdateiso8601) catch 0) >= $now - 604800))' <(units_history_doc) >/dev/null 2>&1
}

token_spend_gate() { # id unit-json [check-only] → 0 when the unit may dispatch, 1 when it is held (parked, or the full tick decides)
  local id="$1" u="$2" verdict ruling
  if (( $# > 3 )); then verdict="$(token_spend_verdict "$u" "$4")"; else verdict="$(token_spend_verdict "$u")"; fi
  [[ "$verdict" != ok ]] || return 0
  [[ "${3:-}" != check-only ]] || return 1
  case "$verdict" in
    refill)
      ruling="$(jqf -r '(.history // []) as $h | ([$h | to_entries[] | select(.value.stage == "token-park") | .key] | max // -1) as $p
        | [$h[($p + 1):][] | (.stage // "") as $stage
          | select(($stage | type) == "string" and ($stage | test("^(supervisor|advisor|arbiter)-")) and ($stage | IN("supervisor-escalated", "supervisor-arbiter") | not))
          | $stage] | last // "released"' <<<"$u")"
      set_unit "$id" "$(hist token-refill "once, after $ruling; the hard line stays $TOKEN_PARK_HARD_TOKENS") | del(.token_park)" || return 1
      say "token refill unit=$id after $ruling"
      return 0 ;;
    soft)
      if (( $# > 3 )); then token_spend_park "$id" "$u" soft "$4" || :; else token_spend_park "$id" "$u" soft || :; fi
      return 1 ;;
    unknown) token_spend_unknown "$id" "$u" || :; return 1 ;;
    *)
      if (( $# > 3 )); then token_spend_park "$id" "$u" hard "$4" || :; else token_spend_park "$id" "$u" hard || :; fi
      return 1 ;;
  esac
}

repair_rounds_since_ruling() { # unit-json → repair starts since the last successful review or supervisor/advisor decision
  local starts
  starts="$(effective_write_starts_since_ruling "$1" '["supervisor-arbiter","supervisor-arbiter-round","supervisor-requeue","supervisor-approve","advisor-ruling","review-approve"]')" || return 1
  jqf -r --argjson starts "$starts" '
    (.history // []) as $h
    | ([$h | to_entries[] | select(.value.stage | IN("supervisor-arbiter","supervisor-arbiter-round","supervisor-requeue","supervisor-approve","advisor-ruling","review-approve")) | .key] | max // -1) as $ruling
    | $h[$ruling + 1:] as $recent
    | ($recent | [to_entries[] | select(.value.stage == "write-start" and .value.work_type == "repair") | .key] | min // ($recent | length)) as $first_tagged
    | ([$recent[0:$first_tagged][] | select(.stage == "repair-delivered" or .stage == "self-fix-delivered" or (.stage == "worker-no-output" and .result == "repair"))] | length) as $legacy
    | ([$starts[] | select(.work_type == "repair")] | length) as $tagged
    | $legacy + $tagged' <<<"$1"
}
repair_cap_admission() { # unit-id unit-json → two failed repair rounds escalate before another worker is prepared
  local rounds hard_attempts starts
  rounds="$(repair_rounds_since_ruling "$2")"
  [[ "$rounds" =~ ^[0-9]+$ ]] && (( rounds >= 2 )) || return 0
  starts="$(effective_write_starts_since_ruling "$2" '["supervisor-arbiter","supervisor-arbiter-round","supervisor-requeue","supervisor-approve","advisor-ruling","review-approve"]')" || return 1
  hard_attempts="$(jqf -nr --argjson starts "$starts" '[ $starts[] | select(.work_type == "repair" and .hard_escalation == true) ] | length')"
  if [[ "$(jqf -r '.hard_escalated // false' <<<"$2")" != true || "$hard_attempts" == 0 ]]; then
    if ! jqf -e 'any((.history // [])[]?; .stage | IN("advisor-ruling","supervisor-arbiter","supervisor-arbiter-round"))' <<<"$2" >/dev/null; then
      to_supervisor "$1" "repair cap: two failed repair rounds without a plan; give concrete execution steps before the hard tier" \
        'Plan the repair before the hard tier' 'two repair write-starts have failed and no advisor or supervisor plan exists' \
        "$rounds failed repair rounds; no advisor-ruling or supervisor-arbiter in history" \
        '["Dispatch the hard tier without a plan"]'
      say "repair cap unit=$1 rounds=$rounds no plan -> supervisor-review"
      return 1
    fi
    if ! hard_implementer_fields || ! provider_runtime_ready "$PICK_PROVIDER" "$PICK_MODEL" production "$2"; then
      to_supervisor "$1" "repair cap: two failed repair rounds and no configured hard implementation identity is available" \
        'Escalate to supervisor arbitration because the hard implementation identity is unavailable' \
        'two repair write-starts have failed and the configured production identity cannot run' \
        "$rounds failed repair rounds; hard identity unavailable under the current provider quota/runtime state" \
        '["Dispatch another repair on the failed work identity"]'
      say "repair cap unit=$1 rounds=$rounds hard identity unavailable -> supervisor-review"
      return 1
    fi
    set_unit "$1" "$(hist hard-escalation "two failed repair rounds; next implementation uses the production identity") | .hard_escalated=true"
    say "repair cap unit=$1 rounds=$rounds limit=2 -> hard implementation identity"
    return 0
  fi
  to_supervisor "$1" "repair cap: the hard-tier repair failed; escalate to the configured supervisor arbiter" \
    'Escalate to supervisor arbitration after the hard-tier repair fails' \
    'a repair write-start on the hard identity failed after the two-round escalation' \
    "$rounds failed repair rounds; configured supervisor arbitration profile=$SUPERVISOR_ARBITER_PROFILE" \
    '["Dispatch another repair on the same hard identity"]'
  say "repair cap unit=$1 rounds=$rounds hard-tier repair failed -> supervisor-review"
  return 1
}
dispatch_priority_ids() {
  local issue_states="${DISPATCH_ISSUE_STATES:-}" pr_rows="${DISPATCH_PR_CENSUS:-${TICK_PRS:-[]}}"
  [[ -n "$issue_states" ]] || issue_states='{}'
  dispatch_rank_ids "$1" urgent "$issue_states" "$pr_rows" "$CFG" "$(hand_priority_state_file)"
}
dispatch_rank_ids() {
  local mode="$2" issue_states="$3" pr_rows="$4" cfg="$5" priority_state="$6"
  jqf -L "$ENGINE_ROOT/engine" --arg mode "$mode" --argjson intake "$(jqf -c '.intake_priority // {}' <<<"$cfg")" --slurpfile config "$priority_state" --slurpfile prs <(printf '%s' "$pr_rows") --slurpfile issues <(printf '%s' "$issue_states") -sr 'import "intake-priority-policy" as p; ($intake + {teammate_pr_authors:$config[0].teammate_pr_authors,reporter_label:$config[0].reporter_label}) as $cfg | ($prs[0] | p::intake_dispatch_prs) as $authors | .[] | p::intake_dispatch_current(.; $authors; $issues[0]; $cfg) as $unit | select(if $mode == "normal-rank" then p::intake_dispatch_tier($unit; $cfg) != 4 else p::intake_priority_enabled($cfg) and p::intake_dispatch_tier($unit; $cfg) < 3 end) | $unit.id // empty' <<<"$1"
}
dispatch_priority_enabled() {
  jqf -L "$ENGINE_ROOT/engine" -r --argjson intake "$(jqf -c '.intake_priority // {}' <<<"${CFG:-{}}")" \
    --slurpfile config "$(hand_priority_state_file)" \
    'import "intake-priority-policy" as p; p::intake_priority_enabled($intake + {teammate_pr_authors:$config[0].teammate_pr_authors,reporter_label:$config[0].reporter_label}) | tostring' <<<"{}"
}
dispatch_inherited_scheduler_lock() {
  local holder
  [[ "${SCHED_LOCK_HELD:-false}" == true && -n "${SCHED_LOCK:-}" ]] || return 1
  holder="$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)"
  [[ "$holder" =~ ^[0-9]+$ && "$holder" != "$BASHPID" ]]
}
dispatch_issue_snapshot() {
  local phase="$1" had_lock="${SCHED_LOCK_HELD:-false}" reporter_label='' claim_candidates=false collector= collect_phase args=(); local -a issues=()
  DISPATCH_ISSUE_STATES='{}'
  DISPATCH_TEAMMATE_CLAIMS='unknown'
  DISPATCH_TEAMMATE_PR_CENSUS=''
  declare -F orphan_issue_states >/dev/null || return 0
  if [[ "$phase" == dispatch_pending ]] && declare -F dispatch_new_issue_claim_candidate_exists >/dev/null 2>&1 \
    && dispatch_new_issue_claim_candidate_exists; then claim_candidates=true; fi
  if declare -F hand_priority_state_file >/dev/null 2>&1; then
    reporter_label="$(jqf -r '.reporter_label // empty' "$(hand_priority_state_file)")" || reporter_label=''
  fi
  [[ -n "$reporter_label" || "$claim_candidates" == true ]] || return 0
  mapfile -t issues < <(jqf -r '[.units[] | select(.stage | test("-pending$")) | .issue | numbers] | unique | .[]' "$UNITS")
  (( ${#issues[@]} > 0 )) || return 0
  dispatch_inherited_scheduler_lock && return 0
  if declare -F dispatch_issue_claim_snapshot_collect >/dev/null; then
    collector=dispatch_issue_claim_snapshot_collect
    collect_phase="$phase"
    [[ "$phase" != dispatch_pending || "$claim_candidates" == true ]] || collect_phase=dispatch_priority
    args=("$collect_phase" "${issues[@]}")
  elif declare -F dispatch_issue_collect >/dev/null; then
    collector=dispatch_issue_collect
    args=("${issues[@]}")
  else
    return 0
  fi
  if declare -F slow_call_yield >/dev/null; then
    slow_call_yield "$phase" "$collector" "${args[@]}" || return 1
    [[ "$had_lock" != true ]] || SCHEDULER_LOCK_YIELDED=true
  else "$collector" "${args[@]}" || :; fi
  if [[ "$DISPATCH_ISSUE_STATES" != '{}' ]] && declare -F units_update >/dev/null; then
    units_update -L "$ENGINE_ROOT/engine" --slurpfile priority "$(hand_priority_state_file)" --slurpfile issues <(printf '%s' "$DISPATCH_ISSUE_STATES") '
      import "intake-priority-policy" as p;
      .units |= map(if (.stage | test("-pending$")) and .issue != null and $issues[0][(.issue | tostring)] != null
        then p::intake_dispatch_current(.; {}; $issues[0]; $priority[0]) else . end)' || return 1
  fi
  if [[ "$phase" == dispatch_pending && "$DISPATCH_ISSUE_STATES" != '{}' && -n "${DISPATCH_TEAMMATE_PR_CENSUS:-}" ]] \
    && declare -F scheduler_scope_lib >/dev/null 2>&1; then
    DISPATCH_TEAMMATE_CLAIMS="$(
      scheduler_scope_lib teammate-claims || exit 1
      teammate_claimed_issue_numbers "$DISPATCH_ISSUE_STATES" "$DISPATCH_TEAMMATE_PR_CENSUS" "${REPO:-${SCHEDULER_LIB_REPO:-${GH_REPO:-${ZF_REPO:-}}}}"
    )" || DISPATCH_TEAMMATE_CLAIMS='unknown'
  fi
  LIVE_WORKER_CACHE_UNTIL=0
}
dispatch_pr_collect() { local AUTOPI_GH_TIMEOUT_SECONDS=20; tick_prs_prime; }
dispatch_pr_snapshot() {
  local phase="$1" had_lock="${SCHED_LOCK_HELD:-false}" inherited=false
  [[ -z "${TICK_PRS:-}" ]] || return 0
  if [[ "${local_refill:-false}" == true ]]; then
    jqf -e 'any(.units[]; .pr != null and (.supervisor_owned // false) != true and ((.stage // "") | IN("repair-pending", "review-pending", "rereview-pending")))' "$UNITS" >/dev/null || return 0
  fi
  dispatch_inherited_scheduler_lock && inherited=true
  jqf -e 'any(.units[]; .pr != null and ((.stage // "") | test("-pending$")) and ((.author.login // "") == "" or (.author.pr // .pr) != .pr))' "$UNITS" >/dev/null || return 0
  [[ "$inherited" != true ]] || return 0
  if declare -F slow_call_yield >/dev/null; then
    slow_call_yield "$phase" dispatch_pr_collect || return 1
    [[ "$had_lock" != true ]] || SCHEDULER_LOCK_YIELDED=true
  else dispatch_pr_collect; fi
  [[ -z "${local_refill_prs_primed+x}" || -z "${TICK_PRS:-}" ]] || local_refill_prs_primed=true
  LIVE_WORKER_CACHE_UNTIL=0
}
# ---------- 2. 派发（焦点与并发；预算只告警） ----------
# New worker slots apply intake's founder, hotfix, bug, fruit and market tiers before the existing urgency, stage and lane keys.
# 2026-10-20 三个热修回迁在 review-pending 等了 56 分钟，名额被新收的孤儿 PR 先拿走（L62）。
# dispatch_pending can request the WIP total from this ledger read; other callers still receive candidate rows only.
dispatch_order() {
  local started=$SECONDS rc=0 elapsed include_wip="${1:-false}" candidate_limit="${2:-0}" cursor_id="${3:-}" issue_states="${DISPATCH_ISSUE_STATES:-}"
  [[ -n "$issue_states" ]] || issue_states='{}'
  [[ "$candidate_limit" =~ ^[1-9][0-9]*$ ]] || candidate_limit=0
  jqf -L "$ENGINE_ROOT/engine" -cr --argjson include_wip "$include_wip" --argjson candidate_limit "$candidate_limit" --arg cursor_id "$cursor_id" --argjson wip_stages "$STARTED_WIP_STAGES" --argjson priority_order "$DISPATCH_PRIORITY_ORDER" --argjson first_issues "${DISPATCH_FIRST_ISSUES:-[]}" \
    --argjson intake_priority "$(jqf -c '.intake_priority // {}' <<<"$CFG")" --slurpfile dispatch_config "$(hand_priority_state_file)" --slurpfile pr_census <(printf '%s' "${DISPATCH_PR_CENSUS:-${TICK_PRS:-[]}}") --slurpfile issue_census <(printf '%s' "$issue_states") '
    import "intake-priority-policy" as intake_policy;
    ($intake_priority + {teammate_pr_authors:$dispatch_config[0].teammate_pr_authors,reporter_label:$dispatch_config[0].reporter_label}) as $dispatch_priority |
    ($pr_census[0] | intake_policy::intake_dispatch_prs) as $pr_authors |
    (.units | map({unit: ., ranked: intake_policy::intake_dispatch_current(.; $pr_authors; $issue_census[0]; $dispatch_priority), started_wip: (.stage as $stage | ($wip_stages | index($stage)) != null), pending: (.stage | test("-pending$"))})) as $dispatch_units |
    (if $include_wip then
      ([$dispatch_units[] | select(.started_wip)] | length) as $started_wip
      | "WIP_COUNT=\($started_wip)"
    else empty end),
    ($dispatch_units
    | map(select(.pending))
    | sort_by([
        intake_policy::intake_dispatch_tier(.ranked; $dispatch_priority),
        (.ranked.issue as $issue | if any($first_issues[] | numbers; . == $issue) then 0 else 1 end),
        (if .ranked.main_red == true then 0 else 1 end),
        (if .ranked.hotpatch == true then 0 else 1 end),
        (if .ranked.critical == true then 0 else 1 end),
        (.ranked as $unit
          | ([$unit.labels[]? | if type == "string" then . else .name // "" end]) as $labels
          | if ($labels | index($intake_priority.labels.top // "priority:top")) != null then 0
            elif ($labels | index($intake_priority.labels.high // "priority:high")) != null then 1
            elif ($labels | index($intake_priority.labels.normal // "priority:normal")) != null then 2
            elif ($labels | index($intake_priority.labels.low // "priority:low")) != null then 3 else 2 end),
        (if .ranked.stage == "rereview-pending" then 0 elif .ranked.stage == "repair-pending" then 1 elif .ranked.stage == "review-pending" then 2 elif .ranked.stage == "implement-pending" then 3 else 4 end),
        ((if .ranked.hotpatch == true then "hotfix" elif (.ranked.lane // "") == "direct-main" or (.ranked.legacy_direct_main == true and .ranked.pr == null) then "opt" else "normal" end) as $tier
          | ($priority_order | index($tier) // ($priority_order | length))),
        (.ranked.factory_eligible_at // .ranked.history[-1].at // ""),
        (.ranked.id // "")
      ])
    | if $candidate_limit > 0 then
        if intake_policy::intake_priority_enabled($dispatch_priority) then
          ([.[] | select(intake_policy::intake_dispatch_tier(.ranked; $dispatch_priority) < 3)]) as $priority
          | ([.[] | select(intake_policy::intake_dispatch_tier(.ranked; $dispatch_priority) >= 3)]) as $normal
          | ([$normal[].unit.id] | index($cursor_id)) as $cursor_index
          | $priority + (if $cursor_index == null then $normal else $normal[$cursor_index:] + $normal[:$cursor_index] end)[0:$candidate_limit]
        else
          ([.[].unit.id] | index($cursor_id)) as $cursor_index
          | (if $cursor_index == null then . else .[$cursor_index:] + .[:$cursor_index] end)[0:$candidate_limit]
        end
      else . end
    | .[].unit)
  ' "$UNITS" || rc=$?
  elapsed=$((SECONDS - started))
  [[ "${TICK_DISPATCH_PENDING_ACTIVE:-false}" != true ]] || (( elapsed < 2 )) || say "dispatch detail candidate_order secs=${elapsed}s"
  return "$rc"
}
dispatch_prepare_order() {
  local header priority_id
  dispatch_candidate_limit="$dispatch_batch_limit"
  ordered="$(dispatch_order true "$dispatch_selection_limit" "${DISPATCH_STATION_CURSOR:-}")" || return 1
  header="${ordered%%$'\n'*}"
  if [[ "$header" == WIP_COUNT=* ]]; then
    TICK_STARTED_WIP_COUNT="${header#WIP_COUNT=}"
    if [[ "$ordered" == *$'\n'* ]]; then ordered="${ordered#*$'\n'}"; else ordered=''; fi
  fi
  TICK_DISPATCH_URGENT=()
  while IFS= read -r priority_id; do [[ -z "$priority_id" ]] || TICK_DISPATCH_URGENT["$priority_id"]=true; done < <(dispatch_priority_ids "$ordered")
  if [[ "${DISPATCH_STATION_ACTIVE:-false}" == true && "$dispatch_candidate_limit" =~ ^[1-9][0-9]*$ ]]; then
    dispatch_candidate_limit=$((dispatch_candidate_limit + ${#TICK_DISPATCH_URGENT[@]}))
    dispatch_candidate_count="$(grep -c . <<<"$ordered" || :)"
    if (( dispatch_candidate_count > dispatch_candidate_limit )); then
      dispatch_next_cursor="$(sed -n "$((dispatch_candidate_limit + 1))p" <<<"$ordered" | jqf -r '.id // empty')"
      ordered="$(head -n "$dispatch_candidate_limit" <<<"$ordered")"
      dispatch_station_advance_cursor "$dispatch_next_cursor" || say 'dispatch station cursor update failed'
    fi
  fi
  if [[ "${local_refill:-false}" == true ]]; then
    dispatch_cap_tried_load
    TICK_FOOTPRINT_CAP="$(jqf -r '.issue_intake.refill_max_footprint_candidates // 4' <<<"$CFG")"
    [[ "$TICK_FOOTPRINT_CAP" =~ ^[1-9][0-9]*$ ]] || TICK_FOOTPRINT_CAP=4
    TICK_FOOTPRINT_CAP=$((TICK_FOOTPRINT_CAP + ${#TICK_DISPATCH_URGENT[@]}))
    TICK_FOOTPRINT_CAP_TRIED=()
    ordered="$(dispatch_cap_tried_order "$ordered")"
  fi
  [[ -z "${DISPATCH_STATION_CANDIDATES+x}" ]] || DISPATCH_STATION_CANDIDATES="$(grep -c . <<<"$ordered" || :)"
}
# 合并后验证失败被 revert 的单元回到 repair，但原 PR 已是 MERGED：GitHub 不再把分支新提交挂到它上面，repair 推了也
# 显示"head 未变"，单元在 repair-no-push / 仲裁评审里空转到升级（2026-10-21 issue-3451 / #4009 空转 4 小时）。
# repair 交付后用同一分支开新 PR（已有 open PR 就沿用），评审与 CI 在新 PR 上进行。
reopen_reverted_pr() { # unit old-pr
  local branch issue title out pr
  branch="$(unit_field "$1" .branch)"; issue="$(unit_field "$1" '.issue // empty')"
  [[ -n "$branch" ]] || { to_supervisor "$1" "merge of #$2 was reverted but the unit has no branch to re-deliver"; return 0; }
  title="$(unit_field "$1" .title)"
  scheduler_pr_open "$branch" "${title:-$1}${issue:+ (#$issue)}" "${issue:+Refs #$issue

}Re-delivery of #$2: its squash merge was reverted on main after post-merge verification failed. This PR carries the same branch with the repair on top."
  pr="$SCHED_PR_NUM"
  if [[ ! "$pr" =~ ^[0-9]+$ ]]; then say "unit=$1 re-delivery PR for reverted #$2 not created yet (branch $branch)"; return 0; fi
  set_unit "$1" "$(hist pr-reopened "#$2 -> #$pr after merge revert") | .pr=$pr | del(.reopen_pr) | .reviewed_sha=null | .reviewed_pr_head=null$([[ "$branch" =~ $GATED_BRANCH_RE ]] && printf ' | .gated=true')"
  say "unit=$1 merge of #$2 was reverted -> re-delivered as PR #$pr"
}
approved_ci_repair_unchanged() { # unit-json head pr-head
  jqf -e --arg sha "$2" --arg pr_head "$3" '
    (.history // []) as $h
    | ([$h | to_entries[] | select(.value.stage | IN("review-approve", "review-request-changes", "review-block")) | .key] | max // -1) as $last_review
    | .reviewed_sha == $sha and .reviewed_pr_head == $pr_head
      and $last_review >= 0 and $h[$last_review].stage == "review-approve" and $h[$last_review].result == $sha
      and $h[-1].stage == "repair-delivered"
      and any($h[($last_review + 1):][]; .stage == "ci-test-red" or .stage == "ci-red")
  ' <<<"$1" >/dev/null
}
# A repair run whose PR head did not move is no delivered repair (2026-11-07, PR 5690: a run that stopped before its push was
# written repair-delivered, counted as a repair, and conflict triage re-flagged the same head before the no-push check ran).
# Unchanged heads that are expected stay delivered: an approved head whose CI went red after the approval (the repair concludes
# an infrastructure red and the scheduler reruns it, approved_ci_repair_unchanged), a round whose findings record is verified empty,
# and a report-only round: every blocking finding names the PR body or the delivery report in its `file` field (live values
# "(PR #5618 body)", "PR #4888 implementer report"), so the repair edits GitHub text and no commit can move the head (4741, 5544).
repair_unchanged_expected() { # unit-json head
  jqf -e --arg b "$2" '
    (.history // []) as $h
    | ([$h | to_entries[] | select(.value.stage | IN("review-approve", "review-request-changes", "review-block")) | .key] | max // -1) as $i
    | def report_only: type == "string" and (contains("/") | not) and test("^[(]?(PR|pull request)[^/]*(body|description|report)[)]?$|delivery[ -]report"; "i");
      if $i < 0 or $h[$i].result != $b then false
      elif $h[$i].stage == "review-approve" then any($h[($i + 1):][]; .stage == "ci-test-red" or .stage == "ci-red")
      elif $h[$i].stage == "review-request-changes" then
        ([$h[0:($i + 1)][] | select(.stage == "review-request-changes")] | length) as $round
        | ([(.review_findings // [])[] | select(.round == $round)] | last // null) as $f
        | $f != null and $f.block == "ok" and ($f.findings | type) == "array"
          and ((($f.findings | length) == 0 and ($f.all_findings | type) == "array" and ($f.all_findings | length) == 0)
            or (($f.findings | length) > 0 and all($f.findings[]; .file | report_only)))
          and (any($h[($i + 1):][]; .stage == "merge-conflict") | not)
      else false end' <<<"$1" >/dev/null
}
repair_head_class() { # unit workdir -> "<class> <head before the run>": changed | unchanged | unchanged-expected | unknown
  local u base pr branch now
  u="$(jqf -c --arg id "$1" '[.units[] | select(.id==$id)][0] // {}' "$UNITS")"
  base="$(jqf -r '[(.history // [])[] | select(.stage == "write-start" and .work_type == "repair")] | (last // {}) | .pr_head // empty' <<<"$u")"
  pr="$(jqf -r '.pr // empty' <<<"$u")"; branch="$(jqf -r '.branch // empty' <<<"$u")"
  if [[ ! "$base" =~ $SHA_RE || ! "$pr" =~ ^[0-9]+$ || "$(jqf -r '.lane // "pr"' <<<"$u")" == direct-main ]]; then echo "unknown -"; return 0; fi
  now=""; [[ -z "$2" || -z "$branch" ]] || now="$(timeout 30 git -C "$2" ls-remote origin "refs/heads/$branch" 2>/dev/null | cut -f1)"
  [[ "$now" =~ $SHA_RE ]] || now="$(pr_view "$pr" headRefOid)"
  [[ "$now" =~ $SHA_RE ]] || { echo "unknown $base"; return 0; }
  if [[ "$now" != "$base" ]]; then echo "changed $base"
  elif repair_unchanged_expected "$u" "$base"; then echo "unchanged-expected $base"
  else echo "unchanged $base"; fi
}
# A no-push round whose worker log or report shows the backend died (auth, quota, model_not_found, a failed turn): not the work's fault.
repair_backend_failure() { # worker-log report → the first matching line, empty when none
  # The worker's own classifier (bin/worker fatal_reason) prints "worker: fatal stderr pattern: ..."; prose about auth or quota in agent output does not match.
  { grep -hE -m1 '^(worker: )?(fatal stderr pattern|both backends failed)|model_not_found|AI_APICallError' "$1" 2>/dev/null
    grep -hE -m1 '^(worker: )?(fatal stderr pattern|both backends failed)|model_not_found' "$2" 2>/dev/null; } | head -1 | cut -c1-200
}
repair_run_filter() { # unit class head fresh-tokens [worker-log report delivered-head] -> jq filter: record the run; an unchanged head is repair-no-push, retried twice per head, then to the arbiter route
  local stage=rereview-pending n bf="" delivered_head="${7:-}" head_update=""
  if [[ "$2" == unchanged ]]; then
    n="$(jqf -r --arg id "$1" --arg h "head $3 " '[.units[] | select(.id==$id) | (.history // [])[] | select(.stage=="repair-no-push" and ((.result // "") | startswith($h)))] | length' "$UNITS")"
    (( n < 2 )) && stage=repair-pending
    bf="$(repair_backend_failure "${5:-/dev/null}" "${6:-/dev/null}")"
    echo "$(hist repair-no-push "head $3 unchanged after repair") | .history[-1].head_class=\"unchanged\" | .history[-1].fresh_tokens=${4:-null}${bf:+ | .history[-1].backend_failure=$(js "$bf")} | .stage=\"$stage\""
  else
    [[ "$delivered_head" =~ $SHA_RE ]] && head_update=" | .history[-1].head=$(js "$delivered_head")"
    echo "$(hist repair-delivered) | .history[-1].head_class=$(js "$2") | .history[-1].fresh_tokens=${4:-null}$head_update | .repair_hint=null | .stage=\"$stage\""
  fi
}
repair_pr_delivery_rejected_filter() {
  local id="$1" pr="$2" state="$3" branch="$4" pr_head="$5" pushed_head="$6" note issue recoveries head_tag new_branch
  case "$state" in
    MERGED) note="pushed to merged PR #$pr; open a new PR from origin/main" ;;
    CLOSED) note="pushed to closed PR #$pr; open a new PR from origin/main" ;;
    OPEN) note="pushed to PR #$pr; its head differs from the pushed SHA; open a new PR from origin/main" ;;
    *) note="could not verify PR #$pr delivery state; open a new PR from origin/main" ;;
  esac
  issue="$(unit_field "$id" '.issue // empty')"
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || issue="${id#issue-}"
  [[ "$issue" =~ ^[A-Za-z0-9._-]+$ ]] || issue="$(tr -c 'A-Za-z0-9._-' '-' <<<"$id" | sed 's/-$//')"
  recoveries="$(jqf -r --arg id "$id" '[(.units[] | select(.id==$id) | (.history // [])[] | select(.stage=="repair-pr-delivery-rejected"))] | length' "$UNITS")"
  [[ "$recoveries" =~ ^[0-9]+$ ]] || recoveries=0
  head_tag="${pushed_head:0:12}"
  [[ "$pushed_head" =~ $SHA_RE ]] || head_tag="${pr_head:0:12}"
  [[ -n "$head_tag" ]] || head_tag="${NOW_EPOCH:-0}"
  new_branch="agent/issue-$issue-recovered-$head_tag-$((recoveries + 1))"
  echo "$(hist repair-pr-delivery-rejected "$note") | .history[-1].pr=$pr | .history[-1].branch=$(js "$branch") | .history[-1].head=$(js "$pushed_head") | .history[-1].pr_state=$(js "$state") | .history[-1].pr_head=$(js "$pr_head") | .branch=$(js "$new_branch") | .pr=null | .approved_sha=null | .reviewed_sha=null | .reviewed_pr_head=null | .repair_hint=null | .author_dispositions_pending=false | .stage=\"implement-pending\" | .note=$(js "$note")"
}
# Circuit breaker on repeated identical outcomes (Nygard, Release It!): REPAIR_BREAKER_RUNS repair runs in a row that end on one
# head leave a further run nothing new to try (issue-5573: four terra repairs on e145d3f0, none pushed), so the unit parks for
# the next automatic arbiter pass, with the head, run count and final report evidence in its ledger note.
REPAIR_BREAKER_RUNS="${REPAIR_BREAKER_RUNS:-2}"
repair_breaker() { # unit report-file → parks the unit when its last repair runs all ended repair-no-push on the same head
  local u head n evidence result
  u="$(jqf -c --arg id "$1" '[.units[] | select(.id==$id)][0] // {}' "$UNITS")"
  # Row 977 (11-22: 7606, 7619 parked 05:42Z): after a report-gate recovery a round whose only gap is the report pushes nothing
  # by design; the report gate's same-reason count stops that loop, so the breaker leaves it alone; the recovery starts a new count.
  [[ -z "$(jqf -r 'select(any(.history[]?; .stage == "report-gate-recovered")) | .report_gate_fail.reason // empty' <<<"$u")" ]] || return 0
  head="$(jqf -r '(.history // [])[-1] // {} | select(.stage == "repair-no-push") | (.result // "") | capture("^head (?<sha>[0-9a-f]{40}) unchanged").sha? // empty' <<<"$u" 2>/dev/null)"
  [[ "$head" =~ $SHA_RE ]] || return 0
  n="$(jqf -r --arg r "head $head unchanged after repair" '[(.history // [])[] | select(.stage == "repair-no-push" or .stage == "repair-delivered" or .stage == "report-gate-recovered" or .stage == "repair-breaker-evidence")] | reverse
    | reduce .[] as $e ({n: 0, stop: false}; if .stop then . elif $e.stage == "repair-no-push" and $e.result == $r then .n += 1 else .stop = true end) | .n' <<<"$u")"
  [[ "$n" =~ ^[0-9]+$ ]] && (( n >= REPAIR_BREAKER_RUNS )) || return 0
  evidence="$(awk '/^```/ { fence = !fence; next } !fence && NF { last = $0 } END { print last }' "$2" 2>/dev/null | cut -c1-300)"
  result="head $head: $n consecutive repair runs ended on it without a push; last evidence: ${evidence:-none recorded}"
  cap_set_unit "$1" park "$result" "" "$(hist repair-breaker "$result") | .stage=\"parked\" | .parked_reason=\"repair-breaker\" | .unpark_condition=\"a supervisor decision\" | .parked_from_stage=\"repair-pending\" | .stop_loss_park_head=$(js "$head") | .repair_breaker_pending=true | .repair_breaker_head=$(js "$head") | .repair_breaker_waiting_for_evidence=false | .note=$(js "$result")" || return 1
  say "repair breaker unit=$1 head=${head:0:12} runs=$n -> parked"
}
REPAIR_DAGGER_PATH_RE="${REPAIR_DAGGER_PATH_RE:-^(packages|apps)/}"
repair_path_routes_to_dagger_suite() {
  local unit="$1" engine_dir focused_map footprint routed
  engine_dir="${ZF_ENGINE_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
  focused_map="$engine_dir/focused-test-paths.mjs"
  if [[ -f "$focused_map" ]] && command -v node >/dev/null 2>&1; then
    footprint="$(jqf -c '(.footprint // []) | map(select(type == "string"))' <<<"$unit")" || footprint='[]'
    if routed="$(ZF_REPO_DIR="${ZF_REPO_DIR:-.}" node "$focused_map" --routes-to-dagger-suite 2>/dev/null <<<"$footprint")"; then
      [[ "$routed" == true ]]
      return
    fi
  fi
  jqf -e --arg re "$REPAIR_DAGGER_PATH_RE" 'any((.footprint // [])[]?; type == "string" and test($re))' <<<"$unit" >/dev/null
}
container_runtime_missing() { # → 0 when the host probe says the runtime is missing; one probe per tick
  local rc=0
  if [[ -z "${TICK_CONTAINER_RUNTIME:-}" ]]; then
    timeout 30 bash -c 'source "$1" >/dev/null 2>&1 || exit 2; env_fault_probe env:test-gate:docker' _ "$SCHEDULER_AGENT_LIB" >/dev/null 2>&1 || rc=$?
    case "$rc" in 1|127) TICK_CONTAINER_RUNTIME=missing ;; *) TICK_CONTAINER_RUNTIME=ready ;; esac
  fi
  [[ "$TICK_CONTAINER_RUNTIME" == missing ]]
}
repair_runtime_admission() { # id unit-json → logs once when a container repair runs on a host with no runtime; always admits
  repair_path_routes_to_dagger_suite "$2" || return 0
  if ! container_runtime_missing; then
    [[ "$(jqf -r '.repair_runtime_refused // false' <<<"$2")" != true ]] || set_unit "$1" 'del(.repair_runtime_refused)'
    return 0
  fi
  if [[ "$(jqf -r '.repair_runtime_refused // false' <<<"$2")" != true ]]; then
    set_unit "$1" '.repair_runtime_refused=true' \
      && units_update '.admission_refusals["repair-no-container-runtime"] = ((.admission_refusals["repair-no-container-runtime"] // 0) + 1)'
    say "repair-runtime-missing unit=$1: admitted without a local container runtime; PR CI runs the Dagger gate"
  fi
  return 0 # 2026-11-08: refusing here never cleared on a host with no runtime (13 repairs held 3.5 h); the same-head breaker still stops a repair that cannot push
}
repair_failure_prompt() { # unit-json review-report -> failure evidence plus bounded prior-review context
  local u="$1" report="$2" hint prior_report prior_sections review_block='' finding_context='' disposition_context='' repair_context='' pr checks name link job job_json_file tmp i pid step_file log_file started=$SECONDS elapsed index=0
  local -a names=() links=() step_files=() log_files=() pids=()
  hint="$(jqf -r '.repair_hint // empty' <<<"$u")"
  [[ -z "$hint" ]] || printf '%s\n' "$hint"
  if [[ -n "$report" && -r "$SUP/$report" ]]; then
    if review_block="$(findings_block_of "$SUP/$report" 2>/dev/null)"; then
      finding_context="$(jqf -r '[.findings[] | "- \(.id): \(.summary // "(summary unavailable)")"] | join("\n")' <<<"$review_block")"
    fi
    disposition_context="$(review_dispositions_context "$u")" || disposition_context="" # optional context never blocks a repair
    if [[ -n "$finding_context$disposition_context" ]]; then
      # Bound the supplemental carry; the full report remains available below as failure evidence.
      finding_context="${finding_context:0:4000}"
      disposition_context="${disposition_context:0:4000}"
      repair_context="$(printf 'Previous review findings:\n%s\n%s' "$finding_context" "$disposition_context")"
      repair_context="${repair_context:0:8000}"
      printf '\n%s\n' "$repair_context"
    fi
  fi
  if incident_labels_match_json "$u" "${INCIDENT_LABELS:-$INCIDENT_DEFAULT_LABELS_JSON}"; then
    prior_report="$(jqf -r '.implementation_report // empty' <<<"$u")"
    [[ -z "$prior_report" || "$prior_report" == /* ]] || prior_report="$SUP/$prior_report"
    if [[ -n "$prior_report" && -r "$prior_report" ]]; then
      prior_sections="$(awk '
        /^## (root-cause|recurrence-guard|prior-art)[[:space:]]*$/ { inside=1; print; next }
        /^##[[:space:]]/ { inside=0 }
        inside { print }
      ' "$prior_report")" || return 1
      if [[ -n "$prior_sections" ]]; then
        printf '\nExisting incident report sections to preserve or update in the repair report; include all three required headings:\n%s\n' "$prior_sections"
      fi
    fi
  fi
  # Direct-main (non-product) units get the lander failure and its log tail, never CI test logs or a test request. Same lane test as dispatch-queue.sh.
  local direct=false stage=''
  if [[ "$(jqf -r '.lane // empty' <<<"$u")" == direct-main ]]; then
    direct=true
    local land_result land_log log_ok=false
    land_result="$(jqf -r '[.history // [] | .[] | select(.stage=="land-failed")] | last | .result // empty' <<<"$u")"
    land_log="$(jqf -r '.land_log // empty' <<<"$u")"
    [[ -n "$land_log" && -r "$SUP/$land_log" ]] && log_ok=true
    # No land evidence: fall through to the review report path below, so the repair still gets the findings.
    if [[ -n "$land_result" || "$log_ok" == true ]]; then
      [[ -z "$land_result" ]] || printf '\n直落 main 失败：%s\n' "$land_result"
      if [[ "$log_ok" == true ]]; then printf '落地日志末尾（%s）：\n' "$land_log"; tail -80 "$SUP/$land_log"; fi
      return 0
    fi
  fi
  # Direct-main never takes the CI log branch: without land evidence it falls through to the review report only.
  [[ "$direct" == true ]] || stage="$(jqf -r '.history[-1].stage // empty' <<<"$u")"
  case "$stage" in
    ci-red|ci-test-red)
      pr="$(jqf -r '.pr // empty' <<<"$u")"
      checks="$(repair_check_rows "$pr")" || checks='[]'
      tmp="$(mktemp -d)" || return 1
      # 失败 job 的元数据与日志有界并行取（GH_PARALLEL）。
      while IFS=$'\t' read -r name link; do
        job="${link##*/job/}"; [[ "$job" =~ ^[0-9]+$ ]] || continue
        step_file="$tmp/$index.steps"; log_file="$tmp/$index.log"
        names+=("$name"); links+=("$link"); step_files+=("$step_file"); log_files+=("$log_file")
        job_json_file="$tmp/$index.job.json"
        ({ ! declare -F aged_pr_admission_child_close >/dev/null || aged_pr_admission_child_close; }; unset GH_TOKEN
          gh_job_log_cached "$job" "$job_json_file" >"$log_file" || :
          [[ ! -s "$job_json_file" ]] || jqf -r '.steps[]? | select(.conclusion=="failure") | "Failing CI step: " + .name' "$job_json_file" >"$step_file"
        ) 2>/dev/null &
        pids+=("$!"); gh_par_throttle pids
        index=$((index + 1))
      done < <(jqf -r '.[] | select(.bucket=="fail") | [.name,.link] | @tsv' <<<"$checks")
      for pid in "${pids[@]}"; do wait "$pid" || :; done
      for i in "${!names[@]}"; do
        printf '\nFailing CI check: %s\n%s\n' "${names[$i]}" "${links[$i]}"
        cat "${step_files[$i]}" 2>/dev/null || true
        tail -80 "${log_files[$i]}" 2>/dev/null || true
      done
      rm -rf -- "$tmp"
      elapsed=$((SECONDS - started))
      (( elapsed >= 2 )) && say "dispatch detail repair_failure_evidence PR#$pr checks=${#names[@]} secs=${elapsed}s"
      ;;
    *)
      # Review findings come with the hint too (a hotpatch unit carries a hint and then gets REQUEST-CHANGES).
      if [[ -n "$report" && -r "$SUP/$report" ]]; then
        [[ -z "$hint" ]] || printf '\n评审报告 %s：\n' "$report"
        cat -- "$SUP/$report"
      elif [[ -z "$hint" ]]; then
        return 1
      fi
      ;;
  esac
  return 0
}

park_expiry_record_exit() {
  local id="$1" category="$2" action="$3" hours="$4" pending=''
  if [[ "$action" == arbiter ]]; then
    pending=" | .park_expiry_pending={category:$(js "$category"),hours:$hours}"
  fi
  set_unit "$id" "$(hist park-expiry-exit "category=$category action=$action") | del(.parked_reason,.unpark_condition,.issue_hold) $pending"
}
park_expiry_hold_live() (
  scheduler_scope_lib holds || return 2
  local id="$1" category="$2" issue="$3" now="$4" state repo issue_json hold record archived payload hand_owner owner_status expiry expiry_epoch unit key
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
  if ! declare -p ALL_STATE_LABELS >/dev/null 2>&1; then
    declare -F scheduler_lib_context >/dev/null 2>&1 || return 2
    scheduler_lib_context || return 2
  fi
  state="$(scheduler_issue_state "$issue" 2>/dev/null)" || return 2
  jqf -e '.state == "on-hold" and (.hold | type) == "object"' <<<"$state" >/dev/null 2>&1 || return 1
  repo="${REPO:-${ZF_REPO:-}}"
  [[ -n "$repo" ]] || return 2
  issue_json="$(issue_rest_view "$issue" "$repo" comments 2>/dev/null)" || return 2
  jqf -e '(.state | ascii_downcase) == "open" and (.labels | type) == "array"
    and any(.labels[]?; .name == "on-hold") and (.comments | type) == "array"' \
    <<<"$issue_json" >/dev/null 2>&1 || return 1
  hold="$(jqf -c '.hold' <<<"$state")" || return 2
  if jqf -e '.durable_record == true' <<<"$hold" >/dev/null 2>&1 \
    && hold_durable_record_valid "$hold"; then
    record="$hold"
  else
    record="$(hold_durable_record_from_issue "$issue" "$issue_json" 2>/dev/null)" || return 2
  fi
  hold_durable_record_valid "$record" || return 2
  expiry="$(jqf -r '.expires_at' <<<"$record")" || return 2
  expiry_epoch="$(jqf -nr --arg expiry "$expiry" 'try ($expiry | fromdateiso8601) catch empty')" || return 2
  [[ "$expiry_epoch" =~ ^[0-9]+$ ]] || return 2
  (( expiry_epoch > now )) || return 1
  if [[ "$category" == issue-held ]]; then
    unit="$(unit_field "$id" '.')" || return 2
    key="$(jqf -c '.issue_hold.key // empty' <<<"$unit")" || return 2
    [[ -n "$key" ]] || return 1
    jqf -e --argjson now "$now" '
      (.holder | type == "string" and length > 0 and ascii_downcase != "unknown")
      and (.kind | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]*$") and . != "backfill")
      and (.release_condition | type == "string" and length > 0)
      and (.expires_at | type == "string" and (try fromdateiso8601 catch null) > $now)
    ' <<<"$key" >/dev/null 2>&1 || return 1
    jqf -e --argjson key "$key" '
      .holder == $key.holder and .kind == $key.kind
      and .release_condition == $key.release_condition and .expires_at == $key.expires_at
      and .created_at == $key.created_at
    ' <<<"$record" >/dev/null 2>&1 || return 1
  fi
  hand_owner="$(hold_hand_owner_from_record "$record" 2>/dev/null || true)"
  if [[ -n "$hand_owner" ]]; then
    owner_status=0
    hold_hand_owner_is_live "$hand_owner" "$now" || owner_status=$?
    case "$owner_status" in
      0) ;;
      1) return 1 ;;
      *) return 2 ;;
    esac
  fi
  if [[ "$(jqf -r '.durable_record == true' <<<"$hold")" == true ]]; then
    archived="$(hold_durable_record_from_issue "$issue" "$issue_json" 2>/dev/null)" || return 2
    payload="$(hold_durable_record_payload "$hold")" || return 2
    jqf -e --argjson expected "$payload" '. == $expected' <<<"$archived" >/dev/null 2>&1 || return 2
  fi
  return 0
)
park_expiry_owner_session_live() {
  local id="$1" unit session_ids worker status found=false uncertain=false
  unit="$(unit_field "$id" '.')" || return 2
  session_ids="$(jqf -c 'if (.session_ids | type) == "object" then [.session_ids[] | select(type == "string" and length > 0)] else [] end' <<<"$unit")" || return 2
  jqf -e 'type == "object" and (.workers | type) == "array"' "$WORKERS" >/dev/null 2>&1 || return 2
  declare -F harvest_worker_alive >/dev/null 2>&1 || return 2
  while IFS= read -r worker; do
    [[ -n "$worker" ]] || continue
    found=true
    status=0
    harvest_worker_alive "$worker" || status=$?
    case "$status" in
      0) return 0 ;;
      1) ;;
      *) uncertain=true ;;
    esac
  done < <(jqf -c --arg id "$id" --argjson session_ids "$session_ids" '
    .workers[] | select((.unit == $id or ((.session_id // "") as $sid | ($session_ids | index($sid)) != null))
      and .harvested != true and .lease_expired != true)
  ' "$WORKERS")
  [[ "$uncertain" != true ]] || return 2
  [[ "$found" != true ]] || return 1
  return 1
}
park_expiry_reset_age() {
  local id="$1" now="$2" parked_at
  parked_at="$(jqf -nr --argjson now "$now" '$now | todate')" || return 1
  set_unit "$id" ".parked_at=$(js "$parked_at")"
}
park_expiry_exit_count() {
  jqf -r 'if (.history | type) == "array" then [.history[] | select(.stage == "park-expiry-exit")] | length else 0 end' <<<"$1"
}
park_expiry_rows() {
  local now="$1" limits="$2" ids="$3"
  jqf -r --argjson now "$now" --argjson limits "$limits" --argjson ids "$ids" '
    def park_epoch($category):
      (if (.history | type) == "array" then .history else [] end) as $history
      | ([$history[] | select(
          if $category == "session-owned" then .stage == "session-owned-release"
          elif $category == "issue-held" then .stage == "supervisor-issue-held"
          elif $category == "on-hold" then .stage == "size-recut-held"
          elif $category == "ticket-stop-loss" or $category == "recut-children" then .stage == "supervisor-budget-park"
          elif $category == "dep-dead-repeat" then .stage == "supervisor-park"
          else false end
        ) | .at | select(type == "string") | (try fromdateiso8601 catch null) | select(. != null)] | last // null) as $parked_epoch
      | (try (.parked_at | fromdateiso8601) catch null) as $reset_epoch
      | if $reset_epoch != null and ($parked_epoch == null or $reset_epoch > $parked_epoch) then $reset_epoch
        elif $parked_epoch != null then $parked_epoch
        else (
          ($history[0] | if type == "object" then .at else null end) as $first_at
          | if ($first_at | type) == "string" then (try ($first_at | fromdateiso8601) catch null) else null end
        )
        end;
    .units[] | select(.stage == "parked") | (.parked_reason // "") as $category
    | select($limits | has($category))
    | select(($ids | length) == 0 or (.id as $id | ($ids | index($id)) != null))
    | park_epoch($category) as $park_epoch
    | (if $park_epoch == null then -1 else $now - $park_epoch end) as $age
    | select($age > ($limits[$category] * 3600))
    | [.id,$category,$limits[$category]] | @tsv' "$UNITS"
}
park_expiry_arbiter() {
  local id="$1" category="$2" hours="$3" note unit entries arbiter_runs
  if [[ "$SUPERVISOR_ARBITER" != true ]]; then
    if [[ "$category" == session-owned ]]; then
      note="park expiry after ${hours}h: session-owned; owner session is inactive; sent to supervisor arbiter"
      SUPERVISOR_CAP_TRIAGE=true to_supervisor "$id" "$note" || return 1
      park_expiry_record_exit "$id" "$category" arbiter "$hours"
      return $?
    fi
    park_expiry_close_not_planned "$id" "$category" "$hours" true
    return $?
  fi
  if [[ "$SUPERVISOR_CAP_TRIAGE" != true ]]; then
    unit="$(unit_field "$id" '.')" || return 1
    entries="$(supervisor_entries "$id")" || return 1
    arbiter_runs="$(jqf -r '(.history // []) as $h | ([$h | to_entries[] | select(.value.stage == "supervisor-arbiter-round") | .key] | max // -1) as $r | [$h[$r + 1:][] | select(.stage == "supervisor-arbiter")] | length' <<<"$unit")" || return 1
    if (( entries >= 2 || arbiter_runs >= 2 )); then
      park_expiry_close_not_planned "$id" "$category" "$hours" true
      return $?
    fi
  fi
  note="park expiry after ${hours}h: $category; sent to supervisor arbiter"
  SUPERVISOR_CAP_TRIAGE=true to_supervisor "$id" "$note" || return 1
  park_expiry_record_exit "$id" "$category" arbiter "$hours"
}
park_expiry_close_not_planned() {
  local id="$1" category="$2" hours="$3" record_exit="$4" issue pr pr_state repo state comment issue_state action reason history limit_reason="${5:-}"
  [[ -z "$limit_reason" ]] || limit_reason="Park-expiry limit reached: $limit_reason; the unit is closed as not planned to stop another expiry cycle."
  issue="$(unit_field "$id" '.issue // empty')"
  if [[ ! "$issue" =~ ^[1-9][0-9]*$ ]]; then
    comment="Automated park expiry: the $category park exceeded its configured ${hours}h limit and has no linked issue. Closing the orphaned unit ends the indefinite wait."
    [[ -z "$limit_reason" ]] || comment="$comment $limit_reason"
    if [[ "$record_exit" == true ]]; then history="$(hist park-expiry-exit "category=$category action=orphan-closed")"
    elif [[ "$record_exit" == limit ]]; then history="$(hist park-expiry-limit-close "category=$category action=close-not-planned limit=2 reason=$limit_reason")"
    else history="$(hist supervisor-close "park expiry arbiter outcome required human input; automatically closed not planned")"; fi
    set_unit "$id" "$history | .stage=\"closed\" | .note=$(js "$comment") | del(.parked_reason,.unpark_condition,.issue_hold,.blocked_on,.dep_wait_delivery,.park_expiry_pending)"
    return $?
  fi
  repo="${REPO:-${ZF_REPO:-}}"
  [[ -n "$repo" ]] || return 1
  state="$(gh issue view "$issue" --repo "$repo" --json state,stateReason 2>/dev/null)" || return 1
  comment="Automated park expiry: the $category park exceeded its configured ${hours}h limit. Closing this issue as not planned ends the indefinite wait."
  [[ -z "$limit_reason" ]] || comment="$comment $limit_reason"
  issue_state="$(jqf -r '.state // empty' <<<"$state")"
  case "$issue_state" in OPEN|CLOSED) ;; *) return 1 ;; esac
  action=close-not-planned; reason='not planned'
  pr="$(unit_field "$id" '.pr // empty')"
  if [[ "$pr" =~ ^[1-9][0-9]*$ ]]; then
    pr_state="$(tick_pr_state "$pr" 2>/dev/null)" || return 1
    case "$pr_state" in
      OPEN) [[ "$category" == session-owned || "$record_exit" == limit ]] || gh pr close "$pr" --comment "$comment" >/dev/null 2>&1 || return 1 ;;
      CLOSED) ;;
      MERGED)
        if [[ "$record_exit" != limit ]]; then
          action=pr-already-merged; reason=completed
          comment="Automated park expiry: the linked PR #$pr is merged. Closing issue #$issue as completed ends the stale park."
        fi
        ;;
      *) return 1 ;;
    esac
  fi
  if [[ "$issue_state" == OPEN ]]; then
    gh issue close "$issue" --repo "$repo" --reason "$reason" --comment "$comment" >/dev/null 2>&1 || return 1
  else
    comment="The GitHub issue was already closed when its $category park expired. The scheduler closed this unit without reopening the issue."
    gh issue comment "$issue" --repo "$repo" --body "$comment" >/dev/null 2>&1 || return 1
    action=issue-already-closed
  fi
  if [[ "$record_exit" == true ]]; then history="$(hist park-expiry-exit "category=$category action=$action")"
  elif [[ "$record_exit" == limit ]]; then history="$(hist park-expiry-limit-close "category=$category action=$action limit=2 reason=$limit_reason")"
  else history="$(hist supervisor-close "park expiry arbiter outcome required human input; automatically closed not planned")"; fi
  set_unit "$id" "$history | .stage=\"closed\" | .note=$(js "$comment") | del(.parked_reason,.unpark_condition,.issue_hold,.blocked_on,.dep_wait_delivery,.park_expiry_pending)"
}
park_expiry_pending_close_not_planned() {
  local id="$1" pending category hours
  pending="$(unit_field "$id" '.park_expiry_pending // empty')" || return 1
  [[ -n "$pending" ]] || return 1
  category="$(jqf -r '.category // empty' <<<"$pending")" || return 1
  hours="$(jqf -r '.hours // empty' <<<"$pending")" || return 1
  park_expiry_close_not_planned "$id" "$category" "$hours" false
}
park_expiry_recut() {
  local id="$1" category="$2" hours="$3" issue state
  issue="$(unit_field "$id" '.issue // empty')"
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || { park_expiry_arbiter "$id" "$category" "$hours"; return $?; }
  state="$(scheduler_issue_state "$issue" 2>/dev/null)" || return 1
  jqf -e 'type == "object"' <<<"$state" >/dev/null || return 1
  if size_recut_has_children "$state"; then
    set_unit "$id" '.recut_routed=true' || return 1
  fi
  supervisor_budget_recut "$id" "park expiry after ${hours}h: recut-children" null \
    "park expiry recut route failed" "expired recut-children park" park-expiry-recut-park park-expiry-recut true false || return 1
  [[ "$(unit_field "$id" '.stage // empty')" == parked ]] && { park_expiry_arbiter "$id" "$category" "$hours"; return $?; }
  park_expiry_record_exit "$id" "$category" recut "$hours"
}
park_expiry_sweep() {
  local now="$1" limits="$2" expired expired_ids id category limit hours rc=0 hold_status owner_status unit exit_count
  jqf -e --argjson now "$now" --argjson limits "$limits" \
    '($now | type == "number" and . > 0 and . == floor) and ($limits | type == "object" and all(["session-owned","issue-held","on-hold","ticket-stop-loss","recut-children","dep-dead-repeat"][]; . as $reason | ($limits[$reason] | type == "number" and . > 0 and . == floor)))' \
    <<<"null" >/dev/null || return 2
  expired="$(park_expiry_rows "$now" "$limits" '[]')" || return 1
  [[ -n "$expired" ]] || return 0
  expired_ids="$(jqf -Rsc 'split("\n") | map(select(length > 0) | split("\t")[0])' <<<"$expired")" || return 1
  expired="$(park_expiry_rows "$now" "$limits" "$expired_ids")" || return 1
  while IFS=$'\t' read -r id category limit; do
    [[ -n "$id" ]] || continue
    hours="$limit"
    if [[ "$category" == session-owned ]]; then
      owner_status=0
      park_expiry_owner_session_live "$id" || owner_status=$?
      case "$owner_status" in
        0) park_expiry_reset_age "$id" "$now" || rc=1; continue ;;
        1) ;;
        *) rc=1; continue ;;
      esac
    fi
    if [[ "$category" == issue-held || "$category" == on-hold ]]; then
      issue="$(unit_field "$id" '.issue // empty')"
      hold_status=0
      park_expiry_hold_live "$id" "$category" "$issue" "$now" || hold_status=$?
      case "$hold_status" in
        0) continue ;;
        1) ;;
        *) rc=1; continue ;;
      esac
    fi
    unit="$(unit_field "$id" '.')" || { rc=1; continue; }
    exit_count="$(park_expiry_exit_count "$unit")" || { rc=1; continue; }
    if (( exit_count >= 2 )); then
      park_expiry_close_not_planned "$id" "$category" "$hours" limit "$exit_count park-expiry-exit entries reached limit=2" || rc=1
      continue
    fi
    case "$category" in
      session-owned|ticket-stop-loss) park_expiry_arbiter "$id" "$category" "$hours" || rc=1 ;;
      issue-held|on-hold|dep-dead-repeat) park_expiry_close_not_planned "$id" "$category" "$hours" true || rc=1 ;;
      recut-children) park_expiry_recut "$id" "$category" "$hours" || rc=1 ;;
    esac
  done <<< "$expired"
  return "$rc"
}
