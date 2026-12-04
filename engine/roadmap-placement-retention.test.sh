#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
test_tmp="$TMPDIR/roadmap-placement-retention"
mkdir -p "$test_tmp" "$AGENT_HOME/night"

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$actual" != "$expected" ]]; then
    printf 'not ok - %s\nexpected: %s\nactual:   %s\n' "$name" "$expected" "$actual" >&2
    exit 1
  fi
}

source "$SCRIPT_DIR/lib.d/roadmap-placement.sh"

roadmap_tree_is_valid() {
  return 0
}

roadmap_flatten() {
  printf '%s\n' "$1"
}

guarded_write() {
  printf '%s\n' "$*" >> "$test_tmp/gh.log"
  return 99
}

write_record() {
  local number="$1" updated_at="$2" parent_status="${3:-complete}" milestone_status="${4:-complete}"
  jq -cn --argjson issue "$number" --argjson updated_at "$updated_at" \
    --arg parent_status "$parent_status" --arg milestone_status "$milestone_status" \
    '{issue:$issue,parent:{epic:99001,status:$parent_status},milestone:{name:"M1",status:$milestone_status},next_step:(if $parent_status == "pending" then "parent" else "" end),status:(if $parent_status == "pending" or $milestone_status == "pending" then "retry" else "complete" end),updated_at:$updated_at}' \
    > "$AGENT_HOME/night/roadmap-placement-$number.json"
}

now="$(date +%s)"
cutoff="$((now - 90 * 24 * 60 * 60))"
write_record 99010 "$((cutoff - 1))"
write_record 99011 "$((cutoff + 24 * 60 * 60))"
write_record 99012 "$((cutoff - 1))" pending complete
printf '%s\n' '{invalid json' > "$AGENT_HOME/night/roadmap-placement-99013.json"
write_record 99014 "$((cutoff - 1))"
ln -s "$test_tmp/missing.json" "$AGENT_HOME/night/roadmap-placement-99015.json"
exec {active_fd}>"$AGENT_HOME/night/roadmap-placement-99014.json.lock"
flock -x "$active_fd"

cat > "$test_tmp/tree.json" <<'JSON'
[{"number":99020,"depth":3,"state":"OPEN","labels":[],"children":[],"parent":99001,"theme_milestone":"M1","milestone":"M1"}]
JSON
: > "$test_tmp/gh.log"
roadmap_place_issue "$test_tmp/tree.json" 99020 '{"number":99020}'
write_record 99016 "$((cutoff - 1))"
roadmap_place_issue "$test_tmp/tree.json" 99020 '{"number":99020}'

assert_eq 'old completed receipt is removed' false \
  "$(test -e "$AGENT_HOME/night/roadmap-placement-99010.json" && echo true || echo false)"
assert_eq 'recent completed receipt is kept' true \
  "$(test -e "$AGENT_HOME/night/roadmap-placement-99011.json" && echo true || echo false)"
assert_eq 'pending retry receipt is kept' true \
  "$(test -e "$AGENT_HOME/night/roadmap-placement-99012.json" && echo true || echo false)"
assert_eq 'malformed receipt is kept' true \
  "$(test -e "$AGENT_HOME/night/roadmap-placement-99013.json" && echo true || echo false)"
assert_eq 'unreadable receipt is kept' true \
  "$(test -L "$AGENT_HOME/night/roadmap-placement-99015.json" && echo true || echo false)"
assert_eq 'actively locked receipt is kept' true \
  "$(test -e "$AGENT_HOME/night/roadmap-placement-99014.json" && echo true || echo false)"
assert_eq 'recent cleanup cadence skips a second full scan' true \
  "$(test -e "$AGENT_HOME/night/roadmap-placement-99016.json" && echo true || echo false)"
assert_eq 'reprocessing an existing placement creates no parent link' 0 \
  "$(grep -c . "$test_tmp/gh.log" || true)"
