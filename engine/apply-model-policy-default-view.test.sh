#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT
repo="$tmp/repo"
remote="$tmp/origin.git"
agent_home="$tmp/agent"
mkdir -p "$repo/engine" "$agent_home"
git init -q --bare -b main "$remote"
git -C "$repo" init -q -b main
git -C "$repo" config user.name 'Policy Test'
git -C "$repo" config user.email policy-test@example.invalid
old_policy="$tmp/previous-schema.json"
jq '.schema_version -= 1 | .forbidden += ["legacy-only"] | .allow_roles |= with_entries(.value |= (. - ["review", "unit-review-fallback"]))' \
  "$engine/model-policy.default.json" > "$old_policy"
cp "$old_policy" "$repo/engine/model-policy.default.json"
git -C "$repo" add engine/model-policy.default.json
git -C "$repo" commit -qm 'fixture previous policy schema'
git -C "$repo" remote add origin "$remote"
git --git-dir="$remote" fetch -q "$repo" main:refs/heads/main
export ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$repo/engine" ZF_PACK_DIR="$repo/engine" ZF_PACK_REL=engine AGENT_HOME="$agent_home"
live="$agent_home/model-policy.json"
jq '.roles.work.model = "gpt-6-host" | .forbidden += ["host-only"]' "$old_policy" > "$live"
cp "$live" "$tmp/previous.json"

old_head="$(git -C "$repo" rev-parse HEAD)"
mkdir -p "$repo/.zenoforge/mac-autopilot"
cp "$old_policy" "$repo/.zenoforge/model-policy.default.json"
cp "$engine/model-policy.default.json" "$repo/engine/model-policy.default.json"
printf '{"required":["Config required check"]}\n' \
  > "$repo/.zenoforge/mac-autopilot/required-pr-checks.json"
git -C "$repo" add engine/model-policy.default.json .zenoforge
git -C "$repo" commit -qm 'fixture: pin current policy schema with stale target template'
new_head="$(git -C "$repo" rev-parse HEAD)"
git --git-dir="$remote" fetch -q "$repo" "$new_head"
git --git-dir="$remote" update-ref refs/heads/main "$new_head"
export ZF_ENGINE_DIR="$repo/engine"
source "$engine/config.sh"
source "$engine/model-policy-fast-forward.sh"
if ZF_ENGINE_LIVE="$engine" sync_model_policy_default_after_fast_forward "$repo" "$agent_home" "$old_head" "$new_head" >"$tmp/sync.log" 2>&1; then
  :
else
  echo "not ok - fast-forward rejected the engine policy: $(cat "$tmp/sync.log")" >&2
  exit 1
fi
if grep -Eq '^model-policy-(template|live)-refused ' "$tmp/sync.log"; then
  echo "not ok - fast-forward read the stale target template: $(cat "$tmp/sync.log")" >&2
  exit 1
fi
if ! cmp -s "$tmp/previous.json" "$live"; then
  echo 'not ok - fast-forward replaced the host model policy' >&2
  exit 1
fi
resolved_model="$(bash -c 'source "$1/lib.sh"; model_policy identity work' _ "$engine" 2>"$tmp/load.log")"
[[ "$resolved_model" == codex:gpt-6-host:* ]] || { echo "not ok - host model was not resolved: $resolved_model" >&2; exit 1; }
if grep -Eq '^model-policy-(template|live)-refused ' "$tmp/load.log"; then
  echo "not ok - engine load read the stale target template: $(cat "$tmp/load.log")" >&2
  exit 1
fi
bash "$engine/apply-model-policy-default.sh" > "$tmp/apply.log"
cmp -s "$tmp/previous.json" "$live" || { echo 'not ok - applying the engine policy replaced the host policy' >&2; exit 1; }
mkdir -p "$tmp/no-host"
AGENT_HOME="$tmp/no-host" bash "$engine/apply-model-policy-default.sh" > "$tmp/apply.log"
[[ ! -e "$tmp/no-host/model-policy.json" ]] || { echo 'not ok - applying the target policy created a host policy' >&2; exit 1; }
printf ' ' >> "$repo/.zenoforge/model-policy.default.json"
if ! bash "$engine/apply-model-policy-default.sh" > "$tmp/apply.log" 2>&1; then
  echo "not ok - a stale target policy blocked the engine default: $(cat "$tmp/apply.log")" >&2
  exit 1
fi
cmp -s "$tmp/previous.json" "$live" || { echo 'not ok - validating the engine policy changed the host policy' >&2; exit 1; }
resolved_checks="$(MODEL_POLICY_SOURCE_CHECK_ONLY=1 bash -c 'source "$1/lib.sh"; printf "%s" "${REQUIRED_PR_CHECKS[*]}"' _ "$engine")"
[[ "$resolved_checks" == 'Config required check' ]] || {
  echo "not ok - required checks did not resolve target config: $resolved_checks" >&2
  exit 1
}
echo 'ok - fast-forward applies the engine policy and ignores stale target templates'
