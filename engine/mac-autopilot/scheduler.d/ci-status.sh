source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/tick-census.sh"; declare -F ci_priority_queue_refresh >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/ci-runner-priority.sh"
ci_failed_steps() { # head -> failed step names of each failed run's listed attempt
  local run r attempt runs runs_json jobs
  runs_json="$(gh_run_list_cached --commit "$1")" && runs="$(jqf -r '.[] | select(.conclusion=="failure") | [(.databaseId|tostring),((.attempt // 1)|tostring)] | join(":")' <<<"$runs_json")" || return 1
  for run in $runs; do r="${run%:*}"; attempt="${run##*:}"
    jobs="$(ci_jobs_data "$r" true "$attempt")" || return 1; jqf -r '.[] | select(.conclusion=="failure") | .steps[]? | select(.conclusion=="failure") | .name' <<<"$jobs" || return 1
  done
}
ci_infra_red() { # head -> 0 when every failed step is a runner-environment step
  local steps; steps="$(ci_failed_steps "$1")" || return 2
  [[ -n "$steps" ]] && ! grep -qvE "$CI_INFRA_STEP_RE" <<<"$steps"
}

ci_unit_facts() { # id head → 早期测试红路径已为同一 head 解析过的事实；换了 head 就不沿用
  [[ "$(unit_field "$1" .ci_facts_head)" == "$2" ]] && unit_field "$1" .ci_facts
  return 0
}

declare -gA CI_MAIN_RED_CHECKS_CACHE=()
main_red_failed_checks() { # main SHA -> check names that failed on that SHA
  local sha="$1" raw failed
  if [[ -v "CI_MAIN_RED_CHECKS_CACHE[$sha]" ]]; then
    printf '%s\n' "${CI_MAIN_RED_CHECKS_CACHE[$sha]}"
    return 0
  fi
  raw="$(gh_commit_check_runs_cached "$sha")" || return 1
  failed="$(jqf -c '[.check_runs[]? | select(.conclusion | IN("failure","timed_out","action_required","startup_failure")) | .name? | select(type=="string" and length>0)] | unique' <<<"$raw" 2>/dev/null)" || return 1
  jqf -e 'type=="array" and all(.[]; type=="string")' <<<"$failed" >/dev/null 2>&1 || return 1
  CI_MAIN_RED_CHECKS_CACHE["$sha"]="$failed"
  printf '%s\n' "$failed"
}

park_ci_red_for_main_red() { # id PR head check-rows-json -> parked when every failed check also failed on an active main-red SHA
  local failed_checks red_sha red_stage resolved_at main_checks prior_stage failed_names
  failed_checks="$(jqf -c '[.[] | select(.bucket=="fail") | .name | select(type=="string" and length>0)] | unique' <<<"$4" 2>/dev/null)" || return 1
  [[ "$failed_checks" != '[]' ]] || return 1
  while IFS=$'\t' read -r red_sha red_stage resolved_at; do
    [[ "$red_sha" =~ $SHA_RE ]] || continue
    main_checks="$(main_red_failed_checks "$red_sha")" || continue
    if [[ "$red_stage" == closed ]]; then
      [[ -n "$resolved_at" ]] || continue
      if ! jqf -en --argjson wanted "$failed_checks" --argjson main "$main_checks" --argjson rows "$4" --arg green_at "$resolved_at" \
        '($wanted | length)>0 and all($wanted[]; . as $name
          | ($main | index($name)) != null
            and any($rows[]; .name==$name and .bucket=="fail"
              and ((.started_at // "") != "") and (.started_at < $green_at)))' >/dev/null 2>&1; then
        continue
      fi
      prior_stage="$(unit_field "$1" .stage)"
      [[ "$prior_stage" == ready-to-merge ]] || return 1
      failed_names="$(jqf -r 'join(", ")' <<<"$failed_checks")"
      if [[ "$(unit_field "$1" .ci_main_red_sha)" != "$red_sha" ]]; then
        set_unit "$1" "$(hist ci-main-red-resolved "checks $failed_names began before main red $red_sha recovered at $resolved_at") | .ci_main_red_sha=$(js "$red_sha")"
      fi
      say "CI-red unit=$1 PR#$2: checks $failed_names match resolved main red $red_sha; continuing through CI refresh path"
      return 1
    elif ! jqf -en --argjson wanted "$failed_checks" --argjson main "$main_checks" \
      '($wanted | length)>0 and all($wanted[]; . as $name | ($main | index($name)) != null)' >/dev/null 2>&1; then
      continue
    fi
    prior_stage="$(unit_field "$1" .stage)"
    [[ "$prior_stage" == ready-to-merge ]] || return 1
    failed_names="$(jqf -r 'join(", ")' <<<"$failed_checks")"
    set_unit "$1" "$(hist ci-main-red-park "checks $failed_names also failed on main $red_sha") | .stage=\"parked\" | .parked_reason=\"main-red\" | .unpark_condition=\"the same checks pass on main\" | .parked_main_red_sha=$(js "$red_sha") | .parked_from_stage=$(js "$prior_stage") | .parked_head_sha=$(js "$3") | .parked_check_names=$failed_checks"
    say "CI-red unit=$1 PR#$2: checks $failed_names also failed on main $red_sha -> parked until main recovers"
    return 0
  done < <(jqf -r '
    .units[] | select(.main_red==true and ((.ci_sha // "") | test("^[0-9a-f]{40}$")))
      | select((.stage // "") as $stage
        | ($stage | IN("closed","landed","merged","done") | not)
          or ($stage=="closed" and (.resolved_main_at // "") != ""))
      | [.ci_sha,.stage,(.resolved_main_at // "")] | @tsv
  ' <(units_history_doc) | sort -u)
  return 1
}

ci_update_branch_anchor_guard() {
  local pr="$1" head="$2" main="${MAIN_HEAD:-}" merge_output tree duplicate
  [[ -n "${ROOT:-}" ]] || return 0
  [[ "$main" =~ ^[0-9a-f]{40,64}$ ]] || main="$(git -C "$ROOT" rev-parse --verify refs/remotes/origin/main 2>/dev/null || true)"
  if [[ ! "$main" =~ ^[0-9a-f]{40,64}$ ]]; then
    [[ -f "$ROOT/docs/enforced-rules.md" ]] || return 0
    say "update-branch refused PR#$pr: cannot identify main for the enforced-rule anchor check"
    return 1
  fi
  if ! git -C "$ROOT" cat-file -e "$main^{commit}" 2>/dev/null; then
    [[ -f "$ROOT/docs/enforced-rules.md" ]] || return 0
    say "update-branch refused PR#$pr: main tree is unavailable for the enforced-rule anchor check"
    return 1
  fi
  if ! git -C "$ROOT" cat-file -e "$main:docs/enforced-rules.md" 2>/dev/null \
      && [[ ! -f "$ROOT/docs/enforced-rules.md" ]]; then
    return 0
  fi
  if ! git -C "$ROOT" cat-file -e "$head^{commit}" 2>/dev/null; then
    git -C "$ROOT" fetch -q --no-tags origin "refs/pull/$pr/head" >/dev/null 2>&1 || {
      say "update-branch refused PR#$pr: PR head is unavailable for the enforced-rule anchor check"
      return 1
    }
  fi
  if ! git -C "$ROOT" cat-file -e "$head^{commit}" 2>/dev/null; then
    say "update-branch refused PR#$pr: expected head is unavailable for the enforced-rule anchor check"
    return 1
  fi
  merge_output="$(git -C "$ROOT" merge-tree --write-tree "$main" "$head" 2>/dev/null)" || true
  tree="${merge_output%%$'\n'*}"
  if [[ ! "$tree" =~ ^[0-9a-f]{40,64}$ ]]; then
    say "update-branch refused PR#$pr: could not inspect the enforced-rule merge result"
    return 1
  fi
  duplicate="$(git -C "$ROOT" show "$tree:docs/enforced-rules.md" 2>/dev/null \
    | sed -nE 's/^\|.*<a name="(rule-[a-z0-9-]+)"><\/a>.*/\1/p' \
    | LC_ALL=C sort | uniq -d)" || {
    say "update-branch refused PR#$pr: could not read enforced-rule anchors from the merge result"
    return 1
  }
  if [[ -n "$duplicate" ]]; then
    duplicate="${duplicate%%$'\n'*}"
    say "update-branch refused PR#$pr: merge with main would duplicate rule anchor $duplicate"
    return 1
  fi
  return 0
}

ci_update_branch() { pr_branch_writer_gate "" "$1" "$2" || return 1; if [[ "${AGED_PR_CI_GUARDED:-false}" != true ]] && declare -F aged_pr_admission_run >/dev/null 2>&1; then aged_pr_admission_run aged_pr_ci_update "$@"; return $?; fi
  if jqf -e --argjson pr "$1" 'any(.units[]; .pr == $pr and .supervisor_owned == true)' "$UNITS" >/dev/null 2>&1; then
    say "update-branch refused PR#$1: supervisor-owned hotfix lane; the hotfix supervisor maintains the branch"
    return 1
  fi
  ci_update_branch_anchor_guard "$1" "$2" || return 1
  tick_prs_changed
  gh api -X PUT "repos/{owner}/{repo}/pulls/$1/update-branch" -f "expected_head_sha=$2" >/dev/null 2>&1
}

ci_red() { # id pr head names：同一 head 首次红只重跑失败的 run（多为 runner 抖动），重跑后仍红才派 repair
  local r n=0 runs runs_json infra_rc failed_steps pending_teammate
  pending_teammate="$(ci_priority_unit_pending_teammate "$1")"; [[ -z "$pending_teammate" ]] || { say "CI-PRIORITY hold teammate_run=$pending_teammate factory_unit=$1"; return 0; }; scheduler_scope_lib gh-key-cache || return 1
  if [[ "${5:-}" != dagger-engine-loss ]] && ci_stale_base_hop_available "$1" && [[ "$(unit_field "$1" .ci_rerun_sha)" != "$3" ]] && pr_behind_main "$2" "$3" && [[ "$(tick_pr_mergeable "$2")" == MERGEABLE ]]; then
    # A stale-base failure reruns on main via update-branch; a clean new head carries approval.
    if ci_update_branch "$2" "$3"; then
      set_unit "$1" "$(hist ci-red-update-branch "$4") | .stale_base_hop_used=true | .ci_rerun_sha=$(js "$3")"
      say "merge skipped PR#$2 (checks red on a stale base: $4) -> update-branch"
      return 0
    fi
  fi
  if [[ "${5:-}" != dagger-engine-loss && "$(unit_field "$1" .ci_deferred_sha)" == "$3" ]]; then
    runs_json="$(gh_run_list_cached --commit "$3")" || { say "CI deferred unit=$1: could not list failed or cancelled runs for head $3"; return 1; }
    runs="$(jqf -r '.[] | select(.conclusion=="failure" or .conclusion=="cancelled") | .databaseId' <<<"$runs_json")" || { say "CI deferred unit=$1: could not list failed or cancelled runs for head $3"; return 1; }; ci_priority_runs_held "$1" "$runs" && return 0
    for r in $runs; do
      gh run rerun "$r" --failed >/dev/null 2>&1 && { n=$((n+1)); gh_commit_check_runs_invalidate "$3"; }
    done
    set_unit "$1" "$(hist ci-deferred-start "$4") | del(.ci_deferred_sha)"
    say "merge skipped PR#$2 (approved head; CI deferred during review) -> started $n run(s)"
    return 0
  fi
  if [[ "${5:-}" != dagger-engine-loss && "$(unit_field "$1" .ci_rerun_sha)" != "$3" ]]; then
    runs_json="$(gh_run_list_cached --commit "$3")" || { say "CI red unit=$1: could not list failed runs for head $3"; return 1; }
    runs="$(jqf -r '.[] | select(.conclusion=="failure") | .databaseId' <<<"$runs_json")" || { say "CI red unit=$1: could not list failed runs for head $3"; return 1; }; ci_priority_runs_held "$1" "$runs" && return 0
    for r in $runs; do
      gh run rerun "$r" --failed >/dev/null 2>&1 && { n=$((n+1)); gh_commit_check_runs_invalidate "$3"; }
    done
    set_unit "$1" "$(hist ci-red-rerun "$4") | .ci_rerun_sha=$(js "$3")"
    say "merge skipped PR#$2 (checks red: $4) -> reran $n failed run(s) once"
    return 0
  fi
  if [[ "${5:-}" == dagger-engine-loss ]] || ci_infra_red "$3"; then
    # Runner environment failures keep approval and retry before escalating after CI_INFRA_RERUNS.
    local k decision; k="$(unit_field "$1" '.ci_infra_reruns // 0')"; [[ "$k" =~ ^[0-9]+$ ]] || k=0
    failed_steps="$(ci_failed_steps "$3")" || { say "CI infra red unit=$1: failed to read failed steps for head $3"; return 1; }
    echo "[$STAMP] RUNNER-INFRA-RED PR#$2 head=$3 steps: $(sort -u <<<"$failed_steps" | paste -sd ';') (rerun $((k+1))/$CI_INFRA_RERUNS)" >> "$A/alerts/gate.md"
    if (( k < CI_INFRA_RERUNS )); then
      runs_json="$(gh_run_list_cached --commit "$3")" || { say "CI infra red unit=$1: could not list failed or cancelled runs for head $3"; return 1; }
      runs="$(jqf -r '.[] | select(.conclusion=="failure" or .conclusion=="cancelled") | .databaseId' <<<"$runs_json")" || { say "CI infra red unit=$1: could not list failed or cancelled runs for head $3"; return 1; }; ci_priority_runs_held "$1" "$runs" && return 0
      for r in $runs; do
        gh run rerun "$r" --failed >/dev/null 2>&1 && { n=$((n+1)); gh_commit_check_runs_invalidate "$3"; }
      done
      set_unit "$1" "$(hist ci-infra-red "$4") | .ci_infra_reruns=$((k+1))"
      say "merge skipped PR#$2 (runner environment failure, not the code: $4) -> reran $n run(s), approval kept"
    else
      decision="$(decision_entry 'Stop CI retries and escalate runner failure to supervisor' 'runner environment failure persisted after the retry budget' "head $3 after $k reruns: $4" '["Dispatch a code repair for the runner failure"]' scheduler)"
      set_unit "$1" "$(hist supervisor-review "runner environment failure on head $3 after $k reruns: $4" "$decision") | .stage=\"supervisor-review\""
      say "merge skipped PR#$2 (runner environment failure persists: $4) -> supervisor-review"
    fi
    return 0
  else
    infra_rc=$?
    (( infra_rc != 2 )) || { say "CI red unit=$1: could not classify failed runs for head $3"; return 1; }
  fi
  set_unit "$1" "$(hist ci-red "$4") | .approved_sha=null | .repair_hint=$(js "PR head $3 的必需检查重跑后仍失败：$4。用 gh pr checks $2 与 gh run view <run-id> --log-failed 定位；${CI_REPRO_RULE}；本 PR 引起的就修并补回归测试；确属与本 PR 无关的环境故障就不改代码，在报告里写明证据。$(ci_fact_hint "$3" "$(ci_unit_facts "$1" "$3")")") | .stage=\"repair-pending\""
  say "merge skipped PR#$2 (checks still red after rerun: $4) -> repair-pending"
}
ci_cancelled_upstream() { # checks_json
  jqf -e '([.[] | select(.bucket == "fail") | .name] == ["Pipeline suites"]) and any(.[]; (.name == "Select pipeline-suite scope" or (.name | startswith("Pipeline suites "))) and .bucket == "cancel")' <<<"$1" >/dev/null
}

# The cancel audit precedes the cancel, so its latest reason resolves the window before .ci_wip_wait lands.
ci_admission_cancelled() { # run-id -> 0 when the audit's latest reason for the run is admission's (ci wip / ci deferred)
  tail -n 2000 "$AGENT_HOME/logs/actions-run-cancellations.jsonl" 2>/dev/null | jqf -es --arg r "$1" '[.[] | select(.run_id == $r and (.reason // "") != "")] | last | (.reason // "" | split(";")[0]) | IN("ci wip", "ci deferred")' >/dev/null 2>&1
}
ci_cancelled() { # id pr head names [upstream]：只重启被取消的 job，不动批准与重跑额度；同一 head 第 CI_CANCEL_RERUNS 次后交 supervisor；upstream=1 时 run 结论是聚合 job 的 failure
  local r n=0 k up="${5:-}" decision runs runs_json priority_rc pending_teammate
  scheduler_scope_lib gh-key-cache || return 1
  pending_teammate="$(ci_priority_unit_pending_teammate "$1")"; [[ -z "$pending_teammate" ]] || { say "CI-PRIORITY hold teammate_run=$pending_teammate factory_unit=$1"; return 0; }
  k=0; [[ "$(unit_field "$1" .ci_cancel_head)" == "$3" ]] && k="$(unit_field "$1" .ci_cancel_reruns)"
  [[ "$k" =~ ^[0-9]+$ ]] || k=0
  if (( k >= CI_CANCEL_RERUNS )); then
    decision="$(decision_entry 'Stop CI retries and escalate repeated cancellation to supervisor' 'CI checks remained cancelled after the retry budget' "head $3 after $k restarts: $4" '["Treat cancellation as a code failure and dispatch repair"]' scheduler)"
    set_unit "$1" "$(hist supervisor-review "checks keep getting cancelled on head $3 after $k restarts: $4" "$decision") | .stage=\"supervisor-review\""
    say "merge skipped PR#$2 (checks cancelled again after $k restarts: $4) -> supervisor-review"
    return 0
  fi
  local sel='.conclusion=="cancelled"'; [[ -n "$up" ]] && sel='.conclusion=="cancelled" or .conclusion=="failure"'
  runs_json="$(gh_run_list_cached --commit "$3")" || { say "CI cancelled unit=$1: could not list cancelled runs for head $3"; return 1; }
  runs="$(jqf -r ".[] | select($sel) | .databaseId" <<<"$runs_json")" || { say "CI cancelled unit=$1: could not list cancelled runs for head $3"; return 1; }
  for r in $runs; do
    priority_rc=0; ci_runner_priority_hold_cancelled_run "$1" "$r" || priority_rc=$?; (( priority_rc == 1 )) || return 0
    ci_admission_cancelled "$r" && say "ci cancel-rerun unit=$1 head=$3 run=$r: rerun of a check admission cancelled"
    gh run rerun "$r" --failed >/dev/null 2>&1 && { n=$((n+1)); gh_commit_check_runs_invalidate "$3"; }
  done
  set_unit "$1" "$(hist ci-cancelled-restart "$4") | .ci_cancel_head=$(js "$3") | .ci_cancel_reruns=$((k+1))"
  say "merge skipped PR#$2 (checks cancelled, not failed: $4) -> restarted $n run(s), approval and rerun credit kept"
}

# Test assertion failures in job logs are deterministic code failures and can route to repair immediately.
ci_test_red_checks() { # checks_json [infra-summary] → first line: test-red names [tab + summary]; remaining lines: parsed test facts
  local name link job hits="" logfile facts="" marker i pid failed_jobs="$(jqf -r '[.[] | select(.bucket=="fail")] | length' <<<"$1" 2>/dev/null || printf 0)" logs_read=0 loss_matches=0
  local -a names=() logfiles=() pids=() log_status=()
  # 失败 job 日志有界并行抓（GH_PARALLEL）。
  while IFS=$'\t' read -r name link; do
    job="${link##*/job/}"; [[ "$job" =~ ^[0-9]+$ ]] || continue
    # Strip ANSI before classifying Vitest output; capture its structured facts in the same bounded log read.
    logfile="$(mktemp)" || continue
    names+=("$name"); logfiles+=("$logfile"); log_status+=("$logfile.ok")
    { { ! declare -F aged_pr_admission_child_close >/dev/null || aged_pr_admission_child_close; }; if gh_job_log_cached "$job" > "$logfile.raw" 2>/dev/null && sed 's/\x1b\[[0-9;]*m//g' "$logfile.raw" > "$logfile"; then : > "$logfile.ok"; fi; rm -f "$logfile.raw"; } &
    pids+=("$!"); gh_par_throttle pids
  done < <(jqf -r '.[] | select(.bucket == "fail") | [.name, (.link // "")] | @tsv' <<<"$1")
  for pid in "${pids[@]}"; do wait "$pid" || :; done
  for i in "${!names[@]}"; do
    logfile="${logfiles[$i]}"
    [[ ! -f "${log_status[$i]}" ]] || logs_read=$((logs_read+1)); grep -qaE "$CI_DAGGER_ENGINE_LOSS_RE" "$logfile" && loss_matches=$((loss_matches+1)) || :
    if grep -qaE ' FAIL  .* > |AssertionError|not ok [0-9]+ -' "$logfile"; then
      name="${names[$i]}"
      hits="${hits:+$hits, }$name"
      marker="$({ grep -a -m1 -oE 'ZENOFORGE-FAIL-FACTS \{.*' "$logfile" || :; } | sed 's/^ZENOFORGE-FAIL-FACTS //')"; [[ -n "$marker" ]] || marker="$({ grep -a -oE ' FAIL  [^[:space:]]+ > .*' "$logfile" || :; } | sed 's/^ FAIL  //' | jq -Rsc 'split("\n") | map(select(. != ""))[:12] | group_by(split(" > ")[0]) | map({file: (.[0] | split(" > ")[0]), tests: map({name: (split(" > ")[1:] | join(" > "))})}) | select(length > 0) | {suites: .}' 2>/dev/null)"
      [[ -z "$marker" ]] || facts="${facts}${marker}"$'\n'
      facts="${facts}$(grep -a -oE '^\[pipeline suites\] FAILED suite=[^ ]+' "$logfile" | sed 's/.*suite=//' | jq -Rsc 'split("\n") | map(select(. != "" and startswith("engine/"))) | select(length > 0) | {pipelineSuites: .}' 2>/dev/null)"$'\n'
    fi
    rm -f "$logfile" "${log_status[$i]}"
  done
  if [[ "${2:-false}" == true ]]; then printf '%s\t{"failed":%s,"read":%s,"matches":%s}\n' "$hits" "$failed_jobs" "$logs_read" "$loss_matches"; else printf '%s\n' "$hits"; fi; printf '%s' "$facts" | grep -a '^{' || true
}
ci_red_tests() { # facts lines (ci_test_red_checks, line 2 on) → failing suites/tests, or the failed check labels when facts are unavailable
  local tests
  tests="$(jqf -sc '[.[] | (.suites[]? | .file, (.tests[]?.name)), (.pipelineSuites[]? | strings | select(startswith("engine/")))] | map(.[:120]) | .[:12]' <<<"$1" 2>/dev/null)" || tests='[]'
  jqf -cn --argjson tests "$tests" --arg fallback "${2:-}" '$tests | if length > 0 then . elif $fallback != "" then [$fallback[:120]] else [] end'
}

# Classify failures from check facts and immutable compare SHAs; cache the result per SHA pair.
ci_compare_cached() { # base head file：SHA 对不可变，已落盘就不再请求
  [[ -s "$3" ]] && return 0
  if gh api "repos/{owner}/{repo}/compare/$1...$2" > "$3.tmp" 2>/dev/null; then mv "$3.tmp" "$3"; else rm -f "$3.tmp"; return 1; fi
}
ci_triage() { # head facts → verdict
  local cmp mb behind complete=false cache="$A/triage-cache" k tmpdir suites_file pr_files main_files result
  tmpdir="$(mktemp -d)" || { echo unknown; return 0; }
  suites_file="$tmpdir/suites.json"
  pr_files="$tmpdir/pr-files.json"
  main_files="$tmpdir/main-files.json"
  jq -sc '[.[] | ((.pipelineSuites // [])[] | strings | select(startswith("engine/"))), ((.suites // [])[] | .file)] | unique' <<<"$2" 2>/dev/null > "$suites_file" \
    || { rm -rf -- "$tmpdir"; echo unknown; return 0; }
  [[ -n "$MAIN_HEAD" ]] && jq -e 'length > 0' "$suites_file" >/dev/null 2>&1 \
    || { rm -rf -- "$tmpdir"; echo unknown; return 0; }
  mkdir -p "$cache"
  k="$cache/$MAIN_HEAD...$1.json"
  ci_compare_cached "$MAIN_HEAD" "$1" "$k" || { rm -rf -- "$tmpdir"; echo unknown; return 0; }
  mb="$(jqf -r '.merge_base_commit.sha // empty' "$k")"; behind="$(jqf -r '.behind_by // 0' "$k")"
  [[ "$mb" =~ $SHA_RE ]] || { rm -rf -- "$tmpdir"; echo unknown; return 0; }
  jqf -c '[.files[]?.filename]' "$k" > "$pr_files" || { rm -rf -- "$tmpdir"; echo unknown; return 0; }
  k="$cache/$mb...$MAIN_HEAD.json"
  ci_compare_cached "$mb" "$MAIN_HEAD" "$k" || { rm -rf -- "$tmpdir"; echo unknown; return 0; }
  jqf -c '[.files[]?.filename]' "$k" > "$main_files" || { rm -rf -- "$tmpdir"; echo unknown; return 0; }
  # compare 最多返回 300 个文件；达到上限就不完整，按 unknown 处理
  jq -e -n --slurpfile a "$pr_files" --slurpfile b "$main_files" \
    '($a[0] | length) < 300 and ($b[0] | length) < 300' >/dev/null 2>&1 && complete=true
  result="$(jq -nc --slurpfile s "$suites_file" --slurpfile a "$pr_files" --slurpfile b "$main_files" \
    --argjson n "${behind:-0}" --argjson c "$complete" \
    '{suites: $s[0], prFiles: $a[0], mainFiles: $b[0], behind: $n, complete: $c}' \
    | node "${ZF_ENGINE_DIR:-$ROOT/engine}/failure-triage.mjs" 2>/dev/null || echo unknown)"
  rm -rf -- "$tmpdir"
  printf '%s\n' "$result"
}

ci_stale_base_hop() {
  [[ "$STALE_BASE_ROUTING" == true ]] || return 1
  [[ "$(unit_field "$1" '.hotpatch // false')" != true && "$(unit_field "$1" '.critical // false')" != true ]] || return 1
  [[ "$(ci_triage "$3" "$4")" == stale-base ]] || return 1
  local suites; suites="$(jq -sc '[.[] | ((.pipelineSuites // [])[] | strings | select(startswith("engine/")))] | unique' <<<"$4" 2>/dev/null)"
  [[ -n "$suites" && "$suites" != "[]" ]] || return 1
  ci_stale_base_hop_available "$1" || return 1
  [[ "$(tick_pr_mergeable "$2")" == MERGEABLE ]] || return 1
  ci_update_branch "$2" "$3" || return 1
  set_unit "$1" "$(hist ci-stale-base-update "suites $suites") | .stale_base_hop_used=true | .ci_rerun_sha=$(js "$3")"
  say "merge skipped PR#$2 (stale-base failure in $suites) -> update-branch at $3, no repair"
}

# Build repair hints from marked failure facts and changed files, without inferring import closure.
ci_fact_hint() { # head facts
  [[ -n "$2" ]] || return 0
  local changed="" txt
  git -C "$ROOT" cat-file -e "$1^{commit}" 2>/dev/null && changed="$(git -C "$ROOT" diff --name-only "origin/main...$1" 2>/dev/null)"
  txt="$(jq -r --arg changed "$changed" --argjson known "$([[ -n "$changed" ]] && echo true || echo false)" '
    (.suites // [])[] | . as $s
    | ($s.file | split("/") | if (.[0] == "packages" or .[0] == "apps") and length > 2 then .[0:2] | join("/") else (.[0:-1] | join("/")) end) as $pkg
    | (if $known then (if ($changed | split("\n") | any(. == $s.file or startswith($pkg + "/"))) then "本 PR diff 触及该套件或其所在目录" else "本 PR diff 未触及该套件所在目录" end) else "" end) as $rel
    | "\($s.file)" + (if $rel != "" then "（\($rel)）" else "" end) + ": "
      + ([$s.tests[] | "\(.name)" + (if .line then " @\(.line)" else "" end) + (if .msg != "" then " — \(.msg)" else "" end)] | join("; "))
      + (if $s.more > 0 then "; 另 \($s.more) 项" else "" end)' <<<"$2" 2>/dev/null | head -c 1500)"
  [[ -n "$txt" ]] && printf ' 失败套件与断言（来自 Vitest 结构化报告）：%s。' "$(paste -sd'|' <<<"$txt")"
  return 0
}

# 12 个 runner 被 PR CI 占满时 main 验证 run 要排队 50 分钟（2026-10-20）。马上会被新 head 取代的 PR run
# （修复已派出）和快车道根本不用的 PR run 先取消，把 runner 让给 main 验证和就绪 PR。
cancel_branch_runs() { # branch reason：reason 里第一个 ';' 之前的部分是写进审计日志的稳定原因
  local r n=0 runs runs_json
  [[ -n "$1" ]] || return 0
  runs_json="$(gh_run_list_cached --branch "$1" --limit 20)" || { say "could not list PR runs on $1 for cancellation"; return 1; }
  runs="$(jqf -r '.[] | select(.status != "completed" and .event == "pull_request") | .databaseId' <<<"$runs_json")" || { say "could not list PR runs on $1 for cancellation"; return 1; }
  for r in $runs; do
    ZF_CANCEL_REASON="${2%%;*}" bash "${ZF_ENGINE_DIR:-$ROOT/engine}/night/main-ci-recovery.sh" cancel-run "$r" >/dev/null 2>&1 && n=$((n+1))
  done
  (( n > 0 )) && say "cancelled $n PR run(s) on $1 ($2)"
  return 0
}
ensure_pipeline_ci_label() { # 首次使用前建一次标签；已存在时 GitHub 回 422，忽略
  (( PIPELINE_CI_LABEL_READY )) && return 0
  gh api "repos/{owner}/{repo}/labels" -f name="$PIPELINE_CI_LABEL" -f color=0e8a16 \
    -f description="Pipeline-owned PR: the heavy PR gates run for this branch" >/dev/null 2>&1 || true
  PIPELINE_CI_LABEL_READY=1
}
ensure_gated_label() { # 首次使用前建一次标签；已存在时 GitHub 回 422，忽略
  (( GATED_LABEL_READY )) && return 0
  gh api "repos/{owner}/{repo}/labels" -f name="$GATED_LABEL" -f color=5319e7 \
    -f description="CI starts only when the scheduler marks the PR ready" >/dev/null 2>&1 || true
  GATED_LABEL_READY=1
}
gated_status() { # sha state context description：按 head 绑定的共享状态
  tick_prs_changed # Status writes alter the cached check rollup.
  gh api "repos/{owner}/{repo}/statuses/$1" -f state="$2" -f context="$3" -f description="$4" >/dev/null 2>&1
}
approved_status_on() { # head → 该 head 上有 agent/ci-approved success
  gh api "repos/{owner}/{repo}/commits/$1/status" \
    --jq '[.statuses[]? | select(.context == "agent/ci-approved" and .state == "success")] | length' 2>/dev/null | grep -qx '[1-9][0-9]*'
}
post_approved_status() { # unit sha：PR 车道的批准写成共享状态，其他主机和合并车道的消息读它
  [[ "$2" =~ $SHA_RE ]] || return 0
  [[ -n "$(unit_field "$1" '.pr // empty')" && "$(unit_field "$1" '.lane // empty')" != direct-main ]] || return 0
  gated_status "$2" success agent/ci-approved "approved by the reviewer" || say "unit=$1 could not write agent/ci-approved on ${2:0:9}"
  return 0
}
merge_ref_converts() { # pr → PR 合并引用里的 workflow 已含 converted_to_draft（服务端并发组会取消在跑的 run）
  gh api -X GET "repos/{owner}/{repo}/contents/.github/workflows/pipeline-suites.yml" -f ref="refs/pull/$1/merge" --jq .content 2>/dev/null \
    | base64 -d 2>/dev/null | grep -q converted_to_draft
}
gated_demote_pr() { # pr branch reason：退回 draft；只有合并引用还没有 converted_to_draft 时才补一次带审计的取消
  gh pr ready "$1" --undo >/dev/null 2>&1 || { tick_prs_changed; return 1; }
  tick_prs_set_draft "$1" true
  if [[ -n "${GATED_OF[$2]:-}" ]]; then
    local gated_pr gated_draft gated_head
    read -r gated_pr gated_draft gated_head <<<"${GATED_OF[$2]}"
    GATED_OF["$2"]="$gated_pr true $gated_head"
  fi
  merge_ref_converts "$1" || cancel_branch_runs "$2" "$3"
  return 0
}
gated_flag_pr() { # pr → 给 PR 加门控标签
  ensure_gated_label
  gh pr edit "$1" --add-label "$GATED_LABEL" >/dev/null 2>&1 || { tick_prs_changed; return 1; }
  tick_prs_add_label "$1" "$GATED_LABEL"
}
repair_demote() { # unit pr branch：repair 派出成功后，门控 PR 和符合条件的旧 agent PR 退回 draft，其余保持原来的审计取消
  local reason="repair dispatched; head will change"
  if [[ "$3" =~ $GATED_BRANCH_RE && "$(unit_field "$1" '.hotpatch // false')" != true && "$(unit_field "$1" '.lane // empty')" != direct-main ]] \
    && gated_flag_pr "$2"; then
    set_unit "$1" '.gated=true'
    gated_demote_pr "$2" "$3" "$reason" && return 0
  fi
  cancel_branch_runs "$3" "$reason" || :
}
tick_prs_head_row() {
  local prs="${TICK_PRS:-}"
  [[ -n "$prs" ]] || prs="$(tick_prs)" || return 1
  jqf -r --arg b "$1" '([.[] | select(.headRefName == $b)][0]) as $p | if $p == null then "" else "\($p.number) \($p.isDraft)" end' <<<"$prs"
}
scheduler_pr_adopt_open() { # branch [base] [skip-base-update] → adopt an open PR; 1=no PR, 2=base update failed
  local row pr draft gate=0 base="${2:-main}" skip_base_update="${3:-false}"
  SCHED_PR_NUM=""; [[ "$1" =~ $GATED_BRANCH_RE ]] && gate=1
  row="$(tick_prs_head_row "$1")" || return 2
  read -r pr draft <<<"$row"
  [[ "$pr" =~ ^[0-9]+$ ]] || return 1
  if [[ "$base" != main && "$skip_base_update" != true ]]; then
    tick_prs_changed
    if ! SCHED_PR_OUT="$(gh pr edit "$pr" --base "$base" 2>&1)"; then
      SCHED_PR_NUM=""; return 2
    fi
  fi
  if (( gate )) && [[ "$draft" == false ]] && gated_flag_pr "$pr"; then gated_demote_pr "$pr" "$1" "ci deferred; PR adopted as draft" || true; fi
  SCHED_PR_NUM="$pr"
  return 0
}
scheduler_pr_open() { # branch title body [base] → SCHED_PR_NUM / SCHED_PR_OUT / SCHED_PR_RC
  local adopt_rc gate=0 title body base="${4:-main}" create_args=()
  SCHED_PR_NUM=""; SCHED_PR_OUT=""; SCHED_PR_RC=0; SCHED_PR_CREATE_ATTEMPTED=false
  [[ "$1" =~ $GATED_BRANCH_RE ]] && gate=1
  if scheduler_pr_adopt_open "$1" "$base"; then return 0; else adopt_rc=$?; fi
  (( adopt_rc == 1 )) || return 0
  title="$(scrub_closing_keywords <<<"$2")"
  body="$(scrub_closing_keywords <<<"$3")"
  tick_prs_changed
  create_args=(pr create)
  if (( gate )); then
    ensure_gated_label
    create_args+=(--draft --label "$GATED_LABEL")
  fi
  create_args+=(--base "$base" --head "$1" --title "$title" --body "$body")
  SCHED_PR_CREATE_ATTEMPTED=true
  if SCHED_PR_OUT="$(gh "${create_args[@]}" 2>&1)"; then SCHED_PR_RC=0; else SCHED_PR_RC=$?; fi
  SCHED_PR_NUM="$(grep -oE '/pull/[0-9]+' <<<"$SCHED_PR_OUT" | grep -oE '[0-9]+$' | tail -1)"
}
gated_load() { # 一次 open PR 列表读出带门控标签的 PR；读失败或格式错就保持为空，本拍不翻任何 PR
  local listing br pr draft head
  GATED_OF=(); GATED_CENSUS_LOADED=false
  listing="$(tick_prs)" || return 1
  jqf -e 'type == "array"' <<<"$listing" >/dev/null || return 1
  while IFS=$'\t' read -r br pr draft head; do
    [[ -n "$br" && "$pr" =~ ^[0-9]+$ && "$head" =~ $SHA_RE ]] && GATED_OF["$br"]="$pr $draft $head"
  done < <(jqf -r --arg l "$GATED_LABEL" '.[] | select(any(.labels[]?; .name == $l)) | [.headRefName, .number, .isDraft, .headRefOid] | @tsv' <<<"$listing")
  GATED_CENSUS_LOADED=true
  return 0
}
gated_ready() { # id branch approved_head：批准的 head 占到名额（或属于豁免类）才 ready；head 对不上不翻，已 ready 的退回 draft
  local pr draft ghead ready_sha ready_at census_row
  local unlabeled=0
  read -r pr draft ghead <<<"${GATED_OF[$2]:-}"
  if [[ -z "$pr" ]]; then
    # 未挂门控标签的 draft（release-blocker 热修等）：不在标签普查 GATED_OF 里，这里曾静默返回，
    # ready-to-merge 单元的 PR 永远停在 draft（2026-11-03：5 个 runner 空闲，4 个热修单元饿死数小时）。
    # 用本拍全量 PR 普查补 draft/head，走同一条 ready 判定；这类 PR 的 draft 状态不由本门控管理，只补证据不降级。
    unlabeled=1
    pr="$(unit_field "$1" '.pr // empty')"
    [[ "$pr" =~ ^[0-9]+$ ]] || return 0
    census_row="$(jqf -r --argjson pr "$pr" '([.[] | select(.number == $pr)][0] // {}) | "\(.isDraft) \(.headRefOid)"' <<<"$(tick_prs)")" || return 0
    read -r draft ghead <<<"$census_row"
    [[ "$ghead" =~ $SHA_RE ]] || return 0
  fi
  if declare -F aged_pr_reserved >/dev/null 2>&1 && aged_pr_reserved "$pr" ""; then return 0; fi; GATED_SLOT["$2"]=1
  if [[ "$draft" == false ]] && jqf -e --arg branch "$2" 'index($branch) != null' <<<"${CI_HOTFIX_BRANCHES:-[]}" >/dev/null 2>&1; then
    return 0
  fi
  if [[ "$ghead" != "$3" ]]; then
    [[ "$unlabeled" == 0 && "$draft" == false ]] && gated_demote_pr "$pr" "$2" "ci deferred; approval no longer on the live head" \
      && say "gated unit=$1 PR#$pr demoted: approved ${3:0:9} is not the live head ${ghead:0:9}"
    return 0
  fi
  if [[ "$draft" == false ]]; then
    ready_sha="$(unit_field "$1" '.ci_ready_sha // empty')"
    ready_at="$(unit_field "$1" '.ci_ready_at // empty')"
    if [[ "$unlabeled" == 1 ]]; then
      # 非 draft 的未标签 PR：CI 已自然起跑，只补 ready 证据，不做降级/重 ready 的扰动
      if [[ "$ready_sha" != "$3" || -z "$ready_at" ]]; then
        set_unit "$1" ".ci_ready_sha=$(js "$3") | .ci_ready_at=$(js "$(date -u +%Y-%m-%dT%H:%M:%SZ)") | del(.ci_wip_wait) | del(.ci_cancel_reruns) | del(.ci_slot_wait_since) | del(.ci_slot_wait_ticks) | del(.ci_slot_starve_alerted)" || :
        say "gated unit=$1 PR#$pr already ready on ${3:0:9}; ready evidence recorded"
      fi
      return 0
    fi
    [[ "$ready_sha" == "$3" && -n "$ready_at" ]] && return 0
    gated_demote_pr "$pr" "$2" "ci deferred; refreshing ready-event evidence" || return 0
    draft=true
  fi
  approved_status_on "$3" || gated_status "$3" success agent/ci-approved "approved by the reviewer" || return 0
  ci_priority_gated_ready_hold "$1" "$3" && return 0
  ready_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  gh pr ready "$pr" >/dev/null 2>&1 || { tick_prs_changed; return 0; }
  tick_prs_set_draft "$pr" false
  # 未标签 PR 不进 GATED_OF：标签普查语义不变，豁免类单元本来也不进名额排序
  [[ "$unlabeled" == 0 ]] && GATED_OF["$2"]="$pr false $ghead"
  READIED_PRS["$pr"]=1
  [[ "$(unit_field "$1" '.ci_wip_wait // empty')" == "$3" ]] && gated_status "$3" success agent/ci-waiting "CI slot granted"
  set_unit "$1" "$(hist ci-ready "PR#$pr readied on ${3:0:9}") | .ci_ready_sha=$(js "$3") | .ci_ready_at=$(js "$ready_at") | del(.ci_wip_wait) | del(.ci_cancel_reruns) | del(.ci_slot_wait_since) | del(.ci_slot_wait_ticks) | del(.ci_slot_starve_alerted)"
  if [[ "$unlabeled" == 1 ]]; then
    say "gated unit=$1 PR#$pr readied on ${3:0:9} (no ci-gated label; census fallback)"
  else
    say "gated unit=$1 PR#$pr readied on ${3:0:9}"
  fi
}
gated_wait() { # id branch approved_head：没占到名额的门控 PR 留在 draft 并挂共享 waiting 状态；已 ready 的被挤出名额就退回 draft
  local pr draft ghead
  read -r pr draft ghead <<<"${GATED_OF[$2]:-}"
  [[ -n "$pr" && "$ghead" == "$3" ]] || return 0
  [[ "$(unit_field "$1" '.ci_wip_wait // empty')" == "$3" ]] || gated_status "$3" pending agent/ci-waiting "waiting for a CI slot"
  if [[ "$draft" == false ]] && gated_demote_pr "$pr" "$2" "ci wip; displaced from its CI slot"; then
    say "gated unit=$1 PR#$pr demoted: lost its CI slot"
  fi
  return 0
}
gated_ready_exempt() { # 热修（含关联 issue 分类）与非产品 PR 不占产品 CI 名额；其余批准 PR 进入统一排序
  local id br head
  while IFS=$'\t' read -r id br head; do
    [[ -n "$id" ]] || continue
    ci_pass_stop && break
    gated_ready "$id" "$br" "$head"
  done < <(jqf -r --slurpfile hotfix <(printf '%s' "${CI_HOTFIX_BRANCHES:-[]}") '.units[] | select(.stage == "ready-to-merge" and (.hold_handoff_waiting // false) == false and (.supervisor_owned // false) == false and (.pr // null) != null and (.lane // "") != "direct-main"
      and ((.hotpatch // false) == true or .product_paths == false or ((.branch // "") as $br | $hotfix[0] | index($br) != null))
      and (.branch // "") != "" and (.approved_sha // "") != "") | [.id, .branch, .approved_sha] | @tsv' "$UNITS")
}
ci_ready_hotfix_gated() { # 先触发门控热修的 ready 事件，让它先进入 runner 队列
  local id br head
  GATED_OF=(); GATED_SLOT=()
  gated_load || return 0
  while IFS=$'\t' read -r id br head; do
    [[ -n "$id" ]] || continue
    ci_pass_stop && break
    gated_ready "$id" "$br" "$head"
  done < <(jqf -r --slurpfile hotfix <(printf '%s' "${CI_HOTFIX_BRANCHES:-[]}") '.units[] | select(.stage == "ready-to-merge" and (.hold_handoff_waiting // false) == false and (.supervisor_owned // false) == false and (.pr // null) != null
      and (.lane // "") != "direct-main" and ((.branch // "") as $br | $hotfix[0] | index($br) != null)
      and (.branch // "") != "" and (.approved_sha // "") != "") | [.id, .branch, .approved_sha] | @tsv' "$UNITS")
}
gated_demote_unapproved() { # 门控 PR 已 ready 但单元不在 ready-to-merge/合并中（评审、返工、阻塞）：批准已失效，退回 draft
  local id br stage pr draft ghead
  while IFS=$'\t' read -r id br stage; do
    [[ -n "$id" && -n "${GATED_OF[$br]:-}" && -z "${GATED_SLOT[$br]:-}" ]] || continue
    read -r pr draft ghead <<<"${GATED_OF[$br]}"; if declare -F aged_pr_reserved >/dev/null 2>&1 && aged_pr_reserved "$pr" ""; then continue; fi
    [[ "$draft" == false ]] || continue
    if gated_demote_pr "$pr" "$br" "ci deferred; head is in $stage without an approval"; then
      say "gated unit=$id PR#$pr demoted: approval gone ($stage)"
    fi
  done < <(jqf -r --slurpfile hotfix <(printf '%s' "${CI_HOTFIX_BRANCHES:-[]}") '.units[] | select((.hold_handoff_waiting // false) == false and (.pr // null) != null and (.hotpatch // false) != true
      and ((.branch // "") as $br | $hotfix[0] | index($br) == null) and (.branch // "") != ""
      and (.stage | IN("review-pending", "review", "rereview-pending", "rereview", "repair-pending", "repair", "blocked-external"))) | [.id, .branch, .stage] | @tsv' "$UNITS")
}
ci_hotfix_branches() { # → 当前 open PR 中由 #4615 分类器识别的热修分支
  local prs label prefixes hot num body
  prs="$(tick_prs)" || { sleep 1; prs="$(tick_prs)" || return 1; }
  label="$(hotfix_lane_label)"
  prefixes="$(hotfix_lane_branch_prefixes | jqf -Rsc 'split("\n") | map(select(length > 0))')"
  hot='[]'
  hotfix_issue_numbers >/dev/null && hot="$TICK_HOTFIX_ISSUES"
  # 正文关联（refs #n → 热修 issue）只有在有热修 issue 开着时才可能命中：标签/前缀已命中的 PR 与无热修 issue 的拍都不取正文
  if (( $(jqf -r 'length' <<<"$hot") > 0 )); then
    while IFS= read -r num; do
      [[ "$num" =~ ^[0-9]+$ ]] || continue
      # 本 shell 直接调（$(...) 里的写入回不到缓存，同一 PR 的下一次读又是一次 gh pr view）；读缓存数组
      tick_pr_body "$num" >/dev/null || return 1 # 分类读不到不得放行（2026-11-02 fail-closed）
      prs="$(prs_attach_body "$num" "${TICK_PR_BODY[$num]}" <<<"$prs")" || return 1
    done < <(jqf -r --arg label "$label" --argjson prefixes "$prefixes" '[.[] as $pr | select(((($pr.labels // []) | any(.name == $label)) or any($prefixes[]; . as $p | ($pr.headRefName // "") | startswith($p))) | not) | $pr.number] | .[]' <<<"$prs")
  fi
  jqf -c --arg label "$label" --argjson prefixes "$prefixes" --argjson hot "$hot" '
    [.[] as $pr
      | ([($pr.headRefName // "") | match("^agent/issue-(hf-)?([0-9]+)(-|$)").captures[1].string | tonumber]
          + [($pr.body // "") | match("(?im)^[[:space:]]*[-*]?[[:space:]]*refs[[:space:]:]+#([0-9]+)"; "g").captures[0].string | tonumber]
          | unique) as $linked
      | select(($pr.headRefName // "") != "" and (any($pr.labels[]?; .name == $label)
          or any($prefixes[]; . as $prefix | ($pr.headRefName // "") | startswith($prefix))
          or any($linked[]; . as $n | $hot | index($n) != null)))
      | $pr.headRefName] | unique
  ' <<<"$prs"
}
hotfix_lane_label() { jqf -r '.hotfix_lane.label // "hotfix"' <<<"$CFG"
}
hotfix_lane_branch_prefixes() { jqf -r '.hotfix_lane.branch_prefixes[]? // empty' <<<"$CFG"
}
hotfix_lane_supervisor_owned() { [[ "$(jqf -r '.hotfix_lane.supervisor_owned // false' <<<"$CFG")" == true ]]; }
# supervisor-owned 热修车道（hotfix_lane.supervisor_owned，缺省 false）：热修 supervisor 会话自己评审、测试、
# 落地热修 PR；调度器只把它们记进台账计数（census 与发布阻断），一切推进动作都跳过。判定复用现有热修分类：
# 单元 .hotpatch（孤儿登记的「携带生产热修」路径）或分支命中 ci_hotfix_branches（#4615：标签/前缀/关联 issue）。
# 每拍为本拍尚未标记的命中单元补标，已登记的单元（如停在 ready-to-merge 的热修回迁）无需手改 units.json；
# 标记只增不减——开关关掉后已标记单元仍按 supervisor-owned 跳过，避免与热修会话抢同一个 PR。
# 分类（ci_hotfix_branches）读不到时不得放行（fail-closed，2026-11-02：标记推迟的那拍照样派了 4 个评审 worker）：
# .hotpatch 不依赖分类，照常补标；其余可能的热修车道单元本拍无法排除，置 TICK_SUPERVISOR_MARKING_DEFERRED，
# 慢拍与补派据此整拍跳过动手阶段，分类恢复的下一拍补标记后恢复。
source "$(dirname -- "${BASH_SOURCE[0]}")/supervisor-owned.sh"
hotfix_issue_numbers() {
  local label rows repo="${REPO:-${ZF_REPO:-}}" fetch=gh
  if [[ "$TICK_HOTFIX_ISSUES_LOADED" != true ]]; then
    TICK_HOTFIX_ISSUES_LOADED=true
    label="$(hotfix_lane_label)"
    [[ -n "$repo" ]] || { scheduler_lib_context || return 1; repo="$SCHEDULER_LIB_REPO"; }
    declare -F intake_gh_read >/dev/null 2>&1 && fetch=intake_gh_read
    rows="$(issue_rest_list "$repo" open "$label" 200 "$fetch" 2>/dev/null)" || return 1
    if ! TICK_HOTFIX_ISSUES="$(jqf -c --arg label "$label" '
      if type != "array" then error("invalid issue census")
      else [.[] | select(any(.labels[]?; .name == $label)) | .number] end
    ' <<<"$rows")"; then TICK_HOTFIX_ISSUES='[]'; return 1; fi
  fi
  jqf -e 'type == "array"' <<<"${TICK_HOTFIX_ISSUES:-[]}" >/dev/null || return 1
  printf '%s' "$TICK_HOTFIX_ISSUES"
}

# PR 已在 GitHub 合并/关闭（如 10-27 手工批量落地），台账却还在工作环节：派活前先收掉。
# 10-28 #4039/#4040 已合并，仍各被派了两轮 repair 与两次裁决。只查不在本拍 open 列表里的单元，每拍有上限。
# factory_prs_only: the factory works only PRs it made, which carry GATED_LABEL. A pr-N unit on an open PR without it is a
# session's, and a session can claim a factory unit's PR with SESSION_OWNED_LABEL: park the unit before dispatch, CI admission and merge.
# shortcut: an old factory orphan PR with no label parks too; it stays open until aged_pr_lifecycle, upgrade if such PRs return.
SESSION_OWNED_LABEL="session-owned"
SESSION_RELEASE_IDS_FILTER='
  [$census[0][] | select(any(.labels[]?; .name == $owned)) | .number] as $claimed
  | [$census[0][] | select(any(.labels[]?; .name == $gated) | not) | .number] as $ungated
  | .units[]
  | select((.stage | test("^(parked|closed|landed|merged|done|needs-human)$") | not)
      and .park_expiry_pending == null
      and (any((.history // [])[]; .stage == "park-expiry-exit" and .result == "category=session-owned action=arbiter") | not)
      and (.hotpatch // false) != true
      and (.pr as $p | ($claimed | index($p)) != null or ((.id | startswith("pr-")) and ($ungated | index($p)) != null)))
  | .id'
SESSION_RELEASE_CACHE_LINK=""
SESSION_RELEASE_CACHE_PRS=""
release_session_cache_cleanup() {
  [[ -n "${SESSION_RELEASE_CACHE_LINK:-}" ]] || return 0
  rm -f -- "$SESSION_RELEASE_CACHE_LINK" 2>/dev/null || :
  SESSION_RELEASE_CACHE_LINK=""
  SESSION_RELEASE_CACHE_PRS=""
}
release_session_candidates_refresh() {
  local rows candidate
  [[ -n "${SESSION_RELEASE_CACHE_LINK:-}" ]] || return 1
  if [[ -s "$SESSION_RELEASE_CACHE_LINK" && "$UNITS" -ef "$SESSION_RELEASE_CACHE_LINK" \
      && "$prs" == "$SESSION_RELEASE_CACHE_PRS" ]]; then
    return 0
  fi
  if [[ ! -e "$SESSION_RELEASE_CACHE_LINK" ]] || ! [[ "$UNITS" -ef "$SESSION_RELEASE_CACHE_LINK" ]]; then
    rm -f -- "$SESSION_RELEASE_CACHE_LINK" 2>/dev/null || :
    ln -- "$UNITS" "$SESSION_RELEASE_CACHE_LINK" 2>/dev/null || return 1
  fi
  rows="$(jqf -r --slurpfile census <(printf '%s' "$prs") --arg gated "$GATED_LABEL" --arg owned "$SESSION_OWNED_LABEL" "$SESSION_RELEASE_IDS_FILTER" "$SESSION_RELEASE_CACHE_LINK")" || return 1
  release_current_ids=()
  while IFS= read -r candidate; do
    [[ -n "$candidate" ]] && release_current_ids[$candidate]=1
  done <<<"$rows"
  SESSION_RELEASE_CACHE_PRS="$prs"
}
release_session_pr_units() {
  [[ "$(jqf -r '.factory_prs_only // false' <<<"$CFG")" == true ]] || return 0
  local id prs rc=0; if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then acquire_scheduler_lock_wait || return 1; release_session_pr_units || rc=$?; release_scheduler_lock; return "$rc"; fi
  SESSION_RELEASE_CACHE_LINK="$A/.session-release-units.$BASHPID"
  release_session_cache_cleanup
  SESSION_RELEASE_CACHE_LINK="$A/.session-release-units.$BASHPID"
  declare -F chain_exit_trap >/dev/null 2>&1 && chain_exit_trap 'release_session_cache_cleanup'
  local -A release_current_ids=()
  slow_call_yield release_session_pr_units session_release_census || { if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then release_session_cache_cleanup; return 1; fi; release_session_cache_cleanup; return 0; }; prs="$SESSION_RELEASE_PRS"; TICK_PRS="$prs"; tick_prs_helper_cache_invalidate; SCHEDULER_LOCK_YIELDED=true
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    scheduler_lock_yield_between_units || { release_session_cache_cleanup; return 1; }
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]]; then
      if [[ -n "${TICK_PRS:-}" ]]; then prs="$TICK_PRS"; else
        slow_call_yield release_session_pr_units session_release_census || { if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then release_session_cache_cleanup; return 1; fi; continue; }
        prs="$SESSION_RELEASE_PRS"; TICK_PRS="$prs"; tick_prs_helper_cache_invalidate
      fi
      if release_session_candidates_refresh; then
        [[ -n "${release_current_ids[$id]+x}" ]] || continue
      elif ! jqf -e --slurpfile census <(printf '%s' "$prs") --arg gated "$GATED_LABEL" --arg owned "$SESSION_OWNED_LABEL" --arg id "$id" \
          "$SESSION_RELEASE_IDS_FILTER | select(. == \$id) | true" "$UNITS" >/dev/null; then
        continue
      fi
    fi
    set_unit "$id" "$(hist session-owned-release "open PR is not the factory's; the session that owns it lands it") | .stage=\"parked\" | .parked_reason=\"session-owned\" | .unpark_condition=\"the owning session lands the PR or configured park expiry sends it to the supervisor arbiter\" | .approved_sha=null"
    say "session-owned release unit=$id"
  done < <(jqf -r --slurpfile census <(printf '%s' "$prs") --arg gated "$GATED_LABEL" --arg owned "$SESSION_OWNED_LABEL" "$SESSION_RELEASE_IDS_FILTER" "$UNITS")
  release_session_cache_cleanup
  scheduler_lock_yield_between_units || { release_session_cache_cleanup; return 1; }
}
retire_landed_pr_units() {
  local tmpdir open_file rows_file id pr retire_scan_seq n=0
  tmpdir="$(mktemp -d)" || return 0
  open_file="$tmpdir/open-pr-numbers.json"
  rows_file="$tmpdir/retired-units.tsv"
  tick_prs | jqf -c '[.[].number]' > "$open_file" \
    || { rm -rf -- "$tmpdir"; return 0; }
  jqf -r --slurpfile open "$open_file" '
    .units as $units
    | ($units | length) as $total
    | (reduce range(0; $total) as $i ({index: -1, seq: -1};
        ($units[$i].pr_retire_checked_seq | if type == "number" then . else -1 end) as $seq
        | if $seq > .seq then {index: $i, seq: $seq} else . end)) as $last
    | (if $total > 0 then (($last.index + 1) % $total) else 0 end) as $cursor
    | "__RETIRE_SCAN__\t\($last.seq)",
      ((range($cursor; $total), range(0; $cursor)) as $index
      | $units[$index] as $unit
      | select(($unit.pr | type) == "number" and ($unit.stage | test("^(closed|landed|merged|done|needs-human)$") | not)
        and ($unit.hold_handoff_waiting // false) == false
        and ($unit.pr as $p | $open[0] | index($p)) == null)
      | [$unit.id, ($unit.pr | tostring)] | @tsv)' "$UNITS" > "$rows_file" \
    || { rm -rf -- "$tmpdir"; return 0; }
  IFS=$'\t' read -r scan_marker retire_scan_seq < "$rows_file"
  [[ "$scan_marker" == __RETIRE_SCAN__ ]] || { rm -rf -- "$tmpdir"; return 0; }
  [[ "$retire_scan_seq" =~ ^[0-9]+$ ]] || retire_scan_seq=0
  while IFS=$'\t' read -r id pr; do
    [[ "$id" == __RETIRE_SCAN__ ]] && continue
    [[ -n "$id" ]] || continue
    scheduler_lock_yield_between_units || { rm -rf -- "$tmpdir"; return 1; }
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]] && ! retire_row_current "$id" "$pr"; then continue; fi
    (( n < ${RETIRE_PR_CHECK_MAX:-10} )) || break
    n=$((n + 1))
    retire_scan_seq=$((retire_scan_seq + 1))
    set_unit "$id" ".pr_retire_checked_seq=$retire_scan_seq" || { rm -rf -- "$tmpdir"; return 0; }
    retire_landed_pr_unit "$id" "$pr" || { rm -rf -- "$tmpdir"; return 1; }
  done < "$rows_file"
  scheduler_lock_yield_between_units || { rm -rf -- "$tmpdir"; return 1; }
  rm -rf -- "$tmpdir"
  retry_awaiting_release
  slow_call_yield release_awaiting_release_adoption release_adopt_untracked_awaiting_release || return 1
}
# A merged unit keeps this mark until its issue reaches awaiting-release, so a killed tick or a refused write is retried.
awaiting_release_mark() { # pr -> jq filter
  printf 'if (.issue | type) == "number" then .awaiting_release_pending=%s else . end' "$1"
}
retire_landed_pr_unit_apply() {
  local id="$1" pr="$2" state="$3" merge_sha="$4" route_rc="$5" issue release_mark
  retire_row_current "$id" "$pr" || { say "retire skip unit=$id PR#$pr: the unit changed while the ledger lock was released"; return 0; }
  [[ "$state" == MERGED || "$state" == CLOSED ]] || return 0
  [[ "$state" == MERGED ]] && state=merged || state=closed
  release_mark=.
  if [[ "$state" == merged ]] && jqf -e --arg id "$id" 'any(.units[]; .id == $id and .stage == "ready-to-merge"
      and ((.approved_sha // "") != "") and (.hotpatch // false) == false and (.supervisor_owned // false) == false)' "$UNITS" >/dev/null; then
    [[ -n "$merge_sha" ]] || merge_sha="$(gh pr view "$pr" --json mergeCommit --jq '.mergeCommit.oid // empty' 2>/dev/null)"
    release_mark="$(awaiting_release_mark "$pr")"
    [[ ! "$merge_sha" =~ $SHA_RE ]] || release_mark+=" | .merge_sha=$(js "$merge_sha")"
  elif [[ "$state" == merged ]]; then
    issue="$(unit_field "$id" .issue)"
    [[ "$issue" =~ ^[1-9][0-9]*$ ]] && release_mark="$(awaiting_release_mark "$pr") | .awaiting_release_ready_only=true"
  fi
  [[ "$state" != closed ]] || [[ "$route_rc" == 0 ]] || return 0
  set_unit "$id" "$(hist pr-"$state" "PR $state outside the pipeline") | .stage=\"$state\" | $release_mark | del(.pr_retire_checked_seq)"
  say "unit=$id PR#$pr already $state on GitHub; retired before dispatch"
}
retire_landed_pr_unit() {
  slow_call_yield retire_landed_pr_units retire_unit_collect "$1" "$2" "${3:-}" || return 1
  retire_landed_pr_unit_apply "$1" "$2" "$RETIRE_STATE" "$RETIRE_MERGE_SHA" "$RETIRE_ROUTE_RC"
}
retry_awaiting_release() {
  local id issue pr tries ready_only state_json issue_state n=0 clear='del(.awaiting_release_pending) | del(.awaiting_release_tries, .awaiting_release_ready_only)'
  while IFS=$'\t' read -r id issue pr tries ready_only; do
    [[ -n "$id" ]] || continue
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]] \
      && ! jqf -e --arg id "$id" --argjson issue "$issue" --argjson pr "$pr" \
        'any(.units[]; .id==$id and .issue==$issue and .awaiting_release_pending==$pr)' "$UNITS" >/dev/null; then
      continue
    fi
    if [[ "$ready_only" != true ]]; then
      (( n < ${AWAITING_RELEASE_RETRY_MAX:-5} )) || continue
      n=$((n + 1))
    fi
    state_json="$(scheduler_issue_state "$issue" 2>/dev/null)" || continue # a transition is in progress: not a try
    # A run that opened its PR ends concluded/pr-open, which is what a merge moves on from; any other concluded run is past it.
    issue_state="$(jqf -r 'if .state == "concluded" and .run.outcome == "pr-open" then "pr-open" else .state // "untracked" end' <<<"$state_json")"
    if [[ "$ready_only" == true && "$issue_state" != ready-for-agent ]]; then
      set_unit "$id" "$clear"
      continue
    fi
    # Past or beside the merge, a repeat would move the issue backwards or drop a hold.
    case "$issue_state" in
      awaiting-release|concluded|released) set_unit "$id" "$clear"; continue ;;
      on-hold)
        set_unit "$id" "$clear"
        echo "[$STAMP] awaiting-release not written for on-hold issue #$issue PR#$pr; rerun conclude_merged_run #$issue $pr if the hold ends" >> "$A/alerts/merge.md"
        continue ;;
    esac
    if scheduler_log_capture "$LOG" scheduler_conclude_merged_pr "$issue" "$pr"; then
      set_unit "$id" "$clear"
      say "issue #$issue reached awaiting-release for PR#$pr on retry"
    elif (( tries + 1 >= ${AWAITING_RELEASE_RETRY_LIMIT:-5} )); then
      set_unit "$id" "$clear"
      echo "[$STAMP] awaiting-release retries exhausted for issue #$issue PR#$pr; rerun conclude_merged_run #$issue $pr" >> "$A/alerts/merge.md"
    else
      set_unit "$id" ".awaiting_release_tries=$((tries + 1))"
    fi
  done < <(jqf -r '.units[] | select(.awaiting_release_pending != null and (.issue | type) == "number")
    | [.id, .issue, .awaiting_release_pending, (.awaiting_release_tries // 0), (.awaiting_release_ready_only // false)] | @tsv' "$UNITS")
  scheduler_lock_yield_between_units || return 1
}
release_adopt_untracked_awaiting_release() {
  local repo="${REPO:-${ZF_REPO:-}}" rows candidates contextual issue n state_json state_pr merge_pr merge_sha merged_at refs refs_pr refs_merged_at unit title census_tmp census_at
  local -a candidate_rows=()
  [[ -n "$repo" ]] || return 0
  rows="$(issue_rest_list "$repo" open awaiting-release 1000 intake_gh_read 2>/dev/null)" || { say 'awaiting-release adoption issue list unavailable'; return 0; }
  jqf -e 'type == "array" and all(.[]; type == "object" and (.number | type) == "number" and .state == "OPEN")' \
    <<<"$rows" >/dev/null 2>&1 || { say 'awaiting-release adoption issue list invalid'; return 0; }
  census_tmp="$A/awaiting-release-census.json.tmp.$BASHPID"
  census_at="$(date +%s)"
  if jqf -c --argjson created_at "$census_at" \
    '{schema:1,created_at:$created_at,complete:(length < 1000),issues:[.[] | {number,state}]}' \
    <<<"$rows" > "$census_tmp" && mv -f -- "$census_tmp" "$A/awaiting-release-census.json"; then
    :
  else
    rm -f -- "$census_tmp"
    say 'awaiting-release census write failed'
  fi
  candidates="$(jqf -c --slurpfile ledger <(units_history_index) '
    [.[] | select(type == "object" and (.number | type) == "number" and .state == "OPEN"
      and any(.labels[]?; .name == "awaiting-release") and all(.labels[]?; .name != "on-hold")) as $candidate
      | select(all($ledger[0].units[]?; .issue != $candidate.number
        and .branch != ("agent/issue-" + ($candidate.number | tostring))))
    ]' <<<"$rows")" || { say 'awaiting-release adoption ledger view unavailable'; return 0; }
  [[ "$candidates" != '[]' ]] || return 0
  contextual="$(issue_rest_with_context intake_gh_read <<<"$candidates")" || { say 'awaiting-release adoption blocker view unavailable'; return 0; }
  jqf -e 'type == "array"' <<<"$contextual" >/dev/null 2>&1 || { say 'awaiting-release adoption blocker view invalid'; return 0; }
  mapfile -t candidate_rows < <(jqf -c '.[]' <<<"$contextual")
  for issue in "${candidate_rows[@]}"; do
    n="$(jqf -r '.number | select(type == "number" and . > 0)' <<<"$issue")" || continue
    jqf -e '(.state == "OPEN") and any(.labels[]?; .name == "awaiting-release")
      and all(.labels[]?; .name != "on-hold") and all(.blockedBy.nodes[]?; .state != "OPEN")' <<<"$issue" >/dev/null 2>&1 || continue
    state_json="$(scheduler_issue_state "$n" 2>/dev/null)" || continue
    jqf -e '.state == "awaiting-release" and .hold == null and .run.outcome == "merged"
      and (.deploy_state | IN("pending", "deployed"))' <<<"$state_json" >/dev/null 2>&1 || continue
    state_pr="$(jqf -r '.run.evidence.pr_number // empty | tostring' <<<"$state_json")" || continue
    merge_pr="$(jqf -r '.run.evidence.merged_pr.number // empty | tostring' <<<"$state_json")" || continue
    merge_sha="$(jqf -r '.run.evidence.merged_pr.merge_sha // empty' <<<"$state_json")" || continue
    merged_at="$(jqf -r '.run.evidence.merged_pr.merged_at // empty' <<<"$state_json")" || continue
    [[ "$state_pr" =~ ^[1-9][0-9]*$ && "$merge_pr" == "$state_pr" && "$merge_sha" =~ ^[0-9a-f]{40,64}$ && -n "$merged_at" ]] || continue
    refs="$(intake_merged_refs_pr_for_issue "$n")" || continue
    IFS=$'\t' read -r refs_pr refs_merged_at <<<"$refs"
    [[ "$refs_pr" == "$state_pr" && "$refs_merged_at" == "$merged_at" ]] || continue
    state_json="$(scheduler_issue_state "$n" 2>/dev/null)" || continue
    jqf -e --arg pr "$state_pr" --arg merge_sha "$merge_sha" --arg at "$merged_at" '
      .state == "awaiting-release" and .hold == null and .run.outcome == "merged"
      and (.deploy_state | IN("pending", "deployed"))
      and ((.run.evidence.pr_number // "") | tostring) == $pr
      and ((.run.evidence.merged_pr.number // "") | tostring) == $pr
      and .run.evidence.merged_pr.merge_sha == $merge_sha
      and .run.evidence.merged_pr.merged_at == $at' <<<"$state_json" >/dev/null 2>&1 || continue
    title="$(jqf -r '.title // ""' <<<"$issue")" || continue
    unit="$(jqf -cn --argjson n "$n" --arg title "$title" --argjson pr "$state_pr" --arg merge_sha "$merge_sha" --arg at "$merged_at" \
      '{id:("issue-" + ($n | tostring)),issue:$n,title:$title,pr:$pr,merge_sha:$merge_sha,stage:"merged",adopted_from_session:true,
        history:[{stage:"merged",result:("session merged Refs PR #" + ($pr | tostring) + " adopted into release state"),at:$at}]}')" || continue
    [[ -s "$UNITS_ARCHIVE" ]] || printf '%s\n' '{"units":[]}' > "$UNITS_ARCHIVE"
    if units_update --slurpfile archive "$UNITS_ARCHIVE" --argjson unit "$unit" '
      if any(.units[]; .issue == $unit.issue or .branch == ("agent/issue-" + ($unit.issue | tostring)))
        or any($archive[0].units[]?; .issue == $unit.issue or .branch == ("agent/issue-" + ($unit.issue | tostring)))
      then . else .units += [$unit] end'; then
      say "awaiting-release adoption issue #$n PR#$state_pr merge=$merge_sha unit=issue-$n recorded"
    else
      say "awaiting-release adoption issue #$n PR#$state_pr ledger write failed; retry next tick"
    fi
  done
  return 0
}

# CI 只花在会合并的 head 上（约束理论：瓶颈不做无用功）。CI 是交付瓶颈（10-21 一天批准 110、合并 17），而评审
# 打回率约 43%：repair 一推就跑整套 PR CI，同时评审在审——10-20 07:00 起 39% 的 PR CI 时长花在从未获批的 head 上。
# 评审中的非热修单元，PR run 里没有 job 在跑的就取消（零浪费），记 .ci_deferred_sha；获批进合并车道后由 ci_red 起跑，
# 这次起跑不占"首红重跑一次"的额度。热修照常并行跑，交付时延优先。
ci_cancel_run_once() { # run-id reason：一个 tick 中同一个 run 只接受准入控制器选中的一次取消
  local run="$1"
  [[ -z "${CI_ADMISSION_CANCELLED[$run]:-}" ]] || return 1
  ZF_CANCEL_REASON="$2" bash "${ZF_ENGINE_DIR:-$ROOT/engine}/night/main-ci-recovery.sh" cancel-run "$run" >/dev/null 2>&1 || return 1
  CI_ADMISSION_CANCELLED["$run"]=1
}

ci_defer_unapproved() {
  # 一次批量取未结束的 PR run 再按分支对上单元：逐分支 gh run list 让这一步占了一拍 44–97 秒（10-21 09:10）。
  local id br sha r st jobs n=0
  local -a jobs_to_load=()
  local -A unit_of=()
  while IFS=$'\t' read -r id br; do if declare -F aged_pr_any_reservation >/dev/null 2>&1 && aged_pr_any_reservation && aged_pr_reserved "$(unit_field "$id" '.pr // empty')" "$(unit_field "$id" '.issue // empty')"; then continue; fi; [[ -n "$br" ]] && unit_of["$br"]="$id"; done \
    < <(jqf -r --slurpfile hot <(printf '%s' "${CI_HOTFIX_BRANCHES:-[]}") '.units[] | select((.hold_handoff_waiting // false) == false and (.hotpatch // false) != true
      and ((.branch // "") as $br | $hot[0] | index($br) == null)
      and (.stage | IN("review","review-pending","rereview","rereview-pending")) and (.branch // "") != "") | [.id, .branch] | @tsv' "$UNITS")
  (( ${#unit_of[@]} > 0 )) || return 0
  while IFS=$'\t' read -r r sha st br; do
    [[ "$st" != queued && -n "${unit_of[$br]:-}" ]] && jobs_to_load+=("$r")
  done < <(unfinished_runs | jqf -r '.[] | select(.event == "pull_request") | [.databaseId, .headSha, .status, .headBranch] | @tsv' 2>/dev/null)
  ci_jobs_prefetch "${jobs_to_load[@]}" || :
  while IFS=$'\t' read -r r sha st br; do
    [[ -n "$r" && -n "${unit_of[$br]:-}" ]] || continue
    if [[ "$st" != queued ]]; then
      jobs="$(ci_jobs_status "$r")" || continue
      jqf -e 'all(.[]; . != "in_progress")' <<<"$jobs" >/dev/null 2>&1 || continue
    fi
    ci_cancel_run_once "$r" "ci deferred" || continue
    n=$((n+1)); set_unit "${unit_of[$br]}" ".ci_deferred_sha=$(js "$sha")"
  done < <(unfinished_runs | jqf -r '.[] | select(.event == "pull_request") | [.databaseId, .headSha, .status, .headBranch] | @tsv' 2>/dev/null)
  (( n > 0 )) && say "ci deferred: cancelled $n PR run(s) on heads still in review (CI starts on approval)"
  return 0
}
unfinished_runs() { # → 状态为 queued/in_progress/pending/waiting 的 run（与 gh run list 同字段）；一拍只取一次
  local st tmpdir pid
  local -a pids=()
  [[ "$TICK_UNFINISHED_LOADED" == true ]] && { printf '%s' "$TICK_UNFINISHED"; return 0; }
  tmpdir="$(mktemp -d)" || return 1
  # 四个状态列表有界并行取（GH_PARALLEL），条件请求命中 304 时免主限流配额。
  for st in queued in_progress pending waiting; do
    { { ! declare -F aged_pr_admission_child_close >/dev/null || aged_pr_admission_child_close; }; if gh_tick_cache_get "actions-runs-$st.json" gh_api_cached -p "runs-$st" "repos/{owner}/{repo}/actions/runs?status=$st&per_page=100" \
        --jq '.workflow_runs[] | {databaseId: .id, status: .status, event: .event, headBranch: .head_branch, headSha: .head_sha, workflowName: .name, createdAt: .created_at, updatedAt: .updated_at, actor: (.actor.login // ""), pullRequests: [.pull_requests[]?.number]}' \
        >"$tmpdir/$st"; then
      touch "$tmpdir/$st.ok"
    fi; } &
    pids+=("$!"); gh_par_throttle pids
  done
  for pid in "${pids[@]}"; do wait "$pid" || :; done
  TICK_UNFINISHED="$(cat "$tmpdir"/* | jqf -s 'unique_by(.databaseId)')"
  if [[ -e "$tmpdir/queued.ok" && -e "$tmpdir/pending.ok" && -e "$tmpdir/waiting.ok" && -e "$tmpdir/in_progress.ok" ]]; then
    TICK_UNFINISHED_ALL_OK=true; [[ -z "${GH_TICK_CACHE_DIR:-}" ]] || : >"$GH_TICK_CACHE_DIR/actions-runs-all.ok"
  fi
  rm -rf -- "$tmpdir"
  TICK_UNFINISHED_LOADED=true
  printf '%s' "$TICK_UNFINISHED"
}
ci_jobs_prefetch() { # share full per-run job snapshots within this tick (bounded parallel, GH_PARALLEL)
  local id job_dir pid
  local -a ids=() pids=()
  (( $# > 0 )) || return 0
  job_dir="$(mktemp -d)" || return 1
  for id in "$@"; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    # 同一批次同一 id 只排一次；tick 文件缓存也合并批次外的并发 reader
    [[ -n "${CI_RUN_JOBS_CACHE[$id]+cached}" || -e "$job_dir/$id" ]] && continue
    : >"$job_dir/$id"
    { { ! declare -F aged_pr_admission_child_close >/dev/null || aged_pr_admission_child_close; }; ci_jobs_data "$id" >"$job_dir/$id" || :; } &
    ids+=("$id"); pids+=("$!"); gh_par_throttle pids
  done
  for pid in "${pids[@]}"; do wait "$pid" || :; done
  for id in "${ids[@]}"; do
    [[ -s "$job_dir/$id" ]] && CI_RUN_JOBS_CACHE["$id"]="$(cat "$job_dir/$id")"
  done
  rm -rf -- "$job_dir"
}
ci_jobs_data() { # run id [completed] [attempt] → shared tick snapshot, or durable completed snapshot
  local id="$1" completed="${2:-false}" attempt="${3:-1}" key jobs
  key="$(gh_run_jobs_cache_key "$id" "$attempt")" || return 1
  if [[ -n "${CI_RUN_JOBS_CACHE[$key]+cached}" ]]; then
    jobs="${CI_RUN_JOBS_CACHE[$key]}"
    [[ "$completed" != true ]] || gh_run_jobs_store_completed "$id" "$attempt" "$jobs" || :
  else
    jobs="$(gh_run_jobs_cached "$id" "$completed" "$attempt")" || return 1; CI_RUN_JOBS_CACHE["$key"]="$jobs"
  fi
  printf '%s' "$jobs"
}
ci_jobs_status() { ci_jobs_data "$1" | jqf '[.[] | .status]'; }
ci_jobs_active_runner_ids() { ci_jobs_data "$1" | jqf -r '.[] | select(.status == "in_progress") | .runner_id // empty'; }
CI_TARGET_CONFIG_SCRIPT="${ZF_ENGINE_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)}/ci-target-config.mjs"
if [[ ! -f "$CI_TARGET_CONFIG_SCRIPT" ]]; then
  printf 'ci-status: target config script not found: %s\n' "$CI_TARGET_CONFIG_SCRIPT" >&2
  return 1
fi
CI_TARGET_SUITES_LANE="$(node "$CI_TARGET_CONFIG_SCRIPT" --get suitesLane)" || {
  printf 'ci-status: unable to read suites lane from %s\n' "$CI_TARGET_CONFIG_SCRIPT" >&2; return 1
}
ci_pr_free_slots() { # → online PR-capable runners minus runners with a job already assigned
  local runner_pages runner_busy_json runner_count active
  scheduler_scope_lib gh-key-cache || return 1
  local ci_label="${ZF_CI_RUNNER_PREFIX-cihost-ci}" # default mirrors config.sh, which the scheduler does not source
  runner_pages="$(gh_runners_cached)" || return 1
  runner_busy_json="$(jqf -s --arg ci_label "$ci_label" --arg suites_lane "$CI_TARGET_SUITES_LANE" \
    '[.[] | .runners[]? | select(.status == "online" and any(.labels[]?; .name | IN($ci_label,$ci_label + "-light",$ci_label + "-priority",$suites_lane))) | .busy]' \
    <<<"$runner_pages")" || return 1
  runner_count="$(jqf -r 'length' <<<"$runner_busy_json")"
  if (( runner_count == 0 )); then
    # 前缀配错或 runner 全下线时名额静默算 0（不派 CI 也不告警）：一行日志让它可发现
    say "ci runners: ZF_CI_RUNNER_PREFIX='${ZF_CI_RUNNER_PREFIX-cihost-ci}' matches no online runner; PR slots counted as 0"
    printf '0\n'
    return 0
  fi
  active="$(jqf '[.[] | select(. == true)] | length' <<<"$runner_busy_json")"
  if (( runner_count > active )); then
    printf '%s\n' "$((runner_count - active))"
  else
    printf '0\n'
  fi
}
source "$(dirname -- "${BASH_SOURCE[0]}")/lock-free-calls.sh"
