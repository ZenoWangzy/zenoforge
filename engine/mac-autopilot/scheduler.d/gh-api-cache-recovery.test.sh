#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd -- "$script_dir/../../.." && pwd -P)"
fixture="$test_env_root/gh-api-cache"
mkdir -p "$fixture/autopi"
trap 'rm -rf -- "$test_env_root"' EXIT

A="$fixture/autopi"
HERE="$repo_root/engine/mac-autopilot"
LOG="$A/scheduler.log"
STAMP=fixture
source "$repo_root/engine/lib.d/gh-tick-cache.sh"
source "$script_dir/core.sh"
source "$script_dir/tick-census.sh"

GH_PAYLOAD='[{"number":42,"head":{"sha":"abc","ref":"feature"},"base":{"ref":"main"},"user":{"login":"owner"},"labels":[],"draft":false,"title":"fixture"}]'
GH_MODE=success
gh() {
  printf '%s\n' "$*" >> "$GH_CALLS"
  if [[ "$*" == *If-None-Match* ]]; then
    printf 'HTTP/2 304 Not Modified\r\n\r\n'
    return 1
  fi
  if [[ "$GH_MODE" == failure ]]; then
    printf 'HTTP/2 503 Service Unavailable\r\n\r\n'
    return 1
  fi
  printf 'HTTP/2 200 OK\r\nETag: "fresh"\r\n\r\n%s\n' "$GH_PAYLOAD"
}
fail() { printf 'not ok - gh api cache recovery: %s\n' "$*" >&2; exit 1; }
prepare_case() {
  local name="$1" body="$2" case_dir="$fixture/$1"
  mkdir -p "$case_dir/etag" "$case_dir/tick"
  GH_ETAG_DIR="$case_dir/etag"
  GH_TICK_CACHE_DIR="$case_dir/tick"
  GH_CALLS="$case_dir/calls"
  export GH_ETAG_DIR GH_TICK_CACHE_DIR GH_CALLS
  printf '"stale"\n' > "$GH_ETAG_DIR/open-prs.etag"
  [[ "$body" == absent ]] || printf '%s' "$body" > "$GH_ETAG_DIR/open-prs.body"
  : > "$GH_CALLS"
}

prepare_case missing-body absent
if census="$(tick_prs_fetch)"; then :; else fail '304 without a body did not recover'; fi
jqf -e 'type == "array" and .[0].number == 42' <<< "$census" >/dev/null \
  || fail 'missing-body recovery returned an invalid census'
[[ "$(wc -l < "$GH_CALLS" | tr -d ' ')" == 2 ]] \
  || fail 'missing-body recovery did not make one unconditional retry'
[[ "$(grep -cF 'If-None-Match' "$GH_CALLS")" == 1 ]] \
  || fail 'missing-body recovery kept the validator on its retry'

prepare_case invalid-body '{broken'
if census="$(tick_prs_fetch)"; then :; else fail '304 with an invalid body did not recover'; fi
jqf -e 'type == "array" and .[0].number == 42' <<< "$census" >/dev/null \
  || fail 'invalid-body recovery returned an invalid census'
[[ "$(wc -l < "$GH_CALLS" | tr -d ' ')" == 2 ]] \
  || fail 'invalid-body recovery did not make one unconditional retry'

prepare_case valid-object-bodies absent
printf '"stale"\n' > "$GH_ETAG_DIR/object-list.etag"
printf '%s\n' '{"id":1}' '{"id":2}' > "$GH_ETAG_DIR/object-list.body"
if rows="$(gh_api_cached -p object-list 'repos/{owner}/{repo}/actions/runs?per_page=100' --jq '.workflow_runs[]')"; then :; else fail '304 with cached JSON objects did not return'; fi
[[ "$rows" == $'{"id":1}\n{"id":2}' ]] \
  || fail 'a valid JSONL page was treated as an unusable cache body'
[[ "$(wc -l < "$GH_CALLS" | tr -d ' ')" == 1 ]] \
  || fail 'a valid JSONL cache body triggered an unnecessary retry'

prepare_case valid-empty-query absent
: > "$GH_ETAG_DIR/open-prs.body"
if rows="$(gh_api_cached -p open-prs 'repos/{owner}/{repo}/actions/runs?status=queued' --jq '.workflow_runs[]')"; then :; else fail '304 with an empty jq result did not return'; fi
[[ -z "$rows" ]] || fail 'an empty jq cache result was replaced by a fetch'
[[ "$(wc -l < "$GH_CALLS" | tr -d ' ')" == 1 ]] \
  || fail 'an empty jq cache result triggered an unnecessary retry'

prepare_case wrong-shape '{}'
if census="$(tick_prs_fetch)"; then :; else fail '304 with a wrong-shaped census body did not recover'; fi
jqf -e 'type == "array" and .[0].number == 42' <<< "$census" >/dev/null \
  || fail 'wrong-shaped census recovery returned an invalid census'
[[ "$(wc -l < "$GH_CALLS" | tr -d ' ')" == 2 ]] \
  || fail 'wrong-shaped census body did not trigger one unconditional retry'

prepare_case failed-retry absent
GH_MODE=failure
TICK_PRS=''
rc=0
census="$(tick_prs 2>/dev/null)" || rc=$?
[[ "$rc" == 1 && -z "$census" && -z "$TICK_PRS" ]] \
  || fail 'a failed unconditional retry was treated as a census'
grep -Fq 'gh_api_cached: request failed rc=1 http=HTTP/2 503 Service Unavailable' "$LOG" \
  || fail 'a failed census did not report the HTTP status that ended its retry'
jqf -e -n --argjson census "${TICK_PRS:-[]}" '$census | type == "array"' >/dev/null \
  || fail 'an unavailable census did not have a valid JSON fallback'
[[ "$(wc -l < "$GH_CALLS" | tr -d ' ')" == 2 ]] \
  || fail 'failed recovery did not stop after its one unconditional retry'

prepare_case failed-cache-lock absent
flock() { return 23; }
rc=0
tick_prs_fetch >/dev/null 2>"$fixture/lock.err" || rc=$?
unset -f flock
[[ "$rc" == 1 ]] || fail 'a failed tick cache lock changed the census refusal'
grep -Fq 'gh_tick_cache_get: acquire lock failed rc=23 key=open-prs.json' "$fixture/lock.err" \
  || fail 'a failed tick cache lock did not report its cause'

prepare_case failed-without-tick-cache absent
GH_TICK_CACHE_DIR=''
rc=0
tick_prs_fetch >/dev/null 2>"$fixture/no-cache.err" || rc=$?
[[ "$rc" == 1 ]] || fail 'a failed uncached census changed its refusal'
grep -Fq 'gh_tick_cache_get: fetch failed without tick cache rc=1 fetch=gh_api_cached key=open-prs.json' "$fixture/no-cache.err" \
  || fail 'a failed uncached census did not report its cause'
printf 'ok - 304 cache recovery and census failure handling\n'
