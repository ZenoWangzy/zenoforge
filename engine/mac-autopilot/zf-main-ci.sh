#!/usr/bin/env bash
# main_ci_incident_scan reads the product repo's CI snapshot, so a red engine main never reached it. The incident carries test names only, no log text.
ZF_MAIN_CI_SEEN_RETENTION_SECONDS=604800
ZF_MAIN_CI_RUN_PAGE_SIZE=100

# zf_main_ci_names <failed-log>: failing test files (tools/run-engine-tests.sh "FAIL <file> rc=N") and node:test names, one per line.
zf_main_ci_names() {
  { sed -nE 's/.*[[:space:]]FAIL ([^[:space:]]+) rc=[0-9]+.*/\1/p' <<<"$1"; ci_failed_test_ids "$1" | sed -E 's/^[^[:space:]]+[[:space:]]//'; } | sort -u | head -10
}

# Needs bell.sh's add_event, STATE_JSON, ENGINE_INCIDENT_REPO, gh_timeout and now. A run is reported once: its id lands in main_ci_runs_seen.
zf_main_ci_scan() {
  local runs page_data run id sha wf log names key sha_names cutoff cutoff_created page created name stop
  local -a page_runs=()
  local -A by_sha=()
  cutoff=$((now - ZF_MAIN_CI_SEEN_RETENTION_SECONDS))
  cutoff_created="$(jq -nr --argjson cutoff "$cutoff" '$cutoff | gmtime | strftime("%Y-%m-%dT%H:%M:%SZ")')"
  for wf in engine-tests cli-tests; do
    page=1
    while :; do
      runs="$(gh_timeout -k 1 8 api "repos/$ENGINE_INCIDENT_REPO/actions/workflows/$wf.yml/runs?branch=main&status=failure&created=%3E%3D$cutoff_created&per_page=$ZF_MAIN_CI_RUN_PAGE_SIZE&page=$page" 2>/dev/null)" || break
      page_data="$(jq -c '.workflow_runs[]?' <<<"$runs" 2>/dev/null)" || break
      page_runs=()
      while IFS= read -r run; do
        [[ -n $run ]] && page_runs+=("$run")
      done <<<"$page_data"
      ((${#page_runs[@]})) || break
      stop=0
      for run in "${page_runs[@]}"; do
        IFS=$'\t' read -r id sha created name <<<"$(jq -r '[.id // "", .head_sha // "", (.created_at | try fromdateiso8601 catch 0), .name // ""] | @tsv' <<<"$run")"
        if ((created <= cutoff)); then stop=1; break; fi
        [[ $name == "$wf" ]] || continue
        key="zf:$id"
        [[ $id =~ ^[1-9][0-9]*$ && $sha =~ ^[0-9a-f]{40}$ ]] || continue
        if jq -e --arg k "$key" '.main_ci_runs_seen[$k]' <<<"$STATE_JSON" >/dev/null; then stop=1; break; fi
        log="$(gh_timeout -k 1 8 run view "$id" --repo "$ENGINE_INCIDENT_REPO" --log-failed 2>/dev/null)" || continue
        names="$(zf_main_ci_names "$log" | paste -sd, -)"
        by_sha[$sha]+="$wf: ${names:-unreported-test-output}; "
        STATE_JSON="$(jq -c --arg k "$key" --argjson now "$now" '.main_ci_runs_seen[$k]=$now' <<<"$STATE_JSON")"
      done
      ((stop == 0)) || break
      ((${#page_runs[@]} == ZF_MAIN_CI_RUN_PAGE_SIZE)) || break
      page=$((page + 1))
    done
  done
  for sha in "${!by_sha[@]}"; do
    sha_names="${by_sha[$sha]}"
    add_event high "zf-main-red:${sha:0:12}" \
      "zenoforge main CI red commit=${sha:0:12} failed=${sha_names}" \
      "detected by engine/mac-autopilot/zf-main-ci.sh repo=$ENGINE_INCIDENT_REPO commit=$sha failed tests: ${sha_names}"
  done
}
