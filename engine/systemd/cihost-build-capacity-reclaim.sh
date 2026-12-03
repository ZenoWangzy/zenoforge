#!/usr/bin/env bash
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$here/build-capacity-gate.sh"
target_gib=$((BUILD_CAPACITY_GATE_GIB + BUILD_CAPACITY_RECLAIM_MARGIN_GIB))
disk_path="${BUILD_CAPACITY_DISK_PATH:-/}"
exec 9>"${BUILD_CAPACITY_LOCK_FILE:-/run/lock/zenoforge-build-capacity-reclaim.lock}"
flock --nonblock 9 || { printf 'build-capacity-reclaim: another reclaim is active\n'; exit 0; }
scratch="$(mktemp -d)"
trap 'find "$scratch" -depth -delete' EXIT
log() { printf 'build-capacity-reclaim: %s\n' "$*"; }
free_kib() {
  local available
  available="$(df -Pk "$disk_path" | awk 'NR == 2 {print $4}')"
  [[ "$available" =~ ^[0-9]+$ ]] || { log 'cannot read disk capacity' >&2; return 1; }
  printf '%s\n' "$available"
}
below_target() {
  local available
  available="$(free_kib)" || exit 1
  (( available < target_gib * 1048576 ))
}
now="$(date -u +%s)"
image_format='{"id":{{json .Id}},"created":{{json .Created}},"size":{{json .Size}},"tags":{{json .RepoTags}}}'
container_format='{"id":{{json .Id}},"image":{{json .Image}},"status":{{json .State.Status}},"finished":{{json .State.FinishedAt}},"created":{{json .Created}}}'
image_ids="$(docker image ls --all --quiet --no-trunc | LC_ALL=C sort -u)"
container_ids="$(docker container ls --all --quiet)"
printf '[]\n' > "$scratch/images.json"
printf '[]\n' > "$scratch/containers.json"
if [[ -n "$image_ids" ]]; then
  mapfile -t images <<< "$image_ids"
  docker image inspect --format "$image_format" "${images[@]}" | jq -s '
    map(. + {epoch:(.created | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)})
  ' > "$scratch/images.json"
fi
if [[ -n "$container_ids" ]]; then
  mapfile -t containers <<< "$container_ids"
  docker container inspect --format "$container_format" "${containers[@]}" | jq -s '.' > "$scratch/containers.json"
fi
jq -r --argjson now "$now" --slurpfile images "$scratch/images.json" '
  .[] | select(.status == "exited" or .status == "dead" or .status == "created")
  | (if .status == "created" then .created else .finished end) as $stopped_at
  | (try ($stopped_at | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch $now) as $stopped
  | select($stopped > 0 and $stopped < $now - 30 * 86400)
  | . as $container
  | ([$images[0][] | select(.id == $container.image) | .size][0] // "unknown") as $size
  | "stopped-container id=\(.id) image=\(.image) image_bytes=\($size) stopped_at=\($stopped_at)"
' "$scratch/containers.json"
if ! below_target; then log "capacity healthy target_gib=$target_gib"; exit 0; fi
log "reclaiming toward target_gib=$target_gib"
release_repositories="${BUILD_CAPACITY_RELEASE_REPOSITORIES:-}"
if [[ -z "${release_repositories//[[:space:]]/}" ]]; then
  log 'no release repositories configured; preserving SHA release images'
fi
if ! docker buildx prune --force --filter until=336h --max-used-space 60gb; then
  log 'build cache prune failed; checking old images' >&2
fi
jq -r --argjson cutoff "$((now - 14 * 86400))" --arg repositories "$release_repositories" \
  --slurpfile containers "$scratch/containers.json" '
  def staging: test("(^|[-/])production-staging/");
  . as $images
  | ($repositories | [scan("\\S+")]) as $allowed
  | def release_tag:
      . as $ref | test(":(sha-)?[0-9a-f]{7,40}$")
      and (($allowed | index($ref | sub(":[^/:]+$"; ""))) != null);
    [ .[] as $image | ($image.tags // [])[] | select(release_tag)
      | {repository:sub(":[^/:]+$"; ""), id:$image.id, epoch:$image.epoch}
    ] | group_by(.repository)
  | map(group_by(.id) | map(.[0]) | sort_by(-.epoch, .id) | .[:3])
  | flatten | map(.id) | unique as $keep
  | ($containers[0] | map(.image)) as $referenced
  | [ $images[] | . as $image
      | select(.epoch < $cutoff)
      | select(($keep | index($image.id)) == null)
      | select(($referenced | index($image.id)) == null)
      | select(any((.tags // [])[]; test("backup|rollback"; "i")) | not)
      | (if ((.tags // []) | length) == 0 then [.id]
         else [.tags[] | select(release_tag or staging)] end)[] as $ref
      | {epoch:.epoch, id:.id, ref:$ref}
    ] | sort_by(.epoch, .ref)[] | [.id, .ref] | @tsv
' "$scratch/images.json" > "$scratch/candidates"
while IFS=$'\t' read -r id ref; do
  below_target || break
  if ! docker image inspect --format "$image_format" "$ref" > "$scratch/current.json"; then
    log "skip changed image ref=$ref"
    continue
  fi
  if ! jq -e --arg id "$id" --arg ref "$ref" '
    .id == $id
    and (any((.tags // [])[]; test("backup|rollback"; "i")) | not)
    and (if $ref == $id then ((.tags // []) | length) == 0 else ((.tags // []) | index($ref)) != null end)
  ' "$scratch/current.json" >/dev/null; then
    log "skip protected or changed image ref=$ref"
    continue
  fi
  referenced="$(docker container ls --all --quiet --filter "ancestor=$id")"
  if [[ -n "$referenced" ]]; then log "skip container-referenced image ref=$ref"; continue; fi
  log "remove old image ref=$ref"
  if ! docker image rm --no-prune "$ref"; then log "image removal refused ref=$ref" >&2; fi
done < "$scratch/candidates"
available="$(free_kib)"
log "free_kib=$available target_gib=$target_gib"
if (( available < target_gib * 1048576 )); then
  log 'capacity remains below target after safe reclaim' >&2
  exit 1
fi
