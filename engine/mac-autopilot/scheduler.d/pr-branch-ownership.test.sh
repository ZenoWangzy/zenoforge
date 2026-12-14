#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/pr-branch-ownership"
supervisor="$fixture/supervisor"
mkdir -p "$supervisor/autopi/alerts" "$fixture/repo"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json" \
  GH_REPO="fixture-org/fixture-repo" ZF_AGENT_GIT_USER_EMAIL="zenoforge-agent@users.noreply.github.com"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
jq '.auto_merge=true | .precheck=false' "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
printf '%s\n' '{"teammate_pr_authors":["teammate-a"]}' > "$fixture/hand-priority.json"
export HAND_PRIORITY_STATE="$fixture/hand-priority.json" AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
A="$MAC_AUTOPILOT_RUNTIME_DIR"
SCHED_LOCK_HELD=true
STAMP=2026-12-03T00:00:00Z
LOG="$A/scheduler.log"
GH_CALLS="$fixture/gh-calls"
GH_WRITES="$fixture/gh-writes"
PR_COMMITS="$fixture/commits.json"
PR_NUMBER=''
PR_AUTHOR=''
PR_OWNER='fixture-org'
PR_HEAD=''
PR_BRANCH=''

fail() { printf 'pr-branch-ownership.test.sh: %s\n' "$*" >&2; exit 1; }
tick_prs_changed() { :; }
gh() {
  printf '%s\n' "$*" >> "$GH_CALLS"
  if [[ "$*" == *'update-branch'* ]]; then
    printf '%s\n' "$*" >> "$GH_WRITES"
    return 0
  fi
  if [[ "$*" == *"/pulls/$PR_NUMBER/commits?per_page=100"* ]]; then
    cat "$PR_COMMITS"
    return 0
  fi
  if [[ "$*" == *"/pulls/$PR_NUMBER"* ]]; then
    jq -cn --arg author "$PR_AUTHOR" --arg owner "$PR_OWNER" --arg head "$PR_HEAD" --arg branch "$PR_BRANCH" \
      '{user:{login:$author},base:{repo:{owner:{login:$owner}}},head:{sha:$head,ref:$branch}}'
    return 0
  fi
  return 97
}
set_case() {
  PR_NUMBER="$1" PR_AUTHOR="$2" PR_HEAD="$3" PR_OWNER=fixture-org
  PR_BRANCH="agent/issue-$PR_NUMBER"
  PR_BRANCH_WRITER_CACHE=()
  printf '%s\n' "$4" > "$PR_COMMITS"
  jq -cn --arg id "issue-$PR_NUMBER" --argjson pr "$PR_NUMBER" --arg head "$PR_HEAD" \
    '{units:[{id:$id,pr:$pr,branch:($id|"agent/" + .),lane:"pr",stage:"ready-to-merge",approved_sha:$head,history:[]}]}' > "$UNITS"
  : > "$GH_CALLS"
  : > "$GH_WRITES"
  : > "$LOG"
}
blocked_update() {
  if ci_update_branch "$PR_NUMBER" "$PR_HEAD"; then fail "PR#$PR_NUMBER was update-branched"; fi
  [[ ! -s "$GH_WRITES" ]] || fail "PR#$PR_NUMBER reached the update-branch API"
  [[ "$(grep -Fc "teammate-owned PR#$PR_NUMBER head=$PR_HEAD" "$LOG" || true)" == 1 ]] \
    || fail "PR#$PR_NUMBER did not log teammate-owned once for its head"
}
refused_update() {
  if ci_update_branch "$PR_NUMBER" "$PR_HEAD"; then fail "PR#$PR_NUMBER was update-branched under an unlisted identity"; fi
  [[ ! -s "$GH_WRITES" ]] || fail "PR#$PR_NUMBER reached the update-branch API under an unlisted identity"
}
configured_factory_email_owns_pr_while_checkout_differs() {
  git -C "$fixture/repo" config user.name 'Migration Safety Scratch'
  git -C "$fixture/repo" config user.email migration-safety-scratch@example.test
  set_case 519 factory-bot 1919191919191919191919191919191919191919 \
    '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]'
  ci_update_branch "$PR_NUMBER" "$PR_HEAD" || fail 'a configured factory PR was refused while checkout identity differed'
  [[ "$(grep -c 'update-branch' "$GH_WRITES")" == 1 ]] || fail 'a configured factory PR did not reach update-branch'
}
checkout_email_is_not_implicitly_factory_owned() {
  git -C "$fixture/repo" config user.name 'Worker Identity'
  git -C "$fixture/repo" config user.email worker-identity@example.test
  set_case 524 factory-bot 2020202020202020202020202020202020202020 \
    '[{"author":null,"commit":{"author":{"email":"worker-identity@example.test"}}}]'
  refused_update
}
scratch_identity_alias_is_accepted_before_deadline() {
  date() { if [[ "$*" == '-u +%FT%TZ' ]]; then printf '%s\n' 2027-01-31T23:59:59Z; else command date "$@"; fi; }
  git -C "$fixture/repo" config user.email zenoforge-agent@users.noreply.github.com
  set_case 525 factory-bot 2121212121212121212121212121212121212121 \
    '[{"author":null,"commit":{"author":{"email":"migration-safety-scratch@example.test"}}}]'
  ci_update_branch "$PR_NUMBER" "$PR_HEAD" || fail 'the active scratch identity alias did not own its existing PR'
  [[ "$(grep -c 'update-branch' "$GH_WRITES")" == 1 ]] || fail 'the active scratch identity alias did not reach update-branch'
  unset -f date
}
scratch_identity_alias_expires_at_deadline() {
  date() { if [[ "$*" == '-u +%FT%TZ' ]]; then printf '%s\n' 2027-02-01T00:00:00Z; else command date "$@"; fi; }
  git -C "$fixture/repo" config user.email zenoforge-agent@users.noreply.github.com
  set_case 526 factory-bot 2222222222222222222222222222222222222222 \
    '[{"author":null,"commit":{"author":{"email":"migration-safety-scratch@example.test"}}}]'
  refused_update
  unset -f date
}
unlisted_migration_safety_email_is_not_an_alias() {
  date() { if [[ "$*" == '-u +%FT%TZ' ]]; then printf '%s\n' 2027-01-31T23:59:59Z; else command date "$@"; fi; }
  git -C "$fixture/repo" config user.email migration-safety-other@example.test
  set_case 527 factory-bot 2323232323232323232323232323232323232323 \
    '[{"author":null,"commit":{"author":{"email":"migration-safety-other@example.test"}}}]'
  refused_update
  unset -f date
}
scheduler_checkout_identity_is_restored_and_alerted() {
  local identity_root="$fixture/identity-root" identity_supervisor="$fixture/identity-supervisor" identity_runtime="$fixture/identity-runtime"
  mkdir -p "$identity_root" "$identity_supervisor" "$identity_runtime"
  command git init -q -b main "$identity_root"
  command git -C "$identity_root" config user.name 'Migration Safety Scratch'
  command git -C "$identity_root" config user.email migration-safety-scratch@example.test
  command git -C "$identity_root" config extensions.worktreeConfig true
  jq '.auto_merge=true | .precheck=false' "$engine_dir/mac-autopilot/config.template.json" > "$identity_runtime/config.json"
  MAC_AUTOPILOT_ROOT="$identity_root" MAC_AUTOPILOT_SUPERVISOR_DIR="$identity_supervisor" \
    MAC_AUTOPILOT_RUNTIME_DIR="$identity_runtime" ZF_REPO_DIR="$identity_root" \
    ZF_CONFIG_ROOT="$identity_root/.zenoforge" ZF_ENGINE_DIR="$engine_dir" ZF_FACTORY_NAME=default \
    ZF_AGENT_GIT_USER_NAME='Configured Factory' ZF_AGENT_GIT_USER_EMAIL=configured-factory@example.test \
    bash "$engine_dir/mac-autopilot/scheduler.sh" --size-waiver-check invalid > "$fixture/identity-scheduler.out" 2>&1 || true
  [[ "$(command git -C "$identity_root" config --get user.name)" == 'Configured Factory' ]] \
    || fail 'scheduler did not restore the configured checkout name'
  [[ "$(command git -C "$identity_root" config --get user.email)" == configured-factory@example.test ]] \
    || fail 'scheduler did not restore the configured checkout email'
  grep -Fq 'CHECKOUT-GIT-IDENTITY-MISMATCH' "$identity_runtime/alerts/events.md" \
    || fail 'scheduler did not persist an identity mismatch alert'
  command git -C "$identity_root" config --worktree user.name 'Migration Safety Scratch'
  command git -C "$identity_root" config --worktree user.email migration-safety-scratch@example.test
  env -u ZF_AGENT_GIT_USER_NAME -u ZF_AGENT_GIT_USER_EMAIL \
    MAC_AUTOPILOT_ROOT="$identity_root" MAC_AUTOPILOT_SUPERVISOR_DIR="$identity_supervisor" \
    MAC_AUTOPILOT_RUNTIME_DIR="$identity_runtime" ZF_REPO_DIR="$identity_root" \
    ZF_CONFIG_ROOT="$identity_root/.zenoforge" ZF_ENGINE_DIR="$engine_dir" ZF_FACTORY_NAME=default \
    bash "$engine_dir/mac-autopilot/scheduler.sh" --size-waiver-check invalid > "$fixture/identity-default-scheduler.out" 2>&1 || true
  [[ "$(command git -C "$identity_root" config --get user.name)" == zenoforge-agent ]] \
    || fail 'scheduler did not resolve the default identity at runtime configuration'
  [[ "$(command git -C "$identity_root" config --get user.email)" == zenoforge-agent@users.noreply.github.com ]] \
    || fail 'scheduler did not restore the default identity email'
  [[ "$(grep -c 'CHECKOUT-GIT-IDENTITY-MISMATCH' "$identity_runtime/alerts/events.md")" == 2 ]] \
    || fail 'scheduler did not alert on the second checkout identity mismatch'
}
web_flow_update_commits() {
  jq -cn --arg branch "$PR_BRANCH" --arg head "$PR_HEAD" '
    [
      {sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",author:{login:"factory-bot"},committer:{login:"factory-bot"},commit:{author:{email:"zenoforge-agent@users.noreply.github.com"},message:"factory change"},parents:[]},
      {sha:$head,author:{login:"fixture-org"},committer:{login:"web-flow"},commit:{message:("Merge branch \u0027main\u0027 into " + $branch)},parents:[{sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},{sha:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]}
    ]'
}
owner_push_commits() {
  jq -cn --arg head "$PR_HEAD" '
    [
      {sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",author:{login:"factory-bot"},commit:{author:{email:"zenoforge-agent@users.noreply.github.com"}},parents:[]},
      {sha:$head,author:{login:"fixture-org"},committer:{login:"fixture-org"},commit:{author:{email:"fixture-org@users.noreply.github.com"},message:"owner push"},parents:[{sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}
    ]'
}
owner_then_web_flow_update_commits() {
  jq -cn --arg branch "$PR_BRANCH" --arg head "$PR_HEAD" '
    [
      {sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",author:{login:"factory-bot"},commit:{author:{email:"zenoforge-agent@users.noreply.github.com"}},parents:[]},
      {sha:"cccccccccccccccccccccccccccccccccccccccc",author:{login:"fixture-org"},committer:{login:"fixture-org"},commit:{author:{email:"fixture-org@users.noreply.github.com"},message:"owner push"},parents:[{sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]},
      {sha:$head,author:{login:"fixture-org"},committer:{login:"web-flow"},commit:{message:("Merge branch \u0027main\u0027 into " + $branch)},parents:[{sha:"cccccccccccccccccccccccccccccccccccccccc"},{sha:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]}
    ]'
}
case_web_flow_update_after_factory_is_factory_owned() {
  set_case 520 fixture-org dddddddddddddddddddddddddddddddddddddddd '[]'
  web_flow_update_commits > "$PR_COMMITS"
  ci_update_branch "$PR_NUMBER" "$PR_HEAD" || fail 'a web-flow update-branch merge after a factory head was treated as teammate-owned'
  [[ "$(grep -Fc 'update-branch' "$GH_WRITES")" == 1 ]] || fail 'a web-flow update-branch merge after a factory head did not reach the update-branch API'
}
case_owner_push_after_factory_remains_teammate_owned() {
  set_case 521 fixture-org eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee '[]'
  owner_push_commits > "$PR_COMMITS"
  blocked_update
}
case_web_flow_update_after_owner_push_remains_teammate_owned() {
  set_case 522 fixture-org ffffffffffffffffffffffffffffffffffffffff '[]'
  owner_then_web_flow_update_commits > "$PR_COMMITS"
  blocked_update
}
case_stale_teammate_unit_rechecks_web_flow_update() {
  set_case 523 fixture-org dddddddddddddddddddddddddddddddddddddddd '[]'
  web_flow_update_commits > "$PR_COMMITS"
  old_policy_hash="$(pr_branch_ownership_policy "$ZF_AGENT_GIT_USER_NAME" "$ZF_AGENT_GIT_USER_EMAIL" | sha256sum | awk '{print $1}')"
  jq --arg head "$PR_HEAD" --arg policy "$old_policy_hash" \
    '.units[0].branch_writer_checked_head=$head | .units[0].branch_writer_checked_policy=$policy | .units[0].branch_writer_teammate_owned=true' \
    "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
  PR_BRANCH_WRITER_CACHE=()
  pr_branch_writer_gate issue-523 "$PR_NUMBER" "$PR_HEAD" \
    || fail 'a cached teammate-owned unit was not rechecked against the web-flow update-branch merge'
  [[ "$(jqf -r '.units[0].branch_writer_teammate_owned | tostring' "$UNITS")" == false ]] \
    || fail 'a rechecked web-flow update-branch merge stayed teammate-owned in the unit'
  grep -Fq "/pulls/$PR_NUMBER/commits?per_page=100" "$GH_CALLS" \
    || fail 'a cached teammate-owned unit did not fetch its commits on recheck'
}

case_web_flow_update_after_factory_is_factory_owned
case_owner_push_after_factory_remains_teammate_owned
case_web_flow_update_after_owner_push_remains_teammate_owned
case_stale_teammate_unit_rechecks_web_flow_update
[[ -d "$fixture/repo/.git" ]] || git init -q "$fixture/repo"
configured_factory_email_owns_pr_while_checkout_differs
checkout_email_is_not_implicitly_factory_owned
scratch_identity_alias_is_accepted_before_deadline
scratch_identity_alias_expires_at_deadline
unlisted_migration_safety_email_is_not_an_alias
scheduler_checkout_identity_is_restored_and_alerted

set_case 501 teammate-a aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa '[]'
blocked_update
if ci_update_branch "$PR_NUMBER" "$PR_HEAD"; then fail 'a teammate PR was update-branched on retry'; fi
[[ "$(grep -Fc "teammate-owned PR#$PR_NUMBER head=$PR_HEAD" "$LOG" || true)" == 1 ]] \
  || fail 'a repeated ownership check logged the same head twice'
PR_HEAD=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
PR_BRANCH_WRITER_CACHE=()
blocked_update
PR_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
PR_BRANCH_WRITER_CACHE=()
blocked_update
[[ "$(grep -Fc "teammate-owned PR#$PR_NUMBER head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "$LOG" || true)" == 1 ]] \
  || fail 'a previously logged teammate head was logged again after another head'

set_case 502 factory-bot bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
  '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}},{"author":{"login":"teammate-a"},"commit":{"author":{"email":"teammate-a@users.noreply.github.com"}}}]'
blocked_update

set_case 503 factory-bot cccccccccccccccccccccccccccccccccccccccc \
  '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]'
ci_update_branch "$PR_NUMBER" "$PR_HEAD" || fail 'a plain factory PR stopped updating its branch'
[[ "$(grep -c 'update-branch' "$GH_WRITES")" == 1 ]] || fail 'a plain factory PR did not reach update-branch'

set_case 517 fixture-org 1717171717171717171717171717171717171717 \
  '[{"author":null,"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}},{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]'
ci_update_branch "$PR_NUMBER" "$PR_HEAD" || fail 'a factory PR opened under the repository owner account was treated as teammate-owned'
[[ "$(grep -c 'update-branch' "$GH_WRITES")" == 1 ]] || fail 'an owner-account factory PR did not reach update-branch'

set_case 518 fixture-org 1818181818181818181818181818181818181818 \
  '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}},{"author":{"login":"fixture-org"},"commit":{"author":{"email":"fixture-org@users.noreply.github.com"}}}]'
blocked_update


rule_repo="$fixture/rule-update"
mkdir -p "$rule_repo/docs"
command git init -q -b main "$rule_repo"
command git -C "$rule_repo" config user.name fixture
command git -C "$rule_repo" config user.email fixture@example.invalid
cat > "$rule_repo/docs/enforced-rules.md" <<'EOF'
| Rule | Enforcer |
|---|---|
| <a name="rule-duplicate"></a> First rule | `first` |
EOF
command git -C "$rule_repo" add docs/enforced-rules.md
command git -C "$rule_repo" commit -qm base
rule_main_sha="$(command git -C "$rule_repo" rev-parse HEAD)"
command git -C "$rule_repo" checkout -qb agent/issue-509
cat >> "$rule_repo/docs/enforced-rules.md" <<'EOF'
| <a name="rule-duplicate"></a> Second rule | `second` |
EOF
command git -C "$rule_repo" add docs/enforced-rules.md
command git -C "$rule_repo" commit -qm duplicate-anchor
rule_head_sha="$(command git -C "$rule_repo" rev-parse HEAD)"
saved_root="$ROOT" saved_main_head="${MAIN_HEAD:-}"
ROOT="$rule_repo" MAIN_HEAD="$rule_main_sha"
set_case 509 factory-bot "$rule_head_sha" \
  '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]'
if ci_update_branch "$PR_NUMBER" "$PR_HEAD"; then fail 'a server-side update-branch allowed a duplicate rule anchor'; fi
[[ ! -s "$GH_WRITES" ]] || fail 'a duplicate-rule update candidate reached GitHub'
grep -Fq 'duplicate rule anchor rule-duplicate' "$LOG" || fail 'the duplicate-rule update refusal omitted its anchor'
ROOT="$saved_root" MAIN_HEAD="$saved_main_head"

set_case 516 factory-bot 1212121212121212121212121212121212121212 \
  '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]'
GH_REPO=fixture-org/fixture-repo-one pr_branch_writer_gate '' "$PR_NUMBER" "$PR_HEAD" \
  || fail 'a factory PR did not pass its first repository ownership check'
GH_REPO=fixture-org/fixture-repo-two
printf '%s\n' '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}},{"author":{"login":"teammate-a"},"commit":{"author":{"email":"teammate-a@users.noreply.github.com"}}}]' > "$PR_COMMITS"
if pr_branch_writer_gate '' "$PR_NUMBER" "$PR_HEAD"; then fail 'an ownership result from another repository was reused'; fi
GH_REPO=fixture-org/fixture-repo

set_case 506 factory-bot ffffffffffffffffffffffffffffffffffffffff \
  '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]'
ci_update_branch "$PR_NUMBER" "$PR_HEAD" || fail 'a factory PR did not pass its initial ownership check'
PR_AUTHOR=teammate-a PR_HEAD=9999999999999999999999999999999999999999
: > "$GH_WRITES"
if ci_update_branch "$PR_NUMBER" ffffffffffffffffffffffffffffffffffffffff; then fail 'a cached factory head allowed an update after the PR moved to a teammate head'; fi
[[ ! -s "$GH_WRITES" ]] || fail 'a stale cached factory head reached update-branch'

set_case 504 fixture-org dddddddddddddddddddddddddddddddddddddddd \
  '[{"author":{"login":"fixture-org"},"commit":{"author":{"email":"fixture-org@users.noreply.github.com"}}}]'
blocked_update

large_commits="$(jq -cn --arg email zenoforge-agent@users.noreply.github.com '[range(0;250) | {author:{login:"factory-bot"},commit:{author:{email:$email}}}]')"
set_case 513 factory-bot 6666666666666666666666666666666666666666 "$large_commits"
if ci_update_branch "$PR_NUMBER" "$PR_HEAD"; then fail 'a commit list at GitHub’s 250-commit limit was treated as complete'; fi
[[ ! -s "$GH_WRITES" ]] || fail 'an incomplete maximum-size commit list reached update-branch'

set_case 515 factory-bot 5555555555555555555555555555555555555555 '[]'
if ci_update_branch "$PR_NUMBER" "$PR_HEAD"; then fail 'an empty PR commit list was treated as factory-owned'; fi
[[ ! -s "$GH_WRITES" ]] || fail 'an unreadable empty commit list reached update-branch'

set_case 508 teammate-a 8888888888888888888888888888888888888888 '[]'
jq '.units[0].stage="review-pending"' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
TICK_PRS='[{"number":508,"mergeable":"CONFLICTING"}]'
if review_conflict_to_repair issue-508 508 "$PR_HEAD"; then fail 'a teammate conflict was routed away from review'; fi
[[ "$(unit_field issue-508 .stage)" == review-pending ]] || fail 'a teammate conflict stopped review dispatch'
grep -Fq "teammate-owned PR#508 head=$PR_HEAD" "$LOG" || fail 'a teammate conflict was not recorded before review'

set_case 514 teammate-a 7777777777777777777777777777777777777777 '[]'
jq '.units[0] |= (.pr=null | .branch="agent/issue-514" | .stage="implement")' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
TICK_PRS='[{"number":514,"headRefName":"agent/issue-514","headRefOid":"7777777777777777777777777777777777777777"}]'
if pr_branch_writer_gate_for_branch issue-514 agent/issue-514 "$PR_HEAD"; then fail 'a teammate PR found by branch was admitted without a unit PR number'; fi
grep -Fq 'teammate-owned PR#514 head=7777777777777777777777777777777777777777' "$LOG" \
  || fail 'branch lookup did not record the teammate PR head'

recover_fixture="$fixture/recover"
recover_origin="$fixture/recover-origin.git"
mkdir -p "$recover_fixture"
command git init -q -b main "$recover_fixture"
command git -C "$recover_fixture" config user.name fixture
command git -C "$recover_fixture" config user.email fixture@example.invalid
printf 'base\n' > "$recover_fixture/file"
command git -C "$recover_fixture" add file
command git -C "$recover_fixture" commit -qm base
command git init --bare -q "$recover_origin"
command git -C "$recover_fixture" remote add origin "$recover_origin"
command git -C "$recover_fixture" push -q origin main
command git -C "$recover_fixture" checkout -q -b agent/issue-505
printf 'pr\n' > "$recover_fixture/file"
command git -C "$recover_fixture" commit -qam pr-head
recover_pr_head="$(command git -C "$recover_fixture" rev-parse HEAD)"
command git -C "$recover_fixture" push -q origin HEAD:refs/heads/agent/issue-505
command git -C "$recover_fixture" push -q origin HEAD:refs/pull/505/head
printf 'local ahead\n' > "$recover_fixture/file"
command git -C "$recover_fixture" commit -qam local-ahead
recover_local_head="$(command git -C "$recover_fixture" rev-parse HEAD)"
set_case 505 teammate-a "$recover_pr_head" '[]'
ROOT="$recover_fixture"
AGED_PR_ADMISSION_FD=1 recover_local_ahead_head issue-505 "$recover_fixture" "$recover_pr_head" agent/issue-505 \
  || fail 'teammate ownership prevented recovery to a reviewable PR head'
[[ "$(command git --git-dir="$recover_origin" rev-parse refs/heads/agent/issue-505)" == "$recover_pr_head" ]] \
  || fail 'review recovery pushed a local-ahead head to the teammate branch'
[[ "$(command git -C "$recover_fixture" rev-parse HEAD)" == "$recover_pr_head" ]] \
  || fail 'review recovery did not check out the observed PR head'
[[ "$(command git -C "$recover_fixture" rev-parse refs/autopi/local-ahead/issue-505/$recover_local_head)" == "$recover_local_head" ]] \
  || fail 'review recovery did not preserve its local-ahead commit'

harvest_clone="$fixture/wt-issue-512"; command git clone -q "$recover_origin" "$harvest_clone"
command git -C "$harvest_clone" checkout -q -b agent/issue-505 origin/agent/issue-505
command git -C "$harvest_clone" config user.name fixture; command git -C "$harvest_clone" config user.email fixture@example.invalid
printf 'harvest recovery\n' >> "$harvest_clone/file"; command git -C "$harvest_clone" commit -qam local-recovery
harvest_report="$fixture/harvest.md"; printf 'implementation delivered\n' > "$harvest_report"
set_case 512 teammate-a "$recover_pr_head" '[]'
jq '.units[0] |= (.pr=null | .issue=512 | .stage="implement" | .branch="agent/issue-505")' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
ROOT="$recover_fixture" WT_ROOT="$fixture" TICK_PRS="$(jq -cn --arg sha "$recover_pr_head" '[{number:512,headRefName:"agent/issue-505",headRefOid:$sha,isDraft:false}]')"
blocked_on_of() { :; }
tick_pr_head_saved="$(declare -f tick_pr_head)"; tick_pr_head() { printf '%s\n' "$PR_HEAD"; }
harvest_pr_implement issue-512 "$harvest_report"
eval "$tick_pr_head_saved"
[[ "$(command git --git-dir="$recover_origin" rev-parse refs/heads/agent/issue-505)" == "$recover_pr_head" ]] \
  || fail 'implement harvest recovery pushed to an existing teammate-owned PR branch'
[[ "$(unit_field issue-512 .pr)" == 512 && "$(unit_field issue-512 .stage)" == review-pending ]] \
  || fail 'implement harvest did not adopt a denied teammate-owned PR for review'

set_case 507 teammate-a "$recover_pr_head" '[]'
jq '.units[0] |= (.pr=null | .branch="agent/issue-505" | .stacked_on_sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" | .stacked_on_branch="main")' \
  "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
ROOT="$recover_fixture"
TICK_PRS="$(jq -cn --arg sha "$recover_pr_head" '[{number:507,headRefName:"agent/issue-505",headRefOid:$sha,isDraft:false}]')"
ENSURE_CALLS=0
ensure_clone() { ENSURE_CALLS=$((ENSURE_CALLS + 1)); return 1; }
if stack_initial_branch issue-507 main "$(command git -C "$recover_fixture" rev-parse refs/heads/main)"; then fail 'stack setup rewrote a teammate-owned PR branch'; fi
[[ "$ENSURE_CALLS" == 0 && "$(command git --git-dir="$recover_origin" rev-parse refs/heads/agent/issue-505)" == "$recover_pr_head" ]] \
  || fail 'stack setup reached clone or remote mutation before its ownership gate'
if restack_branch issue-507 main "$(command git -C "$recover_fixture" rev-parse refs/heads/main)"; then fail 'stack reconcile rebased a teammate-owned PR branch'; fi
[[ "$ENSURE_CALLS" == 0 && "$(command git --git-dir="$recover_origin" rev-parse refs/heads/agent/issue-505)" == "$recover_pr_head" ]] \
  || fail 'stack reconcile reached clone or remote mutation before its ownership gate'

set_case 511 teammate-a "$recover_pr_head" '[]'
ENSURE_CALLS=0
if stack_initial_branch issue-511 main "$(command git -C "$recover_fixture" rev-parse refs/heads/main)"; then fail 'stack setup accepted an unreadable remote head for an existing PR'; fi
[[ "$ENSURE_CALLS" == 0 ]] || fail 'stack setup prepared a clone after the existing PR remote head was unavailable'

set_case 509 teammate-a "$recover_pr_head" '[]'
tick_pr_head_saved="$(declare -f tick_pr_head)"
tick_pr_head() { printf '%s\n' "$PR_HEAD"; }
ENSURE_CALLS=0
if pre_dispatch_pr_admission issue-509 agent/issue-509 509 'repair before dispatch'; then fail 'repair admission dispatched a refreshed teammate-owned PR head'; fi
[[ "$ENSURE_CALLS" == 0 ]] || fail 'repair admission prepared a clone before checking the refreshed head'
eval "$tick_pr_head_saved"

set_case 510 teammate-a "$recover_pr_head" '[]'
failure_output="$fixture/self-check.out"
printf 'self-check failure\n' > "$failure_output"
jq --arg dir "$recover_fixture" --arg out "$failure_output" \
  '.units[0].branch="agent/issue-505" | .units[0].self_check_workdir=$dir | .units[0].self_check_output=$out | .units[0].self_fix_pending=true' \
  "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
room_for() { return 0; }
pick() { PICK_MODEL=fixture-model; PICK_EFFORT=high; PICK_PROVIDER=codex; PICK_HARD=false; PICK_REASON=''; PICK_ROUTE_PROVIDER=codex; }
effective_dispatch_model() { DISPATCH_MODEL="$1"; return 0; }
matt_method_rule() { :; }
SELF_FIX_DISPATCH_CALLS=0
dispatch_if_room() { SELF_FIX_DISPATCH_CALLS=$((SELF_FIX_DISPATCH_CALLS + 1)); return 0; }
tick_pr_head() { printf '%s\n' "$PR_HEAD"; }
if self_fix_dispatch "$(jq -c '.units[0]' "$UNITS")"; then fail 'self-fix dispatched a teammate-owned PR'; fi
[[ "$SELF_FIX_DISPATCH_CALLS" == 0 && "$(unit_field issue-510 .self_fix_pending)" == true ]] \
  || fail 'self-fix reached worker dispatch or cleared its pending state before ownership admission'
