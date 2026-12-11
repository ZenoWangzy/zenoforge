#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
full="$("$HERE/replay.test.sh" 2>&1)" || { echo "$full"; exit 1; }
got="$(sed -n 's/^RESULT //p' <<< "$full")"
if [[ "$got" != "$(cat "$HERE/expected-replay.txt")" ]]; then
  echo 'REPLAY real queue, hold, recut and retry code: CHANGED' >&2
  grep -v '^RESULT ' <<< "$full" >&2 || :
  diff "$HERE/expected-replay.txt" <(echo "$got") >&2 || :
  exit 1
fi
echo 'REPLAY real queue, hold, recut and retry code: as expected'
