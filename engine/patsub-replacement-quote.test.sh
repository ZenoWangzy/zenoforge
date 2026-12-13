#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fail() { printf 'patsub-replacement-quote.test.sh: %s\n' "$*" >&2; exit 1; }
pattern='\$\{[A-Za-z_][A-Za-z0-9_]*//?[^}]*/\$[A-Za-z_{]'
printf '%s\n' 'f="${f//__X__/$v}"' | grep -qE "$pattern" || fail 'scanner misses an unquoted replacement'
if printf '%s\n' 'f="${f//__X__/"$v"}"' | grep -qE "$pattern"; then fail 'scanner flags a quoted replacement'; fi
v='a\s & b'; f='(__X__)'
[[ "${f//__X__/"$v"}" == '(a\s & b)' ]] || fail 'a quoted replacement changed the value'
hits="$(git -C "$root" grep -n -E "$pattern" -- engine tools ':!*.test.sh' ':!*.mjs' ':!*.py' ':!*.md' ':!*.json' || true)"
[[ -z "$hits" ]] || fail "unquoted replacement in \${var//pattern/\$value}; write \${var//pattern/\"\$value\"}:
$hits"
echo 'patsub-replacement-quote.test.sh: PASS'
