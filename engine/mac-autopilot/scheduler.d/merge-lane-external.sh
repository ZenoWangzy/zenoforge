#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d/transport.sh"
merge_lane_external_done() {
  local id="$1" pr="$2" ready="$3" pre_merge_sha="$4" approved="$5" pstate merge_sha
  pstate="$(gh pr view "$pr" --json state --jq .state 2>/dev/null || true)"
  case "$pstate" in
    MERGED)
      merge_sha="$(gh pr view "$pr" --json mergeCommit --jq '.mergeCommit.oid // empty' 2>/dev/null)"; [[ "$merge_sha" =~ $SHA_RE ]] || merge_sha=""
      set_unit "$id" "$(hist merged "merged outside this pass; main CI verifies ${merge_sha:-the merge}") | (.stage=\"merged\") | $(awaiting_release_mark "$pr")"
      risk_tiered_review_record_escape "$ready" "$pre_merge_sha" "$approved" || say "risk-tiered-review: escape invalidation deferred PR#$pr"
      merge_lane_awaiting_release "$ready" "$pr"
      say "unit=$id PR#$pr already merged outside this pass; recorded, no merge attempted" ;;
    CLOSED)
      set_unit "$id" "$(hist pr-closed "outside the merge lane") | .stage=\"closed\""
      say "unit=$id PR#$pr already closed; left the merge lane" ;;
    *) return 1 ;;
  esac
  return 0
}
merge_lane_worker_paths() {
  local raw paths
  if ! declare -F gh_pr_files_cached >/dev/null 2>&1; then
    scheduler_scope_lib gh-key-cache || { printf '["*"]'; return 0; }
  fi
  if ! declare -F gh_pr_files_cached >/dev/null 2>&1; then printf '["*"]'; return 0; fi
  raw="$(gh_pr_files_cached "$(gh_key_cache_repo)" "$1" "$2" 2>/dev/null)" || { printf '["*"]'; return 0; }
  paths="$(jqf -sc '[add[]? | [.filename?, .previous_filename?][] | select(type == "string" and length > 0)] | unique' <<<"$raw" 2>/dev/null)" || paths=""
  jqf -e 'type == "array" and length > 0 and all(.[]; type == "string")' <<<"$paths" >/dev/null 2>&1 || paths='["*"]'
  printf '%s' "$paths"
}
merge_lane_worker_paths_overlap() {
  jqf -en --slurpfile candidate <(printf '%s' "$1") --slurpfile running <(printf '%s' "$2") '
    ($candidate[0] | index("*")) != null or ($running[0] | index("*")) != null
      or any($candidate[0][]; . as $path | ($running[0] | index($path)) != null)
  ' >/dev/null 2>&1
}
merge_lane_worker_execute() {
  local id="$1" pr="$2" ready="$3" approved="$4" expected_head="$5" fresh_checks="" missing_required="" ready_at="" pr_snapshot="" state="" head="" pre_merge_sha="" merge_sha="" merge_error="" merge_error_file="" merge_status=1 pin_status=0 current_unit="" verified_by="" mstate i
  if ! declare -F gh_commit_check_runs_invalidate >/dev/null 2>&1; then scheduler_scope_lib gh-key-cache || return 1; fi
  [[ "$approved" =~ $SHA_RE && "$expected_head" == "$approved" ]] || { say "merge worker PR#$pr skipped: candidate head is not the approved head"; return 1; }
  gh_commit_check_runs_invalidate "$approved"
  fresh_checks="$(tick_pr_check_runs "$approved" fresh 2>/dev/null)" || { say "merge worker PR#$pr skipped: required-check result could not be revalidated"; return 1; }
  if ! jqf -e 'type == "array" and length > 0 and all(.[]; .bucket != "pending" and .bucket != "fail" and .bucket != "cancel")' <<<"$fresh_checks" >/dev/null 2>&1; then
    say "merge worker PR#$pr skipped: required-check result changed after candidate scan"
    return 1
  fi
  if [[ "$(jqf -r '.gated // false' <<<"$ready")" == true ]]; then ready_at="$(jqf -r '.ci_ready_at // empty' <<<"$ready")"; else ready_at="$(jqf -r '.ci_adopt_at // empty' <<<"$ready")"; fi
  missing_required="$(required_checks_without_pass "$fresh_checks" "$ready_at")"
  [[ -z "$missing_required" ]] || { say "merge worker PR#$pr skipped: required checks no longer pass: $missing_required"; return 1; }
  tick_prs_changed
  pr_snapshot="$(gh api "repos/{owner}/{repo}/pulls/$pr" 2>/dev/null)" || pr_snapshot=""
  state="$(jqf -r 'if .merged_at != null then "MERGED" else (.state // "" | ascii_upcase) end' <<<"$pr_snapshot" 2>/dev/null)" || state=""
  head="$(jqf -r '.head.sha // empty' <<<"$pr_snapshot" 2>/dev/null)" || head=""
  if [[ "$state" != OPEN || "$head" != "$approved" ]]; then
    if [[ "$state" == MERGED || "$state" == CLOSED ]]; then
      pre_merge_sha="$(git -C "$ROOT" ls-remote origin refs/heads/main 2>/dev/null | awk 'NR==1 {print $1}')"
      merge_lane_external_done "$id" "$pr" "$ready" "$pre_merge_sha" "$approved" || :
      [[ "$state" == MERGED ]] && return 0
    fi
    say "merge worker PR#$pr skipped: current state=$state head=${head:-unavailable} approved=$approved"
    return 1
  fi
  pre_merge_sha="$(git -C "$ROOT" ls-remote origin refs/heads/main 2>/dev/null | awk 'NR==1 {print $1}')"
  [[ "$pre_merge_sha" =~ $SHA_RE ]] || { say "merge worker PR#$pr skipped: pre-merge main SHA unavailable"; return 1; }
  if merge_lane_external_done "$id" "$pr" "$ready" "$pre_merge_sha" "$approved"; then
    [[ "$(unit_field "$id" '.stage // empty')" == merged ]] && return 0
    return 1
  fi
  merge_error_file="$(mktemp)" || { say "merge worker PR#$pr skipped: could not capture merge admission result"; return 1; }
  if pushd "$ROOT" >/dev/null; then
    if { if merge_lane_engine_pin_dry "$pr" "$approved"; then land_merge_pr "$pr" "$approved" --repo "${ZF_ENGINE_REPO:-ZenoWangzy/zenoforge}"; else pin_status=$?; (exit "$pin_status"); fi; } >"$merge_error_file" 2>&1; then merge_status=0; else merge_status=$?; fi
    popd >/dev/null || true
    merge_error="$(<"$merge_error_file")"
    rm -- "$merge_error_file"
  else
    rm -- "$merge_error_file"
    merge_error="could not enter the merge checkout"
  fi
  if (( merge_status == 0 )); then
    current_unit="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0] // {}' "$UNITS")"
    verified_by="$(unit_verification_stamp "$current_unit" "$approved" "$fresh_checks")"
    merge_sha="$(gh pr view "$pr" --json mergeCommit --jq '.mergeCommit.oid // empty' 2>/dev/null)"
    [[ "$merge_sha" =~ $SHA_RE ]] || merge_sha=""
    if [[ -n "$merge_sha" ]]; then
      set_unit "$id" "$(hist merged "verified_by=$verified_by; merged on green PR CI; main CI verifies $merge_sha") | (.stage=\"merged\") | .verified_by=\"$verified_by\" | .merge_sha=\"$merge_sha\" | .pre_merge_sha=\"$pre_merge_sha\" | $(awaiting_release_mark "$pr")"
      risk_tiered_review_record_escape "$ready" "$pre_merge_sha" "$approved" || say "risk-tiered-review: escape invalidation deferred PR#$pr"
      merge_lane_awaiting_release "$ready" "$pr"
      say "merged PR#$pr merge=$merge_sha (own checks green; main CI verifies)"
      return 0
    fi
    set_unit "$id" "$(hist merged "verified_by=$verified_by; merged on green PR CI; mergeCommit SHA unavailable") | (.stage=\"merged\") | .verified_by=\"$verified_by\" | $(awaiting_release_mark "$pr")"
    risk_tiered_review_record_escape "$ready" "$pre_merge_sha" "$approved" || say "risk-tiered-review: escape invalidation deferred PR#$pr"
    merge_lane_awaiting_release "$ready" "$pr"
    echo "[$STAMP] merged PR#$pr but mergeCommit SHA unavailable; unit=$id marked merged, main CI covers it" >> "$A/alerts/merge.md"
    return 0
  fi
  if merge_lane_external_done "$id" "$pr" "$ready" "$pre_merge_sha" "$approved"; then
    [[ "$(unit_field "$id" '.stage // empty')" == merged ]] && return 0
    return 1
  elif mstate="$(pr_view "$pr" mergeable)"; for i in 1 2 3; do [[ "$mstate" == UNKNOWN ]] || break; sleep 2; mstate="$(pr_view "$pr" mergeable)"; done; [[ "$mstate" == CONFLICTING ]]; then
    merge_conflict_to_repair "$id" "$pr" "conflicts with main" "PR 与最新 main 冲突，GitHub 拒绝合并。git merge --no-edit origin/main，按两边意图解决冲突（迁移编号顺延到 main 之后），只运行静态检查并 push，由 PR CI 验证。" "$approved"
    return 1
  fi
  source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/redact-secrets.sh" 2>/dev/null \
    && merge_error="$(set -o pipefail; redact_secret_text "$merge_error" | tr '\t' ' ' | sed -E 's/(bearer[[:space:]]+)[^[:space:]]+/\1[REDACTED]/Ig; s/gh[pousr]_[[:alnum:]_]+|github_pat_[[:alnum:]_]+/[REDACTED]/g')" || merge_error='[redaction failed]'
  merge_lane_record_refusal "$id" "$pr" "$merge_error" "$approved"
  merge_lane_pin_update "$pr" "$approved" "$pin_status"
  return 1
}
merge_lane_worker_finish() {
  local index="$1" status="$2" recorded="" count="${#MERGE_WORKER_PIDS[@]}" i
  recorded="$(cat "${MERGE_WORKER_DONE[$index]}" 2>/dev/null || true)"
  [[ "$recorded" =~ ^[0-9]+$ ]] && status="$recorded"
  if (( status == 0 )); then MERGE_WORKER_SUCCEEDED=$((MERGE_WORKER_SUCCEEDED + 1)); else say "merge worker PR#${MERGE_WORKER_PRS[$index]} finished rc=$status"; fi
  [[ ! -e "${MERGE_WORKER_DONE[$index]}" ]] || rm -- "${MERGE_WORKER_DONE[$index]}"
  [[ ! -e "${MERGE_WORKER_LOGS[$index]}" ]] || rm -- "${MERGE_WORKER_LOGS[$index]}"
  for ((i = index; i < count - 1; i++)); do
    MERGE_WORKER_PIDS[$i]="${MERGE_WORKER_PIDS[$((i + 1))]}"
    MERGE_WORKER_PRS[$i]="${MERGE_WORKER_PRS[$((i + 1))]}"
    MERGE_WORKER_PATHS[$i]="${MERGE_WORKER_PATHS[$((i + 1))]}"
    MERGE_WORKER_DONE[$i]="${MERGE_WORKER_DONE[$((i + 1))]}"
    MERGE_WORKER_LOGS[$i]="${MERGE_WORKER_LOGS[$((i + 1))]}"
  done
  unset "MERGE_WORKER_PIDS[$((count - 1))]" "MERGE_WORKER_PRS[$((count - 1))]" "MERGE_WORKER_PATHS[$((count - 1))]" "MERGE_WORKER_DONE[$((count - 1))]" "MERGE_WORKER_LOGS[$((count - 1))]"
}
merge_lane_workers_reap_finished() {
  local i rc
  for ((i = ${#MERGE_WORKER_PIDS[@]} - 1; i >= 0; i--)); do
    [[ -s "${MERGE_WORKER_DONE[$i]}" ]] || continue
    if wait "${MERGE_WORKER_PIDS[$i]}"; then rc=0; else rc=$?; fi
    merge_lane_worker_finish "$i" "$rc"
  done
}
merge_lane_worker_wait_index() {
  local index="$1" rc=0
  if wait "${MERGE_WORKER_PIDS[$index]}"; then rc=0; else rc=$?; fi
  merge_lane_worker_finish "$index" "$rc"
  merge_lane_workers_reap_finished
}
merge_lane_worker_admit() {
  local id="$1" pr="$2" ready="$3" approved="$4" expected_head="$5" paths index conflict log done
  [[ -z "${MERGE_WORKER_SEEN_PRS[$pr]:-}" ]] || { say "merge worker PR#$pr skipped: already launched this pass"; return 1; }
  paths="$(merge_lane_worker_paths "$pr" "$approved")"
  while :; do
    merge_lane_workers_reap_finished
    (( MERGE_WORKER_SUCCEEDED < MERGE_WORKER_MAX )) || return 2
    conflict=-1
    for ((index = 0; index < ${#MERGE_WORKER_PIDS[@]}; index++)); do
      if merge_lane_worker_paths_overlap "$paths" "${MERGE_WORKER_PATHS[$index]}"; then conflict="$index"; break; fi
    done
    if (( conflict >= 0 )); then merge_lane_worker_wait_index "$conflict"; continue; fi
    if (( ${#MERGE_WORKER_PIDS[@]} >= MERGE_WORKER_LIMIT || MERGE_WORKER_SUCCEEDED + ${#MERGE_WORKER_PIDS[@]} >= MERGE_WORKER_MAX )); then
      merge_lane_worker_wait_index 0
      continue
    fi
    break
  done
  log="$(mktemp "${A:-${TMPDIR:-/tmp}}/.merge-worker.XXXXXX")" || return 1
  done="$log.done"
  (
    SCHED_LOCK_HELD=false
    local rc=0
    merge_lane_worker_execute "$id" "$pr" "$ready" "$approved" "$expected_head" || rc=$?
    printf '%s\n' "$rc" > "$done.tmp" && mv -- "$done.tmp" "$done"
    exit "$rc"
  ) >"$log" 2>&1 &
  MERGE_WORKER_PIDS+=("$!")
  MERGE_WORKER_PRS+=("$pr")
  MERGE_WORKER_PATHS+=("$paths")
  MERGE_WORKER_DONE+=("$done")
  MERGE_WORKER_LOGS+=("$log")
  MERGE_WORKER_SEEN_PRS["$pr"]=1
  return 0
}
merge_lane_workers_wait_all() {
  while (( ${#MERGE_WORKER_PIDS[@]} > 0 )); do
    merge_lane_workers_reap_finished
    (( ${#MERGE_WORKER_PIDS[@]} == 0 )) || merge_lane_worker_wait_index 0
  done
}
