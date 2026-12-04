#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
test_root="$test_env_root/intake-continuation"
trap 'rm -rf -- "$test_env_root"' EXIT
mkdir -p "$test_root/bin" "$test_root/config"
ZF_REPO_DIR="$(git -C "$SCRIPT_DIR/.." rev-parse --show-toplevel)"
export ZF_CONFIG_ROOT="$test_root/config" ZF_REPO_DIR
export ZF_ROADMAP_TREE_CACHE_FILE="$test_root/tree.json" INTAKE_FIXTURE="$test_root"

jq -n '{intake_priority:{enabled:false}}' > "$ZF_CONFIG_ROOT/night.json"
jq -n '{roots:[{number:90,title:"Roadmap",state:"OPEN",labels:["roadmap"],children:[
  {number:91,title:"Theme",state:"OPEN",labels:["roadmap-theme"],children:[
    {number:101,title:"Original epic",state:"OPEN",labels:["roadmap-epic"],children:[]},
    {number:103,title:"Roomy epic",state:"OPEN",labels:["roadmap-epic"],children:[]}
  ]}
]}]}' > "$ZF_ROADMAP_TREE_CACHE_FILE"
jq -n '{next:501,issues:[
  {number:91,id:1091,title:"Theme",body:"",state:"open",parent:90,total:2},
  {number:101,id:1101,title:"Original epic",body:"",state:"open",parent:91,total:100},
  {number:103,id:1103,title:"Roomy epic",body:"",state:"open",parent:91,total:1},
  {number:201,id:1201,title:"First ticket",body:"",state:"open",parent:null,total:0},
  {number:202,id:1202,title:"Second ticket",body:"",state:"open",parent:null,total:0},
  {number:203,id:1203,title:"Roomy ticket",body:"",state:"open",parent:null,total:0},
  {number:204,id:1204,title:"Stale capacity ticket",body:"",state:"open",parent:null,total:0},
  {number:205,id:1205,title:"Next continuation ticket",body:"",state:"open",parent:null,total:0},
  {number:206,id:1206,title:"Interrupted continuation ticket",body:"",state:"open",parent:null,total:0},
  {number:207,id:1207,title:"Already placed ticket",body:"",state:"open",parent:101,total:0},
  {number:208,id:1208,title:"Concurrent ticket A",body:"",state:"open",parent:null,total:0},
  {number:209,id:1209,title:"Concurrent ticket B",body:"",state:"open",parent:null,total:0}
]}' > "$test_root/db.json"

cat > "$test_root/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$INTAKE_FIXTURE/calls"
db="$INTAKE_FIXTURE/db.json"
args=("$@")
case "${1:-} ${2:-}" in
  'label list')
    if [[ " $* " == *' -q '* ]]; then printf 'auto-filed\nroadmap-epic\n'; else printf '[{"name":"auto-filed"},{"name":"roadmap-epic"}]\n'; fi
    exit 0 ;;
  'label create'|'issue edit') exit 0 ;;
esac
[[ "${1:-}" == api ]] || exit 2
endpoint=''; method=GET; query=''; title=''; body=''; sub_issue_id=''
for ((i=1; i<${#args[@]}; i++)); do
  case "${args[i]}" in
    -X|--method) i=$((i+1)); method="${args[i]}" ;;
    --jq) i=$((i+1)); query="${args[i]}" ;;
    -f|-F)
      i=$((i+1))
      case "${args[i]}" in
        title=*) title="${args[i]#title=}" ;;
        body=*) body="${args[i]#body=}" ;;
        sub_issue_id=*) sub_issue_id="${args[i]#sub_issue_id=}" ;;
      esac ;;
    repos/*) endpoint="${args[i]}" ;;
  esac
done
case "$endpoint" in
  repos/fixture/repo/issues)
    [[ "$method" == POST ]] || exit 2
    next="$(jq -r '.next' "$db")"
    jq --arg title "$title" --arg body "$body" --argjson number "$next" \
      '.next += 1 | .issues += [{number:$number,id:($number+1000),title:$title,body:$body,state:"open",parent:null,total:0}]' "$db" > "$db.next"
    mv "$db.next" "$db"
    jq -c --argjson number "$next" '.issues[] | select(.number == $number)' "$db" ;;
  repos/fixture/repo/issues/*/labels*) printf '[]\n' ;;
  repos/fixture/repo/issues/*/sub_issues\?*)
    number="${endpoint#repos/fixture/repo/issues/}"; number="${number%%/*}"
    jq -c --argjson number "$number" '[.issues[] | select(.parent == $number) | . + {sub_issues_summary:{total:.total}}]' "$db" ;;
  repos/fixture/repo/issues/*/sub_issues)
    number="${endpoint#repos/fixture/repo/issues/}"; number="${number%%/*}"
    if [[ "$number" == 91 && -e "$INTAKE_FIXTURE/fail-theme-once" ]]; then
      mv "$INTAKE_FIXTURE/fail-theme-once" "$INTAKE_FIXTURE/fail-theme-used"
      printf 'temporary theme link failure\n' >&2
      exit 1
    fi
    total="$(jq -r --argjson number "$number" '.issues[] | select(.number == $number) | .total' "$db")"
    if (( total >= 100 )); then
      printf '%s\n' 'gh: Parent cannot have more than 100 sub-issues (HTTP 422)' >&2
      exit 1
    fi
    jq --argjson parent "$number" --argjson id "$sub_issue_id" \
      '(.issues[] | select(.number == $parent) | .total) += 1 | (.issues[] | select(.id == $id) | .parent) = $parent' "$db" > "$db.next"
    mv "$db.next" "$db"
    printf '{}\n' ;;
  repos/fixture/repo/issues/*)
    number="${endpoint##*/}"
    issue="$(jq -c --argjson number "$number" '.issues[] | select(.number == $number) | . + {
      sub_issues_summary:{total:.total},
      parent_issue_url:(if .parent == null then null else "https://api.github.com/repos/fixture/repo/issues/" + (.parent | tostring) end)
    }' "$db")"
    if [[ "$number" == 101 && -e "$INTAKE_FIXTURE/stale-once" ]]; then
      issue="$(jq -c '.sub_issues_summary.total = 99' <<< "$issue")"
      mv "$INTAKE_FIXTURE/stale-once" "$INTAKE_FIXTURE/stale-used"
    fi
    if [[ -n "$query" ]]; then jq -r "$query" <<< "$issue"; else printf '%s\n' "$issue"; fi ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$test_root/bin/gh"
export PATH="$test_root/bin:$PATH"

apply_route() {
  local number="$1" route="$2"
  jq -cn --argjson number "$number" '{number:$number,title:"Ticket",body:"",labels:[]}' > "$test_root/$number.issue.json"
  jq -cn --arg route "$route" '{status:"answered",adopted:true,confidence:0.99,
    decision:({priority:"priority:normal",route:$route,duplicate:false,duplicateCandidates:[],stale:false} | tojson),
    intake_context:{roadmap_containers:[{number:($route | tonumber)}]}}' > "$test_root/$number.result.json"
  bash "$SCRIPT_DIR/intake-priority.sh" apply --repo fixture/repo --issue-file "$test_root/$number.issue.json" --result-file "$test_root/$number.result.json" > "$test_root/$number.out" 2>&1
}

apply_route 207 101
[[ "$(jq -r '.issues[] | select(.number == 207) | .parent' "$test_root/db.json")" == 101 ]]
[[ "$(jq -r '.next' "$test_root/db.json")" == 501 ]]
apply_route 201 101
apply_route 202 101
[[ "$(jq -r '[.issues[] | select(.title == "Original epic (2)")] | length' "$test_root/db.json")" == 1 ]]
[[ "$(jq -r '.issues[] | select(.number == 501) | .body' "$test_root/db.json")" == '[zenoforge-continuation:101:2]' ]]
[[ "$(jq -r '[.issues[] | select(.number == 201 or .number == 202) | .parent] | unique | .[]' "$test_root/db.json")" == 501 ]]
[[ "$(jq -r '.issues[] | select(.number == 501) | .parent' "$test_root/db.json")" == 91 ]]
grep -Fq 'labels[]=roadmap-epic' "$test_root/calls"
[[ "$(grep -c 'api -X POST repos/fixture/repo/issues/20[12]/labels .*labels\[\]=route:501' "$test_root/calls")" == 2 ]]
[[ "$(grep -c 'api -X DELETE repos/fixture/repo/issues/20[12]/labels/route%3A101' "$test_root/calls")" == 2 ]]
[[ "$(grep -c 'repos/fixture/repo/issues/101/sub_issues --method POST' "$test_root/calls" || true)" == 0 ]]
apply_route 201 101
[[ "$(grep -c 'repos/fixture/repo/issues/501/sub_issues --method POST' "$test_root/calls")" == 2 ]]

apply_route 203 103
[[ "$(jq -r '.issues[] | select(.number == 203) | .parent' "$test_root/db.json")" == 103 ]]
grep -q 'api -X POST repos/fixture/repo/issues/203/labels .*labels\[\]=route:103' "$test_root/calls"
[[ "$(jq -r '.next' "$test_root/db.json")" == 502 ]]

touch "$test_root/stale-once"
apply_route 204 101
[[ "$(jq -r '.issues[] | select(.number == 204) | .parent' "$test_root/db.json")" == 501 ]]
[[ "$(grep -c 'repos/fixture/repo/issues/101/sub_issues --method POST' "$test_root/calls")" == 1 ]]

jq '(.issues[] | select(.number == 501) | .total) = 100' "$test_root/db.json" > "$test_root/db.next"
mv "$test_root/db.next" "$test_root/db.json"
apply_route 205 101
[[ "$(jq -r '.issues[] | select(.number == 502) | .title' "$test_root/db.json")" == 'Original epic (3)' ]]
[[ "$(jq -r '.issues[] | select(.number == 205) | .parent' "$test_root/db.json")" == 502 ]]

jq '(.issues[] | select(.number == 502) | .total) = 100' "$test_root/db.json" > "$test_root/db.next"
mv "$test_root/db.next" "$test_root/db.json"
touch "$test_root/fail-theme-once"
apply_route 206 101
apply_route 206 101
[[ "$(jq -r '[.issues[] | select(.title == "Original epic (4)")] | length' "$test_root/db.json")" == 1 ]]
[[ "$(jq -r '.issues[] | select(.number == 206) | .parent' "$test_root/db.json")" == 503 ]]

jq '(.issues[] | select(.number == 503) | .total) = 100' "$test_root/db.json" > "$test_root/db.next"
mv "$test_root/db.next" "$test_root/db.json"
apply_route 208 101 & first=$!
apply_route 209 101 & second=$!
wait "$first"
wait "$second"
[[ "$(jq -r '[.issues[] | select(.title == "Original epic (5)")] | length' "$test_root/db.json")" == 1 ]]
[[ "$(jq -r '[.issues[] | select(.number == 208 or .number == 209) | .parent] | unique | .[]' "$test_root/db.json")" == 504 ]]

printf 'intake-continuation.test.sh: rc=0\n'
