#!/usr/bin/env bash
set -euo pipefail
tools_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$tools_dir/merge-pr.sh"
[[ $# == 2 ]] || { printf 'usage: zf-pin-pr.sh <pr-number> <head-sha>\n' >&2; exit 2; }
merge_pr_pin_dry_ok "$1" "$2"
