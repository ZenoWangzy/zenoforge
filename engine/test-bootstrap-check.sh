#!/usr/bin/env bash
# Every agent test suite opens with `set -euo pipefail` and then sources test-env.sh,
# skipping comments and blank lines. Shared by check-rulings and the commit preflight:
# hand agents run only --mode commit, so suites without the bootstrap reached CI twice
# on 2026-10-06 (PR 2654, PR 2660).
set -euo pipefail
(($#)) || exit 0
if ! awk '
  function is_single_err_trap(line,    i) {
    if (substr(line, 1, 5) != "trap " || substr(line, 6, 1) != single_quote) return 0
    for (i=7; i<=length(line); i++) {
      if (substr(line, i, 1) == single_quote) return substr(line, i + 1) == " ERR"
    }
    return 0
  }
  BEGIN { single_quote=sprintf("%c", 39) }
  FNR == 1 {
    if (NR > 1 && count < 2) { printf "invalid test bootstrap: %s\n", previous > "/dev/stderr"; bad=1 }
    previous=FILENAME
    count=0
    errtrace=0
    errtrap=0
  }
  count >= 2 { next }
  /^[[:space:]]*(#|$)/ { next }
  {
    if (count == 0) {
      if ($0 != "set -euo pipefail") {
        printf "invalid test bootstrap: %s\n", FILENAME > "/dev/stderr"; bad=1; count=2
      } else count=1
    } else if ($0 ~ /^source .*test-env\.sh/) {
      if (errtrace != errtrap) { printf "invalid test bootstrap: %s\n", FILENAME > "/dev/stderr"; bad=1 }
      count=2
    } else if (count == 1 && $0 == "set -E" && !errtrace && !errtrap) {
      errtrace=1
    } else if (count == 1 && errtrace && !errtrap && is_single_err_trap($0)) {
      errtrap=1
    } else {
      printf "invalid test bootstrap: %s\n", FILENAME > "/dev/stderr"; bad=1; count=2
    }
  }
  END {
    if (NR > 0 && count < 2) { printf "invalid test bootstrap: %s\n", previous > "/dev/stderr"; bad=1 }
    exit bad
  }
' "$@"; then
  echo 'ERROR check-rulings: test suite must start with set -euo pipefail and source test-env.sh' >&2
  exit 2
fi
