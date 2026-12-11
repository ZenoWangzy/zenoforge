#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$HERE/expected-replay.sh"
full="$("$HERE/replay.test.sh" 2>&1)" || { printf '%s\n' "$full"; exit 1; }
got="$(sed -n 's/^RESULT //p' <<<"$full")"
if [[ "$got" == "$EXPECTED_REPLAY" ]]; then echo 'REPLAY real quota hold and spend code: as expected'; else
  echo 'REPLAY real quota hold and spend code: CHANGED'; grep -v '^RESULT ' <<<"$full" || :; diff <(echo "$EXPECTED_REPLAY") <(echo "$got"); exit 1; fi
