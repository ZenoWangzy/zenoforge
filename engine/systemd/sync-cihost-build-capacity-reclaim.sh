#!/usr/bin/env bash
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
prefix="${DESTDIR:-}"
privilege=()
if (( EUID != 0 )); then privilege=(sudo); fi
service=cihost-build-capacity-reclaim.service
timer=cihost-build-capacity-reclaim.timer
check_host() {
  local started
  [[ -x "$prefix/usr/local/libexec/zenoforge/cihost-build-capacity-reclaim.sh" \
    && -r "$prefix/usr/local/libexec/zenoforge/build-capacity-gate.sh" ]] || {
    printf 'build-capacity host check: installed reclaimer is missing\n' >&2; return 1;
  }
  "${privilege[@]}" systemctl is-enabled --quiet "$timer" || return 1
  "${privilege[@]}" systemctl is-active --quiet "$timer" || return 1
  [[ "$("${privilege[@]}" systemctl show --property=LoadState --value "$service")" == loaded ]] || return 1
  [[ "$("${privilege[@]}" systemctl show --property=Result --value "$service")" == success ]] || return 1
  started="$("${privilege[@]}" systemctl show --property=InactiveExitTimestampMonotonic --value "$service")" || return 1
  [[ "$started" =~ ^[0-9]+$ ]] && (( started > 0 )) || return 1
  printf 'build-capacity host check: timer active; reclaim service installed and successful\n'
}
case "${1:-}" in
  --check) check_host; exit ;;
  '') ;;
  *) printf 'usage: sync-cihost-build-capacity-reclaim.sh [--check]\n' >&2; exit 2 ;;
esac
for file in cihost-build-capacity-reclaim.sh sync-cihost-build-capacity-reclaim.sh build-capacity-gate.sh; do
  "${privilege[@]}" install -D -m 0755 "$here/$file" "$prefix/usr/local/libexec/zenoforge/$file"
done
for unit in "$service" "$timer"; do
  "${privilege[@]}" install -D -m 0644 "$here/cihost-build-capacity/$unit" "$prefix/etc/systemd/system/$unit"
done
"${privilege[@]}" systemctl daemon-reload
"${privilege[@]}" systemctl enable --now "$timer"
"${privilege[@]}" systemctl start "$service"
check_host
