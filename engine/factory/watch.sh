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
watch_once() {
  local d k
  touch "$seen"
  for d in "$L"/opt-*; do k=${d##*/}; [[ -f $d/rc ]] || continue; kill -0 "$(cat "$d/wrapper.pid" 2>/dev/null)" 2>/dev/null && continue; grep -qx "$k" "$seen" && continue
    echo "$k" >> "$seen"; echo "EXIT factory=$ZF_FACTORY_NAME $k rc=$(cat "$d/rc") backend=$(head -c 10 "$d/backend" 2>/dev/null)"; done
}
while true; do
  watch_once
  sleep 60
done
