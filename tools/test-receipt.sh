#!/usr/bin/env bash
set -uo pipefail

test_receipt_main() {
  local repo git_dir sha rc record_text output_file grep_rc
  local -a pipeline_status
  if [[ $# -eq 0 ]]; then
    printf 'usage: tools/test-receipt.sh <command...>\n' >&2
    return 2
  fi
  repo="$(git rev-parse --show-toplevel 2>/dev/null)" || {
    printf 'test-receipt: run inside a Git checkout\n' >&2
    return 2
  }
  git_dir="$(git -C "$repo" rev-parse --git-common-dir 2>/dev/null)" || {
    printf 'test-receipt: cannot read the Git common dir\n' >&2
    return 2
  }
  case "$git_dir" in
    /*) ;;
    *) git_dir="$repo/$git_dir" ;;
  esac
  sha="$(git -C "$repo" rev-parse HEAD 2>/dev/null)" || {
    printf 'test-receipt: cannot read HEAD\n' >&2
    return 2
  }
  if ! git -C "$repo" diff --quiet HEAD -- 2>/dev/null; then
    printf 'test-receipt: refused: tracked files differ from HEAD %.12s; commit them first (git status)\n' "$sha" >&2
    return 2
  fi
  output_file="$(mktemp)" || {
    printf 'test-receipt: cannot capture command output\n' >&2
    return 2
  }
  TEST_RECEIPT=1 "$@" 2>&1 | tee "$output_file"
  pipeline_status=("${PIPESTATUS[@]}")
  rc="${pipeline_status[0]}"
  if [[ "${pipeline_status[1]}" != 0 ]]; then
    rc=2
  elif [[ "$rc" == 0 ]]; then
    if grep -Eq '(^|[^[:alnum:]_])(SKIP|BLOCKED)([^[:alnum:]_]|$)' "$output_file"; then
      rc=2
    else
      grep_rc=$?
      [[ "$grep_rc" == 1 ]] || rc=2
    fi
  fi
  rm -- "$output_file" || rc=2
  record_text="${*//\\/\\\\}"
  record_text="${record_text//$'\n'/\\n}"
  record_text="${record_text//$'\r'/\\r}"
  record_text="${record_text//$'\t'/\\t}"
  if ! mkdir -p "$git_dir/zf-test-receipts" 2>/dev/null \
    || ! printf '%s\t%s\n' "$rc" "$record_text" >>"$git_dir/zf-test-receipts/$sha"; then
    printf 'test-receipt: cannot record a receipt under %s/zf-test-receipts\n' "$git_dir" >&2
    return 2
  fi
  return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  test_receipt_main "$@"
fi
