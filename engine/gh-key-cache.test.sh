#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$MODEL_POLICY_TEST_REPO/engine/lib.d/gh-key-cache.sh"
trap 'rm -rf -- "$test_env_root"' EXIT

export AGENT_HOME="$test_env_root/agent" REPO=fixture/repo
calls="$test_env_root/fetch-calls"

fetch_json() {
  printf 'fetch\n' >> "$calls"
  printf '%s\n' '{"items":[1,2]}'
}

valid_json() {
  jq -e 'type == "object" and (.items | type == "array")' >/dev/null
}

fail() {
  printf 'gh-key-cache.test.sh: %s\n' "$*" >&2
  exit 1
}

first="$(gh_key_cache_get items 600 valid_json fetch_json)"
second="$(gh_key_cache_get items 600 valid_json fetch_json)"
[[ "$first" == '{"items":[1,2]}' && "$second" == "$first" ]] || fail 'cached response changed'
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'fresh cache entry made another network call'

cache="$(gh_key_cache_file items)"
sed '1s/.*/0/' "$cache" > "$cache.tmp"
mv "$cache.tmp" "$cache"
third="$(gh_key_cache_get items 600 valid_json fetch_json)"
[[ "$third" == "$first" && "$(wc -l < "$calls")" == 2 ]] || fail 'expired cache entry did not refresh'

gh_key_cache_invalidate items
fourth="$(gh_key_cache_get items 600 valid_json fetch_json)"
[[ "$fourth" == "$first" && "$(wc -l < "$calls")" == 3 ]] || fail 'invalidated cache entry was reused'

GH_KEY_CACHE_DIR="$test_env_root/shared-read-cache"; export GH_KEY_CACHE_DIR
runner_calls="$test_env_root/runner-calls"; subissue_calls="$test_env_root/subissue-calls"; blocked_by_calls="$test_env_root/blocked-by-calls"
: > "$runner_calls"; : > "$subissue_calls"; : > "$blocked_by_calls"
full_subissue_page="$(jq -cn '[range(1; 101) | {number: .}]')"
full_blocked_by_page="$(jq -cn '[range(1; 101) | {issue_number: .}]')"
export full_subissue_page full_blocked_by_page blocked_by_calls
gh() {
  case "$*" in
    'api --paginate repos/fixture/repo/actions/runners?per_page=100')
      echo runner >> "$runner_calls"
      printf '%s\n' '{"runners":[{"name":"fixture","status":"online"}]}' ;;
    'api repos/fixture/repo/issues/9/sub_issues?per_page=100')
      printf '%s\n' "$*" >> "$subissue_calls"
      printf '%s\n' '[{"number":10,"state":"open"}]' ;;
    'api repos/fixture/repo/issues/10/sub_issues?per_page=100')
      printf '%s\n' "$*" >> "$subissue_calls"
      printf '%s\n' "$full_subissue_page" ;;
    'api repos/fixture/repo/issues/10/sub_issues?per_page=100 --paginate')
      printf '%s\n' "$*" >> "$subissue_calls"
      printf '%s\n%s\n' "$full_subissue_page" '[{"number":101}]' ;;
    'api repos/fixture/repo/issues/11/dependencies/blocked_by?per_page=100')
      printf '%s\n' "$*" >> "$blocked_by_calls"
      printf '%s\n' '[{"issue_number":42}]' ;;
    'api repos/fixture/repo/issues/12/dependencies/blocked_by?per_page=100')
      printf '%s\n' "$*" >> "$blocked_by_calls"
      printf '%s\n' "$full_blocked_by_page" ;;
    'api --paginate repos/fixture/repo/issues/12/dependencies/blocked_by?per_page=100')
      printf '%s\n' "$*" >> "$blocked_by_calls"
      printf '%s\n%s\n' "$full_blocked_by_page" '[{"issue_number":101}]' ;;
    *) return 97 ;;
  esac
}
export -f gh
runner_first="$(gh_runners_cached fixture/repo)"
runner_second="$(bash "$(dirname -- "${BASH_SOURCE[0]}")/bin/gh-key-cache-read" runners fixture/repo)"
[[ "$(wc -l < "$runner_calls")" == 1 ]] || fail 'runner cache wrapper repeated a read inside its TTL'
jq -se 'length == 1 and .[0].runners[0].name == "fixture"' <<<"$runner_first" >/dev/null || fail 'runner cache returned malformed pages'
jq -e '.[0].name == "fixture"' <<<"$runner_second" >/dev/null || fail 'runner reader did not return normalized rows'
children_first="$(gh_issue_subissues_cached fixture/repo 9)"
children_second="$(bash "$(dirname -- "${BASH_SOURCE[0]}")/bin/gh-key-cache-read" sub-issues fixture/repo 9)"
[[ "$(wc -l < "$subissue_calls")" == 1 ]] || fail 'sub-issue cache wrapper repeated a read inside its TTL'
grep -Fqx 'api repos/fixture/repo/issues/9/sub_issues?per_page=100' "$subissue_calls" || fail 'sub-issue first page used --paginate'
[[ "$children_first" == '[{"number":10,"state":"open"}]' ]] || fail 'sub-issue first page returned the wrong children'
[[ "$children_first" == "$children_second" ]] || fail 'sub-issue reader did not reuse the shared cache'
all_children="$(gh_issue_subissues_cached fixture/repo 10)"
jq -e 'length == 101 and .[0].number == 1 and .[99].number == 100 and .[100].number == 101' <<<"$all_children" >/dev/null || fail 'sub-issue pagination fallback lost rows'
[[ "$(wc -l < "$subissue_calls")" == 3 ]] || fail '100-row first page did not make exactly two calls'
grep -Fqx 'api repos/fixture/repo/issues/10/sub_issues?per_page=100' "$subissue_calls" || fail '100-row first page was not fetched without --paginate'
grep -Fqx 'api repos/fixture/repo/issues/10/sub_issues?per_page=100 --paginate' "$subissue_calls" || fail '100-row first page did not trigger the pagination fallback'
blocked_by_short="$(gh_issue_blocked_by_cached fixture/repo 11)"
blocked_by_short_cached="$(bash -c 'source "$1/engine/lib.d/gh-key-cache.sh"; gh_issue_blocked_by_cached fixture/repo 11' _ "$MODEL_POLICY_TEST_REPO")"
[[ "$blocked_by_short" == '[{"issue_number":42}]' && "$blocked_by_short_cached" == "$blocked_by_short" ]] || fail 'blocked-by cache changed a short dependency list'
[[ "$(wc -l < "$blocked_by_calls")" == 1 ]] || fail 'short blocked-by list did not reuse its cache entry'
grep -Fqx 'api repos/fixture/repo/issues/11/dependencies/blocked_by?per_page=100' "$blocked_by_calls" || fail 'short blocked-by list used the wrong first-page request'
all_blocked_by="$(gh_issue_blocked_by_cached fixture/repo 12)"
all_blocked_by_cached="$(bash -c 'source "$1/engine/lib.d/gh-key-cache.sh"; gh_issue_blocked_by_cached fixture/repo 12' _ "$MODEL_POLICY_TEST_REPO")"
jq -e 'length == 101 and .[0].issue_number == 1 and .[99].issue_number == 100 and .[100].issue_number == 101' <<<"$all_blocked_by" >/dev/null || fail 'blocked-by pagination lost dependency rows'
[[ "$all_blocked_by" == "$all_blocked_by_cached" ]] || fail 'blocked-by cache did not reuse the complete dependency list'
[[ "$(wc -l < "$blocked_by_calls")" == 3 ]] || fail 'full blocked-by page did not make exactly two requests or the cache repeated a read'
grep -Fqx 'api repos/fixture/repo/issues/12/dependencies/blocked_by?per_page=100' "$blocked_by_calls" || fail 'full blocked-by first page was fetched with --paginate'
grep -Fqx 'api --paginate repos/fixture/repo/issues/12/dependencies/blocked_by?per_page=100' "$blocked_by_calls" || fail 'full blocked-by first page did not trigger pagination'
blocked_by_cache="$(gh_key_cache_file 'blocked-by:fixture/repo:12')"
[[ "$(tail -n +2 "$blocked_by_cache")" == "$all_blocked_by" ]] || fail 'blocked-by cache did not store one normalized dependency array'

cleanup_cache="$test_env_root/cleanup-cache"; export GH_KEY_CACHE_DIR="$cleanup_cache" NOW_EPOCH=100000
cleanup_calls="$test_env_root/cleanup-calls"; : > "$cleanup_calls"
fetch_cleanup_json() {
  printf 'fetch\n' >> "$cleanup_calls"
  printf '%s\n' '{"items":[3]}'
}
set_cache_header() {
  local file="$1" header="$2" tmp
  tmp="$file.rewrite"
  { printf '%s\n' "$header"; tail -n +2 "$file"; } > "$tmp"
  mv "$tmp" "$file"
}
seed_cache_entry() {
  local key="$1" ttl="$2"
  gh_key_cache_get "$key" "$ttl" valid_json fetch_cleanup_json >/dev/null
  printf 'generation\n' > "$(gh_key_cache_file "$key").generation"
  printf '%s\n' "$(gh_key_cache_file "$key")"
}
immutable_old="$(seed_cache_entry immutable-old forever)"
ttl_expired="$(seed_cache_entry ttl-expired 10)"
ttl_fresh="$(seed_cache_entry ttl-fresh 600)"
legacy_expired="$(seed_cache_entry legacy-expired 10)"
legacy_fresh="$(seed_cache_entry legacy-fresh 600)"
locked_old="$(seed_cache_entry locked-old forever)"
set_cache_header "$immutable_old" "$((NOW_EPOCH - 2592001)) forever"
set_cache_header "$ttl_expired" "$((NOW_EPOCH - 11)) 10"
set_cache_header "$ttl_fresh" "$((NOW_EPOCH - 10)) 600"
set_cache_header "$legacy_expired" "$((NOW_EPOCH - 601))"
set_cache_header "$legacy_fresh" "$((NOW_EPOCH - 10))"
set_cache_header "$locked_old" "$((NOW_EPOCH - 2592001)) forever"
NOW_EPOCH=200000
export NOW_EPOCH
set_cache_header "$ttl_fresh" "$((NOW_EPOCH - 10)) 600"
set_cache_header "$legacy_fresh" "$((NOW_EPOCH - 10))"
exec {locked_fd}>>"$locked_old.lock"
flock -x "$locked_fd"
gh_key_cache_get cleanup-trigger 600 valid_json fetch_cleanup_json >/dev/null
flock -u "$locked_fd"
exec {locked_fd}>&-
[[ ! -e "$immutable_old" && ! -e "$immutable_old.generation" && ! -e "$immutable_old.lock" ]] || fail 'old immutable cache entry or sidecars survived cleanup'
[[ ! -e "$ttl_expired" && ! -e "$ttl_expired.generation" && ! -e "$ttl_expired.lock" ]] || fail 'expired TTL cache entry or sidecars survived cleanup'
[[ ! -e "$legacy_expired" && ! -e "$legacy_expired.generation" && ! -e "$legacy_expired.lock" ]] || fail 'expired legacy cache entry or sidecars survived cleanup'
[[ -s "$ttl_fresh" && -s "$ttl_fresh.generation" && -e "$ttl_fresh.lock" ]] || fail 'fresh cache entry or sidecars were removed'
[[ -s "$legacy_fresh" && -s "$legacy_fresh.generation" && -e "$legacy_fresh.lock" ]] || fail 'fresh legacy cache entry or sidecars were removed'
[[ -s "$locked_old" && -s "$locked_old.generation" && -e "$locked_old.lock" ]] || fail 'a cache entry locked by a reader or writer was removed'
cleanup_fetches_before="$(wc -l < "$cleanup_calls")"
refetched="$(gh_key_cache_get ttl-expired 10 valid_json fetch_cleanup_json)"
jq -e '.items == [3]' <<<"$refetched" >/dev/null || fail 'cache miss did not fetch and validate the response'
[[ "$(wc -l < "$cleanup_calls")" == "$((cleanup_fetches_before + 1))" ]] || fail 'cache miss did not fetch once after cleanup'
cached_after_refetch="$(gh_key_cache_get ttl-expired 10 valid_json fetch_cleanup_json)"
[[ "$cached_after_refetch" == "$refetched" && "$(wc -l < "$cleanup_calls")" == "$((cleanup_fetches_before + 1))" ]] || fail 'validated response was not cached after cleanup'

printf 'gh-key-cache.test.sh: pass\n'
