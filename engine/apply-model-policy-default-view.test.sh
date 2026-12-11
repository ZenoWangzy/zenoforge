#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT
repo="$tmp/repo"
remote="$tmp/origin.git"
agent_home="$tmp/agent"
mkdir -p "$repo/engine" "$agent_home" "$repo/.zenoforge"
git init -q --bare -b main "$remote"
git -C "$repo" init -q -b main
git -C "$repo" config user.name 'Policy Test'
git -C "$repo" config user.email policy-test@example.invalid
cp "$engine/model-policy.default.json" "$repo/engine/model-policy.default.json"
old_policy="$tmp/previous-schema.json"
jq '.schema_version -= 1 | .forbidden += ["legacy-only"] | .allow_roles |= with_entries(.value |= (. - ["review", "unit-review-fallback"]))' \
  "$engine/model-policy.default.json" > "$old_policy"
git -C "$repo" add engine/model-policy.default.json
git -C "$repo" commit -qm 'fixture default'
git -C "$repo" remote add origin "$remote"
git --git-dir="$remote" fetch -q "$repo" main:refs/heads/main
export ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$engine" ZF_PACK_DIR="$repo/engine" ZF_PACK_REL=engine AGENT_HOME="$agent_home"
live="$agent_home/model-policy.json"
jq '.roles.work.model = "gpt-6-host" | .forbidden += ["host-only"]' \
  "$old_policy" > "$live"
cp "$live" "$tmp/previous.json"

mkdir -p "$repo/.zenoforge/mac-autopilot"
jq '.switches["roadmap-order"] = true' "$old_policy" \
  > "$repo/.zenoforge/model-policy.default.json"
printf '{"required":["Config required check"]}\n' \
  > "$repo/.zenoforge/mac-autopilot/required-pr-checks.json"
git -C "$repo" add .zenoforge
git -C "$repo" commit -qm 'fixture: add target policy overrides'
new_head="$(git -C "$repo" rev-parse HEAD)"
git --git-dir="$remote" fetch -q "$repo" "$new_head"
git --git-dir="$remote" update-ref refs/heads/main "$new_head"
source "$engine/config.sh"
source "$engine/model-policy-fast-forward.sh"
ZF_ENGINE_LIVE="$engine" sync_model_policy_default_after_fast_forward "$repo" "$agent_home"
if ! cmp -s "$tmp/previous.json" "$live"; then
  echo 'not ok - fast-forward replaced the host model policy' >&2
  exit 1
fi
resolved_model="$(bash -c 'source "$1/lib.sh"; model_policy identity work' _ "$engine")"
[[ "$resolved_model" == codex:gpt-6-host:* ]] || { echo "not ok - host model was not resolved: $resolved_model" >&2; exit 1; }
bash "$engine/apply-model-policy-default.sh" > "$tmp/apply.log"
cmp -s "$tmp/previous.json" "$live" || { echo 'not ok - applying the target policy replaced the host policy' >&2; exit 1; }
if grep -Eq '^model-policy-(template|live)-refused ' "$tmp/apply.log"; then
  echo "not ok - source check refused the stale target template: $(cat "$tmp/apply.log")" >&2
  exit 1
fi
mkdir -p "$tmp/no-host"
AGENT_HOME="$tmp/no-host" bash "$engine/apply-model-policy-default.sh" > "$tmp/apply.log"
[[ ! -e "$tmp/no-host/model-policy.json" ]] || { echo 'not ok - applying the target policy created a host policy' >&2; exit 1; }

no_default_repo="$tmp/no-default-repo"
no_default_remote="$tmp/no-default-origin.git"
no_default_agent="$tmp/no-default-agent"
mkdir -p "$no_default_repo/.zenoforge" "$no_default_agent"
git init -q --bare -b main "$no_default_remote"
git -C "$no_default_repo" init -q -b main
git -C "$no_default_repo" config user.name 'Policy Test'
git -C "$no_default_repo" config user.email policy-test@example.invalid
printf 'target repo without a policy default\n' > "$no_default_repo/README.md"
git -C "$no_default_repo" add README.md
git -C "$no_default_repo" commit -qm 'fixture target without policy default'
git -C "$no_default_repo" remote add origin "$no_default_remote"
git --git-dir="$no_default_remote" fetch -q "$no_default_repo" main:refs/heads/main
git -C "$no_default_repo" fetch -q origin main
cp "$engine/model-policy.default.json" "$no_default_agent/model-policy.json"
if ! (
  export ZF_REPO_DIR="$no_default_repo" ZF_ENGINE_DIR="$engine" ZF_PACK_DIR="$no_default_repo/engine"
  export ZF_PACK_REL=engine ZF_CONFIG_ROOT="$no_default_repo/.zenoforge" ZF_ENGINE_LIVE="$engine" AGENT_HOME="$no_default_agent"
  source "$engine/config.sh"
  source "$engine/model-policy-fast-forward.sh"
  sync_model_policy_default_after_fast_forward "$no_default_repo" "$no_default_agent"
) > "$tmp/no-default-sync.log" 2>&1; then
  echo "not ok - engine fallback was refused when origin/main has no target default: $(cat "$tmp/no-default-sync.log")" >&2
  exit 1
fi
[[ ! -e "$no_default_agent/supervisor-inbox" ]] \
  || { echo 'not ok - skipping without a pending marker wrote an alert' >&2; exit 1; }
cmp -s "$engine/model-policy.default.json" "$no_default_agent/model-policy.json" \
  || { echo 'not ok - syncing without a target default changed the live policy' >&2; exit 1; }
no_default_repo_key="$(printf '%s\0' "$no_default_repo" | sha256sum)"
no_default_repo_key="${no_default_repo_key%% *}"
pending_marker="$no_default_agent/model-policy-apply-pending.$no_default_repo_key"
printf '2026-01-01T00:00:00Z model-policy-apply-failed node=model-policy status=FAILED repo=%s reason=prior apply failed\n' \
  "$no_default_repo" > "$no_default_agent/supervisor-inbox"
: > "$pending_marker"
if ! (
  export ZF_REPO_DIR="$no_default_repo" ZF_ENGINE_DIR="$engine" ZF_PACK_DIR="$no_default_repo/engine"
  export ZF_PACK_REL=engine ZF_CONFIG_ROOT="$no_default_repo/.zenoforge" ZF_ENGINE_LIVE="$engine" AGENT_HOME="$no_default_agent"
  source "$engine/config.sh"
  source "$engine/model-policy-fast-forward.sh"
  sync_model_policy_default_after_fast_forward "$no_default_repo" "$no_default_agent"
) > "$tmp/no-default-sync.log" 2>&1; then
  echo "not ok - pending marker blocked the skip path: $(cat "$tmp/no-default-sync.log")" >&2
  exit 1
fi
[[ ! -e "$pending_marker" ]] \
  || { echo 'not ok - skipping with a pending marker did not clear it' >&2; exit 1; }
ok_alerts="$(awk '/model-policy-apply-failed node=model-policy status=OK .*fallback skipped because origin\/main has no target default/ { count++ } END { print count + 0 }' \
  "$no_default_agent/supervisor-inbox")"
[[ "$ok_alerts" == 1 ]] \
  || { echo 'not ok - skipping with a pending marker did not write one fallback-skip recovery alert' >&2; exit 1; }

printf ' ' >> "$repo/.zenoforge/model-policy.default.json"
if bash "$engine/apply-model-policy-default.sh" > "$tmp/apply.log" 2>&1; then
  echo 'not ok - an unlanded target policy was accepted' >&2
  exit 1
fi
cmp -s "$tmp/previous.json" "$live" || { echo 'not ok - refusing an unlanded policy changed the host policy' >&2; exit 1; }
git -C "$repo" show HEAD:.zenoforge/model-policy.default.json > "$repo/.zenoforge/model-policy.default.json"
resolved_checks="$(MODEL_POLICY_SOURCE_CHECK_ONLY=1 bash -c 'source "$1/lib.sh"; printf "%s" "${REQUIRED_PR_CHECKS[*]}"' _ "$engine")"
[[ "$resolved_checks" == 'Config required check' ]] || {
  echo "not ok - required checks did not resolve target config: $resolved_checks" >&2
  exit 1
}
echo 'ok - fast-forward preserves host policy and validates the landed target policy'
