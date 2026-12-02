#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$root/engine/git-fetch-measure.sh"
t="$(mktemp -d)"
log="$t/calls.tsv"
git_fetch_measure_start "$log" 'git-fetch-measure.test.sh:8' main
trace="$ZF_GIT_FETCH_MEASURE_TRACE"
printf '%0123d' 0 > "$trace"
git_fetch_measure_finish 0
row="$(cat "$log")"
[[ "$(cut -f4,5,6,9,10,11 <<< "$row")" == $'git fetch\tmain\t0\tmiss\t123\tfetch' ]]
[[ "$(cut -f3 <<< "$row")" == 'git-fetch-measure.test.sh:8' ]]
echo 'git-fetch-measure.test.sh: PASS'
