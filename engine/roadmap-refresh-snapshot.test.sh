#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export ZF_REPO_DIR="$AGENT_HOME/repo"
mkdir -p -- "$ZF_REPO_DIR"
git -C "$ZF_REPO_DIR" init --quiet
git -C "$ZF_REPO_DIR" remote add origin https://github.com/fixture/repo.git
unset REPO ZF_REPO
export ROADMAP_REFRESH_GH_FAIL="$AGENT_HOME/gh-fail"
export ROADMAP_REFRESH_GH_LOG="$AGENT_HOME/gh.log"
cat > "$test_env_bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ROADMAP_REFRESH_GH_LOG"
if [[ -e "$ROADMAP_REFRESH_GH_FAIL" ]]; then
  printf '%s\n' 'fixture gh error: unavailable' >&2
  exit 23
fi
if [[ "$*" == *'api graphql'* ]]; then
  printf '%s\n' '[{"data":{"repository":{"issues":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}]'
  exit 0
fi
printf '%s\n' 'fixture gh error: unexpected request' >&2
exit 64
GH
chmod +x "$test_env_bin/gh"
: > "$ROADMAP_REFRESH_GH_LOG"

"$SCRIPT_DIR/roadmap.sh" --refresh-snapshot > "$AGENT_HOME/refresh.out" 2> "$AGENT_HOME/refresh.err"
snapshot="$AGENT_HOME/night/roadmap-tree.snapshot.json"
repo_snapshot="$AGENT_HOME/night/roadmap-tree.fixture-repo.snapshot.json"
if ! jq -e '.repo == "fixture/repo" and (.fetched_at | type == "number") and (.tree.roots | length == 0)' "$snapshot" >/dev/null; then
  cat "$snapshot" >&2
  exit 1
fi
jq -e '.repo == "fixture/repo" and (.tree.roots | length == 0)' "$repo_snapshot" >/dev/null
grep -Fq 'api graphql' "$ROADMAP_REFRESH_GH_LOG"
printf '%s\n' 'ok - refresh command writes the roadmap snapshot'

rm -f -- "$snapshot" "$repo_snapshot"
touch "$ROADMAP_REFRESH_GH_FAIL"
if "$SCRIPT_DIR/roadmap.sh" --refresh-snapshot > "$AGENT_HOME/failure.out" 2> "$AGENT_HOME/failure.err"; then
  printf '%s\n' 'not ok - refresh command succeeds when gh fails' >&2
  exit 1
else
  refresh_rc=$?
fi
(( refresh_rc != 0 ))
grep -Fq 'fixture gh error: unavailable' "$AGENT_HOME/failure.err"
[[ ! -e "$snapshot" ]]
[[ ! -e "$repo_snapshot" ]]
printf '%s\n' 'ok - refresh command reports gh failure and exits nonzero'
