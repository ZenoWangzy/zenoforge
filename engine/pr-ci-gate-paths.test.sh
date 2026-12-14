#!/usr/bin/env bash
# Keeps the PR CI gate in step: the gate regex in tools/merge-pr.sh (merge_pr_gate_ci_ok) and the
# pull_request paths of engine-tests.yml and cli-tests.yml must agree, and both must keep push-to-main.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fail() { echo "pr-ci-gate-paths.test.sh: $*" >&2; exit 1; }

# Gate regex straight from merge-pr.sh (MERGE_PR_GATE_RE, an ERE). The override exists only for the mutation case below.
merge_pr="${PR_CI_GATE_MERGE_PR:-$root/tools/merge-pr.sh}"
regex="$(sed -n "s/^MERGE_PR_GATE_RE='\(.*\)'\$/\1/p" "$merge_pr" | head -1)"
[[ -n "$regex" ]] || fail "no gate regex found in tools/merge-pr.sh"

# Every item the regex can match, expanded from the regex itself (a sample for .*). Checked against the workflows below.
mapfile -t derived < <(node -e '
  const s = process.argv[1]; let i = 0;
  const prod = (a, b) => a.flatMap((x) => b.map((y) => x + y));
  function parseAlt() {
    let branches = [], seq = [""];
    while (i < s.length && s[i] !== ")") {
      const c = s[i];
      if (c === "|") { branches.push(...seq); seq = [""]; i++; }
      else if (c === "(") { i++; let sub = parseAlt(); i++; if (s[i] === "?") { sub = [...sub, ""]; i++; } seq = prod(seq, sub); }
      else if (c === "\\") { seq = seq.map((x) => x + s[i + 1]); i += 2; }
      else if (c === "." && s[i + 1] === "*") { seq = seq.map((x) => x + "x"); i += 2; }
      else if (c === "^" || c === "$") { i++; }
      else { seq = seq.map((x) => x + c); i++; }
    }
    branches.push(...seq);
    return branches;
  }
  console.log(parseAlt().join("\n"));
' "$regex")
[[ ${#derived[@]} -gt 0 ]] || fail "could not expand the gate regex"

# Hand-written list of gate files; the derived check below catches a regex item missing from it or from the workflows.
gate_files=(
  tools/merge-pr.sh tools/merge-pr-bootstrap.sh tools/pin-vecta.sh tools/auto-pin.sh
  engine/eval/some-eval.sh
  engine/mac-autopilot/bell.sh engine/mac-autopilot/bell-loop.sh engine/mac-autopilot/pin-lag.sh
  engine/lib.d/main-red.sh engine/lib.d/main-red-bisect.sh
  engine/deploy-culprit.sh engine/worktree-lifecycle.sh engine/mac-autopilot/rescued_gc.sh
  engine/mac-autopilot/scheduler.d/cleanup.sh engine/mac-autopilot/scheduler.d/units.sh
  engine/mac-autopilot/scheduler.d/review-rules.sh
  engine/prompts/review-contract.md engine/notify.sh engine/ts-judge.sh engine/redact-secrets.sh
  engine/night/authorization-readonly.sh engine/night/production-tenant-marker-readonly.sh
  engine/night/node-health-rules.sh engine/night/maintainer-health-mail.sh
  engine/night/acceptance-login-probe.mjs
  engine/systemd/zenoforge-agent.service engine/systemd/zenoforge-daily-perf-report.service
  engine/systemd/zenoforge-health-mail.service engine/systemd/zenoforge-health-maintenance.service
  engine/systemd/zenoforge-label-churn.service engine/systemd/zenoforge-memory-check.service
  engine/systemd/zenoforge-owner-report-causes.service engine/systemd/zenoforge-roi-collector.service
  engine/systemd/zenoforge-retro.service engine/systemd/zenoforge-supervisor.service
)

for f in "${gate_files[@]}"; do
  [[ "$f" =~ $regex ]] || fail "gate regex does not match listed gate file $f"
done

engine_tests_self_trigger='.github/workflows/engine-tests.yml'
engine_concurrency="$(sed -n '/^concurrency:$/,/^jobs:$/p' "$root/$engine_tests_self_trigger")"
grep -qxF '  group: ${{ github.workflow }}-${{ github.event_name }}-${{ github.event.pull_request.number || github.sha }}' <<< "$engine_concurrency" \
  || fail "engine-tests pushes and dispatches must group by SHA and pull requests by number"
grep -qxF "  cancel-in-progress: \${{ github.event_name == 'pull_request' }}" <<< "$engine_concurrency" \
  || fail "engine-tests must cancel in-progress runs only for pull requests"
clean_host_concurrency="$(sed -n '/^concurrency:$/,/^jobs:$/p' "$root/.github/workflows/clean-host-install.yml")"
grep -qxF "  cancel-in-progress: \${{ github.event_name == 'pull_request' }}" <<< "$clean_host_concurrency" \
  || fail "clean-host-install must cancel superseded pull request runs"
macos_brew_install="$(grep -E '^[[:space:]]*run: brew install ' "$root/.github/workflows/clean-host-install.yml" || true)"
if grep -Eq '(^|[[:space:]])python([0-9]+)?(@[0-9][^[:space:]]*)?([[:space:]]|$)' <<< "$macos_brew_install"; then
  fail "clean-host-install must not install Python with Homebrew on macOS"
fi
clean_host_python="$(sed -n '/name: Pack and install from an empty home/,/name: Initialize from the clean home/p' "$root/.github/workflows/clean-host-install.yml")"
grep -Fq 'python3 --version' <<< "$clean_host_python" \
  || fail "clean-host-install must report the runner Python version on macOS"
grep -Fq "python3 -c 'import sys; raise SystemExit(sys.version_info < (3, 9))'" <<< "$clean_host_python" \
  || fail "clean-host-install must require runner Python 3.9 or newer on macOS"

cli_tests_self_trigger='.github/workflows/cli-tests.yml'
comment_ratchet_self_trigger='.github/workflows/comment-ratchet.yml'
cli_concurrency="$(sed -n '/^concurrency:$/,/^jobs:$/p' "$root/$cli_tests_self_trigger")"
grep -qxF '  group: ${{ github.workflow }}-${{ github.event_name }}-${{ github.event.pull_request.number || github.sha }}' <<< "$cli_concurrency" \
  || fail "cli-tests must group pushes and dispatches by SHA and pull requests by number"
grep -qxF "  cancel-in-progress: \${{ github.event_name == 'pull_request' }}" <<< "$cli_concurrency" \
  || fail "cli-tests must cancel in-progress runs only for pull requests"
for wf in clean-host-install engine-tests-macos public-text; do
  file="$root/.github/workflows/$wf.yml"
  concurrency="$(sed -n '/^concurrency:$/,/^jobs:$/p' "$file")"
  grep -Fq '  group: ${{ github.workflow }}-' <<< "$concurrency" \
    || fail "$wf must group runs by workflow"
  if [[ $wf == public-text ]]; then
    grep -qxF '  group: ${{ github.workflow }}-${{ github.event_name }}-${{ github.event.pull_request.number || github.sha }}' <<< "$concurrency" \
      || fail 'public-text must group each main push by SHA and pull requests by number'
    grep -q '^  pull_request:$' "$file" || fail 'public-text must use the pull_request event'
    if grep -q 'pull_request_target' "$file"; then fail 'public-text must not use pull_request_target'; fi
    grep -Fq 'ref: ${{ github.event.pull_request.base.sha || github.sha }}' "$file" \
      || fail 'public-text must load guard code from the base SHA'
    grep -q "if: github.event_name == 'pull_request'" "$file" || fail 'public-text must fetch pull request head as data'
    grep -Fq '# shortcut: enable --require-denylist once the ZF_PUBLIC_TEXT_DENYLIST secret is set (zenoforge#3002)' "$file" \
      || fail 'public-text must record when denylist enforcement can be enabled'
    if grep -q 'require_denylist' "$file"; then fail 'public-text must not conditionally require the denylist'; fi
    if grep -E 'node engine/public-text-guard\.mjs .*--require-denylist' "$file"; then fail 'public-text must not require an unavailable private denylist'; fi
    grep -Fq 'node engine/public-text-guard.mjs --base "$BASE_SHA" --head "$HEAD_SHA"' "$file" \
      || fail 'public-text must run the guard without requiring the denylist'
  else
    grep -Fq -e "(github.event_name == 'push' && github.ref)" -e "|| github.ref }" <<< "$concurrency" \
      || fail "$wf must group main pushes by ref"
  fi
  if [[ $wf == public-text ]]; then
    expected_cancel="startsWith(github.event_name, 'pull_request')"
  else
    expected_cancel="github.event_name == 'pull_request'"
  fi
  grep -qxF "  cancel-in-progress: \${{ $expected_cancel }}" <<< "$concurrency" \
    || fail "$wf must cancel in-progress runs only for pull requests"
done
adr_check_step="$(awk '
  /^      - / {
    if (capturing) exit
    if ($0 == "      - name: Check ADR number collisions" || $0 ~ /^      - if: github[.]event_name == .pull_request.$/) capturing = 1
  }
  capturing { print }
' "$root/.github/workflows/engine-tests.yml")"
[[ "$adr_check_step" == *"if: github.event_name == 'pull_request'"* ]] \
  || fail "engine-tests.yml ADR checker is not limited to pull requests"
[[ "$adr_check_step" == *'name: Check ADR number collisions'* ]] \
  || fail "engine-tests.yml ADR checker has no named step"
[[ "$adr_check_step" == *'if [ -f tools/check-pr-adr-numbers.mjs ]; then'* ]] \
  || fail "engine-tests.yml does not run the PR-head ADR checker when present"
[[ "$adr_check_step" == *'git show origin/main:tools/check-pr-adr-numbers.mjs > "$RUNNER_TEMP/check-pr-adr-numbers.mjs"'* ]] \
  || fail "engine-tests.yml does not load the ADR checker from origin/main for stale PR heads"
[[ "$adr_check_step" == *'node "$RUNNER_TEMP/check-pr-adr-numbers.mjs"'* ]] \
  || fail "engine-tests.yml does not run the origin/main ADR checker for stale PR heads"
pr_suites_job="$(sed -n '/^  suites:$/,/^  tighten-ratchet-baselines:$/p' "$root/.github/workflows/engine-tests.yml")"
grep -Fq "github.event_name == 'pull_request' && matrix.shard == 0" <<< "$pr_suites_job" || fail "PR ratchets are not limited to shard zero"
grep -Fq 'name: Tighten ratchet baselines' <<< "$pr_suites_job" || fail "PR ratchet validation step is missing"
grep -Fq 'PR_HEAD_SHA: ${{ github.event.pull_request.head.sha }}' <<< "$pr_suites_job" || fail "PR ratchet validation does not use the PR head"
grep -Fq 'git fetch --no-tags origin "refs/pull/$PR_NUMBER/head"' <<< "$pr_suites_job" || fail "PR ratchet validation cannot fetch the PR head"
grep -Fq 'git checkout --detach "$PR_HEAD_SHA"' <<< "$pr_suites_job" || fail "PR ratchet validation does not check out the PR head"
grep -Fq 'node tools/comment-ratchet.mjs --tighten' <<< "$pr_suites_job" || fail "PR suite shard does not tighten the comment baseline"
grep -Fq 'bash tools/size-ratchet.sh --tighten' <<< "$pr_suites_job" || fail "PR suite shard does not tighten the size baseline"
if grep -Fq '  tighten-ratchet-baselines-pr:' "$root/.github/workflows/engine-tests.yml"; then
  fail "PR ratchet validation still has a standalone job"
fi
if grep -Fq 'npm install -g typescript' "$root/.github/workflows/engine-tests.yml"; then
  fail "engine-tests relies on a global TypeScript install"
fi
ratchet_job="$(sed -n '/^  tighten-ratchet-baselines:$/,$p' "$root/.github/workflows/engine-tests.yml")"
grep -qxF '    needs: suites' <<< "$ratchet_job" || fail "ratchet baselines are not tightened after engine tests"
grep -Fq "needs.suites.result == 'success'" <<< "$ratchet_job" || fail "ratchet baselines do not require successful suites"
grep -Fq "github.ref == 'refs/heads/main'" <<< "$ratchet_job" || fail "ratchet baselines are not limited to main"
grep -Fq '      contents: write' <<< "$ratchet_job" || fail "ratchet baseline bot cannot commit to main"
grep -Fq -- '- run: npm ci' <<< "$ratchet_job" || fail "ratchet baseline job does not install locked local dependencies"
grep -Fq 'node tools/comment-ratchet.mjs --tighten' <<< "$ratchet_job" || fail "ratchet baseline job does not lower the comment baseline"
grep -Fq 'bash tools/size-ratchet.sh --tighten' <<< "$ratchet_job" || fail "ratchet baseline job does not lower the size baseline"
grep -Fq 'git diff --cached --quiet' <<< "$ratchet_job" || fail "ratchet baseline job commits without a baseline change"
grep -Fq 'git push origin HEAD:main' <<< "$ratchet_job" || fail "ratchet baseline job does not push its commit to main"
ratchet_push_step="$test_env_root/ratchet-push-step.sh"
awk '
  /^      - name: Commit lowered ratchet baselines$/ { step = 1; next }
  step && /^        run: \|$/ { body = 1; next }
  body && /^$/ { print ""; next }
  body && /^          / { sub(/^          /, ""); print; next }
  body { exit }
' "$root/.github/workflows/engine-tests.yml" >"$ratchet_push_step"
[[ -s "$ratchet_push_step" ]] || fail "ratchet baseline push step could not be extracted"
create_ratchet_push_fixture() {
  local name="$1"
  ratchet_fixture="$test_env_root/$name"
  ratchet_remote="$ratchet_fixture/origin.git"
  ratchet_seed="$ratchet_fixture/seed"
  ratchet_run="$ratchet_fixture/run"
  mkdir -p "$ratchet_fixture"
  git init --bare --initial-branch=main "$ratchet_remote" >/dev/null
  git init --initial-branch=main "$ratchet_seed" >/dev/null
  git -C "$ratchet_seed" config user.name Test
  git -C "$ratchet_seed" config user.email test@example.com
  mkdir -p "$ratchet_seed/tools/size-baseline.d"
  printf '10\n' >"$ratchet_seed/tools/comment-baseline.txt"
  printf '10\n' >"$ratchet_seed/tools/size-baseline.txt"
  printf '10\n' >"$ratchet_seed/tools/size-baseline.d/example.txt"
  git -C "$ratchet_seed" add tools/comment-baseline.txt tools/size-baseline.txt tools/size-baseline.d
  git -C "$ratchet_seed" commit -qm initial
  git -C "$ratchet_seed" remote add origin "$ratchet_remote"
  git -C "$ratchet_seed" push -qu origin main
  git clone -q "$ratchet_remote" "$ratchet_run"
  ratchet_run_sha="$(git -C "$ratchet_run" rev-parse HEAD)"
  printf '5\n' >"$ratchet_run/tools/comment-baseline.txt"
}
create_ratchet_git_wrapper() {
  local bin_dir="$1"
  mkdir -p "$bin_dir"
  cat >"$bin_dir/git" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$RATCHET_GIT_LOG"
if [[ "${1:-}" == push ]]; then
  push_count=0
  [[ ! -f "$RATCHET_PUSH_COUNT" ]] || push_count="$(<"$RATCHET_PUSH_COUNT")"
  push_count=$((push_count + 1))
  printf '%s\n' "$push_count" >"$RATCHET_PUSH_COUNT"
  if [[ "$RATCHET_PUSH_MODE" == lock-after-push && "$push_count" == 1 ]]; then
    "$RATCHET_REAL_GIT" "$@"
    printf '%s\n' " ! [remote rejected] HEAD -> main (cannot lock ref 'refs/heads/main': is at new but expected old)" >&2
    exit 1
  fi
  if [[ "$RATCHET_PUSH_MODE" == lock-always || ( "$RATCHET_PUSH_MODE" == lock-once && "$push_count" == 1 ) ]]; then
    printf '%s\n' " ! [remote rejected] HEAD -> main (cannot lock ref 'refs/heads/main': is at new but expected old)" >&2
    exit 1
  fi
  if [[ "$RATCHET_PUSH_MODE" == auth ]]; then
    printf '%s\n' 'fatal: Authentication failed' >&2
    exit 128
  fi
fi
exec "$RATCHET_REAL_GIT" "$@"
SH
  chmod +x "$bin_dir/git"
}
run_ratchet_push_step() {
  local mode="$1"
  ratchet_output="$ratchet_fixture/output.log"
  ratchet_git_log="$ratchet_fixture/git.log"
  ratchet_push_count="$ratchet_fixture/push-count"
  ratchet_real_git="$(command -v git)"
  : >"$ratchet_git_log"
  set +e
  (
    cd "$ratchet_run"
    export PATH="$ratchet_wrapper:$PATH"
    export RATCHET_REAL_GIT="$ratchet_real_git"
    export RATCHET_GIT_LOG="$ratchet_git_log" RATCHET_PUSH_COUNT="$ratchet_push_count"
    export RATCHET_PUSH_MODE="$mode" GITHUB_SHA="$ratchet_run_sha"
    bash "$ratchet_push_step"
  ) >"$ratchet_output" 2>&1
  ratchet_rc=$?
  set -e
}
create_ratchet_push_fixture main-moved-before-push
git -C "$ratchet_seed" commit --allow-empty -qm advance-main
git -C "$ratchet_seed" push -qu origin main
ratchet_old_head="$ratchet_run_sha"
ratchet_wrapper="$ratchet_fixture/bin"
create_ratchet_git_wrapper "$ratchet_wrapper"
run_ratchet_push_step normal
ratchet_notice="main moved past $ratchet_run_sha; the run at the new tip tightens the baselines"
[[ "$ratchet_rc" == 0 ]] || fail "stale ratchet baseline push failed with rc=$ratchet_rc: $(cat "$ratchet_output")"
[[ "$(grep -Fxc "$ratchet_notice" "$ratchet_output")" == 1 ]] || fail "stale ratchet baseline push did not print one skip notice"
[[ "$(git -C "$ratchet_run" rev-parse HEAD)" == "$ratchet_old_head" ]] || fail "stale ratchet run committed after main moved"
[[ ! -e "$ratchet_push_count" ]] || fail "stale ratchet run attempted a push after main moved"
create_ratchet_push_fixture cannot-lock-ref-retry
ratchet_wrapper="$ratchet_fixture/bin"
create_ratchet_git_wrapper "$ratchet_wrapper"
run_ratchet_push_step lock-once
[[ "$ratchet_rc" == 0 ]] || fail "cannot-lock-ref ratchet retry failed with rc=$ratchet_rc: $(cat "$ratchet_output")"
[[ "$(cat "$ratchet_push_count")" == 2 ]] || fail "cannot-lock-ref ratchet push was not retried"
[[ "$(grep -c '^fetch ' "$ratchet_git_log")" -ge 2 ]] || fail "cannot-lock-ref retry did not fetch main before retrying"
[[ "$(git --git-dir="$ratchet_remote" rev-parse refs/heads/main)" == "$(git -C "$ratchet_run" rev-parse HEAD)" ]] || fail "cannot-lock-ref retry did not push the lowered baselines"
create_ratchet_push_fixture cannot-lock-ref-after-push
ratchet_wrapper="$ratchet_fixture/bin"
create_ratchet_git_wrapper "$ratchet_wrapper"
run_ratchet_push_step lock-after-push
[[ "$ratchet_rc" == 0 ]] || fail "already-pushed cannot-lock-ref race failed with rc=$ratchet_rc: $(cat "$ratchet_output")"
[[ "$(cat "$ratchet_push_count")" == 1 ]] || fail "already-pushed ratchet commit was pushed twice"
grep -Fq 'ratchet baseline commit is already on origin/main' "$ratchet_output" || fail "already-pushed ratchet commit was not recognized"
create_ratchet_push_fixture cannot-lock-ref-exhausted
ratchet_notice="main moved past $ratchet_run_sha; the run at the new tip tightens the baselines"
ratchet_wrapper="$ratchet_fixture/bin"
create_ratchet_git_wrapper "$ratchet_wrapper"
run_ratchet_push_step lock-always
[[ "$ratchet_rc" == 0 ]] || fail "exhausted cannot-lock-ref retries failed with rc=$ratchet_rc: $(cat "$ratchet_output")"
[[ "$(cat "$ratchet_push_count")" == 3 ]] || fail "cannot-lock-ref retries stopped before the retry limit"
[[ "$(grep -Fxc "$ratchet_notice" "$ratchet_output")" == 1 ]] || fail "exhausted cannot-lock-ref retries did not print one skip notice"
create_ratchet_push_fixture auth-failure
ratchet_wrapper="$ratchet_fixture/bin"
create_ratchet_git_wrapper "$ratchet_wrapper"
run_ratchet_push_step auth
[[ "$ratchet_rc" == 1 ]] || fail "auth failure did not keep ratchet baseline push red (rc=$ratchet_rc)"
[[ "$(cat "$ratchet_push_count")" == 1 ]] || fail "auth failure was retried as a race"
grep -Fq 'Authentication failed' "$ratchet_output" || fail "auth failure was not reported"
for wf in engine-tests cli-tests; do
  file="$root/.github/workflows/$wf.yml"
  [[ -f "$file" ]] || fail "missing $file"
  grep -qx '  push:' "$file" && grep -qx '    branches: \[main\]' "$file" \
    || fail "$wf.yml lost its push-to-main trigger"
  grep -qx '  workflow_dispatch:' "$file" || fail "$wf.yml lost workflow_dispatch"
  grep -qx '  pull_request:' "$file" || fail "$wf.yml has no pull_request trigger"

  # Globs listed under on.pull_request.paths.
  mapfile -t globs < <(awk '/^  pull_request:/{f=1;next} /^  [a-z_]+:/{f=0} f && /^      - /{sub(/^      - /,""); print}' "$file")
  [[ ${#globs[@]} -gt 0 ]] || fail "$wf.yml pull_request has no paths"

  # 11-17: engine-tests also runs the focused selection on every engine/** and tools/** PR (zf-focused-gate waits for it);
  # merge-pr.sh's gate regex stays the narrow set that merge-pr itself holds for PR CI.
  if [[ $wf == engine-tests ]]; then
    for p in 'engine/**' 'tools/**'; do printf '%s\n' "${globs[@]}" | grep -qxF "$p" || fail "engine-tests.yml pull_request paths lost $p"; done
    printf '%s\n' "${globs[@]}" | grep -qxF "$engine_tests_self_trigger" \
      || fail "engine-tests.yml pull_request paths lost its workflow self-trigger"
    printf '%s\n' "${globs[@]}" | grep -qxF "$comment_ratchet_self_trigger" \
      || fail "engine-tests.yml pull_request paths lost the comment-ratchet workflow trigger"
  fi
  for g in "${globs[@]}"; do
    [[ $wf == engine-tests && ( $g == 'engine/**' || $g == 'tools/**' || $g == 'docs/adr/**' || $g == "$engine_tests_self_trigger" || $g == "$comment_ratchet_self_trigger" ) ]] && continue
    sample="${g//\*\*/sample.sh}"
    [[ "$sample" =~ $regex ]] || fail "$wf.yml path $g is not a gate file in merge-pr.sh"
  done
  for f in "${gate_files[@]}"; do
    covered=0
    for g in "${globs[@]}"; do
      # shellcheck disable=SC2254
      case "$f" in $g) covered=1; break ;; esac
    done
    [[ $covered == 1 ]] || fail "$wf.yml pull_request paths do not cover gate file $f"
  done
  for f in "${derived[@]}"; do
    covered=0
    for g in "${globs[@]}"; do
      # shellcheck disable=SC2254
      case "$f" in $g) covered=1; break ;; esac
    done
    [[ $covered == 1 ]] || fail "$wf.yml pull_request paths do not cover $f, which the merge-pr.sh gate regex matches"
  done
done

ratchet_workflow="$root/$comment_ratchet_self_trigger"
[[ -f "$ratchet_workflow" ]] || fail "missing $comment_ratchet_self_trigger"
grep -qxF '  pull_request:' "$ratchet_workflow" || fail "comment-ratchet.yml has no pull_request trigger"
mapfile -t ratchet_globs < <(awk '/^  pull_request:/{f=1;next} /^  [a-z_]+:/{f=0} f && /^      - /{sub(/^      - /,""); print}' "$ratchet_workflow")
printf '%s\n' "${ratchet_globs[@]}" | grep -qxF 'cli/**' || fail "comment-ratchet.yml pull_request paths lost cli/**"
ratchet_concurrency="$(sed -n '/^concurrency:$/,/^jobs:$/p' "$ratchet_workflow")"
grep -qxF '  group: ${{ github.workflow }}-${{ github.event_name }}-${{ github.event.pull_request.number || github.sha }}' <<< "$ratchet_concurrency" \
  || fail "comment-ratchet must group pulls by number and pushes by SHA"
grep -qxF "  cancel-in-progress: \${{ github.event_name == 'pull_request' }}" <<< "$ratchet_concurrency" \
  || fail "comment-ratchet must cancel only superseded pull request runs"
ratchet_job="$(sed -n '/^  comment-ratchet:$/,$p' "$ratchet_workflow")"
grep -Fq '      contents: read' <<< "$ratchet_job" || fail "comment-ratchet job must have read-only contents permission"
grep -Fq 'ref: ${{ github.event.pull_request.head.sha }}' <<< "$ratchet_job" || fail "comment-ratchet does not check the pull request head commit"
grep -Fq 'fetch-depth: 0' <<< "$ratchet_job" || fail "comment-ratchet does not fetch history for the origin/main comparison"
grep -Fq -- '- run: npm ci' <<< "$ratchet_job" || fail "comment-ratchet does not install locked local dependencies"
grep -Fq 'node tools/comment-ratchet.mjs --changed origin/main' <<< "$ratchet_job" || fail "comment-ratchet does not check changed files against origin/main"

portable_shim_job="$(awk '
  $0 == "  portable-shim-contract-macos:" { capturing = 1 }
  capturing && /^  [^ ]/ && $0 != "  portable-shim-contract-macos:" { exit }
  capturing { print }
' "$root/.github/workflows/engine-tests-macos.yml")"
[[ -n "$portable_shim_job" ]] || fail "engine-tests-macos.yml has no macOS portable-shim contract job"
grep -qxF '    runs-on: ${{ matrix.os }}' <<< "$portable_shim_job" || fail "portable-shim contract job does not use its OS matrix"
grep -qxF '        os: [macos-15-intel]' <<< "$portable_shim_job" || fail "portable-shim contract job does not use the available macOS runner"
grep -qxF '          ZF_RUNNER: pidfile' <<< "$portable_shim_job" || fail "portable-shim contract job does not select pidfile mode"
grep -qxF '        run: bash engine/portable-shim/zf_units.test.sh' <<< "$portable_shim_job" || fail "portable-shim contract job does not run the contract test"

# Mutation: add one regex alternative that no workflow lists. The guard must go red.
if [[ -z "${PR_CI_GATE_MUTANT_RUN:-}" ]]; then
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp" "$test_env_root"' EXIT
  sed 's/(merge-pr|merge-pr-bootstrap|pin-vecta|auto-pin)/(merge-pr|merge-pr-bootstrap|pin-vecta|auto-pin|zz-mutant)/' "$merge_pr" > "$tmp/merge-pr.sh"
  [[ "$(grep -c 'zz-mutant' "$tmp/merge-pr.sh")" == 1 ]] || fail "mutation did not apply to the regex"
  set +e
  out="$(PR_CI_GATE_MERGE_PR="$tmp/merge-pr.sh" PR_CI_GATE_MUTANT_RUN=1 bash "${BASH_SOURCE[0]}" 2>&1)"
  rc=$?
  set -e
  [[ $rc -ne 0 && "$out" == *'tools/zz-mutant.sh'* ]] || fail "a regex item missing from the workflows did not fail the guard (rc=$rc): $out"
fi

echo "pr-ci-gate-paths.test.sh: ok (${#gate_files[@]} gate files, ${#derived[@]} regex items)"
