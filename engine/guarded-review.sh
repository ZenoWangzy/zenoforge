#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ $# == 4 && $1 =~ ^(check|admit)$ && $2 =~ ^[1-9][0-9]*$ && $3 =~ ^[1-9][0-9]*$ && $4 =~ ^[0-9a-f]{40}$ ]] ||
  { echo 'usage: guarded-review.sh check|admit ISSUE PR HEAD' >&2; exit 64; }
mode=$1 issue=$2 pr=$3 head=$4
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
if [[ -z "${AGENT_HOME:-}" && "${BASH_SOURCE[0]}" == */engine-live/* ]]; then
  AGENT_HOME="${BASH_SOURCE[0]%/engine-live/*}"
fi
source "$engine/lib.sh"
if [[ "${ZF_AGENT_TEST_MODE:-0}" != 1 && ! "$engine" -ef "$AGENT_HOME/engine-live" ]]; then
  echo 'run guarded-review.sh on the installed controller' >&2
  exit 1
fi
if [[ "$mode" == admit ]]; then
  [[ "$DRY_RUN" == 0 && "${AGENT_DRY_RUN:-0}" == 0 ]] || { echo 'use check for a read-only run' >&2; exit 1; }
  agent_pipeline_write_guard guarded-review "$(state_file "$issue")"
  state_lock_take "$issue" admission_fd
fi
result="$(guarded_review_check "$issue" "$pr" "$head" "" "")"
if [[ "$mode" == admit && "$(jq -r .status <<<"$result")" == eligible ]]; then
  state_merge "$issue" ".run.evidence += $(jq -c .binding <<<"$result")"
  result="$(jq '.status="admitted"' <<<"$result")"
fi
printf '%s\n' "$result"
