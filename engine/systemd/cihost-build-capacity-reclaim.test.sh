#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/build-capacity-reclaim.XXXXXX")"
trap 'find "$test_env_root" -depth -delete' EXIT
export RECLAIM_FIXTURE="$scratch"
export BUILD_CAPACITY_LOCK_FILE="$scratch/reclaim.lock"
export DESTDIR="$scratch/installed"
mkdir -p "$scratch/bin"
export PATH="$scratch/bin:$PATH"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
reset_fixture() {
  export BUILD_CAPACITY_RELEASE_REPOSITORIES='registry.example.invalid/release/api registry.example.invalid/release/worker'
  printf '[]\n' > "$scratch/images.json"
  printf '[]\n' > "$scratch/containers.json"
  printf '59\n' > "$scratch/free"
  printf '0\n' > "$scratch/removals"
  printf '2\n' > "$scratch/reach-target-after"
  printf 'loaded\n' > "$scratch/service-load"
  printf 'success\n' > "$scratch/service-result"
  printf '1\n' > "$scratch/service-start"
  printf 'active\n' > "$scratch/timer-active"
  printf 'enabled\n' > "$scratch/timer-enabled"
  : > "$scratch/docker.log"
  : > "$scratch/systemctl.log"
}
add_image() {
  jq --arg id "$1" --arg created "$2" --argjson tags "$3" \
    '. + [{id:$id, created:$created, size:2147483648, tags:$tags}]' \
    "$scratch/images.json" > "$scratch/images.new"
  mv "$scratch/images.new" "$scratch/images.json"
}
add_container() {
  jq --arg id "$1" --arg image "$2" --arg status "$3" --arg finished "$4" \
    '. + [{id:$id, image:$image, status:$status, finished:$finished, created:"2026-09-01T00:00:00Z"}]' \
    "$scratch/containers.json" > "$scratch/containers.new"
  mv "$scratch/containers.new" "$scratch/containers.json"
}
cat > "$scratch/bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
root="$RECLAIM_FIXTURE"
case "$1 $2" in
  'image ls') jq -r '.[].id' "$root/images.json" ;;
  'image inspect')
    shift 2
    [[ "$1" == --format ]] || exit 90
    shift 2
    for image in "$@"; do
      jq -ce --arg image "$image" '.[] | select(.id == $image or ((.tags // []) | index($image)))' "$root/images.json"
    done
    ;;
  'container ls')
    case "$*" in
      *ancestor=*)
        image="${*: -1}"
        image="${image#ancestor=}"
        jq -r --arg image "$image" '.[] | select(.image == $image) | .id' "$root/containers.json"
        ;;
      *) jq -r '.[].id' "$root/containers.json" ;;
    esac
    ;;
  'container inspect')
    shift 2
    [[ "$1" == --format ]] || exit 91
    shift 2
    for container in "$@"; do
      jq -ce --arg id "$container" '.[] | select(.id == $id)' "$root/containers.json"
    done
    ;;
  'image rm')
    [[ "$#" == 4 && "$3" == --no-prune ]] || exit 92
    printf 'remove %s\n' "$4" >> "$root/docker.log"
    jq --arg ref "$4" 'map(if .id == $ref then empty
      elif ((.tags // []) | index($ref)) != null then .tags -= [$ref] | select((.tags | length) > 0)
      else . end)' \
      "$root/images.json" > "$root/images.new"
    mv "$root/images.new" "$root/images.json"
    count="$(cat "$root/removals")"
    count=$((count + 1))
    printf '%s\n' "$count" > "$root/removals"
    if (( count >= $(cat "$root/reach-target-after") )); then printf '126\n' > "$root/free"; fi
    ;;
  'buildx prune') printf 'build-cache\n' >> "$root/docker.log" ;;
  *) printf 'unexpected docker command: %s\n' "$*" >&2; exit 93 ;;
esac
SH
cat > "$scratch/bin/df" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'Filesystem 1024-blocks Used Available Capacity Mounted\n'
printf 'fixture 999999999 0 %s 0%% /\n' "$(( $(cat "$RECLAIM_FIXTURE/free") * 1048576 ))"
SH
cat > "$scratch/bin/date" <<'SH'
#!/usr/bin/env bash
printf '1796256000\n'
SH
cat > "$scratch/bin/systemctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$RECLAIM_FIXTURE/systemctl.log"
case "$1" in
  daemon-reload|enable|start) exit 0 ;;
  is-enabled) [[ "$(cat "$RECLAIM_FIXTURE/timer-enabled")" == enabled ]] ;;
  is-active) [[ "$(cat "$RECLAIM_FIXTURE/timer-active")" == active ]] ;;
  show)
    case "$*" in
      *LoadState*) cat "$RECLAIM_FIXTURE/service-load" ;;
      *Result*) cat "$RECLAIM_FIXTURE/service-result" ;;
      *InactiveExitTimestampMonotonic*) cat "$RECLAIM_FIXTURE/service-start" ;;
      *) exit 94 ;;
    esac
    ;;
  *) exit 95 ;;
esac
SH
cat > "$scratch/bin/sudo" <<'SH'
#!/usr/bin/env bash
exec "$@"
SH
chmod +x "$scratch/bin/"*

reset_fixture
for repo in api worker; do
  for day in 01 02 03; do
    add_image "$repo-new-$day" "2026-11-${day}T00:00:00Z" "[\"registry.example.invalid/release/$repo:bbbb0$day\"]"
  done
done
add_image api-later 2026-10-03T00:00:00Z '["registry.example.invalid/release/api:aaaa003"]'
add_image worker-oldest 2026-10-02T00:00:00Z '["registry.example.invalid/release/worker:sha-aaaa002"]'
add_image api-oldest 2026-10-01T00:00:00Z '["registry.example.invalid/release/api:aaaa001"]'
add_image young 2026-11-20T00:00:00Z '["registry.example.invalid/young:cccc001"]'
add_image boundary 2026-11-19T00:00:00Z '["registry.example.invalid/boundary:cccc002"]'
add_image running 2026-09-01T00:00:00Z '["registry.example.invalid/release/api:aaaa004"]'
add_image stopped 2026-09-01T00:00:00Z '["registry.example.invalid/release/api:aaaa005"]'
add_image backup 2026-09-01T00:00:00Z '["registry.example.invalid/release/api:aaaa006","registry.example.invalid/archive:backup-safe"]'
add_image rollback 2026-09-01T00:00:00Z '["registry.example.invalid/release/api:aaaa007","registry.example.invalid/archive:rollback-safe"]'
add_image backup-repo 2026-09-01T00:00:00Z '["registry.example.invalid/backup/api:aaaa008"]'
add_image latest 2026-09-01T00:00:00Z '["registry.example.invalid/release/api:latest"]'
for day in 01 02 03 04; do
  add_image "unrelated-$day" "2026-08-${day}T00:00:00Z" "[\"registry.example.invalid/unrelated/api:aaaa0$day\"]"
done
add_container running running running 0001-01-01T00:00:00Z
add_container old-stopped stopped exited 2026-10-01T00:00:00Z
add_container recent-stopped stopped exited 2026-12-01T00:00:00Z
bash "$here/cihost-build-capacity-reclaim.sh" > "$scratch/output"
expected=$'remove registry.example.invalid/release/api:aaaa001\nremove registry.example.invalid/release/worker:sha-aaaa002'
[[ "$(sed -n '/^remove /p' "$scratch/docker.log")" == "$expected" ]] || fail 'remove only the oldest eligible release tags, stopping at gate plus margin'
grep -Eq 'stopped-container .*id=old-stopped .*image_bytes=2147483648' "$scratch/output" || fail 'old stopped container image size is missing'
if grep -q 'id=recent-stopped ' "$scratch/output"; then fail 'recently stopped container reported as older than 30 days'; fi
[[ "$(jq length "$scratch/containers.json")" == 3 ]] || fail 'container inventory changed'

reset_fixture
for day in 01 02 03 04; do
  add_image "image-$day" "2026-10-${day}T00:00:00Z" "[\"registry.example.invalid/release/api:aaaa0$day\"]"
done
add_image image-05 2026-10-05T00:00:00Z '["registry.example.invalid/release/api:aaaa005","registry.example.invalid/release/api:bbbb005"]'
printf '99\n' > "$scratch/reach-target-after"
bash "$here/cihost-build-capacity-reclaim.sh" > "$scratch/output" 2>&1 && fail 'capacity shortfall must fail the service'
[[ "$(sed -n '/^remove /p' "$scratch/docker.log")" == $'remove registry.example.invalid/release/api:aaaa001\nremove registry.example.invalid/release/api:aaaa002' ]] || fail 'newest three distinct old release images were not retained'

reset_fixture
for day in 19 20 21 22 23; do
  add_image "image-$day" "2026-11-${day}T00:00:00.000000000Z" "[\"registry.example.invalid/release/api:aaaa0$day\"]"
done
if bash "$here/cihost-build-capacity-reclaim.sh" > "$scratch/output" 2>&1; then fail 'young images must not resolve the capacity shortfall'; fi
[[ "$(cat "$scratch/removals")" == 0 ]] || fail 'image at the 14-day cutoff or newer was removed'

reset_fixture
unset BUILD_CAPACITY_RELEASE_REPOSITORIES
for day in 01 02 03 04; do
  add_image "image-$day" "2026-10-${day}T00:00:00Z" "[\"registry.example.invalid/release/api:aaaa0$day\"]"
done
if bash "$here/cihost-build-capacity-reclaim.sh" > "$scratch/output" 2>&1; then fail 'unconfigured release repositories must not resolve the capacity shortfall'; fi
[[ "$(cat "$scratch/removals")" == 0 ]] || fail 'unconfigured release repository was reclaimed'

reset_fixture
add_image pinned 2026-09-01T00:00:00Z '[]'
add_image dangling 2026-09-01T00:00:00Z '[]'
add_image staging 2026-09-01T00:00:00Z '["sample-production-staging/api:build-old"]'
add_container old-stopped pinned exited 2026-10-01T00:00:00Z
bash "$here/cihost-build-capacity-reclaim.sh" > "$scratch/output"
[[ "$(sed -n '/^remove /p' "$scratch/docker.log")" == $'remove dangling\nremove sample-production-staging/api:build-old' ]] || fail 'dangling and staging cleanup lost container protection'
jq -e 'any(.[]; .id == "pinned")' "$scratch/images.json" >/dev/null || fail 'container-referenced dangling image disappeared'

reset_fixture
printf '126\n' > "$scratch/free"
add_image stopped 2026-09-01T00:00:00Z '["registry.example.invalid/release/api:aaaa001"]'
add_container old-stopped stopped exited 2026-10-01T00:00:00Z
bash "$here/cihost-build-capacity-reclaim.sh" > "$scratch/output"
[[ ! -s "$scratch/docker.log" ]] || fail 'healthy disk triggered cleanup'
grep -q 'id=old-stopped ' "$scratch/output" || fail 'healthy disk suppressed stopped-container report'

reset_fixture
bash "$here/sync-cihost-build-capacity-reclaim.sh" > "$scratch/install-output"
for file in cihost-build-capacity-reclaim.sh build-capacity-gate.sh; do
  cmp "$here/$file" "$DESTDIR/usr/local/libexec/zenoforge/$file" || fail "missing installed $file"
done
for unit in cihost-build-capacity-reclaim.service cihost-build-capacity-reclaim.timer; do
  cmp "$here/cihost-build-capacity/$unit" "$DESTDIR/etc/systemd/system/$unit" || fail "missing installed $unit"
done
grep -q '^enable --now cihost-build-capacity-reclaim.timer$' "$scratch/systemctl.log" || fail 'timer was not enabled and started'
grep -q '^start cihost-build-capacity-reclaim.service$' "$scratch/systemctl.log" || fail 'service was never run'
bash "$here/sync-cihost-build-capacity-reclaim.sh" --check > "$scratch/check-output"
for state in timer-enabled timer-active service-load service-result service-start; do
  saved="$(cat "$scratch/$state")"
  printf 'missing\n' > "$scratch/$state"
  if bash "$here/sync-cihost-build-capacity-reclaim.sh" --check > "$scratch/check-output" 2>&1; then
    fail "host check accepted $state missing or unhealthy"
  fi
  printf '%s\n' "$saved" > "$scratch/$state"
done
printf '0\n' > "$scratch/service-start"
if bash "$here/sync-cihost-build-capacity-reclaim.sh" --check > "$scratch/check-output" 2>&1; then
  fail 'host check accepted a service that never started'
fi
printf 'build capacity reclaim: PASS\n'
