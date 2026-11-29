#!/usr/bin/env bash
set -euo pipefail
source "$SIM_HARNESS_DIR/lib.sh"

sim_claim_ref() { printf 'refs/claims/%s\n' "$1"; }

sim_ref_oid() {
  local output
  output="$(git -C "$SIM_HOST_REPO" ls-remote --refs origin "$1")"
  awk 'NR == 1 { print $1 }' <<< "$output"
}

sim_read_ref() {
  local oid
  git -C "$SIM_HOST_REPO" fetch --quiet origin "$1" >/dev/null 2>&1
  oid="$(git -C "$SIM_HOST_REPO" rev-parse --verify FETCH_HEAD)"
  git -C "$SIM_HOST_REPO" cat-file blob "$oid"
}

sim_write_ref() {
  local ref="$1" expected="$2" payload="$3" blob
  blob="$(printf '%s\n' "$payload" | git -C "$SIM_HOST_REPO" hash-object -w --stdin)"
  git -C "$SIM_HOST_REPO" push --quiet --force-with-lease="$ref:$expected" origin "$blob:$ref"
}

sim_dispatch_log() {
  exec 9>>"$SIM_WORLD/dispatch.log"
  flock -x 9
  printf '%s\t%s\t%s\n' "$1" "$2" "$SIM_HOST_ID" >&9
}

sim_race_barrier() {
  [[ -n ${SIM_RACE_DIR:-} ]] || return 0
  mkdir -p -- "$SIM_RACE_DIR"
  : > "$SIM_RACE_DIR/$SIM_HOST_ID.ready"
  local attempt
  for ((attempt = 0; attempt < 1000; attempt++)); do
    [[ -e $SIM_RACE_DIR/go ]] && return 0
    sleep 0.01
  done
  echo "race barrier timed out for $SIM_HOST_ID" >&2
  return 1
}

sim_claim_payload() {
  jq -cn --arg ticket "$1" --arg stage "$2" --arg owner "$SIM_HOST_ID" \
    --argjson generation "$3" --argjson expires_at "$4" \
    '{ticket:$ticket,stage:$stage,owner:$owner,generation:$generation,expires_at:$expires_at}'
}

sim_dispatch() {
  local ticket="$1" stage="$2" ref oid payload
  ref="$(sim_claim_ref "$ticket")"
  oid="$(sim_ref_oid "$ref")"
  if [[ -n $oid ]]; then
    printf '%s already claimed\n' "$ticket"
    return 0
  fi
  sim_race_barrier
  payload="$(sim_claim_payload "$ticket" "$stage" 1 "$(($(sim_now) + SIM_LEASE_S))")"
  if sim_write_ref "$ref" '' "$payload" 2>"$SIM_HOST_DIR/push.err"; then
    sim_dispatch_log "$ticket" "$stage"
    printf '%s dispatched by %s\n' "$ticket" "$SIM_HOST_ID"
    return 0
  fi
  payload="$(sim_read_ref "$ref")"
  [[ $(jq -r '.owner' <<< "$payload") != "$SIM_HOST_ID" ]] || {
    cat "$SIM_HOST_DIR/push.err" >&2
    return 1
  }
  printf '%s lost race to %s\n' "$ticket" "$(jq -r '.owner' <<< "$payload")"
}

sim_hold_claim() {
  local ticket="$1" stage="$2" ref payload
  ref="$(sim_claim_ref "$ticket")"
  [[ -z $(sim_ref_oid "$ref") ]] || { echo "$ticket already has a claim" >&2; return 1; }
  payload="$(sim_claim_payload "$ticket" "$stage" 1 "$(($(sim_now) + SIM_LEASE_S))")"
  sim_write_ref "$ref" '' "$payload"
  : "${SIM_HOLD_READY:?hold requires SIM_HOLD_READY}"
  : "${SIM_HOLD_RELEASE:?hold requires SIM_HOLD_RELEASE}"
  # The ready file carries this worker's pid: sim_as runs the command as `( exec ... )`, so the caller's $!
  # is only a wrapper shell and killing it leaves this process looping (11-21: one held a batch slot 18 h).
  printf '%s\n' "$$" > "$SIM_HOLD_READY"
  while [[ ! -e $SIM_HOLD_RELEASE ]]; do
    if [[ ! -d ${SIM_HOLD_RELEASE%/*} ]] || (( SECONDS > 60 )); then
      echo "hold for $ticket gave up waiting for $SIM_HOLD_RELEASE" >&2
      return 1
    fi
    sleep 0.02
  done
}

sim_takeover() {
  local ticket="$1" stage="$2" ref old_oid payload owner expires now generation updated
  ref="$(sim_claim_ref "$ticket")"
  old_oid="$(sim_ref_oid "$ref")"
  [[ -n $old_oid ]] || { echo "$ticket has no claim to take over" >&2; return 1; }
  payload="$(sim_read_ref "$ref")"
  owner="$(jq -r '.owner' <<< "$payload")"
  expires="$(jq -r '.expires_at' <<< "$payload")"
  now="$(sim_now)"
  [[ $owner != "$SIM_HOST_ID" && $expires =~ ^[0-9]+$ && $now -ge $expires ]] || {
    echo "$ticket claim is not eligible for takeover" >&2
    return 1
  }
  generation="$(jq -r '.generation' <<< "$payload")"
  [[ $generation =~ ^[0-9]+$ ]] || { echo "$ticket claim has invalid generation" >&2; return 1; }
  updated="$(jq -c --arg owner "$SIM_HOST_ID" --argjson generation "$((generation + 1))" \
    --argjson expires_at "$((now + SIM_LEASE_S))" \
    '.owner=$owner | .generation=$generation | .expires_at=$expires_at' <<< "$payload")"
  sim_write_ref "$ref" "$old_oid" "$updated"
  sim_dispatch_log "$ticket" "$stage"
  printf '%s taken over by %s\n' "$ticket" "$SIM_HOST_ID"
}

sim_publish_status() {
  local instance caps payload ref old_oid blob tree commit
  source "$SIM_ENGINE_DIR/coord/status.sh"
  instance="$(<"$SIM_HOST_DIR/instance")"
  caps="${SIM_CAPS_JSON:-}"
  [[ -n "$caps" ]] || caps='{"os":"linux","arch":"sim","wsl":false,"cpus":1,"mem_mb":1,"cli":{}}'
  payload="$(ZF_COORD=on status_record "$SIM_HOST_ID" "$instance" "$(sim_now)" "$caps")"
  ref="refs/status/$SIM_HOST_ID"
  old_oid="$(sim_ref_oid "$ref")"
  blob="$(printf '%s\n' "$payload" | git -C "$SIM_HOST_REPO" hash-object -w --stdin)"
  tree="$(printf '100644 blob %s\tworker.json\n' "$blob" | git -C "$SIM_HOST_REPO" mktree)"
  commit="$(GIT_AUTHOR_NAME=zenoforge-coord GIT_AUTHOR_EMAIL=zenoforge-coord@users.noreply.github.com \
    GIT_COMMITTER_NAME=zenoforge-coord GIT_COMMITTER_EMAIL=zenoforge-coord@users.noreply.github.com \
    git -C "$SIM_HOST_REPO" commit-tree "$tree" -m "status $SIM_HOST_ID")"
  git -C "$SIM_HOST_REPO" push --quiet --force-with-lease="$ref:$old_oid" origin "$commit:$ref"
}

sim_coord_setup() {
  source "$SIM_ENGINE_DIR/config.sh"
  REPO_DIR="$ZF_REPO_DIR"
  GIT_FETCH_TIMEOUT_SEC=60
  source "$SIM_ENGINE_DIR/lib.d/transport.sh"
  coord_source_if_enabled
}

sim_coord_hold() {
  local issue="$1" kind="${2:-feeder}" key owner pid pid_start
  sim_coord_setup
  key="$(coord_issue_key "$issue")"
  owner="$(coord_new_owner)"
  pid="${BASHPID:-$$}"
  pid_start="$(coord_process_start_ticks "$pid")"
  coord_acquire "$key" "$owner" "$kind" "$issue" "sim-$issue" "$kind" "$pid" "$pid_start"
  : "${SIM_HOLD_READY:?coord-hold requires SIM_HOLD_READY}"
  : "${SIM_HOLD_RELEASE:?coord-hold requires SIM_HOLD_RELEASE}"
  printf '%s\n' "$pid" >"$SIM_HOLD_READY"
  while [[ ! -e "$SIM_HOLD_RELEASE" ]]; do
    [[ -d "${SIM_HOLD_RELEASE%/*}" ]] || return 1
    sleep 0.02
  done
  coord_release "$key" "$owner"
}

sim_coord_acquire() {
  local issue="$1" kind="${2:-feeder}" key owner pid pid_start
  sim_coord_setup
  key="$(coord_issue_key "$issue")"
  owner="$(coord_new_owner)"
  pid="${BASHPID:-$$}"
  pid_start="$(coord_process_start_ticks "$pid")"
  coord_acquire "$key" "$owner" "$kind" "$issue" "sim-$issue" "$kind" "$pid" "$pid_start"
  printf '%s\n' "$owner"
}

sim_coord_place() {
  local candidate="$1" stage="$2" provider="${3:-}" tick_id="${4:-}"
  sim_coord_setup
  if [[ -n "${SIM_CAPS_JSON:-}" ]]; then
    coord_caps_json() { printf '%s\n' "$SIM_CAPS_JSON"; }
  fi
  coord_place_candidate "$candidate" "$stage" "$provider" "$tick_id"
}

sim_run_renewd() {
  bash "$SIM_ENGINE_DIR/coord/renewd.sh" --once
}

sim_effect_setup() {
  export AGENT_HOME="$SIM_HOST_DIR" REPO_DIR="$SIM_HOST_REPO" ZF_REPO_DIR="$SIM_HOST_REPO"
  export ZF_ENGINE_DIR="$SIM_ENGINE_DIR" ZF_COORD=on ZF_COORD_LEASE_SECONDS="$SIM_LEASE_S"
  export ZF_COORD_CLOCK_FILE="$SIM_HOST_DIR/coord-clock" REPO=simulation/repo
  printf '%s\n' "$(sim_now)" >"$ZF_COORD_CLOCK_FILE"
  source "$SIM_ENGINE_DIR/coord.sh"
  source "$SIM_ENGINE_DIR/coord-remote.sh"
  source "$SIM_ENGINE_DIR/coord/effects.sh"
  git_fetch_bounded() {
    local repo="$1"
    shift
    git -C "$repo" fetch --quiet origin "$@"
  }
}

sim_run_effect() {
  local claim="$1" effect_key="$2" kind="$3" owner subject
  sim_effect_setup
  subject="${claim#issue-}"
  owner="$(coord_new_owner)"
  coord_acquire "$claim" "$owner" effect "$subject" "effect-$kind" "$kind" || return $?
  export ZF_COORD_KEY="$claim" ZF_COORD_OWNER="$owner" ZF_COORD_RUN=1
  case "$kind" in
    merge) effect_run "$claim" "$effect_key" merge -- gh pr merge 31 --repo "$REPO" ;;
    deploy) effect_run "$claim" "$effect_key" deploy -- gh deploy 7 --repo "$REPO" ;;
    mail) effect_run "$claim" "$effect_key" mail -- gh mail "$effect_key" --repo "$REPO" ;;
    *) return 2 ;;
  esac
}

sim_take_over_effect() {
  local claim="$1" owner subject rc
  sim_effect_setup
  subject="${claim#issue-}"
  owner="$(coord_new_owner)"
  if coord_acquire "$claim" "$owner" effect "$subject" "effect-reconcile-$subject" effect; then
    return 0
  else
    rc=$?
    printf 'effect takeover returned %s\n' "$rc" >&2
    return "$rc"
  fi
}

case "${1:-}" in
  dispatch) shift; sim_dispatch "${1:?ticket required}" "${2:?stage required}" ;;
  hold) shift; sim_hold_claim "${1:?ticket required}" "${2:?stage required}" ;;
  takeover) shift; sim_takeover "${1:?ticket required}" "${2:?stage required}" ;;
  effect) shift; sim_run_effect "$@" ;;
  effect-takeover) shift; sim_take_over_effect "$@" ;;
  status) sim_publish_status ;;
  place) shift; sim_coord_place "${1:?candidate required}" "${2:?stage required}" "${3:-}" "${4:-}" ;;
  coord-hold) shift; sim_coord_hold "${1:?issue required}" "${2:-feeder}" ;;
  coord-acquire) shift; sim_coord_acquire "${1:?issue required}" "${2:-feeder}" ;;
  renewd) sim_run_renewd ;;
  *) echo 'usage: worker.sh {dispatch|hold|takeover|effect|effect-takeover|status|coord-hold|coord-acquire|renewd} [ticket stage]' >&2; exit 2 ;;
esac
