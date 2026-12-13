#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$MODEL_POLICY_TEST_REPO/tools/quick-land.sh"

fail() { printf 'quick-land.test.sh: %s\n' "$*" >&2; exit 1; }

export AGENT_HOME="$test_env_root/home"
live_artifact="$AGENT_HOME/engine-artifact"
mkdir -p "$live_artifact/engine"
ln -s "$live_artifact/engine" "$AGENT_HOME/engine-live"
export PIN_GATE_CALLS="$test_env_root/pin-gate.calls"
cat > "$live_artifact/engine/pin-build.sh" <<RUNNER
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
  --artifact-build)
    [[ \$# == 5 && \$4 == --out ]] || exit 2
    printf 'build %s %s\\n' "\$2" "\$3" >> "$PIN_GATE_CALLS"
    mkdir -p "\$5/\$3/engine"
    printf 'engine_sha=%s\\n' "\$3" > "\$5/\$3/BUILD-INFO"
    ;;
  --artifact-check)
    [[ \$# == 2 && -f \$2/BUILD-INFO && ! -e \$2/PACK-FILES && ! -e \$2/.zenoforge ]] || exit 3
    printf 'check %s\\n' "\$2" >> "$PIN_GATE_CALLS"
    ;;
  --artifact-preflight)
    [[ \$# == 2 && -f \$2/BUILD-INFO ]] || exit 4
    printf 'preflight %s\\n' "\$2" >> "$PIN_GATE_CALLS"
    ;;
  *) exit 2 ;;
esac
RUNNER
chmod +x "$live_artifact/engine/pin-build.sh"

repo="$test_env_root/quick-land"
mkdir -p "$repo/engine/prompts" "$repo/engine/eval" "$repo/tools"
mkdir -p "$repo/.zenoforge"
git init -q -b main "$repo"
git -C "$repo" config user.name 'Quick Land Test'
git -C "$repo" config user.email quick-land-test@example.invalid
cp "$MODEL_POLICY_TEST_REPO/engine/eval/decision-stages.sh" "$repo/engine/eval/"
printf '' > "$repo/tools/public-text-baseline.txt"
printf 'fixture\n' > "$repo/doc.md"
printf '{"build":"product"}\n' > "$repo/.zenoforge/build.json"
printf 'exit "${STUB_RULE_RC:-0}"\n' > "$repo/engine/rule-lane.sh"
printf '[[ -z ${STUB_SIZE_FAIL:-} ]] || { echo '\''REFUSAL found="tools/big.sh grew" alternative="split the file" documented_in=docs/enforced-rules.md'\''; exit 1; }\necho size-ratchet ok\n' > "$repo/tools/size-ratchet.sh"
printf 'if (process.env.STUB_SUPPRESSION_FAIL) { console.log("FAIL engine/a.sh:1 @ts-ignore: fix the finding"); process.exit(1); }\nconsole.log("suppression-ratchet ok")\n' > "$repo/tools/suppression-ratchet.mjs"
printf 'if (process.env.STUB_GH_TRANSPORT_FAIL === "1") { console.log("FAIL engine/unwrapped.sh calls gh without the engine transport wrapper."); process.exit(1); }\n' > "$repo/tools/gh-transport-ratchet.mjs"
cp "$MODEL_POLICY_TEST_REPO/tools/shortcut-ratchet.sh" "$repo/tools/"
printf '# shortcut: fixture limit, remove when paid down\n' > "$repo/engine/ratcheted.sh"
printf '1\tengine/ratcheted.sh\n1\tengine/stale.sh\n' > "$repo/tools/shortcut-baseline.txt"
printf 'echo suite\n' > "$repo/engine/old.test.sh"
printf 'echo ok\n' > "$repo/engine/ok.test.sh"
printf 'fixture.md\t4\n' > "$repo/engine/prompts/byte-budgets.tsv"
printf 'okay' > "$repo/engine/prompts/fixture.md"
git -C "$repo" add -A
git -C "$repo" commit -qm fixture
git init -q --bare -b main "$test_env_root/quick-land-origin.git"
git -C "$repo" remote add origin "$test_env_root/quick-land-origin.git"
git -C "$repo" push -q origin main
cd "$repo"
git fetch -q origin main
git switch -q --detach origin/main

reset_fixture() { git switch -q --detach origin/main; git reset -q --hard; git clean -qfd; }
drop_quick_branches() {
  local branch
  while IFS= read -r branch; do git branch -q -D "$branch"; done < <(git for-each-ref --format='%(refname:short)' refs/heads/quick/)
}

# quick_land_refusal reads the staged diff, the number of --test given and the --prior-art text.
pa='no external prior art: fixture'
[[ "$(quick_land_refusal 0)" == 'nothing to land' ]] || fail 'an empty diff was accepted'

printf 'one line\n' >> doc.md
git add -A
[[ -z "$(quick_land_refusal 0)" ]] || fail 'a Markdown edit was refused'
reset_fixture

seq 1 500 > doc.md
git add -A
[[ -z "$(quick_land_refusal 0)" ]] || fail 'a long Markdown edit was refused'
reset_fixture

printf 'echo hi\n' > run.sh
git add -A
[[ "$(quick_land_refusal 0)" == 'code change needs at least one --test' ]] || fail 'code without --test was accepted'
[[ "$(quick_land_refusal 1)" == 'code change needs --prior-art'* ]] || fail 'code without --prior-art was accepted'
[[ "$(quick_land_refusal 1 'I thought hard')" == 'code change needs --prior-art'* ]] || fail 'a prior-art text with no source was accepted'
[[ -z "$(quick_land_refusal 1 'https://trunkbaseddevelopment.com/')" ]] || fail 'a URL prior-art was refused'
[[ -z "$(quick_land_refusal 1 "$pa")" ]] || fail 'code with --test and --prior-art was refused'
reset_fixture

mkdir -p engine/vendor
printf 'x\n' > engine/vendor/skill.md
git add -A
[[ "$(quick_land_refusal 1 "$pa")" == 'vendored file: engine/vendor/skill.md' ]] || fail 'a vendored file was accepted'
reset_fixture

printf 'x\n' > tools/merge-pr.sh
git add -A
[[ "$(quick_land_refusal 1 "$pa")" == "gate file tools/merge-pr.sh needs --test 'bash engine/merge-pr-helper.test.sh'" ]] || fail 'a gate file was accepted without its own suite'
[[ -z "$(quick_land_refusal 1 "$pa" 'bash engine/merge-pr-helper.test.sh')" ]] || fail 'a gate file with its own suite was refused (founder 11-19: changes go live directly)'
reset_fixture

printf 'x\n' > engine/over.sh
git add -A
[[ -z "$(quick_land_refusal 1 "$pa")" ]] || fail 'an overridden file was refused before its pin dry run (founder 11-19: changes go live directly)'
# Focused tests (11-19, 47bc387): a focused path not named by a --test refuses; the 25-min scheduler suites are left to CI.
QUICK_LAND_FOCUSED='printf %s\n engine/a.test.sh engine/mac-autopilot/scheduler-part-3.test.sh engine/mac-autopilot/scheduler-gates-part-3.test.sh engine/b.test.mjs #'
[[ "$(quick_land_missing_focused 'bash engine/a.test.sh')" == engine/b.test.mjs ]] || fail 'a focused test missing from --test was not named'
[[ -z "$(quick_land_missing_focused 'bash engine/a.test.sh node engine/b.test.mjs')" ]] || fail 'all focused tests given still refused'
[[ -z "$(quick_land_missing_focused 'bash engine/a.test.sh node engine/b.test.mjs' | grep scheduler-part)" ]] || fail 'a scheduler partition was required locally'
[[ -z "$(quick_land_missing_focused 'bash engine/a.test.sh node engine/b.test.mjs' | grep scheduler-gates-part)" ]] || fail 'a scheduler-gates partition was required locally'
QUICK_LAND_FOCUSED=false
[[ "$(quick_land_commit_refusal 'bash engine/a.test.sh')" == 'focused-test-paths failed'* ]] || fail 'a failing focused selection was not a refusal'
QUICK_LAND_FOCUSED=true # the fixture repos below have no focused-test-paths.mjs: select nothing
land_engine_pin_sensitive_path engine/over.sh || fail 'engine code did not select the artifact preflight'
land_engine_pin_sensitive_path .agents/skills/implement/SKILL.md || fail 'bundled engine skills did not select the artifact preflight'
land_engine_pin_sensitive_path tools/pin-vecta.sh || fail 'pin tool changes did not select the artifact preflight'
land_engine_pin_sensitive_path tools/auto-pin.sh || fail 'auto-pin changes did not select the artifact preflight'
if land_engine_pin_sensitive_path .zenoforge/build.json; then fail 'product config selected the engine artifact preflight'; fi
git switch -q -c engine-artifact-preflight origin/main
mkdir -p engine
printf 'engine change\n' > engine/runtime.sh
git add engine/runtime.sh
git commit -qm 'fixture engine change'
: > "$PIN_GATE_CALLS"
output="$(quick_land_engine_artifact_preflight origin/main HEAD 2>&1)" || fail "engine artifact preflight refused: $output"
[[ "$output" == *"selected sha=$(git rev-parse HEAD) passed"* ]] || fail 'quick-land artifact gate omitted the selected SHA'
[[ "$(wc -l < "$PIN_GATE_CALLS")" == 3 ]] || fail 'quick-land did not run artifact build, check, and preflight'
git switch -q -c product-config-preflight origin/main
printf '{"build":"product-only"}\n' > .zenoforge/build.json
git add .zenoforge/build.json
git commit -qm 'fixture product config change'
: > "$PIN_GATE_CALLS"
output="$(quick_land_engine_artifact_preflight origin/main HEAD 2>&1)" || fail "product config selection failed: $output"
[[ -z "$output" && ! -s "$PIN_GATE_CALLS" ]] || fail 'quick-land invoked the engine artifact gate for product config'
reset_fixture

printf 'x\n' > engine/other.sh
git add -A
[[ -z "$(quick_land_refusal 1 "$pa")" ]] || fail 'an engine file outside the override table was refused'
mkdir -p .github/workflows
: > .github/workflows/engine-tests.yml
[[ "$(quick_land_refusal 1 "$pa")" == 'engine code engine/other.sh cannot go direct to main: open a PR and land it with bash tools/merge-pr.sh <pr>' ]] || fail 'engine code went direct to main in the engine repository'
reset_fixture
printf 'x\n' >> engine/prompts/fixture.md
git add -A
mkdir -p .github/workflows
: > .github/workflows/engine-tests.yml
[[ -z "$(quick_land_refusal 0)" ]] || fail 'a prompt edit was refused in the engine repository'
reset_fixture

git rm -q engine/old.test.sh
[[ "$(quick_land_refusal 1 "$pa")" == 'deletes or renames away test suite: engine/old.test.sh' ]] || fail 'a deleted suite was accepted'
reset_fixture

# End to end against the bare origin: the change lands on main with no PR.
origin_main() { git rev-parse origin/main; }
quick_land_output="$test_env_root/quick-land.out"
land() { # <expected rc> <quick-land args...>; leaves origin/main at what the run did
  local want="$1" got=0
  shift
  git fetch -q origin main
  git switch -q --detach origin/main
  quick_land_main "$@" >"$quick_land_output" 2>&1 || got=$?
  [[ "$got" == "$want" ]] || fail "quick_land_main $* returned $got, wanted $want: $(cat "$quick_land_output")"
  git fetch -q origin main
}

before="$(origin_main)"
printf 'x' >> "$repo/engine/prompts/fixture.md"
land 1 --test 'true' --prior-art "$pa" 'over-budget prompt'
[[ "$(origin_main)" == "$before" ]] || fail 'an over-budget prompt landed on main'
[[ "$(cat "$quick_land_output")" == *'engine/prompts/fixture.md is 5 bytes, budget 4 bytes'* ]] \
  || fail "quick-land refusal omitted prompt size and budget: $(cat "$quick_land_output")"
reset_fixture

before="$(origin_main)"
printf 'echo hi\n' > run.sh
land 0 --test 'true' --test 'echo second' --prior-art 'https://trunkbaseddevelopment.com/' 'code lands'
[[ "$(origin_main)" != "$before" && "$(git show origin/main:run.sh)" == 'echo hi' ]] || fail 'a green --test did not land the change'
[[ "$(git rev-parse HEAD)" == "$(origin_main)" && -z "$(git symbolic-ref -q HEAD || true)" ]] || fail 'clone is not on detached origin/main after landing'
[[ "$(git log -1 --format=%b origin/main)" == $'## prior-art\nhttps://trunkbaseddevelopment.com/' ]] || fail 'prior-art did not reach the commit message'
[[ "$(cat "$(git rev-parse --git-common-dir)/zf-test-receipts/$(origin_main)")" == $'0\ttrue\n0\techo second' ]] || fail 'receipts were not recorded at the landed HEAD'

before="$(origin_main)"
printf 'echo red\n' > run.sh
land 1 --test 'false' --test 'touch ran-second' --prior-art "$pa" 'red test'
[[ "$(origin_main)" == "$before" ]] || fail 'a red --test landed the change'
[[ ! -e ran-second ]] || fail 'a test ran after a red one'
git branch --list 'quick/*' | grep -q . || fail 'the red run did not keep its branch'
[[ "$(cat "$(git rev-parse --git-common-dir)/zf-test-receipts/$(git rev-parse HEAD)")" == $'1\tfalse' ]] || fail 'the red rc was not recorded'
reset_fixture

printf 'echo no test\n' > run.sh
land 1 --prior-art "$pa" 'no test'
[[ "$(origin_main)" == "$before" ]] || fail 'code without --test landed'
reset_fixture

printf 'echo no prior art\n' > run.sh
land 1 --test 'true' 'no prior art'
[[ "$(origin_main)" == "$before" ]] || fail 'code without --prior-art landed'
reset_fixture

printf '%s/%s/%s/\n' '/home' 'someone' 'project' > doc.md
land 1 'home path'
[[ "$(origin_main)" == "$before" ]] || fail 'a home path reached main'
[[ "$(cat "$quick_land_output")" == *'doc.md:1'* ]] || fail 'the local text guard did not name the home path location'
reset_fixture

denied_term='fixture-private-code'
mkdir -p "$test_env_root/private-config/zenoforge"
printf '%s\n' "$denied_term" > "$test_env_root/private-config/zenoforge/public-text-denylist"
printf '%s\n' "$denied_term" > run.sh
XDG_CONFIG_HOME="$test_env_root/private-config" land 1 --test 'true' --prior-art "$pa" 'local denylist'
[[ "$(origin_main)" == "$before" ]] || fail 'a local denylisted term reached main'
[[ "$(cat "$quick_land_output")" == *'run.sh:1'* ]] || fail 'the local denylist did not name the file and line'
[[ "$(cat "$quick_land_output")" != *"$denied_term"* ]] || fail 'the local denylisted term was printed'
reset_fixture

printf 'x\n' > engine/other.sh
STUB_RULE_RC=1 land 1 --test 'true' --prior-art "$pa" 'rule lane'
[[ "$(origin_main)" == "$before" ]] || fail 'a rule-lane refusal landed'
reset_fixture

printf 'x\n' > tools/big.sh
STUB_SIZE_FAIL=1 land 1 --test 'true' --prior-art "$pa" 'size'
[[ "$(origin_main)" == "$before" ]] || fail 'a size-ratchet refusal landed'
reset_fixture

printf 'echo suppression\n' > engine/suppression.sh
STUB_SUPPRESSION_FAIL=1 land 1 --test 'true' --prior-art "$pa" 'suppression growth'
[[ "$(origin_main)" == "$before" ]] || fail 'a suppression-ratchet refusal landed'
[[ "$(cat "$quick_land_output")" == *'suppression-ratchet: FAIL engine/a.sh:1 @ts-ignore'* ]] || fail "a suppression-ratchet FAIL was not named: $(cat "$quick_land_output")"
reset_fixture

printf 'unwrapped\n' > engine/unwrapped.sh
STUB_GH_TRANSPORT_FAIL=1 land 1 --test 'true' --prior-art "$pa" 'gh transport'
[[ "$(origin_main)" == "$before" ]] || fail 'a gh-transport-ratchet refusal landed'
[[ "$(cat "$quick_land_output")" == *'gh-transport-ratchet: FAIL engine/unwrapped.sh calls gh without the engine transport wrapper.'* ]] || fail "a gh-transport-ratchet refusal was not named: $(cat "$quick_land_output")"
reset_fixture

printf '# shortcut: another fixture limit\n' >> engine/ratcheted.sh
land 1 --test 'true' --prior-art "$pa" 'shortcut growth'
[[ "$(origin_main)" == "$before" ]] || fail 'a shortcut-ratchet refusal landed'
[[ "$(cat "$quick_land_output")" == *'shortcut-ratchet: REFUSAL found="engine/ratcheted.sh has 2 shortcut comments'*'alternative="'*'documented_in=docs/enforced-rules.md'* ]] || fail "a shortcut-ratchet refusal lacked its finding, alternative or documentation: $(cat "$quick_land_output")"
reset_fixture
drop_quick_branches

printf '# no shortcut remains\n' > engine/ratcheted.sh
land 1 --test 'true' --prior-art "$pa" 'shortcut paid down'
[[ "$(origin_main)" == "$before" ]] || fail 'a last-shortcut note landed without tightening'
[[ "$(cat "$quick_land_output")" == *'shortcut-ratchet: NOTE engine/ratcheted.sh has no shortcut comments left'*'run bash tools/shortcut-ratchet.sh --tighten'* ]] || fail "a last-shortcut refusal did not name --tighten: $(cat "$quick_land_output")"
git reset -q --soft origin/main
bash tools/shortcut-ratchet.sh --tighten >/dev/null
git add -A
git switch -q --detach origin/main
drop_quick_branches
quick_land_main --test 'true' --prior-art "$pa" 'shortcut tightened' >"$quick_land_output" 2>&1 || fail "quick_land_main did not land after tightening: $(cat "$quick_land_output")"
git fetch -q origin main
[[ "$(origin_main)" != "$before" && "$(git show origin/main:engine/ratcheted.sh)" == '# no shortcut remains' ]] || fail 'tightening and recommitting did not land the shortcut removal'
! git show origin/main:tools/shortcut-baseline.txt | grep -q $'\tengine/ratcheted.sh$' || fail 'the tightened baseline kept the empty row'
before="$(origin_main)"
reset_fixture

printf 'echo no bootstrap\n' > engine/new.test.sh
land 1 --test 'true' --prior-art "$pa" 'test file without the bootstrap'
[[ "$(origin_main)" == "$before" ]] || fail 'a test file without the bootstrap landed'
reset_fixture

printf 'doc\n' >> doc.md
land 0 'doc lands'
[[ "$(origin_main)" != "$before" ]] || fail 'a Markdown change without --test did not land'

# Main moves while the suites run: a commit on another file is replayed under the change; a commit on the same file refuses.
git clone -q "$test_env_root/quick-land-origin.git" "$test_env_root/mover"
git -C "$test_env_root/mover" config user.name 'Mover'; git -C "$test_env_root/mover" config user.email mover@example.invalid
printf 'cd "%s" && git pull -q origin main && echo moved >> "$1" && git add -A && git commit -qm "move $1" && git push -q origin HEAD:main\n' "$test_env_root/mover" > "$test_env_root/move-main.sh"
printf 'echo replay\n' > run.sh
land 0 --test "bash $test_env_root/move-main.sh elsewhere.md" --prior-art "$pa" 'lands after main moved on another file'
[[ "$(git show origin/main:run.sh)" == 'echo replay' && "$(git show origin/main:elsewhere.md)" == 'moved' ]] || fail 'main moved on another file: the change did not land on top of it'
[[ "$(git log -1 --format=%s origin/main)" == 'lands after main moved on another file' && "$(git log -1 --format=%s origin/main~1)" == 'move elsewhere.md' ]] || fail 'the replayed change is not one commit on top of the moved main'
before="$(origin_main)"
printf 'echo clash\n' > run.sh
land 1 --test "bash $test_env_root/move-main.sh run.sh" --prior-art "$pa" 'same file moved'
[[ "$(git log -1 --format=%s origin/main)" == 'move run.sh' ]] || fail 'main moved on the same file: the change landed anyway'
git branch --list 'quick/*' | grep -q . || fail 'the refused replay did not keep its branch'
reset_fixture
# A suite this land ran changed on main: that suite runs again on the replayed tree; red refuses, green lands.
printf 'echo stale suite\n' > run.sh
land 1 --test "bash $test_env_root/move-main.sh engine/old.test.sh" --test 'bash engine/old.test.sh' --prior-art "$pa" 'ran suite moved'
[[ "$(git log -1 --format=%s origin/main)" == 'move engine/old.test.sh' ]] || fail 'main moved a suite red: the change landed without a green rerun'
reset_fixture
printf 'cd "%s" && git pull -q origin main && echo "# moved" >> engine/ok.test.sh && git add -A && git commit -qm "comment engine/ok.test.sh" && git push -q origin HEAD:main\n' "$test_env_root/mover" > "$test_env_root/comment-main.sh"
printf 'echo rerun suite\n' > run.sh
land 0 --test "bash $test_env_root/comment-main.sh" --test 'bash engine/ok.test.sh' --prior-art "$pa" 'ran suite moved green'
[[ "$(git log -1 --format=%s origin/main)" == 'ran suite moved green' && "$(git log -1 --format=%s origin/main~1)" == 'comment engine/ok.test.sh' ]] \
  || fail 'main moved a suite this land ran and the rerun was green: the change did not land on top'
[[ "$(cut -f2 "$(git rev-parse --git-common-dir)/zf-test-receipts/$(origin_main)" | tail -1)" == 'bash engine/ok.test.sh' ]] || fail 'the moved suite did not run again at the replayed head'
reset_fixture

: > "$PIN_GATE_CALLS"
printf 'engine replay\n' > engine/runtime.sh
land 0 --test "bash $test_env_root/move-main.sh unrelated.md" --prior-art "$pa" 'gates replayed engine head'
[[ "$(awk '$1 == "build" { print $3 }' "$PIN_GATE_CALLS" | sort -u | wc -l)" == 2 ]] \
  || fail 'quick-land did not rerun the engine artifact gate for the replayed head'
[[ "$(wc -l < "$PIN_GATE_CALLS")" == 6 ]] || fail 'quick-land did not build, check, and preflight both engine candidate SHAs'
reset_fixture

push_attempts="$test_env_root/push-attempts"
cat > "$test_env_root/quick-land-origin.git/hooks/pre-receive" <<HOOK
#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' 'fixture hook rejected this push' >&2
printf '%s\\n' attempt >> '$push_attempts'
exit 1
HOOK
chmod +x "$test_env_root/quick-land-origin.git/hooks/pre-receive"
printf 'echo hook refusal\n' > run.sh
land 1 --test 'true' --prior-art "$pa" 'hook refusal'
hook_output="$(cat "$quick_land_output")"
[[ "$(wc -l < "$push_attempts")" == 1 && "$hook_output" == *'fixture hook rejected this push'* && "$hook_output" != *'main moved'* ]] \
  || fail "quick-land did not report one hook refusal accurately: attempts=$(wc -l < "$push_attempts") output=$hook_output"
reset_fixture

echo 'quick-land.test.sh: PASS'
