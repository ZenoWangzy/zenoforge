#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

fail() { printf 'merge-pr-override-gate.test.sh: %s\n' "$*" >&2; exit 1; }

fixture="$test_env_root/merge-pr-override-gate"
helper="$fixture/tools"
target="$fixture/target"
mkdir -p "$helper" "$target/.zenoforge/build"
cp "$here/../tools/merge-pr-pin-dry.sh" "$helper/"
source "$helper/merge-pr-pin-dry.sh"
merge_pr_refuse() { printf 'refusing to merge PR #%s: %s%s\n' "$1" "$2" "${3:+; fix: $3}" >&2; return 1; }

printf 'hotfix/one.sh\t%s\tPACK\toverride\n' 0123456789abcdef0123456789abcdef01234567 > "$target/.zenoforge/build/overrides.tsv"
export ZF_OVERRIDE_TARGET="$target" PIN_OVERRIDE_CALLS="$fixture/calls"
: > "$PIN_OVERRIDE_CALLS"
cat > "$helper/pin-vecta.sh" <<'SH'
#!/usr/bin/env bash
printf '%s|%s|%s\n' "$*" "${ZF_OVERRIDE_CHANGE_BASE:-unset}" "${ZF_OVERRIDE_CHANGE_CONTEXT:-unset}" >> "$PIN_OVERRIDE_CALLS"
printf 'pin-vecta: alert: stale override base file=hotfix/one.sh recorded_base=0123456789abcdef0123456789abcdef01234567 new_blob=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa change=%s\n' \
  "${ZF_OVERRIDE_CHANGE_CONTEXT:-unset}" >&2
if [[ "$PIN_OVERRIDE_RESULT" == conflict ]]; then
  echo 'pin-vecta: refusing pin: override hotfix/one.sh: three-way merge conflicts (1 hunk(s)) between the pack copy and engine 0123456789ab; resolve the pack copy by hand, nothing was merged' >&2
  exit 1
fi
printf 'pin-vecta: override-check ok sha=%s\n' "$1"
SH
head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
base=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
repo="$fixture/repo"

export PIN_OVERRIDE_RESULT=conflict
if merge_pr_override_conflict 17 "$repo" "$head" "$base" > "$fixture/conflict.log" 2>&1; then
  fail 'a conflicting override was admitted'
fi
grep -Fq 'pin-vecta: alert: stale override base file=hotfix/one.sh recorded_base=0123456789abcdef0123456789abcdef01234567 new_blob=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa change=PR #17' "$fixture/conflict.log" \
  || fail 'a red guard hid the stale override alert'
grep -Fq 'refusing to merge PR #17: pin-vecta: refusing pin: override hotfix/one.sh: three-way merge conflicts' "$fixture/conflict.log" \
  || fail 'the refusal did not name the override and the conflict'
grep -Fq 'fix: update the target copy' "$fixture/conflict.log" || fail 'the refusal gave no target-side fix'

export PIN_OVERRIDE_RESULT=clean
merge_pr_override_conflict 17 "$repo" "$head" "$base" > "$fixture/clean.log" 2>&1 || fail 'a cleanly merging override was refused'
grep -Fq 'pin-vecta: alert: stale override base file=hotfix/one.sh' "$fixture/clean.log" \
  || fail 'a clean guard hid the stale override alert'
[[ "$(cat "$PIN_OVERRIDE_CALLS")" == "$head $target --override-check|$base|PR #17
$head $target --override-check|$base|PR #17" ]] || fail 'both override checks did not receive the PR merge base and identifier'
printf 'merge-pr-override-gate.test.sh: PASS\n'
