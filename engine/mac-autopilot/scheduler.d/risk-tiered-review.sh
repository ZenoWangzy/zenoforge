risk_tiered_review_script() { printf '%s/../risk-tiered-review.mjs' "$(dirname -- "${BASH_SOURCE[0]}")"; }

risk_tiered_review_try_skip() {
  local id="$1" unit="$2" repo="$3" sha="$4" pr_head="$5" base output status self_sha decision checks paths names
  status="$(jqf -r '.self_check_status // empty' <<<"$unit")"
  self_sha="$(jqf -r '.self_check_sha // empty' <<<"$unit")"
  output="$(jqf -r '.self_check_output // empty' <<<"$unit")"
  [[ "$status" == pass && "$self_sha" == "$sha" && -s "$output" ]] || return 1
  base="$(git -C "$repo" merge-base refs/remotes/origin/main "$sha" 2>/dev/null)" || return 1
  [[ "$base" =~ $SHA_RE ]] || return 1
  decision="$(node "$(risk_tiered_review_script)" --decision --repo "$repo" --base "$base" --head "$sha" \
    --check-output "$output" --status "$status" --self-check-sha "$self_sha" \
    --invalidations "$SUP/risk-tiered-review-invalidations.json" --units "$UNITS" --archive "$UNITS_ARCHIVE" \
    --archive-cache "$SUP/risk-tiered-review-archive-window.json" 2>/dev/null)" || return 1
  jqf -e '.eligible == true' <<<"$decision" >/dev/null || return 1
  checks="$(jqf -c '.checks' <<<"$decision")" || return 1
  paths="$(jqf -c '.paths' <<<"$decision")" || return 1
  names="$(jqf -r '[.checks[] | "\(.kind):\(.name)"] | join(", ")' <<<"$decision")" || return 1
  set_unit "$id" "$(hist review-skip "$sha") | .history[-1].paths=$paths | .history[-1].checks=$checks | .approved_sha=$(js "$sha") | .reviewed_sha=$(js "$sha") | .reviewed_pr_head=$(js "$pr_head") | .stale_base_hop_used=false | del(.behind_main_hops,.stale_hops) | .stage=\"ready-to-merge\" | .ready_since=(.ready_since // $NOW_EPOCH)" || return 1
  post_approved_status "$id" "$pr_head"
  say "risk-tiered-review: skipped unit=$id head=$sha checks=$names"
  return 0
}

review_approve_unit() {
  local unit="$1" workdir="$2" sha="$3" pr_head="$4" reviewed="$5" stages eval_reason="" eval_tree="" safe_id label="" report gate
  if stages="$(decision_eval_stages "$workdir" "$sha")"; then
    :
  else
    stages='triage advisor implement review end-to-end'
    eval_reason='candidate diff unavailable; eval reports every stage'
  fi
  if [[ -n "${stages//[[:space:]]/}" ]]; then
    eval_tree="$(git -C "$workdir" rev-parse "$sha^{tree}" 2>/dev/null)" || eval_tree=""
    if [[ -z "$eval_tree" ]]; then
      stages='triage advisor implement review end-to-end'
      eval_reason='candidate tree unavailable; eval reports every stage'
    fi
    safe_id="$(tr -c 'A-Za-z0-9._-' '-' <<<"$unit" | sed 's/-$//')"
    report="eval-gate-${safe_id}-${eval_tree:-pending}.json"
    [[ -z "$eval_tree" ]] || label="gate-$eval_tree"
    gate="$(jqf -cn --arg sha "$sha" --arg pr_head "$pr_head" --arg tree "$eval_tree" \
      --arg label "$label" --arg workdir "$workdir" --arg report "$report" --arg reason "$eval_reason" --arg stages "$stages" \
      '{status:"pending",sha:$sha,pr_head:$pr_head,tree:$tree,label:$label,workdir:$workdir,report:$report,stages:($stages | split(" ") | map(select(length>0)))} + (if $reason=="" then {} else {reason:$reason} end)')"
    set_unit "$unit" "$(hist review-approve "$sha") | $reviewed | .approved_sha=$(js "$sha") | .stale_base_hop_used=false | del(.behind_main_hops,.stale_hops) | .ready_since=(.ready_since // $NOW_EPOCH) | .eval_gate=$gate | .stage=\"ready-to-merge\""
    post_approved_status "$unit" "$pr_head"
    say "review approved unit=$unit sha=$sha; eval reporting stages=$(tr ' ' ',' <<<"${stages% }") runs alongside delivery"
  else
    set_unit "$unit" "$(hist review-approve "$sha") | $reviewed | .approved_sha=$(js "$sha") | .stale_base_hop_used=false | del(.behind_main_hops,.stale_hops) | .ready_since=(.ready_since // $NOW_EPOCH) | del(.eval_gate) | .stage=\"ready-to-merge\""
    post_approved_status "$unit" "$pr_head"
  fi
}

final_fix_due() {
  jqf -e '(.merge_rebase_pending // false) != true
    and ([(.history // [])[].stage | select(IN("review-approve", "review-request-changes", "review-block"))]
      | last == "review-request-changes" and (map(select(. == "review-request-changes")) | length) == 2)' <<<"$1" >/dev/null 2>&1
}

final_fix_delivered_head() {
  jqf -r '[(.history // [])[] | select(.stage | IN("review-approve", "review-request-changes", "review-block", "arbiter-review", "repair-delivered", "repair-no-push"))]
    | select((map(select(.stage == "review-request-changes")) | length) == 2)
    | last | select(.stage == "repair-delivered" and .head_class == "changed") | .head // empty' <<<"$1" 2>/dev/null
}

final_fix_prompt_rule() {
  final_fix_due "$1" || return 0
  printf '%s' $'\n【最后一次返修】你是这个单元的评审模型，这张票已经被打回两次，不再交还给原来的实现者。由你直接改完报告里每一条 open 发现，逐条写 disposition。你推送之后不再评审，由 PR CI（测试、lint、typecheck）决定能否合并，所以不要把任何一条留给下一轮。'
}

pick_repair_for_unit() {
  final_fix_due "$1" || { pick implement "$1"; return $?; }
  pick_review_for_unit "$1" || return 1
  PICK_HARD=false PICK_REASON=reviewer-final-fix PICK_ROUTE_PROVIDER="$PICK_PROVIDER"
}

final_fix_accept() {
  local id="$1" unit="$2" workdir="$3" sha="$4" pr_head="$5" delivered label
  delivered="$(final_fix_delivered_head "$unit")"
  [[ "$delivered" =~ $SHA_RE ]] && git -C "$workdir" merge-base --is-ancestor "$delivered" "$sha" 2>/dev/null || return 1
  [[ -z "$(decision_log_gate_reason "$unit")$(how_why_gate_reason "$unit")$(incident_report_gate_reason "$unit" "" "$workdir" "$pr_head")" ]] || return 1
  label="$(engine_override_approved_label "$CFG")"
  [[ "$(engine_override_review_verdict "$(jqf -r '.pr // empty' <<<"$unit")" "$label" "$workdir" "$sha" READY)" == READY ]] || return 1
  ! review_proof_blocks "$(review_proof_result "$unit" "$workdir" "$sha")" || return 1
  review_approve_unit "$id" "$workdir" "$sha" "$pr_head" ".history[-1].final_fix=true | .reviewed_sha=$(js "$sha") | .reviewed_pr_head=$(js "$pr_head")"
  say "final-fix approved unit=$id head=$sha: no further review after the second request-changes; PR CI decides the merge"
}

risk_tiered_review_body() {
  local unit="${1:-}" event names sha
  event="$(jqf -c '[(.history // [])[] | select(.stage == "review-skip")] | last // empty' <<<"$unit")"
  [[ -n "$event" && "$event" != null ]] || return 0
  sha="$(jqf -r '.result // ""' <<<"$event")"
  names="$(jqf -r '[.checks[]? | "\(.kind):\(.name)"] | join(", ")' <<<"$event")"
  printf '\n\n## review\nReview skipped for covered, green, small diff at %s. Checks: %s.\n' "$sha" "$names"
}

risk_tiered_review_record_escape() {
  local unit="$1" base="$2" head="$3" id hotpatch invalidations issue path unit_id paths_json recorded escape_event
  id="$(jqf -r '.id // empty' <<<"$unit")"
  hotpatch="$(jqf -r '.hotpatch // false' <<<"$unit")"
  if [[ "$hotpatch" != true ]] && ! incident_labels_match_json "$unit" "${INCIDENT_LABELS:-$INCIDENT_DEFAULT_LABELS_JSON}"; then return 0; fi
  recorded="$(unit_field "$id" '.risk_tiered_escape_recorded_sha // empty')"
  [[ "$recorded" != "$head" ]] || return 0
  base="$(git -C "$ROOT" merge-base "$base" "$head" 2>/dev/null)" || return 1
  invalidations="$(node "$(risk_tiered_review_script)" --record-escape --repo "$ROOT" --base "$base" --head "$head" \
    --invalidations "$SUP/risk-tiered-review-invalidations.json" 2>/dev/null)" || return 1
  paths_json="$(jqf -c '[.paths[].path] | unique' <<<"$invalidations")" || return 1
  issue="$(jqf -r '.issue // empty' <<<"$unit")"
  recorded="$(unit_field "$id" '[.history[]? | select(.stage == "merged")] | last.at // ""')"
  escape_event="issue=$issue head=$head"
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    while IFS= read -r unit_id; do
      [[ -n "$unit_id" ]] || continue
      unit_id="${unit_id//$'\r'/}"
      scheduler_lock_yield_between_units || return 1
      set_unit "$unit_id" "$(hist review-skip-escape "$escape_event path=$path") | .history[-1].paths=[$(js "$path")]" || return 1
    done < <(jqf -r --arg id "$id" --arg path "$path" --arg at "$recorded" --arg event "$escape_event path=$path" '.units[] as $u | select($u.id != $id
      and any($u.history[]?; .stage == "merged" and .at <= $at)
      and any($u.history[]?; .stage == "review-skip" and .result == $u.approved_sha and .at <= $at and ((.paths // []) | index($path) != null))
      and (any($u.history[]?; .stage == "review-skip-escape" and .result == $event) | not)) | $u.id' "$UNITS")
  done < <(jqf -r '[.paths[]?.path] | unique | .[]' <<<"$invalidations")
  set_unit "$id" ".risk_tiered_escape_recorded_sha=$(js "$head")"
  say "risk-tiered-review: escape paths recorded unit=$id head=$head paths=$paths_json"
}
