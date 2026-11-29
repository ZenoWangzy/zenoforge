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
runner_calls="$test_env_root/runner-calls"; subissue_calls="$test_env_root/subissue-calls"
: > "$runner_calls"; : > "$subissue_calls"
full_subissue_page="$(jq -cn '[range(1; 101) | {number: .}]')"
export full_subissue_page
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

printf 'gh-key-cache.test.sh: pass\n'
