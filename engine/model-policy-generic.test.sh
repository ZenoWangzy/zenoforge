#!/usr/bin/env bash
# Line B G11: the model policy default is the pack's model-policy.default.json, or the engine's generic one when there is no pack.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
trap 'rm -rf -- "$test_env_root"' EXIT
engine="$MODEL_POLICY_TEST_REPO/engine"
pack_policy="$engine/model-policy.default.json"
generic_policy="$engine/model-policy.default.json"

fail() { echo "FAIL $*" >&2; exit 1; }

# The generic file is the pack's policy minus the the product-specific values: the advisor is disabled and no CI flakes are seeded.
[[ "$(jq -S '.roles.advisor.disabled = true | del(.hand_loop_breaker.known_flakes)' "$pack_policy")" == "$(jq -S . "$generic_policy")" ]] \
  || fail 'generic policy drifted from the pack policy (only advisor.disabled and known_flakes may differ)'

# Default pack dir (the engine dir): the default is the pack's policy, exactly where it was before the pack seam.
resolved="$(bash -c 'source "$1/lib.sh" && printf %s "$MODEL_POLICY_DEFAULT"' _ "$engine")"
[[ "$resolved" == "$pack_policy" ]] || fail "default pack resolves $resolved, expected $pack_policy"

# No pack (ZF_PACK_DIR set empty): the default is the generic policy; it validates, and its advisor role is disabled.
output="$(ZF_PACK_DIR= AGENT_HOME="$test_env_root/no-pack-agent" bash -c '
  set -euo pipefail
  source "$1/lib.sh"
  [[ "$MODEL_POLICY_DEFAULT" == "$1/model-policy.default.json" ]] || { echo "resolves $MODEL_POLICY_DEFAULT"; exit 1; }
  model_policy_validate_file "$MODEL_POLICY_DEFAULT"
  mkdir -p "$AGENT_HOME" && cp "$MODEL_POLICY_DEFAULT" "$MODEL_POLICY_FILE"
  advisor_role_disabled
  printf ok
' _ "$engine" 2>&1)" || fail "no-pack default: $output"
[[ "$output" == ok ]] || fail "no-pack default printed: $output"

t="$test_env_root/template-fallback"
mkdir -p "$t/target/.zenoforge" "$t/agent"
engine_default="$engine/model-policy.default.json"
refused="$t/target/.zenoforge/model-policy.default.json"
jq '.schema_version -= 1 | .forbidden += ["legacy-only"] | .allow_roles |= with_entries(.value |= (. - ["review", "unit-review-fallback"]))' "$engine_default" > "$refused"
refused_line="model-policy-template-refused file=$refused using=engine-default"
load() {
  AGENT_HOME="$1" ZF_CONFIG_ROOT="${3:-$t/target/.zenoforge}" bash -c 'source "$1/lib.sh" && identity="$(model_policy identity work)" && printf "%s\n%s\n" "$MODEL_POLICY_DEFAULT" "$identity"' _ "$2"
}
live="$t/agent/model-policy.json"
jq -S . "$engine_default" > "$live"
live_sum="$(cksum < "$live")"
out="$(load "$t/agent" "$engine" 2>"$t/err")" || fail "refused template: lib.sh did not load: $(cat "$t/err")"
[[ "$(sed -n 1p <<< "$out")" == "$engine_default" ]] || fail "refused template: default is $(sed -n 1p <<< "$out")"
[[ "$(sed -n 2p <<< "$out")" == "$MODEL_POLICY_TEST_WORK_IDENTITY" ]] || fail "refused template: work identity $(sed -n 2p <<< "$out")"
! grep -q '^model-policy-\(template\|live\)-refused ' "$t/err" || fail "stale target template was read: $(cat "$t/err")"
[[ "$(cksum < "$live")" == "$live_sum" ]] || fail 'refused template: live policy bytes changed'
load "$t/agent" "$engine" >"$t/out" 2>"$t/err" || fail 'stale target template: second load failed'
! grep -q '^model-policy-\(template\|live\)-refused ' "$t/err" || fail "stale target template was read on reload: $(cat "$t/err")"

rm -rf "$t/empty"; mkdir -p "$t/empty"
load "$t/empty" "$engine" >/dev/null 2>&1 || fail 'refused template: missing host overlay blocked the engine default'
[[ ! -e "$t/empty/model-policy.json" ]] || fail 'refused template: a missing live policy was seeded from the engine default'

stale_live="$t/stale-live"; rm -rf "$stale_live"; mkdir -p "$stale_live"
jq '.schema_version -= 1 | .forbidden = ["legacy-only"] | .roles.work.model = "gpt-6.1-terra"' "$engine_default" > "$stale_live/model-policy.json"
stale_live_sum="$(cksum < "$stale_live/model-policy.json")"
out="$(load "$stale_live" "$engine" 2>"$t/err")" || fail "stale live policy: $(cat "$t/err")"
[[ "$(sed -n 2p <<< "$out")" == "$MODEL_POLICY_TEST_WORK_IDENTITY" ]] || fail "stale live policy used old identity: $out"
! grep -q '^model-policy-\(template\|live\)-refused ' "$t/err" || fail "stale live policy logged a refusal: $(cat "$t/err")"
[[ "$(cksum < "$stale_live/model-policy.json")" == "$stale_live_sum" ]] || fail 'stale live policy bytes changed'

valid="$t/cfg-valid"; mkdir -p "$valid"
jq '.switches["roadmap-order"] = (.switches["roadmap-order"] | not)' "$engine_default" > "$valid/model-policy.default.json"
out="$(AGENT_HOME="$t/agent" ZF_CONFIG_ROOT="$valid" bash -c 'source "$1/lib.sh" && printf "%s" "$MODEL_POLICY_DEFAULT"' _ "$engine" 2>"$t/err")" || fail "valid template: $(cat "$t/err")"
[[ "$out" == "$engine_default" ]] && ! grep -q 'model-policy-.*-refused' "$t/err" || fail 'target template changed the factory default'

# Engine default also broken: the hard failure stays.
copy_agent_library "$t/broken-engine"
printf '{}\n' > "$t/broken-engine/model-policy.default.json"
if load "$t/agent" "$t/broken-engine" >"$t/out" 2>"$t/err"; then fail 'broken engine default: lib.sh loaded'; fi
grep -q 'cannot resolve the work role' "$t/err" && ! grep -q 'model-policy-template-refused' "$t/err" || fail "broken engine default: $(cat "$t/err")"

repo="$t/repo"; mkdir -p "$repo/engine" "$repo/.zenoforge"; git init -q -b main "$repo"
git -C "$repo" config user.name t; git -C "$repo" config user.email t@example.invalid
cp "$refused" "$repo/.zenoforge/model-policy.default.json"; cp "$refused" "$repo/engine/model-policy.default.json"
git -C "$repo" add -A; git -C "$repo" commit -qm refused
git init -q --bare -b main "$t/origin.git"; git -C "$repo" remote add origin "$t/origin.git"; git -C "$repo" push -q origin main
if AGENT_HOME="$t/agent" ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$engine" ZF_PACK_DIR="$repo/engine" ZF_PACK_REL=engine ZF_CONFIG_ROOT="$repo/.zenoforge" \
  bash "$engine/apply-model-policy-default.sh" >"$t/out" 2>"$t/err"; then fail 'apply published a refused template'; fi
[[ "$(cksum < "$live")" == "$live_sum" ]] || fail 'apply with a refused template changed the live policy'
! grep -q 'model-policy-template-refused' "$t/err" || fail 'apply used the fallback'

rm -rf "$t/sched-agent"; mkdir -p "$t/sched-agent"
sched_out="$(AGENT_HOME="$t/sched-agent" MODEL_POLICY_DEFAULT="$refused" bash -c 'source "$1/lib.d/model-policy.sh"; source "$1/lib.d/model-policy-fallback.sh"; model_policy_default_fallback "$1/model-policy.default.json"; printf "%s" "$MODEL_POLICY_DEFAULT"' _ "$engine" 2>"$t/err")" || fail "scheduler fallback: $(cat "$t/err")"
[[ "$sched_out" == "$engine_default" ]] && grep -qxF "$refused_line" "$t/err" && grep -q ' model-policy-template-refused file=' "$t/sched-agent/supervisor-inbox" || fail "scheduler fallback: $sched_out $(cat "$t/err")"

both="$t/both"; rm -rf "$both"; mkdir -p "$both"
jq '.roles.work.provider = "bogus"' "$engine_default" > "$both/model-policy.json"
both_sum="$(cksum < "$both/model-policy.json")"
if load "$both" "$engine" >"$t/out" 2>"$t/err"; then fail 'invalid live policy was ignored'; fi
[[ "$(cksum < "$both/model-policy.json")" == "$both_sum" ]] || fail 'both refused: live bytes changed'
grep -q 'persistent policy is invalid' "$t/err" || fail "invalid live policy did not fail closed: $(cat "$t/err")"
jq '.roles.work.provider = "bogus2"' "$engine_default" > "$both/model-policy.json"
if load "$both" "$engine" >"$t/out" 2>"$t/err"; then fail 'changed invalid live policy was ignored'; fi
grep -q 'persistent policy is invalid' "$t/err" || fail "changed invalid live policy did not fail closed: $(cat "$t/err")"

if load "$both" "$engine" "$valid" >"$t/out" 2>"$t/err"; then fail 'target config caused invalid live policy to be ignored'; fi
grep -q 'persistent policy is invalid' "$t/err" || fail "invalid live policy did not fail closed with target config present: $(cat "$t/err")"

hi="$t/hi"; rm -rf "$hi"; mkdir -p "$hi"
jq '.schema_version += 1' "$engine_default" > "$hi/model-policy.json"; hi_sum="$(cksum < "$hi/model-policy.json")"
out="$(load "$hi" "$engine" 2>"$t/err")" || fail "newer live: $(cat "$t/err")"
[[ "$(sed -n 2p <<< "$out")" == "$MODEL_POLICY_TEST_WORK_IDENTITY" && "$(cksum < "$hi/model-policy.json")" == "$hi_sum" ]] && ! grep -q '^model-policy-live-refused ' "$t/err" || fail "newer live: $(cat "$t/err")"

copy_agent_library "$t/tight-engine"
sed -i 's|\.schema_version == \$canonical\[0\]\.schema_version$|& and has("tightened")|' "$t/tight-engine/lib.d/model-policy.sh"
grep -q 'has("tightened")' "$t/tight-engine/lib.d/model-policy.sh" || fail 'tightened validator fixture did not apply'
jq '.tightened = true' "$engine_default" > "$t/tight-engine/model-policy.default.json"
tight="$t/tight"; rm -rf "$tight"; mkdir -p "$tight"; jq -S . "$engine_default" > "$tight/model-policy.json"
mkdir -p "$t/cfg-old"; cp "$engine_default" "$t/cfg-old/model-policy.default.json"
out="$(load "$tight" "$t/tight-engine" "$t/cfg-old" 2>"$t/err")" || fail "tightened engine: $(cat "$t/err")"
[[ "$(sed -n 1p <<< "$out")" == "$t/tight-engine/model-policy.default.json" && "$(sed -n 2p <<< "$out")" == "$MODEL_POLICY_TEST_WORK_IDENTITY" ]] \
  && ! grep -q '^model-policy-\(template\|live\)-refused ' "$t/err" || fail "tightened engine: $out $(cat "$t/err")"

echo 'PASS model-policy default: pack policy with the default pack dir, generic policy without a pack'
