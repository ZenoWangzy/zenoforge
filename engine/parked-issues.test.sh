#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
trap 'rm -rf -- "$test_env_root"' EXIT
export ZF_CONFIG_ROOT="$test_env_root/config"
mkdir -p "$ZF_CONFIG_ROOT"
source "$engine/lib.d/parked-issues.sh"
if zf_issue_parked 31; then echo 'absent configuration parked an issue' >&2; exit 1; fi
printf '%s\n' '{"parked_issues":[31,32]}' > "$ZF_CONFIG_ROOT/parked-issues.json"
zf_issue_parked 31 || { echo 'configured issue was not parked' >&2; exit 1; }
source "$engine/lib.d/holds.sh"
is_on_hold 31 || { echo 'issue pipeline did not hold the configured issue' >&2; exit 1; }
if scheduler_requeue_issue 31 fixture; then echo 'parked issue was requeued' >&2; exit 1; fi
mkdir -p "$test_env_root/repo"
status=0
output="$(ZF_REPO_DIR="$test_env_root/repo" bash "$engine/run-triage.sh" 31 2>&1)" || status=$?
[[ "$status" == 75 && "$output" == *'parked by configuration'* ]] || { printf 'parked triage was not deferred: %s %s\n' "$status" "$output" >&2; exit 1; }
mkdir -p "$test_env_root/bin"
printf '#!/usr/bin/env bash\nprintf called > "$GH_TEST_CALLS"\nexit 77\n' > "$test_env_root/bin/gh"
chmod +x "$test_env_root/bin/gh"
export GH_TEST_CALLS="$test_env_root/gh-calls"
status=0
output="$(PATH="$test_env_root/bin:$PATH" ZF_REPO_DIR="$test_env_root/repo" bash "$engine/run-triage-batch.sh" --scheduled 31 2>&1)" || status=$?
[[ "$status" == 0 && ! -e "$GH_TEST_CALLS" ]] || { printf 'parked triage batch reached dispatch: %s %s\n' "$status" "$output" >&2; exit 1; }
if zf_issue_parked 33; then echo 'unlisted issue was parked' >&2; exit 1; fi
printf '%s\n' '{"parked_issues":[32]}' > "$ZF_CONFIG_ROOT/parked-issues.json"
if zf_issue_parked 31; then echo 'removed issue remained parked' >&2; exit 1; fi
printf '%s\n' '{"parked_issues":["31"]}' > "$ZF_CONFIG_ROOT/parked-issues.json"
zf_issue_parked 33 || { echo 'invalid configuration failed open' >&2; exit 1; }
: > "$ZF_CONFIG_ROOT/parked-issues.json"
zf_issue_parked 33 || { echo 'empty configuration failed open' >&2; exit 1; }
printf '%s\n' '{"parked_issues":[]}' '{"parked_issues":[]}' > "$ZF_CONFIG_ROOT/parked-issues.json"
zf_issue_parked 33 || { echo 'multiple configuration documents failed open' >&2; exit 1; }
printf '%s\n' 'parked issues: PASS'
