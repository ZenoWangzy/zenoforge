#!/usr/bin/env bash
set -euo pipefail

mode=apply
case ${1:-} in
  --check) mode=check; shift ;;
  --dry-run) mode=dry; shift ;;
esac
if (($# != 2)); then echo "usage: $0 [--check|--dry-run] <engine-sha> <target-checkout>" >&2; exit 2; fi
sha=$1 target=$2
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo 'pin-reseed: engine SHA must be a full commit SHA' >&2; exit 2; }
state_home=${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}
agent_home=${AGENT_HOME:-${ZF_HOME:-$HOME/.vecta-agent}}
alerts=${ZF_ALERTS_FILE:-$agent_home/logs/head-watch.alerts}
snap=$state_home/engine-pin-configs/$sha
[[ -f $snap/build.json ]] || { echo "pin-reseed: pin snapshot is missing: $snap" >&2; exit 2; }
git -C "$target" cat-file -e HEAD:.zenoforge 2>/dev/null || { echo 'pin-reseed: target has no committed .zenoforge' >&2; exit 2; }

stage=$(mktemp -d "${TMPDIR:-/tmp}/pin-reseed.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
git -C "$target" archive HEAD .zenoforge | tar -x -C "$stage" --strip-components=1
seed=$(git -C "$target" log -1 --format=%H -- .zenoforge)

same_build() { cmp -s <(jq -S 'del(.engine, .engine_selection, .seed)' "$stage/build.json") <(jq -S 'del(.engine, .engine_selection, .seed)' "$snap/build.json"); }
drift=()
while IFS= read -r rel; do
  if [[ "$rel" == build.json ]]; then same_build || drift+=("$rel"); continue; fi
  cmp -s "$stage/$rel" "$snap/$rel" 2>/dev/null || drift+=("$rel")
done < <(cd "$stage" && find . -type f | sed 's#^\./##' | LC_ALL=C sort)

case $mode in
  dry)
    for rel in ${drift[@]+"${drift[@]}"}; do printf 'would-change %s\n' "$rel"; done
    exit 0 ;;
  check)
    if ((${#drift[@]} > 0)); then
      joined=$(IFS=,; printf '%s' "${drift[*]}")
      printf '%s PIN-SNAPSHOT-DRIFT sha=%s paths=%s\n' "$(date -u +%H:%M:%S)" "$sha" "$joined" >> "$alerts"
      printf 'pin-reseed: drift sha=%s paths=%s\n' "$sha" "$joined"
    fi
    exit 0 ;;
esac

for rel in ${drift[@]+"${drift[@]}"}; do
  [[ "$rel" != build.json ]] || continue
  mkdir -p -- "$(dirname -- "$snap/$rel")"
  cp -- "$stage/$rel" "$snap/$rel"
done
jq -c --arg seed "$seed" --slurpfile old "$snap/build.json" \
  '. + {engine: $old[0].engine, seed: $seed} + (if $old[0].engine_selection then {engine_selection: $old[0].engine_selection} else {} end)' \
  "$stage/build.json" > "$snap/build.json.tmp.$$"
mv -- "$snap/build.json.tmp.$$" "$snap/build.json"
printf 'pin-reseed: re-seeded sha=%s seed=%s paths=%s\n' "$sha" "$seed" "${drift[*]:-none}"
