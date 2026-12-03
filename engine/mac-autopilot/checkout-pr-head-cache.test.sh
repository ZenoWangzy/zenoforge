#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/.." && pwd -P)"
fixture="$test_env_root/checkout-pr-head-cache"
mkdir -p "$fixture"
source "$engine_dir/mac-autopilot/scheduler.d/clones.sh"

fail() { echo "checkout-pr-head-cache.test.sh: $*" >&2; exit 1; }
fetch_count() { wc -l < "$1" | tr -d '[:space:]'; }

git init -q --bare "$fixture/origin.git"
git init -q -b main "$fixture/source"
git -C "$fixture/source" config user.name t
git -C "$fixture/source" config user.email t@example.invalid
git -C "$fixture/source" remote add origin "$fixture/origin.git"
printf 'base\n' > "$fixture/source/base.txt"
git -C "$fixture/source" add base.txt
git -C "$fixture/source" commit -qm base
git -C "$fixture/source" push -q origin main
git --git-dir="$fixture/origin.git" symbolic-ref HEAD refs/heads/main
git -C "$fixture/source" commit -q --allow-empty -m pr-head-one
pr_head_one="$(git -C "$fixture/source" rev-parse HEAD)"
git -C "$fixture/source" push -q origin "$pr_head_one:refs/fixture/pr-head-one"
git --git-dir="$fixture/origin.git" update-ref refs/pull/40/head "$pr_head_one"
git clone -q --no-local "$fixture/origin.git" "$fixture/shared-checkout"

real_git="$(command -v git)"
fetch_log="$fixture/upstream-fetches"
local_fetch_log="$fixture/local-cache-fetches"
: > "$fetch_log"
: > "$local_fetch_log"
mkdir -p "$fixture/bin"
cat > "$fixture/bin/git" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == -C && "${3:-}" == fetch && "${4:-}" == -q ]]; then
  if [[ "${2:-}" == "$CACHE_TEST_SHARED" \
    && ( "${5:-}" == origin || "${6:-}" == origin ) ]]; then
    printf '%s\n' upstream >> "$CACHE_TEST_FETCH_LOG"
    if [[ -n "${CACHE_TEST_DRIFT_FILE:-}" && -e "$CACHE_TEST_DRIFT_FILE" ]]; then
      mv "$CACHE_TEST_DRIFT_FILE" "$CACHE_TEST_DRIFT_FILE.used"
      "$CACHE_TEST_REAL_GIT" --git-dir="$CACHE_TEST_ORIGIN" update-ref refs/pull/40/head "$CACHE_TEST_DRIFT_TO"
    fi
  elif [[ "${5:-}" == "$CACHE_TEST_SHARED" ]]; then
    printf '%s\n' local >> "$CACHE_TEST_LOCAL_FETCH_LOG"
  fi
fi
exec "$CACHE_TEST_REAL_GIT" "$@"
SH
chmod +x "$fixture/bin/git"
export CACHE_TEST_SHARED="$fixture/shared-checkout" CACHE_TEST_FETCH_LOG="$fetch_log" \
  CACHE_TEST_LOCAL_FETCH_LOG="$local_fetch_log" CACHE_TEST_REAL_GIT="$real_git" \
  CACHE_TEST_ORIGIN="$fixture/origin.git" CACHE_TEST_DRIFT_FILE="$fixture/drift-before-fetch"
PATH="$fixture/bin:$PATH"
export PATH
ROOT="$fixture/shared-checkout"

worker_one="$fixture/worker-one"
worker_two="$fixture/worker-two"
git clone -q --no-local "$fixture/origin.git" "$worker_one"
git clone -q --no-local "$fixture/origin.git" "$worker_two"
checkout_pr_head "$worker_one" 40 "$pr_head_one" "$pr_head_one" review/one \
  || fail 'first worker did not check out the observed PR head'
checkout_pr_head "$worker_two" 40 "$pr_head_one" "$pr_head_one" review/two \
  || fail 'second worker did not check out the observed PR head'
[[ "$(git -C "$worker_one" rev-parse HEAD)" == "$pr_head_one" \
  && "$(git -C "$worker_two" rev-parse HEAD)" == "$pr_head_one" ]] \
  || fail 'worker clones did not check out the observed PR head'
[[ "$(fetch_count "$fetch_log")" == 1 ]] || fail 'same PR head used more than one upstream object fetch'
[[ "$(fetch_count "$local_fetch_log")" == 2 ]] || fail 'both worker clones did not fetch from the shared checkout'
for worker in "$worker_one" "$worker_two"; do
  git -C "$worker" cat-file -e "$pr_head_one^{commit}" \
    || fail 'worker clone could not read the PR head from the shared object store'
done

git -C "$fixture/source" commit -q --allow-empty -m pr-head-two
pr_head_two="$(git -C "$fixture/source" rev-parse HEAD)"
git -C "$fixture/source" push -q origin "$pr_head_two:refs/fixture/pr-head-two"
git --git-dir="$fixture/origin.git" update-ref refs/pull/40/head "$pr_head_two"
worker_three="$fixture/worker-three"
git clone -q --no-local "$fixture/origin.git" "$worker_three"
checkout_pr_head "$worker_three" 40 "$pr_head_two" "$pr_head_two" review/three \
  || fail 'worker did not check out the changed PR head'
[[ "$(git -C "$worker_three" rev-parse HEAD)" == "$pr_head_two" ]] \
  || fail 'worker clone did not check out the changed PR head'
[[ "$(fetch_count "$fetch_log")" == 2 ]] || fail 'changed PR head did not cause exactly one additional upstream object fetch'
[[ "$(fetch_count "$local_fetch_log")" == 3 ]] || fail 'changed PR head was not fetched from the shared checkout'
git -C "$worker_three" cat-file -e "$pr_head_two^{commit}" \
  || fail 'worker clone could not read the changed PR head from the shared object store'

git -C "$fixture/source" commit -q --allow-empty -m unobserved-pr-head
unobserved_head="$(git -C "$fixture/source" rev-parse HEAD)"
worker_mismatch="$fixture/worker-mismatch"
export CACHE_TEST_DRIFT_TO="$pr_head_two"
git -C "$fixture/source" push -q origin "$unobserved_head:refs/fixture/unobserved-head"
git --git-dir="$fixture/origin.git" update-ref refs/pull/40/head "$unobserved_head"
touch "$CACHE_TEST_DRIFT_FILE"
git clone -q --no-local "$fixture/origin.git" "$worker_mismatch"
if checkout_pr_head "$worker_mismatch" 40 "$unobserved_head" "$unobserved_head" review/mismatch; then
  fail 'a fetched head that differed from the observed PR head was accepted'
fi
[[ "$(fetch_count "$fetch_log")" == 3 ]] || fail 'mismatched fetched head did not use the upstream fallback'
[[ "$(git -C "$worker_mismatch" rev-parse HEAD)" == "$(git -C "$worker_mismatch" rev-parse refs/remotes/origin/main)" ]] \
  || fail 'mismatched PR head moved the worker checkout'
[[ -z "$(git -C "$ROOT" for-each-ref --format='%(refname)' refs/autopi/pr-head-cache)" ]] \
  || fail 'checkout left a temporary cache reference'

echo 'checkout-pr-head-cache.test.sh: all assertions passed'
