#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

fail() { printf 'size-ratchet.test.sh: %s\n' "$*" >&2; exit 1; }

# The real tree passes against its committed baseline (the ratchet is live in CI through this check).
bash "$MODEL_POLICY_TEST_REPO/tools/size-ratchet.sh" > "$test_env_root/real.out" || fail "current tree fails: $(cat "$test_env_root/real.out")"

repo="$test_env_root/ratchet"
mkdir -p "$repo/tools" "$repo/engine/vendor"
cp "$MODEL_POLICY_TEST_REPO/tools/size-ratchet.sh" "$repo/tools/"
git init -q -b main "$repo"
cd "$repo"
bytes() { printf '%*s' "$1" '' | tr ' ' x > "$2"; }
bytes 90000 engine/big.sh
bytes 100 engine/small.sh
printf '90000\tengine/big.sh\n' > tools/size-baseline.txt
git add -A
run() { bash tools/size-ratchet.sh 2>&1 || true; }
fails() { if bash tools/size-ratchet.sh "$@" > out.txt 2>&1; then return 1; fi; cat out.txt; }

[[ "$(run)" == 'size-ratchet ok' ]] || fail 'a file at its baseline was refused'

test_fragment_baselines_are_tightened() {
  mkdir -p tools/size-baseline.d/engine
  printf '92000\tengine/fragment.sh\n' > tools/size-baseline.d/engine/fragment.sh.txt
  bytes 92000 engine/fragment.sh
  [[ "$(run)" == 'size-ratchet ok' ]] || fail 'a file at its fragment baseline was refused'
  bytes 90000 engine/fragment.sh
  bash tools/size-ratchet.sh --tighten > out.txt || fail "a fragment baseline could not be lowered: $(cat out.txt)"
  grep -qx $'90000\tengine/fragment.sh' tools/size-baseline.d/engine/fragment.sh.txt || fail 'the fragment baseline was not lowered'
  bytes 80000 engine/fragment.sh
  bash tools/size-ratchet.sh --tighten > out.txt || fail "a fragment baseline could not be removed below the cap: $(cat out.txt)"
  [[ ! -s tools/size-baseline.d/engine/fragment.sh.txt ]] || fail 'a fragment baseline remained after its source reached the cap'
}
test_fragment_baselines_are_tightened

mkdir -p tools/size-baseline.d/engine
printf '91000\tengine/big.sh\n' > tools/size-baseline.d/engine/big.sh.txt
bytes 91000 engine/big.sh
[[ "$(run)" == 'size-ratchet ok' ]] || fail 'a per-file baseline did not override the legacy entry'
bytes 91001 engine/big.sh
msg=$(fails) || fail 'growth above a per-file baseline passed'
[[ $msg == *'engine/big.sh has 91001 bytes'* ]] || fail "fragment refusal lacks the file and size: $msg"
printf '90000\tengine/big.sh\n' > tools/size-baseline.d/engine/big.sh.txt

bytes 90001 engine/big.sh
msg=$(fails) || fail 'a grown file passed'
[[ $msg == *'REFUSAL found="engine/big.sh has 90001 bytes'*'alternative="'*'documented_in=docs/enforced-rules.md'* ]] || fail "grow refusal lacks finding, alternative or documentation: $msg"

test_issue_1051_shrink_is_green() {
  bytes 85000 engine/big.sh
  out=$(run)
  [[ $out == *'NOTE engine/big.sh shrank to 85000 bytes'*'lower its baseline'* && $out == *'size-ratchet ok' ]] || fail "issue #1051 regression: shrink was refused: $out"
  bash tools/size-ratchet.sh --tighten > out.txt || fail "issue #1051 regression: the bot dry run could not lower the baseline: $(cat out.txt)"
  grep -qx $'85000\tengine/big.sh' tools/size-baseline.d/engine/big.sh.txt || fail "issue #1051 regression: the baseline was not lowered: $(cat tools/size-baseline.d/engine/big.sh.txt)"
  [[ $(run) == 'size-ratchet ok' ]] || fail 'issue #1051 regression: the lowered baseline did not pass'
  bytes 85001 engine/big.sh
  msg=$(fails --tighten) || fail 'issue #1051 regression: growth above the lowered baseline passed'
  [[ $msg == *'engine/big.sh has 85001 bytes'* ]] || fail "issue #1051 regression: growth refusal lacks the count: $msg"
  grep -qx $'85000\tengine/big.sh' tools/size-baseline.d/engine/big.sh.txt || fail 'issue #1051 regression: a failed tighten changed the baseline'
  bytes 85000 engine/big.sh
}
test_issue_1051_shrink_is_green

bytes 80001 engine/new.sh
msg=$(fails) || fail 'a new file over the cap passed'
[[ $msg == *'REFUSAL found="engine/new.sh has 80001 bytes, over the 80000-byte cap'*'alternative="'*'documented_in=docs/enforced-rules.md'* ]] || fail "new-file refusal lacks finding, alternative or documentation: $msg"
bytes 80000 engine/new.sh
[[ "$(run)" == 'size-ratchet ok' ]] || fail 'a one-line file at the byte cap was refused'

bytes 90000 engine/vendor/x.sh
bytes 90000 engine/big.test.sh
bytes 90000 engine/notes.md
out=$(run)
[[ $out == *'size-ratchet ok' && $out != *FAIL* ]] || fail "vendor, test or non-source file was counted: $out"
