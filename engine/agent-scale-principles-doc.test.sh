#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
doc="$repo/docs/design/AGENT-SCALE-PRINCIPLES.md"
fail() { printf 'agent-scale-principles-doc.test.sh: %s\n' "$*" >&2; exit 1; }

[[ -f "$doc" ]] || fail "missing $doc"
for heading in '^## Summary$' '^## Principles$' '^## Checklist' '^## Cases$' '^## How to add a case$'; do
  grep -qE "$heading" "$doc" || fail "missing section matching $heading"
done
[[ "$(grep -cE '^#### [0-9]+\. ' "$doc")" == 16 ]] || fail "expected 16 principles"
[[ "$(grep -cE '^[0-9]+\. ' "$doc")" == 11 ]] || fail "expected 11 checklist questions"
[[ "$(grep -cE '^\| 2026-11-12 ' "$doc")" == 5 ]] || fail "expected 5 audit rows in the case table"
clone_case="$(grep -F '| 2026-11-12 | The clone pool only grows:' "$doc")"
[[ "$clone_case" == *'ensure_clone_impl'* && "$clone_case" == *'cleanup_stale_clones'* && "$clone_case" == *'seven days'* ]] || fail 'clone-pool case lacks its creator and cleanup rule'

pointers="$(grep -c 'docs/design/AGENT-SCALE-PRINCIPLES.md' "$repo/AGENTS.md" || true)"
[[ "$pointers" == 1 ]] || fail "AGENTS.md must hold exactly one pointer line, found $pointers"

home_path_prefix="$(printf '%s/%s/' '' home)"
private_path_pattern="(^|[^[:alnum:]_.-])(${home_path_prefix}[^[:space:]]+|~/[^[:space:]]+)"
home_path_example="$(printf '%s/%s/%s/%s' '' home user repository)"
private_repo_path_example="$(printf '%s/%s' '~' private-repository)"
[[ "$home_path_example" =~ $private_path_pattern ]] || fail 'path check misses a generic absolute-home example'
[[ "$private_repo_path_example" =~ $private_path_pattern ]] || fail 'path check misses a generic private-repository example'

leaks="$(grep -nE "$private_path_pattern" "$doc" || true)"
[[ -z "$leaks" ]] || fail "private path in the public doc:"$'\n'"$leaks"

echo 'agent-scale-principles-doc.test.sh: all assertions passed'
