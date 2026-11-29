#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.d/transport.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.d/gh-key-cache.sh"

production_status_fetch() {
  gh_timeout "$3" api "repos/$1/deployments/$2/statuses"
}

production_status_terminal() {
  jq -e 'type == "array" and length > 0
    and ((max_by(.created_at // "") | .state) | IN("failure", "error", "inactive"))' >/dev/null 2>&1
}

production_status_cacheable() {
  jq -e 'type == "array" and all(.[]; (.state | type == "string"))' >/dev/null 2>&1
}

repo="${1:-${ZF_REPO:?ZF_REPO is not set}}"
per_page="${2:-20}"
timeout_seconds="${RELEASE_GH_TIMEOUT_SECONDS:-30}"
status_cache_ttl="${ZF_PRODUCTION_DEPLOYMENT_STATUS_TTL_SECONDS:-}"
[[ "$per_page" =~ ^([1-9]|[1-9][0-9]|100)$ ]] || exit 64
deployments="$(gh_timeout "$timeout_seconds" api "repos/$repo/deployments?environment=production&per_page=$per_page")" || exit 1
jq -e 'type == "array" and all(.[]; (.id | type == "number") and (.sha | type == "string" and test("^[0-9a-f]{40}$")) and ((.payload // {}) | type == "object"))' \
  <<< "$deployments" >/dev/null || exit 1

tmpdir="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$tmpdir"' EXIT
records_file="$tmpdir/records.jsonl"
latest_file="$tmpdir/latest-status.json"
status_cache_dir="${ZF_PRODUCTION_DEPLOYMENT_CACHE_DIR:-}"
status_cache_repo="$(printf '%s' "$repo" | cksum | awk '{print $1}')"
if [[ -n "$status_cache_dir" ]] && ! mkdir -p -- "$status_cache_dir"; then status_cache_dir=""; fi
: > "$records_file"
while IFS= read -r deployment; do
  [[ -n "$deployment" ]] || continue
  id="$(jq -r '.id' <<< "$deployment")"
  status_cache_file=""
  if [[ -n "$status_cache_dir" ]]; then status_cache_file="$status_cache_dir/$status_cache_repo-$id.json"; fi
  if [[ -n "$status_cache_file" && -f "$status_cache_file" ]]; then
    statuses="$(cat "$status_cache_file")"
    jq -e 'type == "object" and .reader_failed == true' <<< "$statuses" >/dev/null && exit 1
  else
    status_cache_key="deployment-status-v2:$repo:$id"
    status_cache_ttl_value=forever
    status_cache_predicate=production_status_terminal
    if [[ -n "$status_cache_ttl" ]]; then
      status_cache_key="deployment-status-v3:$repo:$id"
      status_cache_ttl_value="$status_cache_ttl"
      status_cache_predicate=production_status_cacheable
    fi
    if ! statuses="$(gh_key_cache_get "$status_cache_key" "$status_cache_ttl_value" "$status_cache_predicate" production_status_fetch "$repo" "$id" "$timeout_seconds")"; then
      if [[ -n "$status_cache_file" ]]; then printf '{"reader_failed":true}\n' > "$status_cache_file.tmp.$BASHPID" && mv -f -- "$status_cache_file.tmp.$BASHPID" "$status_cache_file"; fi
      exit 1
    fi
    if [[ -n "$status_cache_file" ]]; then printf '%s\n' "$statuses" > "$status_cache_file.tmp.$BASHPID" && mv -f -- "$status_cache_file.tmp.$BASHPID" "$status_cache_file"; fi
  fi
  jq -e 'type == "array" and all(.[]; (.state | type == "string"))' <<< "$statuses" >/dev/null || exit 1
  jq -c 'max_by(.created_at // "") // empty' <<< "$statuses" > "$latest_file"
  [[ -s "$latest_file" ]] || continue
  jq -e '.state == "success"' "$latest_file" >/dev/null || continue
  jq -c --slurpfile status "$latest_file" \
    '{id,sha,created_at,success_at:$status[0].created_at,payload:(.payload // {})}' \
    <<< "$deployment" >> "$records_file"
done < <(jq -c '.[]' <<< "$deployments")

jq -cs '.' "$records_file"
