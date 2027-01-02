#!/usr/bin/env bash
set -uo pipefail
export ZF_GH_NO_CACHE=1
source "$(dirname -- "${BASH_SOURCE[0]}")/../engine/lib.d/transport.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/merge-pr-bootstrap.sh"

merge_pr_root() { git rev-parse --show-toplevel 2>/dev/null; }

merge_pr_repo_from_origin() {
  local origin="${1:-}" owner repo
  if [[ "$origin" =~ ^https://github\.com/([^/[:space:]?#]+)/([^/[:space:]?#]+)/?$ ]]; then
    owner="${BASH_REMATCH[1]}"
    repo="${BASH_REMATCH[2]}"
  elif [[ "$origin" =~ ^ssh://([^/@:]+@)?github\.com(:[0-9]+)?/([^/[:space:]?#]+)/([^/[:space:]?#]+)/?$ ]]; then
    owner="${BASH_REMATCH[3]}"
    repo="${BASH_REMATCH[4]}"
  elif [[ "$origin" =~ ^([^/@:]+@)?github\.com:([^/[:space:]?#]+)/([^/[:space:]?#]+)/?$ ]]; then
    owner="${BASH_REMATCH[2]}"
    repo="${BASH_REMATCH[3]}"
  else
    return 1
  fi
  repo="${repo%.git}"
  [[ "$owner/$repo" =~ ^[[:alnum:]_.-]+/[[:alnum:]_.-]+$ ]] || return 1
  printf '%s/%s\n' "$owner" "$repo"
}

merge_pr_repo_choice() {
  local pr="${1:-}" root origin selected_repo
  [[ -n "${GH_REPO:-}" ]] && { printf '%s\n' "$GH_REPO"; return 0; }
  if root="$(merge_pr_root)"; then
    if git -C "$root" remote 2>/dev/null | grep -Fxq origin; then
      origin="$(git -C "$root" remote get-url origin 2>/dev/null)" \
        || origin="$(git -C "$root" config --get remote.origin.url 2>/dev/null)" \
        || origin='<unreadable>'
      if selected_repo="$(merge_pr_repo_from_origin "$origin")"; then
        printf '%s\n' "$selected_repo"
        return 0
      fi
      merge_pr_refuse "$pr" "origin '$origin' is not a supported github.com origin" 'set GH_REPO=owner/repo'
      return 1
    fi
  fi
  printf 'ZenoWangzy/zenoforge\n'
}

if ! source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/engine/land-admit.sh" 2>/dev/null; then
  printf 'merge-pr: cannot load engine/land-admit.sh\n' >&2
  return 1 2>/dev/null || exit 1
fi

merge_pr_external_source_failure() {
  local head_sha="$1" reason="$2" url job log
  [[ "$head_sha" =~ ^[0-9a-f]{40}$ && "$reason" == 'failed checks: clean-host-install' ]] || return 1
  url="$(gh api "repos/{owner}/{repo}/commits/$head_sha/check-runs?check_name=clean-host-install&per_page=10" --jq '[.check_runs[] | select(.conclusion == "failure") | .details_url] | first // empty' 2>/dev/null)" || return 1
  job="$(sed -n 's#.*/job/\([0-9][0-9]*\).*#\1#p' <<<"$url")"
  [[ -n "$job" ]] || return 1
  log="$(gh api "repos/{owner}/{repo}/actions/jobs/$job/logs" 2>/dev/null)" || return 1
  grep -Eq 'E: Failed to fetch https?://' <<<"$log" \
    && grep -Eq '403 Forbidden|404 Not Found|Could not resolve|Connection failed|Connection timed out' <<<"$log"
}

merge_pr_refuse() { local fix="${3:-}" refusal_class=fix reason="${2,,}"
  case "$reason" in
    'parallel rebase'*|'lock held'*|'lock is held'*|'lock busy'*|'merge lock held'*|'merge lock is held'*|'merge lock busy'*|'merge in progress'*|'merge is in progress'*|'another merge'*|'pr head changed before the pin dry run'*|'pr head changed before the engine artifact preflight'*) refusal_class=contention ;;
    *'live engine artifact is unavailable'*|*'artifact preflight timed out'*|*'required target configuration preflight failed'*) refusal_class=transient; : "${fix:=host side: fix the live engine artifact or target configuration on this host; the worker must not change code; retry once the host is fixed}" ;;
    'host alert'*) refusal_class=host ;;
    'could not'*|cannot*) refusal_class=transient; : "${fix:=retry; if it repeats check gh auth status, the network and the checkout path}" ;;
    *) if [[ "$reason" == *'waits for pr ci:'* ]] || [[ "$reason" == *'pending checks:'* && "$reason" != *'missing required checks:'* && "$reason" != *'failed checks:'* ]]; then refusal_class=pending; fi ;;
  esac
  printf 'refusing to merge PR #%s: %s%s\n' "$1" "$2" "${fix:+; fix: $fix}" >&2
  printf 'refuse:merge-pr:%s\n' "$refusal_class" >&2
  return 1
}

merge_pr_join_checks() {
  local separator='' check_name
  for check_name in "$@"; do
    printf '%s%s' "$separator" "$check_name"
    separator=', '
  done
}

# Ruling zenoforge-limited-allow-research-first-2026-11-05: a PR body must cite
# researched prior art. PRs that touch only test files are exempt.
merge_pr_prior_art_ok() {
  local pr="$1" view body section
  if ! view="$(merge_pr_view "$pr" body,files,commits 2>/dev/null)" || ! jq -e '
      (.body | type == "string") and (.files | type == "array"
        and all(.[]; (.path | type) == "string"))' <<<"$view" >/dev/null 2>&1; then
    merge_pr_refuse "$pr" 'could not read the PR body and file list as JSON'
    return 1
  fi
  # A reused branch name can turn a new PR into someone's old commits (#413).
  if jq -e '(.commits[-1].committedDate // null) as $at
      | $at != null and (now - ($at | fromdateiso8601)) > 86400' <<<"$view" >/dev/null 2>&1; then
    merge_pr_refuse "$pr" 'PR head commit is over 24 hours old: check the branch is yours, then rebase it'
    return 1
  fi
  # shortcut: test-file naming is a path heuristic, tighten if a non-test file matches it.
  if jq -e '(.files | length) > 0 and all(.files[].path;
      test("(^|/)(tests?|__tests__|fixtures)/") or test("\\.(test|spec)\\.[^/]+$"))' \
      <<<"$view" >/dev/null; then
    return 0
  fi
  body="$(jq -r '.body' <<<"$view" | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
  section="$(awk '/^##[ \t]+prior-art[ \t]*$/ {on=1; next}
    on && /^##?[ \t]/ {on=0}
    on' <<<"$body")"
  if ! grep -Eq '^##[[:space:]]+prior-art[[:space:]]*$' <<<"$body"; then
    merge_pr_refuse "$pr" 'PR body has no "## prior-art" section (see ruling zenoforge-limited-allow-research-first-2026-11-05)' 'add a "## prior-art" section with a source URL, or a "no external prior art: <reason>" line, to the PR body'
    return 1
  fi
  if ! grep -Eq 'https?://[^[:space:])>]+|^no external prior art:[[:space:]]*[^[:space:]]' <<<"$section"; then
    merge_pr_refuse "$pr" '"## prior-art" needs a source URL or a line "no external prior art: <reason>"'
    return 1
  fi
  if jq -e 'any(.files[].path;
      (startswith("engine/") or startswith("tools/"))
      and (test("(^|/)(tests?|__tests__|fixtures)/") | not)
      and (test("\\.(test|spec)\\.[^/]+$") | not)
      and (test("(^|/)test-env\\.sh$") | not)
      and (test("\\.(md|rst|txt|log)$") | not))' <<<"$view" >/dev/null \
    && ! grep -Eiq '^[[:space:]]*([-*][[:space:]]*)?live evidence:[[:space:]]+[^[:space:]]' <<<"$body"; then
    printf 'merge-pr: warning: PR #%s changes engine runtime code but has no Live evidence line\n' "$pr" >&2
  fi
}

merge_pr_cli_required() {
  python3 -c '
import json, re, sys
from pathlib import Path

files = json.load(sys.stdin)
lines = Path(sys.argv[1]).read_text().splitlines()
on = pull = paths = found = False
patterns = []
for line in lines:
    if not line.strip() or line.lstrip().startswith("#"):
        continue
    if not line.startswith(" "):
        if paths: break
        on, pull = line.strip() == "on:", False
    elif on and line.startswith("  ") and not line.startswith("   "):
        if paths: break
        pull = line.strip() == "pull_request:"
    elif pull and line.startswith("    ") and not line.startswith("     "):
        if paths: break
        paths = line.strip() == "paths:"
        found |= paths
    elif paths:
        match = re.fullmatch(r" {6}-\s+(.+?)\s*", line)
        if not match: raise ValueError("unreadable paths")
        value = re.split(r"\s+#", match.group(1), maxsplit=1)[0].strip()
        if value.startswith(chr(34)): value = json.loads(value)
        elif value.startswith(chr(39)) and value.endswith(chr(39)): value = value[1:-1].replace(chr(39) * 2, chr(39))
        if not isinstance(value, str) or not value: raise ValueError("empty path")
        patterns.append(value)
if not found or not patterns: raise ValueError("missing pull_request paths")

def compile_pattern(pattern):
    result, i = "", 0
    while i < len(pattern):
        c = pattern[i]
        if c == "\\":
            i += 1
            if i == len(pattern): raise ValueError("invalid path escape")
            result += re.escape(pattern[i])
        elif c == "*":
            if pattern[i:i+2] == "**":
                i += 1
                if i + 1 < len(pattern) and pattern[i+1] == "/":
                    result += "(?:.*/)?"
                    i += 1
                else: result += ".*"
            else: result += "[^/]*"
        elif c == "[":
            end = pattern.find("]", i + 1)
            if end < 0: raise ValueError("invalid path range")
            result += pattern[i:end+1]
            i = end
        elif c in "?+": result += c
        else: result += re.escape(c)
        i += 1
    return re.compile("^" + result + "$")

compiled = [(not p.startswith("!"), compile_pattern(p[1:] if p.startswith("!") else p)) for p in patterns]
def matches(path):
    included = False
    for positive, pattern in compiled:
        if pattern.fullmatch(path): included = positive
    return included
print("true" if any(matches(path) for path in files) else "false")
' "$2" <<<"$1" 2>/dev/null
}

merge_pr_update_branch_reuse() {
  local pr="$1" head_sha="$2" root git_dir validator candidate
  root="$(merge_pr_root)" || return 1
  git -C "$root" cat-file -e "$head_sha^{commit}" 2>/dev/null || {
    git -C "$root" fetch -q --no-tags origin "+refs/pull/$pr/head:refs/zf-merge-pr/$pr" || return 1
  }
  [[ $(git -C "$root" show -s --format=%P "$head_sha" 2>/dev/null | awk '{print NF}') == 2 ]] || return 1
  git -C "$root" fetch -q --no-tags origin +refs/heads/main:refs/remotes/origin/main "+refs/pull/$pr/head:refs/zf-merge-pr/$pr" || return 1
  [[ "$(git -C "$root" rev-parse "refs/zf-merge-pr/$pr" 2>/dev/null)" == "$head_sha" ]] || return 1
  git_dir="$(git -C "$root" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  mkdir -p "$git_dir/tmp" || return 1
  validator="$(mktemp "$git_dir/tmp/update-branch-reuse.XXXXXX.mjs")" || return 1
  if ! git -C "$root" show origin/main:engine/update-branch-reuse.mjs > "$validator" 2>/dev/null; then
    rm -f -- "$validator"
    return 1
  fi
  if ! candidate="$(cd -- "$root" && node "$validator" "$pr" "$head_sha" 2>/dev/null)"; then
    rm -f -- "$validator"
    return 1
  fi
  rm -f -- "$validator"
  printf '%s\n' "$candidate"
}

merge_pr_changed_files_json() {
  local pr="$1" head_sha="$2" file_rows
  file_rows="$(gh_pr_files_cached "$(gh_key_cache_repo)" "$pr" "$head_sha" 2>/dev/null)" || return 1
  jq -sec '
    if length == 0 or any(.[]; type != "array") or any(.[][]; (.filename | type != "string" or length == 0) or (.previous_filename != null and (.previous_filename | type != "string" or length == 0))) then error("invalid files") else
      [ .[][] | .filename, (.previous_filename // empty) ] | if length == 0 then error("empty files") else . end end
  ' <<<"$file_rows" 2>/dev/null
}

merge_pr_ci_green_check_count() {
  local pr="$1" head_sha="$2" success_only="${3:-false}" with_url="${4:-false}" excluded="${5:-[]}" view runs run run_id run_conclusion jobs files engine cli head_workflow head_cli result check_runs run_ids run_details details candidate="${6:-}" protect_engine_tests="${7:-false}" reuse=false empty_sel=false
  files="$(merge_pr_changed_files_json "$pr" "$head_sha")" || { printf 'could not read PR files for cli checks\n'; return 1; }
  engine="$(merge_pr_cli_required "$files" "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/.github/workflows/engine-tests.yml")" || { printf 'could not read engine-tests pull_request paths\n'; return 1; }
  jobs='[]'
  if [[ "$engine" == true ]]; then
    runs="$(gh api --paginate "repos/{owner}/{repo}/actions/workflows/engine-tests.yml/runs?head_sha=$head_sha&event=pull_request&per_page=100" 2>/dev/null)" || { printf 'could not read engine-tests runs for %s\n' "$head_sha"; return 1; }
    run="$(jq -sc --arg sha "$head_sha" --argjson pr "$pr" '
      if length == 0 or any(.[]; type != "object" or (.workflow_runs | type != "array"))
        or any(.[].workflow_runs[]; type != "object" or (.id | type != "number") or (.head_sha | type != "string") or (.event | type != "string") or (.path | type != "string") or (.status | type != "string") or (.pull_requests | type != "array")) then error("invalid runs") else
        [.[].workflow_runs[] | select(.head_sha == $sha and .event == "pull_request" and .path == ".github/workflows/engine-tests.yml" and ((.pull_requests | length) == 0 or any(.pull_requests[]; .number == $pr)))] | max_by(.id) // null end
    ' <<<"$runs" 2>/dev/null)" || { printf 'could not read engine-tests runs for %s\n' "$head_sha"; return 1; }
    if [[ "$run" == null ]]; then
      check_runs="$(gh api --paginate "repos/{owner}/{repo}/commits/$head_sha/check-runs?per_page=100" 2>/dev/null)" || { printf 'could not read engine-tests check runs for %s\n' "$head_sha"; return 1; }
      run_ids="$(jq -sr '
        if length == 0 or any(.[]; type != "object" or (.check_runs | type != "array")) then error("invalid check runs") else
          [ .[] | .check_runs[] | .details_url? | select(type == "string") | try capture("/actions/runs/(?<id>[0-9]+)/job/").id catch empty ] | unique | .[]
        end
      ' <<<"$check_runs" 2>/dev/null)" || { printf 'could not read engine-tests check runs for %s\n' "$head_sha"; return 1; }
      if [[ -n "$run_ids" ]]; then
        run_details=''
        while IFS= read -r run_id; do
          details="$(gh api "repos/{owner}/{repo}/actions/runs/$run_id" 2>/dev/null)" || { printf 'could not read engine-tests run %s\n' "$run_id"; return 1; }
          if [[ -n "$run_details" ]]; then run_details+=$'\n'; fi
          run_details+="$details"
        done <<<"$run_ids"
        run="$(jq -sc --arg sha "$head_sha" --argjson pr "$pr" '
          if length == 0 or any(.[]; type != "object" or (.id | type != "number") or (.head_sha | type != "string") or (.event | type != "string") or (.path | type != "string") or (.status | type != "string") or (.pull_requests | type != "array")) then error("invalid runs") else
            [.[] | select(.head_sha == $sha and .event == "pull_request" and .path == ".github/workflows/engine-tests.yml" and ((.pull_requests | length) == 0 or any(.pull_requests[]; .number == $pr)))] | max_by(.id) // null end
        ' <<<"$run_details" 2>/dev/null)" || { printf 'could not read engine-tests runs for %s\n' "$head_sha"; return 1; }
      fi
    fi
    [[ "$run" != null ]] || { printf 'pending checks: engine-tests run not started\n'; return 1; }
    [[ "$(jq -r '.status' <<<"$run")" == completed ]] || { printf 'pending checks: engine-tests run\n'; return 1; }
    run_conclusion="$(jq -r '.conclusion // empty' <<<"$run")"
    case "$run_conclusion" in
      cancelled)
        printf 'cancelled checks: engine-tests run\n'
        return 1
        ;;
      failure|timed_out|action_required|startup_failure)
        printf 'failed checks: engine-tests run\n'
        return 1
        ;;
    esac
    run_id="$(jq -r '.id' <<<"$run")"
    jobs="$(gh api --paginate "repos/{owner}/{repo}/actions/runs/$run_id/jobs?per_page=100&filter=all" 2>/dev/null)" || { printf 'could not read engine-tests suite selection\n'; return 1; }
    jobs="$(jq -sec --arg sha "$head_sha" --argjson run "$run_id" --arg run_conclusion "$(jq -r '.conclusion // empty' <<<"$run")" '
      if length == 0 or any(.[]; type != "object" or (.jobs | type != "array") or (.total_count | type != "number")) then error("invalid jobs") else
        (map(.jobs | length) | add) as $length
        | if any(.[]; .total_count > $length) then error("incomplete jobs") else [.[].jobs[]] end
        | if any(.[]; (.name | type != "string") or (.run_attempt | type != "number") or .head_sha != $sha or .run_id != $run or (.id | type != "number") or (.status | type != "string")) then error("invalid job") else . end
        | . as $all
        | ([$all[] | select(.name == "select") | .run_attempt] | max) as $attempt
        | if $attempt == null then error("invalid selection") else
          ([$all[] | select(.name == "select" and .run_attempt == $attempt)]) as $selectors
          | if ($selectors | length) != 1 or $selectors[0].status != "completed" or $selectors[0].conclusion != "success" then error("invalid selection") else
            ($selectors[0]) as $selector
            | ([$selector.steps[]? | select(.name == "Confirm update-branch reuse marker")]) as $markers
            | ([$selector.steps[]? | select(.name == "Confirm empty selection marker")]) as $empty_markers
            | ([$all[] | select(.run_attempt == $attempt and .name == "suites")]) as $skipped_suites
            | ([$all[] | select(.run_attempt == $attempt and (.name | startswith("suites")))]) as $selection
            | if $run_conclusion == "success" and ($markers | length) == 1 and $markers[0].status == "completed" and $markers[0].conclusion == "success"
              and ($skipped_suites | length) == 1 and $skipped_suites[0].status == "completed" and $skipped_suites[0].conclusion == "skipped"
              and ($selection | length) == 1 then {reuse:true,empty:false,selection:[]}
              elif $run_conclusion == "success" and ($empty_markers | length) == 1 and $empty_markers[0].status == "completed" and $empty_markers[0].conclusion == "success"
              and ($skipped_suites | length) == 1 and $skipped_suites[0].status == "completed" and $skipped_suites[0].conclusion == "skipped"
              and ($selection | length) == 1 then {reuse:false,empty:true,selection:[]}
              elif ($selection | length) == 0 or any($selection[]; .name | test("^suites \\([0-9]+\\)$") | not)
                or (($selection | map(.name) | unique | length) != ($selection | length)) then error("invalid selection") else
                ($selection | map(.name)) as $names
                | [$all[] | select(.run_attempt >= $attempt and (.name as $name | $names | index($name) != null))]
                | group_by(.name) | map(max_by([.run_attempt, .id])) as $selected
                | {reuse:false,empty:false,selection:$selected} end end end end
      ' <<<"$jobs" 2>/dev/null)" || { printf 'could not read engine-tests suite selection\n'; return 1; }
    reuse="$(jq -r '.reuse' <<<"$jobs")"
    empty_sel="$(jq -r '.empty' <<<"$jobs")"
    jobs="$(jq -c '.selection' <<<"$jobs")"
    if [[ "$reuse" == true ]]; then
      [[ -n "$candidate" ]] || candidate="$(merge_pr_update_branch_reuse "$pr" "$head_sha" 2>/dev/null)" || candidate=''
      [[ -n "$candidate" ]] || { printf 'pending checks: engine-tests run not started\n'; return 1; }
    fi
  fi
  cli="$(merge_pr_cli_required "$files" "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/.github/workflows/cli-tests.yml")" || { printf 'could not read cli-tests pull_request paths\n'; return 1; }
  head_workflow="$(gh api -H 'Accept: application/vnd.github.raw' "repos/{owner}/{repo}/contents/.github/workflows/cli-tests.yml?ref=$head_sha" 2>/dev/null)" || { printf 'could not read cli-tests pull_request paths at %.12s\n' "$head_sha"; return 1; }
  head_cli="$(merge_pr_cli_required "$files" <(printf '%s\n' "$head_workflow"))" || { printf 'could not read cli-tests pull_request paths at %.12s\n' "$head_sha"; return 1; }
  [[ "$head_cli" != true ]] || cli=true
  view="$(if [[ "$with_url" == true ]]; then merge_pr_rollup_rest "$pr"; else gh pr view "$pr" --json headRefOid,statusCheckRollup 2>/dev/null || merge_pr_rollup_rest "$pr" 2>/dev/null; fi)" || { printf 'could not read PR CI checks for %s\n' "$head_sha"; return 1; }
  # headRefOid anchors the rollup to this commit; GitHub CheckRuns have no per-check SHA.
  result="$(jq -erc --arg sha "$head_sha" --arg strict "$success_only" --arg details "$with_url" --arg reuse "$reuse" --arg empty_sel "$empty_sel" --arg protect_engine_tests "$protect_engine_tests" --argjson jobs "$jobs" --argjson cli "$cli" --argjson excluded "$excluded" '
    def check_run_time: .startedAt // .completedAt;
    def excluded_name($name): any($excluded[]; . == $name);
    def check_unlisted:
      . as $check | ($check.name // $check.context) as $name
      | (($protect_engine_tests == "true" and ($check.workflowName == "engine-tests" or $check.workflowName == "cli-tests")) or (excluded_name($name) | not));
    def required_unlisted:
      . as $need | (($protect_engine_tests == "true" and ($need.workflow == "engine-tests" or $need.workflow == "cli-tests")) or (excluded_name($need.name) | not));
    def job_unlisted: ($protect_engine_tests == "true" or (excluded_name(.name) | not));
    def completed_success:
      if .__typename == "CheckRun" then
        .status == "COMPLETED"
        and (if $strict == "true" then .conclusion == "SUCCESS"
          or ($reuse == "true" and .workflowName == "engine-tests" and .name == "suites" and .conclusion == "SKIPPED")
          or ($empty_sel == "true" and .workflowName == "engine-tests" and .name == "suites" and .conclusion == "SKIPPED")
          or ($reuse == "true" and .workflowName == "engine-tests" and .name == "tighten-ratchet-baselines" and .conclusion == "SKIPPED")
          or ($empty_sel == "true" and .workflowName == "engine-tests" and .name == "tighten-ratchet-baselines" and .conclusion == "SKIPPED")
          else (.conclusion == "SUCCESS" or .conclusion == "SKIPPED" or .conclusion == "NEUTRAL") end)
      elif .__typename == "StatusContext" then .state == "SUCCESS" and $strict == "false"
      else false end;
    def required_check($need): .__typename == "CheckRun" and .workflowName == $need.workflow
      and .name == $need.name and (if $need.id then ((.detailsUrl // .htmlUrl // "") | endswith("/job/" + ($need.id | tostring))) else true end);
    . as $view
    | ($view.statusCheckRollup // null) as $checks
    | select($view.headRefOid == $sha)
    | select($checks | type == "array")
    | ([$checks[] | select(.__typename == "CheckRun" and check_run_time != null)]
      | group_by([.workflowName, .name])
      | map(max_by(check_run_time))) as $newest_check_runs
    | ([$checks[] | select(.__typename != "CheckRun" or check_run_time == null)]) as $single_checks
    | ($newest_check_runs + $single_checks) as $current_checks
    | ($current_checks | map(select(check_unlisted))) as $counted_checks
    | ([$jobs[] | {name, id, workflow:"engine-tests"}] + (if $cli then [{name:"cli", workflow:"cli-tests"}] else [] end) | map(select(required_unlisted))) as $required
    | ([$required[] | . as $need | select(any($counted_checks[]; required_check($need)) | not) | .name]) as $missing
    | ([$counted_checks[] | select((.__typename == "CheckRun" and .status != "COMPLETED") or (.__typename == "StatusContext" and .state == "PENDING")) | (.name // .context)]
      + [$jobs[] | select(job_unlisted and .status != "completed") | .name] | unique) as $pending
    | ([$counted_checks[] | select(completed_success | not) | select((.__typename == "CheckRun" and .status == "COMPLETED") or (.__typename == "StatusContext" and .state != "PENDING") or (.__typename != "CheckRun" and .__typename != "StatusContext")) | (.name // .context)]
      + [$jobs[] | select(job_unlisted and .status == "completed" and .conclusion != "success") | .name]
      + [$required[] | . as $need | $counted_checks[] | select(required_check($need) and .status == "COMPLETED" and .conclusion != "SUCCESS") | .name] | unique) as $failed
    | ([if ($missing | length) > 0 then "missing required checks: " + ($missing | join(", ")) else empty end,
        if ($pending | length) > 0 then "pending checks: " + ($pending | join(", ")) else empty end,
        if ($failed | length) > 0 then "failed checks: " + ($failed | join(", ")) else empty end] | join("; ")) as $error
    | if $error != "" then {error: $error}
      elif $details == "true" then {count: ([$counted_checks | length, ([$counted_checks[] | select(.workflowName == "engine-tests") | (.htmlUrl // .workflowUrl // empty) | select(type == "string" and length > 0)] | first // "")] | @tsv)}
      else {count: ($counted_checks | length | tostring)} end
  ' <<<"$view" 2>/dev/null)" || { printf 'could not read PR CI checks for %s\n' "$head_sha"; return 1; }
  if jq -e 'has("error")' <<<"$result" >/dev/null; then jq -r '.error' <<<"$result"; return 1; fi
  if [[ "$reuse" == true ]]; then
    printf 'merge-pr: receipt: update-branch reused PR %.12s and main %.12s at %.12s; current green checks %s\n' \
      "$(jq -r '.previousHead' <<<"$candidate")" "$(jq -r '.mainSha' <<<"$candidate")" "$head_sha" "$(jq -r '.count' <<<"$result")" >&2
  fi
  jq -r '.count' <<<"$result"
}

merge_pr_external_ci_green_check_count() {
  local pr="$1" head_sha="$2" excluded="${3:-[]}" view count
  view="$(gh pr view "$pr" --json headRefOid,statusCheckRollup 2>/dev/null || merge_pr_rollup_rest "$pr" 2>/dev/null)" || return 1
  count="$(jq -er --arg sha "$head_sha" --argjson excluded "$excluded" '
    def check_run_time: .startedAt // .completedAt;
    def completed_success:
      if .__typename == "CheckRun" then
        .status == "COMPLETED"
        and (.conclusion == "SUCCESS" or .conclusion == "SKIPPED" or .conclusion == "NEUTRAL")
      elif .__typename == "StatusContext" then .state == "SUCCESS"
      else false end;
    def unlisted: . as $check | any($excluded[]; . == $check) | not;
    . as $view
    | ($view.statusCheckRollup // null) as $checks
    | select($view.headRefOid == $sha)
    | select($checks | type == "array" and length > 0)
    | ([$checks[] | select(.__typename == "CheckRun" and check_run_time != null)]
      | group_by([.workflowName, .name])
      | map(max_by(check_run_time))) as $newest_check_runs
    | ([$checks[] | select(.__typename != "CheckRun" or check_run_time == null)]) as $single_checks
    | ($newest_check_runs + $single_checks) as $current_checks
    | ($current_checks | map(select((.name // .context) | unlisted))) as $counted_checks
    | select(all($counted_checks[]; completed_success))
    | select(any($counted_checks[]; .__typename == "CheckRun" and (.workflowName | type == "string" and length > 0)))
    | $counted_checks | length
  ' <<<"$view" 2>/dev/null)" || return 1
  printf '%s\n' "$count"
}

merge_pr_is_engine_repo() {
  local repo_name="${1,,}" configured_engine_repo="${ZF_ENGINE_REPO:-ZenoWangzy/zenoforge}"
  [[ "$repo_name" == "${configured_engine_repo,,}" ]]
}

merge_pr_non_runtime() {
  local pr="$1" view="$2"
  if jq -r '.files[].path' <<<"$view" | grep -E "$MERGE_PR_GATE_RE" | grep -qv '\.md$'; then return 1; fi
  gh pr diff "$pr" 2>/dev/null | bash "$(dirname -- "${BASH_SOURCE[0]}")/pr-runtime-class.sh" >/dev/null
}

merge_pr_light_checks_ok() {
  jq -er --arg sha "$1" '
    def t: .startedAt // .completedAt;
    select(.headRefOid == $sha and (.statusCheckRollup | type == "array"))
    | ([.statusCheckRollup[] | select(.__typename == "CheckRun" and t != null
        and ((.workflowName == "engine-tests" and .name == "select") or (.workflowName == "public-text" and .name == "guard") or .workflowName == "comment-ratchet"))]
      | group_by([.workflowName, .name]) | map(max_by(t))) as $light
    | select(any($light[]; .name == "select") and any($light[]; .name == "guard"))
    | select(all($light[]; .status == "COMPLETED" and .conclusion == "SUCCESS"))
    | $light | length'
}

merge_pr_test_receipt_ok() {
  local pr="$1" is_engine_repo="${2:-false}" head_sha="${3:-}" excluded="${4:-[]}" view count reason=''
  if ! view="$(merge_pr_view "$pr" body,files,commits 2>/dev/null)" \
    || ! jq -e '.files | type == "array" and length > 0' <<<"$view" >/dev/null 2>&1; then
    merge_pr_refuse "$pr" 'could not read the PR file list for the CI receipt'
    return 1
  fi
  if jq -e 'all(.files[].path; test("\\.md$"))' <<<"$view" >/dev/null 2>&1; then
    return 0
  fi
  if [[ -z "$head_sha" ]]; then
    head_sha="$(merge_pr_head_sha "$pr")" || {
      merge_pr_refuse "$pr" 'could not read the PR head for the CI receipt'
      return 1
    }
  fi
  if [[ "$is_engine_repo" == true ]] && merge_pr_non_runtime "$pr" "$view" \
    && count="$(merge_pr_light_checks_ok "$head_sha" < <(gh pr view "$pr" --json headRefOid,statusCheckRollup 2>/dev/null || merge_pr_rollup_rest "$pr" 2>/dev/null))"; then
    printf 'merge-pr: receipt: non-runtime PR, %s light checks green at %.12s; engine PR merge gate checks selected CI rows\n' "$count" "$head_sha" >&2
    return 0
  fi
  if [[ "$is_engine_repo" == true ]]; then
    count="$(merge_pr_ci_green_check_count "$pr" "$head_sha" false false "$excluded")" || { reason="$count"; count=''; }
  else
    count="$(merge_pr_external_ci_green_check_count "$pr" "$head_sha" "$excluded")" || count=''
  fi
  if [[ -n "$count" ]]; then
    printf 'merge-pr: receipt: ci-green %s checks at %.12s\n' "$count" "$head_sha" >&2
    return 0
  fi
  if [[ "$is_engine_repo" == true && "$reason" == 'missing required checks:'* && "$reason" != *'failed checks:'* ]]; then
    reason="pending checks: missing PR CI rows: ${reason#missing required checks: }"
  fi
  if [[ "$is_engine_repo" == true && "$reason" == *'failed checks:'* ]]; then
    merge_pr_refuse "$pr" "$reason" 'read the failed or cancelled check details, repair failed checks or rerun cancelled workflows, push an updated head, then wait for PR CI'
    return 1
  fi
  merge_pr_refuse "$pr" "${reason:-PR CI has not completed all required test checks for $head_sha}" 'wait for PR CI to pass on this head, then rerun tools/merge-pr.sh <pr>'
  return 1
}

# Only this PR's own files: a main already over its baseline must not stop other merges.
merge_pr_size_ok() {
  local pr="$1" root files over comment
  root="$(merge_pr_root)" || {
    merge_pr_refuse "$pr" 'no git checkout: cannot run size-ratchet' 'run tools/merge-pr.sh from a clone of the repository'
    return 1
  }
  if [[ -f "$root/tools/comment-ratchet.mjs" ]] && ! git -C "$root" merge-base origin/main HEAD >/dev/null 2>&1; then
    local fetch_args=()
    [[ "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null)" != true ]] || fetch_args+=(--unshallow)
    git -C "$root" fetch -q --no-tags "${fetch_args[@]}" origin +refs/heads/main:refs/remotes/origin/main "+refs/pull/$pr/head:refs/zf-merge-pr/$pr" || { merge_pr_refuse "$pr" 'could not fetch the PR and main history for repository ratchets' 'restore access to the PR and main refs, then retry'; return 1; }
    git -C "$root" merge-base origin/main HEAD >/dev/null 2>&1 || { merge_pr_refuse "$pr" 'could not find a common merge base with origin/main for repository ratchets' 'check that this checkout contains the PR head and full history'; return 1; }
  fi
  [[ ! -f "$root/tools/comment-ratchet.mjs" ]] || comment="$(node "$root/tools/comment-ratchet.mjs" --changed origin/main 2>&1)" || { merge_pr_refuse "$pr" "$comment"; return 1; }; [[ ! -f "$root/tools/suppression-ratchet.mjs" ]] || comment="$(node "$root/tools/suppression-ratchet.mjs" --changed origin/main 2>&1)" || { merge_pr_refuse "$pr" "$comment"; return 1; }; over="$({ bash "$root/tools/size-ratchet.sh" 2>&1 || true; } | grep '^REFUSAL found=')" || return 0
  [[ "$(git -C "$root" rev-parse HEAD 2>/dev/null)" == "$(merge_pr_head_sha "$pr" 2>/dev/null)" ]] || return 0
  files="$(merge_pr_view "$pr" body,files,commits 2>/dev/null | jq -r '.files[].path')"
  over="$(awk 'FILENAME == ARGV[1] { own[$0] = 1; next } /^REFUSAL found="/ { for (path in own) if (index($0, "found=\"" path " ")) { print; next } }' <(printf '%s\n' "$files") - <<<"$over")"
  [[ -n "$over" ]] || return 0
  merge_pr_refuse "$pr" "$over"
}

# The prelude of scheduler.test.sh holds the text assertions every shard runs, so one stale grep turns all eight red.
merge_pr_with_tree() { # pr function: run function on an export of the PR's head
  local pr="$1" fn="$2" root tree ref="refs/zf-merge-pr/$1" rc=0
  root="$(merge_pr_root)" || {
    printf 'no git checkout: cannot run %s on the PR head\n' "$fn"
    return 1
  }
  git -C "$root" fetch -q origin "+pull/$pr/head:$ref" 2>&1 || return
  tree="$(mktemp -d)"
  if git -C "$root" archive "$ref" | tar -x -C "$tree"; then
    "$fn" "$tree" || rc=$?
  else
    rc=1
  fi
  rm -rf -- "$tree"
  return "$rc"
}
merge_pr_prelude_in() {
  SCHED_TEST_CASE=prelude timeout 900 bash "$1/engine/mac-autopilot/scheduler.test.sh" 2>&1 | tail -3
  return "${PIPESTATUS[0]}"
}
merge_pr_scheduler_prelude() { merge_pr_with_tree "$1" merge_pr_prelude_in; }
merge_pr_scheduler_prelude_ok() {
  local pr="$1" out touched head_sha green rc timeout_note=
  touched="$(merge_pr_view "$pr" body,files,commits 2>/dev/null | jq '[.files[].path | select(test("^engine/mac-autopilot/(scheduler(\\.sh|\\.d/|\\.test\\.sh)|config\\.template\\.json)"))] | length')" || touched=
  if [[ -z "$touched" ]]; then
    merge_pr_refuse "$pr" 'could not read PR files for the scheduler prelude check'
    return 1
  fi
  (( touched > 0 )) || return 0
  if head_sha="$(merge_pr_head_sha "$pr")" \
    && green="$(merge_pr_ci_green_check_count "$pr" "$head_sha" true)"; then
    printf 'prelude: ci-green %s checks at %.12s\n' "$green" "$head_sha"
    return 0
  fi
  if out="$(merge_pr_scheduler_prelude "$pr")"; then return 0; else rc=$?; fi
  if [[ "$rc" == 124 ]]; then timeout_note=' (timeout 900s)'; fi
  merge_pr_refuse "$pr" "scheduler.test.sh prelude failed rc=$rc$timeout_note: $out" 'fix the source, push the updated head, and wait for PR CI'
}
# These scans take seconds, so they run here and hold no merge on CI: #502 reached main past jq-arg-safety.
merge_pr_static_scans_in() {
  local scan rc=0
  for scan in jq-arg-safety jq-regex-safety scheduler-gh-timeout-safety zcode-launch-set source-extract-ratchet codex-plugins-off-lint; do
    timeout 120 bash "$1/engine/$scan.test.sh" 2>&1 | tail -3 | sed "s/^/$scan: /"
    [[ "${PIPESTATUS[0]}" == 0 ]] || rc=1
  done
  return "$rc"
}
merge_pr_static_scans() { merge_pr_with_tree "$1" merge_pr_static_scans_in; }
merge_pr_static_scans_ok() {
  local pr="$1" out touched
  touched="$(merge_pr_view "$pr" body,files,commits 2>/dev/null | jq '[.files[].path | select(test("^engine/.*\\.(sh|py|mjs)$"))] | length')" || touched=
  if [[ -z "$touched" ]]; then
    merge_pr_refuse "$pr" 'could not read PR files for the static scans'
    return 1
  fi
  (( touched > 0 )) || return 0
  out="$(merge_pr_static_scans "$pr")" && return 0
  merge_pr_refuse "$pr" "static scan failed: $out" 'fix the source finding, push the updated head, and wait for PR CI'
}
# review-family.test.sh greps the review dispatch lines: #599 changed one, its own CI was cancelled on merge, and main went red.
merge_pr_review_family_in() {
  timeout 200 bash "$1/engine/mac-autopilot/review-family.test.sh" 2>&1 | tail -5
  return "${PIPESTATUS[0]}"
}
merge_pr_review_family() { merge_pr_with_tree "$1" merge_pr_review_family_in; }
merge_pr_review_family_ok() {
  local pr="$1" out touched
  touched="$(merge_pr_view "$pr" body,files,commits 2>/dev/null | jq '[.files[].path | select(test("^engine/mac-autopilot/scheduler\\.d/(dispatch-queue|health-release|models)\\.sh$"))] | length')" || touched=
  if [[ -z "$touched" ]]; then
    merge_pr_refuse "$pr" 'could not read PR files for the review-family check'
    return 1
  fi
  (( touched > 0 )) || return 0
  out="$(merge_pr_review_family "$pr")" && return 0
  merge_pr_refuse "$pr" "review-family.test.sh failed: $out" 'fix the source, push the updated head, and wait for PR CI'
}
# suite-set-check.py refuses a pin that drops a baseline suite and has no retire path: a deleted suite merged, then stopped auto-pin (#614).
# A rename counts as a deletion unless it is a pure move (no changed lines) that stays a suite under engine/.
merge_pr_suite_delete_ok() {
  local pr="$1" head_sha="${2:-}" raw files deleted
  [[ "$head_sha" =~ ^[0-9a-f]{40,64}$ ]] || head_sha="$(merge_pr_head_sha "$pr")" || head_sha=""
  if [[ "$head_sha" =~ ^[0-9a-f]{40,64}$ ]] \
    && raw="$(gh_pr_files_cached "$(gh_key_cache_repo)" "$pr" "$head_sha" 2>/dev/null)"; then
    files="$raw"
  else
    merge_pr_refuse "$pr" 'could not read PR file statuses for the suite check'
    return 1
  fi
  if ! deleted="$(jq -rs 'def t: test("^engine/.*\\.test\\.(sh|py|mjs)$");
    add // [] | [.[] | select((.status == "removed" and (.filename | t))
      or (.status == "renamed" and (.previous_filename | t) and (((.changes // 1) != 0) or (.filename | t | not))))
      | (.previous_filename // .filename)] | join(", ")' <<<"$files")"; then
    merge_pr_refuse "$pr" 'could not read PR file statuses for the suite check'
    return 1
  fi
  [[ -z "$deleted" ]] && return 0
  merge_pr_refuse "$pr" "deletes or renames away test suite(s) $deleted: keep the suite; a pin that drops a baseline suite has no retire path"
}
# Silent revert (incident 2026-11-07): a PR that removes lines a PR merged in the last 24 h added to the same file, unless its title or body says it is a revert.
# shortcut: reads only the 10 newest merged PRs of the last 24 h, a revert of an older one passes; raise the cap if one slips through.
# Any failed read warns and passes: the check must never stop the merge lane on a gh failure.
merge_pr_revert_ok() {
  local pr="$1" head_sha="${2:-}" meta raw mine list merged num their_sha theirs hit file matched added
  if ! meta="$(gh api "repos/{owner}/{repo}/pulls/$pr" 2>/dev/null)"; then
    printf 'merge-pr: warning: could not read PR #%s for the revert check; not refusing\n' "$pr" >&2
    return 0
  fi
  if [[ ! "$head_sha" =~ ^[0-9a-f]{40,64}$ ]]; then
    head_sha="$(jq -er '.head.sha | select(type == "string" and test("^[0-9a-f]{40,64}$"))' <<<"$meta" 2>/dev/null)" || head_sha=""
  fi
  if [[ ! "$head_sha" =~ ^[0-9a-f]{40,64}$ ]] \
    || ! raw="$(gh_pr_files_cached "$(gh_key_cache_repo)" "$pr" "$head_sha" 2>/dev/null)" \
    || ! mine="$(jq -cs 'add // []' <<<"$raw" 2>/dev/null)"; then
    printf 'merge-pr: warning: could not read PR #%s for the revert check; not refusing\n' "$pr" >&2
    return 0
  fi
  jq -e '((.title // "") + "\n" + (.body // "")) | test("revert"; "i")' <<<"$meta" >/dev/null 2>&1 && return 0
  if ! list="$(gh api 'repos/{owner}/{repo}/pulls?state=closed&sort=updated&direction=desc&per_page=100' 2>/dev/null)" \
    || ! merged="$(jq -c --arg pr "$pr" --argjson since "$(date -u -d '24 hours ago' +%s)" \
      '[.[] | select(.merged_at != null and (.number | tostring) != $pr and (.merged_at | fromdateiso8601) >= $since) | {number, sha:(.head.sha // "")}] | .[0:10]' <<<"$list" 2>/dev/null)"; then
    printf 'merge-pr: warning: could not list merged PRs for the revert check; not refusing PR #%s\n' "$pr" >&2
    return 0
  fi
  while IFS=$'\t' read -r num their_sha; do
    if [[ ! "$their_sha" =~ ^[0-9a-f]{40,64}$ ]] \
      || ! raw="$(gh_pr_files_cached "$(gh_key_cache_repo)" "$num" "$their_sha" 2>/dev/null)" \
      || ! theirs="$(jq -cs 'add // []' <<<"$raw" 2>/dev/null)"; then
      printf 'merge-pr: warning: could not read merged PR #%s files for the revert check; skipping it\n' "$num" >&2
      continue
    fi
    # A file both PRs touch: removed lines of this PR that equal lines the merged PR added, at least 5 and half its added lines; lines this PR adds back elsewhere are a move (#1280).
    hit="$(printf '%s\n%s\n' "$mine" "$theirs" | jq -rs '
      def lines($s): [.patch // "" | split("\n")[] | select(startswith($s)) | .[1:] | select(test("\\S"))];
      def trim: gsub("^\\s+|\\s+$"; ""); .[0] as $mine | .[1] as $theirs | [$mine[] | lines("+")[] | trim] as $moved
      | $mine[] as $m | ($m | lines("-") | map(select(trim as $t | all($moved[]; . != $t)))) as $r | select($r | length > 0)
      | $theirs[] | select(.filename == $m.filename) | lines("+") as $a | select($a | length > 0)
      | ([$r[] as $x | select(any($a[]; . == $x))] | length) as $hit
      | select($hit >= 5 and $hit * 2 >= ($a | length))
      | "\($m.filename)\t\($hit)\t\($a | length)"')"
    hit="${hit%%$'\n'*}"
    if [[ -n "$hit" ]]; then
      IFS=$'\t' read -r file matched added <<<"$hit"
      merge_pr_refuse "$pr" "removes $matched lines of $file that merged PR #$num added ($added lines): a revert must say so in the PR title or body"
      return 1
    fi
  done < <(jq -r '.[] | "\(.number)\t\(.sha)"' <<<"$merged")
  return 0
}
# Paths that keep CI before merge; tools/quick-land.sh refuses them too and sends the change through a PR.
MERGE_PR_GATE_RE='^(tools/((merge-pr|merge-pr-bootstrap|pin-vecta|auto-pin)|merge-pr-pin-dry|zf-pin-dry|zf-pin-pr|quick-land)\.sh|engine/land-direct-main(-policy)?\.sh|engine/mac-autopilot/scheduler\.d/engine-batch-land\.sh|engine/eval/.*|engine/mac-autopilot/(bell|bell-loop|pin-lag)\.sh|engine/lib\.d/main-red(-bisect)?\.sh|engine/deploy-culprit\.sh|engine/worktree-lifecycle\.sh|engine/mac-autopilot/rescued_gc\.sh|engine/mac-autopilot/scheduler\.d/(cleanup|units)\.sh|engine/mac-autopilot/scheduler\.d/review-rules\.sh|engine/prompts/review-contract\.md|engine/notify\.sh|engine/ts-judge\.sh|engine/redact-secrets\.sh|engine/night/(authorization-readonly|production-tenant-marker-readonly|node-health-rules|maintainer-health-mail)\.sh|engine/night/acceptance-login-probe\.mjs|engine/systemd/zenoforge-(agent|daily-perf-report|health-mail|health-maintenance|label-churn|memory-check|owner-report-causes|retro|roi-collector|supervisor)\.service)$'
# Ruling zenoforge-instant-effect-2026-11-05: gates, evaluators, the pin, the watchdog and rollback keep CI before merge.
# Code that deletes clones and refs is held the same way: #485 reached main 95s into a CI run that then failed.
# A PR whose focused selection is empty skips the suites job (bucket "skipping"): that is a pass, not a wait (11-17).
merge_pr_gate_ci_ok() {
  local pr="$1" checks_json="$2" is_engine_repo="${3:-false}" excluded="${4:-[]}" head_sha="${5:-}" gate waiting view files engine cancelled workflow reason count
  if [[ ",${ZF_MERGE_OVERRIDE:-}," == *,gate-ci,* && "$is_engine_repo" != true ]]; then return 0; fi
  if [[ "$is_engine_repo" == true ]]; then
    cancelled="$(jq -r '[.[] | select(.bucket == "cancel") | .name] | unique | join(", ")' <<<"$checks_json")"
    if [[ -n "$cancelled" ]]; then
      merge_pr_refuse "$pr" "cancelled PR CI checks: $cancelled" 'read the cancelled check details, rerun the cancelled workflow on this head, then rerun tools/merge-pr.sh <pr>'
      return 1
    fi
    if [[ -z "$head_sha" ]]; then
      head_sha="$(merge_pr_head_sha "$pr")" || {
        merge_pr_refuse "$pr" 'could not read the PR head for the engine-tests merge gate'
        return 1
      }
    fi
    files="$(merge_pr_changed_files_json "$pr" "$head_sha")" || {
      merge_pr_refuse "$pr" 'could not read PR files for the engine-tests gate'
      return 1
    }
    workflow="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/.github/workflows/engine-tests.yml"
    engine="$(merge_pr_cli_required "$files" "$workflow")" || {
      merge_pr_refuse "$pr" 'could not read engine-tests pull_request paths for the merge gate'
      return 1
    }
    [[ "$engine" == true ]] || return 0
    gate='engine PR'
    if count="$(merge_pr_ci_green_check_count "$pr" "$head_sha" false false "$excluded" '' true)"; then
      return 0
    else
      reason="$count"
    fi
    case "$reason" in
      *'cancelled checks:'*)
        merge_pr_refuse "$pr" "$reason" 'read the cancelled check details, rerun the cancelled workflow on this head, then rerun tools/merge-pr.sh <pr>'
        return 1
        ;;
      *'failed checks:'*)
        if merge_pr_external_source_failure "$head_sha" "$reason"; then
          merge_pr_refuse "$pr" "cannot merge yet: $reason, its log shows an external package source failing" 'wait for the package source to recover, rerun clean-host-install on this head, then rerun tools/merge-pr.sh <pr>'
          return 1
        fi
        merge_pr_refuse "$pr" "$reason" 'read the failed or cancelled check details, repair failed checks or rerun cancelled workflows, push an updated head, then wait for PR CI'
        return 1
        ;;
      *'pending checks:'*|*'missing required checks:'*)
        merge_pr_refuse "$pr" "$gate waits for PR CI: $reason" 'wait for the listed checks to finish, then rerun tools/merge-pr.sh <pr>'
        return 1
        ;;
      *)
        merge_pr_refuse "$pr" "$reason"
        return 1
        ;;
    esac
  else
    if ! view="$(merge_pr_view "$pr" body,files,commits 2>/dev/null)"; then
      gate=unreadable
    else
      gate="$(jq -r --arg re "$MERGE_PR_GATE_RE" '[.files[].path | select(test($re))] | .[0] // ""' <<<"$view" 2>/dev/null)" || gate=unreadable
    fi
    [[ -n "$gate" ]] || return 0
  fi
  cancelled="$(jq -r --arg engine "$is_engine_repo" '[.[] | select(.bucket == "cancel" and ($engine == "true" or (.name | startswith("suites")))) | .name] | unique | join(", ")' <<<"$checks_json")"
  if [[ -n "$cancelled" ]]; then
    merge_pr_refuse "$pr" "cancelled PR CI checks: $cancelled" 'read the cancelled check details, rerun the cancelled workflow on this head, then rerun tools/merge-pr.sh <pr>'
    return 1
  fi
  waiting="$(jq -r '[.[] | select(.bucket == "pending" or ((.name | startswith("suites")) and (.bucket | IN("pass", "skipping") | not))) | .name] + (if any(.[]; .name | startswith("suites")) then [] else ["suites not started"] end) | join(", ")' <<<"$checks_json")"
  [[ -n "$waiting" ]] || return 0
  merge_pr_refuse "$pr" "gate file $gate waits for PR CI: $waiting" 'wait for the listed checks to finish, then rerun tools/merge-pr.sh <pr>'
}

merge_pr_check_engine_ci() {
  local pr="${1:-}" head_sha="${2:-}" repo current_head checks_json
  if [[ ! "$pr" =~ ^[0-9]+$ || ! "$head_sha" =~ ^[0-9a-f]{40}$ ]]; then
    merge_pr_refuse "$pr" 'engine CI check requires a PR number and full head SHA' 'pass a PR number and full head SHA: tools/merge-pr.sh --check-engine-ci <pr> <sha>'
    return 1
  fi
  repo="$(merge_pr_repo_choice "$pr")" || return 1
  local -x GH_REPO="$repo"
  merge_pr_is_engine_repo "$repo" || return 0
  current_head="$(merge_pr_head_sha "$pr")" || {
    merge_pr_refuse "$pr" 'could not read the PR head for the engine-tests merge gate'
    return 1
  }
  if [[ "$current_head" != "$head_sha" ]]; then
    merge_pr_refuse "$pr" "PR head $current_head does not match requested SHA $head_sha" 'refresh the candidate head, then retry'
    return 1
  fi
  checks_json="$(gh pr checks "$pr" --repo "$repo" --json name,bucket,link 2>/dev/null)" || checks_json=
  if ! merge_pr_checks_valid "$checks_json"; then
    checks_json="$(merge_pr_checks_rest "$pr" 2>/dev/null)" || checks_json=
  fi
  if ! merge_pr_checks_valid "$checks_json"; then
    merge_pr_refuse "$pr" 'could not read PR checks for the engine-tests merge gate'
    return 1
  fi
  merge_pr_gate_ci_ok "$pr" "$checks_json" true '[]' "$head_sha"
}

# A merged PR's own CI proves nothing the main run will not, and it holds hosted slots through a merge burst.
merge_pr_cancel_ci() {
  local pr="$1" sha id runs
  sha="$(merge_pr_head_sha "$pr")" || return 0
  runs="$(gh_actions_runs_for_sha_cached "$sha" 2>/dev/null | jq -cs '[.[].workflow_runs[]? | {databaseId: .id, status}]')" || runs='[]'
  jq -r '.[] | select(.status != "completed") | .databaseId' <<<"$runs" \
    | while read -r id; do gh run cancel "$id" >/dev/null 2>&1 || true; done
}

# GraphQL gh pr merge refused: squash over REST pinned to the head read here, then drop the head ref. A PR closed meanwhile is a stop.
merge_pr_squash() {
  local pr="$1" sha="$2" LAND_MERGE_PR_REFUSAL=1 LAND_ENGINE_PR_CI_GATE_PASSED_HEAD="${MERGE_PR_ENGINE_CI_GATE_PASSED_HEAD:-}"; [[ "$(gh api "repos/{owner}/{repo}/pulls/$pr" 2>/dev/null | jq -r '.state // empty' 2>/dev/null)" != closed ]] || { merge_pr_refuse "$pr" 'closed after the lane read it; reopen it to land (11-19: #1283 merged 49 s after its close)'; return 1; }
  LAND_MERGE_REST_FALLBACK=1 land_merge_pr "$pr" "$sha" --delete-branch || return 1
}

# --delete-branch removes the head branch, and GitHub then closes every open PR based on it.
# Retarget those children to the default branch first; refuse the merge if any retarget fails.
merge_pr_retarget_children() {
  local pr="$1" head_ref default_ref children_json child
  if ! head_ref="$(merge_pr_view "$pr" headRefName 2>/dev/null | jq -er '.headRefName | select(type == "string" and length > 0)')"; then
    merge_pr_refuse "$pr" 'could not read the PR head branch to find stacked child PRs'
    return 1
  fi
  default_ref="$(gh repo view --json defaultBranchRef 2>/dev/null | jq -er '.defaultBranchRef.name | select(type == "string" and length > 0)' 2>/dev/null)" \
    || default_ref="$(gh api "repos/{owner}/{repo}" 2>/dev/null | jq -er '.default_branch | select(type == "string" and length > 0)' 2>/dev/null)" || default_ref=
  if [[ -z "$default_ref" ]]; then
    merge_pr_refuse "$pr" 'could not read the default branch to retarget stacked child PRs'
    return 1
  fi
  children_json="$(gh pr list --state open --base "$head_ref" --json number 2>/dev/null)" \
    || children_json="$(gh api --paginate "repos/{owner}/{repo}/pulls?state=open&base=$head_ref&per_page=100" 2>/dev/null | jq -cs 'if length == 0 then error("no pages") else [.[][] | {number}] end')" || children_json=
  if ! jq -e 'type == "array"' <<<"$children_json" >/dev/null 2>&1; then
    merge_pr_refuse "$pr" "could not list open PRs based on $head_ref"
    return 1
  fi
  while IFS= read -r child; do
    [[ -n "$child" ]] || continue
    if ! { gh pr edit "$child" --base "$default_ref" >/dev/null || gh api -X PATCH "repos/{owner}/{repo}/pulls/$child" -f base="$default_ref" >/dev/null; }; then
      merge_pr_refuse "$pr" "could not retarget child PR #$child to $default_ref; merging would close it" 'retarget the child PR by hand (gh pr edit <child> --base <default branch>), then rerun'
      return 1
    fi
    printf 'merge-pr: retargeted child PR #%s from %s to %s before deleting %s\n' "$child" "$head_ref" "$default_ref" "$head_ref" >&2
  done < <(jq -r '.[].number' <<<"$children_json")
}

merge_pr_checks_valid() {
  jq -e 'type == "array" and all(.[]; type == "object" and (.name | type == "string" and length > 0) and (.bucket | type == "string"))' <<<"$1" >/dev/null 2>&1
}
# Head SHA: GraphQL first, REST pulls/<n> when GraphQL refuses (shared-account rate limit).
merge_pr_head_sha() {
  local pr="$1" sha
  local -x GH_REPO="${GH_REPO:-}"
  GH_REPO="$(merge_pr_repo_choice "$pr")" || return 1
  sha="$(gh pr view "$pr" --json headRefOid 2>/dev/null | jq -er '.headRefOid | select(type == "string")' 2>/dev/null)" && [[ -n "$sha" ]] && { printf '%s\n' "$sha"; return 0; }
  sha="$(gh api "repos/{owner}/{repo}/pulls/$pr" -q .head.sha 2>/dev/null)" && [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && printf '%s\n' "$sha"
}
# GraphQL-shaped rollup for the head from REST: CheckRun nodes take workflowName from the Actions run that owns their check suite.
merge_pr_rollup_rest() {
  local pr="$1" sha runs checks statuses
  sha="$(merge_pr_head_sha "$pr")" || return 1
  runs="$(gh_actions_runs_for_sha_cached "$sha")" || return 1
  checks="$(gh_commit_check_runs_persisted "$sha")" || return 1
  statuses="$(gh api "repos/{owner}/{repo}/commits/$sha/status" 2>/dev/null)" || return 1
  printf '%s\n%s\n%s\n' "$runs" "$checks" "$statuses" | jq -se --arg sha "$sha" '
    ([.[] | .workflow_runs[]? | {key: (.check_suite_id | tostring), value: {name, url: .html_url}}] | from_entries) as $wf
    | ([.[] | .check_runs[]? | {__typename: "CheckRun", name, workflowName: ($wf[(.check_suite.id | tostring)].name // ""), workflowUrl: ($wf[(.check_suite.id | tostring)].url // ""), htmlUrl: .html_url,
          status: (.status | ascii_upcase), conclusion: ((.conclusion // "") | ascii_upcase), startedAt: .started_at}]
      | group_by([.workflowName, .name]) | map(max_by(.startedAt // "")))
    + ([.[] | .statuses[]? | {__typename: "StatusContext", context, state: (.state | ascii_upcase)}])
    | {headRefOid: $sha, statusCheckRollup: .}'
}
# Same {name, bucket} list as `gh pr checks --json bucket,name`, from the REST rollup.
merge_pr_checks_rest() {
  merge_pr_rollup_rest "$1" | jq -e '.statusCheckRollup | if length == 0 then error("no checks") else . end
    | map({name: (.name // .context), bucket: (if .__typename == "CheckRun"
        then (if .status != "COMPLETED" then "pending" else (.conclusion | if . == "SUCCESS" then "pass"
          elif . == "NEUTRAL" or . == "SKIPPED" then "skipping" elif . == "CANCELLED" then "cancel" else "fail" end) end)
        else (.state | if . == "SUCCESS" then "pass" elif . == "PENDING" then "pending" else "fail" end) end)})'
}

merge_pr_unreported_checks_pending() {
  local sha="$1" check_runs actions suites
  check_runs="$(gh api --paginate "repos/{owner}/{repo}/commits/$sha/check-runs?per_page=100" 2>/dev/null)" || return 1
  jq -se 'length > 0 and all(.[]; type == "object" and (.check_runs | type == "array"))
    and ([.[].check_runs[]] | length == 0)' <<<"$check_runs" >/dev/null 2>&1 || return 1
  actions="$(gh api --paginate "repos/{owner}/{repo}/actions/runs?head_sha=$sha&per_page=100" 2>/dev/null)" || actions=''
  if [[ -n "$actions" ]] && jq -se --arg sha "$sha" '
    def active($status): ($status | type == "string") and (["queued", "waiting", "pending", "in_progress"] | index($status | ascii_downcase) != null);
    length > 0 and all(.[]; type == "object" and (.workflow_runs | type == "array"))
      and any(.[].workflow_runs[]; .head_sha == $sha and active(.status))
  ' <<<"$actions" >/dev/null 2>&1; then
    return 0
  fi
  suites="$(gh api --paginate "repos/{owner}/{repo}/commits/$sha/check-suites?per_page=100" 2>/dev/null)" || return 1
  jq -se --arg sha "$sha" '
    def active($status): ($status | type == "string") and (["queued", "waiting", "pending", "in_progress"] | index($status | ascii_downcase) != null);
    length > 0 and all(.[]; type == "object" and (.check_suites | type == "array"))
      and any(.[].check_suites[]; .head_sha == $sha and active(.status))
  ' <<<"$suites" >/dev/null 2>&1
}

merge_pr_head_skip_marker() {
  local sha="$1" message marker
  local -a skip_markers=('[skip ci]' '[ci skip]' '[no ci]' '[skip actions]' '[actions skip]')
  message="$(gh api "repos/{owner}/{repo}/commits/$sha" 2>/dev/null | jq -er '.commit.message | select(type == "string")' 2>/dev/null)" || return 1
  for marker in "${skip_markers[@]}"; do
    [[ "${message,,}" == *"${marker,,}"* ]] || continue
    printf '%s\n' "$marker"
    return 0
  done
  if grep -Eqi '^[[:space:]]*skip-checks:[[:space:]]*true[[:space:]]*$' <<<"$message"; then
    printf 'skip-checks: true\n'
    return 0
  fi
  return 1
}

merge_pr_checks_and_merge() {
  local pr="${1:-}" gate_sha="${2:-}" checks_json check_name override_name matched marker is_engine_repo=false MERGE_PR_ENGINE_CI_GATE_PASSED_HEAD='' repo_name repo_json repo_lookup_error_file repo_lookup_error
  local repo_lookup_command='gh api "repos/{owner}/{repo}" | jq -er full_name'
  local -x GH_REPO="${GH_REPO:-}"
  local -a override_names=() failed_names=() blocked_names=() overridden_names=()
  [[ $# -ge 1 && $# -le 2 && "$pr" =~ ^[0-9]+$ ]] || { printf 'usage: tools/merge-pr.sh <pr-number>\n' >&2; return 2; }
  GH_REPO="$(merge_pr_repo_choice "$pr")" || return 1
  printf 'merge-pr: using repository %s\n' "$GH_REPO" >&2
  repo_lookup_error_file="$(mktemp)" || { merge_pr_refuse "$pr" "could not determine the merge repository (command: $repo_lookup_command; stderr: could not capture stderr)"; return 1; }
  repo_json="$(gh api "repos/{owner}/{repo}" 2>"$repo_lookup_error_file")" || repo_json=''
  repo_name="$(jq -er '.full_name | select(type == "string" and length > 0) | ascii_downcase' <<<"$repo_json" 2>>"$repo_lookup_error_file")" || repo_name=''
  if [[ -z "$repo_name" ]]; then
    repo_lookup_error="$(tr '\n' ' ' <"$repo_lookup_error_file")"
    rm -f "$repo_lookup_error_file"
    merge_pr_refuse "$pr" "could not determine the merge repository (command: $repo_lookup_command; stderr: ${repo_lookup_error:-<empty>})"
    return 1
  fi
  rm -f "$repo_lookup_error_file"
  merge_pr_is_engine_repo "$repo_name" && is_engine_repo=true || :
  # The merge pins the head the gate started with, not a re-read at merge time.
  if [[ -z "$gate_sha" ]] && ! gate_sha="$(merge_pr_head_sha "$pr")"; then
    merge_pr_refuse "$pr" 'could not read the PR head to pin the merge'
    return 1
  fi

  # gh pr checks exits non-zero when checks are failed or pending. The JSON
  # buckets distinguish those valid results from a command/API error.
  # A fresh push registers its checks seconds late: until then gh prints
  # "no checks reported" on stderr with empty stdout. Retry that case only.
  local checks_err wait_max="${ZF_CHECKS_WAIT_SECS:-180}" waited=0 checks_unreported=0
  checks_err="$(mktemp)"
  while :; do
    checks_json="$(gh pr checks "$pr" --json bucket,name 2>"$checks_err")" || :
    if [[ -z "$checks_json" ]] && grep -q 'no checks reported' "$checks_err"; then
      checks_unreported=1
      (( waited < wait_max )) || break
    else
      break
    fi
    sleep 10
    waited=$((waited + 10))
  done
  rm -f "$checks_err"
  # GraphQL refuses `gh pr checks` under a shared-account rate limit: read the same buckets over REST.
  merge_pr_checks_valid "$checks_json" || checks_json="$(merge_pr_checks_rest "$pr" 2>/dev/null)" || checks_json=
  if ! merge_pr_checks_valid "$checks_json"; then
    if (( checks_unreported )); then
      if marker="$(merge_pr_head_skip_marker "$gate_sha")"; then
        merge_pr_refuse "$pr" "pending checks: Actions run for $gate_sha has not reported check-runs; head commit $gate_sha contains GitHub skip marker $marker" 'push a new commit whose message has no GitHub skip marker, then rerun tools/merge-pr.sh <pr>'
        return 1
      fi
      if merge_pr_unreported_checks_pending "$gate_sha"; then
        merge_pr_refuse "$pr" "pending checks: Actions run for $gate_sha has not reported check-runs" 'wait for PR CI to report checks on this head, then rerun tools/merge-pr.sh <pr>'
        return 1
      fi
    fi
    merge_pr_refuse "$pr" 'could not read PR checks as JSON'
    return 1
  fi

  if [[ -n "${ZF_MERGE_OVERRIDE:-}" ]]; then
    case "$ZF_MERGE_OVERRIDE" in
      ,*|*,|*,,*)
        merge_pr_refuse "$pr" 'the override list has an empty item' 'write ZF_MERGE_OVERRIDE=<check-name>[,<check-name>] with no empty item, or unset it'
        return 1
        ;;
    esac
    IFS=, read -r -a override_names <<<"$ZF_MERGE_OVERRIDE"
    for override_name in "${override_names[@]}"; do
      if [[ -z "$override_name" ]]; then
        merge_pr_refuse "$pr" 'the override list has an empty item' 'write ZF_MERGE_OVERRIDE=<check-name>[,<check-name>] with no empty item, or unset it'
        return 1
      fi
    done
  fi

  matched=0
  for override_name in "${override_names[@]}"; do
    [[ "$override_name" == prior-art ]] && matched=1
  done
  if (( matched )); then
    printf 'merge-pr: explicit ZF_MERGE_OVERRIDE skips the prior-art check for PR #%s\n' "$pr" >&2
  else
    merge_pr_prior_art_ok "$pr" || return 1
  fi
  merge_pr_bootstrap_ok "$pr" || return 1

  while IFS= read -r check_name; do
    [[ -n "$check_name" ]] || continue
    failed_names+=("$check_name")
    matched=0
    for override_name in "${override_names[@]}"; do
      if [[ "$check_name" == "$override_name" ]]; then
        matched=1
        break
      fi
    done
    if (( matched )); then
      overridden_names+=("$check_name")
    else
      blocked_names+=("$check_name")
    fi
  done < <(jq -r '.[] | select(.bucket == "fail") | .name' <<<"$checks_json")

  if ((${#blocked_names[@]})); then
    local failed_csv blocked_csv
    failed_csv="$(merge_pr_join_checks "${failed_names[@]}")"
    blocked_csv="$(merge_pr_join_checks "${blocked_names[@]}")"
    if merge_pr_external_source_failure "$gate_sha" "failed checks: $failed_csv"; then
      merge_pr_refuse "$pr" "cannot merge yet: failed checks: $failed_csv, its log shows an external package source failing" 'wait for the package source to recover, rerun clean-host-install on this head, then rerun tools/merge-pr.sh <pr>'
      return 1
    fi
    merge_pr_refuse "$pr" "failed checks: $failed_csv" "read each failing check (gh pr checks $pr), fix the cause, push, then wait for PR CI on the new head; exception only: checks without a matching ZF_MERGE_OVERRIDE: $blocked_csv"
    return 1
  fi
  local receipt_excluded='[]'
  if ((${#overridden_names[@]})); then
    local overridden_csv
    overridden_csv="$(merge_pr_join_checks "${overridden_names[@]}")"
    printf 'merge-pr: explicit ZF_MERGE_OVERRIDE allows failed checks: %s; the PR CI receipt leaves them out\n' "$overridden_csv" >&2
    receipt_excluded="$(jq -cn '$ARGS.positional' --args "${overridden_names[@]}")"
  fi
  merge_pr_test_receipt_ok "$pr" "$is_engine_repo" "$gate_sha" "$receipt_excluded" || return 1
  merge_pr_size_ok "$pr" || return 1
  merge_pr_gate_ci_ok "$pr" "$checks_json" "$is_engine_repo" "$receipt_excluded" "$gate_sha" || return 1
  [[ "$is_engine_repo" != true ]] || MERGE_PR_ENGINE_CI_GATE_PASSED_HEAD="$gate_sha"
  [[ "$is_engine_repo" == true ]] || merge_pr_scheduler_prelude_ok "$pr" || return 1
  [[ "$is_engine_repo" == true ]] || merge_pr_static_scans_ok "$pr" || return 1
  [[ "$is_engine_repo" == true ]] || merge_pr_review_family_ok "$pr" || return 1
  merge_pr_suite_delete_ok "$pr" "$gate_sha" || return 1
  merge_pr_revert_ok "$pr" "$gate_sha" || return 1

  { [[ "$is_engine_repo" != true ]] || merge_pr_pin_dry_ok "$pr" "$gate_sha"; } && merge_pr_retarget_children "$pr" || return $?
  merge_pr_squash "$pr" "$gate_sha" || return
  merge_pr_cancel_ci "$pr" || true
}

merge_pr_gate() {
  local pr="$1" sha="$2" head_sha
  local -x GH_REPO="${GH_REPO:-}"
  if [[ ! "$pr" =~ ^[0-9]+$ ]]; then
    merge_pr_refuse "$pr" 'PR number must be numeric' 'pass the PR number: tools/merge-pr.sh <pr-number>'
    return 1
  fi
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    merge_pr_refuse "$pr" 'tested SHA is not a full commit ID' 'pass the 40-character SHA from git rev-parse HEAD'
    return 1
  fi
  GH_REPO="$(merge_pr_repo_choice "$pr")" || return 1
  head_sha="$(merge_pr_head_sha "$pr")" || {
    merge_pr_refuse "$pr" 'could not read the PR head'
    return 1
  }
  if [[ "$head_sha" != "$sha" ]]; then
    merge_pr_refuse "$pr" "PR head $head_sha does not match requested SHA $sha" 'push the intended head, then rerun'
    return 1
  fi
  printf 'PR #%s still points to %s; checking its CI receipt before merge\n' "$pr" "$sha"
  merge_pr_checks_and_merge "$pr" "$sha"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  if [[ "${1:-}" == --check-engine-ci ]]; then
    shift
    merge_pr_check_engine_ci "$@"
  else
    merge_pr_checks_and_merge "$@"
  fi
fi
