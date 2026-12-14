#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$SCRIPT_DIR/roadmap.sh"
supervisor_inbox_append_once() { :; }
export ROADMAP_REPO_SNAPSHOT_GH_LOG="$AGENT_HOME/gh.log"
export ROADMAP_REPO_SNAPSHOT_GH_FAIL="$AGENT_HOME/gh-fail"
repo_one=fixture/one
repo_two=other/two
cache_one="$AGENT_HOME/tree-one.json"
snapshot_one="$AGENT_HOME/night/roadmap-tree.fixture-one.snapshot.json"
snapshot_two="$AGENT_HOME/night/roadmap-tree.other-two.snapshot.json"
legacy_snapshot="$AGENT_HOME/night/roadmap-tree.snapshot.json"
[[ "$(roadmap_snapshot_path "$repo_one")" == "$snapshot_one" ]]
[[ "$(roadmap_snapshot_path 'a-b/c')" != "$(roadmap_snapshot_path 'a/b-c')" ]]
cat > "$test_env_bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ROADMAP_REPO_SNAPSHOT_GH_LOG"
if [[ -e "$ROADMAP_REPO_SNAPSHOT_GH_FAIL" ]]; then
  printf '%s\n' 'fixture gh error: unavailable' >&2
  exit 23
fi
if [[ "$*" == *'api search/issues'* ]]; then
  printf '%s\n' '{"total_count":0,"incomplete_results":false,"items":[]}'
  exit 0
fi
if [[ "$*" == *'api graphql'* ]]; then
  issue=99
  for arg in "$@"; do
    case "$arg" in
      owner=fixture) issue=11 ;;
      owner=other) issue=22 ;;
    esac
  done
  jq -cn --argjson issue "$issue" '[{data:{repository:{issues:{nodes:[{number:$issue,title:"Roadmap",state:"OPEN",labels:{nodes:[{name:"roadmap"}]},subIssues:{totalCount:0,nodes:[],pageInfo:{hasNextPage:false}}}],pageInfo:{hasNextPage:false,endCursor:null}}}}}]'
  exit 0
fi
printf '%s\n' 'fixture gh error: unexpected request' >&2
exit 64
GH
chmod +x "$test_env_bin/gh"
: > "$ROADMAP_REPO_SNAPSHOT_GH_LOG"

roadmap_fetch_tree "$AGENT_HOME/fetch-one.json" "$repo_one"
roadmap_fetch_tree "$AGENT_HOME/fetch-two.json" "$repo_two"
jq -e '.repo == "fixture/one" and .tree.roots[0].number == 11' "$snapshot_one" >/dev/null
jq -e '.repo == "other/two" and .tree.roots[0].number == 22' "$snapshot_two" >/dev/null
jq -e '.repo == "other/two" and .tree.roots[0].number == 22' "$legacy_snapshot" >/dev/null
printf '%s\n' 'ok - consecutive fetches keep one correctly identified snapshot per repo'

touch "$ROADMAP_REPO_SNAPSHOT_GH_FAIL"
roadmap_fetch_for_admission "$cache_one" "$repo_one"
jq -e '.roots[0].number == 11' "$cache_one" >/dev/null
[[ "$ROADMAP_TREE_STALE" == 1 ]]
printf '%s\n' 'ok - a reader prefers its repo snapshot when the legacy file belongs to another repo'

cp -- "$snapshot_one" "$legacy_snapshot"
rm -f -- "$snapshot_one"
roadmap_fetch_for_admission "$AGENT_HOME/legacy-one.json" "$repo_one"
jq -e '.roots[0].number == 11' "$AGENT_HOME/legacy-one.json" >/dev/null
[[ "$ROADMAP_TREE_STALE" == 1 ]]
cp -- "$snapshot_two" "$legacy_snapshot"
if roadmap_fetch_for_admission "$AGENT_HOME/wrong-repo.json" "$repo_one"; then
  printf '%s\n' 'not ok - a reader accepted another repo legacy snapshot' >&2
  exit 1
fi
[[ ! -e "$AGENT_HOME/wrong-repo.json" ]]
printf '%s\n' 'ok - a reader uses the legacy file only when its repo matches'

rm -f -- "$ROADMAP_REPO_SNAPSHOT_GH_FAIL"
override_snapshot="$AGENT_HOME/custom.snapshot.json"
ZF_ROADMAP_SNAPSHOT_FILE="$override_snapshot" roadmap_fetch_tree "$AGENT_HOME/override-tree.json" "$repo_one"
jq -e '.repo == "fixture/one" and .tree.roots[0].number == 11' "$override_snapshot" >/dev/null
printf '%s\n' 'ok - the snapshot override still selects its configured file'
