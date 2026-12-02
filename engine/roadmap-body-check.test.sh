#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

test_tmp="$test_env_root/roadmap-body-check-test"
mkdir -p "$test_tmp"
trap 'rm -rf -- "$test_env_root"' EXIT

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$actual" != "$expected" ]]; then
    printf 'not ok - %s\nexpected: %s\nactual:   %s\n' "$name" "$expected" "$actual" >&2
    exit 1
  fi
}

assert_contains() {
  local name="$1" needle="$2" file="$3"
  if ! grep -Fq -- "$needle" "$file"; then
    printf 'not ok - %s\nmissing: %s\n' "$name" "$needle" >&2
    exit 1
  fi
}

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/roadmap-body-check.sh"

config_file="$test_tmp/night.json"
hook_log="$test_tmp/hook.log"
cat > "$test_tmp/body-check.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$HOOK_LOG"
SH
chmod +x "$test_tmp/body-check.sh"
printf '{"roadmap":{"body_check_command":"%s"}}\n' "$test_tmp/body-check.sh" > "$config_file"
export HOOK_LOG="$hook_log"

zf_config_file() {
  printf '%s\n' "$config_file"
}

write_body() {
  local name="$1"
  cat > "$test_tmp/$name.md"
}

run_check() {
  local name="$1" label_args="$2" rc
  local -a labels
  shift 2
  read -r -a labels <<< "$label_args"
  write_body "$name"
  if roadmap_body_check_refuse "$test_tmp/$name.md" "${labels[@]}" 2> "$test_tmp/$name.stderr"; then
    rc=0
  else
    rc=$?
  fi
  printf '%s\n' "$rc" > "$test_tmp/$name.rc"
}

run_check missing-what 'ready-for-agent' <<'BODY'
## Paths
- engine/roadmap-body-check.sh
## Acceptance criteria
- [ ] The body is checked
BODY
assert_eq 'missing What to build is refused' 1 "$(cat "$test_tmp/missing-what.rc")"
assert_contains 'missing What to build has a named reason' 'missing required section: ## What to build' "$test_tmp/missing-what.stderr"

run_check missing-paths 'ready-for-agent' <<'BODY'
## What to build
Implement the feature.
## Acceptance criteria
- [ ] The body is checked
BODY
assert_eq 'missing Paths is refused' 1 "$(cat "$test_tmp/missing-paths.rc")"
assert_contains 'missing Paths has a named reason' 'missing required section: ## Paths' "$test_tmp/missing-paths.stderr"

run_check missing-acceptance 'ready-for-agent' <<'BODY'
## What to build
Implement the feature.
## Paths
- engine/roadmap-body-check.sh
BODY
assert_eq 'missing Acceptance criteria is refused' 1 "$(cat "$test_tmp/missing-acceptance.rc")"
assert_contains 'missing Acceptance criteria has a named reason' 'missing required section: ## Acceptance criteria' "$test_tmp/missing-acceptance.stderr"

run_check empty-path 'ready-for-agent' <<'BODY'
## What to build
Implement the feature.
## Paths

## Acceptance criteria
- [ ] The body is checked
BODY
assert_eq 'empty Paths is refused' 1 "$(cat "$test_tmp/empty-path.rc")"
assert_contains 'empty Paths has a named reason' 'missing repository-relative path in ## Paths' "$test_tmp/empty-path.stderr"

run_check no-checklist 'ready-for-agent' <<'BODY'
## What to build
Implement the feature.
## Paths
- engine/roadmap-body-check.sh
## Acceptance criteria
The body is checked by CI.
BODY
assert_eq 'missing checklist row is refused' 1 "$(cat "$test_tmp/no-checklist.rc")"
assert_contains 'missing checklist row has a named reason' 'missing checklist row in ## Acceptance criteria' "$test_tmp/no-checklist.stderr"

run_check unsafe-path 'ready-for-agent' <<'BODY'
## What to build
Implement the feature.
## Paths
- /tmp/secret.txt
## Acceptance criteria
- [ ] The body is checked
BODY
assert_eq 'non-relative path is refused' 1 "$(cat "$test_tmp/unsafe-path.rc")"
assert_contains 'non-relative path has a named reason' 'missing repository-relative path in ## Paths' "$test_tmp/unsafe-path.stderr"
assert_eq 'body content is not echoed on refusal' false "$(grep -Fq 'secret' "$test_tmp/unsafe-path.stderr" && echo true || echo false)"

: > "$hook_log"
run_check valid 'ready-for-agent' <<'BODY'
## What to build
Implement the feature.
## Paths
- `engine/roadmap-body-check.sh`
## Acceptance criteria
- [ ] The body is checked
BODY
assert_eq 'valid body passes baseline and target hook' 0 "$(cat "$test_tmp/valid.rc")"
assert_eq 'target hook receives valid body file' "$test_tmp/valid.md" "$(cat "$hook_log")"

for label in bug hotfix engine pipeline-system; do
  : > "$hook_log"
  run_check "exempt-$label" "ready-for-agent $label" <<'BODY'
Incident body without feature sections.
BODY
  assert_eq "$label exemption passes" 0 "$(cat "$test_tmp/exempt-$label.rc")"
  assert_eq "$label exemption skips target hook" 0 "$(wc -l < "$hook_log")"
done

printf 'roadmap-body-check.test.sh: PASS\n'
