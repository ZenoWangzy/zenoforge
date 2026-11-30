#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/verify-model-download"
rm -rf -- "$fixture"
mkdir -p "$fixture/bin" "$fixture/home"
printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/bin/java"
printf '#!/usr/bin/env bash\necho "curl: (22) The requested URL returned error: 500" >&2\nexit 22\n' > "$fixture/bin/curl"
chmod +x "$fixture/bin/java" "$fixture/bin/curl"
status=0
out="$(env -i PATH="$fixture/bin:/usr/bin:/bin" HOME="$fixture/home" CI=true TLA_HOME="$fixture/none" TLA_JAR_CACHE="$fixture/cache/tla2tools.jar" bash "$here/verify-model.test.sh" 2>&1)" || status=$?
(( status != 0 )) || { echo 'FAIL: a failed TLA download passed' >&2; exit 1; }
[[ "$out" == *'TLA tools download failed (network): https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar'* ]] || { printf 'FAIL: no network message: %s\n' "$out" >&2; exit 1; }
printf 'PASS: TLA download failure names the network\n'
