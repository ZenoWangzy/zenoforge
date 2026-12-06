#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.d/transport.sh"

supply_cut_gh() {
  local seconds="${ZF_SUPPLY_CUT_GH_TIMEOUT_SECONDS:-45}"
  [[ "$seconds" =~ ^[1-9][0-9]*$ ]] || seconds=45
  if declare -F gh_timeout >/dev/null 2>&1; then
    gh_timeout "${seconds}s" "$@"
  else
    command timeout "${seconds}s" gh "$@"
  fi
}

supply_cut_recent_log() {
  local path="$1" cutoff="$2" now="$3" line stamp count=0
  [[ -r "$path" ]] || return 0
  while IFS= read -r line; do
    if [[ "$line" == \[* ]]; then stamp="${line:1:20}"; else stamp="${line:0:20}"; fi
    [[ "$stamp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || continue
    [[ "$stamp" > "$cutoff" || "$stamp" == "$cutoff" ]] || continue
    [[ "$stamp" < "$now" || "$stamp" == "$now" ]] || continue
    line="${line:0:1200}"
    line="$(printf '%s\n' "$line" | sed -E 's#/(Users|home|tmp|var/folders|opt|mnt|workspace|workspaces|private|Volumes|srv|root|github/workspace)/[^[:space:]]+#<host-path>#g; s#[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}#<private-email>#g')"
    printf '%s\n' "$line"
    count=$((count + 1))
    (( count < 100 )) || break
  done < <(tail -n 5000 "$path" 2>/dev/null || true)
}

supply_cut_gather_evidence() {
  local repo="$1" runtime="$2" home_dir="$3" now_epoch cutoff_epoch now_iso cutoff_iso since_day
  local epics epic children merged failures alerts scheduler epics_with_children='[]'
  now_epoch="$(date +%s)" || return 1
  cutoff_epoch=$((now_epoch - 86400))
  now_iso="$(date -u -d "@$now_epoch" +%Y-%m-%dT%H:%M:%SZ)" || return 1
  cutoff_iso="$(date -u -d "@$cutoff_epoch" +%Y-%m-%dT%H:%M:%SZ)" || return 1
  since_day="$(date -u -d "@$cutoff_epoch" +%F)" || return 1
  epics="$(supply_cut_gh issue list --repo "$repo" --state open --label roadmap-epic --limit 25 \
    --json number,title,body,url,labels)" || return 1
  epics="$(jq -ce '[.[] | select(any(.labels[]?; .name == "roadmap-epic")) | {number,title,body,url}]' <<< "$epics")" || return 1
  while IFS= read -r epic; do
    [[ -n "$epic" ]] || continue
    children="$(supply_cut_gh api "repos/$repo/issues/$epic/sub_issues?per_page=100")" || return 1
    children="$(jq -ce '[.[] | select((.state | ascii_upcase) == "OPEN") | {number,title,body,url,labels:[.labels[]?.name]}]' <<< "$children")" || return 1
    epics_with_children="$(jq -c --argjson epic "$epic" --argjson children "$children" \
      'map(if .number == $epic then . + {children:$children} else . end)' <<< "$epics_with_children")" || return 1
  done < <(jq -r '.[].number' <<< "$epics")
  merged="$(supply_cut_gh pr list --repo "$repo" --state merged --search "merged:>=$since_day" --limit 100 \
    --json number,title,body,url,mergedAt)" || return 1
  merged="$(jq -ce --arg cutoff "$cutoff_iso" \
    '[.[] | select((.mergedAt | fromdateiso8601) >= ($cutoff | fromdateiso8601)) | {number,title,body,url,mergedAt}]' \
    <<< "$merged")" || return 1
  failures="$(supply_cut_gh run list --repo "$repo" --status failure --limit 100 \
    --json databaseId,name,displayTitle,headBranch,headSha,createdAt,updatedAt,url,workflowName)" || return 1
  failures="$(jq -ce --arg cutoff "$cutoff_iso" \
    '[.[] | select(((.updatedAt // .createdAt) | fromdateiso8601) >= ($cutoff | fromdateiso8601)) | {databaseId,name,displayTitle,headBranch,headSha,createdAt,updatedAt,url,workflowName}]' \
    <<< "$failures")" || return 1
  alerts="$(supply_cut_recent_log "$home_dir/logs/head-watch.alerts" "$cutoff_iso" "$now_iso")"
  scheduler="$(supply_cut_recent_log "$runtime/scheduler.log" "$cutoff_iso" "$now_iso")"
  SUPPLY_CUT_EVIDENCE="$(jq -cn --arg captured_at "$now_iso" --arg window_start "$cutoff_iso" \
    --argjson epics "$epics_with_children" --argjson merged "$merged" --argjson failures "$failures" \
    --arg alerts "$alerts" --arg scheduler "$scheduler" \
    '{captured_at_utc:$captured_at,window_start_utc:$window_start,open_roadmap_epics:$epics,merged_pull_requests_24h:$merged,failed_workflow_runs_24h:$failures,head_watch_alerts_24h:$alerts,scheduler_log_24h:$scheduler}')" || return 1
}

supply_cut_parent_is_eligible() {
  local parent_json="$1" epic="$2"
  jq -e --argjson epic "$epic" '
    .number == $epic
    and ((.state | ascii_upcase) == "OPEN")
    and any(.labels[]?; .name == "roadmap-epic")
    and all(.labels[]?; .name != "on-hold" and .name != "needs-info")
  ' <<< "$parent_json" >/dev/null 2>&1
}

supply_cut_plan_is_valid() {
  jq -e '
    type == "object" and (keys == ["tickets"])
    and (.tickets | type == "array" and length <= 6)
    and all(.tickets[];
      (.epic | type == "number" and floor == . and . > 0)
      and (.title | type == "string" and length >= 8 and length <= 160 and (contains("\n") | not))
      and (.body | type == "string" and length >= 80 and length <= 12000
        and (ascii_downcase | split("\n") | any(. == "## why"))
        and (ascii_downcase | split("\n") | any(. == "## acceptance criteria"))
        and (ascii_downcase | split("\n") | any(. == "## duplicates checked") | not))
      and (.search_terms | type == "array" and length >= 1 and length <= 3
        and length == (unique | length)
        and all(.[]; type == "string" and length >= 3 and length <= 80 and (contains("\n") | not)))
    )
  ' "$1" >/dev/null 2>&1
}

supply_cut_duplicate_hits() {
  local issues="$1" prs="$2"
  jq -e 'any(.[]; ((.state | ascii_upcase) == "OPEN"))' <<< "$issues" >/dev/null 2>&1 && return 0
  jq -e 'any(.[]; ((.state | ascii_upcase) == "MERGED"))' <<< "$prs" >/dev/null 2>&1 && return 0
  (( $(jq 'length' <<< "$issues") >= 100 || $(jq 'length' <<< "$prs") >= 100 ))
}

supply_cut_duplicate_summary() {
  jq -r 'if length == 0 then "none" else map("#\(.number) (\(.state | ascii_downcase))") | join(", ") end' <<< "$1"
}

supply_cut_safe_public_text() {
  case "$1" in
    *'/'Users'/'*|*'/'home'/'*|*'/'tmp'/'*|*'/'var/folders'/'*|*'C:\'Users'\'*) return 1 ;;
  esac
  return 0
}

supply_cut_apply_plan_inner() {
  local repo="$1" plan_file="$2" root="${3:-${ZF_REPO_DIR:-$PWD}}" ticket_count i epic title body term parent_json issue_hits pr_hits
  local issue_summary pr_summary duplicate duplicates_checked full_body created_url
  [[ "$repo" =~ ^[^[:space:]]+/[^[:space:]]+$ ]] || return 64
  supply_cut_plan_is_valid "$plan_file" || { echo 'supply-cut-runner: refused invalid proposal plan' >&2; return 2; }
  local runner_dir plan_json
  runner_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
  plan_json="$(node "$runner_dir/supply-cut-comment-targets.mjs" "$root" < "$plan_file")" || return 2
  ticket_count="$(jq '(.tickets | length)' <<< "$plan_json")"
  for ((i = 0; i < ticket_count; i += 1)); do
    epic="$(jq -r ".tickets[$i].epic" <<< "$plan_json")"
    title="$(jq -r ".tickets[$i].title" <<< "$plan_json")"
    body="$(jq -r ".tickets[$i].body" <<< "$plan_json")"
    if ! supply_cut_safe_public_text "$title$body"; then
      echo "supply-cut-runner: skipped proposal for #$epic because its text contains a host path" >&2
      continue
    fi
    parent_json="$(supply_cut_gh issue view "$epic" --repo "$repo" --json number,title,state,labels)" || return 1
    if ! supply_cut_parent_is_eligible "$parent_json" "$epic"; then
      echo "supply-cut-runner: skipped proposal for #$epic because its parent is no longer an eligible open roadmap epic" >&2
      continue
    fi
    duplicates_checked=''
    duplicate=0
    while IFS= read -r term; do
      [[ -n "$term" ]] || continue
      issue_hits="$(supply_cut_gh issue list --repo "$repo" --state all --search "$term" --limit 100 --json number,title,body,state,url,labels)" || return 1
      pr_hits="$(supply_cut_gh pr list --repo "$repo" --state all --search "$term" --limit 100 --json number,title,body,state,url,mergedAt)" || return 1
      jq -e 'type == "array"' <<< "$issue_hits" >/dev/null 2>&1 || return 1
      jq -e 'type == "array"' <<< "$pr_hits" >/dev/null 2>&1 || return 1
      issue_summary="$(supply_cut_duplicate_summary "$issue_hits")"
      pr_summary="$(supply_cut_duplicate_summary "$pr_hits")"
      duplicates_checked+="- issue search \"$term\": $issue_summary"$'\n'
      duplicates_checked+="- pull-request search \"$term\": $pr_summary"$'\n'
      if supply_cut_duplicate_hits "$issue_hits" "$pr_hits"; then duplicate=1; fi
    done < <(jq -r ".tickets[$i].search_terms[]" <<< "$plan_json")
    if (( duplicate )); then
      echo "supply-cut-runner: skipped duplicate proposal for #$epic"
      continue
    fi
    full_body="## Parent

Native sub-issue of open roadmap epic #$epic.

$body

## Duplicates checked:

$duplicates_checked"
    created_url="$(guarded_write gh issue create --repo "$repo" --title "$title" --body "$full_body" \
      --label ready-for-agent --parent "$epic")" || return $?
    [[ "$created_url" =~ /issues/[1-9][0-9]*$ ]] || {
      echo "supply-cut-runner: issue create returned no issue URL for #$epic" >&2
      return 1
    }
    echo "supply-cut-runner: created ${created_url##*/} under #$epic"
  done
}

supply_cut_apply_plan() {
  local repo="$1" plan_file="$2" root="${3:-${ZF_REPO_DIR:-$PWD}}"
  coord_lane_run supply-cut 0 supply_cut_apply_plan_inner "$repo" "$plan_file" "$root"
}

supply_cut_main() {
  local root="${1:-}" runtime="${2:-}" engine_root="${3:-}" repo prompt schema worker prompt_run worker_scratch result worker_rc=0
  [[ -d "$root" && -d "$runtime" && -d "$engine_root" ]] || { echo 'supply-cut-runner: runtime arguments are unavailable' >&2; return 64; }
  cd -- "$root" || return 1
  export ZF_REPO_DIR="$root"
  source "$engine_root/engine/lib.sh"
  repo="$(supply_cut_gh repo view --json nameWithOwner --jq .nameWithOwner)" || return 1
  [[ "${repo,,}" == 'zenowangzy/zenoforge' && ( -z "$REPO" || "${REPO,,}" == "${repo,,}" ) ]] || {
    echo 'supply-cut-runner: checkout is not the configured Zenoforge repository' >&2
    return 0
  }
  REPO="$repo"
  export REPO ZF_REPO="$repo"
  supply_cut_gather_evidence "$repo" "$runtime" "$AGENT_HOME" || return 1
  prompt="$engine_root/engine/mac-autopilot/supply-cut.prompt.md"
  schema="$engine_root/engine/mac-autopilot/supply-cut.schema.json"
  worker="$engine_root/engine/bin/worker"
  [[ -r "$prompt" && -r "$schema" && -x "$worker" ]] || return 1
  prompt_run="$runtime/.supply-cut.prompt.md"
  {
    cat -- "$prompt"
    printf '\n%s\n' "$(matt_skills_note "$root" to-tickets)"
    printf '\n## Evidence snapshot\n\n```json\n%s\n```\n' "$SUPPLY_CUT_EVIDENCE"
  } > "$prompt_run" || return 1
  worker_scratch="${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}"
  if WORKER_BACKEND=luna bash "$worker" supply-cut "$root" "$prompt_run" "$schema"; then
    worker_rc=0
  else
    worker_rc=$?
  fi
  (( worker_rc == 0 )) || return "$worker_rc"
  result="$worker_scratch/luna/supply-cut/last.md"
  [[ -r "$result" ]] || { echo 'supply-cut-runner: worker result is unavailable' >&2; return 1; }
  ZF_SUPPLY_CUT_LOG="$runtime/supply-cut.log" supply_cut_apply_plan "$repo" "$result" "$root"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  supply_cut_main "$@"
fi
