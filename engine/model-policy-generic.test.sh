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

t="$test_env_root/stale-target-policy"
mkdir -p "$t/target/.zenoforge" "$t/agent"
engine_default="$engine/model-policy.default.json"
stale_fixture="$t/target/.zenoforge/model-policy.default.json"
cat > "$stale_fixture" <<'JSON'
{
  "schema_version": 3,
  "roles": {
    "work": {"provider": "codex", "model": "target-work-fixture", "effort": "max"},
    "production": {"provider": "codex", "model": "legacy-fixture", "effort": "max"},
    "advisor": {"provider": "web-advisor-provider", "model": "advisor-fixture"},
    "hand-zcode": {"provider": "zcode", "model": "review-fixture", "effort": "high", "disabled": false},
    "review": {"provider": "codex", "model": "target-work-fixture", "effort": "max"},
    "hand-claude": {"provider": "claude", "model": "claude-sonnet-fixture", "effort": "high"},
    "triage-haiku": {"provider": "claude", "model": "claude-haiku-fixture", "effort": "high"}
  },
  "escalation": {
    "initial_step": "work",
    "steps": [
      {"name": "work", "role": "work", "on_failure": "retry"},
      {"name": "advisor", "role": "advisor", "on_success": "work_retry", "on_failure": "conclude"},
      {"name": "work_retry", "role": "work", "attempts": 1, "on_failure": "conclude"},
      {"name": "conclude"}
    ]
  },
  "hand_loop_breaker": {
    "work_no_progress_limit": 3,
    "known_flakes": [
      {"issue": 1, "signature": "neutral-fixture-signature", "requires_passed_tests": true},
      {"issue": 2, "test": "neutral-fixture-test", "bound_ms": 1000}
    ]
  },
  "switches": {"roadmap-order": true},
  "forbidden": ["sonnet", "haiku", "legacy", "blocked-fixture", "restricted-fixture"],
  "allow_roles": {
    "sonnet": ["review_fallback", "hand-claude"],
    "haiku": ["review", "triage-haiku", "hand-claude"]
  },
  "model_families": {
    "codex": ["target-*", "work-*", "model-a", "model-b", "model-c", "model-d"],
    "glm": ["review-*", "other-*", "extra-*"],
    "claude": ["claude-sonnet-*", "claude-haiku-*"]
  }
}
JSON
cp "$stale_fixture" "$t/agent/model-policy.json"
[[ "$(jq -r '.schema_version' "$stale_fixture")" == "$(jq -r '.schema_version' "$engine_default")" ]] \
  || fail 'stale target fixture should have the engine schema version'
stale_sum="$(cksum < "$t/agent/model-policy.json")"
stale_output="$(AGENT_HOME="$t/agent" ZF_CONFIG_ROOT="$t/target/.zenoforge" ZF_ENGINE_DIR="$engine" MODEL_POLICY_READ_ONLY=1 \
  bash -c 'source "$1/lib.sh" && printf "%s\n%s" "$AGENT_MODEL" "$MODEL_POLICY_DEFAULT"' _ "$engine" 2>"$t/load.log")" \
  || fail "stale target policy: lib.sh did not resolve work model: $(cat "$t/load.log")"
target_work_identity='codex:target-work-fixture:max'
engine_work_identity="$(jq -r '"codex:" + .roles.work.model + ":" + .roles.work.effort' "$engine_default")"
[[ "$target_work_identity" != "$engine_work_identity" ]] || fail 'stale target fixture work model must differ from the engine default'
[[ "$(sed -n '1p' <<< "$stale_output")" == "$target_work_identity" ]] || fail "stale target policy resolved $stale_output"
[[ "$(sed -n '2p' <<< "$stale_output")" == "$stale_fixture" ]] || fail "stale target default was replaced: $stale_output"
! grep -Eq '^model-policy-(template|live)-refused ' "$t/load.log" || fail "stale target policy was refused: $(cat "$t/load.log")"
[[ "$(cksum < "$t/agent/model-policy.json")" == "$stale_sum" ]] || fail 'read-only load changed the stale live policy'

# A template the running engine refuses (a tick outlives the checkout fast-forward that publishes a newer one) must not stop
# lib.sh: the engine's own default stands in, one greppable line says so, the live policy is never written, and the strict
# publishing path still refuses.
t="$test_env_root/template-fallback"
mkdir -p "$t/cfg" "$t/agent"
refused="$t/cfg/model-policy.default.json"
jq '.roles.work.provider = "bogus"' "$engine_default" > "$refused"
refused_line="model-policy-template-refused file=$refused using=engine-default"
load() { # load <agent home> <engine dir> [config root]: print the resolved default, then the work identity
  AGENT_HOME="$1" ZF_CONFIG_ROOT="${3:-$t/cfg}" bash -c 'source "$1/lib.sh" && printf "%s\n%s\n" "$MODEL_POLICY_DEFAULT" "$(model_policy identity work)"' _ "$2"
}
live="$t/agent/model-policy.json"
jq -S . "$engine_default" > "$live"
live_sum="$(cksum < "$live")"
out="$(load "$t/agent" "$engine" 2>"$t/err")" || fail "refused template: lib.sh did not load: $(cat "$t/err")"
[[ "$(sed -n 1p <<< "$out")" == "$engine_default" ]] || fail "refused template: default is $(sed -n 1p <<< "$out")"
[[ "$(sed -n 2p <<< "$out")" == "$MODEL_POLICY_TEST_WORK_IDENTITY" ]] || fail "refused template: work identity $(sed -n 2p <<< "$out")"
[[ "$(grep -c '^model-policy-template-refused ' "$t/err")" == 1 ]] && grep -qxF "$refused_line" "$t/err" || fail "refused template: stderr line: $(cat "$t/err")"
[[ "$(cksum < "$live")" == "$live_sum" ]] || fail 'refused template: live policy bytes changed'
# One inbox alert per template content, not one per load.
load "$t/agent" "$engine" >/dev/null 2>&1 || fail 'refused template: second load failed'
[[ "$(grep -c ' model-policy-template-refused file=' "$t/agent/supervisor-inbox")" == 1 ]] || fail 'refused template: alert was not once per content'

rm -rf "$t/empty"; mkdir -p "$t/empty"
load "$t/empty" "$engine" >/dev/null 2>&1 || fail 'refused template: missing host overlay blocked the engine default'
[[ ! -e "$t/empty/model-policy.json" ]] || fail 'refused template: a missing live policy was seeded from the engine default'

# A valid template is used unchanged, with no line.
valid="$t/cfg-valid"; mkdir -p "$valid"
jq '.switches["roadmap-order"] = (.switches["roadmap-order"] | not)' "$engine_default" > "$valid/model-policy.default.json"
out="$(AGENT_HOME="$t/agent" ZF_CONFIG_ROOT="$valid" bash -c 'source "$1/lib.sh" && printf "%s" "$MODEL_POLICY_DEFAULT"' _ "$engine" 2>"$t/err")" || fail "valid template: $(cat "$t/err")"
[[ "$out" == "$valid/model-policy.default.json" ]] && ! grep -q 'model-policy-template-refused' "$t/err" || fail 'valid template was replaced or announced'

# Engine default also broken: the hard failure stays.
copy_agent_library "$t/broken-engine"
printf '{}\n' > "$t/broken-engine/model-policy.default.json"
if load "$t/agent" "$t/broken-engine" >"$t/out" 2>"$t/err"; then fail 'broken engine default: lib.sh loaded'; fi
grep -q 'cannot resolve the work role' "$t/err" && ! grep -q 'model-policy-template-refused' "$t/err" || fail "broken engine default: $(cat "$t/err")"

# The strict publishing path refuses the same template and leaves the live file alone.
repo="$t/repo"; mkdir -p "$repo/engine" "$repo/.zenoforge"; git init -q -b main "$repo"
git -C "$repo" config user.name t; git -C "$repo" config user.email t@example.invalid
cp "$refused" "$repo/.zenoforge/model-policy.default.json"; cp "$refused" "$repo/engine/model-policy.default.json"
git -C "$repo" add -A; git -C "$repo" commit -qm refused
git init -q --bare -b main "$t/origin.git"; git -C "$repo" remote add origin "$t/origin.git"; git -C "$repo" push -q origin main
if AGENT_HOME="$t/agent" ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$engine" ZF_PACK_DIR="$repo/engine" ZF_PACK_REL=engine ZF_CONFIG_ROOT="$repo/.zenoforge" \
  bash "$engine/apply-model-policy-default.sh" >"$t/out" 2>"$t/err"; then fail 'apply published a refused template'; fi
[[ "$(cksum < "$live")" == "$live_sum" ]] || fail 'apply with a refused template changed the live policy'
! grep -q 'model-policy-template-refused' "$t/err" || fail 'apply used the fallback'

reconcile_repo="$t/reconcile-repo"
reconcile_remote="$t/reconcile-origin.git"
reconcile_agent="$t/reconcile-agent"
reconcile_bin="$t/reconcile-bin"
mkdir -p "$reconcile_repo/engine" "$reconcile_repo/.zenoforge" "$reconcile_agent" "$reconcile_bin"
cp "$engine_default" "$reconcile_repo/engine/model-policy.default.json"
cp "$engine_default" "$reconcile_repo/.zenoforge/model-policy.default.json"
git init -q -b main "$reconcile_repo"
git -C "$reconcile_repo" config user.name t; git -C "$reconcile_repo" config user.email t@example.invalid
git -C "$reconcile_repo" add -A; git -C "$reconcile_repo" commit -qm policy
git init -q --bare -b main "$reconcile_remote"
git -C "$reconcile_repo" remote add origin "$reconcile_remote"
git -C "$reconcile_repo" push -q origin main
jq '.switches["roadmap-order"] = (.switches["roadmap-order"] | not)' "$engine_default" \
  > "$reconcile_agent/model-policy.json"
cp "$reconcile_agent/model-policy.json" "$t/reconcile-expected-live.json"
cat > "$reconcile_bin/git" <<'FAKE_GIT'
#!/usr/bin/env bash
if [[ " $* " == *" fetch origin main "* ]]; then
  count="$(cat "$RECONCILE_FETCH_COUNT_FILE" 2>/dev/null || echo 0)"
  count=$((count + 1))
  echo "$count" > "$RECONCILE_FETCH_COUNT_FILE"
  if [[ "$count" == 1 ]]; then
    echo 'simulated transient fetch failure' >&2
    exit 73
  fi
fi
exec "$REAL_GIT_BIN" "$@"
FAKE_GIT
chmod +x "$reconcile_bin/git"
(
  export ZF_REPO_DIR="$reconcile_repo" ZF_ENGINE_DIR="$engine" ZF_PACK_DIR="$reconcile_repo/engine"
  export ZF_PACK_REL=engine ZF_CONFIG_ROOT="$reconcile_repo/.zenoforge" AGENT_HOME="$reconcile_agent"
  source "$engine/config.sh"
  source "$engine/model-policy-fast-forward.sh"
  REAL_GIT_BIN="$(command -v git)"
  RECONCILE_FETCH_COUNT_FILE="$t/reconcile-fetch-count"
  PATH="$reconcile_bin:$PATH"
  export REAL_GIT_BIN RECONCILE_FETCH_COUNT_FILE PATH ZF_ENGINE_LIVE="$engine"
  if sync_model_policy_default_after_fast_forward "$reconcile_repo" "$reconcile_agent" \
    >"$t/reconcile-out" 2>"$t/reconcile-err"; then
    fail 'a transient policy apply failure was accepted'
  fi
  grep -qF 'simulated transient fetch failure' "$reconcile_agent/supervisor-inbox" \
    || fail 'a transient policy apply failure was not alerted'
  ! grep -qF 'node=model-policy status=OK' "$reconcile_agent/supervisor-inbox" \
    || fail 'a failed policy apply cleared its alert'
  if ! sync_model_policy_default_after_fast_forward "$reconcile_repo" "$reconcile_agent" \
    >"$t/reconcile-out" 2>"$t/reconcile-err"; then
    fail "a later reconciliation did not retry the unchanged default: $(cat "$t/reconcile-err")"
  fi
  grep -qF 'node=model-policy status=OK' "$reconcile_agent/supervisor-inbox" \
    || fail 'a successful policy reconciliation did not clear its alert'
  [[ "$(jq -S . "$reconcile_repo/.zenoforge/model-policy.default.json")" == \
    "$(jq -S . "$reconcile_agent/model-policy.json")" ]] \
    || fail 'successful policy reconciliation did not install the merged default'
  fetches_after_retry="$(cat "$RECONCILE_FETCH_COUNT_FILE")"
  sync_model_policy_default_after_fast_forward "$reconcile_repo" "$reconcile_agent" \
    >"$t/reconcile-out" 2>"$t/reconcile-err" \
    || fail "a validated policy pair was not skipped: $(cat "$t/reconcile-err")"
  [[ "$(cat "$RECONCILE_FETCH_COUNT_FILE")" == "$fetches_after_retry" ]] \
    || fail 'a previously validated policy pair fetched origin again'
  git -C "$reconcile_repo" diff --quiet HEAD -- .zenoforge/model-policy.default.json \
    || fail 'the default changed between the failed apply and retry'
)

# The scheduler sources only lib.d/model-policy.sh (no supervisor-inbox.sh): the same fallback and alert work there.
rm -rf "$t/sched-agent"; mkdir -p "$t/sched-agent"
sched_out="$(AGENT_HOME="$t/sched-agent" MODEL_POLICY_DEFAULT="$refused" bash -c 'source "$1/lib.d/model-policy.sh"; source "$1/lib.d/model-policy-fallback.sh"; model_policy_default_fallback "$1/model-policy.default.json"; printf "%s" "$MODEL_POLICY_DEFAULT"' _ "$engine" 2>"$t/err")" || fail "scheduler fallback: $(cat "$t/err")"
[[ "$sched_out" == "$engine_default" ]] && grep -qxF "$refused_line" "$t/err" && grep -q ' model-policy-template-refused file=' "$t/sched-agent/supervisor-inbox" || fail "scheduler fallback: $sched_out $(cat "$t/err")"

# Template and live both refused (an older engine that outlives apply): the engine default is the effective policy, read-only.
live_line="model-policy-live-refused file=$t/agent/model-policy.json using=engine-default"
both="$t/both"; rm -rf "$both"; mkdir -p "$both"
jq '.roles.work.provider = "bogus"' "$engine_default" > "$both/model-policy.json"
both_sum="$(cksum < "$both/model-policy.json")"
out="$(load "$both" "$engine" 2>"$t/err")" || fail "both refused: lib.sh did not load: $(cat "$t/err")"
[[ "$(sed -n 2p <<< "$out")" == "$MODEL_POLICY_TEST_WORK_IDENTITY" ]] || fail "both refused: work identity $(sed -n 2p <<< "$out")"
[[ "$(grep -c '^model-policy-live-refused ' "$t/err")" == 1 ]] && grep -qxF "model-policy-live-refused file=$both/model-policy.json using=engine-default" "$t/err" || fail "both refused: stderr: $(cat "$t/err")"
[[ "$(cksum < "$both/model-policy.json")" == "$both_sum" ]] || fail 'both refused: live bytes changed'
load "$both" "$engine" >/dev/null 2>&1 || fail 'both refused: second load failed'
[[ "$(grep -c ' model-policy-live-refused file=' "$both/supervisor-inbox")" == 1 ]] || fail 'both refused: live alert was not once per content'
jq '.roles.work.provider = "bogus2"' "$engine_default" > "$both/model-policy.json"
load "$both" "$engine" >/dev/null 2>&1 || fail 'both refused: changed live content failed'
[[ "$(grep -c ' model-policy-live-refused file=' "$both/supervisor-inbox")" == 2 ]] || fail 'both refused: new live content was not alerted'

# A refused live file under a valid template still fails hard, with no line.
if load "$both" "$engine" "$valid" >"$t/out" 2>"$t/err"; then fail 'refused live with a valid template loaded'; fi
! grep -q 'model-policy-.*-refused' "$t/err" || fail "refused live with a valid template used a fallback: $(cat "$t/err")"

hi="$t/hi"; rm -rf "$hi"; mkdir -p "$hi"
jq '.schema_version += 1' "$engine_default" > "$hi/model-policy.json"; hi_sum="$(cksum < "$hi/model-policy.json")"
out="$(load "$hi" "$engine" 2>"$t/err")" || fail "newer live: $(cat "$t/err")"
[[ "$(sed -n 2p <<< "$out")" == "$MODEL_POLICY_TEST_WORK_IDENTITY" && "$(cksum < "$hi/model-policy.json")" == "$hi_sum" ]] && ! grep -q '^model-policy-live-refused ' "$t/err" || fail "newer live: $(cat "$t/err")"

copy_agent_library "$t/tight-engine"
sed -i 's|\.schema_version == \$canonical\.schema_version$|& and has("tightened")|' "$t/tight-engine/lib.d/model-policy.sh"
grep -q 'has("tightened")' "$t/tight-engine/lib.d/model-policy.sh" || fail 'tightened validator fixture did not apply'
jq '.tightened = true' "$engine_default" > "$t/tight-engine/model-policy.default.json"
tight="$t/tight"; rm -rf "$tight"; mkdir -p "$tight"; jq -S . "$engine_default" > "$tight/model-policy.json"
mkdir -p "$t/cfg-old"; cp "$engine_default" "$t/cfg-old/model-policy.default.json"
out="$(load "$tight" "$t/tight-engine" "$t/cfg-old" 2>"$t/err")" || fail "tightened engine: $(cat "$t/err")"
[[ "$(sed -n 1p <<< "$out")" == "$t/cfg-old/model-policy.default.json" && "$(sed -n 2p <<< "$out")" == "$MODEL_POLICY_TEST_WORK_IDENTITY" ]] \
  && ! grep -q '^model-policy-.*-refused ' "$t/err" || fail "tightened engine: $out $(cat "$t/err")"

echo 'PASS model-policy default: pack policy with the default pack dir, generic policy without a pack'
