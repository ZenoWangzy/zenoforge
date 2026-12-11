#!/usr/bin/env bash
set -euo pipefail

shfmt_directory="${1:?usage: install-shfmt.sh <destination-directory>}"
shfmt_binary="$shfmt_directory/shfmt"
mkdir -p "$shfmt_directory"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "$shfmt_binary" https://github.com/mvdan/sh/releases/download/v3.14.1/shfmt_v3.14.1_linux_amd64
printf '%s  %s\n' 76e77641faa025814b77f153b29796b8e6fa2fca03e0c76a691608b86c7ea7bf "$shfmt_binary" | sha256sum --check --status
chmod +x "$shfmt_binary"
printf '%s\n' "$shfmt_directory" >> "$GITHUB_PATH"
