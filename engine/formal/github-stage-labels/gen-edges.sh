#!/usr/bin/env bash
set -euo pipefail
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ENGINE_DIR/test-env.sh"
source "$ENGINE_DIR/lib.sh"
stages="$(printf '%s\n' "${ALL_STATE_LABELS[@]}" on-hold tracker | LC_ALL=C sort -u | sed 's/.*/"&"/' | paste -sd, -)"
edges="$(for from in "${!ISSUE_TRANSITION_TABLE[@]}"; do
  for to in ${ISSUE_TRANSITION_TABLE[$from]}; do
    printf '%s\t%s\n' "$from" "$to"
  done
done | LC_ALL=C sort | awk -F '\t' 'NR > 1 { printf ",\n" } { printf "  <<\"%s\", \"%s\">>", $1, $2 } END { printf "\n" }')"
printf 'Stages == {%s}\nEdges == {\n%s\n}\n' "$stages" "$edges"
