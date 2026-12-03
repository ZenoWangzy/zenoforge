#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$root/engine/git-fetch-measure.sh"
t="$(mktemp -d)"
log="$t/calls.tsv"
git_fetch_measure_start "$log" 'git-fetch-measure.test.sh:8' '' main
trace="$ZF_GIT_FETCH_MEASURE_TRACE"
printf '%0123d' 0 > "$trace"
git_fetch_measure_finish 0
row="$(cat "$log")"
[[ "$(cut -f4,5,6,9,10,11 <<< "$row")" == $'git fetch\tmain\t0\tmiss\t123\tfetch' ]]
[[ "$(cut -f3 <<< "$row")" == 'git-fetch-measure.test.sh:8' ]]

repo="$t/repo"
mkdir -p "$t/bin"
real_git="$(command -v git)"
"$real_git" init -q "$repo"
"$real_git" -C "$repo" remote add origin 'https://username:password@example.invalid/owner/repo.git?access_token=fixture-token'
cat > "$t/bin/git" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *' fetch '* ]]; then
  exit 0
fi
exec "$real_git" "\$@"
EOF
chmod +x "$t/bin/git"
PATH="$t/bin:$PATH" ZF_GIT_MEASURE_FILE="$t/attempt.tsv" \
  git_fetch_measure_attempt "$t/trace" "$t/stderr" "$repo" 'git-fetch-measure.test.sh:attempt' main
attempt_row="$(cat "$t/attempt.tsv")"
[[ "$(cut -f12 <<< "$attempt_row")" == 'example.invalid/owner/repo.git' ]]
[[ "$attempt_row" != *username* && "$attempt_row" != *password* && "$attempt_row" != *fixture-token* ]]
echo 'git-fetch-measure.test.sh: PASS'
