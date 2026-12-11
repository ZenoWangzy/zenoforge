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
export AGENT_HOME="$fixture/agent"
mkdir -p "$AGENT_HOME"
ln -s "$live_artifact/engine" "$AGENT_HOME/engine-live"

fail() { printf 'merge-pr-pin-dry.test.sh: %s\n' "$*" >&2; exit 1; }

git init -q -b main "$repo"
for path in engine/land-direct-main.sh engine/land-direct-main-policy.sh engine/ordinary.sh \
  engine/mac-autopilot/health-standards.json engine/policies/default.yml engine/policies/multiline.json \
  tools/pin-vecta.sh tools/zf-pin-dry.sh tools/merge-pr.sh tools/quick-land.sh \
  .agents/skills/implement/SKILL.md .zenoforge/build.json .zenoforge/build/overrides.tsv \
  .zenoforge/build/pack/config.json .zenoforge/build/intended-changes.tsv; do
  mkdir -p "$repo/$(dirname -- "$path")"
  printf 'base\n' > "$repo/$path"
done
git -C "$repo" add .
git -C "$repo" commit -qm 'fixture base'
git clone -q --bare "$repo" "$fixture/origin.git"
git -C "$repo" remote add origin "$fixture/origin.git"
git -C "$repo" fetch -q origin main:refs/remotes/origin/main
git -C "$repo" checkout -qb candidate
cp "$MODEL_POLICY_TEST_REPO/engine/land-direct-main-policy.sh" "$repo/engine/"
cp "$MODEL_POLICY_TEST_REPO/engine/rule-file-paths.sh" "$repo/engine/"
cp "$MODEL_POLICY_TEST_REPO/tools/merge-pr-pin-dry.sh" "$helper/"
source "$helper/merge-pr-pin-dry.sh"

cat > "$helper/zf-pin-dry.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 3 ]] || exit 2
printf '%s\n' "$*" >> "$PIN_GATE_CALLS"
if [[ "${PIN_GATE_ADVANCE_MAIN:-0}" == 1 ]]; then git --git-dir="$PIN_GATE_REMOTE" update-ref refs/heads/main "$PIN_GATE_NEW_MAIN"; fi
if [[ "${PIN_GATE_REFUSE:-1}" == 1 ]]; then
  printf 'zf-pin-dry: selected sha=%s refused: fixture refusal\n' "$2" >&2
  exit 1
fi
if [[ "${PIN_GATE_ADVANCE_MAIN:-0}" == 1 ]]; then
  git --git-dir="$PIN_GATE_REMOTE" update-ref refs/heads/main "$PIN_GATE_NEW_MAIN"
fi
printf 'zf-pin-dry: selected sha=%s passed\n' "$2"
SH
chmod +x "$helper/zf-pin-dry.sh"

merge_pr_root() { printf '%s\n' "$repo"; }
gh_key_cache_repo() { [[ "${PR_REPO_ERROR:-0}" != 1 ]] || return 1; printf 'example-owner/engine-fixture\n'; }
[[ "$(gh_key_cache_repo)" == 'example-owner/engine-fixture' ]] || fail 'key-cache fixture returned the engine repository identity'
gh_pr_files_cached() { jq -cn --argjson files "$PR_FILES" '$files | map(if type == "string" then {filename:.} else . end)'; }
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
  git -C "$repo" commit -qm 'fixture candidate'
  sha="$(git -C "$repo" rev-parse HEAD)"
  git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
  git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
  PR_FILES=$(jq -cn --arg path "$path" '[$path]')
  : > "$PIN_GATE_CALLS"
  output="$fixture/result.log"
  merge_pr_pin_dry_ok 17 "$sha" >"$output" 2>&1 || status=$?
  return "$status"
}

for path in engine/ordinary.sh .agents/skills/implement/SKILL.md tools/pin-vecta.sh \
  tools/zf-pin-dry.sh tools/merge-pr.sh tools/quick-land.sh; do
  if try_change "$path"; then fail "$path passed after the artifact runner refused"; fi
  [[ "$(cat "$PIN_GATE_CALLS")" == "$repo $sha $live_artifact" ]] || fail "$path did not pass only engine repo, selected SHA, and live artifact"
  grep -Fq "selected sha=$sha refused: fixture refusal" "$fixture/result.log" || fail "$path refusal omitted its selected SHA or reason"
done

for path in .zenoforge/build.json .zenoforge/build/overrides.tsv \
  .zenoforge/build/pack/config.json .zenoforge/build/intended-changes.tsv; do
  if ! try_change "$path"; then fail "$path product config change was blocked: $(cat "$fixture/result.log")"; fi
  [[ ! -s "$PIN_GATE_CALLS" ]] || fail "$path product config change invoked the engine artifact gate"
done

git -C "$repo" checkout -q -B candidate origin/main
git -C "$repo" mv engine/land-direct-main.sh renamed-lander.txt
git -C "$repo" commit -qm 'fixture rename'
sha="$(git -C "$repo" rev-parse HEAD)"
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
PR_FILES="[{\"filename\":\"renamed-lander.txt\",\"previous_filename\":\"engine/land-direct-main.sh\"}]"
: > "$PIN_GATE_CALLS"
if merge_pr_pin_dry_ok 17 "$sha" >"$fixture/rename.log" 2>&1; then
  fail 'renaming an engine admission file bypassed artifact preflight'
fi
[[ "$(cat "$PIN_GATE_CALLS")" == "$repo $sha $live_artifact" ]] || fail 'the previous engine path was not checked'

PR_REPO_ERROR=1
if merge_pr_pin_dry_ok 17 "$sha" >"$fixture/repo-error.log" 2>&1; then fail 'unreadable engine repository identity bypassed artifact preflight'; fi
[[ "$(cat "$fixture/repo-error.log")" == *'could not read PR files for the engine artifact preflight'* ]] || fail 'repository identity refusal lost its reason'
unset PR_REPO_ERROR

export PIN_GATE_REFUSE=0
main_sha="$(git --git-dir="$fixture/origin.git" rev-parse refs/heads/main)"
export PIN_LS_REMOTE_MODE=sha PIN_LS_REMOTE_SHA="$main_sha"
if ! try_change engine/ordinary.sh; then fail "a passing artifact preflight with the same main SHA blocked merge: $(cat "$fixture/result.log")"; fi
[[ "$(cat "$fixture/result.log")" == *"selected sha=$sha passed"* ]] || fail 'accepted artifact preflight omitted the selected SHA'
[[ ! -s "$PIN_UPDATE_CALLS" ]] || fail 'the same engine main SHA requested a branch update'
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
PR_FILES='["engine/ordinary.sh"]'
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

printf 'merge-pr-pin-dry.test.sh: engine artifacts gate code and skills; product config skips it PASS\n'
