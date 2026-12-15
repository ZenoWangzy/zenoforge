#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../test-env.sh"
engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
test_root="$test_env_root/gh-retry-stdout"
mkdir -p -- "$test_root/tmp"
export TMPDIR="$test_root/tmp"
test_cleanup() {
  rm -r -- "$test_root"
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap test_cleanup EXIT
test_bin="$test_root/bin"
mkdir -p -- "$test_bin"
cat > "$test_bin/gh" <<'FAKE_GH'
#!/usr/bin/env bash
count=0
[[ ! -r "$GH_RETRY_COUNT_FILE" ]] || count="$(cat "$GH_RETRY_COUNT_FILE")"
count=$((count + 1))
printf '%s\n' "$count" > "$GH_RETRY_COUNT_FILE"
case "$GH_RETRY_MODE:$count" in
  partial:1) printf '[{"number":1},'; exit 124 ;;
  partial:2) printf '[{"number":1},{"number":2}]'; exit 0 ;;
  partial-fail:1) printf '[{"number":1},'; exit 124 ;;
  partial-fail:2) printf '[{"number":2},'; exit 124 ;;
  single-fail:*) printf '{"partial":'; exit 17 ;;
  *) printf 'unexpected fake gh call: %s\n' "$*" >&2; exit 90 ;;
esac
FAKE_GH
chmod +x -- "$test_bin/gh"
printf '%s\n' 0 > "$test_root/count"

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok - %s\n' "$name"
  else
    printf 'not ok - %s (expected %s, got %s)\n' "$name" "$expected" "$actual" >&2
    FAILURES=1
  fi
}

assert_file_eq() {
  if cmp -s "$2" "$3"; then
    printf 'ok - %s\n' "$1"
  else
    printf 'not ok - %s\n' "$1" >&2
    FAILURES=1
  fi
}

FAILURES=0

gh_case() {
  local mode="$1" output="$2"
  shift 2
  if PATH="$test_bin:$PATH" GH_RETRY_MODE="$mode" GH_RETRY_COUNT_FILE="$test_root/count" \
    GH_CALL_TIMEOUT_SEC=1 ZF_GH_RETRY_MAX_ATTEMPTS=2 ZF_GH_RETRY_BACKOFF_SECONDS=0 \
    bash -c 'source "$1/lib.sh"; shift; gh "$@"' _ "$engine_dir" "$@" \
    > "$output" 2> "$test_root/$mode.stderr"; then
    GH_CASE_STATUS=0
  else
    GH_CASE_STATUS=$?
  fi
  GH_CASE_COUNT="$(cat "$test_root/count")"
}

printf '%s' '[{"number":1},{"number":2}]' > "$test_root/expected.json"
printf '%s\n' 0 > "$test_root/count"
gh_case partial "$test_root/partial.out" api --paginate 'repos/test/repo/issues?state=all&per_page=100'
assert_eq 'a paginated read recovers after partial JSON' 0 "$GH_CASE_STATUS"
assert_eq 'a paginated read retries once' 2 "$GH_CASE_COUNT"
assert_file_eq 'a paginated read returns only the complete JSON array' "$test_root/expected.json" "$test_root/partial.out"

printf '%s\n' 0 > "$test_root/count"
gh_case partial-fail "$test_root/partial-fail.out" api --paginate 'repos/test/repo/issues?state=all&per_page=100'
assert_eq 'an exhausted paginated read preserves its failure' 124 "$GH_CASE_STATUS"
assert_eq 'an exhausted paginated read uses both attempts' 2 "$GH_CASE_COUNT"
printf '%s' '[{"number":2},' > "$test_root/expected-last-failure.json"
assert_file_eq 'an exhausted paginated read returns only the last attempt stdout' "$test_root/expected-last-failure.json" "$test_root/partial-fail.out"

printf '%s\n' 0 > "$test_root/count"
gh_case single-fail "$test_root/single-fail.out" api repos/test/repo/issues/999/comments --method POST --raw-field body=test
assert_eq 'a failed single-call write preserves its status' 17 "$GH_CASE_STATUS"
assert_eq 'a failed single-call write is not retried' 1 "$GH_CASE_COUNT"
printf '%s' '{"partial":' > "$test_root/expected-single-failure.json"
assert_file_eq 'a failed single call preserves origin main stdout' "$test_root/expected-single-failure.json" "$test_root/single-fail.out"

removed_file="$test_root/removed-before-cleanup"
: > "$removed_file"
rm -- "$removed_file"
if bash -e -c 'source "$1/lib.d/transport.sh"; _gh_cleanup_temp_files "$2"' _ "$engine_dir" "$removed_file"; then
  cleanup_missing_status=0
else
  cleanup_missing_status=$?
fi
assert_eq 'cleanup succeeds under errexit when a temp file was already deleted' 0 "$cleanup_missing_status"

[[ "$FAILURES" == 0 ]]
