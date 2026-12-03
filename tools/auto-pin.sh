#!/usr/bin/env bash
# Pins the newest zenoforge main commit as soon as main moves (rulings zenoforge-instant-effect-2026-11-05, zenoforge-batch-land-2026-11-08:
# "Pin follows the batch at once"). Commits merged together are pinned once, at main's head: walking them one by one cost ~500 s each.
# Stop by hand: touch "$ZF_AUTO_PIN_HOME/auto-pin.stop"
# Run a copy, not the clone's file: the loop checks out new commits in its clone (see tools/zf-auto-pin.service).
# State and stop file live in ZF_AUTO_PIN_HOME; engine/mac-autopilot/pin-lag.sh (bell) reads auto-pin.last to alert on a stall.
set -u
export ZF_GH_NO_CACHE=1
ZF_AUTO_PIN_HOME=${ZF_AUTO_PIN_HOME:-$HOME/.zenoforge}
AGENT_HOME=${AGENT_HOME:-$HOME/.vecta-agent}
ZF_STATE_HOME=${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}
export ZF_STATE_HOME
C=${ZF_AUTO_PIN_CLONE:-$ZF_AUTO_PIN_HOME/clones/pz-zf-review-verdict-clobber}
transport_path="$(dirname -- "${BASH_SOURCE[0]}")/../engine/lib.d/transport.sh"
[[ -f "$transport_path" ]] || transport_path="$C/engine/lib.d/transport.sh"
source "$transport_path"
cache_helper="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../engine/lib.d" 2>/dev/null && pwd -P)/gh-key-cache.sh"
[[ -f "$cache_helper" ]] || cache_helper="$C/engine/lib.d/gh-key-cache.sh"
source "$cache_helper"
idle=${ZF_AUTO_PIN_IDLE_SECS:-30} retry=${ZF_AUTO_PIN_RETRY_SECS:-60}
state=$ZF_AUTO_PIN_HOME/auto-pin.last; stop=$ZF_AUTO_PIN_HOME/auto-pin.stop
logdir=$ZF_AUTO_PIN_HOME/auto-pin-logs
pin_anchor_finding() {
  local log=$1 last=$2 next=$3 line alerts
  line=$(grep -E -m1 'expected one patch anchor, found [0-9]+$' "$log" 2>/dev/null) || return 0
  alerts=${ZF_ALERTS_FILE:-$AGENT_HOME/logs/head-watch.alerts}
  mkdir -p "$(dirname -- "$alerts")" 2>/dev/null || return 0
  printf '%s PIN-ANCHOR-FIX local sha=%s detail=%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$next" "$line" >> "$alerts"
  return 0
}
pin_timer_finding() {
  local next=$1 log=$2 alerts
  alerts=${ZF_ALERTS_FILE:-$AGENT_HOME/logs/head-watch.alerts}
  mkdir -p "$(dirname -- "$alerts")" 2>/dev/null || return 0
  printf '%s TIMER-CONVERGE-FAILED sha=%s log=%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$next" "$log" >> "$alerts" 2>/dev/null || return 0
  return 0
}
auto_pin_active_sha() {
  local active
  active=$(AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" \
    bash "$C/engine/engine-pin.sh" current 2>/dev/null) || return 1
  [[ "$active" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s\n' "$active"
}

# The pin is when main's tools become the live ones, so the same moment moves the shared tool clone that sessions run tools
# from (quick-land, test-receipt: row 887). Bounded, and log-only on error: the sync never fails, delays or undoes the pin.
# A clone someone made dirty or committed in is left untouched and named in the alerts file, once per clone HEAD and reason.
sync_tool_clone() { # next -> 0 always
  local next=$1 clone head reason marker alerts
  clone=${ZF_AUTO_PIN_TOOL_CLONE:-$HOME/.zenoforge/clones/zf-perf-rules}
  [[ -d $clone ]] || { echo "tool-clone: $clone missing, not synced"; return 0; }
  timeout 60 git -C "$clone" fetch -q origin main >/dev/null 2>&1 || { echo "tool-clone: fetch failed in $clone, not synced"; return 0; }
  head=$(timeout 30 git -C "$clone" rev-parse HEAD 2>/dev/null) || { echo "tool-clone: no HEAD in $clone, not synced"; return 0; }
  if [[ -n $(timeout 30 git -C "$clone" status --porcelain 2>/dev/null) ]]; then
    reason=dirty
  elif ! timeout 30 git -C "$clone" merge-base --is-ancestor "$head" "$next" >/dev/null 2>&1; then
    reason=local-commit
  elif timeout 60 git -C "$clone" checkout -q --detach "$next" >/dev/null 2>&1; then
    echo "$(date -u +%H:%M:%S) TOOL-CLONE-SYNCED ${head:0:12} -> ${next:0:12} in $clone"
    return 0
  else
    echo "tool-clone: checkout ${next:0:12} failed in $clone, not synced"
    return 0
  fi
  echo "tool-clone: $clone stays at ${head:0:12}, $reason"
  marker=$ZF_AUTO_PIN_HOME/auto-pin-tool-clone.alerted
  grep -qxF "$head $reason" "$marker" 2>/dev/null && return 0
  printf '%s %s\n' "$head" "$reason" >>"$marker" 2>/dev/null || return 0
  alerts=${ZF_ALERTS_FILE:-$AGENT_HOME/logs/head-watch.alerts}
  mkdir -p "$(dirname -- "$alerts")" 2>/dev/null || return 0
  printf '%s TOOL-CLONE-STALE %s head=%s reason=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$clone" "$head" "$reason" >>"$alerts"
  return 0
}

# One pass: fetch, pin the oldest unpinned main commit. Returns 1 only when the checkout fails (the unit restarts the daemon).
auto_pin_pass() {
  local last next commit_time log rc pin_snapshot prev_live prev_pin active_sha
  local psi_file psi_avg60 psi_max psi_wait_secs psi_waited psi_wait_for
  mkdir -p "$logdir" || return 1
  git -C "$C" fetch -q origin main || { sleep "$idle"; return 0; }
  last=$(cat "$state")
  next=$(git -C "$C" rev-list -1 --first-parent "$last..origin/main")
  if [[ -z $next ]]; then sleep "$idle"; return 0; fi
  git -C "$C" checkout -q --detach "$next" || return 1
  commit_time=$(git -C "$C" log -1 --format=%cI "$next"); log="$logdir/${next:0:12}.log"
  psi_file=${ZF_AUTO_PIN_PSI_FILE:-/proc/pressure/cpu}
  psi_max=${ZF_AUTO_PIN_PSI_MAX:-60}
  [[ $psi_max =~ ^[0-9]+([.][0-9]+)?$ ]] || psi_max=60
  psi_wait_secs=${ZF_AUTO_PIN_LOAD_WAIT_SECS:-900}
  [[ $psi_wait_secs =~ ^[0-9]+$ ]] || psi_wait_secs=900
  psi_wait_secs=$((10#$psi_wait_secs))
  psi_avg60=$(sed -n 's/^some avg10=[0-9.]* avg60=\([0-9.]*\).*/\1/p' "$psi_file" 2>/dev/null || :)
  if [[ ${LUNA_PRIORITY:-} != hotfix && $psi_avg60 =~ ^[0-9]+([.][0-9]+)?$ ]] \
    && awk -v psi="$psi_avg60" -v max="$psi_max" 'BEGIN { exit !(psi > max) }'; then
    echo "auto-pin: waiting, cpu psi avg60 $psi_avg60 > $psi_max"
    psi_waited=0
    while ((psi_waited < psi_wait_secs)) && [[ ! -e $stop ]]; do
      psi_wait_for=30
      if ((psi_wait_secs - psi_waited < psi_wait_for)); then
        psi_wait_for=$((psi_wait_secs - psi_waited))
      fi
      sleep "$psi_wait_for"
      psi_waited=$((psi_waited + psi_wait_for))
      psi_avg60=$(sed -n 's/^some avg10=[0-9.]* avg60=\([0-9.]*\).*/\1/p' "$psi_file" 2>/dev/null || :)
      if ! [[ $psi_avg60 =~ ^[0-9]+([.][0-9]+)?$ ]] \
        || ! awk -v psi="$psi_avg60" -v max="$psi_max" 'BEGIN { exit !(psi > max) }'; then
        break
      fi
    done
    [[ ! -e $stop ]] || return 0
    if [[ $psi_avg60 =~ ^[0-9]+([.][0-9]+)?$ ]] \
      && awk -v psi="$psi_avg60" -v max="$psi_max" 'BEGIN { exit !(psi > max) }'; then
      echo 'auto-pin: load wait expired'
    fi
  fi
  [[ ! -e $stop ]] || return 0
  if [[ -e $log ]]; then
    if [[ -e $log.1 ]]; then
      cat "$log" >>"$log.1" || return 1
      : >"$log" || return 1
    else
      mv "$log" "$log.1" || return 1
    fi
  fi
  rc=0
  pin_snapshot="$ZF_STATE_HOME/engine-pin-configs/$next"
  prev_live=$(readlink -- "$AGENT_HOME/engine-live" 2>/dev/null || true)
  prev_pin=$(cat -- "$ZF_STATE_HOME/engine-pin" 2>/dev/null || true)
  (cd "$C" && timeout 500 bash tools/pin-vecta.sh "$next" "$pin_snapshot" --engine-pin) >>"$log" 2>&1 || rc=$?
  if ((rc == 1)) && grep -Eq "already (pins|selects) ${next}([[:space:]]|$)" "$log"; then rc=0; fi
  if ((rc == 0)); then
    AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" ZF_REPO_DIR="$pin_snapshot" ZF_CONFIG_ROOT="$pin_snapshot" \
      ZF_PIN_PATH=1 ZF_PIN_BASE_ENGINE="$(cat "$ZF_STATE_HOME/engine-pin" 2>/dev/null || true)" ZF_LOCAL_CLONE="$C" \
      timeout 280 bash "$C/engine/engine-sync.sh" --converge "$pin_snapshot" "$AGENT_HOME" >>"$log" 2>&1 \
      || rc=$?
    if ((rc != 0)); then
      active_sha=$(auto_pin_active_sha || true)
      echo "$(date -u +%H:%M:%S) CONVERGE-FAILED ${next:0:12} selected=$next active=${active_sha:-unavailable} rc=$rc" >>"$log"
      echo "CONVERGE-FAILED ${next:0:12} selected=$next active=${active_sha:-unavailable} rc=$rc"
      return 0
    fi
    if ! auto_pin_model_guard "$next" "$prev_live" "$prev_pin"; then
      active_sha=$(auto_pin_active_sha || true)
      echo "$next" > "$state"; echo "$(date -u +%H:%M:%S) ENGINE-ROLLBACK ${next:0:12} selected=$next active=${active_sha:-unavailable}: work model unresolved, engine-live back on ${prev_pin:0:12}" | tee -a "$log"
      return 0
    fi
    timer_engine_dir="$(readlink -e -- "$AGENT_HOME/engine-live" 2>/dev/null || true)"
    if [[ -x "$timer_engine_dir/pipeline-timers.sh" ]]; then
      AGENT_HOME="$AGENT_HOME" ZF_REPO_DIR="$pin_snapshot" ZF_CONFIG_ROOT="$pin_snapshot" ZF_ENGINE_DIR="$timer_engine_dir" \
        ZF_PIN_PATH=1 \
        bash "$timer_engine_dir/pipeline-timers.sh" >>"$log" 2>&1 || {
          echo "$(date -u +%H:%M:%S) TIMER-CONVERGE-FAILED sha=$next" >>"$log"
          pin_timer_finding "$next" "$log" || :
        }
    fi
    active_sha=$(auto_pin_active_sha || true)
    echo "$next" > "$state"; echo "$(date -u +%H:%M:%S) PINNED ${next:0:12} selected=$next active=${active_sha:-unavailable} at=$commit_time $(git -C "$C" log -1 --format=%s "$next" | cut -c1-70)"
    sync_tool_clone "$next" || :
  else
    active_sha=$(auto_pin_active_sha || true)
    echo "$(date -u +%H:%M:%S) PIN-FAILED ${next:0:12} selected=$next active=${active_sha:-unavailable} log=$log"; grep -E 'pin-vecta:|refus|add this row' "$log" | tail -4 | cut -c1-200
    pin_anchor_finding "$log" "$last" "$next" || :
    # A rate limit (GraphQL or REST, primary or secondary) clears with time, not with a new main commit: pin this commit again after a backoff, at most 3 times.
    if grep -qi 'rate limit' "$log"; then
      tries=$(ls "$log".rate-retry-* 2>/dev/null | wc -l)
      if ((tries < 3)); then
        : > "$log.rate-retry-$((tries + 1))"
        echo "$(date -u +%H:%M:%S) RATE-LIMIT-RETRY ${next:0:12} attempt=$((tries + 1))"
        sleep "${ZF_AUTO_PIN_RATE_SECS:-300}"; return 0
      fi
    fi
    [[ -e $log.pin-fail-triaged ]] || AGENT_HOME=$AGENT_HOME bash "$C/tools/pin-fail-triage.sh" "$C" "$next" "$log" "$rc" || :
    # Fix forward: a failed pin must not stop the daemon, the next main commit carries the repair.
    while [[ ! -e $stop ]]; do
      sleep "$retry"; git -C "$C" fetch -q origin main || continue
      [[ "$(git -C "$C" rev-parse origin/main)" == "$next" ]] || break
    done
    echo "$next" > "$state"
  fi
}

# 12-03: #2349 went live and its lib.sh could not resolve the work model; every worker launch failed for 15 min until head rolled back by hand.
auto_pin_model_guard() { # <next sha> <engine-live target before the pin> <engine-pin before the pin>
  local next=$1 prev_live=$2 prev_pin=$3 dir alerts
  dir=$(readlink -e -- "$AGENT_HOME/engine-live" 2>/dev/null) || return 0
  [[ -f $dir/lib.sh ]] || return 0
  (cd "$dir" && AGENT_HOME="$AGENT_HOME" MODEL_POLICY_READ_ONLY=1 bash -c 'source ./lib.sh >/dev/null 2>&1 && [[ -n ${AGENT_MODEL:-} ]]') && return 0
  [[ -n $prev_live && $prev_pin =~ ^[0-9a-f]{40}$ ]] || return 1
  ln -sfn -- "$prev_live" "$AGENT_HOME/engine-live.rollback" && mv -T -- "$AGENT_HOME/engine-live.rollback" "$AGENT_HOME/engine-live" || return 1
  printf '%s\n' "$prev_pin" > "$ZF_STATE_HOME/engine-pin.rollback" && mv -- "$ZF_STATE_HOME/engine-pin.rollback" "$ZF_STATE_HOME/engine-pin" || return 1
  alerts=${ZF_ALERTS_FILE:-$AGENT_HOME/logs/head-watch.alerts}
  mkdir -p "$(dirname -- "$alerts")" 2>/dev/null &&
    printf '%s ENGINE-ROLLBACK sha=%s: the new engine cannot resolve the work model; engine-live is back on %s and the next main commit pins again\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$next" "${prev_pin:0:12}" >> "$alerts"
  return 1
}

auto_pin_converge_external_pin() {
  local pin_file=${ZF_ENGINE_PIN_FILE:-$ZF_STATE_HOME/engine-pin}
  local legacy_pin_file=${ZF_ENGINE_PIN_LEGACY_FILE:-$AGENT_HOME/engine-pin}
  local helper="$C/engine/engine-pin.sh" snapshot desired current status=0
  [[ ( -f "$pin_file" || -f "$legacy_pin_file" ) && -f "$helper" ]] || return 0
  if [[ -f "$pin_file" ]]; then
    desired=$(cat -- "$pin_file") || return 1
  else
    desired=$(cat -- "$legacy_pin_file") || return 1
  fi
  [[ "$desired" =~ ^[0-9a-f]{40}$ ]] || return 1
  snapshot=$(AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" bash "$helper" config-dir "$desired") || return 1
  [[ -f "$snapshot/build.json" ]] || return 1
  desired=$(AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" ZF_BUILD_ENGINE= bash "$helper" desired < "$snapshot/build.json") || return 1
  current=$(AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" bash "$helper" current 2>/dev/null || true)
  [[ "$desired" != "$current" ]] || return 0
  echo "$(date -u +%H:%M:%S) CONVERGE-EXTERNAL-PIN desired=${desired:0:12} active=${current:0:12}"
  AGENT_HOME="$AGENT_HOME" ZF_STATE_HOME="$ZF_STATE_HOME" ZF_BUILD_ENGINE= ZF_REPO_DIR="$snapshot" ZF_CONFIG_ROOT="$snapshot" \
    ZF_PIN_PATH=1 ZF_PIN_BASE_ENGINE="$current" ZF_LOCAL_CLONE="$C" \
    timeout 280 bash "$C/engine/engine-sync.sh" --converge "$snapshot" "$AGENT_HOME" || status=$?
  if ((status != 0)); then
    echo "$(date -u +%H:%M:%S) CONVERGE-EXTERNAL-PIN-FAILED desired=${desired:0:12} rc=$status"
    return "$status"
  fi
}

auto_pin_main() {
  mkdir -p "$logdir" "$ZF_AUTO_PIN_HOME/locks"
  exec 8>"$ZF_AUTO_PIN_HOME/locks/auto-pin"; flock -n 8 || { echo 'zf-auto-pin: already running'; exit 1; }
  while [[ ! -e $stop ]]; do
    auto_pin_converge_external_pin || :
    auto_pin_pass || exit 1
    # A running daemon keeps the script it started with: #656 sat unused for 13 hours. On exit systemd reinstalls the copy from the clone.
    if [[ -f $C/tools/auto-pin.sh ]] && ! cmp -s "$C/tools/auto-pin.sh" "${BASH_SOURCE[0]}"; then
      echo 'zf-auto-pin: the clone has a newer script, exiting for systemd to reinstall it'; exit 0
    fi
  done
  echo 'zf-auto-pin: stopped by stop file'
}
[[ ${BASH_SOURCE[0]} != "$0" ]] || auto_pin_main
