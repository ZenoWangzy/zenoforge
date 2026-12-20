#!/usr/bin/env bash
set -u
transport_path="$(dirname -- "${BASH_SOURCE[0]}")/../lib.d/transport.sh"
if [[ ! -f "$transport_path" ]]; then transport_path="$(git rev-parse --show-toplevel)/engine/lib.d/transport.sh"; fi
source "$transport_path"
ENGINE_DIR="$(cd -- "$(dirname -- "$transport_path")/.." && pwd -P)"
source "$ENGINE_DIR/lib.d/head-notes.sh"
source "$ENGINE_DIR/config.sh"
zf_factory_resolve || exit $?
if [[ "$ZF_FACTORY_CONFIGURED" == 1 ]]; then
  S="$ZF_FACTORY_HOST_STATE_ROOT/scratch"
else
  S=${WORKER_SCRATCH_ROOT:-${HOME:-/tmp}/.zenoforge/scratch}
fi
L=$S/luna
F=$S/factory
seen=$F/.opt-seen
question_seen=$F/.question-tool-seen
watch_once() {
  local d k tool_line line line_number marker
  touch "$seen"
  touch "$question_seen"
  for d in "$L"/*; do
    k=${d##*/}
    [[ -f $d/stderr.log ]] || continue
    tool_line=$(grep -aFm1 'failed to parse function arguments' "$d/stderr.log" 2>/dev/null || true)
    [[ -n $tool_line ]] || continue
    grep -Fxq -- "$k" "$question_seen" && continue
    echo "$k" >> "$question_seen"
    printf 'ALERT factory=%s worker=%s tool-line=%s\n' "$ZF_FACTORY_NAME" "$k" "$tool_line"
  done
  for d in "$L"/opt-*; do k=${d##*/}; [[ -f $d/rc ]] || continue; grep -qx "$k" "$seen" && continue
    echo "$k" >> "$seen"; echo "EXIT factory=$ZF_FACTORY_NAME $k rc=$(cat "$d/rc") backend=$(head -c 10 "$d/backend" 2>/dev/null)"; done
  for d in "$L"/*; do
    [[ -f "$d/worker-end.log" ]] || continue
    k=${d##*/}; line_number=0
    while IFS= read -r line; do
      ((line_number += 1))
      [[ "$line" =~ ^WORKER-END\ key=([^[:space:]]+)\ rc=[0-9]+\ processes_stopped=[0-9]+\ memory_freed_bytes=[0-9]+\ stop_rc=[0-9]+\ scope_kept=[01]\ run_pid=[1-9][0-9]*$ ]] || continue
      [[ "${BASH_REMATCH[1]}" == "$k" ]] || continue
      marker="$F/.worker-end-seen/$k.$line_number"
      [[ ! -e "$marker" ]] || continue
      mkdir -p "${marker%/*}"
      : > "$marker"
      printf '%s\n' "$line"
    done < "$d/worker-end.log"
  done
  local reports_dir now_epoch now_stamp
  if ! reports_dir=$(head_notes_report_dir); then
    printf '%s HEAD-NOTE-CHECK-FAILED report-directory=invalid\n' "$(date -u +%FT%TZ)" >&2
    return 1
  fi
  now_epoch=$(date -u +%s)
  now_stamp=$(date -u +%FT%TZ)
  for d in "$L"/*; do
    [[ -d $d && -s $d/head-notes.jsonl ]] || continue
    k=${d##*/}
    head_notes_sync_worker "$d" "$k" "$reports_dir" "$now_epoch" "$now_stamp" ||
      printf '%s HEAD-NOTE-CHECK-FAILED worker=%s\n' "$now_stamp" "$k" >&2
  done
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  if [[ ${1:-} == --once ]]; then
    watch_once || exit $?
    printf '%s HEAD-WATCH-ONCE completed\n' "$(date -u +%FT%TZ)"
    exit 0
  fi
  if (($#)); then
    printf 'usage: watch.sh [--once]\n' >&2
    exit 64
  fi
fi
while true; do
  watch_once
  sleep 60
done
