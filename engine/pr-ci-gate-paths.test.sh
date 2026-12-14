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
pr_suites_job="$(sed -n '/^  suites:$/,$p' "$root/.github/workflows/engine-tests.yml")"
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
