#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../test-env.sh"
source "$MODEL_POLICY_TEST_REPO/engine/lib.sh"
source "$MODEL_POLICY_TEST_REPO/engine/night/outcomes-audit.sh"
test_env_root="$(mktemp -d)"
tmp="$test_env_root"
trap 'rm -rf -- "$test_env_root"' EXIT
mkdir -p "$tmp/home/state"
now="$(date +%s)"
printf 'false\n' > "$tmp/comments-previous.json"
merged_at="$(date -u -d "@$((now - 345600))" +%Y-%m-%dT%H:%M:%SZ)"
cat > "$tmp/prs.json" <<JSON
{"data":{"recent":{"nodes":[],"pageInfo":{"hasNextPage":false}},"boundary":{"nodes":[],"pageInfo":{"hasNextPage":false}},"refs":{"nodes":[{"number":3019,"title":"fix: MCP reconnect","body":"Refs #3013","headRefName":"hand/mcp","baseRefName":"main","mergedAt":"$merged_at"},{"number":3020,"title":"fix: alternate MCP implementation","body":"Fixes #3013","headRefName":"hand/alternate","baseRefName":"main","mergedAt":"$merged_at"}],"pageInfo":{"hasNextPage":false}},"implements":{"nodes":[],"pageInfo":{"hasNextPage":false}},"titles":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}
JSON
cat > "$tmp/issues.json" <<'JSON'
{"data":{"repository":{"i3013":{"__typename":"Issue","number":3013,"state":"OPEN","labels":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}}}
JSON
gh_q() {
  case "$*" in
    *'search(query:'*) cat "$tmp/prs.json" ;;
    *'repository(owner:'*)
      if [[ "$*" == *'comments(last:100)'* ]]; then
        grep -oE 'i[0-9]+: issue\(number:[0-9]+\)' <<< "$*" |
          sed -E 's/^i([0-9]+): issue\(number:([0-9]+)\)$/\2/' |
          jq -Rn '[inputs | tonumber]' > "$tmp/comment-ids.json"
        jq -n --slurpfile ids "$tmp/comment-ids.json" --slurpfile comments "$tmp/comments.json" \
          --slurpfile previous "$tmp/comments-previous.json" '
          ($comments[0] | flatten | map(select(type == "object") | {
            body:(.body // ""), createdAt:(.createdAt // .created_at // ""),
            author:{login:(.user.login // .author.login // "")}
          })) as $nodes |
          {data:{repository:(reduce $ids[0][] as $id ({};
            .["i" + ($id | tostring)] = {comments:{nodes:$nodes,pageInfo:{hasPreviousPage:$previous[0]}}}
          ))}}
        '
        return
      fi
      cat "$tmp/issues.json" ;;
    *'issue list'*|*'pr list'*) printf '[]\n' ;;
    *) echo 'unexpected GitHub read' >&2; return 1 ;;
  esac
}
conclude_merged_run() { printf '%s %s\n' "$1" "$2" >> "$tmp/concluded"; }
assert_eq() { [[ "$2" == "$1" ]] || { printf 'not ok - %s: expected <%s> got <%s>\n' "$1" "$1" "$2" >&2; exit 1; }; }

run_case() {
  printf '%s\n' "$2" > "$tmp/comments.json"
  : > "$tmp/concluded"
  outcomes_reconcile_merged_issues test/repo "$tmp/home" "$now" >/dev/null
  [[ "$(cat "$tmp/concluded")" == "$3" ]] || { printf 'not ok - %s: expected <%s> got <%s>\n' "$1" "$3" "$(cat "$tmp/concluded")" >&2; exit 1; }
  printf 'ok - %s\n' "$1"
}

run_case 'two merged candidates without a marker stay ambiguous' '[[]]' ''
run_case 'old vecta marker concludes once' \
  '[[{"user":{"login":"test"},"body":"<!-- vecta-merged-outcome issue=3013 pr=3019 -->"}]]' '3013 3019'
run_case 'new zf marker concludes once' \
  '[[{"user":{"login":"test"},"body":"<!-- zf-merged-outcome issue=3013 pr=3019 -->"}]]' '3013 3019'
run_case 'both markers for the same PR conclude once' \
  '[[{"user":{"login":"test"},"body":"<!-- vecta-merged-outcome issue=3013 pr=3019 -->"},{"user":{"login":"test"},"body":"<!-- zf-merged-outcome issue=3013 pr=3019 -->"}]]' '3013 3019'
run_case 'markers for another PR or issue do not conclude' \
  '[[{"user":{"login":"test"},"body":"<!-- zf-merged-outcome issue=3013 pr=99999 -->"},{"user":{"login":"test"},"body":"<!-- zf-merged-outcome issue=3099 pr=3019 -->"}]]' ''
