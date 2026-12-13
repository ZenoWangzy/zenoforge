#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/lib.d/main-red-bisect.sh"

fail() { printf 'main-red-selection-learn.test.sh: %s\n' "$*" >&2; exit 1; }
test_root="${test_env_root:?}"
fx="$test_root/learn-repo"
map="engine/related-tests.d/main-red-learned.json"
pr1989=(engine/hotfix/hf-merge.sh engine/hotfix/hf-merge.test.sh engine/land-admit.sh engine/land-admit.test.sh engine/mac-autopilot/scheduler-gates-suites-retired.test.sh)

mkdir -p "$fx/engine/related-tests.d"
git -C "$fx" init -q -b main
for f in focused-test-paths.mjs focused-selection-misses.mjs pack-dir.mjs related-tests-dir.mjs repo-wide-audit-tests.json; do
  cp "$script_dir/$f" "$fx/engine/$f"
done
commit_all() { git -C "$fx" add -A && git -C "$fx" -c user.name=test -c user.email=test@example.invalid commit -q -m "$1" && git -C "$fx" rev-parse HEAD; }
for f in "${pr1989[@]}" engine/lib.test.sh; do mkdir -p "$fx/$(dirname "$f")"; printf 'base\n' > "$fx/$f"; done
base="$(commit_all base)"
for f in "${pr1989[@]}"; do printf 'culprit\n' >> "$fx/$f"; done
culprit="$(commit_all culprit-1989)"
printf 'single\n' >> "$fx/engine/land-admit.sh"
single="$(commit_all culprit-single-path)"
printf 'replay\n' >> "$fx/engine/land-admit.sh"
replay="$(commit_all replay-next-pr)"

selected_for() { (cd "$fx" && ZF_FOCUS_DIRECT=1 node engine/focused-test-paths.mjs --range "$1^" "$1"); }

rm -f "$fx/$map"
out="$(main_red_learn_selection_escape "$fx" "$single" engine/lib.test.sh)" || fail 'the learn hook failed on an unselected failing test'
[[ "$out" == 1 ]] || fail "expected one learned edge, got [$out]"
[[ "$(jq -c . "$fx/$map")" == '{"engine/land-admit.sh":["engine/lib.test.sh"]}' ]] || fail "unexpected learned map: $(cat "$fx/$map")"

rm -f "$fx/$map"
picked="$(selected_for "$single" | head -n 1)"
[[ -n "$picked" ]] || fail 'the selector picked no test for the single-path culprit; the fixture proves nothing'
out="$(main_red_learn_selection_escape "$fx" "$single" "$picked")" || fail 'the learn hook failed on a selected failing test'
[[ "$out" == 0 ]] || fail "a selected failing test wrote [$out] edges"
[[ ! -e "$fx/$map" ]] || fail 'a selected failing test created the learned map'

rm -f "$fx/$map"
selected_for "$replay" | grep -Fxq engine/lib.test.sh && fail 'the control already selects engine/lib.test.sh without the learned edge'
out="$(main_red_learn_selection_escape "$fx" "$culprit" engine/lib.test.sh)" || fail 'the learn hook failed on the #1989 change'
[[ "$out" == "${#pr1989[@]}" ]] || fail "expected one edge per #1989 path, got [$out]"
selected_for "$replay" | grep -Fxq engine/lib.test.sh || fail 'the learned edge did not select engine/lib.test.sh on the next change to engine/land-admit.sh'

printf 'ok - main-red selection learning writes one edge per missed failing test and replays #1989\n'
