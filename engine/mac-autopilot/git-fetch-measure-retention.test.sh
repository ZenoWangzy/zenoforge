#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/git-fetch-measure-retention"
export AGENT_HOME="$fixture/agent"
mkdir -p "$fixture/runtime/alerts" "$AGENT_HOME/logs" "$AGENT_HOME/measure"
A="$fixture/runtime"
LOG="$A/scheduler.log"
source "$here/scheduler.d/cleanup.sh"

fail() { printf 'git-fetch-measure-retention.test.sh: %s\n' "$*" >&2; exit 1; }

measure_file="$fixture/custom-git-fetch.tsv"
default_measure_file="$AGENT_HOME/measure/gh-calls.tsv"
ZF_GIT_MEASURE_FILE="$measure_file" ZF_GH_MEASURE_MAX_BYTES=3 rotate_logs
[[ ! -e "$measure_file" && ! -e "$measure_file.1" ]] || fail 'rotation changed a missing custom fetch-measurement file'

printf 'old-fetch-row\n' > "$measure_file"
printf 'old-traffic-row\n' > "$default_measure_file"
ZF_GIT_MEASURE_FILE="$measure_file" ZF_GH_MEASURE_MAX_BYTES=3 rotate_logs
[[ ! -e "$measure_file" && "$(cat "$measure_file.1")" == old-fetch-row ]] || fail 'rotation did not move the oversized custom fetch-measurement file'
[[ ! -e "$default_measure_file" && "$(cat "$default_measure_file.1")" == old-traffic-row ]] || fail 'rotation stopped bounding the default traffic log'

printf 'new-fetch-row\n' >> "$measure_file"
[[ "$(cat "$measure_file")" == new-fetch-row && "$(cat "$measure_file.1")" == old-fetch-row ]] || fail 'a later append did not create a fresh active file'

printf 'x\n' > "$measure_file"
ZF_GIT_MEASURE_FILE="$measure_file" ZF_GH_MEASURE_MAX_BYTES=3 rotate_logs
[[ -f "$measure_file" && "$(cat "$measure_file")" == x && "$(cat "$measure_file.1")" == old-fetch-row ]] \
  || fail 'rotation changed the under-limit custom fetch-measurement file'
