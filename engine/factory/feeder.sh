#!/usr/bin/env bash
# Launch the next queued ticket only when no opt worker is still waiting at the capacity gate, so queue order = start order.
# 10-30 #4724 (maintainer: pipeline-system tickets are the supervisor's, never the scheduler's): every 10 min, open
# pipeline-system issues enter queue.txt and get opt-lane (scheduler intake skips opt-lane), or are excluded with a
# reason in intake.log: on-hold, ops alerts (needs-triage / "pipeline health:", zf-ab), a live opt worker, an open PR.
transport_path="$(dirname -- "${BASH_SOURCE[0]}")/../lib.d/transport.sh"
if [[ ! -f "$transport_path" ]]; then transport_path="$(git rev-parse --show-toplevel)/engine/lib.d/transport.sh"; fi
source "$transport_path"
CONFIG_ENGINE_DIR="$(cd -- "$(dirname -- "$transport_path")/.." && pwd -P)"
source "$CONFIG_ENGINE_DIR/config.sh"
zf_factory_resolve || exit $?
ENGINE_DIR=${ZF_ENGINE_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)}
if [[ "$ZF_FACTORY_CONFIGURED" == 1 ]]; then
  S="$ZF_FACTORY_HOST_STATE_ROOT/scratch"
  QUEUE_SCRATCH="$ZF_FACTORY_STATE_ROOT/scratch"
  FACTORY_ISSUE_REPO="$ZF_FACTORY_ISSUE_REPOSITORY"
else
  S=${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}
  QUEUE_SCRATCH="$S"
  FACTORY_ISSUE_REPO="$ZF_FACTORY_ISSUE_REPOSITORY"
fi
F=$QUEUE_SCRATCH/factory; L=$S/luna
mkdir -p "$F" "$L" "$S/factory"
touch "$S/factory/.opt-seen"
WORKER_SCRATCH_ROOT="$S"
export WORKER_SCRATCH_ROOT
printf '%s factory=%s feeder started for %s\n' "$(date -u +%FT%TZ)" "$ZF_FACTORY_NAME" "$FACTORY_ISSUE_REPO" >> "$F/intake.log"
unset GH_TOKEN
intake() {
  local n labels title why key queue_lock_fd
  exec {queue_lock_fd}>"$F/.queue.lock"
  flock -x "$queue_lock_fd"
  touch "$F/.intake-seen" "$F/.intake-excluded"
  gh issue list -R "$FACTORY_ISSUE_REPO" --label pipeline-system --state open --limit 200 --json number,title,labels \
    -q '.[] | "\(.number)\t\([.labels[].name] | join(","))\t\(.title)"' 2>/dev/null |
  while IFS=$'\t' read -r n labels title; do
    grep -qx "$n" "$F/.intake-seen" && continue
    why=
    [[ ,$labels, == *,on-hold,* ]] && why=on-hold
    for l in needs-advisor needs-info awaiting-release; do [[ ,$labels, == *,$l,* ]] && why=$l; done  # waits on a ruling or a release
    [[ $title == "pipeline health:"* || ,$labels, == *,needs-triage,* ]] && why="ops alert (zf-ab)"
    if [[ -z $why ]]; then
      for b in $(grep -l "issue #$n（" "$F"/opt-*.brief.md 2>/dev/null); do key=$(basename "$b" .brief.md)
        [[ -f $L/$key/rc ]] || ! kill -0 "$(cat "$L/$key/wrapper.pid" 2>/dev/null)" 2>/dev/null || why="live worker $key"; done
    fi
    if [[ -z $why ]]; then
      open_pr_count="$(gh api search/issues -X GET -f q="repo:$FACTORY_ISSUE_REPO is:pr is:open \"Refs #$n\" in:body" --jq '.total_count' 2>/dev/null || echo 0)"
      [[ ${open_pr_count:-0} =~ ^[0-9]+$ && ${open_pr_count:-0} -gt 0 ]] && why="open PR"
    fi
    if [[ -n $why ]]; then
      grep -qx "$n $why" "$F/.intake-excluded" || { echo "$n $why" >> "$F/.intake-excluded"; echo "$(date -u +%FT%TZ) factory=$ZF_FACTORY_NAME exclude #$n: $why" >> "$F/intake.log"; }
      continue
    fi
    if ! bash "$ENGINE_DIR/bin/zf-issue-transition" "$n" ready-for-agent factory-refill >/dev/null 2>&1; then
      echo "$(date -u +%FT%TZ) factory=$ZF_FACTORY_NAME exclude #$n: ready-for-agent transition failed" >> "$F/intake.log"
      continue
    fi
    gh issue edit "$n" -R "$FACTORY_ISSUE_REPO" --add-label opt-lane >/dev/null 2>&1
    echo "opt-i$n $n -" >> "$F/queue.txt"; echo "$n" >> "$F/.intake-seen"; echo "$(date -u +%FT%TZ) factory=$ZF_FACTORY_NAME enqueue #$n: $title" >> "$F/intake.log"
  done
  flock -u "$queue_lock_fd"; exec {queue_lock_fd}>&-
}
dispatch_queued() {
  local queue_lock_fd key issue note
  exec {queue_lock_fd}>"$F/.queue.lock" || return 1
  flock -x "$queue_lock_fd" || { exec {queue_lock_fd}>&-; return 1; }
  if [[ -s "$F/queue.txt" && ! -e "$F/FEEDER-PAUSE" ]]; then
    read -r key issue note < "$F/queue.txt"
    [[ -z "$note" || "$note" == - ]] && note= || { [[ "$note" == /* ]] || note="$F/$note"; }
    echo "$(date -u +%FT%TZ) factory=$ZF_FACTORY_NAME launch $key #$issue" >> "$F/intake.log"
    if (cd "$F" && ./launch.sh "$key" "$issue" $note); then
      sed -i 1d "$F/queue.txt"
      sed -i "/^$key\$/d" "$S/factory/.opt-seen"
    else
      printf '%s factory=%s launch refused for %s #%s; queue row retained\n' "$(date -u +%FT%TZ)" "$ZF_FACTORY_NAME" "$key" "$issue" >> "$F/intake.log"
      flock -u "$queue_lock_fd"; exec {queue_lock_fd}>&-
      return 1
    fi
  fi
  flock -u "$queue_lock_fd"; exec {queue_lock_fd}>&-
}
tick=0
while true; do
  (( tick++ % 10 == 0 )) && intake
  waiting=0
  for d in "$L"/opt-*; do [[ -f $d/rc || ! -f $d/wrapper.pid ]] && continue; kill -0 "$(cat "$d/wrapper.pid")" 2>/dev/null || continue
    [[ -f $d/codex.pid ]] && kill -0 "$(cat "$d/codex.pid")" 2>/dev/null || waiting=$((waiting+1)); done
  (( waiting == 0 )) && dispatch_queued || :
  sleep 60
done
