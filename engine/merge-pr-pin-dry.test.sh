#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$MODEL_POLICY_TEST_REPO/tools/merge-pr.sh"

fixture="$test_env_root/merge-pr-pin-dry"
repo="$fixture/repo"
mkdir -p "$repo/engine/mac-autopilot" "$repo/engine/policies" "$repo/tools" "$repo/.agents/skills/engine-pin" "$repo/.zenoforge" "$fixture/helper"
export GIT_AUTHOR_NAME='merge pin fixture' GIT_AUTHOR_EMAIL='merge-pin@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export PIN_GATE_CALLS="$fixture/pin.calls"
export PIN_UPDATE_CALLS="$fixture/update.calls"
fail() { printf 'merge-pr-pin-dry.test.sh: %s\n' "$*" >&2; exit 1; }
git init -q -b main "$repo"
printf 'zf_config_file mac-autopilot/health-standards.json\nzf_config_file policies/${kind}.yml\nzfConfigFile(\n  "policies/multiline.json"\n)\n' > "$repo/engine/reader.sh"
printf '{}\n' > "$repo/engine/mac-autopilot/health-standards.json"
printf 'old\n' > "$repo/engine/policies/default.yml"
printf '{}\n' > "$repo/engine/policies/multiline.json"
printf 'old\n' > "$repo/engine/land-direct-main.sh"
printf 'old\n' > "$repo/engine/land-direct-main-policy.sh"
printf 'old\n' > "$repo/engine/land-direct-main-bootstrap.sh"
printf 'old\n' > "$repo/engine/ordinary.sh"
printf 'old\n' > "$repo/tools/pin-vecta.sh"
printf 'old\n' > "$repo/.agents/skills/engine-pin/SKILL.md"
printf '{}\n' > "$repo/.zenoforge/build.json"
git -C "$repo" add .
git -C "$repo" commit -qm 'fixture base'
git clone -q --bare "$repo" "$fixture/origin.git"
git -C "$repo" remote add origin "$fixture/origin.git"
git -C "$repo" fetch -q origin main:refs/remotes/origin/main
git -C "$repo" checkout -qb candidate
cp "$MODEL_POLICY_TEST_REPO/tools/merge-pr-pin-dry.sh" "$fixture/helper/"
source "$fixture/helper/merge-pr-pin-dry.sh"
cat > "$fixture/helper/zf-pin-dry.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 4 ]] || exit 2
[[ "$4" != "$AGENT_HOME/checkout" ]] || exit 3
printf '%s\n' "$*" >> "$PIN_GATE_CALLS"
if [[ "${PIN_GATE_ADVANCE_MAIN:-0}" == 1 ]]; then git --git-dir="$PIN_GATE_REMOTE" update-ref refs/heads/main "$PIN_GATE_NEW_MAIN"; fi
if [[ "${PIN_GATE_REFUSE:-1}" == 1 ]]; then
  printf 'zf-pin-dry: candidate preflight failed: engine-owned pin policy refused\n' >&2
  exit 1
fi
SH
export AGENT_HOME="$fixture/agent"

merge_pr_root() { printf '%s\n' "$fixture/repo"; }
gh_key_cache_repo() { printf 'ZenoWangzy/zenoforge\n'; }
gh_pr_files_cached() { jq -cn --argjson files "$PR_FILES" '$files | map(if type == "string" then {filename:.} else . end)'; }
merge_pr_head_sha() { printf '%s\n' "$sha"; }
merge_pr_prior_art_ok() { :; }
merge_pr_bootstrap_ok() { :; }
merge_pr_test_receipt_ok() { :; }
merge_pr_size_ok() { :; }
merge_pr_suite_delete_ok() { :; }
merge_pr_revert_ok() { :; }
merge_pr_retarget_children() { :; }
merge_pr_cancel_ci() { :; }
merge_pr_squash() { printf 'merged\n' > "$fixture/merged"; }
gh() {
  case "$1 $2" in
    'api repos/{owner}/{repo}') [[ "${PR_REPO_ERROR:-0}" != 1 ]] || return 1; printf '{"full_name":"ZenoWangzy/zenoforge"}\n' ;;
    'api --method') printf '%s\n' "$*" >> "$PIN_UPDATE_CALLS"; printf '{}\n' ;;
    'pr checks') printf '[]\n' ;;
    *) return 1 ;;
  esac
}

try_change() {
  local path="$1"
  git -C "$repo" checkout -q -B candidate origin/main
  printf 'changed\n' >> "$repo/$path"
  git -C "$repo" add "$path"
  git -C "$repo" commit -qm 'fixture candidate'
  sha=$(git -C "$repo" rev-parse HEAD)
  git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
  git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
  PR_FILES=$(jq -cn --arg path "$path" '[$path]')
  : > "$PIN_GATE_CALLS"
  if merge_pr_checks_and_merge 17 "$sha" > "$fixture/result.log" 2>&1; then
    result=0
  else
    result=$?
  fi
}

for path in engine/land-direct-main.sh engine/land-direct-main-policy.sh engine/land-direct-main-bootstrap.sh tools/pin-vecta.sh engine/mac-autopilot/health-standards.json engine/policies/default.yml engine/policies/multiline.json; do
  try_change "$path"
  ((result != 0)) || fail "$path merged after the live lander refused"
  [[ -s "$PIN_GATE_CALLS" ]] || { cat "$fixture/result.log" >&2; fail "$path did not run the pin dry check"; }
  [[ ! -e "$fixture/merged" ]] || fail "$path reached merge after refusal"
  grep -Fq 'engine-owned pin policy refused' "$fixture/result.log" || fail 'refusal omitted engine-owned policy detail'
done

git -C "$repo" checkout -q -B candidate origin/main
git -C "$repo" mv engine/land-direct-main.sh renamed-lander.txt
git -C "$repo" commit -qm 'fixture rename'
sha=$(git -C "$repo" rev-parse HEAD)
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
PR_FILES='[{"filename":"renamed-lander.txt","previous_filename":"engine/land-direct-main.sh"}]'
: > "$PIN_GATE_CALLS"
if merge_pr_checks_and_merge 17 "$sha" > "$fixture/rename.log" 2>&1; then
  fail 'renaming a lander bypassed the pin check'
fi
[[ -s "$PIN_GATE_CALLS" ]] || fail 'the previous lander path was not checked'

PR_REPO_ERROR=1 try_change engine/land-direct-main.sh
((result != 0)) || fail 'unreadable repository identity bypassed the pin check'
[[ ! -e "$fixture/merged" ]] || fail 'unreadable repository identity reached merge'

PIN_GATE_REFUSE=0 try_change engine/land-direct-main.sh
((result == 0)) || { cat "$fixture/result.log" >&2; fail 'accepted pin blocked merge'; }
[[ -e "$fixture/merged" ]] || fail 'accepted pin did not reach merge'

: > "$PIN_GATE_CALLS"
PIN_GATE_REFUSE=1 try_change engine/ordinary.sh
((result != 0)) || fail 'engine artifact change merged without the pin dry check'
[[ -s "$PIN_GATE_CALLS" ]] || fail 'engine artifact change skipped the pin dry check'

git -C "$repo" checkout -q -B future origin/main
printf 'future main\n' >> "$repo/engine/ordinary.sh"
git -C "$repo" add engine/ordinary.sh
git -C "$repo" commit -qm 'fixture future main'
export PIN_GATE_NEW_MAIN="$(git -C "$repo" rev-parse HEAD)" PIN_GATE_REMOTE="$fixture/origin.git"
git --git-dir="$PIN_GATE_REMOTE" fetch -q "$repo" "$PIN_GATE_NEW_MAIN"
git -C "$repo" checkout -q -B candidate origin/main
printf 'stale\n' >> "$repo/engine/land-direct-main.sh"
git -C "$repo" add engine/land-direct-main.sh
git -C "$repo" commit -qm 'fixture stale candidate'
sha=$(git -C "$repo" rev-parse HEAD)
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$sha"
git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$sha"
PR_FILES='["engine/land-direct-main.sh"]'
: > "$fixture/merged"
: > "$PIN_UPDATE_CALLS"
if PIN_GATE_ADVANCE_MAIN=1 PIN_GATE_REFUSE=0 merge_pr_checks_and_merge 17 "$sha" > "$fixture/moved.log" 2>&1; then
  fail 'engine main advanced during the dry run but the PR merged'
else
  result=$?
fi
[[ "$result" == 73 ]] || fail 'main advance did not return the branch-update status'
grep -Fq 'engine main changed during the pin dry run' "$fixture/moved.log" || fail 'engine main advance was not explained'
[[ ! -s "$fixture/merged" ]] || fail 'PR merged after engine main advanced'
grep -Fq "pin-dry-update-branch:$sha" "$fixture/moved.log" || fail 'main advance did not route the checked head for update'
[[ ! -s "$PIN_UPDATE_CALLS" ]] || fail 'the pin check bypassed branch-update admission'

git -C "$repo" checkout -q -B advanced origin/main
printf 'main advanced\n' >> "$repo/engine/ordinary.sh"
git -C "$repo" add engine/ordinary.sh
git -C "$repo" commit -qm 'fixture main advances'
new_main=$(git -C "$repo" rev-parse HEAD)
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$new_main"
git --git-dir="$fixture/origin.git" update-ref refs/heads/main "$new_main"
PR_FILES='["engine/land-direct-main.sh"]'
: > "$fixture/merged"
: > "$PIN_UPDATE_CALLS"
if PIN_GATE_REFUSE=0 merge_pr_checks_and_merge 17 "$sha" > "$fixture/stale.log" 2>&1; then
  fail 'a stale PR head bypassed the current main pin shape'
else
  result=$?
fi
[[ "$result" == 73 ]] || fail 'stale head did not return the branch-update status'
grep -Fq 'behind current engine main' "$fixture/stale.log" || fail 'stale head refusal omitted its cause'
[[ ! -s "$fixture/merged" ]] || fail 'stale PR head reached merge'
grep -Fq "pin-dry-update-branch:$sha" "$fixture/stale.log" || fail 'stale head did not route the checked head for update'
[[ ! -s "$PIN_UPDATE_CALLS" ]] || fail 'the pin check bypassed branch-update admission'

: > "$PIN_GATE_CALLS"
try_change .agents/skills/engine-pin/SKILL.md
((result != 0)) || fail 'bundled engine skill change merged after the pin dry run refused'
[[ -s "$PIN_GATE_CALLS" ]] || fail 'bundled engine skill change skipped the pin dry run'

: > "$PIN_GATE_CALLS"
try_change .zenoforge/build.json
((result == 0)) || { cat "$fixture/result.log" >&2; fail 'product config was treated as an engine pin artifact change'; }
[[ ! -s "$PIN_GATE_CALLS" ]] || fail 'product config ran the engine pin dry run'
printf 'ok - merge admission checks pin-sensitive changes\n'
