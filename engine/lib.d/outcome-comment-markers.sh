#!/usr/bin/env bash
outcome_merged_marker() {
  printf '<!-- zf-merged-outcome issue=%s pr=%s -->' "$1" "$2"
}

outcome_merged_marker_re() {
  printf '%s' '<!-- (zf|vecta)-merged-outcome issue='
}
