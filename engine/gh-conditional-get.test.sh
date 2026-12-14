#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_dir="$(cd -- "$engine_dir/.." && pwd -P)"
test_root="$test_env_root/gh-conditional-get"
mkdir -p "$test_root/bin"
export GH_CALLS="$test_root/calls" GH_FAKE_MODE=initial
cat > "$test_root/bin/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -euo pipefail
args=("$@")
method=GET conditional= include=0 paginate=0 endpoint="${args[1]:-}"
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    -X|--method) i=$((i + 1)); method="${args[$i]}" ;;
    --method=*) method="${args[$i]#*=}" ;;
    -X?*) method="${args[$i]#-X}" ;;
    -H|--header)
      i=$((i + 1))
      case "${args[$i]}" in
        [Ii][Ff]-[Nn][Oo][Nn][Ee]-[Mm][Aa][Tt][Cc][Hh]:*) conditional="${args[$i]#*:}" ;;
      esac
      ;;
    -i|--include) include=1 ;;
    --paginate) paginate=1 ;;
  esac
done
printf '%s|%s|%s|%s\n' "$method" "$conditional" "$paginate" "$GH_FAKE_MODE" >> "$GH_CALLS"
respond() {
  local status="$1" etag="$2" body="$3"
  if [[ "$include" == 1 ]]; then
    printf 'HTTP/2 %s %s\r\n' "$status" "$([[ "$status" == 200 ]] && echo OK || echo 'Not Modified')"
    [[ -z "$etag" ]] || printf 'ETag: %s\r\n' "$etag"
    printf 'Content-Type: application/json\r\n\r\n'
    [[ -z "$body" ]] || printf '%s\n' "$body"
  else
    [[ -z "$body" ]] || printf '%s\n' "$body"
  fi
  [[ "$status" != 304 ]]
}
case "$GH_FAKE_MODE" in
  initial) respond 200 '"v1"' '{"value":"one"}' ;;
  not-modified) respond 304 '' '' ;;
  replace) respond 200 '"v2"' '{"value":"two"}' ;;
  stub-sensitive)
    if [[ -n "$conditional" ]]; then respond 304 '' ''; else respond 200 '"v2"' '{"value":"two"}'; fi
    ;;
  write)
    if [[ -n "$conditional" ]]; then respond 304 '' ''; else respond 200 '"write"' "{\"method\":\"$method\"}"; fi
    ;;
  paginate)
    if [[ -n "$conditional" ]]; then respond 304 '' ''; else respond 200 '"page"' '{"value":"pages"}'; fi
    ;;
  sub-issues-initial) respond 200 '"sub-v1"' '[{"number":77,"state":"open"}]' ;;
  sub-issues-not-modified) respond 304 '' '' ;;
  cache-miss-retry)
    if [[ -n "$conditional" ]]; then respond 304 '' ''; else respond 200 '"fresh"' '{"value":"fresh"}'; fi
    ;;
  cache-key-mismatch-retry)
    if [[ -n "$conditional" ]]; then
      printf '%s\n%s\n\n%s' 'api repos/other/repo/wrong-key' '"other"' '{"value":"other"}' > "$GH_FAKE_CACHE_FILE"
      respond 304 '' ''
    else
      respond 200 '"fresh"' '{"value":"fresh"}'
    fi
    ;;
  *) exit 97 ;;
esac
FAKE_GH
chmod +x "$test_root/bin/gh"
export PATH="$test_root/bin:$PATH" ZF_ENGINE_DIR="$engine_dir" ZF_REPO_DIR="$repo_dir"
if ! preserved_gh="$(ZF_AGENT_TEST_MODE=1 bash -c 'gh() { printf preserved; }; source "$1"; gh' _ "$engine_dir/lib.d/transport.sh" 2>/dev/null)"; then
  echo 'gh-conditional-get.test.sh: transport replaced a caller gh function' >&2
  exit 1
fi
[[ "$preserved_gh" == preserved ]] || { echo 'gh-conditional-get.test.sh: transport replaced a caller gh function' >&2; exit 1; }
source "$engine_dir/lib.sh"

stub_response="$(gh api repos/example/repo/stub-mode)"
[[ "$stub_response" == '{"value":"one"}' ]] || { echo "gh-conditional-get.test.sh: unexpected stub-mode first body: $stub_response" >&2; exit 1; }
export GH_FAKE_MODE=stub-sensitive
stub_response="$(gh api repos/example/repo/stub-mode)"
[[ "$stub_response" == '{"value":"two"}' ]] || { echo "gh-conditional-get.test.sh: test-mode cache used a stub response: $stub_response" >&2; exit 1; }
grep -Fqx 'GET||0|stub-sensitive' "$GH_CALLS" || { echo 'gh-conditional-get.test.sh: test mode sent a conditional request to the stub' >&2; exit 1; }

unset ZF_AGENT_TEST_MODE
export GH_FAKE_MODE=initial
endpoint='repos/example/repo/items'
first="$(gh api "$endpoint")"
[[ "$first" == '{"value":"one"}' ]] || { echo "gh-conditional-get.test.sh: unexpected first body: $first" >&2; exit 1; }
export GH_FAKE_MODE=not-modified
second="$(gh api "$endpoint")" || { echo 'gh-conditional-get.test.sh: a cached 304 must succeed' >&2; exit 1; }
[[ "$second" == "$first" ]] || { echo "gh-conditional-get.test.sh: 304 returned $second" >&2; exit 1; }
grep -Fqx 'GET| "v1"|0|not-modified' "$GH_CALLS" || { echo 'gh-conditional-get.test.sh: GET did not send the cached ETag' >&2; exit 1; }

export GH_FAKE_MODE=replace
replaced="$(gh api "$endpoint")"
[[ "$replaced" == '{"value":"two"}' ]] || { echo "gh-conditional-get.test.sh: 200 did not replace the body: $replaced" >&2; exit 1; }
export GH_FAKE_MODE=not-modified
revalidated="$(gh api "$endpoint")"
[[ "$revalidated" == "$replaced" ]] || { echo "gh-conditional-get.test.sh: replacement body was not reused: $revalidated" >&2; exit 1; }
grep -Fqx 'GET| "v2"|0|not-modified' "$GH_CALLS" || { echo 'gh-conditional-get.test.sh: replaced response did not update the ETag' >&2; exit 1; }

test_304_cache_body_miss_retries_without_etag() {
  printf '%s\n' 'case test_304_cache_body_miss_retries_without_etag'
  local miss_endpoint='repos/example/repo/cache-miss-body' miss_key miss_hash miss_cache call_start body
  printf -v miss_key '%q ' api "$miss_endpoint"
  miss_hash="$(printf '%s' "$miss_key" | sha256sum)"
  miss_hash="${miss_hash%% *}"
  miss_cache="$AGENT_HOME/state/gh-api-etag/$miss_hash.response"
  mkdir -p "${miss_cache%/*}"
  printf '%s\n%s\n\n' "$miss_key" '"dangling"' > "$miss_cache"
  call_start="$(wc -l < "$GH_CALLS")"
  export GH_FAKE_MODE=cache-miss-retry
  body="$(gh api "$miss_endpoint")" || { echo 'gh-conditional-get.test.sh: 304 cache miss did not recover' >&2; return 1; }
  [[ "$body" == '{"value":"fresh"}' ]] || { echo "gh-conditional-get.test.sh: 304 cache miss returned $body" >&2; return 1; }
  [[ "$(sed -n "$((call_start + 1)),$((call_start + 2))p" "$GH_CALLS")" == $'GET| "dangling"|0|cache-miss-retry\nGET||0|cache-miss-retry' ]] \
    || { echo 'gh-conditional-get.test.sh: 304 cache miss did not retry exactly once without ETag' >&2; return 1; }
}
test_304_cache_body_miss_retries_without_etag

test_304_cache_key_mismatch_retries_without_etag() {
  printf '%s\n' 'case test_304_cache_key_mismatch_retries_without_etag'
  local miss_endpoint='repos/example/repo/cache-miss-key' miss_key miss_hash miss_cache call_start body
  printf -v miss_key '%q ' api "$miss_endpoint"
  miss_hash="$(printf '%s' "$miss_key" | sha256sum)"
  miss_hash="${miss_hash%% *}"
  miss_cache="$AGENT_HOME/state/gh-api-etag/$miss_hash.response"
  mkdir -p "${miss_cache%/*}"
  printf '%s\n%s\n\n%s' "$miss_key" '"dangling"' '{"value":"stale"}' > "$miss_cache"
  export GH_FAKE_CACHE_FILE="$miss_cache" GH_FAKE_MODE=cache-key-mismatch-retry
  call_start="$(wc -l < "$GH_CALLS")"
  body="$(gh api "$miss_endpoint")" || { echo 'gh-conditional-get.test.sh: mismatched 304 cache did not recover' >&2; return 1; }
  [[ "$body" == '{"value":"fresh"}' ]] || { echo "gh-conditional-get.test.sh: mismatched 304 cache returned $body" >&2; return 1; }
  [[ "$(sed -n "$((call_start + 1)),$((call_start + 2))p" "$GH_CALLS")" == $'GET| "dangling"|0|cache-key-mismatch-retry\nGET||0|cache-key-mismatch-retry' ]] \
    || { echo 'gh-conditional-get.test.sh: mismatched 304 cache did not retry exactly once without ETag' >&2; return 1; }
}
test_304_cache_key_mismatch_retries_without_etag

for method in POST PATCH DELETE; do
  export GH_FAKE_MODE=write
  body="$(gh api "$endpoint" --method "$method")"
  [[ "$body" == "{\"method\":\"$method\"}" ]] || { echo "gh-conditional-get.test.sh: $method used a cached GET body: $body" >&2; exit 1; }
  grep -Fqx "$method||0|write" "$GH_CALLS" || { echo "gh-conditional-get.test.sh: $method sent If-None-Match" >&2; exit 1; }
done

export GH_FAKE_MODE=paginate
paginated="$(gh api "$endpoint" --paginate)"
[[ "$paginated" == '{"value":"pages"}' ]] || { echo "gh-conditional-get.test.sh: paginate used a cached body: $paginated" >&2; exit 1; }
grep -Fqx 'GET||1|paginate' "$GH_CALLS" || { echo 'gh-conditional-get.test.sh: --paginate sent If-None-Match' >&2; exit 1; }

export GH_KEY_CACHE_DIR="$test_root/subissue-key-cache" GH_KEY_CACHE_REPO=example/repo GH_FAKE_MODE=sub-issues-initial
first_children="$(gh_issue_subissues_cached example/repo 77)"
[[ "$first_children" == '[{"number":77,"state":"open"}]' ]] || { echo "gh-conditional-get.test.sh: unexpected sub-issue body: $first_children" >&2; exit 1; }
subissue_cache="$(gh_key_cache_file 'sub-issues:example/repo:77')"
sed '1s/.*/0/' "$subissue_cache" > "$subissue_cache.tmp"
mv "$subissue_cache.tmp" "$subissue_cache"
export GH_FAKE_MODE=sub-issues-not-modified
second_children="$(gh_issue_subissues_cached example/repo 77)" || { echo 'gh-conditional-get.test.sh: sub-issue refresh failed on 304' >&2; exit 1; }
[[ "$second_children" == "$first_children" ]] || { echo "gh-conditional-get.test.sh: 304 changed the sub-issue body: $second_children" >&2; exit 1; }
grep -Fqx 'GET| "sub-v1"|0|sub-issues-not-modified' "$GH_CALLS" || { echo 'gh-conditional-get.test.sh: sub-issue refresh did not send its cached ETag' >&2; exit 1; }
echo 'gh-conditional-get.test.sh: PASS'
