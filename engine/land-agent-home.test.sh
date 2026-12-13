#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture_root="$ZF_AGENT_TEST_ROOT/land-agent-home"
fixture_repo="$fixture_root/repo"
fixture_engine="$fixture_root/published/engine"
fixture_home="$fixture_root/deployed-home"
explicit_home="$fixture_root/explicit-home"
explicit_zf_home="$fixture_root/explicit-zf-home"
fake_live="$fixture_root/fake-live"
deploy_repo="$fixture_root/deploy-repo"
deploy_engine="$fixture_root/deploy-engine"

fail() {
  printf 'land-agent-home.test.sh: %s\n' "$*" >&2
  exit 1
}

mkdir -p "$fixture_repo" "$fixture_engine" "$fixture_home" "$explicit_home" "$explicit_zf_home" "$fake_live" \
  "$deploy_repo" "$deploy_engine"
git -C "$fixture_repo" init -q
git -C "$fixture_repo" checkout -q -b land-agent-home-test
git -C "$fixture_repo" config user.name 'land-agent-home fixture'
git -C "$fixture_repo" config user.email 'land-agent-home@example.invalid'
printf 'fixture repository\n' > "$fixture_repo/README.md"
git -C "$fixture_repo" add README.md
git -C "$fixture_repo" commit -q -m 'fixture: seed repo'

cp "$script_dir/land-direct-main.sh" "$fixture_engine/land-direct-main.sh"
cp "$script_dir/land-direct-main-bootstrap.sh" "$fixture_engine/land-direct-main-bootstrap.sh"
cp "$script_dir/land-shared-append.sh" "$fixture_engine/land-shared-append.sh"
{
  printf 'export ZF_HOME=%q\n' "$fixture_home"
  printf 'export ZF_REPO_DIR=%q\n' "$deploy_repo"
  printf 'export ZF_ENGINE_DIR=%q\n' "$deploy_engine"
} > "$fixture_engine/deploy.env"
cat > "$fake_live/land-queue.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'resolved_agent_home=%s\n' "${AGENT_HOME:-}"
printf 'repo_dir=%s\n' "${ZF_REPO_DIR:-}"
printf 'engine_dir=%s\n' "${ZF_ENGINE_DIR:-}"
SH
chmod +x "$fake_live/land-queue.sh"

# Keep the entrypoint location check out of this handoff test so poisoned deploy.env paths reach --enqueue.
run_lander() (
  local requested_home="${1:-}"
  local requested_zf_home="${2:-}"
  cd "$fixture_repo"
  if [[ -n "$requested_home" ]]; then
    env -u ZF_HOME -u AGENT_HOME HOME="$HOME" AGENT_HOME="$requested_home" \
      ZF_ENGINE_DIR="$fixture_engine" ZF_LAND_CODE_SNAPSHOT="$fixture_root/published" \
      ZF_ENGINE_LIVE="$fake_live" \
      bash "$fixture_engine/land-direct-main.sh" --enqueue
  elif [[ -n "$requested_zf_home" ]]; then
    env -u ZF_HOME -u AGENT_HOME HOME="$HOME" ZF_HOME="$requested_zf_home" \
      ZF_ENGINE_DIR="$fixture_engine" ZF_LAND_CODE_SNAPSHOT="$fixture_root/published" \
      ZF_ENGINE_LIVE="$fake_live" \
      bash "$fixture_engine/land-direct-main.sh" --enqueue
  else
    env -u ZF_HOME -u AGENT_HOME HOME="$HOME" \
      ZF_ENGINE_DIR="$fixture_engine" ZF_LAND_CODE_SNAPSHOT="$fixture_root/published" \
      ZF_ENGINE_LIVE="$fake_live" \
      bash "$fixture_engine/land-direct-main.sh" --enqueue
  fi
)

deployment_output="$(run_lander)"
printf '%s\n' "$deployment_output"
grep -Fqx "resolved_agent_home=$fixture_home" <<< "$deployment_output" \
  || fail "expected deploy.env ZF_HOME=$fixture_home; got ${deployment_output#resolved_agent_home=}"
printf 'PASS: deploy.env ZF_HOME resolved without AGENT_HOME\n'
# The queue handoff gets no repo dir from deploy.env; the live queue resolves its own.
grep -Fqx "repo_dir=" <<< "$deployment_output" \
  || fail "deploy.env ZF_REPO_DIR leaked into the queue handoff: $(grep '^repo_dir=' <<< "$deployment_output" || true)"
printf 'PASS: deployment ZF_REPO_DIR did not leak into the queue handoff\n'
grep -Fqx "engine_dir=$fixture_engine" <<< "$deployment_output" \
  || fail "expected entrypoint engine $fixture_engine; got $(grep '^engine_dir=' <<< "$deployment_output" || true)"
printf 'PASS: deployment ZF_ENGINE_DIR did not replace the entrypoint engine\n'

explicit_output="$(run_lander "$explicit_home")"
printf '%s\n' "$explicit_output"
grep -Fqx "resolved_agent_home=$explicit_home" <<< "$explicit_output" \
  || fail "explicit AGENT_HOME should win; got ${explicit_output#resolved_agent_home=}"
printf 'PASS: explicit AGENT_HOME still wins\n'

explicit_zf_output="$(run_lander '' "$explicit_zf_home")"
printf '%s\n' "$explicit_zf_output"
grep -Fqx "resolved_agent_home=$explicit_zf_home" <<< "$explicit_zf_output" \
  || fail "explicit ZF_HOME should win; got $(grep '^resolved_agent_home=' <<< "$explicit_zf_output" || true)"
printf 'PASS: explicit ZF_HOME still wins\n'

printf 'return 1\n' > "$fixture_engine/deploy.env"
failed_source_output="$(run_lander)"
printf '%s\n' "$failed_source_output"
grep -Fqx "resolved_agent_home=$HOME/.zenoforge" <<< "$failed_source_output" \
  || fail "failing deploy.env source should fall back to HOME; got $(grep '^resolved_agent_home=' <<< "$failed_source_output" || true)"
printf 'PASS: failing deploy.env source falls back without aborting\n'

set +e
bootstrap_output="$(
  cd "$fixture_repo"
  env -u ZF_HOME -u AGENT_HOME -u ZF_REPO_DIR -u ZF_CONFIG_ROOT HOME="$HOME" \
    ZF_ENGINE_DIR="$fixture_engine" ZF_LAND_GIT_TIMEOUT_SECONDS=1 \
    bash "$fixture_engine/land-direct-main-bootstrap.sh" "$fixture_engine/land-direct-main.sh" --preflight-only 2>&1
)"
bootstrap_status=$?
set -e
[[ "$bootstrap_status" -ne 0 ]] || fail 'bootstrap should stop when the fixture has no origin remote'
grep -Fq 'could not fetch origin/main during startup sync' <<< "$bootstrap_output" \
  || fail "standalone bootstrap did not reach startup sync: $bootstrap_output"
if grep -Fq '/config.sh' <<< "$bootstrap_output"; then
  fail "standalone bootstrap attempted to source unpublished config.sh: $bootstrap_output"
fi
printf 'PASS: standalone bootstrap resolves its bundle without config.sh\n'

no_engine_root="$fixture_root/non-engine-target"
no_engine_repo="$no_engine_root/repo"
no_engine_remote="$no_engine_root/origin.git"
no_engine_code_repo="$no_engine_root/code"
no_engine_code_remote="$no_engine_root/code-origin.git"
missing_lint_engine="$no_engine_root/missing-lint-engine"
mkdir -p "$no_engine_repo/scripts" "$no_engine_repo/lessons" "$no_engine_code_repo"
git init --bare -q -b main "$no_engine_remote"
git init -q -b main "$no_engine_repo"
git -C "$no_engine_repo" config user.name 'land-direct-main fixture'
git -C "$no_engine_repo" config user.email 'land-direct-main@example.invalid'
cat > "$no_engine_repo/scripts/branch-delivery-policy.mjs" <<'MJS'
if (process.argv.includes('--classify-path-set')) process.stdout.write('eligible');
process.exit(0);
MJS
cp "$MODEL_POLICY_TEST_REPO/lessons/recurrence-ranking.json" "$no_engine_repo/lessons/recurrence-ranking.json"
git -C "$no_engine_repo" add scripts/branch-delivery-policy.mjs lessons/recurrence-ranking.json
git -C "$no_engine_repo" commit -qm 'seed target policy fixture'
git -C "$no_engine_repo" remote add origin "$no_engine_remote"
git -C "$no_engine_repo" push -qu origin main
git -C "$no_engine_repo" switch -qc fixture-topic
[[ ! -d "$no_engine_repo/engine" ]] || fail 'target fixture unexpectedly has an engine directory'
git init -q -b main "$no_engine_code_repo"
git -C "$no_engine_code_repo" config user.name 'land-direct-main code fixture'
git -C "$no_engine_code_repo" config user.email 'land-direct-main-code@example.invalid'
mkdir -p "$no_engine_code_repo/engine/mac-autopilot/scheduler.d"
for land_file in land-direct-main.sh land-direct-main-bootstrap.sh land-shared-append.sh git-merge-state-json.sh \
  supervisor-hold-lesson-lint.mjs lesson-lints.mjs pack-dir.mjs captured-error-lint.mjs reland-lint.mjs \
  formal-wiring-lint.mjs open-finding-lint.mjs; do
  cp "$script_dir/$land_file" "$no_engine_code_repo/engine/$land_file"
done
cp "$script_dir/focused-test-paths.mjs" "$script_dir/repo-wide-audit-tests.json" "$no_engine_code_repo/engine/"
cp "$script_dir/mac-autopilot/scheduler.d/escape-suite-runner.mjs" \
  "$no_engine_code_repo/engine/mac-autopilot/scheduler.d/escape-suite-runner.mjs"
git -C "$no_engine_code_repo" add engine
git -C "$no_engine_code_repo" commit -qm 'seed canonical engine fixture'
git init --bare -q -b main "$no_engine_code_remote"
git -C "$no_engine_code_repo" remote add origin "$no_engine_code_remote"
git -C "$no_engine_code_repo" push -qu origin main

set +e
bootstrap_startup_output="$(
  cd "$no_engine_repo"
  env -u ZF_HOME -u AGENT_HOME HOME="$HOME" AGENT_HOME="$AGENT_HOME" \
    bash "$no_engine_code_repo/engine/land-direct-main-bootstrap.sh" \
      "$no_engine_root/missing-entry" --preflight-only 2>&1
)"
bootstrap_startup_status=$?
set -e
[[ "$bootstrap_startup_status" -ne 0 ]] || fail 'bootstrap should refuse a missing startup entry'
[[ "$(grep -c '^land-direct-main: preflight verdict=' <<< "$bootstrap_startup_output" || true)" == 1 ]] \
  || fail "bootstrap startup failure must print exactly one verdict line: $bootstrap_startup_output"
[[ "$(tail -n 1 <<< "$bootstrap_startup_output")" == 'land-direct-main: preflight verdict=refused status=1' ]] \
  || fail "bootstrap startup verdict was not its final line: $bootstrap_startup_output"
printf 'PASS: bootstrap startup failure ends with one preflight verdict\n'

set +e
no_engine_output="$(
  cd "$no_engine_repo"
  env -u ZF_HOME -u AGENT_HOME HOME="$HOME" AGENT_HOME="$AGENT_HOME" \
    ZF_ENGINE_DIR="$no_engine_code_repo/engine" ZF_REPO_DIR="$no_engine_repo" ZF_LAND_GIT_TIMEOUT_SECONDS=1 \
    bash "$no_engine_code_repo/engine/land-direct-main.sh" --preflight-only 2>&1
)"
no_engine_status=$?
set -e
if grep -Fq 'Cannot find module' <<< "$no_engine_output"; then
  fail "preflight tried to load lesson lints from the target engine directory: $no_engine_output"
fi
[[ "$no_engine_status" -ne 0 ]] || fail 'preflight should refuse a target without the canonical lander entry'
grep -Eq 'synchronized main .* lacks the lander entry' <<< "$no_engine_output" \
  || fail "preflight did not reach the missing target lander check: $no_engine_output"
[[ "$(grep -c '^land-direct-main: preflight verdict=' <<< "$no_engine_output" || true)" == 1 ]] \
  || fail "preflight must print exactly one verdict line: $no_engine_output"
[[ "$(tail -n 1 <<< "$no_engine_output")" == 'land-direct-main: preflight verdict=refused status=2' ]] \
  || fail "preflight verdict was not its final line: $no_engine_output"
printf 'PASS: target without engine uses the code checkout lints and emits one preflight verdict\n'

mkdir -p "$no_engine_repo/engine"
printf 'console.log("candidate-supervisor-lint");\n' > "$no_engine_repo/engine/supervisor-hold-lesson-lint.mjs"
printf 'console.log("candidate-lesson-lint");\n' > "$no_engine_repo/engine/lesson-lints.mjs"
git -C "$no_engine_repo" add engine
git -C "$no_engine_repo" commit -qm 'seed candidate lesson lints'
set +e
candidate_lint_output="$(
  cd "$no_engine_repo"
  env -u ZF_HOME -u AGENT_HOME HOME="$HOME" AGENT_HOME="$AGENT_HOME" \
    ZF_ENGINE_DIR="$no_engine_code_repo/engine" ZF_REPO_DIR="$no_engine_repo" ZF_LAND_GIT_TIMEOUT_SECONDS=1 \
    bash "$no_engine_code_repo/engine/land-direct-main-bootstrap.sh" \
      "$no_engine_code_repo/engine/land-direct-main.sh" --preflight-only 2>&1
)"
candidate_lint_status=$?
set -e
[[ "$candidate_lint_status" -ne 0 ]] || fail 'bootstrap should stop when target main lacks the lander entry'
grep -Fq 'candidate-supervisor-lint' <<< "$candidate_lint_output" \
  || fail "target engine did not supply its supervisor lint: $candidate_lint_output"
grep -Fq 'candidate-lesson-lint' <<< "$candidate_lint_output" \
  || fail "target engine did not supply its lesson lint: $candidate_lint_output"
[[ "$(tail -n 1 <<< "$candidate_lint_output")" == 'land-direct-main: preflight verdict=refused status=2' ]] \
  || fail "candidate lint route did not end with one refusal verdict: $candidate_lint_output"
printf 'PASS: a target engine keeps its candidate lesson lints\n'

cp -a "$no_engine_code_repo/engine/." "$missing_lint_engine/"
rm -f "$missing_lint_engine/supervisor-hold-lesson-lint.mjs" "$missing_lint_engine/lesson-lints.mjs"
set +e
missing_lint_output="$(
  cd "$no_engine_repo"
  env -u ZF_HOME -u AGENT_HOME HOME="$HOME" AGENT_HOME="$AGENT_HOME" \
    ZF_ENGINE_DIR="$missing_lint_engine" ZF_REPO_DIR="$no_engine_repo" ZF_LAND_GIT_TIMEOUT_SECONDS=1 \
    bash "$missing_lint_engine/land-direct-main-bootstrap.sh" \
      "$missing_lint_engine/land-direct-main.sh" --preflight-only 2>&1
)"
missing_lint_status=$?
set -e
[[ "$missing_lint_status" -ne 0 ]] || fail 'bootstrap should refuse when an engine lint is missing'
grep -Fq "$missing_lint_engine/supervisor-hold-lesson-lint.mjs" <<< "$missing_lint_output" \
  || fail "missing lint refusal did not name its path: $missing_lint_output"
if grep -Fq 'Cannot find module' <<< "$missing_lint_output"; then
  fail "missing lint refusal included a Node module stack trace: $missing_lint_output"
fi
[[ "$(grep -c '^land-direct-main: preflight verdict=' <<< "$missing_lint_output" || true)" == 1 ]] \
  || fail "missing lint refusal must print exactly one verdict line: $missing_lint_output"
[[ "$(tail -n 1 <<< "$missing_lint_output")" == 'land-direct-main: preflight verdict=refused status=1' ]] \
  || fail "missing lint verdict was not its final line: $missing_lint_output"
printf 'PASS: missing lesson lint fails closed with its path and one preflight verdict\n'

set +e
main_preflight_output="$(
  cd "$no_engine_repo"
  env -u ZF_HOME -u AGENT_HOME HOME="$HOME" AGENT_HOME="$AGENT_HOME" \
    ZF_ENGINE_DIR="$no_engine_code_repo/engine" ZF_REPO_DIR="$no_engine_repo" \
    ZF_LAND_CODE_SNAPSHOT="$no_engine_code_repo" \
    bash "$no_engine_code_repo/engine/land-direct-main.sh" --preflight-only --enqueue 2>&1
)"
main_preflight_status=$?
set -e
[[ "$main_preflight_status" -ne 0 ]] || fail 'lander should refuse incompatible preflight options'
grep -Fq 'land-direct-main: incompatible command options' <<< "$main_preflight_output" \
  || fail "lander did not reach its preflight option refusal: $main_preflight_output"
[[ "$(grep -c '^land-direct-main: preflight verdict=' <<< "$main_preflight_output" || true)" == 1 ]] \
  || fail "lander must print exactly one preflight verdict line: $main_preflight_output"
[[ "$(tail -n 1 <<< "$main_preflight_output")" == 'land-direct-main: preflight verdict=refused status=2' ]] \
  || fail "lander verdict was not its final line: $main_preflight_output"
printf 'PASS: lander preflight refusal ends with one verdict line\n'
