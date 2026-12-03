#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../engine" && pwd -P)/test-env.sh"

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
engine_dir=$(cd -- "$script_dir/../engine" && pwd -P)
tmp="$test_env_root/pin-vecta"
cleanup_pin_vecta_test() {
  chmod -R u+w -- "$tmp" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_pin_vecta_test EXIT
engine_repo="$tmp/engine"
agent="$tmp/agent"
state="$tmp/state"
mkdir -p "$tmp/bin" "$tmp/tmp" "$engine_repo/engine" \
  "$engine_repo/.agents/skills/code-review" "$engine_repo/.agents/skills/web-advisor-provider"
export TMPDIR="$tmp/tmp" PATH="$tmp/bin:$PATH"

fail() { printf 'pin-vecta.test.sh: %s\n' "$*" >&2; exit 1; }
ok() { printf 'pin-vecta.test.sh: %s\n' "$*"; }

cat > "$tmp/bin/systemd-run" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
while (($#)) && [[ "$1" != -- ]]; do shift; done
shift
exec "$@"
SH
cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' '[{"workflow_runs":[]}]'
SH
chmod +x "$tmp/bin/systemd-run" "$tmp/bin/gh"

cp "$engine_dir/engine-sync.sh" "$engine_dir/pin-build.sh" "$engine_dir/engine-pin.sh" "$engine_repo/engine/"
cp -a "$engine_dir/publish-preflight" "$engine_repo/engine/"
printf 'name: code-review\n' > "$engine_repo/.agents/skills/code-review/SKILL.md"
printf 'name: web-advisor-provider\n' > "$engine_repo/.agents/skills/web-advisor-provider/SKILL.md"
printf 'module.exports = {}\n' > "$engine_repo/.agents/skills/web-advisor-provider/ask.cjs"
chmod +x "$engine_repo/engine/engine-sync.sh"
git init -q "$engine_repo"
git -C "$engine_repo" config user.name 'pin release fixture'
git -C "$engine_repo" config user.email 'pin-release@example.invalid'
git -C "$engine_repo" add -A
git -C "$engine_repo" commit -qm 'engine release base'
old_engine=$(git -C "$engine_repo" rev-parse HEAD)

printf '{"candidate":"release input"}\n' > "$engine_repo/engine/release-input.json"
git -C "$engine_repo" add engine/release-input.json
git -C "$engine_repo" commit -qm 'engine release candidate'
new_engine=$(git -C "$engine_repo" rev-parse HEAD)

mkdir -p "$agent/engine-versions"
AGENT_HOME="$agent" ZF_LOCAL_CLONE="$engine_repo" ZF_BUILD_ENGINE="$old_engine" ZF_PIN_PATH=1 \
  bash "$engine_dir/engine-sync.sh" --build "$old_engine" --out "$agent/engine-versions" >/dev/null
ln -s "engine-versions/$old_engine/engine" "$agent/engine-live"
mkdir -p "$state"
printf '%s\n' "$old_engine" > "$state/engine-pin"

run_pin() {
  local sha="$1"
  env -u ZF_REPO_DIR -u ZF_CONFIG_ROOT -u ZF_PIN_SNAPSHOT \
    AGENT_HOME="$agent" ZF_STATE_HOME="$state" ZF_LOCAL_CLONE="$engine_repo" \
    ZF_PIN_PATH=1 GH="$tmp/bin/gh" bash "$script_dir/pin-vecta.sh" "$sha" --engine-pin
}

if ! run_pin "$new_engine" > "$tmp/pin.out" 2>&1; then
  cat "$tmp/pin.out" >&2
  fail 'engine release pin failed without a target checkout'
fi
grep -Fq "pin-vecta: selected sha=$new_engine active=$old_engine" "$tmp/pin.out" \
  || fail 'pin did not report the selected engine SHA'
grep -Fq 'pin-build: check OK' "$tmp/pin.out" || fail 'pin artifact was not checked'
grep -Fq 'publish-preflight: OK' "$tmp/pin.out" || fail 'engine-owned publish preflight did not pass'
[[ "$(cat "$state/engine-pin")" == "$new_engine" ]] || fail 'desired engine pin has the wrong SHA'
[[ ! -e "$state/engine-pin-configs" ]] || fail 'pin preparation created a target config snapshot'
[[ ! -e "$tmp/target" ]] || fail 'pin preparation created or mounted a target checkout'
ok 'engine release pin uses no target checkout or config snapshot'

AGENT_HOME="$agent" ZF_LOCAL_CLONE="$engine_repo" ZF_BUILD_ENGINE="$new_engine" ZF_PIN_PATH=1 \
  bash "$engine_dir/engine-sync.sh" --build "$new_engine" --out "$agent/engine-versions" >/dev/null
ln -sfn "engine-versions/$new_engine/engine" "$agent/engine-live"
if ! run_pin "$old_engine" > "$tmp/rollback.out" 2>&1; then
  cat "$tmp/rollback.out" >&2
  fail 'rollback pin failed without a target checkout'
fi
grep -Fq "pin-vecta: selected sha=$old_engine active=$new_engine" "$tmp/rollback.out" \
  || fail 'rollback did not report its selected engine SHA'
[[ "$(cat "$state/engine-pin")" == "$old_engine" ]] || fail 'rollback did not update the desired engine SHA'
[[ ! -e "$tmp/target" ]] || fail 'rollback created or mounted a target checkout'
ok 'rollback is prepared and verified from the engine release artifact'

printf 'resolved-config\n' > "$engine_repo/engine/publish-preflight/pin-gates.tsv"
git -C "$engine_repo" add engine/publish-preflight/pin-gates.tsv
git -C "$engine_repo" commit -qm 'engine release policy contains a product gate'
refused_engine=$(git -C "$engine_repo" rev-parse HEAD)
status=0
run_pin "$refused_engine" > "$tmp/refused.out" 2>&1 || status=$?
[[ "$status" -eq 1 ]] || fail "engine-owned policy refusal had exit $status"
grep -Fq "pin-vecta: selected sha=$refused_engine active=$new_engine" "$tmp/refused.out" \
  || fail 'refusal did not report the selected engine SHA'
grep -Fq 'publish-preflight: unsupported engine pin gate: resolved-config' "$tmp/refused.out" \
  || fail 'refusal did not report the engine-owned policy reason'
[[ "$(cat "$state/engine-pin")" == "$old_engine" ]] || fail 'refused pin changed the desired engine SHA'
[[ ! -e "$tmp/target" ]] || fail 'refusal created or mounted a target checkout'
ok 'engine-owned refusal preserves the desired pin and names the reason'

printf 'pin-vecta.test.sh: PASS\n'
