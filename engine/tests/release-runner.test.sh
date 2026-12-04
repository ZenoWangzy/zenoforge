#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/release-runner-test.XXXXXX")"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT
trace="$tmp/runner.trace"
config="$tmp/repo/.zenoforge/release.json"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_line() { grep -Fxq -- "$1" "$trace" || fail "runner trace lacks: $1"; }
trace_lines() { wc -l < "$trace"; }

mkdir -p "$tmp/repo/.zenoforge/state" "$tmp/repo/scripts/release" "$tmp/engine-real/lib.d" "$tmp/cwd" "$tmp/home/agent/state" "$tmp/bin"
cp "$root/engine/config.sh" "$tmp/engine-real/config.sh"
cp "$root/engine/lib.d/release-station.sh" "$tmp/engine-real/lib.d/release-station.sh"
cp "$root/engine/run-release.sh" "$tmp/engine-real/run-release.sh"
chmod +x "$tmp/engine-real/run-release.sh"
ln -s engine-real "$tmp/engine-live"

cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == api ]] || exit 64
if [[ " $* " == *' --slurp '* ]]; then
  printf '[{"workflow_runs":%s}]\n' "$(jq -c '[.[] | {status, id:.databaseId, created_at:.createdAt, triggering_actor:.actor}]' <<< "$RELEASE_RUNS")"
else
  printf '%s\n' "$RELEASE_RUNS"
fi
GH
chmod +x "$tmp/bin/gh"
printf '%s\n' '{"teammate_pr_authors":["alice"]}' > "$tmp/home/agent/state/hand-priority.json"
printf '%s\n' '{"teammate_pr_authors":[]}' > "$tmp/repo/.zenoforge/state/hand-priority.json"

cat > "$tmp/repo/scripts/release/run-release.sh" <<'RUNNER'
#!/usr/bin/env bash
set -euo pipefail
printf 'started\n' >> "$RUNNER_TRACE"
printf 'cwd=%s\n' "$PWD" >> "$RUNNER_TRACE"
printf 'engine=%s\n' "$ZF_ENGINE_DIR" >> "$RUNNER_TRACE"
printf 'repo=%s\n' "$ZF_REPO_DIR" >> "$RUNNER_TRACE"
printf 'config=%s\n' "$ZF_CONFIG_ROOT" >> "$RUNNER_TRACE"
printf 'marker=%s\n' "$RUNNER_MARKER" >> "$RUNNER_TRACE"
printf 'argc=%s\n' "$#" >> "$RUNNER_TRACE"
printf 'argument=<%s>\n' "$@" >> "$RUNNER_TRACE"
for name in \
  ZF_WEB_ADVISOR_PROVIDER_CALL_TIMEOUT_SECONDS \
  ZF_WEB_ADVISOR_PROVIDER_CDP_PORT \
  ZF_WEB_ADVISOR_PROVIDER_JOB_DIR \
  ZF_WEB_ADVISOR_PROVIDER_JOB_TIMEOUT_SECONDS \
  ZF_WEB_ADVISOR_PROVIDER_POLL_INTERVAL_SECONDS \
  ZF_WEB_ADVISOR_PROVIDER_SCRIPT \
  ZF_WEB_ADVISOR_PROVIDER_TOPIC \
  ZF_WEB_ADVISOR_PROVIDER_UNIT_PREFIX \
  ZF_CDP_BROWSER_LEASE_SCRIPT ZF_PACK_REL; do
  [[ -v $name ]] && printf 'leak=%s\n' "$name" >> "$RUNNER_TRACE"
done
exit 0
RUNNER
chmod +x "$tmp/repo/scripts/release/run-release.sh"
printf '%s\n' '{"release":{"runner":"scripts/release/run-release.sh"}}' > "$config"

dispatch() {
  (cd "$tmp/cwd" && env -i \
    PATH="$tmp/bin:$PATH" HOME="$tmp/home" PWD="$tmp/cwd" \
    AGENT_HOME="$tmp/home/agent" \
    ZF_ENGINE_DIR="$tmp/inherited-engine" \
    ZF_REPO_DIR="$tmp/repo" \
    ZF_CONFIG_ROOT="$tmp/repo/.zenoforge" \
    ZF_REPO=example-org/product \
    RELEASE_RUNS="${RELEASE_RUNS:-[]}" \
    RUNNER_MARKER=caller-value RUNNER_TRACE="$trace" \
    bash "$tmp/engine-live/run-release.sh" "$@")
}

RELEASE_RUNS='[]'
printf '%s\n' '{"release":{"runner":"scripts/release/run-release.sh","infraWorkflowRepository":"example-org/example-infra","deployHost":"example"}}' > "$config"
if output="$(dispatch first '' last 2>&1)"; then :; else fail "valid dispatch failed: $output"; fi
[[ ! -s "$trace" ]] && fail 'configured runner did not start'
assert_line 'started'
assert_line "cwd=$tmp/cwd"
assert_line "engine=$tmp/engine-real"
assert_line "repo=$tmp/repo"
assert_line "config=$tmp/repo/.zenoforge"
assert_line 'marker=caller-value'
assert_line 'argc=3'
assert_line 'argument=<first>'
assert_line 'argument=<>'
assert_line 'argument=<last>'
if grep -q '^leak=' "$trace"; then fail 'config.sh defaults leaked into the target runner environment'; fi

# issue-pipeline calls the runner with --recheck-deploy-block; the option guard must let it through.
: > "$trace"
if output="$(dispatch --recheck-deploy-block 2>&1)"; then :; else fail "recheck dispatch failed: $output"; fi
assert_line 'argc=1'
assert_line 'argument=<--recheck-deploy-block>'

before="$(trace_lines)"
RELEASE_RUNS='[{"status":"in_progress","databaseId":701,"actor":{"login":"alice"}}]'
if output="$(dispatch probe 2>&1)"; then fail 'an active teammate release must stop before the configured runner'; else status=$?; fi
[[ "$status" == 75 ]] || fail "an active teammate release must defer with status 75: $status"
[[ "$output" == *'run=701 teammate release'* ]] || fail "the stop line must name the teammate run: $output"
[[ "$(trace_lines)" == "$before" ]] || fail 'the configured runner started during a teammate release'

RELEASE_RUNS='[{"status":"in_progress","databaseId":702,"actor":{"login":"factory-bot"}}]'
if output="$(dispatch factory-only 2>&1)"; then :; else fail "a factory-only run blocked the dispatcher: $output"; fi
assert_line 'argument=<factory-only>'

RELEASE_RUNS='[{"status":"completed","databaseId":703,"actor":{"login":"alice"}}]'
if output="$(dispatch teammate-finished 2>&1)"; then :; else fail "a finished teammate release kept the lock: $output"; fi
assert_line 'argument=<teammate-finished>'

expect_failure() {
  local expected="$1" before after output status
  before="$(trace_lines)"
  if output="$(dispatch probe 2>&1)"; then status=0; else status=$?; fi
  [[ $status -ne 0 ]] || fail "expected failure containing '$expected'"
  [[ "$output" == *"$expected"* ]] || fail "missing error '$expected': $output"
  after="$(trace_lines)"
  [[ "$after" == "$before" ]] || fail 'runner started after a dispatcher failure'
}

mv "$config" "$config.saved"
expect_failure 'release.json is missing'
mv "$config.saved" "$config"

printf '%s\n' '{invalid json' > "$config"
expect_failure 'release.json is invalid'

printf '%s\n' '{"release":{"runner":"scripts/release/missing.sh"}}' > "$config"
expect_failure 'configured runner is not a regular executable file'

printf '%s\n' '{"release":{"runner":"scripts/release/run-release.sh"}}' > "$config"
chmod 0644 "$tmp/repo/scripts/release/run-release.sh"
expect_failure 'configured runner is not a regular executable file'

printf 'PASS: dispatcher preserves argv, env, and cwd; resolves symlinked engine path; fails closed for config and runner faults\n'
