#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"

work="$test_env_root/production-deployment-read-$BASHPID"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
reader="$script_dir/production-deployment-read.sh"
repo="owner/repo"
mkdir -p "$work/bin" "$work/fixtures" "$work/cache"
export FAKE_GH_DIR="$work/fixtures" FAKE_GH_LOG="$work/status-calls.log"
export GH_KEY_CACHE_DIR="$work/cache" GH_KEY_CACHE_REPO="$repo" NOW_EPOCH=1000
export ZF_PRODUCTION_DEPLOYMENT_STATUS_TTL_SECONDS=300
unset ZF_PRODUCTION_DEPLOYMENT_CACHE_DIR GH_TICK_CACHE_DIR
: > "$FAKE_GH_LOG"

cat > "$work/bin/gh" <<'SH'
#!/usr/bin/env bash
[[ "$1" == api ]] || exit 1
case "$2" in
  repos/*/deployments\?*) cat "$FAKE_GH_DIR/deployments.json" ;;
  repos/*/deployments/*/statuses)
    id="${2#*/deployments/}"
    id="${id%/statuses}"
    printf '%s\n' "$id" >> "$FAKE_GH_LOG"
    cat "$FAKE_GH_DIR/status-$id.json"
    ;;
  *) exit 1 ;;
esac
SH
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH"

write_fixture() {
  local id="$1" state="$2"
  jq -n --arg id "$id" --arg sha "0123456789012345678901234567890123456789" \
    '[{id:($id | tonumber),sha:$sha,payload:{}}]' > "$FAKE_GH_DIR/deployments.json"
  jq -n --arg state "$state" '[{state:$state,created_at:"2026-11-28T00:00:00Z"}]' \
    > "$FAKE_GH_DIR/status-$id.json"
}

read_records() {
  bash "$reader" "$repo"
}

expect_calls() {
  local expected="$1" actual
  actual="$(wc -l < "$FAKE_GH_LOG")"
  [[ "$actual" == "$expected" ]] || {
    printf 'expected %s status calls, got %s\n' "$expected" "$actual" >&2
    exit 1
  }
}

write_fixture 66 in_progress
read_records | jq -e 'length == 0' >/dev/null
read_records | jq -e 'length == 0' >/dev/null
expect_calls 1

write_fixture 77 success
read_records | jq -e 'length == 1 and .[0].id == 77' >/dev/null
read_records | jq -e 'length == 1 and .[0].id == 77' >/dev/null
expect_calls 2

write_fixture 88 success
read_records | jq -e 'length == 1 and .[0].id == 88' >/dev/null
read_records | jq -e 'length == 1 and .[0].id == 88' >/dev/null
expect_calls 3

write_fixture 88 inactive
NOW_EPOCH=1301 read_records | jq -e 'length == 0' >/dev/null
expect_calls 4

echo "production-deployment-read.test.sh: ok"
