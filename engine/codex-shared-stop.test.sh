#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.d/codex-budget.sh"
export CODEX_EXHAUSTED_MARKER_FILE="$test_env_root/exhausted"
export CODEX_UNAVAILABLE_MARKER_FILE="$test_env_root/unavailable"
export ZF_SHARED_QUOTA_STOP_FILE="$test_env_root/shared-stop"
export CODEX_QUOTA_SNAPSHOT_FILE="$test_env_root/quota.json"
export CODEX_WEEK_STOP_PCT=100 CODEX_CREDITS_ROLES=implement CODEX_CREDITS_CAP=10 CODEX_CREDITS_START_BALANCE=10
codex_credits_spent() { echo 0; }
fails() { echo "FAIL: $*" >&2; exit 1; }
printf '{"week_pct":20,"week_reset":%s}\n' "$(( $(date +%s) + 3600 ))" > "$CODEX_QUOTA_SNAPSHOT_FILE"
codex_credits_open implement || fails 'available credits were blocked'
printf 'STOP\n' > "$ZF_SHARED_QUOTA_STOP_FILE"
provider_quota_exhausted codex || fails 'shared stop was ignored'
if codex_credits_open implement; then fails 'shared stop allowed credits'; fi
rm "$ZF_SHARED_QUOTA_STOP_FILE"
printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$CODEX_EXHAUSTED_MARKER_FILE"
if codex_credits_open implement; then fails 'native exhausted marker allowed credits'; fi
printf '%s\n' "$(( $(date +%s) - 1 ))" > "$CODEX_EXHAUSTED_MARKER_FILE"
codex_credits_open implement || fails 'expired marker blocked credits'
printf '{"week_pct":100,"week_reset":%s}\n' "$(( $(date +%s) + 3600 ))" > "$CODEX_QUOTA_SNAPSHOT_FILE"
if codex_credits_open implement; then fails 'exhausted weekly window allowed credits'; fi
printf 'PASS shared and native quota stops block credits until release or expiry\n'
