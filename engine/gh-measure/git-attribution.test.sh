#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
test_root="$(mktemp -d)"
trap 'rm -rf -- "$test_root" "$test_env_root"' EXIT
mkdir -p "$test_root/bin"
cat > "$test_root/bin/git" <<'FAKE_GIT'
#!/usr/bin/env bash
[[ "${1:-}" == fetch ]] || exit 97
printf 'protocol=https\nhost=github.com\n\n' | gh auth git-credential get >/dev/null
FAKE_GIT
cat > "$test_root/real-gh" <<'FAKE_GH'
#!/usr/bin/env bash
[[ "$*" == 'auth git-credential get' ]] || exit 97
FAKE_GH
chmod +x "$test_root/bin/git" "$test_root/real-gh"
export ZF_GH_REAL="$test_root/real-gh" ZF_GH_MEASURE_FILE="$test_root/calls.tsv"
export PATH="$engine_dir/gh-measure/bin:$test_root/bin:$PATH"

git fetch origin
[[ "$(wc -l < "$ZF_GH_MEASURE_FILE" | tr -d ' ')" == 1 ]]
row="$(cat "$ZF_GH_MEASURE_FILE")"
[[ "$(cut -f4 <<< "$row")" == 'auth git-credential' ]]
[[ "$(cut -f11 <<< "$row")" == fetch ]]
echo 'git-attribution.test.sh: PASS'
