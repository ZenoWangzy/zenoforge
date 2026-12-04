#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
t="$test_env_root/publish-preflight"
cleanup_publish_preflight_test() {
  chmod -R u+w -- "$t" 2>/dev/null || :
  test_env_chain_exit "$test_env_root" "$test_env_prior_exit"
}
trap cleanup_publish_preflight_test EXIT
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

engine_repo="$t/engine-repo"
artifact_root="$t/engine-releases"
mkdir -p "$engine_repo/engine/publish-preflight" \
  "$engine_repo/.agents/skills/implement" "$engine_repo/.agents/skills/code-review" \
  "$engine_repo/.agents/skills/tdd"
cp "$here/../pin-build.sh" "$engine_repo/engine/pin-build.sh"
cp "$here/run.sh" "$engine_repo/engine/publish-preflight/run.sh"
cp "$here/gates.tsv" "$engine_repo/engine/publish-preflight/gates.tsv"
cp "$here/pin-gates.tsv" "$engine_repo/engine/publish-preflight/pin-gates.tsv"
printf 'true\n' > "$engine_repo/engine/release-input.sh"
printf 'skill\n' > "$engine_repo/.agents/skills/implement/SKILL.md"
printf 'skill\n' > "$engine_repo/.agents/skills/code-review/SKILL.md"
printf 'skill\n' > "$engine_repo/.agents/skills/tdd/SKILL.md"
git -C "$engine_repo" init -q --initial-branch=main
git -C "$engine_repo" config user.name 'preflight artifact fixture'
git -C "$engine_repo" config user.email 'preflight-artifact@example.invalid'
git -C "$engine_repo" add -A
git -C "$engine_repo" commit -qm 'engine policy fixture'
engine_sha=$(git -C "$engine_repo" rev-parse HEAD)
artifact="$artifact_root/$engine_sha"
bash "$here/../pin-build.sh" --artifact-build "$engine_repo" "$engine_sha" --out "$artifact_root" >/dev/null \
  || { echo 'FAIL: could not prepare engine-owned policy fixture' >&2; exit 1; }
out=$(env -i PATH="$PATH" bash "$artifact/engine/publish-preflight/run.sh" --artifact "$artifact" 2>&1) \
  || { printf 'FAIL: targetless artifact policy preflight refused: %s\n' "$out" >&2; exit 1; }
grep -Fq "OK SHA=$engine_sha" <<<"$out" \
  || { printf 'FAIL: artifact policy result omitted its SHA: %s\n' "$out" >&2; exit 1; }
! grep -Eq 'resolved-config|suite-set|dropped-file-refs|advisor-runner|prompt-contract' <<<"$out" \
  || { printf 'FAIL: product integration gate ran as an engine pin gate: %s\n' "$out" >&2; exit 1; }
printf 'resolved-config\n' > "$engine_repo/engine/publish-preflight/pin-gates.tsv"
git -C "$engine_repo" add engine/publish-preflight/pin-gates.tsv
git -C "$engine_repo" commit -qm 'engine policy names a target gate'
unsupported_sha=$(git -C "$engine_repo" rev-parse HEAD)
unsupported_artifact="$artifact_root/$unsupported_sha"
bash "$here/../pin-build.sh" --artifact-build "$engine_repo" "$unsupported_sha" --out "$artifact_root" >/dev/null \
  || { echo 'FAIL: could not build engine artifact for policy refusal check' >&2; exit 1; }
if out=$(env -i PATH="$PATH" bash "$here/../pin-build.sh" --artifact-check "$unsupported_artifact" 2>&1); then
  echo 'FAIL: engine artifact check accepted a target-specific gate' >&2
  exit 1
fi
grep -Fq "SHA=$unsupported_sha" <<<"$out" && grep -Fq "unsupported target-specific gate 'resolved-config'" <<<"$out" \
  || { printf 'FAIL: artifact check refusal omitted its SHA or reason: %s\n' "$out" >&2; exit 1; }
if out=$(env -i PATH="$PATH" bash "$unsupported_artifact/engine/publish-preflight/run.sh" --artifact "$unsupported_artifact" 2>&1); then
  echo 'FAIL: engine-owned policy accepted a target-specific gate' >&2
  exit 1
fi
grep -Fq "SHA=$unsupported_sha" <<<"$out" && grep -Fq "unsupported target-specific gate 'resolved-config'" <<<"$out" \
  || { printf 'FAIL: target-specific gate refusal omitted its SHA or reason: %s\n' "$out" >&2; exit 1; }
echo "run.test.sh: product preflight unchanged; engine artifact uses only its declared policy and refuses target gates PASS"
