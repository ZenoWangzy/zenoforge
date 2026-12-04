#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/verify-model-download"
rm -rf -- "$fixture"
mkdir -p "$fixture/bin" "$fixture/home/.cache/zenoforge"
printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/bin/java"
chmod +x "$fixture/bin/java"
fail() { echo "verify-model-download.test.sh: $*" >&2; exit 1; }
run() {
  local body="$1"; shift
  printf '#!/usr/bin/env bash\n%s\n' "$body" > "$fixture/bin/curl"; chmod +x "$fixture/bin/curl"
  status=0
  out="$(env -i PATH="$fixture/bin:/usr/bin:/bin" HOME="$fixture/home" CI=true TLA_HOME="$fixture/none" "$@" bash "$here/verify-model.test.sh" 2>&1)" || status=$?
}
url=https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar

run 'echo "curl: (22) The requested URL returned error: 500" >&2; exit 22'
(( status != 0 )) || fail 'a failed TLA download passed'
[[ "$out" == *"TLA tools download failed (network): $url"* ]] || fail "no network message: $out"

run 'printf "not the jar" > "${@: -1}"; exit 0'
(( status != 0 )) || fail 'a checksum mismatch passed'
[[ "$out" == *"TLA tools checksum mismatch: $url"* ]] || fail "no checksum message: $out"

printf 'cached jar' > "$fixture/home/.cache/zenoforge/tla2tools-v1.7.4.jar"
sha="$(printf 'cached jar' | sha256sum | cut -d' ' -f1)"
run 'echo CURL_MUST_NOT_RUN >&2; exit 22' TLA_TEST_JAR_SHA="$sha"
[[ "$out" != *CURL_MUST_NOT_RUN* ]] || fail 'a cache hit at the default path downloaded again'
[[ "$out" != *'download failed'* ]] || fail "a cache hit reported a download failure: $out"

run 'printf "cached jar" > "${@: -1}"; exit 0' TLA_JAR_SHA="$sha"
[[ "$out" == *"TLA tools checksum mismatch: $url"* ]] || fail "TLA_JAR_SHA from the caller env was honored: $out"

printf 'PASS: TLA download failure, checksum mismatch and default cache hit are handled\n'
