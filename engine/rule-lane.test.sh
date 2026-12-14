#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
rule_lane="$script_dir/rule-lane.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/rule-lane-test.XXXXXX")"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT
repo="$tmp/repo"
log="$tmp/rule-lane.log"

fail() {
  printf 'rule-lane.test.sh: %s\n' "$*" >&2
  exit 1
}

git init -q "$repo"
git -C "$repo" config user.name 'rule-lane fixture'
git -C "$repo" config user.email 'rule-lane@example.invalid'
mkdir -p "$repo/engine/state"
cat > "$repo/engine/state/rule-files.json" <<'JSON'
{
  "schema": "zf-rule-files/v1",
  "files": {
    "engine/state/rule-files.json": "manifest",
    "engine/state/rulings.json": "rulings"
  }
}
JSON
printf '{"rulings":[]}\n' > "$repo/engine/state/rulings.json"
git -C "$repo" add engine/state
git -C "$repo" commit -q -m 'fixture: seed rule manifest'
base="$(git -C "$repo" rev-parse HEAD)"

new_rulings_head() {
  local contents="$1"
  git -C "$repo" reset --hard -q "$base"
  printf '%s\n' "$contents" > "$repo/engine/state/rulings.json"
  git -C "$repo" add engine/state/rulings.json
  git -C "$repo" commit -q -m 'fixture: change rulings'
  git -C "$repo" rev-parse HEAD
}

# Units remain unable to change control rules.
head="$(new_rulings_head '{"rulings":["unit"]}')"
if (cd -- "$repo" && ZF_AGENT_NAME=unit ZF_PACK_REL=engine bash "$rule_lane" "$base" "$head") > "$log" 2>&1; then
  fail 'unit change to a rule file was accepted'
else
  status=$?
fi
[[ "$status" == 1 ]] || fail "unit rejection exited $status instead of 1"
grep -Fq 'rule-lane: decision=unit-reject refused=rule-files actor=unit touched=1 files=engine/state/rulings.json' "$log" \
  || fail 'unit rejection did not retain its authority-boundary decision'

# Supervisors can land valid rule JSON without a Rule-Replay trailer.
head="$(new_rulings_head '{"rulings":["supervisor"]}')"
if (cd -- "$repo" && ZF_AGENT_NAME=supervisor ZF_PACK_REL=engine bash "$rule_lane" "$base" "$head") > "$log" 2>&1; then
  status=0
else
  status=$?
fi
[[ "$status" == 0 ]] || { cat "$log" >&2; fail "valid supervisor rule edit exited $status"; }
grep -Fq 'rule-lane: decision=rule-lane actor=supervisor touched=1 check=syntax' "$log" \
  || fail 'supervisor syntax-only decision line missing'

# Invalid rule JSON is still rejected at the candidate head.
head="$(new_rulings_head '{ invalid json')"
if (cd -- "$repo" && ZF_AGENT_NAME=supervisor ZF_PACK_REL=engine bash "$rule_lane" "$base" "$head") > "$log" 2>&1; then
  fail 'invalid supervisor rule JSON was accepted'
else
  status=$?
fi
[[ "$status" == 1 ]] || fail "invalid JSON rejection exited $status instead of 1"
grep -Fq 'rule-lane: decision=rule-reject refused=syntax path=engine/state/rulings.json' "$log" \
  || fail 'invalid JSON rejection did not identify the syntax failure'

# The copied manifest keeps legacy paths but protects target-config copies too.
git -C "$repo" reset --hard -q "$base"
mkdir -p "$repo/.zenoforge/state"
cp "$repo/engine/state/rule-files.json" "$repo/.zenoforge/state/rule-files.json"
cp "$repo/engine/state/rulings.json" "$repo/.zenoforge/state/rulings.json"
git -C "$repo" add .zenoforge
git -C "$repo" commit -q -m 'fixture: add target config overrides'
config_base="$(git -C "$repo" rev-parse HEAD)"
printf '{"rulings":["config-unit"]}\n' > "$repo/.zenoforge/state/rulings.json"
git -C "$repo" add .zenoforge/state/rulings.json
git -C "$repo" commit -q -m 'fixture: change target config ruling'
config_head="$(git -C "$repo" rev-parse HEAD)"
if (cd -- "$repo" && ZF_AGENT_NAME=unit ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$script_dir" \
  bash "$rule_lane" "$config_base" "$config_head") > "$log" 2>&1; then
  fail 'unit change to a target-config rule file was accepted'
else
  status=$?
fi
[[ "$status" == 1 ]] || fail "target-config rule rejection exited $status instead of 1"
grep -Fq 'rule-lane: decision=unit-reject refused=rule-files actor=unit touched=1 files=.zenoforge/state/rulings.json' "$log" \
  || fail 'legacy manifest path was not mapped to the target-config copy'

git -C "$repo" reset --hard -q "$base"
git -C "$repo" clean -fdq
mkdir -p "$repo/.zenoforge/state"
cat > "$repo/.zenoforge/state/rule-files.json" <<'JSON'
{
  "schema": "zf-rule-files/v1",
  "files": {
    ".zenoforge/state/rule-files.json": "target manifest"
  }
}
JSON
git -C "$repo" add .zenoforge/state/rule-files.json
git -C "$repo" commit -q -m 'fixture: target manifest overrides engine defaults'
override_base="$(git -C "$repo" rev-parse HEAD)"

assert_override_rejects() {
  local path="$1" contents="$2" head status
  git -C "$repo" reset --hard -q "$override_base"
  git -C "$repo" clean -fdq
  mkdir -p "$(dirname -- "$repo/$path")"
  printf '%s\n' "$contents" > "$repo/$path"
  git -C "$repo" add "$path"
  git -C "$repo" commit -q -m 'fixture: change a judging input'
  head="$(git -C "$repo" rev-parse HEAD)"
  git -C "$repo" checkout --detach -q "$override_base"
  if (cd -- "$repo" && ZF_AGENT_NAME=unit:agent/issue-probe ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$script_dir" \
    ZF_CONFIG_ROOT="$repo/.zenoforge" bash "$rule_lane" "$override_base" "$head") > "$log" 2>&1; then
    fail "target-manifest unit change to $path was accepted"
  else
    status=$?
  fi
  [[ "$status" == 1 ]] || fail "target-manifest rejection for $path exited $status instead of 1"
  grep -Fq "rule-lane: decision=unit-reject refused=rule-files actor=unit:agent/issue-probe touched=1 files=$path" "$log" \
    || fail "target-manifest rejection did not identify $path"
  sed -n '1p' "$log"
}

assert_override_rejects .zenoforge/prompts/review-contract.md 'Review contract'
assert_override_rejects .zenoforge/state/risk-paths.json '{"rules":[]}'
assert_override_rejects .zenoforge/eval/cases/triage.json '{"case":"unit"}'

git -C "$repo" reset --hard -q "$base"
git -C "$repo" clean -fdq
git -C "$repo" remote add origin https://example.invalid/zenoforge.git
git -C "$repo" remote add pin-source https://example.invalid/fixture-target.git
mkdir -p "$repo/.zenoforge/state"
cat > "$repo/.zenoforge/state/rule-files.json" <<'JSON'
{
  "schema": "fixture-target-rule-files/v1",
  "files": {
    ".zenoforge/state/target-rule.json": "target rule"
  }
}
JSON
printf '{"rule":"base"}\n' > "$repo/.zenoforge/state/target-rule.json"
git -C "$repo" add .zenoforge
git -C "$repo" commit -q -m 'fixture: fixture-target target rule manifest'
target_base="$(git -C "$repo" rev-parse HEAD)"
printf '{"rule":"edited"}\n' > "$repo/.zenoforge/state/target-rule.json"
git -C "$repo" add .zenoforge/state/target-rule.json
git -C "$repo" commit -q -m 'fixture: change a fixture-target target rule'
target_head="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout --detach -q "$target_base"
unselected_factory_home="$tmp/unselected-factory-home"
mkdir -p "$unselected_factory_home"
printf '{"schema_version":1,"factories":[]}\n' > "$unselected_factory_home/factories.json"
if (cd -- "$repo" && env -u ZF_REPO -u ZF_GH_REPO AGENT_HOME="$unselected_factory_home" \
  ZF_AGENT_NAME=unit:agent/issue-probe ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$script_dir" \
  ZF_CONFIG_ROOT="$repo/.zenoforge" bash "$rule_lane" "$target_base" "$target_head") > "$log" 2>&1; then
  fail 'unit change to a target-rule file was accepted'
else
  status=$?
fi
[[ "$status" == 1 ]] || fail "target-rule rejection exited $status instead of 1"
grep -Fq 'rule-lane: decision=unit-reject refused=rule-files actor=unit:agent/issue-probe touched=1 files=.zenoforge/state/target-rule.json' "$log" \
  || fail 'target manifest did not protect its rule file'

git -C "$repo" reset --hard -q "$base"
git -C "$repo" clean -fdq
mkdir -p "$repo/.zenoforge/state"
cat > "$repo/.zenoforge/state/rule-files.json" <<'JSON'
{
  "schema": "zf-rule-files/v1",
  "files": {
    ".zenoforge/state/rule-files.json": "target manifest",
    ".zenoforge/state/target-rule.json": "target rule"
  }
}
JSON
printf '{"rule":"base"}\n' > "$repo/.zenoforge/state/target-rule.json"
git -C "$repo" add .zenoforge
git -C "$repo" commit -q -m 'fixture: target manifest protects a target rule'
union_base="$(git -C "$repo" rev-parse HEAD)"
cat > "$repo/.zenoforge/state/rule-files.json" <<'JSON'
{
  "schema": "zf-rule-files/v1",
  "files": {
    ".zenoforge/state/rule-files.json": "target manifest"
  }
}
JSON
printf '{"rule":"edited"}\n' > "$repo/.zenoforge/state/target-rule.json"
git -C "$repo" add .zenoforge/state/rule-files.json .zenoforge/state/target-rule.json
git -C "$repo" commit -q -m 'fixture: remove and edit a target rule'
union_head="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout --detach -q "$union_base"
if (cd -- "$repo" && ZF_AGENT_NAME=unit:agent/issue-probe ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$script_dir" \
  ZF_CONFIG_ROOT="$repo/.zenoforge" bash "$rule_lane" "$union_base" "$union_head") > "$log" 2>&1; then
  fail 'removing a target manifest entry and editing its file was accepted'
else
  status=$?
fi
[[ "$status" == 1 ]] || fail "manifest-entry removal rejection exited $status instead of 1"
grep -Fq 'rule-lane: decision=unit-reject refused=rule-files actor=unit:agent/issue-probe touched=2' "$log" \
  || { cat "$log" >&2; fail 'base and head manifest paths were not both protected'; }
grep -Fq '.zenoforge/state/rule-files.json' "$log" || fail 'target manifest change was not protected'
grep -Fq '.zenoforge/state/target-rule.json' "$log" || fail 'removed target manifest entry was not protected from the base'

test_rule_lane_uses_configured_target_repository_with_origin_git() {
  local factory_state="$tmp/factory-state" factory_config="$tmp/factories.json" configured_base configured_head status
  mkdir -p "$factory_state"
  jq -n --arg state "$factory_state" \
    '{schema_version:1,factories:[{name:"vecta-fixture",target_repository:"ZenoWangzy/vecta",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"stable",state_root:$state,control_record:($state+"/PAUSE")}]}' \
    > "$factory_config"
  git -C "$repo" reset --hard -q "$base"
  git -C "$repo" clean -fdq
  git -C "$repo" remote remove pin-source
  git init --bare -q "$tmp/origin.git"
  git -C "$repo" remote set-url origin "$tmp/origin.git"
  mkdir -p "$repo/.zenoforge/state"
  cat > "$repo/.zenoforge/state/rule-files.json" <<'JSON'
{
  "schema": "vecta-rule-files/v1",
  "files": {
    ".zenoforge/state/rule-files.json": "target manifest",
    ".zenoforge/state/vecta-rule.json": "target rule"
  }
}
JSON
  printf '{"rule":"base"}\n' > "$repo/.zenoforge/state/vecta-rule.json"
  git -C "$repo" add .zenoforge
  git -C "$repo" commit -q -m 'fixture: configured VectA target manifest'
  configured_base="$(git -C "$repo" rev-parse HEAD)"
  printf '{"rule":"edited"}\n' > "$repo/.zenoforge/state/vecta-rule.json"
  git -C "$repo" add .zenoforge/state/vecta-rule.json
  git -C "$repo" commit -q -m 'fixture: edit VectA target rule'
  configured_head="$(git -C "$repo" rev-parse HEAD)"
  git -C "$repo" checkout --detach -q "$configured_base"
  if (cd -- "$repo" && ZF_AGENT_NAME=unit:agent/issue-probe ZF_FACTORY_NAME=vecta-fixture \
    ZF_FACTORY_CONFIG_FILE="$factory_config" ZF_HOST_ID=fixture-host ZF_REPO=ZenoWangzy/zenoforge \
    ZF_GH_REPO=ZenoWangzy/zenoforge ZF_REPO_DIR="$repo" ZF_ENGINE_DIR="$script_dir" \
    ZF_CONFIG_ROOT="$repo/.zenoforge" bash "$rule_lane" "$configured_base" "$configured_head") > "$log" 2>&1; then
    status=0
  else
    status=$?
  fi
  [[ "$status" == 1 ]] || { cat "$log" >&2; fail "configured target identity with origin.git exited $status instead of 1"; }
  grep -Fq 'rule-lane: decision=unit-reject refused=rule-files actor=unit:agent/issue-probe touched=1 files=.zenoforge/state/vecta-rule.json' "$log" \
    || { cat "$log" >&2; fail 'configured target identity with origin.git did not print the unit rejection decision'; }
}

test_rule_lane_uses_configured_target_repository_with_origin_git

# A vendored pack (ZF_PACK_REL) is protected under its prefix, a trailing-slash key covers a directory,
# and the rest of the scheduler stays open to units.
git -C "$repo" reset --hard -q "$base"
pack=.zenoforge/build/pack
mkdir -p "$repo/$pack/state" "$repo/$pack/supervisor/hooks" "$repo/$pack/mac-autopilot"
cat > "$repo/$pack/state/rule-files.json" <<'JSON'
{
  "schema": "zf-rule-files/v1",
  "files": {
    "engine/state/rule-files.json": "manifest",
    "engine/rule-lane.sh": "the check",
    "engine/supervisor/hooks/": "hooks directory"
  }
}
JSON
printf 'x\n' > "$repo/$pack/supervisor/hooks/gate.cjs"
printf 'x\n' > "$repo/$pack/mac-autopilot/scheduler.sh"
printf 'x\n' > "$repo/$pack/rule-lane.sh"
git -C "$repo" add .zenoforge
git -C "$repo" commit -q -m 'fixture: vendored pack'
pack_base="$(git -C "$repo" rev-parse HEAD)"
pack_run() { (cd -- "$repo" && ZF_AGENT_NAME=unit ZF_PACK_REL="$pack" bash "$rule_lane" "$pack_base" "$1") > "$log" 2>&1; }
for changed in supervisor/hooks/gate.cjs rule-lane.sh; do
  git -C "$repo" reset --hard -q "$pack_base"
  printf 'y\n' > "$repo/$pack/$changed"
  git -C "$repo" commit -q -am 'fixture: unit edit'
  if pack_run "$(git -C "$repo" rev-parse HEAD)"; then fail "unit edit to vendored $changed was accepted"; fi
  grep -Fq "decision=unit-reject refused=rule-files actor=unit touched=1 files=$pack/$changed" "$log" \
    || fail "vendored $changed rejection line missing"
done
git -C "$repo" reset --hard -q "$pack_base"
printf 'y\n' > "$repo/$pack/mac-autopilot/scheduler.sh"
git -C "$repo" commit -q -am 'fixture: unit scheduler edit'
pack_run "$(git -C "$repo" rev-parse HEAD)" || { cat "$log" >&2; fail 'unit scheduler edit was refused'; }

# The shipped manifest names the check, itself, and at least one file per protected area.
for key in .zenoforge/prompts/review-contract.md .zenoforge/state/risk-paths.json .zenoforge/eval/cases/ \
  engine/prompts/review-contract.md engine/state/risk-paths.json engine/eval/cases/; do
  jq -e --arg key "$key" '.mandatory | has($key)' "$script_dir/state/rule-files.json" >/dev/null \
    || fail "shipped rule-files.json does not protect $key"
done
for key in engine/rule-lane.sh engine/land-direct-main-policy.sh engine/rule-file-paths.sh engine/state/rule-files.json tools/merge-pr.sh engine/mac-autopilot/scheduler.d/merge-lane.sh \
  engine/mac-autopilot/scheduler.d/review-rules.sh engine/mac-autopilot/scheduler.d/evals-arbiter.sh tools/pin-vecta.sh \
  engine/supervisor/watch/ engine/deploy-culprit.sh engine/redact-secrets.sh; do
  jq -e --arg key "$key" '.files | has($key)' "$script_dir/state/rule-files.json" >/dev/null \
    || fail "shipped rule-files.json does not protect $key"
done

printf 'rule-lane tests passed\n'
