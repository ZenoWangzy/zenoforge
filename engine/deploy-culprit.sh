#!/usr/bin/env bash
# Release failure attribution. Print "issue commit" only when one tracked
# merge touched the exact failed migration or production image.

# Target-repo specifics come from state/deploy-culprit.json through the config seam ({ migration_path: "dir/%s.sql",
# infrastructure_signatures: [...] }): the target's config root first, then pack values retained during migration;
# without either the generic defaults apply (migrations at migrations/<stage>.sql, only the built-in infrastructure signatures).
# attributable_sqlstate_classes overrides the SQLSTATE class prefixes a migration failure may attribute (default 22, 23, 42).
# A missing config logs and uses the defaults; an undefined zf_config_file or an unreadable config fails loud.
deploy_culprit_pack_value() {
  local file
  declare -F zf_config_file >/dev/null || { echo "deploy-culprit: zf_config_file is undefined; source lib.sh first" >&2; return 1; }
  if ! file="$(zf_config_file state/deploy-culprit.json)"; then
    echo "deploy-culprit: no state/deploy-culprit.json in target, pack or engine; using default values" >&2
    file=/dev/null
  fi
  jq -r -n --slurpfile pack "$file" "(\$pack[0] // {}) | $1" || { echo "deploy-culprit: cannot read or parse $file" >&2; return 1; }
}
# shellcheck disable=SC2153 # REPO is set by lib.sh before this file is sourced.
deploy_culprit() {
  local repo="$1" range="$2" kind="$3" detail="$4" path="" image=""
  local sha subject changed commits owner="" culprit="" matches=0 classes cls allowed
  case "$kind" in
    migration)
      # Missing credentials and SQL privilege/connection failures describe
      # the host role, not the SQL author's product behavior.
      [[ "$detail" != *MIGRATION_DATABASE_URL* ]] || return 1
      [[ "$detail" != *code=42501* && "$detail" != *SQLSTATE\ 42501* ]] || return 1
      [[ "$detail" =~ stage=([A-Za-z0-9_-]+)-[0-9]+[[:space:]]code=([A-Za-z0-9_-]+) ]] || return 1
      # Allow-list: an unlisted code (57P01, 40001, ECONNRESET...) is not attributable, so it blocks and notifies.
      classes="$(deploy_culprit_pack_value '.attributable_sqlstate_classes // ["22","23","42"] | .[]')" || return 1
      allowed=0
      while IFS= read -r cls; do
        if [[ -n "$cls" && "${BASH_REMATCH[2]}" == "$cls"* ]]; then allowed=1; fi
      done <<< "$classes"
      [ "$allowed" -eq 1 ] || return 1
      path="$(deploy_culprit_pack_value '.migration_path // "migrations/%s.sql"')" || return 1
      path="${path//%s/${BASH_REMATCH[1]}}"
      ;;
    service) image="$detail" ;;
    *) return 1 ;;
  esac
  commits="$(git -C "$repo" log --first-parent --format='%H%x09%s' --reverse "$range")" || return 1
  while IFS=$'\t' read -r sha subject; do
    [ -n "$sha" ] || continue
    if [ -n "$path" ]; then
      changed="$(git -C "$repo" diff --name-only "$sha^1" "$sha" -- "$path")" || return 1
      [ "$changed" = "$path" ] || continue
    else
      changed="$(cd "$repo" && node "$repo/scripts/release/changed-images.mjs" "$sha^" "$sha")" || return 1
      grep -Fxq "$image" <<< "$changed" || continue
    fi
    [[ "$subject" =~ ^fix\(\#([0-9]+)\): ]] || return 1
    owner="${BASH_REMATCH[1]}"
    culprit="$sha"
    matches=$((matches + 1))
  done <<< "$commits"
  [ "$matches" -eq 1 ] || return 1
  printf '%s %s\n' "$owner" "$culprit"
}

# Return the only service named by a single readback failure. Generic Compose,
# registry and proxy failures remain unattributed.
deploy_failed_service() {
  local log="$1" svc container found="" count=0
  [ "$(grep -c '^readback:' <<< "$log" || true)" -eq 1 ] || return 1
  [[ "$log" != *'docker inspect failed'* && "$log" != *'docker image inspect failed'* ]] || return 1
  for svc in "${SERVICES[@]}"; do
    container="$(container_for "$svc")"
    if [[ "$log" == *"readback: $container "* ]] || [[ "$log" == *"readback: docker inspect failed for $container"* ]]; then
      found="$svc"
      count=$((count + 1))
    fi
  done
  [ "$count" -eq 1 ] || return 1
  printf '%s\n' "$found"
}

# Acceptance-regression attribution (spec #4355 f3): a batch acceptance names
# the regressed catalog feature IDs; exactly one cohort ticket may own them.
# feature_map lines are "issue<TAB>merge-sha<TAB>comma,ids" (run-release.sh's
# release_batch_feature_map). Prints "issue commit" like deploy_culprit, or
# refuses when zero or several tickets own the regressed features.
deploy_acceptance_culprit() {
  local feature_map="$1" regressions="$2"
  local line issue merge_sha ids f owner="" culprit=""
  local -A regressed=() owners=()
  while IFS= read -r f; do
    [[ "$f" =~ ^[A-Za-z0-9._-]+$ ]] && regressed["$f"]=1
  done < <(sed -n 's/^ACCEPTANCE REGRESSION \([^:]*\):.*/\1/p' <<< "$regressions")
  [ "${#regressed[@]}" -gt 0 ] || return 1
  while IFS=$'\t' read -r issue merge_sha ids; do
    [[ "$issue" =~ ^[0-9]+$ ]] || continue
    [[ "$merge_sha" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || continue
    local IFS=','
    for f in $ids; do
      [ -n "${regressed[$f]:-}" ] || continue
      owners["$issue"]=1
      owner="$issue" culprit="$merge_sha"
    done
  done <<< "$feature_map"
  [ "${#owners[@]}" -eq 1 ] || return 1
  printf '%s %s\n' "$owner" "$culprit"
}

deploy_failure_class() {
  local kind="$1" detail="$2"
  if [[ "$detail" == *MIGRATION_DATABASE_URL* || "$detail" == *code=42501* || "$detail" == *SQLSTATE\ 42501* || "$detail" == *'docker inspect failed'* || "$detail" == *'docker image inspect failed'* || "$detail" == *'pg_dump'* || "$detail" == *'docker compose up'* ]]; then
    echo infrastructure
    return 0
  fi
  local signature
  while IFS= read -r signature; do
    [[ -n "$signature" && "$detail" == *"$signature"* ]] && { echo infrastructure; return 0; }
  done < <(deploy_culprit_pack_value '.infrastructure_signatures[]?')
  echo ambiguous
}

deploy_supervisor_notice() {
  local detail="${1//$'\n'/ }"
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] deploy-culprit supervisor notice: $detail" >&2
  else
    supervisor_inbox_append deploy-culprit "$detail" || return 1
  fi
}

# Prepare a normal product revert PR from a throwaway worktree. `kind` is
# `deploy` (the release rollback), `main` (the Postsubmit bisect) or `eval`
# (an eval-gate regression; `failed` is the reviewed head the gate ran). Never
# mutate the live pipeline checkout. The merge sweeper adds the exact revert
# trailer to its squash message after required PR checks pass.
open_deploy_revert_pr() {
  local issue="$1" culprit="$2" failed="$3" kind="${4:-deploy}" red_run_id="${5:-}"
  local wt branch body url parents result=0 existing_pr reused_branch=0 title
  [ "$DRY_RUN" != 1 ] || return 1
  [[ "$issue" =~ ^[1-9][0-9]*$ && "$culprit" =~ ^[0-9a-f]{40}$ ]] || return 1
  case "$kind" in deploy|main|eval) ;; *) return 64 ;; esac
  branch="agent/revert-$kind-$issue-${culprit:0:12}"
  existing_pr="$(gh pr list --repo "$REPO" --head "$branch" --state open --json number \
    -q '.[0].number // empty' 2>/dev/null)" || existing_pr=""
  if [[ "$existing_pr" =~ ^[1-9][0-9]*$ ]]; then
    printf 'https://github.com/%s/pull/%s\n' "$REPO" "$existing_pr"
    return 0
  fi
  wt="$(mktemp -d "$AGENT_HOME/$kind-revert.XXXXXX")" || return 1
  body="$(mktemp "$AGENT_HOME/$kind-revert-body.XXXXXX")" || { rmdir "$wt"; return 1; }
  rmdir "$wt"
  case "$kind" in
    deploy)
      title="Revert fix(#$issue) after failed production deploy"
      cat > "$body" <<EOF
Automated revert after production release $failed failed verification for this change.

This reverts commit $culprit.

Issue #$issue returns to implementation. Other merged issues remain queued for release.
EOF
      ;;
    main)
      title="Revert fix(#$issue) after red main Postsubmit"
      cat > "$body" <<EOF
Automated revert after main's Postsubmit went red and the bisect named this commit.

main Postsubmit run $red_run_id failed at $failed; the same SHA rerun once stayed
red (not flaky); the bisect over the window since the last green Postsubmit
named $culprit, whose subject carries fix(#$issue).

This reverts commit $culprit.

Issue #$issue returns to implementation with the bisect evidence on its
timeline. Other merged issues remain queued for release.
EOF
      ;;
    eval)
      title="Revert fix(#$issue) after eval regression"
      cat > "$body" <<EOF
Automated revert after the eval gate reported a pass-to-fail regression for this change.

The eval gate for reviewed head $failed regressed against the accepted baseline.
Evals never gate a merge; the delivered change is reverted here instead.

This reverts commit $culprit.

Issue #$issue is escalated to the supervisor with the eval evidence on its timeline.
EOF
      ;;
  esac
  git -C "$REPO_DIR" worktree add -q --detach "$wt" origin/main || result=1
  if [ "$result" -eq 0 ]; then
    # Reuse a branch left by an interrupted PR-create call. The exact revert
    # trailer prevents an unrelated same-name branch from entering the lane.
    if git -C "$wt" fetch -q origin "refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null; then
      if git -C "$wt" log -1 --format=%B "origin/$branch" | grep -Fxq "This reverts commit $culprit."; then
        git -C "$wt" switch -q -C "$branch" "origin/$branch" || result=1
        [ "$result" -ne 0 ] || reused_branch=1
      else
        result=1
      fi
    else
      git -C "$wt" switch -q -c "$branch" || result=1
    fi
  fi
  if [ "$result" -eq 0 ] && [ "$reused_branch" -eq 0 ]; then
    read -r -a parents <<< "$(git -C "$wt" rev-list --parents -n 1 "$culprit")"
    if [ "${#parents[@]}" -eq 3 ]; then
      git -C "$wt" -c user.name='the product Agent' -c user.email='zenoforge-agent@users.noreply.github.com' revert --no-edit -m 1 "$culprit" || result=1
    elif [ "${#parents[@]}" -eq 2 ]; then
      git -C "$wt" -c user.name='the product Agent' -c user.email='zenoforge-agent@users.noreply.github.com' revert --no-edit "$culprit" || result=1
    else
      result=1
    fi
  fi
  if [ "$result" -eq 0 ]; then
    guarded_write git -C "$wt" push origin "HEAD:refs/heads/$branch" || result=1
  fi
  if [ "$result" -eq 0 ]; then
    url="$(guarded_write gh pr create --repo "$REPO" --base main --head "$branch" \
      --title "$title" --body-file "$body")" || result=1
    [ -n "${url:-}" ] || result=1
  fi
  git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1 || true
  rm -f "$body"
  [ "$result" -eq 0 ] || return 1
  printf '%s\n' "$url"
}

# Direct-main pipeline landings use the same exact git-revert trailer as the PR
# path, but publish with main's fast-forward compare-and-swap. A concurrent
# landing is fetched and retried; a revert conflict stays manual.
open_direct_main_revert() {
  local issue="$1" culprit="$2" red_sha="$3" run_id="$4"
  local attempt base wt revert_sha status message
  local max_attempts="${ZF_MAIN_RED_DIRECT_REVERT_ATTEMPTS:-3}"
  [ "$DRY_RUN" != 1 ] || return 1
  [[ "$issue" =~ ^[1-9][0-9]*$ && "$culprit" =~ ^[0-9a-f]{40}$ \
    && "$red_sha" =~ ^[0-9a-f]{40}$ && "$run_id" =~ ^[1-9][0-9]*$ \
    && "$max_attempts" =~ ^[1-9][0-9]*$ ]] || return 2

  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    git_fetch_bounded "$REPO_DIR" main >/dev/null 2>&1 || return 1
    base="$(git -C "$REPO_DIR" rev-parse --verify 'origin/main^{commit}')" || return 1
    if ! git -C "$REPO_DIR" merge-base --is-ancestor "$culprit" "$base" 2>/dev/null; then
      echo "main-red-bisect: direct revert refused; culprit $culprit is no longer on main" >&2
      return 2
    fi
    revert_sha="$(git -C "$REPO_DIR" log origin/main --format='%H' --fixed-strings \
      --grep="This reverts commit $culprit." | head -n 1)"
    if [[ "$revert_sha" =~ ^[0-9a-f]{40}$ ]]; then
      printf '%s\n' "$revert_sha"
      return 0
    fi

    wt="$(mktemp -d "$AGENT_HOME/main-red-direct-revert.XXXXXX")" || return 1
    rmdir "$wt" || return 1
    if ! git -C "$REPO_DIR" worktree add -q --detach "$wt" "$base"; then
      rm -rf -- "$wt"
      return 1
    fi
    local -a parents=()
    read -r -a parents <<< "$(git -C "$wt" rev-list --parents -n 1 "$culprit")"
    if [ "${#parents[@]}" -eq 3 ]; then
      if ! git -C "$wt" -c user.name='the product Agent' -c user.email='zenoforge-agent@users.noreply.github.com' \
          revert --no-edit -m 1 "$culprit" >/dev/null 2>&1; then
        git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1 || true
        echo "main-red-bisect: direct revert conflict for culprit=$culprit issue=#$issue; leaving it for arbitration" >&2
        return 2
      fi
    elif [ "${#parents[@]}" -eq 2 ]; then
      if ! git -C "$wt" -c user.name='the product Agent' -c user.email='zenoforge-agent@users.noreply.github.com' \
          revert --no-edit "$culprit" >/dev/null 2>&1; then
        git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1 || true
        echo "main-red-bisect: direct revert conflict for culprit=$culprit issue=#$issue; leaving it for arbitration" >&2
        return 2
      fi
    else
      git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1 || true
      echo "main-red-bisect: direct revert refused unsupported parent count for culprit=$culprit; leaving it for arbitration" >&2
      return 2
    fi
    if ! git -C "$wt" -c user.name='the product Agent' -c user.email='zenoforge-agent@users.noreply.github.com' \
        commit --amend --no-edit --trailer "Refs: #$issue" --trailer "Pipeline-Suite-Run: $run_id" >/dev/null; then
      git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1 || true
      return 1
    fi
    message="$(git -C "$wt" show -s --format=%B HEAD)" || message=""
    if ! grep -Fxq "This reverts commit $culprit." <<< "$message"; then
      git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1 || true
      return 1
    fi
    revert_sha="$(git -C "$wt" rev-parse HEAD)" || revert_sha=""
    if [[ ! "$revert_sha" =~ ^[0-9a-f]{40}$ ]]; then
      git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1 || true
      return 1
    fi
    if guarded_write git -C "$wt" push origin HEAD:refs/heads/main >/dev/null 2>&1; then
      git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1 || true
      echo "main-red-bisect: direct revert landed issue=#$issue culprit=$culprit revert=$revert_sha red=$red_sha run=$run_id" >&2
      printf '%s\n' "$revert_sha"
      return 0
    else
      status=$?
    fi
    git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1 || true
    if ((attempt < max_attempts)); then
      echo "main-red-bisect: main advanced or push failed during direct revert attempt=$attempt/$max_attempts exit=$status; retrying from its current tip" >&2
    fi
  done
  echo "main-red-bisect: direct revert did not land after $max_attempts compare-and-swap attempts for culprit=$culprit" >&2
  return 1
}

open_main_red_test_file_incident() {
  local test_file="$1" first_sha="$2" run_id="$3" repo="$REPO" engine_dir upsert body class title status
  [ "${DRY_RUN:-0}" != 1 ] || return 1
  main_red_test_file_path_valid "$test_file" || return 64
  [[ "$first_sha" =~ ^[0-9a-f]{40}$ && "$run_id" =~ ^[1-9][0-9]*$ \
    && "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 64
  engine_dir="${ZF_ENGINE_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)}"
  upsert="$engine_dir/pipeline-issue-upsert.sh"
  [[ -r "$upsert" ]] || return 1
  class="main-red-streak-$(printf '%s\n%s' "$test_file" "$run_id" | shasum -a 256 | cut -c1-40)"
  title="Main stays green: $test_file failed in three consecutive engine-tests runs"
  body="$(mktemp "${TMPDIR:-/tmp}/main-red-streak.XXXXXX")" || return 1
  if ! {
    printf 'The same test file failed in three consecutive `engine-tests` runs on `main`.\n\n'
    printf 'Failing test file: `%s`\nFirst red SHA: `%s`\nFirst red run: https://github.com/%s/actions/runs/%s\n' \
      "$test_file" "$first_sha" "$repo" "$run_id"
  } > "$body"; then
    rm -- "$body"
    return 1
  fi
  if ZF_ROADMAP_ISSUE_CREATE_BEST_EFFORT_PLACEMENT=1 ZF_GH_REPO="$repo" ZF_REPO="$repo" \
      ZF_REPO_DIR="$REPO_DIR" ZF_ENGINE_DIR="$engine_dir" \
      bash "$upsert" --class "$class" --title "$title" --body-file "$body" \
        --lane pipeline-system --label incident --repo "$repo"; then
    status=0
  else
    status=$?
  fi
  rm -- "$body"
  return "$status"
}

main_red_test_file_path_valid() {
  [[ "$1" =~ ^engine/[A-Za-z0-9._/-]+\.test\.(sh|mjs|js|ts)$ ]] || return 1
  case "/$1/" in */../*) return 1 ;; esac
}

main_red_test_files_from_log() {
  sed -nE 's/.*[[:space:]]FAIL (engine\/[A-Za-z0-9._/-]+\.test\.(sh|mjs|js|ts)) rc=[0-9]+.*/\1/p' <<< "$1" | sort -u
}

main_red_test_file_streak_state_write() {
  local path="$MAIN_RED_DIR/test-file-streaks.json" tmp
  mkdir -p -- "$MAIN_RED_DIR" || return 1
  tmp="$path.tmp.$$"
  printf '%s\n' "$1" > "$tmp" && mv -- "$tmp" "$path"
}

open_main_red_test_file_streak_sweep() {
  local runs recent state_file state state_runs active next_active cached run_json run_id attempt sha log files_json
  local first_red_run latest_red_run first_run_id first_sha latest_run_id latest_sha file entry new_state open_prs_json='' holder claim_status
  local -a recent_runs=() run_files=() common_files=()
  local -A common=() observed=()
  runs="$(ci_main_completed_push_runs engine-tests.yml)" || {
    echo "main-red-bisect: could not read engine-tests runs for test-file streak" >&2
    return 0
  }
  recent="$(jq -ce '
    [.workflow_runs[]? | select(.status == "completed" and (.conclusion == "success" or .conclusion == "failure"))]
    | sort_by([.created_at // "", (.id | tonumber? // 0), (.run_attempt | tonumber? // 0)])
    | reverse | .[:3]
  ' <<< "$runs" 2>/dev/null)" || return 0
  if jq -e 'any(.[]; .conclusion == "success")' <<< "$recent" >/dev/null 2>&1; then
    main_red_test_file_streak_state_write '{"version":1,"active":{},"runs":{}}' || \
      echo "main-red-bisect: could not clear test-file streak state" >&2
    return 0
  fi
  jq -e 'length == 3 and all(.[]; .conclusion == "failure")' <<< "$recent" >/dev/null 2>&1 || return 0
  state_file="$MAIN_RED_DIR/test-file-streaks.json"
  if [[ -r "$state_file" ]]; then
    state="$(jq -ce '
      select(type == "object" and .version == 1 and (.active | type == "object") and (.runs | type == "object")
        and all(.active | to_entries[];
          (.key | test("^engine/[A-Za-z0-9._/-]+[.]test[.](sh|mjs|js|ts)$"))
          and (.value.first_run_id | type == "string" and test("^[1-9][0-9]*$"))
          and (.value.first_sha | type == "string" and test("^[0-9a-f]{40}$"))
          and (.value.last_run_id | type == "string" and test("^[1-9][0-9]*$")))
        and all(.runs | to_entries[];
          (.key | test("^[1-9][0-9]*$"))
          and (.value.sha | type == "string" and test("^[0-9a-f]{40}$"))
          and (.value.attempt | type == "number" and . >= 1 and floor == .)
          and (.value.files | type == "array" and all(.[]; type == "string")))
      )
    ' "$state_file" 2>/dev/null)" || {
      echo "main-red-bisect: invalid test-file streak state; incident scan deferred" >&2
      return 0
    }
  else
    state='{"version":1,"active":{},"runs":{}}'
  fi
  active="$(jq -c '.active' <<< "$state")"
  mapfile -t recent_runs < <(jq -c '.[]' <<< "$recent")
  first_red_run="$(jq -c 'sort_by([.created_at // "", (.id | tonumber? // 0), (.run_attempt | tonumber? // 0)]) | .[0]' <<< "$recent")" || return 0
  latest_red_run="$(jq -c 'sort_by([.created_at // "", (.id | tonumber? // 0), (.run_attempt | tonumber? // 0)]) | .[-1]' <<< "$recent")" || return 0
  first_run_id="$(jq -r '.id // empty' <<< "$first_red_run")"
  first_sha="$(jq -r '.head_sha // empty' <<< "$first_red_run")"
  latest_run_id="$(jq -r '.id // empty' <<< "$latest_red_run")"
  latest_sha="$(jq -r '.head_sha // empty' <<< "$latest_red_run")"
  [[ "$first_run_id" =~ ^[1-9][0-9]*$ && "$latest_run_id" =~ ^[1-9][0-9]*$ \
    && "$first_sha" =~ ^[0-9a-f]{40}$ && "$latest_sha" =~ ^[0-9a-f]{40}$ ]] || return 0
  next_active='{}'
  state_runs='{}'
  for run_json in "${recent_runs[@]}"; do
    run_id="$(jq -r '.id // empty' <<< "$run_json")"
    attempt="$(jq -r '.run_attempt // 1' <<< "$run_json")"
    sha="$(jq -r '.head_sha // empty' <<< "$run_json")"
    [[ "$run_id" =~ ^[1-9][0-9]*$ && "$attempt" =~ ^[1-9][0-9]*$ \
      && "$sha" =~ ^[0-9a-f]{40}$ ]] || return 0
    cached="$(jq -c --arg id "$run_id" '.[$id] // empty' <<< "$(jq -c '.runs' <<< "$state")")"
    if [[ -n "$cached" ]] && jq -e --arg sha "$sha" --argjson attempt "$attempt" \
        '.sha == $sha and .attempt == $attempt' <<< "$cached" >/dev/null 2>&1; then
      files_json="$(jq -c '.files' <<< "$cached")"
    else
      if ! log="$(gh_timeout -k 1 8 run view "$run_id" --repo "$REPO" --attempt "$attempt" --log-failed 2>/dev/null)"; then
        echo "main-red-bisect: could not read engine-tests run $run_id log; streak scan retries next tick" >&2
        return 0
      fi
      mapfile -t run_files < <(main_red_test_files_from_log "$log")
      files_json="$(printf '%s\n' "${run_files[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')"
    fi
    jq -e 'type == "array" and all(.[]; type == "string")' <<< "$files_json" >/dev/null 2>&1 || return 0
    mapfile -t run_files < <(jq -r '.[]' <<< "$files_json")
    observed=()
    for file in "${run_files[@]}"; do
      main_red_test_file_path_valid "$file" || continue
      observed["$file"]=1
    done
    if [[ "$run_id" == "$(jq -r '.id' <<< "${recent_runs[0]}")" ]]; then
      for file in "${!observed[@]}"; do common["$file"]=1; done
    else
      for file in "${!common[@]}"; do
        [[ -n "${observed[$file]:-}" ]] || unset "common[$file]"
      done
    fi
    state_runs="$(jq -c --arg id "$run_id" --arg sha "$sha" --argjson attempt "$attempt" \
      --argjson files "$files_json" '. + {($id):{sha:$sha,attempt:$attempt,files:$files}}' <<< "$state_runs")" || return 0
  done
  mapfile -t common_files < <(printf '%s\n' "${!common[@]}" | LC_ALL=C sort)
  for file in "${common_files[@]}"; do
    [[ -n "$file" ]] || continue
    entry="$(jq -c --arg file "$file" '.[$file] // empty' <<< "$active")"
    if [[ -n "$entry" ]]; then
      entry="$(jq -c --arg run "$latest_run_id" '. + {last_run_id:$run}' <<< "$entry")" || return 0
    else
      if holder="$(main_red_revert_claim_holder "$first_sha" "$latest_sha")"; then
        echo "main-red-bisect: test-file streak incident deferred for $file; main-red claim by $holder" >&2
        continue
      else
        claim_status=$?
        ((claim_status == 1)) || { echo "main-red-bisect: could not read main-red claim file; test-file streak incident deferred" >&2; continue; }
      fi
      if [[ -z "$open_prs_json" ]]; then
        open_prs_json="$(gh_timeout -k 1 8 pr list --repo "$REPO" --state open --json number,files --limit 1000 2>/dev/null || echo unreadable)"
        if [[ "$open_prs_json" != unreadable ]] && ! jq -e 'type == "array" and all(.[]; .files | type == "array")' <<< "$open_prs_json" >/dev/null 2>&1; then open_prs_json=unreadable; fi
      fi
      [[ "$open_prs_json" != unreadable ]] || { echo "main-red-bisect: could not check open PR files; test-file streak incident deferred" >&2; continue; }
      jq -e --arg file "$file" 'any(.[]; any(.files[]; .path == $file))' <<< "$open_prs_json" >/dev/null 2>&1 && { echo "main-red-bisect: test-file streak incident deferred for $file; open PR changes the file" >&2; continue; }
      if open_main_red_test_file_incident "$file" "$first_sha" "$first_run_id"; then
        entry="$(jq -cn --arg first_run "$first_run_id" --arg first_sha "$first_sha" \
          --arg last_run "$latest_run_id" '{first_run_id:$first_run,first_sha:$first_sha,last_run_id:$last_run}')"
      else
        echo "main-red-bisect: test-file streak incident failed for $file; filing retries next tick" >&2
        continue
      fi
    fi
    next_active="$(jq -c --arg file "$file" --slurpfile entry <(printf '%s\n' "$entry") '. + {($file):$entry[0]}' <<< "$next_active")" || return 0
  done
  new_state="$(jq -cn --slurpfile active <(printf '%s\n' "$next_active") --argjson runs "$state_runs" \
    '{version:1,active:$active[0],runs:$runs}')" || return 0
  main_red_test_file_streak_state_write "$new_state" || \
    echo "main-red-bisect: could not persist test-file streak state" >&2
}
