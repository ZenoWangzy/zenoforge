#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

repo_root="$MODEL_POLICY_TEST_REPO"
fixture="$test_env_root/pin-dry"
engine_repo="$fixture/engine"
live_artifact="$fixture/live"
calls="$fixture/calls"
mkdir -p "$engine_repo/engine" "$live_artifact/engine"
git init -q -b main "$engine_repo"
git -C "$engine_repo" config user.name 'pin dry fixture'
git -C "$engine_repo" config user.email 'pin-dry@example.invalid'
printf 'candidate engine input\n' > "$engine_repo/engine/runtime.sh"
git -C "$engine_repo" add engine/runtime.sh
git -C "$engine_repo" commit -qm 'fixture engine input'
head="$(git -C "$engine_repo" rev-parse HEAD)"

fail() { printf 'zf-pin-dry.test.sh: %s\n' "$*" >&2; exit 1; }

cat > "$live_artifact/engine/pin-build.sh" <<RUNNER
#!/usr/bin/env bash
set -euo pipefail
runner_dir="\$(cd -- "\$(dirname -- "\${BASH_SOURCE[0]}")" && pwd -P)"
case "\${1:-}" in
  --artifact-build)
    [[ \$# == 5 && \$4 == --out && \$2 == "$engine_repo" && \$3 == "$head" ]] || exit 2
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
chmod +x "$live_artifact/engine/pin-build.sh"

: > "$calls"
output="$(AGENT_HOME="$fixture/no-agent-home" ZF_REPO_DIR="$fixture/no-target" \
  ZF_CONFIG_ROOT="$fixture/no-target-config" VECTA_REPO_DIR="$fixture/no-target" \
  bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" "$live_artifact" 2>&1)" \
  || fail "targetless artifact preflight refused: $output"
grep -Fq "selected sha=$head passed" <<<"$output" || fail 'pass output omitted the selected SHA'
[[ "$(wc -l < "$calls")" == 3 ]] || fail 'artifact build, check, and preflight did not each run once'
grep -Fq "build $engine_repo $head" "$calls" || fail 'artifact builder did not receive the engine repository and full SHA'
[[ "$(tail -1 "$calls")" == preflight\ */"$head" ]] || fail 'preflight did not receive the built candidate artifact'

retained="$fixture/retained"
mkdir -p "$retained"
: > "$calls"
output="$(bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" "$live_artifact" --keep-artifact-in "$retained" 2>&1)" \
  || fail "artifact preflight refused to retain its output: $output"
[[ -f "$retained/$head/BUILD-INFO" ]] || fail 'requested artifact output was removed after preflight'
[[ "$(wc -l < "$calls")" == 3 ]] || fail 'retained artifact path changed build, check, or preflight calls'

mkdir -p "$fixture/nonempty"
touch "$fixture/nonempty/occupied"
if output="$(bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" "$live_artifact" --keep-artifact-in "$fixture/nonempty" 2>&1)"; then
  fail 'the artifact preflight reused a nonempty output directory'
fi
grep -Fq 'retained artifact output must be an existing empty directory' <<<"$output" \
  || fail 'nonempty artifact output refusal omitted its reason'

touch "$live_artifact/engine/refuse-preflight"
if output="$(bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" "$live_artifact" 2>&1)"; then
  fail 'a failed artifact preflight was accepted'
else
  status=$?
fi
[[ "$status" == 1 ]] || fail "artifact refusal returned unexpected status $status"
grep -Fq "selected sha=$head refused: fixture refusal: unsupported engine gate" <<<"$output" \
  || fail "artifact refusal omitted the selected SHA or reason: $output"

if bash "$repo_root/tools/zf-pin-dry.sh" "$engine_repo" "$head" "$live_artifact" "$fixture/no-target" >"$fixture/arguments.log" 2>&1; then
  fail 'the artifact preflight runner accepted a target checkout argument'
else
  status=$?
fi
[[ "$status" == 2 ]] || fail "unexpected runner argument status $status"
grep -Fq 'usage: zf-pin-dry.sh <engine-repository> <full-candidate-sha> <live-engine-artifact> [--keep-artifact-in <empty-directory>]' "$fixture/arguments.log" \
  || fail 'runner usage does not expose its three engine-owned inputs'

printf 'zf-pin-dry.test.sh: engine artifact preflight requires no target checkout PASS\n'
