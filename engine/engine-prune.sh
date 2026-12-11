#!/usr/bin/env bash
set -euo pipefail
usage() { echo 'usage: engine-prune.sh [--dry-run] [--keep N] --versions DIR [--configs DIR] [--link PATH]...' >&2; exit 2; }
dry=0 keep=5 versions='' configs='' links=()
while (($#)); do
  case "$1" in
    --dry-run) dry=1 ;;
    --keep) (($# > 1)) || usage; keep=$2; shift ;;
    --versions) (($# > 1)) || usage; versions=$2; shift ;;
    --configs) (($# > 1)) || usage; configs=$2; shift ;;
    --link) (($# > 1)) || usage; links+=("$2"); shift ;;
    *) usage ;;
  esac
  shift
done
[[ "$keep" =~ ^[0-9]+$ && -d "$versions" && ! -L "$versions" ]] || usage
versions=$(cd -- "$versions" && pwd -P)
name_re='^[A-Za-z0-9][A-Za-z0-9._-]*$'
declare -A keepid=() keepcfg=()
protect() { if [[ "$1" =~ $name_re ]]; then keepid[$1]=1; fi; }
declare -A inuse=()
protect_path() { if [[ "$1" == "$versions"/* ]]; then local rest=${1#"$versions"/}; inuse[${rest%%/*}]=1; protect "${rest%%/*}"; fi; }
newest() {
  find "$1" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%T@ %f\n' 2>/dev/null | sort -rn | cut -d' ' -f2-
}

for link in ${links[@]+"${links[@]}"}; do
  target=$(readlink -e -- "$link" 2>/dev/null || true)
  [[ -z "$target" ]] || protect_path "$target"
done
history="$versions/.swap-history.jsonl"
if [[ -r "$history" ]]; then
  while IFS= read -r id; do protect "$id"; done < <(tail -n 1 "$history" \
    | jq -r '(.old_id // empty), ((.old_engine_target // "") | split("/") | .[-2] // empty)' 2>/dev/null || true)
fi
while IFS= read -r target; do protect_path "$target"; done < <(
  find /proc/[0-9]*/cwd /proc/[0-9]*/fd/* -maxdepth 0 -printf '%l\n' 2>/dev/null || true)
i=0
while IFS= read -r id; do
  ((++i <= keep)) || break
  protect "$id"
done < <(newest "$versions")

total=0 count=0
prune_dir() {
  local size
  size=$(du -sb -- "$2" 2>/dev/null | cut -f1 || true)
  size=${size:-0}
  count=$((count + 1))
  if ((dry)); then
    printf 'engine-prune: would-remove %s %s %s\n' "$1" "${2##*/}" "$size"
  elif chmod -R u+w -- "$2" 2>/dev/null; rm -rf -- "$2"; [[ ! -e "$2" ]]; then
    printf 'engine-prune: removed %s %s %s\n' "$1" "${2##*/}" "$size"
  else
    printf 'engine-prune: failed to remove %s %s\n' "$1" "${2##*/}" >&2
    count=$((count - 1))
    return 0
  fi
  total=$((total + size))
}
while IFS= read -r id; do
  [[ "$id" =~ $name_re && -z "${keepid[$id]:-}" ]] || continue
  prune_dir version "$versions/$id"
done < <(newest "$versions")

while IFS= read -r id; do
  [[ -z "${inuse[$id]:-}" ]] || continue
  prune_dir staging "$versions/$id"
done < <(find "$versions" -mindepth 1 -maxdepth 1 -type d \( -name '.build.*' -o -name '.pin-build.*' -o -name '.pin-artifact.*' -o -name '.pin-eval.*' \) \
  -mmin +60 -printf '%f\n' 2>/dev/null | sort)

if [[ -n "$configs" && -d "$configs" && ! -L "$configs" ]]; then
  configs=$(cd -- "$configs" && pwd -P)
  for id in "${!keepid[@]}"; do
    while IFS= read -r sha; do keepcfg[$sha]=1; done < <(sed -nE 's/^(zenoforge_sha|engine_sha)=([0-9a-f]{40})$/\2/p' "$versions/$id/BUILD-INFO" 2>/dev/null || true)
  done
  i=0
  while IFS= read -r id; do
    ((++i <= keep)) || break
    keepcfg[$id]=1
  done < <(newest "$configs")
  while IFS= read -r id; do
    [[ "$id" =~ $name_re && -z "${keepcfg[$id]:-}" ]] || continue
    prune_dir config "$configs/$id"
  done < <(newest "$configs")
fi
if ((dry)); then printf 'engine-prune: dry-run candidates=%s bytes=%s\n' "$count" "$total"
elif ((count)); then printf 'engine-prune: candidates=%s bytes=%s\n' "$count" "$total"; fi
