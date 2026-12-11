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
printf '%s\n' "$*" >> "$PIN_OVERRIDE_CALLS"
if [[ "$PIN_OVERRIDE_RESULT" == conflict ]]; then
  echo 'pin-vecta: refusing pin: override hotfix/one.sh: three-way merge conflicts (1 hunk(s)) between the pack copy and engine 0123456789ab; resolve the pack copy by hand, nothing was merged' >&2
  exit 1
fi
printf 'pin-vecta: override-check ok sha=%s\n' "$1"
SH
head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
repo="$fixture/repo"

merge_pr_override_hit $'engine/ordinary.sh' && fail 'a PR without an override path matched the target table'
merge_pr_override_hit $'engine/ordinary.sh\nengine/hotfix/one.sh' || fail 'a PR touching an override path did not match'

export PIN_OVERRIDE_RESULT=conflict
if merge_pr_override_conflict 17 "$repo" "$head" > "$fixture/conflict.log" 2>&1; then
  fail 'a conflicting override was admitted'
fi
grep -Fq 'refusing to merge PR #17: pin-vecta: refusing pin: override hotfix/one.sh: three-way merge conflicts' "$fixture/conflict.log" \
  || fail 'the refusal did not name the override and the conflict'
grep -Fq 'fix: update the target copy' "$fixture/conflict.log" || fail 'the refusal gave no target-side fix'

export PIN_OVERRIDE_RESULT=clean
merge_pr_override_conflict 17 "$repo" "$head" > "$fixture/clean.log" 2>&1 || fail 'a cleanly merging override was refused'
grep -Fxq "$head $target --override-check" "$PIN_OVERRIDE_CALLS" || fail 'the gate did not run the override check on the PR head'
printf 'merge-pr-override-gate.test.sh: PASS\n'
