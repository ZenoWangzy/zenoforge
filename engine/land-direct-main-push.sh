land_direct_main_revalidate_rebased_head() {
  local status
  if preflight; then :; else
    status=$?
    return "$status"
  fi
  if ! merge_result_node_check "$repo_root" "$tested_base" "$(git rev-parse HEAD)"; then
    echo 'land-direct-main: refusing push because merge result Node syntax check failed after rebasing onto newer main' >&2
    return 1
  fi
}

land_direct_main_push() {
  while :; do
    if ! land_git_fetch_main; then
      echo "land-direct-main: could not fetch origin/main before push" >&2
      exit 1
    fi
    main_after_fetch="$(git rev-parse origin/main)"
    if [[ "$main_after_fetch" != "$tested_base" ]]; then
      if land_main_rebase_after_advance "$main_after_fetch"; then :; else
        result=$?
        exit "$result"
      fi
      land_direct_main_revalidate_rebased_head || exit $?
    else
      printf 'land-direct-main: verified-base fast path base=%s head=%s\n' "$tested_base" "$(git rev-parse HEAD)" >&2
    fi

    case "$preflight_lane" in
      development-system-direct-main|documentation-direct-main) ;;
      *)
        echo 'land-direct-main: preflight did not select a direct-main flow; paths outside the pipeline/docs lane go through a PR' >&2
        exit 2
        ;;
    esac
    if ! ci_running_test_referenced_change "$tested_base..HEAD" "$preflight_lane"; then
      echo 'land-direct-main: preflight did not select a direct-main flow; paths outside the pipeline/docs lane go through a PR' >&2
      exit 2
    fi
    base_before_push="$tested_base"
    candidate_head="$(git rev-parse HEAD)"
    land_prompt_byte_budget_check "$repo_root" "$tested_base" "$candidate_head" '' "${self%/*}" && land_engine_pin_preflight "$tested_base" "$candidate_head" || exit $?
    land_register_post_push_range "$base_before_push" "$candidate_head" && land_coord_lane_assert || exit $?
    if land_git_transport_retry land_git_network push origin HEAD:main; then
      echo "land-direct-main: pushed $branch to main"
      land_phase pushed
      printf 'land-direct-main: verification-summary retry_count=%s\n' "$land_retry_count" >&2
      if [[ -z "${ZF_LAND_RESULT_DIR:-}" ]]; then
        if ! bash "$land_script_dir/land-queue.sh" direct-landed \
            "$direct_landing_ticket" "$base_before_push" "$candidate_head"; then
          echo "land-direct-main: direct landed range remains pending recovery ticket=$direct_landing_ticket" >&2
          exit 1
        fi
      fi
      break
    else
      push_status=$?
    fi
    if [[ "$push_status" == 124 || "$push_status" == 137 ]]; then
      exit 1
    fi

    if ! land_git_fetch_main; then
      echo "land-direct-main: could not fetch origin/main after push failed" >&2
      exit 1
    fi
    main_after_fetch="$(git rev-parse origin/main)"
    if git merge-base --is-ancestor HEAD "$main_after_fetch"; then
      echo "land-direct-main: origin/main contains HEAD; push acknowledgment was lost"
      if [[ -z "${ZF_LAND_RESULT_DIR:-}" ]]; then
        candidate_head="$(git rev-parse HEAD)"
        bash "$land_script_dir/land-queue.sh" direct-landed \
          "$direct_landing_ticket" "$base_before_push" "$candidate_head"
      fi
      break
    fi
    if [[ "$main_after_fetch" == "$tested_base" ]]; then
      echo "land-direct-main: push failed and origin/main did not advance" >&2
      exit 1
    fi
    if land_main_rebase_after_advance "$main_after_fetch"; then :; else
      result=$?
      exit "$result"
    fi
    land_direct_main_revalidate_rebased_head || exit $?
  done

  DRY_RUN=0 supervisor_inbox_append landing \
    "ticket=${direct_landing_ticket:-unknown} branch=$branch lane=direct-main subject=\"$(git log -1 --format=%s)\"" \
    || echo "land-direct-main: failed to record landing event in supervisor inbox" >&2
  land_coord_lane_release || exit 3
  echo "land-direct-main: landed range recorded ${base_before_push:0:12}..${candidate_head:0:12}"
  install_landed_host_artifacts "$base_before_push" \
    || echo "land-direct-main: host artifact install incomplete; the landing stands and the supervisor inbox names what to rerun" >&2
  live_checkout="${AGENT_HOME:-$HOME/.zenoforge}/checkout"
  if [[ -d "$live_checkout/.git" || -f "$live_checkout/.git" ]] \
    && [[ -z "$(git -C "$live_checkout" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
    live_old_head="$(git -C "$live_checkout" rev-parse HEAD 2>/dev/null || true)"
    if [[ -n "$live_old_head" ]] && (cd -- "$live_checkout" && land_git_network fetch -q origin main) \
      && git -C "$live_checkout" merge -q --ff-only origin/main; then
      live_new_head="$(git -C "$live_checkout" rev-parse HEAD)"
      echo "land-direct-main: live checkout fast-forwarded to origin/main" >&2
      host_daemon_check="$(zf_host_ops_file scripts/agent/check-host-daemons.py "${ZF_ENGINE_LIVE:-$live_checkout/engine}/check-host-daemons.py")"
      if [[ -f "$host_daemon_check" ]] && ! python3 -B \
        "$host_daemon_check" "$live_checkout" --sync "$live_old_head" "$live_new_head"; then
        supervisor_inbox_append_once "host-daemon-sync-failed:$live_new_head" \
          "host-daemon-sync-failed main=$live_new_head; run check-host-daemons.py against live checkout and restart affected units" || true
      fi
      if ! sync_model_policy_default_after_fast_forward \
        "$live_checkout" "${AGENT_HOME:-$HOME/.zenoforge}" "$live_old_head" "$live_new_head"; then
        echo "land-direct-main: live policy sync failed; supervisor inbox has the reason" >&2
      fi
    else
      echo "land-direct-main: live checkout not fast-forwarded (dirty or diverged); the next tick retries" >&2
    fi
  else
    echo "land-direct-main: live checkout not fast-forwarded (dirty or diverged); the next tick retries" >&2
  fi
  main_sha="$(git rev-parse HEAD)"
  dispatch_status=0
  if syntax_only_landing "$base_before_push" "$candidate_head"; then
    echo 'land-direct-main: non-product config landing; post-land Pipeline suites skipped (2026-10-31 ruling)'
  elif dispatch_pipeline_suites_after_landing "$main_sha" "$base_before_push"; then :; else dispatch_status=$?; fi
  if landed_range_changes_postsubmit_input "$base_before_push" "$candidate_head"; then
    if revalidate_missing_postsubmit "$main_sha"; then :; else
      postsubmit_status=$?
      echo "land-direct-main: Postsubmit revalidation request failed for landed range ${base_before_push:0:12}..${candidate_head:0:12} exit=$postsubmit_status; landing remains successful" >&2
    fi
  fi
  if ((dispatch_status != 0)); then exit "$dispatch_status"; fi
}

land_direct_main_push
