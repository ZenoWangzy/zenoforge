#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../test-env.sh"
v="$(dirname "${BASH_SOURCE[0]}")/validate-acceptance.mjs"; h=0123456789abcdef0123456789abcdef01234567; stale_head_sha=fedcba9876543210fedcba9876543210fedcba98
export ZF_ACCEPTANCE_USER=synthetic-acceptance-actor
legacy_start='<!-- vecta-hotfix-acceptance:start -->'; legacy_end='<!-- vecta-hotfix-acceptance:end -->'
neutral_start='<!-- hotfix-acceptance:start -->'; neutral_end='<!-- hotfix-acceptance:end -->'
rec() { printf '%s{"schema":"example.hotfix-acceptance/v1","status":"%s","reason":"%s","accepted_head_sha":"%s"}%s' "$legacy_start" "$1" "$2" "$h" "$legacy_end"; }
passed_rec() { printf '%s{"schema":"example.hotfix-acceptance/v1","status":"passed","accepted_by":"%s","accepted_head_sha":"%s","evidence":"verified"}%s' "$1" "$ZF_ACCEPTANCE_USER" "${3:-$h}" "$2"; }
expect_rejection() {
  if PR_BODY=$1 PR_HEAD_SHA=$h PR_CHANGED_FILES=a/tests/x.ts node "$v" >/dev/null 2>&1; then
    return 1
  fi
}
PR_BODY="$(passed_rec "$legacy_start" "$legacy_end")" PR_HEAD_SHA=$h node "$v" >/dev/null
PR_BODY="$(passed_rec "$neutral_start" "$neutral_end")" PR_HEAD_SHA=$h node "$v" >/dev/null
expect_rejection "$(passed_rec "$legacy_start" "$legacy_end" "$stale_head_sha")"
payload="{\"schema\":\"example.hotfix-acceptance/v1\",\"status\":\"not_applicable\",\"reason\":\"test-only\",\"accepted_head_sha\":\"$h\"}"
expect_rejection "$payload$legacy_end"
expect_rejection "$legacy_start$payload"
expect_rejection "$legacy_start$legacy_start$payload$legacy_end"
expect_rejection "$legacy_start$payload$legacy_end$legacy_end"
expect_rejection "$legacy_end$payload$legacy_start"
expect_rejection "$payload$neutral_end"
expect_rejection "$neutral_start$payload"
expect_rejection "$neutral_start$neutral_start$payload$neutral_end"
expect_rejection "$neutral_start$payload$neutral_end$neutral_end"
expect_rejection "$neutral_end$payload$neutral_start"
expect_rejection "$legacy_start$payload$neutral_end"
PR_BODY="$(rec deferred-to-release needs-unreleased-migration)" PR_HEAD_SHA=$h PR_NUMBER=4687 node "$v" >/dev/null
PR_BODY="$(rec deferred-to-release needs-unreleased-migration)" PR_HEAD_SHA=$h GITHUB_REF=refs/pull/4687/merge node "$v" >/dev/null
! PR_BODY="$(rec deferred-to-release needs-unreleased-migration)" PR_HEAD_SHA=$h PR_NUMBER=1 node "$v" 2>/dev/null
! PR_BODY="$(rec deferred-to-release other)" PR_HEAD_SHA=$h PR_NUMBER=4687 node "$v" 2>/dev/null
PR_BODY="$(rec not_applicable test-only)" PR_HEAD_SHA=$h PR_CHANGED_FILES=a/tests/x.ts node "$v" >/dev/null
! PR_BODY="$(rec not_applicable test-only)" PR_HEAD_SHA=$h PR_CHANGED_FILES=a/src/x.ts node "$v" 2>/dev/null
test_env_root=$(mktemp -d); trap 'rm -rf -- "$test_env_root"' EXIT
mkdir -p "$test_env_root/config/hotfix" "$test_env_root/pack/hotfix"
printf '{"12":"configured"}\n' > "$test_env_root/config/hotfix/release-deferred.json"
printf '{"13":"pack"}\n' > "$test_env_root/pack/hotfix/release-deferred.json"
ZF_CONFIG_ROOT="$test_env_root/config" ZF_PACK_DIR="$test_env_root/pack" PR_BODY="$(rec deferred-to-release needs-unreleased-migration)" PR_HEAD_SHA=$h PR_NUMBER=12 node "$v" >/dev/null
! ZF_CONFIG_ROOT="$test_env_root/config" ZF_PACK_DIR="$test_env_root/pack" PR_BODY="$(rec deferred-to-release needs-unreleased-migration)" PR_HEAD_SHA=$h PR_NUMBER=13 node "$v" 2>/dev/null
ZF_CONFIG_ROOT="$test_env_root/missing" ZF_PACK_DIR="$test_env_root/pack" PR_BODY="$(rec deferred-to-release needs-unreleased-migration)" PR_HEAD_SHA=$h PR_NUMBER=13 node "$v" >/dev/null
