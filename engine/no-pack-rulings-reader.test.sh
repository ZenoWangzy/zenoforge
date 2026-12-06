#!/usr/bin/env bash
# Guard (591): no engine or tools code reads the pack's rulings copy. The engine reads VectA's vendored
# state/rulings.json through the pin; a reader under any hidden agent home drifts silently.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
cd "$MODEL_POLICY_TEST_REPO" # ls-files must run in this repo, not the test cwd

pack_read='hidden agent-home pack|AGENT_HOME}\?/pack/|\$AGENT_HOME/pack/|"pack", "scripts"'
scan_pack_rulings_readers() {
  local fail=0 f hits
  while IFS= read -r f; do
    case "$f" in
      engine/no-pack-rulings-reader.test.sh) continue ;;
      *.test.*|*/test-*.sh|test-*.sh|*fixture*/*) continue ;;
      *.sh|*.mjs|*.js|*.cjs|*.py|*.ts) ;;
      *) continue ;;
    esac
    if hits=$(grep -n -e '\.[^/][^/]*/pack/' -e 'AGENT_HOME}\?/pack/' -e '\$AGENT_HOME/pack/' -e '"pack", "scripts"' -- "$f"); then
      printf 'FAIL %s reads the pack rulings copy (pattern: %s)\n%s\n' "$f" "$pack_read" "$hits" >&2
      fail=1
    fi
  done < <(git ls-files engine tools)

  (( fail )) && return 1
  echo 'no-pack-rulings-reader ok'
}

scan_pack_rulings_readers

fixture_repo="$test_env_root/no-pack-rulings-reader"
fixture_output="$fixture_repo/guard.log"
mkdir -p "$fixture_repo/engine" "$fixture_repo/tools/fixtures"
cat > "$fixture_repo/engine/pinned-state-reader.mjs" <<'EOF'
const RULINGS_PATH = zfConfigFile('state/rulings.json', REPO_ROOT);
EOF
cat > "$fixture_repo/engine/ignored.test.mjs" <<'EOF'
const rulingsFile = "$AGENT_HOME/pack/scripts/agent/state/rulings.json";
EOF
cat > "$fixture_repo/engine/test-ignored.sh" <<'EOF'
rulings_file="$AGENT_HOME/pack/scripts/agent/state/rulings.json"
EOF
cat > "$fixture_repo/tools/fixtures/ignored.mjs" <<'EOF'
const rulingsFile = "$AGENT_HOME/pack/scripts/agent/state/rulings.json";
EOF
git -C "$fixture_repo" init --quiet
git -C "$fixture_repo" add engine tools

run_fixture_guard() {
  (cd "$fixture_repo" && scan_pack_rulings_readers) > "$fixture_output" 2>&1
}

assert_fixture_guard() {
  local expected_status="$1" expected_output="$2" actual_status=0
  if run_fixture_guard; then actual_status=0; else actual_status=$?; fi
  if [[ "$actual_status" != "$expected_status" ]] || \
    { [[ -n "$expected_output" ]] && ! grep -Fq -- "$expected_output" "$fixture_output"; }; then
    cat "$fixture_output" >&2
    printf 'FAIL fixture guard status=%s expected=%s output=%s\n' \
      "$actual_status" "$expected_status" "$expected_output" >&2
    return 1
  fi
}

assert_fixture_guard 0 '' || exit 1
cat > "$fixture_repo/engine/hidden-home-reader.sh" <<'EOF'
rulings_file="~/.synthetic-agent-home/pack/scripts/agent/state/rulings.json"
EOF
git -C "$fixture_repo" add engine/hidden-home-reader.sh
assert_fixture_guard 1 'FAIL engine/hidden-home-reader.sh reads the pack rulings copy' || exit 1
git -C "$fixture_repo" update-index --force-remove -- engine/hidden-home-reader.sh
cat > "$fixture_repo/engine/generic-reader.sh" <<'EOF'
rulings_file="$AGENT_HOME/pack/scripts/agent/state/rulings.json"
EOF
git -C "$fixture_repo" add engine/generic-reader.sh
assert_fixture_guard 1 'FAIL engine/generic-reader.sh reads the pack rulings copy' || exit 1
git -C "$fixture_repo" update-index --force-remove -- engine/generic-reader.sh
cat > "$fixture_repo/tools/generic-reader.sh" <<'EOF'
rulings_file="$AGENT_HOME/pack/scripts/agent/state/rulings.json"
EOF
git -C "$fixture_repo" add tools/generic-reader.sh
assert_fixture_guard 1 'FAIL tools/generic-reader.sh reads the pack rulings copy' || exit 1
