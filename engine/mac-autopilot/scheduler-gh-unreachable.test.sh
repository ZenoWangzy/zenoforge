#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/scheduler-gh-unreachable"
A="$fixture/autopi"
LOG="$A/scheduler.log"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
mkdir -p "$A/alerts" "$fixture/bin"
source "$script_dir/scheduler.d/core.sh"
source "$script_dir/scheduler.d/health-release.sh"

fail() { echo "not ok - $*" >&2; cat "$LOG" >&2; cat "$A/alerts/node-health.md" >&2 2>/dev/null || :; exit 1; }

cat > "$fixture/bin/real-gh" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  fail) printf 'dial tcp: connection timed out\n' >&2; exit 1 ;;
  tls-timeout) printf 'net/http: TLS handshake timeout\n' >&2; exit 1 ;;
  success) printf 'ok\n' ;;
  api)
    path="${!#}"
    [[ "$path" == */not-modified ]] || exit 2
    printf 'HTTP/2 304 Not Modified\n'; exit 1 ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$fixture/bin/real-gh"
export ZF_GH_REAL="$fixture/bin/real-gh" ZF_GH_MEASURE_FILE="$fixture/gh-calls.tsv" ZF_GH_MEASURE_UNIT=fixture.service
export PATH="$script_dir/../gh-measure/bin:$PATH"

"$script_dir/../gh-measure/bin/gh" success >/dev/null 2>&1
measure_snapshot="$(gh_measure_snapshot)"
"$script_dir/../gh-measure/bin/gh" fail >/dev/null 2>&1 || :
mv "$ZF_GH_MEASURE_FILE" "$ZF_GH_MEASURE_FILE.1"
for _ in 1 2 3 4; do "$script_dir/../gh-measure/bin/gh" fail >/dev/null 2>&1 || :; done
first="$(tail -n 1 "$ZF_GH_MEASURE_FILE.1" | cut -f1)"
log_gh_service_unreachable "$measure_snapshot"
grep -Fq "GitHub unreachable from this service: 5/5 gh calls failed since $first, last error connection" "$LOG" \
  || fail 'five consecutive gh failures did not produce the service-unreachable say line'
[[ "$(grep -c 'NODE-GITHUB-UNREACHABLE' "$A/alerts/node-health.md" || true)" == 1 ]] \
  || fail 'five consecutive gh failures did not raise one node-health alert'

log_gh_service_unreachable "$measure_snapshot"
[[ "$(grep -c 'NODE-GITHUB-UNREACHABLE' "$A/alerts/node-health.md" || true)" == 1 ]] \
  || fail 'the same service outage raised a second alert in the hour'
say_lines="$(grep -c 'GitHub unreachable from this service:' "$LOG" || true)"
"$script_dir/../gh-measure/bin/gh" success >/dev/null 2>&1
log_gh_service_unreachable "$measure_snapshot"
[[ "$(grep -c 'GitHub unreachable from this service:' "$LOG" || true)" == "$say_lines" ]] \
  || fail 'a successful gh call did not clear the service-unreachable condition'
[[ "$(grep -c 'NODE-GITHUB-UNREACHABLE' "$A/alerts/node-health.md" || true)" == 1 ]] \
  || fail 'a successful gh call raised another service-unreachable alert'

export ZF_GH_MEASURE_UNIT=fixture-http.service
http_snapshot="$(gh_measure_snapshot)"
for _ in 1 2 3 4 5 6; do
  "$script_dir/../gh-measure/bin/gh" api -i repos/o/r/issues/304/not-modified >/dev/null 2>&1 || :
done
[[ "$(tail -n 1 "$ZF_GH_MEASURE_FILE" | cut -f6,8)" == $'1\t304' ]] \
  || fail 'conditional HTTP 304 did not retain its nonzero exit and response class'
say_lines="$(grep -c 'GitHub unreachable from this service:' "$LOG" || true)"
log_gh_service_unreachable "$http_snapshot"
[[ "$(grep -c 'GitHub unreachable from this service:' "$LOG" || true)" == "$say_lines" ]] \
  || fail 'six 304 responses produced a service-unreachable line'
[[ "$(grep -c 'service=fixture-http.service' "$A/alerts/node-health.md" || true)" == 0 ]] \
  || fail 'six 304 responses raised a node-health alert'

export ZF_GH_MEASURE_UNIT=fixture-tls.service
tls_snapshot="$(gh_measure_snapshot)"
for _ in 1 2 3 4 5; do "$script_dir/../gh-measure/bin/gh" tls-timeout >/dev/null 2>&1 || :; done
[[ "$(tail -n 1 "$ZF_GH_MEASURE_FILE" | cut -f6,8)" == $'1\ttls' ]] \
  || fail 'TLS handshake timeout was not classified as a transport failure'
tls_first="$(tail -n 5 "$ZF_GH_MEASURE_FILE" | head -n 1 | cut -f1)"
log_gh_service_unreachable "$tls_snapshot"
grep -Fq "GitHub unreachable from this service: 5/5 gh calls failed since $tls_first, last error tls" "$LOG" \
  || fail 'five consecutive TLS timeouts did not produce the service-unreachable line'
[[ "$(grep -c 'service=fixture-tls.service' "$A/alerts/node-health.md" || true)" == 1 ]] \
  || fail 'five consecutive TLS timeouts did not raise one node-health alert'

unknown_calls="$fixture/unknown-unit.tsv"
unknown_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
for _ in 1 2 3 4 5; do printf '%s\t?\tfixture.sh\tpr view\t\t1\t5\tother\n' "$unknown_at" >> "$unknown_calls"; done
unknown_summary="$(python3 "$script_dir/../gh-measure/summary.py" service-failures "$unknown_calls" '?' 0:0:0)"
[[ -z "$unknown_summary" ]] || fail 'unknown service rows were combined into an outage'

echo 'ok - repeated service gh failures alert once per hour and recover after success'
