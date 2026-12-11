#!/usr/bin/env bash
set -euo pipefail
exec awk '
function doc_or_test(p) { return p ~ /^docs\// || p ~ /\.md$/ || p ~ /\.test\.(sh|mjs|py)$/ }
function fail(why) { print "runtime: " cur ": " why; bad = 1; exit 1 }
/^diff --git / {
  seen = 1; inhunk = 0; cur = substr($4, 3); a = substr($3, 3)
  if ($3 ~ /^"/ || NF != 4) { cur = $0; fail("unparsed path") }
  skip = doc_or_test(a) && doc_or_test(cur)
  kind = (cur ~ /\.(sh|bash|py|ya?ml)$/) ? "hash" : (cur ~ /\.(mjs|cjs|js|ts)$/) ? "slash" : ""
  if (!skip && a != cur) fail("rename")
  next
}
skip { next }
!inhunk && /^(old|new) mode / { fail("mode change") }
!inhunk && /^(Binary files|GIT binary patch)/ { fail("binary") }
/^@@ / { inhunk = 1; next }
inhunk && /^[+-]/ {
  body = substr($0, 2)
  if (body ~ /^[ \t]*$/) next
  if (kind == "hash" && body ~ /^[ \t]*#/ && body !~ /^#!/) next
  if (kind == "slash" && body ~ /^[ \t]*(\/\/|\/\*|\*($|[ \t\/]))/) next
  fail(kind == "" ? "code file type" : "code line changed")
}
END { if (bad) exit 1; if (!seen) { print "runtime: empty diff"; exit 1 } print "non-runtime" }
'
