#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
trap 'rm -rf -- "$test_env_root"' EXIT
t="$test_env_root/publish-preflight"
mkdir -p "$t/live/engine/state" "$t/new/engine/state" "$t/repo/.zenoforge/state"
engine_sha=0123456789abcdef0123456789abcdef01234567
printf 'zenoforge_sha=%s\n' "$engine_sha" > "$t/new/BUILD-INFO"
printf '%s\n' 'value="$(zf_config_file state/value.json)"' > "$t/live/engine/reader.sh"
cp "$t/live/engine/reader.sh" "$t/new/engine/reader.sh"
echo '{"value":"same"}' > "$t/live/engine/state/value.json"
cp "$t/live/engine/state/value.json" "$t/new/engine/state/value.json"
echo '{"value":"same"}' > "$t/repo/.zenoforge/state/value.json"
echo '{"pipeline_suite_roots":[]}' > "$t/repo/.zenoforge/ci.json"
git -C "$t" init -q repo && git -C "$t/repo" config user.email test && git -C "$t/repo" config user.name test
git -C "$t/repo" add -A && git -C "$t/repo" commit -qm initial
base_ref=$(git -C "$t/repo" rev-parse HEAD)
out=$(bash "$here/run.sh" "$t/live" "$t/new" "$t/repo" "$base_ref" "$base_ref" 2>&1) || { echo "FAIL: clean preflight: $out"; exit 1; }
grep -q 'unit-paths-check: OK' <<<"$out" && grep -q 'resolved-config-check: OK' <<<"$out" \
  && grep -q 'suite-set-check: OK' <<<"$out" && grep -q 'dropped-file-refs-check: OK' <<<"$out" \
  && grep -q 'prompt-contract: ' <<<"$out" || { echo "FAIL: missing successful check: $out"; exit 1; }

# A live unit path failure stops the runner before resolved-config or suite checks.
mkdir -p "$t/live/engine" "$HOME/.config/systemd/user"
touch "$t/live/engine/retained.sh"
echo "ExecStart=$BASH %h/.agent/engine-live/retained.sh" > "$HOME/.config/systemd/user/example.service"
out=$(bash "$here/run.sh" "$t/live" "$t/new" "$t/repo" "$base_ref" "$base_ref" 2>&1) && { echo "FAIL: expected unit-path failure"; exit 1; }
grep -q 'publish-preflight: unit-paths check failed' <<<"$out" \
  && ! grep -q 'resolved-config-check:' <<<"$out" || { echo "FAIL: did not stop at unit-path failure: $out"; exit 1; }
rm "$HOME/.config/systemd/user/example.service"

# A resolved config change fails when no intended list is supplied.
echo '{"value":"changed"}' > "$t/repo/.zenoforge/state/value.json"
git -C "$t/repo" add -A && git -C "$t/repo" commit -qm changed
new_ref=$(git -C "$t/repo" rev-parse HEAD)
out=$(bash "$here/run.sh" "$t/live" "$t/new" "$t/repo" "$base_ref" "$new_ref" 2>&1) && { echo "FAIL: unlisted config change passed"; exit 1; }
grep -q 'CHANGED state/value.json' <<<"$out" && grep -q 'publish-preflight: resolved-config check failed' <<<"$out" \
  && ! grep -q 'suite-set-check: OK' <<<"$out" || { echo "FAIL: did not stop at config failure: $out"; exit 1; }
printf 'state/value.json\tplanned update\t%s\n' "$engine_sha" > "$t/intended.tsv"
out=$(bash "$here/run.sh" "$t/live" "$t/new" "$t/repo" "$base_ref" "$new_ref" "$t/intended.tsv" 2>&1) \
  || { echo "FAIL: intended config change: $out"; exit 1; }
grep -q 'changed as intended state/value.json' <<<"$out" && grep -q 'suite-set-check: OK' <<<"$out" \
  || { echo "FAIL: intended change was not accepted: $out"; exit 1; }
mkdir -p "$t/repo/.zenoforge"
printf '{"batchRunner":"scripts/ops/run-advisor-batch.sh"}\n' > "$t/repo/.zenoforge/advisor.json"
git -C "$t/repo" add -A && git -C "$t/repo" commit -qm fork-runner
fork_ref=$(git -C "$t/repo" rev-parse HEAD)
if out=$(bash "$here/run.sh" "$t/live" "$t/new" "$t/repo" "$new_ref" "$fork_ref" "$t/intended.tsv" 2>&1); then
  echo "FAIL: batchRunner passed preflight: $out"; exit 1
fi
grep -q 'advisor.json sets batchRunner' <<<"$out" || { echo "FAIL: wrong batchRunner refusal: $out"; exit 1; }
printf '{"commentDisclaimer":"x"}\n' > "$t/repo/.zenoforge/advisor.json"
git -C "$t/repo" add -A && git -C "$t/repo" commit -qm no-fork
clean_ref=$(git -C "$t/repo" rev-parse HEAD)
out=$(bash "$here/run.sh" "$t/live" "$t/new" "$t/repo" "$new_ref" "$clean_ref" "$t/intended.tsv" 2>&1) \
  || { echo "FAIL: advisor.json without batchRunner refused: $out"; exit 1; }

pin_live="$t/pin-live"
pin_new="$t/pin-new"
mkdir -p "$pin_live/engine" "$pin_new/engine/publish-preflight"
cp -a "$here" "$pin_new/engine/publish-preflight"
cp "$here/unit-paths-check.sh" "$pin_new/engine/publish-preflight/"
cp "$here/dropped-file-refs-check.py" "$pin_new/engine/publish-preflight/"
cp "$here/suite-set-check.py" "$pin_new/engine/publish-preflight/"
cp "$here/intended_changes.py" "$pin_new/engine/publish-preflight/"
printf 'engine-only\n' > "$pin_live/engine/kept.sh"
cp "$pin_live/engine/kept.sh" "$pin_new/engine/kept.sh"
printf 'unit-paths\ndropped-file-refs\n' > "$pin_new/engine/publish-preflight/pin-gates.tsv"
out=$(ZF_REPO_DIR="$t/no-target" ZF_CONFIG_ROOT="$t/no-target/.zenoforge" \
  bash "$pin_new/engine/publish-preflight/run.sh" --engine-pin "$pin_live" "$pin_new" 2>&1) \
  || { echo "FAIL: engine-only preflight without target checkout: $out"; exit 1; }
grep -q 'publish-preflight: checking unit paths' <<<"$out" \
  && grep -q 'publish-preflight: checking dropped file references' <<<"$out" \
  && grep -q 'publish-preflight: OK' <<<"$out" || { echo "FAIL: engine-only preflight skipped engine policy: $out"; exit 1; }
printf 'resolved-config\n' > "$pin_new/engine/publish-preflight/pin-gates.tsv"
out=$(ZF_REPO_DIR="$t/no-target" ZF_CONFIG_ROOT="$t/no-target/.zenoforge" \
  bash "$pin_new/engine/publish-preflight/run.sh" --engine-pin "$pin_live" "$pin_new" 2>&1) && \
  { echo 'FAIL: engine-only preflight accepted a product gate'; exit 1; }
grep -q 'publish-preflight: unsupported engine pin gate: resolved-config' <<<"$out" \
  || { echo "FAIL: engine-only refusal did not name the gate: $out"; exit 1; }
echo "run.test.sh: PASS"
