triage_precut_brief() {
  local STATE="$1" MODEL_STATE="$2" BRIEF="$3"
  printf '%s' "**这张票是切好的执行票（/to-tickets 产出），直接进入无人值守流水线，不重新分诊。** 本条评论只是机器测量——包范围、影响面和风险读数——供实现和评审使用；票的状态由阶梯规则决定（本次：${STATE}），不由这条评论的措辞决定。模型原本给出的分诊意见是 \`$MODEL_STATE\`，已按规则忽略。

$BRIEF"
}

triage_downgraded_brief() {
  local N="$1" RISK_CLASS="$2" LEVEL="$3" PHASE="$4" BRIEF="$5"
  printf '%s' "**Downgraded from \`ready-for-agent\`, routed to the advisor.** This triage run classified issue #$N as risk_class=$RISK_CLASS, level=$LEVEL under AGENT_PHASE=$PHASE, which is outside this phase's autonomy set — the wrapper did not dispatch it unattended. An advisor pass will look at it next.

$BRIEF"
}

triage_release_obligation() {
  jq --arg location "$1" --arg reason "$2" '
    .external_deliverable = {required:false,location:"",reason:""}
    | .ops_acceptance_after_release = {required:true,location:$location,reason:$reason,status:"pending",owner:"release-acceptance"}
  '
}

triage_release_brief() {
  printf '**Ops acceptance after release (owner: release/acceptance stage).** Verify the deployed product at `%s`: %s\n\n%s' "$1" "$2" "$3"
}

manual_triage_submission() {
  local snapshot="$1" main work
  main="$(gh api "repos/$REPO/git/ref/heads/main" --jq '.object.sha')" || return 1
  [[ "$main" == "$(git -C "$WT" rev-parse HEAD)" && "$main" == "$(git -C "$REPO_DIR" rev-parse origin/main)" ]] || {
    echo 'manual triage: refresh origin/main first' >&2
    return 1
  }
  work="$(model_policy dispatch-identity work)" || return 1
  [[ "$work" == "$TRIAGE_IDENTITY" ]] || return 1
  python3 -I -B "$_AGENT_LIB_DIR/manual-triage.py" "$MANUAL_MODE" "$REPO" "$N" "$main" "$REPO_DIR" "$AGENT_HOME" \
    "$work" "$MANUAL_SCOPE" "$PROMPT_FILE" "$(zf_config_file prompts/triage.schema.json)" "$(state_file "$N")" \
    tracker on-hold "${ALL_STATE_LABELS[@]}" 3<<<"$snapshot" 4<<<"$PRS_JSON"
}

manual_triage_accept() (
  local lock_fd latest verified patch skip=0 ownership=0
  local advisor_fd
  if jq -e '.manual_triage | has("supplement_sha256")' <<< "$MANUAL_SUBMISSION" >/dev/null; then
    try_lock_nonblocking "$(advisor_ticket_lock_file "$N")" advisor_fd || exit 1
  fi
  state_lock_take "$N" lock_fd || exit 1
  issue_verdict_snapshot_guard "$N" "$ISSUE_JSON" || exit 1
  triage_read_live_prs
  [[ "$PR_QUERY_OK" == 1 ]] || exit 1
  latest="$(gh_issue_view_or_wait triage "$N" "$REPO" number,title,body,author,comments,createdAt,updatedAt,labels,state)" || exit 1
  verified="$(manual_triage_submission "$latest")" || exit 1
  [[ "$verified" == "$MANUAL_SUBMISSION" ]] || exit 1
  model_policy identity advisor >/dev/null || exit 1
  patch="$(jq -c --slurpfile triage <(printf '%s\n' "$RESULT") --argjson precut "$PRECUT" '
    {manual_triage,required_test_paths} + ($triage[0] | .model_state=.state | del(.state) | .precut=($precut==1))
  ' <<< "$verified")" || exit 1
  if [[ "$(jq -r '.stage' <<< "$verified")" == ready-for-agent ]]; then
    if jq -e '.manual_triage | has("supplement_sha256")' <<< "$verified" >/dev/null; then
      patch="del(.guarded,.guarded_at,.guard_reason,.advisor_last_verdict,.advisor_decision,.advisor_degraded,.advisor_model_used,.advisor_plan) | . + $patch"
    else
      patch=". + $patch"
    fi
    patch="$(advisor_new_episode_filter) | $patch"
  else
    skip=1
    patch="$(model_policy_complete_filter triage) | . + $patch"
  fi
  scheduler_issue_unit_inflight "$N" || ownership=$?
  [[ "$ownership" == 1 ]] || { echo 'manual triage: scheduler ownership changed or unavailable' >&2; exit 1; }
  if jq -e '.manual_triage | has("supplement_sha256")' <<< "$verified" >/dev/null; then
    [[ "$(gh api "repos/$REPO/git/ref/heads/main" --jq '.object.sha')" == "$(jq -r .manual_triage.approval <<< "$verified")" ]] || exit 1
  fi
  issue_transition "$N" needs-advisor triage-verdict "$patch" "$skip" "$latest"
)
