#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
land_script_dir="$script_dir"
source "$script_dir/land-direct-main-policy.sh"
fixture="$test_env_root/land-pin-preflight"
engine_repo="$fixture/engine"
live_artifact="$fixture/live"
mkdir -p "$engine_repo/engine" "$engine_repo/.agents/skills/implement" "$engine_repo/tools" "$engine_repo/.zenoforge/build/pack" "$live_artifact/engine"

fail() { printf 'land-pin-preflight.test.sh: %s\n' "$*" >&2; exit 1; }

git init -q -b main "$engine_repo"
git -C "$engine_repo" config user.name 'pin preflight fixture'
git -C "$engine_repo" config user.email 'pin-preflight@example.invalid'
printf 'base\n' > "$engine_repo/engine/runtime.sh"
printf 'skill\n' > "$engine_repo/.agents/skills/implement/SKILL.md"
printf 'tool\n' > "$engine_repo/tools/pin-vecta.sh"
printf 'tool\n' > "$engine_repo/tools/auto-pin.sh"
printf '{"hook":"unused"}\n' > "$engine_repo/.zenoforge/build.json"
printf 'override\n' > "$engine_repo/.zenoforge/build/overrides.tsv"
printf 'pack\n' > "$engine_repo/.zenoforge/build/pack/config.json"
printf 'intended\n' > "$engine_repo/.zenoforge/build/intended-changes.tsv"
git -C "$engine_repo" add -A
git -C "$engine_repo" commit -qm 'fixture base'
base="$(git -C "$engine_repo" rev-parse HEAD)"

printf 'engine change\n' > "$engine_repo/engine/runtime.sh"
git -C "$engine_repo" add engine/runtime.sh
git -C "$engine_repo" commit -qm 'fixture engine change'
engine_head="$(git -C "$engine_repo" rev-parse HEAD)"
land_engine_pin_sensitive_range "$engine_repo" "$base" "$engine_head" \
  || fail 'engine source change did not select the artifact preflight'
land_engine_pin_sensitive_path tools/auto-pin.sh || fail 'auto-pin changes did not select the artifact preflight'

git -C "$engine_repo" checkout -q -b product-config "$base"
printf '{"hook":"product"}\n' > "$engine_repo/.zenoforge/build.json"
printf 'new override\n' > "$engine_repo/.zenoforge/build/overrides.tsv"
printf 'new pack\n' > "$engine_repo/.zenoforge/build/pack/config.json"
printf 'new intended row\n' > "$engine_repo/.zenoforge/build/intended-changes.tsv"
git -C "$engine_repo" add -A
git -C "$engine_repo" commit -qm 'fixture product config change'
product_head="$(git -C "$engine_repo" rev-parse HEAD)"
if land_engine_pin_sensitive_range "$engine_repo" "$base" "$product_head"; then
  fail 'product config-only change selected the engine artifact preflight'
fi

calls="$fixture/calls"
runner="$live_artifact/engine/pin-build.sh"
cat > "$runner" <<RUNNER
#!/usr/bin/env bash
set -euo pipefail
runner_dir="\$(cd -- "\$(dirname -- "\${BASH_SOURCE[0]}")" && pwd -P)"
case "\${1:-}" in
  --artifact-build)
    [[ \$# == 5 && \$4 == --out ]] || exit 2
    printf 'build %s %s\\n' "\$2" "\$3" >> "$calls"
    mkdir -p "\$5/\$3/engine"
    printf 'engine_sha=%s\\n' "\$3" > "\$5/\$3/BUILD-INFO"
    ;;
  --artifact-check)
    [[ \$# == 2 && -f \$2/BUILD-INFO && ! -e \$2/PACK-FILES && ! -e \$2/.zenoforge ]] || exit 3
    printf 'check %s\\n' "\$2" >> "$calls"
    ;;
  --artifact-preflight)
    [[ \$# == 2 && -f \$2/BUILD-INFO ]] || exit 4
    [[ ! -v AGENT_HOME && ! -v ZF_REPO_DIR && ! -v ZF_CONFIG_ROOT && ! -v VECTA_REPO_DIR && ! -v ZF_LOCAL_CLONE ]] || exit 5
    printf 'preflight %s\\n' "\$2" >> "$calls"
    if [[ -f "\$runner_dir/refuse-preflight" ]]; then
      printf 'fixture refusal: unsupported engine gate\\n' >&2
      exit 7
    fi
    ;;
  *) exit 2 ;;
esac
RUNNER
chmod +x "$runner"

function_file="$fixture/land-direct-main-preflight.sh"
sed -n '/^land_engine_pin_preflight() {/,/^}/p' "$script_dir/land-direct-main.sh" > "$function_file"
[[ -s "$function_file" ]] || fail 'could not extract the direct-land artifact admission function'
source "$function_file"
repo_root="$engine_repo"
mkdir -p "$fixture/agent"
ln -s "$live_artifact/engine" "$fixture/agent/engine-live"
AGENT_HOME="$fixture/agent"
export AGENT_HOME
land_pin_preflight_verified_key=""
: > "$calls"
land_engine_pin_preflight "$base" "$engine_head" >"$fixture/success.log" 2>&1 \
  || fail "direct-land artifact preflight refused a valid fixture: $(cat "$fixture/success.log")"
grep -Fq "engine artifact preflight passed selected_sha=$engine_head" "$fixture/success.log" || fail 'direct-land success omitted the selected SHA'
[[ "$(wc -l < "$calls")" == 3 ]] || fail 'build, check, and preflight did not each run once'
grep -Fq "build $engine_repo $engine_head" "$calls" || fail 'artifact build did not receive the repository and full SHA'
[[ "$(tail -1 "$calls")" == preflight\ */"$engine_head" ]] \
  || fail 'artifact preflight did not run on the selected artifact'
land_engine_pin_preflight "$base" "$engine_head" >"$fixture/memoized.log" 2>&1 \
  || fail 'same-range direct-land retry failed'
[[ "$(wc -l < "$calls")" == 3 ]] || fail 'same-range direct-land retry rebuilt the artifact'

: > "$calls"
if AGENT_HOME="$fixture/no-agent" land_engine_pin_preflight "$base" "$product_head" >"$fixture/product.log" 2>&1; then :; else
  fail 'product config-only direct landing was refused'
fi
[[ ! -s "$calls" ]] || fail 'product config-only direct landing invoked the engine artifact gate'

: > "$calls"
touch "$live_artifact/engine/refuse-preflight"
if output="$(land_engine_artifact_preflight "$engine_repo" "$engine_head" "$live_artifact" 2>&1)"; then
  fail 'a failed artifact preflight was accepted'
else
  status=$?
fi
[[ "$status" == 1 ]] || fail "artifact preflight returned unexpected status $status"
grep -Fq "selected sha=$engine_head refused: fixture refusal: unsupported engine gate" <<<"$output" \
  || fail "refusal omitted the selected SHA or reason: $output"

mkdir -p "$fixture/bin"
cat > "$fixture/bin/timeout" <<'TIMEOUT'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$TIMEOUT_ARGS"
printf 'simulated timeout\n' >&2
exit 124
TIMEOUT
chmod +x "$fixture/bin/timeout"
export TIMEOUT_ARGS="$fixture/timeout.args"
if output="$(PATH="$fixture/bin:$PATH" land_engine_artifact_preflight "$engine_repo" "$engine_head" "$live_artifact" 2>&1)"; then
  fail 'a timed-out artifact preflight was accepted'
else
  status=$?
fi
[[ "$status" == 1 ]] || fail "timed-out artifact preflight returned unexpected status $status"
grep -Fq '500s bash -c' "$TIMEOUT_ARGS" || fail 'artifact timeout can outlive the merge lane refusal deadline'
grep -Fq "selected sha=$engine_head refused: artifact preflight timed out" <<<"$output" \
  || fail "timeout refusal omitted the selected SHA or reason: $output"

if land_engine_artifact_preflight "$engine_repo" short "$live_artifact" >"$fixture/invalid-sha.log" 2>&1; then
  fail 'a short candidate SHA was accepted'
fi
grep -Fq 'selected sha=short refused: candidate SHA must be a full commit SHA' "$fixture/invalid-sha.log" \
  || fail 'invalid SHA refusal omitted the selected value and reason'

printf 'land-pin-preflight.test.sh: artifact-owned admission and product-config selection PASS\n'
