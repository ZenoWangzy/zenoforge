#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
land_script="$script_dir/land-direct-main.sh"
tmp="$test_env_root/land-pin-preflight"
mkdir -p "$tmp"
test_env_prior_exit=$(trap -p EXIT)
cleanup_fixture() {
  find "$test_env_root" -depth -type d -exec chmod u+w -- {} + 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_fixture EXIT
fail() { printf 'land-pin-preflight.test.sh: %s\n' "$*" >&2; exit 1; }

function_file="$tmp/land-pin-preflight.sh"
sed -n '/^land_engine_pin_preflight() {/,/^}/p' "$land_script" > "$function_file"
[[ -s "$function_file" ]] || fail 'could not extract land_engine_pin_preflight'
land_pin_preflight_verified_key=""
source "$function_file"
with_preflight_slot() { "$@"; }

engine_repo="$tmp/engine"
mkdir -p "$engine_repo/engine" "$engine_repo/.agents/skills/code-review" "$engine_repo/.agents/skills/web-advisor-provider"
cp "$script_dir/engine-sync.sh" "$script_dir/pin-build.sh" "$script_dir/engine-pin.sh" "$engine_repo/engine/"
cp -a "$script_dir/publish-preflight" "$engine_repo/engine/"
printf 'name: code-review\n' > "$engine_repo/.agents/skills/code-review/SKILL.md"
printf 'name: web-advisor-provider\n' > "$engine_repo/.agents/skills/web-advisor-provider/SKILL.md"
printf 'module.exports = {}\n' > "$engine_repo/.agents/skills/web-advisor-provider/ask.cjs"
chmod +x "$engine_repo/engine/engine-sync.sh"
git init -q "$engine_repo"
git -C "$engine_repo" config user.name 'pin preflight fixture'
git -C "$engine_repo" config user.email 'pin-preflight@example.invalid'
git -C "$engine_repo" add -A
git -C "$engine_repo" commit -qm 'engine release base'
base="$(git -C "$engine_repo" rev-parse HEAD)"

printf '{"release_input":"candidate"}\n' > "$engine_repo/engine/release-input.json"
git -C "$engine_repo" add engine/release-input.json
git -C "$engine_repo" commit -qm 'engine release candidate'
head="$(git -C "$engine_repo" rev-parse HEAD)"

agent="$tmp/agent"
mkdir -p "$agent/engine-versions"
AGENT_HOME="$agent" ZF_LOCAL_CLONE="$engine_repo" ZF_BUILD_ENGINE="$base" ZF_PIN_PATH=1 \
  bash "$script_dir/engine-sync.sh" --build "$base" --out "$agent/engine-versions" >/dev/null
ln -s "engine-versions/$base/engine" "$agent/engine-live"

out="$tmp/out"
run_preflight() {
  repo_root="$engine_repo"
  AGENT_HOME="$agent"
  ZF_LOCAL_CLONE="$engine_repo"
  unset ZF_REPO_DIR ZF_CONFIG_ROOT ZF_PIN_SNAPSHOT VECTA_REPO_DIR
  land_pin_preflight_verified_key=""
  land_engine_pin_preflight "$base" "$head" > "$out" 2>&1
}

run_preflight || fail "engine release preflight failed without a target checkout: $(tail -10 "$out")"
grep -Fq "engine pin preflight start sha=$head" "$out" || fail 'preflight did not report the selected engine SHA'
grep -Fq 'pin-build: built ' "$out" && grep -Fq "$head" "$out" || fail 'engine release artifact was not built'
grep -Fq 'pin-build: check OK' "$out" || fail 'engine release artifact was not checked'
grep -Fq 'publish-preflight: checking unit paths' "$out" || fail 'engine-owned publish preflight did not run'
grep -Fq 'publish-preflight: checking dropped file references' "$out" || fail 'engine-owned dropped-file preflight did not run'
grep -Fq 'publish-preflight: OK' "$out" || fail 'engine release preflight did not pass'
[[ ! -e "$tmp/target" ]] || fail 'preflight created or mounted a target checkout'

printf 'resolved-config\n' > "$engine_repo/engine/publish-preflight/pin-gates.tsv"
git -C "$engine_repo" add engine/publish-preflight/pin-gates.tsv
git -C "$engine_repo" commit -qm 'engine release policy refuses target gates'
head="$(git -C "$engine_repo" rev-parse HEAD)"
out="$tmp/refused.out"
status=0
run_preflight || status=$?
[[ "$status" -eq 1 ]] || fail "target-specific gate was accepted by engine pin policy (exit $status)"
grep -Fq "engine pin preflight start sha=$head" "$out" || fail 'refusal did not report the selected engine SHA'
grep -Fq 'publish-preflight: unsupported engine pin gate: resolved-config' "$out" || fail 'refusal reason was not reported'
[[ ! -e "$tmp/target" ]] || fail 'refusal created or mounted a target checkout'

printf 'land-pin-preflight.test.sh: PASS\n'
