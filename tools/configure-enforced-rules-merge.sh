#!/usr/bin/env bash
set -euo pipefail
[[ $# == 1 ]] || { echo "usage: $0 REPOSITORY" >&2; exit 2; }
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || { echo "configure-enforced-rules-merge: not a Git working tree: $1" >&2; exit 1; }
driver="$script_dir/merge-enforced-rules.py"
[[ -f "$driver" ]] || { echo "configure-enforced-rules-merge: missing merge driver: $driver" >&2; exit 1; }
quoted_driver=${driver//\'/\'\\\'\'}
git -C "$repo" config --local merge.rule-rows.driver "python3 '$quoted_driver' %O %A %B"
