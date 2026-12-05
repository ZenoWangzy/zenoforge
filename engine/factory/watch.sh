#!/usr/bin/env bash
set -u
transport_path="$(dirname -- "${BASH_SOURCE[0]}")/../lib.d/transport.sh"
if [[ ! -f "$transport_path" ]]; then transport_path="$(git rev-parse --show-toplevel)/engine/lib.d/transport.sh"; fi
source "$transport_path"
ENGINE_DIR="$(cd -- "$(dirname -- "$transport_path")/.." && pwd -P)"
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
  local d k
  local tool_line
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
  for d in "$L"/opt-*; do k=${d##*/}; [[ -f $d/rc ]] || continue; kill -0 "$(cat "$d/wrapper.pid" 2>/dev/null)" 2>/dev/null && continue; grep -qx "$k" "$seen" && continue
    echo "$k" >> "$seen"; echo "EXIT factory=$ZF_FACTORY_NAME $k rc=$(cat "$d/rc") backend=$(head -c 10 "$d/backend" 2>/dev/null)"; done
}
while true; do
  watch_once
  sleep 60
done
