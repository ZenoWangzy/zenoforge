#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

fixture="$test_env_root/merge-pr-pin-dry"
repo="$fixture/repo"
helper="$fixture/helper"
live_artifact="$fixture/live"
mkdir -p "$repo/engine/mac-autopilot" "$repo/engine/policies" "$repo/tools" \
  "$repo/.agents/skills/implement" "$repo/.zenoforge/build/pack" "$helper" "$live_artifact/engine"
export GIT_AUTHOR_NAME='merge pin fixture' GIT_AUTHOR_EMAIL='merge-pin@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export PIN_GATE_CALLS="$fixture/pin.calls" PIN_UPDATE_CALLS="$fixture/update.calls"
export AGENT_HOME="$fixture/agent" ZF_OVERRIDE_TARGET="$fixture/target"
mkdir -p "$AGENT_HOME" "$ZF_OVERRIDE_TARGET/.zenoforge"
printf '{"env_prefix":"TARGET_"}\n' > "$ZF_OVERRIDE_TARGET/.zenoforge/config.json"
printf 'TARGET_CI_RUNNER_PREFIX=fixture\nTARGET_CI_RUNNER_USER=fixture\nTARGET_CI_SUITES_LANE=fixture\n' > "$AGENT_HOME/engine.env"
mkdir -p "$live_artifact/engine/publish-preflight"
printf 'ZF_CI_RUNNER_PREFIX=fixture\nZF_CI_RUNNER_USER=fixture\nZF_CI_SUITES_LANE=fixture\n' > "$live_artifact/engine/deploy.env"
cp "$MODEL_POLICY_TEST_REPO/engine/publish-preflight/dropped-file-refs-check.py" \
  "$MODEL_POLICY_TEST_REPO/engine/publish-preflight/suite-set-check.py" \
  "$MODEL_POLICY_TEST_REPO/engine/publish-preflight/intended_changes.py" "$live_artifact/engine/publish-preflight/"
ln -s "$live_artifact/engine" "$AGENT_HOME/engine-live"

fail() { printf 'merge-pr-pin-dry.test.sh: %s\n' "$*" >&2; exit 1; }

git init -q -b main "$repo"
for path in README.md engine/land-direct-main.sh engine/land-direct-main-policy.sh engine/ordinary.sh engine/skills/solve/SKILL.md engine/lib-tracked.sh \
  engine/mac-autopilot/health-standards.json engine/policies/default.yml engine/policies/multiline.json \
  tools/pin-vecta.sh tools/zf-pin-dry.sh tools/merge-pr.sh tools/quick-land.sh \
  .agents/skills/implement/SKILL.md .zenoforge/build.json .zenoforge/build/overrides.tsv \
  .zenoforge/build/pack/config.json .zenoforge/build/intended-changes.tsv; do
  mkdir -p "$repo/$(dirname -- "$path")"
  printf 'base\n' > "$repo/$path"
done
printf 'source "$here/host-lease.sh"\nsource "$here/lib-tracked.sh"\n' > "$repo/engine/config.sh"
cp "$MODEL_POLICY_TEST_REPO/engine/ci-target-config.mjs" "$MODEL_POLICY_TEST_REPO/engine/pack-dir.mjs" "$repo/engine/"
git -C "$repo" add .
git -C "$repo" commit -qm 'fixture base'
base_sha="$(git -C "$repo" rev-parse HEAD)"
printf 'engine_sha=%s\n' "$base_sha" > "$live_artifact/BUILD-INFO"
git clone -q --bare "$repo" "$fixture/origin.git"
git -C "$repo" remote add origin "$fixture/origin.git"
git -C "$repo" fetch -q origin main:refs/remotes/origin/main
git -C "$repo" checkout -qb candidate
cp "$MODEL_POLICY_TEST_REPO/engine/land-direct-main-policy.sh" "$repo/engine/"
cp "$MODEL_POLICY_TEST_REPO/engine/rule-file-paths.sh" "$repo/engine/"
cp "$MODEL_POLICY_TEST_REPO/tools/merge-pr-pin-dry.sh" "$helper/"
source "$helper/merge-pr-pin-dry.sh"

cat > "$live_artifact/engine/pin-build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
runner_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
case "${1:-}" in
  --artifact-build)
    [[ $# == 5 && "$4" == --out ]] || exit 2
    artifact="$5/$3"
    mkdir -p "$artifact"
    git -C "$2" archive "$3" engine | tar -x -C "$artifact"
    printf 'engine_sha=%s\n' "$3" > "$artifact/BUILD-INFO"
    if [[ -f "$runner_dir/inject-artifact" ]]; then
      mkdir -p "$artifact/bin"
      printf '#!/usr/bin/env bash\nsource skills/solve/SKILL.md\n' > "$artifact/bin/luna-ticket"
      rm -f "$artifact/engine/skills/solve/SKILL.md"
    fi
    ;;
  --artifact-check)
    [[ $# == 2 && -f "$2/BUILD-INFO" && ! -e "$2/PACK-FILES" && ! -e "$2/.zenoforge" ]] || exit 3
    ;;
  --artifact-preflight)
    [[ $# == 2 && -f "$2/BUILD-INFO" ]] || exit 4
    [[ ! -v AGENT_HOME && ! -v ZF_REPO_DIR && ! -v ZF_CONFIG_ROOT && ! -v VECTA_REPO_DIR && ! -v ZF_LOCAL_CLONE ]] || exit 5
    if [[ -f "$runner_dir/refuse-preflight" ]]; then
      printf 'fixture refusal: unsupported engine gate\n' >&2
      exit 7
    fi
    ;;
  *) exit 2 ;;
esac
SH
chmod +x "$live_artifact/engine/pin-build.sh"

export PIN_GATE_REFUSE_MARKER="$live_artifact/engine/refuse-preflight"
cat > "$helper/zf-pin-dry.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 5 && "$4" == --keep-artifact-in ]] || exit 2
printf '%s %s %s\n' "$1" "$2" "$3" >> "$PIN_GATE_CALLS"
if [[ "${PIN_GATE_REFUSE:-1}" == 1 ]]; then touch "$PIN_GATE_REFUSE_MARKER"; else rm -f "$PIN_GATE_REFUSE_MARKER"; fi
if [[ "${PIN_GATE_ADVANCE_MAIN:-0}" == 1 ]]; then git --git-dir="$PIN_GATE_REMOTE" update-ref refs/heads/main "$PIN_GATE_NEW_MAIN"; fi
if bash "$MODEL_POLICY_TEST_REPO/tools/zf-pin-dry.sh" "$@"; then status=0; else status=$?; fi
if [[ "${PIN_GATE_ADVANCE_MAIN:-0}" == 1 ]]; then git --git-dir="$PIN_GATE_REMOTE" update-ref refs/heads/main "$PIN_GATE_NEW_MAIN"; fi
rm -f "$PIN_GATE_REFUSE_MARKER"
exit "$status"
SH
chmod +x "$helper/zf-pin-dry.sh"

cat > "$helper/pin-vecta.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 3 && "$3" == --override-check ]] || exit 2
printf '%s %s %s\n' "$1" "$2" "$3" >> "$PIN_OVERRIDE_CALLS"
if [[ "${PIN_OVERRIDE_REFUSE:-0}" == 1 ]]; then
  printf 'pin-vecta: refusing pin: override hotfix/hf-apply-dist.test.sh: three-way merge conflicts (2 hunk(s))\n' >&2
  exit 1
fi
printf 'pin-vecta: override-check ok sha=%s\n' "$1"
SH
chmod +x "$helper/pin-vecta.sh"
export PIN_OVERRIDE_CALLS="$fixture/override.calls"
: > "$PIN_OVERRIDE_CALLS"
mkdir -p "$live_artifact/engine/skills/solve"
printf 'old skill\n' > "$live_artifact/engine/skills/solve/SKILL.md"

merge_pr_root() { printf '%s\n' "$repo"; }
merge_pr_head_sha() { printf '%s\n' "$sha"; }
merge_pr_refuse() {
  local refusal_class=fix reason="${2,,}"
  case "$reason" in
    "could not"*|cannot*) refusal_class=transient ;;
  esac
  printf 'refusing to merge PR #%s: %s\n' "$1" "$2" >&2
  printf 'refuse:merge-pr:%s\n' "$refusal_class" >&2
  return 1
}
merge_pr_pin_update_branch() { printf '%s %s\n' "$1" "$2" >> "$PIN_UPDATE_CALLS"; merge_pr_refuse "$1" "$3" || :; return 73; }
git() {
  local arg
  for arg in "$@"; do
    [[ "$arg" == ls-remote ]] || continue
    case "${PIN_LS_REMOTE_MODE:-}" in
      transport)
        printf '%s\n' "$PIN_LS_REMOTE_ERROR" >&2
        return 128
        ;;
      sha)
        printf '%s\trefs/heads/main\n' "$PIN_LS_REMOTE_SHA"
        return 0
        ;;
    esac
  done
  command git "$@"
}

try_change() {
  local path="$1" output status=0
  git -C "$repo" checkout -q -B candidate origin/main
  printf 'changed\n' >> "$repo/$path"
  git -C "$repo" add "$path"
  if [[ "${PIN_DROPPED_REFERENCE:-0}" == 1 ]]; then
    mkdir -p "$repo/engine/bin"
    printf '#!/usr/bin/env bash\n' > "$repo/engine/bin/luna-ticket"
    for line in {1..8}; do printf 'echo step %s\n' "$line"; done >> "$repo/engine/bin/luna-ticket"
    printf 'source skills/solve/SKILL.md\n' >> "$repo/engine/bin/luna-ticket"
    git -C "$repo" add engine/bin/luna-ticket
    git -C "$repo" rm -q engine/skills/solve/SKILL.md
  fi
  git -C "$repo" commit -qm 'fixture candidate'
  sha="$(git -C "$repo" rev-parse HEAD)"
  git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
  git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
  : > "$PIN_GATE_CALLS"
  : > "$PIN_OVERRIDE_CALLS"
  output="$fixture/result.log"
  merge_pr_pin_dry_ok 17 "$sha" >"$output" 2>&1 || status=$?
  return "$status"
}

for path in engine/ordinary.sh .agents/skills/implement/SKILL.md tools/pin-vecta.sh \
  tools/zf-pin-dry.sh tools/merge-pr.sh tools/quick-land.sh README.md; do
  if try_change "$path"; then fail "$path passed after the artifact runner refused"; fi
  [[ "$(cat "$PIN_GATE_CALLS")" == "$repo $sha $live_artifact" ]] || fail "$path did not pass only engine repo, selected SHA, and live artifact"
  grep -Fq "selected sha=$sha refused: fixture refusal" "$fixture/result.log" || fail "$path refusal omitted its selected SHA or reason"
done

for path in .zenoforge/build.json .zenoforge/build/overrides.tsv \
  .zenoforge/build/pack/config.json .zenoforge/build/intended-changes.tsv; do
  if try_change "$path"; then fail "$path bypassed the engine artifact gate after it refused"; fi
  [[ "$(cat "$PIN_GATE_CALLS")" == "$repo $sha $live_artifact" ]] || fail "$path did not invoke the engine artifact gate"
done

git -C "$repo" checkout -q -B candidate origin/main
git -C "$repo" mv engine/land-direct-main.sh renamed-lander.txt
git -C "$repo" commit -qm 'fixture rename'
sha="$(git -C "$repo" rev-parse HEAD)"
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
: > "$PIN_GATE_CALLS"
: > "$PIN_OVERRIDE_CALLS"
if merge_pr_pin_dry_ok 17 "$sha" >"$fixture/rename.log" 2>&1; then
  fail 'renaming an engine admission file bypassed artifact preflight'
fi
[[ "$(cat "$PIN_GATE_CALLS")" == "$repo $sha $live_artifact" ]] || fail 'the previous engine path was not checked'

export PIN_GATE_REFUSE=0
main_sha="$(git --git-dir="$fixture/origin.git" rev-parse refs/heads/main)"
export PIN_LS_REMOTE_MODE=sha PIN_LS_REMOTE_SHA="$main_sha"
dry_run_started=$SECONDS
if ! try_change README.md; then fail "a docs-only engine PR did not pass the dry run: $(cat "$fixture/result.log")"; fi
((SECONDS - dry_run_started < 60)) || fail 'a docs-only engine PR took a minute or more in the fixture'
[[ "$(cat "$fixture/result.log")" == *"selected sha=$sha passed"* ]] || fail 'accepted artifact preflight omitted the selected SHA'
[[ "$(cat "$PIN_GATE_CALLS")" == "$repo $sha $live_artifact" ]] || fail 'the docs-only PR skipped the artifact dry run'
[[ "$(cat "$PIN_OVERRIDE_CALLS")" == "$sha $ZF_OVERRIDE_TARGET --override-check" ]] || fail 'the docs-only PR skipped the override check'
[[ ! -s "$PIN_UPDATE_CALLS" ]] || fail 'the same engine main SHA requested a branch update'

sed -i '/^TARGET_CI_RUNNER_USER=/d' "$AGENT_HOME/engine.env"
sed -i '/^ZF_CI_RUNNER_USER=/d' "$live_artifact/engine/deploy.env"
if try_change README.md; then fail 'missing live target configuration passed the dry run'; fi
grep -Fq 'pin-build: required target configuration preflight failed: Missing target configuration: CI_RUNNER_USER' "$fixture/result.log" \
  || fail 'regression #2592 did not quote the required target configuration refusal line'
[[ ! -s "$PIN_GATE_CALLS" ]] || fail 'a missing target configuration was found only after the artifact build'
printf 'TARGET_CI_RUNNER_PREFIX=fixture\nTARGET_CI_RUNNER_USER=fixture\nTARGET_CI_SUITES_LANE=fixture\n' > "$AGENT_HOME/engine.env"
printf 'ZF_CI_RUNNER_PREFIX=fixture\nZF_CI_RUNNER_USER=fixture\nZF_CI_SUITES_LANE=fixture\n' > "$live_artifact/engine/deploy.env"

export PIN_DROPPED_REFERENCE=1
if try_change README.md; then fail 'a dropped but referenced engine file passed the dry run'; fi
grep -Fq 'dropped-file-refs-check: DROPPED but still referenced: skills/solve/SKILL.md (referenced at bin/luna-ticket:10)' "$fixture/result.log" \
  || fail 'regression #1507 did not quote the dropped-file reference refusal line'
[[ ! -s "$PIN_GATE_CALLS" ]] || fail 'a dropped-file reference was found only after the artifact build'
unset PIN_DROPPED_REFERENCE
: > "$live_artifact/engine/inject-artifact"
if try_change README.md; then fail 'a consumer script injected into the artifact that references a dropped file passed the dry run'; fi
grep -Fq 'DROPPED but still referenced: skills/solve/SKILL.md' "$fixture/result.log" || fail 'an artifact-level dropped reference was not refused after the build'
[[ -s "$PIN_GATE_CALLS" ]] || fail 'the artifact-level dropped reference case never reached the build'
rm -f "$live_artifact/engine/inject-artifact"

export PIN_OVERRIDE_REFUSE=1
if try_change README.md; then fail 'an override three-way conflict passed the dry run'; fi
grep -Fq 'pin-vecta: refusing pin: override hotfix/hf-apply-dist.test.sh: three-way merge conflicts (2 hunk(s))' "$fixture/result.log" \
  || fail 'regression #1951 did not quote the override three-way merge refusal line'
[[ ! -s "$PIN_GATE_CALLS" ]] || fail 'an override conflict was found only after the artifact build'
unset PIN_OVERRIDE_REFUSE
saved_override_target="$ZF_OVERRIDE_TARGET"
export ZF_OVERRIDE_TARGET="$fixture/no-such-checkout"
if try_change README.md; then fail 'a missing override target checkout passed the dry run'; fi
grep -Fq 'host alert: override target checkout' "$fixture/result.log" || fail 'a missing override target checkout was not a host alert'
[[ ! -s "$PIN_GATE_CALLS" ]] || fail 'a missing override target checkout still built the artifact'
export ZF_OVERRIDE_TARGET="$saved_override_target"
unset PIN_LS_REMOTE_MODE PIN_LS_REMOTE_SHA

ls_remote_error="fatal: unable to access 'https://github.com/example-owner/engine-fixture/': CONNECT tunnel failed, response 504"
export PIN_LS_REMOTE_MODE=transport PIN_LS_REMOTE_ERROR="$ls_remote_error"
: > "$PIN_UPDATE_CALLS"
if try_change engine/ordinary.sh; then fail 'a failed ls-remote passed the artifact preflight'; else status=$?; fi
[[ "$status" == 1 ]] || fail 'a failed ls-remote did not refuse transiently'
grep -Fq "$ls_remote_error" "$fixture/result.log" || fail 'the ls-remote transport error was not preserved'
grep -Fq 'could not verify engine main' "$fixture/result.log" || fail 'the ls-remote refusal did not explain that main could not be verified'
grep -Fq 'refuse:merge-pr:transient' "$fixture/result.log" || fail 'the ls-remote refusal was not classified as transient'
[[ ! -s "$PIN_UPDATE_CALLS" ]] || fail 'a failed ls-remote requested a branch update'
unset PIN_LS_REMOTE_MODE PIN_LS_REMOTE_ERROR

different_main_sha="$(printf '0%.0s' {1..40})"
[[ "$different_main_sha" != "$main_sha" ]] || fail 'the different-SHA fixture matched engine main'
export PIN_LS_REMOTE_MODE=sha PIN_LS_REMOTE_SHA="$different_main_sha"
: > "$PIN_UPDATE_CALLS"
if try_change engine/ordinary.sh; then fail 'a changed engine main passed artifact preflight'; else status=$?; fi
[[ "$status" == 73 ]] || fail 'a changed engine main did not request branch update'
grep -Fq 'engine main changed during the artifact preflight' "$fixture/result.log" || fail 'changed engine main refusal omitted its cause'
grep -Fq "17 $sha" "$PIN_UPDATE_CALLS" || fail 'changed engine main did not route the checked head for update'
unset PIN_LS_REMOTE_MODE PIN_LS_REMOTE_SHA

git -C "$repo" checkout -q -B future origin/main
printf 'future main\n' >> "$repo/engine/ordinary.sh"
git -C "$repo" add engine/ordinary.sh
git -C "$repo" commit -qm 'fixture future main'
PIN_GATE_NEW_MAIN="$(git -C "$repo" rev-parse HEAD)"
export PIN_GATE_REMOTE="$fixture/origin.git" PIN_GATE_NEW_MAIN
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$PIN_GATE_NEW_MAIN"
git --git-dir="$fixture/origin.git" update-ref refs/heads/main "$PIN_GATE_NEW_MAIN"
git -C "$repo" checkout -q -B candidate origin/main
printf 'stale\n' >> "$repo/engine/ordinary.sh"
git -C "$repo" add engine/ordinary.sh
git -C "$repo" commit -qm 'fixture stale candidate'
sha="$(git -C "$repo" rev-parse HEAD)"
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
: > "$PIN_UPDATE_CALLS"
if PIN_GATE_REFUSE=0 merge_pr_pin_dry_ok 17 "$sha" >"$fixture/stale.log" 2>&1; then fail 'a stale candidate bypassed branch-update admission'; else status=$?; fi
[[ "$status" == 73 ]] || fail 'a stale candidate did not request branch update'
grep -Fq 'behind current engine main' "$fixture/stale.log" || fail 'stale candidate refusal omitted its cause'
grep -Fq "17 $sha" "$PIN_UPDATE_CALLS" || fail 'stale candidate did not use branch-update admission'

git -C "$repo" fetch -q origin main
git -C "$repo" checkout -q -B race-candidate origin/main
printf 'race candidate\n' >> "$repo/engine/ordinary.sh"
git -C "$repo" add engine/ordinary.sh
git -C "$repo" commit -qm 'fixture candidate during main advance'
sha="$(git -C "$repo" rev-parse HEAD)"
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
git -C "$repo" checkout -q -B race-main origin/main
printf 'main advances during gate\n' >> "$repo/engine/ordinary.sh"
git -C "$repo" add engine/ordinary.sh
git -C "$repo" commit -qm 'fixture main advance during gate'
PIN_GATE_NEW_MAIN="$(git -C "$repo" rev-parse HEAD)"
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$PIN_GATE_NEW_MAIN"
: > "$PIN_UPDATE_CALLS"
if PIN_GATE_ADVANCE_MAIN=1 PIN_GATE_REFUSE=0 merge_pr_pin_dry_ok 17 "$sha" >"$fixture/moved.log" 2>&1; then
  fail 'an engine main advance during artifact preflight was merged'
else
  status=$?
fi
[[ "$status" == 73 ]] || fail 'main advance during artifact preflight did not request a branch update'
grep -Fq 'engine main changed during the artifact preflight' "$fixture/moved.log" \
  || fail 'main advance during artifact preflight was not explained'
grep -Fq "17 $sha" "$PIN_UPDATE_CALLS" || fail 'main advance did not route the checked head for update'

git -C "$repo" fetch -q origin main
printf 'host lease\n' > "$live_artifact/engine/host-lease.sh"
if ! try_change README.md; then fail "a host-provided live file that config references was refused: $(cat "$fixture/result.log")"; fi
rm -f "$live_artifact/engine/host-lease.sh"
git -C "$repo" checkout -q -B tracked-drop origin/main
git -C "$repo" rm -q engine/lib-tracked.sh
git -C "$repo" commit -qm 'fixture drops a tracked file that is still referenced'
sha="$(git -C "$repo" rev-parse HEAD)"
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
: > "$PIN_GATE_CALLS"
if merge_pr_pin_dry_ok 17 "$sha" >"$fixture/tracked.log" 2>&1; then fail 'a git-tracked file dropped while still referenced passed the dry run'; fi
grep -Fq 'DROPPED but still referenced: lib-tracked.sh (referenced at config.sh:2)' "$fixture/tracked.log" || fail 'a git-tracked dropped reference was not refused by name'
grep -Fq 'refuse:merge-pr:fix' "$fixture/tracked.log" || fail 'a PR-only dropped reference was not classed fix'

git -C "$repo" fetch -q origin main
git -C "$repo" checkout -q -B main-drops-file origin/main
git -C "$repo" rm -q engine/lib-tracked.sh
git -C "$repo" commit -qm 'fixture main drops a file that config still references'
broken_main="$(git -C "$repo" rev-parse HEAD)"
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$broken_main"
git --git-dir="$fixture/origin.git" update-ref refs/heads/main "$broken_main"
git -C "$repo" fetch -q origin main
if try_change README.md; then fail 'a PR refused because main itself fails the dropped-file check passed'; else status=$?; fi
[[ "$status" == 1 ]] || fail "gate baseline refusal returned status $status"
grep -Fq 'cannot judge this PR: the gate baseline fails on main too' "$fixture/result.log" || fail 'gate baseline refusal did not name the gate baseline'
grep -Fq 'alert: gate baseline fails on main: dropped-file-refs-check: DROPPED but still referenced: lib-tracked.sh' "$fixture/result.log" || fail 'gate baseline refusal wrote no alert line'
grep -Fq 'refuse:merge-pr:transient' "$fixture/result.log" || fail 'gate baseline refusal was not classed transient'

printf 'merge-pr-pin-dry.test.sh: every engine PR runs artifact, target config, dropped-file, and override checks PASS\n'
