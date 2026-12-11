#!/usr/bin/env bash
set -euo pipefail
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ENGINE_DIR/test-env.sh"
source "$ENGINE_DIR/lib.sh"
stages=(needs-triage ready-for-agent needs-advisor awaiting-release concluded wontfix)
reasons=(pipeline-advance merged-pr conclude:deployed close-not-planned main-red-revert reopened-by-human close-reconcile:completed unlabeled-rescue)
rows="$(for from in "${stages[@]}"; do
  for to in "${stages[@]}"; do
    for reason in "${reasons[@]}"; do
      if issue_transition_allowed "$from" "$to" "$reason"; then printf '%s\t%s\t%s\n' "$from" "$to" "$reason"; fi
    done
  done
done | LC_ALL=C sort | awk -F '\t' 'NR > 1 { printf ",\n" } { printf "  <<\"%s\", \"%s\", \"%s\">>", $1, $2, $3 } END { printf "\n" }')"
printf 'Allowed == {\n%s\n}\n' "$rows"
