#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT
target="$tmp/target/.zenoforge"
pack="$tmp/pack"
mkdir -p "$target/prompts" "$pack/prompts"
printf 'target batch prompt\n' > "$target/prompts/advisor-batch.md"
printf 'pack batch prompt\n' > "$pack/prompts/advisor-batch.md"
printf 'target single prompt\n' > "$target/prompts/advisor.md"
printf 'pack single prompt\n' > "$pack/prompts/advisor.md"
printf '{"target":true}\n' > "$target/prompts/advisor.schema.json"
printf '{"pack":true}\n' > "$pack/prompts/advisor.schema.json"
cat > "$target/night.json" <<'JSON'
{"advisor":{"provider":"web-advisor-provider","prompts":{"single":"prompts/advisor.md","batch":"prompts/advisor-batch.md"},"schemas":{"single":"prompts/advisor.schema.json"},"labels":{"queue":"target-queue","priority":"target-priority"}}}
JSON
cat > "$pack/night.json" <<'JSON'
{"advisor":{"provider":"unused-provider","prompts":{"single":"prompts/pack.md","batch":"prompts/pack-batch.md"},"schemas":{"single":"prompts/pack.schema.json"},"labels":{"queue":"pack-queue","priority":"pack-priority"}}}
JSON
printf 'pack single prompt\n' > "$pack/prompts/pack.md"
printf 'pack batch prompt\n' > "$pack/prompts/pack-batch.md"
printf '{"pack":true}\n' > "$pack/prompts/pack.schema.json"

ZF_CONFIG_ROOT="$target" ZF_PACK_DIR="$pack" bash -c '
  source "$1/advisor-config.sh"
  model_policy() { [[ "$1 $2" == "identity advisor" ]] && printf "web:fixture-model\\n"; }
  advisor_provider_ready
  [[ "$(advisor_prompt_file batch)" == "$ZF_CONFIG_ROOT/prompts/advisor-batch.md" ]]
  [[ "$(advisor_prompt_file single)" == "$ZF_CONFIG_ROOT/prompts/advisor.md" ]]
  [[ "$(advisor_schema_file single)" == "$ZF_CONFIG_ROOT/prompts/advisor.schema.json" ]]
  [[ "$(advisor_queue_label)" == target-queue ]]
  [[ "$(advisor_priority_label)" == target-priority ]]
  grep -Fq "target batch prompt" "$(advisor_prompt_file batch)"
  ! grep -Fq "pack batch prompt" "$(advisor_prompt_file batch)"
' _ "$script_dir"

eval "$(sed -n '/^advisor_batch_capture_provider_diagnostics() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_poll_provider_job() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
source "$script_dir/lib.sh"
source "$script_dir/providers/web-advisor-provider.sh"
LOG_DIR="$tmp/logs"
ADVISOR_TICK_ID="fixture-tick"
WEB_ADVISOR_PROVIDER_JOB_DIR="$tmp/jobs"
BATCH_JOB_ID="fixture-job"
mkdir -p "$LOG_DIR" "$WEB_ADVISOR_PROVIDER_JOB_DIR"
ADVISOR_BATCH_QUOTED_TEXT_CHARS_MAX=512
eval "$(sed -n '/^advisor_batch_trim_prompt_comments() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_trim_failure_evidence() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_trim_prompt_state() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
comment_fill="$(printf 'x%.0s' {1..3800})"
human_fill="$(printf 'h%.0s' {1..2000})"
first_banner_fill="$(printf 's%.0s' {1..2200})"
second_banner_fill="$(printf 's%.0s' {1..1600})"
normal_fill="$(printf 'n%.0s' {1..22000})"
raw_request="$tmp/raw-request.txt"
trimmed_request="$tmp/trimmed-request.txt"
outlier_blocks="$tmp/outlier-blocks.txt"
: > "$outlier_blocks"
PHASE=advisor
REPO_DIR="$script_dir"
INDEX_FRESHNESS_NOTE="refreshed immediately before this prompt was built; treat it as up to date"
advisor_batch_start_request "$raw_request" "$PHASE" "$REPO_DIR" "$REPO_DIR" \
  "$INDEX_FRESHNESS_NOTE" "$script_dir/prompts/advisor-batch.md" "$script_dir/prompts/advisor.md"
advisor_batch_start_request "$trimmed_request" "$PHASE" "$REPO_DIR" "$REPO_DIR" \
  "$INDEX_FRESHNESS_NOTE" "$script_dir/prompts/advisor-batch.md" "$script_dir/prompts/advisor.md"
for issue_number in 930101 930102 930103 930104 930105 930106 930107 930108 930109 930110 930111 930112; do
  raw_issue_file="$tmp/raw-issue-$issue_number.json"
  raw_state_file="$tmp/raw-state-$issue_number.json"
  trimmed_issue_file="$tmp/trimmed-issue-$issue_number.json"
  trimmed_state_file="$tmp/trimmed-state-$issue_number.json"
  if [[ "$issue_number" == 930101 || "$issue_number" == 930102 ]]; then
    if [[ "$issue_number" == 930101 ]]; then
      banner_count=30
      banner_fill="$first_banner_fill"
    else
      banner_count=29
      banner_fill="$second_banner_fill"
    fi
    brief="CURRENT_BRIEF_$issue_number"
    for ((banner_index = 0; banner_index < banner_count; banner_index++)); do
      brief+=$'\n---\n\nSUPERSEDED_BANNER_'
      brief+="$issue_number"
      brief+="$banner_fill"
    done
    jq -nc --argjson n "$issue_number" --arg bot "$BOT_DISCLAIMER" \
      --arg fill "$comment_fill" --arg human "$human_fill" '
      {
        number: $n,
        title: ("payload issue " + ($n | tostring)),
        body: ("BODY_" + ($n | tostring)),
        author: {login: "fixture-reporter"},
        createdAt: "2026-11-30T00:00:00Z",
        state: "OPEN",
        labels: [{name: "needs-advisor"}, {name: "priority:p1"}],
        comments: (
          [range(0; 90) as $i | {
            body: ($bot + "\n\n" + $fill + "BOT_TAIL_" + ($i | tostring)),
            author: {login: "zenoforge[bot]"},
          createdAt: "2026-11-29T00:00:00Z"
          }]
          + [{
            body: ("HUMAN_HEAD_" + $human + "HUMAN_TAIL"),
            author: {login: "fixture-reporter"},
            createdAt: "2026-11-30T00:00:00Z",
            url: "https://example.invalid/comment/human"
          }]
        )
      }' > "$raw_issue_file"
    jq -nc --argjson n "$issue_number" --arg brief "$brief" '
      {
        state: "needs-advisor",
        risk_class: "P1",
        level: "L1",
        brief_md: $brief,
        expected_packages: ["engine/example"],
        required_test_paths: ["engine/example.test.sh"],
        advisor_decision: "CURRENT_DECISION",
        model_policy: {
          unit: "run-implement",
          step: "advisor",
          failure: {reason: ("CURRENT_FAILURE_" + ($n | tostring))},
          history: ["SUPERSEDED_FAILURE"]
        },
        private_metadata: "DROP_FROM_PROMPT"
      }' > "$raw_state_file"
  else
    jq -nc --argjson n "$issue_number" --arg fill "$normal_fill" '
      {
        number: $n,
        title: ("normal issue " + ($n | tostring)),
        body: ("NORMAL_BODY_" + ($n | tostring) + $fill),
        author: {login: "fixture-reporter"},
        createdAt: "2026-11-30T00:00:00Z",
        state: "OPEN",
        labels: [{name: "needs-advisor"}],
        comments: []
      }' > "$raw_issue_file"
    jq -nc '{state:"needs-advisor",risk_class:"P1",level:"L1"}' > "$raw_state_file"
  fi
  raw_block="$(advisor_batch_assemble_ticket_input "$raw_issue_file" "$raw_state_file")"
  advisor_batch_render_ticket_block "$issue_number" "$raw_block" >> "$raw_request"
  if [[ "$issue_number" == 930101 || "$issue_number" == 930102 ]]; then
    advisor_batch_render_ticket_block "$issue_number" "$raw_block" >> "$outlier_blocks"
  fi
  issue_json="$(< "$raw_issue_file")"
  issue_json="$(advisor_prune_own_comments "$issue_json")"
  issue_json="$(advisor_batch_trim_prompt_comments <<< "$issue_json")"
  prior_json="$(< "$raw_state_file")"
  prior_json="$(advisor_current_brief_md "$prior_json")"
  prior_json="$(advisor_batch_trim_failure_evidence <<< "$prior_json")"
  prior_json="$(advisor_batch_trim_prompt_state <<< "$prior_json")"
  printf '%s\n' "$issue_json" > "$trimmed_issue_file"
  printf '%s\n' "$prior_json" > "$trimmed_state_file"
  block="$(advisor_batch_assemble_ticket_input "$trimmed_issue_file" "$trimmed_state_file")"
  advisor_batch_render_ticket_block "$issue_number" "$block" >> "$trimmed_request"
  if [[ "$issue_number" == 930102 ]]; then
    last_block="$tmp/trimmed-block-$issue_number.json"
    printf '%s\n' "$block" > "$last_block"
  fi
done
requested_ids_json="$(printf '%s\n' 930101 930102 930103 930104 930105 930106 930107 930108 930109 930110 930111 930112 | sort -n | jq -R 'tonumber' | jq -s .)"
advisor_batch_manifest_text "$requested_ids_json" >> "$raw_request"
advisor_batch_manifest_text "$requested_ids_json" >> "$trimmed_request"
raw_request_chars="$(jq -Rs 'length' "$raw_request")"
trimmed_request_chars="$(jq -Rs 'length' "$trimmed_request")"
outlier_chars="$(jq -Rs 'length' "$outlier_blocks")"
outlier_share=$((outlier_chars * 100 / raw_request_chars))
[[ "$raw_request_chars" -gt 1048576 ]]
[[ "$raw_request_chars" -le 1160000 ]]
[[ "$trimmed_request_chars" -le 1048576 ]]
[[ "$outlier_share" -ge 74 && "$outlier_share" -le 80 ]]
jq -e --argjson n 930102 '
  .issue.comments[0].body as $comment
  | .issue.number == $n
    and .issue.title == ("payload issue " + ($n | tostring))
    and .issue.body == ("BODY_" + ($n | tostring))
    and .issue.author.login == "fixture-reporter"
    and .issue.createdAt == "2026-11-30T00:00:00Z"
    and .issue.state == "OPEN"
    and ([.issue.labels[].name] == ["needs-advisor", "priority:p1"])
    and (.issue.comments | length) == 1
    and .issue.comments[0].author.login == "fixture-reporter"
    and .issue.comments[0].createdAt == "2026-11-30T00:00:00Z"
    and (.issue.comments[0] | has("url") | not)
    and ($comment | startswith("HUMAN_HEAD_"))
    and ($comment | endswith("HUMAN_TAIL"))
    and ($comment | contains("truncated by advisor batch; head and tail retained"))
    and .prior_state.state == "needs-advisor"
    and .prior_state.risk_class == "P1"
    and .prior_state.level == "L1"
    and .prior_state.brief_md == ("CURRENT_BRIEF_" + ($n | tostring))
    and .prior_state.expected_packages == ["engine/example"]
    and .prior_state.required_test_paths == ["engine/example.test.sh"]
    and .prior_state.advisor_decision == "CURRENT_DECISION"
    and .prior_state.model_policy.failure.reason == ("CURRENT_FAILURE_" + ($n | tostring))
    and (.prior_state.model_policy | has("history") | not)
    and (.prior_state | has("private_metadata") | not)
' "$last_block" >/dev/null
(
  no_job_now=1800000000
  quarantine_open advisor env:test-gate:advisor 'no dispatched job' 2 "$no_job_now" >/dev/null 2>&1
  canary_file="$(quarantine_file advisor)"
  quarantine_mark_canary advisor "$no_job_now"
  codex_unavailable() { return 1; }
  web_advisor_provider_job_candidates() { :; }
  advisor_batch_job_active() { return 1; }
  reconcile_quarantines "$((no_job_now + QUARANTINE_CANARY_GRACE_SECONDS + 1))" >/dev/null 2>&1
  [[ -f "$canary_file" ]]
  rm -f "$canary_file"
)
(
  started="$tmp/provider-started"; web_advisor_provider_start_job_unit() { : > "$started"; }; quarantine_mark_canary_scope_list() { return 1; }
  printf 'question\n' > "$tmp/provider-question"; ZF_QUARANTINE_CANARY_SCOPES=advisor; status=0
  web_advisor_provider_dispatch_question_async charge-failure "$tmp/provider-question" 2>"$tmp/provider-charge.log" || status=$?
  [[ "$status" == 0 && -f "$started" ]] && grep -Fq 'canary mark failed after job start' "$tmp/provider-charge.log"
)
eval "$(sed -n '/^advisor_batch_web_dispatch() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
(
  quarantine_open advisor env:test-gate:advisor 'batch canary fixture' 2 "$(date +%s)" >/dev/null 2>&1
  canary_file="$(quarantine_file advisor)"; before="$(jq -r '.canaries' "$canary_file")"
  started="$tmp/batch-provider-started"; web_advisor_provider_start_job_unit() { : > "$started"; }
  model_policy() { [[ "$1 $2" == 'identity advisor' ]] && printf 'web:fixture-model\n'; }
  ZF_QUARANTINE_CANARY_SCOPES=advisor
  advisor_batch_web_dispatch batch-canary "$tmp/provider-question"
  after="$(jq -r '.canaries' "$canary_file")"
  jq -e '.last_canary_dispatched == true' "$canary_file" >/dev/null
  [[ -f "$started" && "$before:$after" == '0:1' ]]
)
eval "$(sed -n '/^advisor_batch_dispatch_plan_reask() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
mkdir -p "$WEB_ADVISOR_PROVIDER_JOB_DIR/fixture-job"; printf 'saved question\n' > "$WEB_ADVISOR_PROVIDER_JOB_DIR/fixture-job/question.txt"
BATCH_TOPIC=fixture WEB_ADVISOR_PROVIDER_TOPIC=fixture ACTIVE_BATCH_JOB='{}' ADVISOR_MODEL_USED=fixture INCLUDED=1 ADVISOR_MODEL_FALLBACK= ADVISOR_TICKET_LOCK_FDS=() BATCH_LOCK_FD=9
advisor_plan_contract() { printf 'plan contract'; }; record_premium_spend() { :; }; advisor_batch_state_set_job() { :; }; advisor_batch_forget_provider_job() { :; }; advisor_batch_state_read() { printf '{}\n'; }
run_with_fd_closed() { while [[ "$1" != -- ]]; do shift; done; shift; "$@"; }; web_advisor_provider_dispatch_question_async() { printf '%s' "${ZF_QUARANTINE_CANARY_SCOPES:-}" > "$tmp/reask-scopes"; }
ZF_QUARANTINE_CANARY_SCOPES=advisor
advisor_batch_dispatch_plan_reask '[]' '[930001]'
[[ ! -s "$tmp/reask-scopes" ]]; BATCH_JOB_ID=fixture-job
# 548: an over-limit plan re-ask drops the quoted rulings and sends nothing if still over; the job records the bytes sent.
(
  rulings="$(printf 'r%.0s' {1..2000})"
  advisor_batch_state_set_job() { printf '%s' "$1" > "$tmp/reask-job"; }
  web_advisor_provider_dispatch_question_async() { cp "$2" "$tmp/reask-sent"; }
  advisor_batch_state_read() { printf '{"max_safe_input_bytes":1000}\n'; }
  BATCH_JOB_ID=fixture-job; advisor_batch_dispatch_plan_reask "[\"$rulings\"]" '[930001]'
  sent_bytes="$(wc -c < "$tmp/reask-sent")"
  ! grep -Fq "$rulings" "$tmp/reask-sent"
  [[ "$sent_bytes" -le 1000 && "$(jq -r '.input_bytes' "$tmp/reask-job")" == "$sent_bytes" ]]
  rm -f "$tmp/reask-sent"; advisor_batch_state_read() { printf '{"max_safe_input_bytes":100}\n'; }
  BATCH_JOB_ID=fixture-job; ! advisor_batch_dispatch_plan_reask "[\"$rulings\"]" '[930001]' 2>/dev/null
  [[ ! -e "$tmp/reask-sent" ]]
  rm -f "$tmp/reask-sent"; advisor_batch_state_read() { return 1; }
  BATCH_JOB_ID=fixture-job; ! advisor_batch_dispatch_plan_reask "[\"$rulings\"]" '[930001]' 2>/dev/null
  [[ ! -e "$tmp/reask-sent" ]]
  advisor_batch_state_read() { printf '{}\n'; }
  BATCH_JOB_ID=fixture-job; advisor_batch_dispatch_plan_reask "[\"$rulings\"]" '[930001]'
  grep -Fq "$rulings" "$tmp/reask-sent"
)
# 555: a one-ticket canary keeps the rest of its size-split group active until a job covers the whole group.
(
  split_state="$tmp/split-state.json"
  eval "$(sed -n '/^advisor_batch_size_split_record_success() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
  advisor_batch_state_read() { cat "$split_state"; }
  advisor_batch_state_write() { printf '%s\n' "$1" > "$split_state"; }
  printf '%s\n' '{"size_split":{"active_issue_ids":[930001,930002],"pending_issue_groups":[[930003]]}}' > "$split_state"
  advisor_batch_size_split_record_success '{"input_bytes":100,"members":[{"issue":930001}]}'
  jq -e '.size_split.active_issue_ids == [930001,930002] and .size_split.pending_issue_groups == [[930003]]' "$split_state" >/dev/null
  advisor_batch_size_split_record_success '{"input_bytes":200,"members":[{"issue":930002},{"issue":930001}]}'
  jq -e '.size_split.active_issue_ids == [930003] and .size_split.pending_issue_groups == [] and .max_safe_input_bytes == 200' "$split_state" >/dev/null
)
# Exercise the real batch poller through the runner adapter, including pending
# evidence retention and recovery of only complete records on timeout.
web_advisor_provider_resume_job_if_stopped() { :; }
mkdir -p "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID"
printf 'frozen question\n' > "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/question.txt"
printf 'ADVISOR_ANSWER_TIMEOUT picker-not-found\n' > "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/answer.err"
set +e
advisor_batch_poll_provider_job fixture-job >/dev/null 2>&1
poll_status=$?
set -e
[[ "$poll_status" == 2 ]]
[[ -d "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID" && -f "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/question.txt" && -f "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/answer.err" ]]
printf '1\n' > "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/done"
printf '%s\n%s' '{"kind":"ruling","issue":1}' '{"kind":"ruling","issue":2' > "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/answer.out"
[[ "$(advisor_batch_poll_provider_job fixture-job)" == '{"kind":"ruling","issue":1}' ]]
[[ -f "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/question.txt" && -f "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/answer.err" ]]
jq -e '.error_codes | index("ADVISOR_ANSWER_TIMEOUT") != null' "$LOG_DIR/$ADVISOR_TICK_ID.advisor-diagnostics.json" >/dev/null
jq -e '.model_fallback_signature == "picker-not-found"' "$LOG_DIR/$ADVISOR_TICK_ID.advisor-diagnostics.json" >/dev/null
printf '0\n' > "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/done"
printf '%s\n' '{"kind":"ruling","issue":1}' '{"kind":"ruling","issue":2}' > "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/answer.out"
[[ "$(advisor_batch_poll_provider_job fixture-job)" == "$(cat "$WEB_ADVISOR_PROVIDER_JOB_DIR/$BATCH_JOB_ID/answer.out")" ]]
(
  web_advisor_provider_poll_ndjson() { printf '%s\n' '{"structured_output":{"kind":"ruling","issue":1}}'; }
  [[ "$(advisor_batch_poll_provider_job fixture-job)" == '{"kind":"ruling","issue":1}' ]]
)

# Load the same startup fragment as the runner, with a real live roster row.
sed -n '/^NIGHT="${ZF_NIGHT_DIR:-\$AGENT_HOME\/night}"/,/^source "\$SCRIPT_DIR\/night\/hand-agent-watchdog.sh"/p' "$script_dir/run-advisor-batch.sh" > "$tmp/ownership-startup"
[[ -s "$tmp/ownership-startup" ]]
SCRIPT_DIR="$script_dir"
ZF_NIGHT_DIR="$tmp/hand-night"
mkdir -p "$ZF_NIGHT_DIR"
source "$tmp/ownership-startup"
owner_ticks="$(hand_agent_process_start_ticks "$$")"
printf '%s\thand-930001\tmodel\teffort\tworktree\tbrief\treport\tlog\t0\t0\twork\t%s\t930001\t\n' "$$" "$owner_ticks" > "$NIGHT/agents.txt"
hand_agent_issue_is_live_owned 930001
! hand_agent_issue_is_live_owned 930002

# Run the actual pre-dispatch guard with the provider's fault classifier.
sed -n '/^  if ! ADVISOR_UNAVAILABLE_REASON=.*web_advisor_provider_usable/,/^  fi/p' "$script_dir/run-advisor-batch.sh" > "$tmp/unavailable-guard"
[[ -s "$tmp/unavailable-guard" ]]
for reason in 'advisor CDP port unreachable: 9222' 'other failure'; do
  result="$(
    web_advisor_provider_usable() { printf '%s\n' "$reason" >&2; return 1; }
    record_web_advisor_provider_fault() { web_advisor_provider_fault_signature "$2"; }
    PROMPT_FILE="$tmp/prompt"
    : > "$PROMPT_FILE"
    source "$tmp/unavailable-guard"
  )"
  if [[ "$reason" == *'CDP port unreachable'* ]]; then
    [[ "$result" == env:web-advisor-provider:cdp-unreachable ]]
  else
    [[ "$result" == env:web-advisor-provider:call-failed ]]
  fi
done

# 2026-11-04: ADVISOR_MODEL_UNVERIFIED at selector stage open-picker is a
# browser/page fault, not a payload fault. It must not quarantine the batch
# prompt (record_web_advisor_provider_fault already cools the advisor stage
# and canary-lifts on recovery), or the next canary tick reports
# prompt-quarantined and sends nothing even after the browser recovers.
# A real wedge failure still quarantines the exact prompt.
eval "$(sed -n '/^advisor_batch_is_wedge_failure() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_is_browser_fault() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_is_size_failure() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_is_empty_failure() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_is_split_failure() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_should_quarantine_prompt() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_quarantine_file_active() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_quarantine_contains() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_quarantine_inbox_notice() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
eval "$(sed -n '/^advisor_batch_quarantine_wedge() {/,/^}/p' "$script_dir/run-advisor-batch.sh")"
ADVISOR_BATCH_QUARANTINE_DIR="$tmp/quarantine/advisor-batch"
ADVISOR_BATCH_QUARANTINE_TTL_SECONDS=900
supervisor_inbox_append() { :; }

for code in ADVISOR_SESSION_SIGNED_OUT ADVISOR_SESSION_UNREADABLE ADVISOR_WRONG_ACCOUNT; do
  advisor_batch_is_browser_fault "$code: synthetic"
  ! advisor_batch_should_quarantine_prompt "$code: synthetic"
done
model_unverified_detail='ADVISOR_MODEL_UNVERIFIED: could not verify the selected model at selector stage open-picker'
advisor_batch_is_browser_fault "$model_unverified_detail"
! advisor_batch_should_quarantine_prompt "$model_unverified_detail"
# The incident's job never wrote done within its ceiling, so its answer.err
# tail carried the browser fault alongside a termination marker; neither
# quarantine call site may fire for it.
timeout_detail="job exceeded 5400s: $model_unverified_detail Terminated"
advisor_batch_is_browser_fault "$timeout_detail"
! advisor_batch_should_quarantine_prompt "$timeout_detail"
[[ -z "$(ls -A "$ADVISOR_BATCH_QUARANTINE_DIR" 2>/dev/null)" ]]

wedge_prompt_sig="$(printf 'a1%.0s' {1..32})"
wedge_detail='ADVISOR_TAB_UNRESPONSIVE: the batch tab stopped responding to CDP'
! advisor_batch_is_browser_fault "$wedge_detail"
advisor_batch_should_quarantine_prompt "$wedge_detail"
# A measured size failure is a payload fault and stays quarantined.
advisor_batch_should_quarantine_prompt 'HTTP 413: request entity too large'
advisor_batch_quarantine_wedge fixture-job "$wedge_prompt_sig" "" "$wedge_detail" '#930002' >/dev/null 2>&1
[[ -f "$ADVISOR_BATCH_QUARANTINE_DIR/prompt-$wedge_prompt_sig.json" ]]
advisor_batch_quarantine_contains "$wedge_prompt_sig" ""

mkdir -p "$tmp/disabled/.zenoforge"
printf '{"advisor":{"provider":""}}\n' > "$tmp/disabled/.zenoforge/night.json"
unconfigured_output="$(ZF_CONFIG_ROOT="$tmp/disabled/.zenoforge" ZF_PACK_DIR='' ZF_REPO_DIR="$tmp/disabled" \
  bash "$script_dir/run-advisor-batch.sh" 2>&1)"
grep -Fq 'skip: advisor provider is not configured' <<< "$unconfigured_output"

maintainer_home="$tmp/maintainer-home"
mkdir -p "$maintainer_home/state"
AGENT_HOME="$maintainer_home"
STATE_DIR="$AGENT_HOME/state"
DRY_RUN=0
AGENT_DRY_RUN=0
printf '%s\n' '{"state":"needs-advisor","needs_info_advisor_asks":1,"kept":"yes"}' > "$STATE_DIR/930002.json"
MAINTAINER_TEST_ORIGINAL_TRANSITION="$(declare -f issue_transition)"
issue_transition() {
  local to_json
  to_json="$(jq -cn --arg state "$2" '$state')" || return 1
  state_merge "$1" "$4 | .state = $to_json"
}
needs_info_advisor_asks_transition 930002 thread-930002
jq -e '.state == "needs-info" and .needs_info_origin == "advisor" and .needs_info_advisor_asks == 2 and .needs_info_thread_id == "thread-930002" and .kept == "yes"' \
  "$STATE_DIR/930002.json" >/dev/null
eval "$MAINTAINER_TEST_ORIGINAL_TRANSITION"
echo 'ok - maintainer verdict increments needs_info_advisor_asks'

echo 'ok - batch advisor uses target prompts and queue settings before pack fallbacks'
