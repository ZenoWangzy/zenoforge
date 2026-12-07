roadmap_rest_array() {
  local raw
  raw="$(gh api "$1" --paginate --slurp)" || return $?
  jq -e -s 'length > 0 and all(.[]; type == "array" and (all(.[]; type == "object") or all(.[]; type == "array" and all(.[]; type == "object"))))' <<< "$raw" >/dev/null || return 1
  jq -c -s '[.[] | if type == "array" and all(.[]; type == "array") then .[] else . end | .[]]' <<< "$raw"
}

roadmap_rest_pages() {
  local script="${BASH_SOURCE[0]}"
  [[ "$script" == /* ]] || script="$PWD/$script"
  command timeout "${ZF_ROADMAP_QUERY_TIMEOUT_SECONDS:-300}s" \
    bash -c 'source "$1"; roadmap_rest_pages_impl "$2"' \
    roadmap-rest-pages "$script" "$1"
}

roadmap_rest_pages_impl() (
  local repo="$1" dir row number total
  dir="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$dir"' EXIT
  roadmap_rest_array "repos/$repo/issues?state=open&per_page=100" > "$dir/issues" || return 1
  jq -ce '[.[] | select(.pull_request == null)] | all(.[]; (.number | type) == "number" and (.state == "open") and (.title | type) == "string" and (.labels | type) == "array" and all(.labels[]; (.name | type) == "string"))' "$dir/issues" >/dev/null || return 1
  : > "$dir/nodes"
  while IFS= read -r row; do
    number="$(jq -er '.number | select(type == "number" and . > 0 and . == floor)' <<< "$row")" || return 1
    for total in children blocked blocking; do printf '[]\n' > "$dir/$total"; done
    if [[ "$(jq -r '.sub_issues_summary.total // -1' <<< "$row")" != 0 ]]; then
      roadmap_rest_array "repos/$repo/issues/$number/sub_issues?per_page=100" > "$dir/children" || return 1
    fi
    if [[ "$(jq -r '.issue_dependencies_summary.total_blocked_by // -1' <<< "$row")" != 0 ]]; then
      roadmap_rest_array "repos/$repo/issues/$number/dependencies/blocked_by?per_page=100" > "$dir/blocked" || return 1
    fi
    if [[ "$(jq -r '.issue_dependencies_summary.total_blocking // -1' <<< "$row")" != 0 ]]; then
      roadmap_rest_array "repos/$repo/issues/$number/dependencies/blocking?per_page=100" > "$dir/blocking" || return 1
    fi
    jq -ce --slurpfile children "$dir/children" --slurpfile blocked "$dir/blocked" --slurpfile blocking "$dir/blocking" '
      {number,title,state:(.state | ascii_upcase),createdAt:.created_at,updatedAt:.updated_at,
       labels:{nodes:[.labels[]? | {name}]}, milestone:(if .milestone == null then null else {title:.milestone.title} end),
       subIssues:{totalCount:($children[0] | length),nodes:[$children[0][:100][] | {number}],pageInfo:{hasNextPage:(($children[0] | length) > 100)}},
       blockedBy:{nodes:[$blocked[0][:30][] | {number,state:(.state | ascii_upcase)}],pageInfo:{hasNextPage:(($blocked[0] | length) > 30)}},
       blocking:{nodes:[$blocking[0][:100][] | {state:(.state | ascii_upcase)}],pageInfo:{hasNextPage:(($blocking[0] | length) > 100)}}}
    ' <<< "$row" >> "$dir/nodes" || return 1
  done < <(jq -c '.[] | select(.pull_request == null)' "$dir/issues")
  jq -sc '[{data:{repository:{issues:{nodes:.}}}}]' "$dir/nodes"
)

roadmap_graphql_pages() {
  local repo="$1" query="$2" page_size="$3" owner="${1%%/*}" name="${1#*/}"
  gh_bound_query_run roadmap "$page_size" -- \
    timeout "${ZF_ROADMAP_QUERY_TIMEOUT_SECONDS:-300}s" gh api graphql --paginate --slurp \
    -f query="$query" -F owner="$owner" -F name="$name" -F pageSize=__ZF_QUERY_PAGE__
}
