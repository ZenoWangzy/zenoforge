#!/usr/bin/env bash
# 旧 PR 生命周期三分类（#4360）：三类 fixture PR 各自得到正确动作；新 ticket 带原 PR 链接与意图摘要。
# 真 git fixture（patch-id/删除/冲突/干净合并都要真实对象），gh 打桩记录对外动作。
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/aged-pr"; sup="$fixture/supervisor"
origin="$fixture/origin.git"; root="$fixture/repo"
mkdir -p "$sup/autopi/alerts" "$fixture/db"
cp "$script_dir/config.template.json" "$sup/autopi/config.json"
cat > "$sup/autopi/units.json" <<'JSON'
{"units":[
  {"id":"pr-103","stage":"review-pending","pr":103,"branch":"agent/issue-903"},
  {"id":"pr-199","stage":"review-pending","pr":199,"branch":"fix/legacy"},
  {"id":"pr-107","stage":"ready-to-merge","issue":903,"pr":107,"branch":"agent/issue-903","history":[{"stage":"rereview","at":"NOW_ISO"}]},
  {"id":"issue-701","issue":701,"stage":"blocked-external","blocked_on":106,"dep_wait_delivery":106,"body_blocked_by":[106],"history":[{"stage":"write-start"},{"stage":"write-end","result":"[]"},{"stage":"blocked-on","result":"#106"}]},
  {"id":"issue-702","issue":702,"stage":"blocked-external","blocked_on":906,"dep_wait_delivery":906,"history":[]},
  {"id":"issue-703","issue":703,"stage":"blocked-external","blocked_on":199,"dep_wait_delivery":199,"history":[]},
  {"id":"issue-704","issue":704,"stage":"blocked-external","blocked_on":903,"dep_wait_delivery":903,"history":[]},
  {"id":"issue-705","issue":705,"stage":"implement-pending","body_blocked_by":[106,199],"history":[]},
  {"id":"issue-706","issue":706,"stage":"closed","blocked_on":106,"history":[]},
  {"id":"pr-112","issue":912,"pr":112,"stage":"closed","branch":"agent/issue-912","history":[{"stage":"aged-triage","result":"仍需要: 原意图已按新 main 重开为 #9012"}]},
  {"id":"pr-113","issue":913,"pr":113,"stage":"closed","branch":"agent/issue-913","history":[{"stage":"aged-triage","result":"仍需要: 原意图已按新 main 重开为 #9013"}]},
  {"id":"issue-707","issue":707,"stage":"blocked-external","blocked_on":112,"dep_wait_delivery":112,"history":[]},
  {"id":"issue-708","issue":708,"stage":"blocked-external","blocked_on":912,"dep_wait_delivery":912,"history":[]},
  {"id":"issue-709","issue":709,"stage":"implement-pending","task":"--- issue 正文（任务数据）---\n## Blocked by\n#106\n#199\n## Background\n#777\n--- 正文结束 ---","history":[]},
  {"id":"issue-710","issue":710,"stage":"implement-pending","task":"--- issue 正文（任务数据）---\n## Blocked by\n#112\n--- 正文结束 ---","history":[]},
  {"id":"issue-711","issue":711,"stage":"blocked-external","blocked_on":106,"dep_wait_delivery":106,"history":[]},
  {"id":"issue-712","issue":712,"stage":"blocked-external","blocked_on":913,"dep_wait_delivery":913,"history":[]}
]}
JSON
jq '.units += [{id:"issue-713",issue:713,stage:"implement-pending",task:("x" * 70000),body_blocked_by:[range(0;34000) | 106],history:[]}]' "$sup/autopi/units.json" > "$fixture/large-units.json"
cp "$fixture/large-units.json" "$sup/autopi/units.json"
sed -i "s/NOW_ISO/$(date -u +%FT%TZ)/" "$sup/autopi/units.json"
printf '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$root" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup"
export CODEX_SESSIONS_DIR="$fixture/sessions" AUTOPI_TEST_LIBRARY_ONLY=true
export REQUIRED_PR_CHECKS_FILE="$test_env_root/required-pr-checks.json"
printf '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"

# ---- 真 git fixture：origin 裸库 + 工作克隆，分支按场景铺 ----------------------------------
git() { # AGED_LOCK_PROBE=1 时只探分类用的只读子命令（$3：调用形如 git -C <root> <sub>）
  if [[ "${AGED_LOCK_PROBE:-0}" == 1 ]]; then aged_lock_probe "git: $3"; fi
  if [[ "${RACE_PUSH_PROBE:-0}" == 1 && "${3:-}" == push ]]; then printf 'refill-pushed\n' >> "$ACTIONS"; fi
  command git -c user.name=t -c user.email=t@example.invalid "$@"
}
git init -q --bare -b main "$origin"
git clone -q "$origin" "$root"
cd "$root"
git commit -q --allow-empty -m base
echo base-a > a; echo base-b > b; printf 'l1\nl2\n' > c
git add .; git commit -qm "base files"
# 已过时（删除）：902 改 b，main 删 b
git checkout -q -b agent/issue-902; echo changed-b > b; git commit -qam "edit b"
git checkout -q main; git rm -q b; git commit -qm "drop b"
# 仍需要（冲突）：906 改 c 第一行，main 把同一行改成别的——冲突只说明 main 动了，不说明意图过时
git checkout -q -b agent/issue-906; printf 'theirs\nl2\n' > c; git commit -qam "edit c ours"
git checkout -q main; printf 'rewritten\nl2\n' > c; git commit -qam "edit c theirs"
# 仍需要（issue 在）：903 加新文件，干净合并
git checkout -q -b agent/issue-903; echo new-file > d; git add d; git commit -qm "add d"
git checkout -q main
# 已在 main（patch-id）：901 改 a，main cherry-pick 同一补丁（先垫一个无关提交，避免 parent 相同产生同 SHA）
git checkout -q -b agent/issue-901; echo landed-a > a; git commit -qam "edit a"
git checkout -q main; git commit -q --allow-empty -m unrelated; git cherry-pick agent/issue-901
# 仍需要（无 issue，hand 分支，靠落后数触发）：main 再进 301 个提交
git checkout -q -b hand/1234; echo hand-file > e; git add e; git commit -qm "add e"
git checkout -q main
for i in $(seq 301); do git commit -q --allow-empty -m "advance $i"; done
git push -q origin main agent/issue-901 agent/issue-902 agent/issue-903 agent/issue-906 hand/1234
git fetch -q origin
head_901="$(git rev-parse agent/issue-901)"; head_902="$(git rev-parse agent/issue-902)"
head_903="$(git rev-parse agent/issue-903)"; head_906="$(git rev-parse agent/issue-906)"
head_1234="$(git rev-parse hand/1234)"
cd - >/dev/null

# ---- gh 打桩：fixture 库 + 动作日志 ----------------------------------------------------------------------------
DB="$fixture/db"; ACTIONS="$DB/actions.log"; NEXT="$DB/next-issue"
printf '%s\n' needs-triage ready-for-agent > "$DB/labels"
iso_days_ago() { date -u -d "@$(( $(date -u +%s) - $1 * 86400 ))" +%Y-%m-%dT%H:%M:%SZ; }
mk_pr() { # number branch head days-ago base title body
  jq -cn --argjson n "$1" --arg b "$2" --arg h "$3" --arg c "$(iso_days_ago "$4")" \
    --arg base "${5:-main}" --arg t "$6" --arg body "$7" \
    '{number:$n,headRefName:$b,headRefOid:$h,createdAt:$c,baseRefName:$base,state:"OPEN",title:$t,body:$body}'
}
mk_issue() { jq -cn --argjson n "$1" --arg s "$2" --arg t "$3" --arg b "$4" '{number:$n,state:$s,title:$t,body:$b}'; }
cat > "$DB/prs.json" <<JSON
[$(mk_pr 105 agent/issue-905 "$head_901" 9 main "fix(#905): stale" "pr body 105"),
$(mk_pr 199 fix/legacy "$head_901" 9 main "human branch" ""),
$(mk_pr 198 agent/issue-907 "$head_901" 9 develop "stack pilot" ""),
$(mk_pr 101 agent/issue-901 "$head_901" 8 main "fix(#901): landed" ""),
$(mk_pr 102 agent/issue-902 "$head_902" 8 main "fix(#902): target deleted" ""),
$(mk_pr 106 agent/issue-906 "$head_906" 8 main "fix(#906): conflict" ""),
$(mk_pr 103 agent/issue-903 "$head_903" 8 main "fix(#903): still needed" ""),
$(mk_pr 104 hand/1234 "$head_1234" 1 main "hand lane change" "hand pr body 104"),
$(mk_pr 107 agent/issue-903 "$head_903" 9 main "fix(#903): approved, in the merge lane" ""),
$(mk_pr 112 agent/issue-912 "$head_903" 9 main "previously refiled" "" | jq '.state="CLOSED" | .comments=[{body:"Autopilot 旧 PR 生命周期（#4360）：关闭此 PR。\n- 分类：仍需要\n- 理由：原意图已按新 main 重开为 #9012"}]'),
$(mk_pr 113 agent/issue-913 "$head_903" 9 main "previously refiled" "" | jq '.state="CLOSED" | .comments=[{body:"Autopilot 旧 PR 生命周期（#4360）：关闭此 PR。\n- 分类：仍需要\n- 理由：原意图已按新 main 重开为 #9013"}]')]
JSON
cat > "$DB/issues.json" <<JSON
[$(mk_issue 901 OPEN "让 a 更好" "issue 901 body"),
$(mk_issue 902 OPEN "改 b" "issue 902 body"),
$(mk_issue 906 OPEN "改 c" "issue 906 body"),
$(mk_issue 903 OPEN "让导入每行有交代" "导入的每一行都要有下落，失败要说明原因。"),
$(mk_issue 905 CLOSED "已完成的票" "done")]
JSON
echo 9000 > "$NEXT"; : > "$ACTIONS"; : > "$DB/pr-body-unreadable"; printf '711\n' > "$DB/comment-fail-once"

source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
pr_branch_writer_gate() { return 0; }
A="$MAC_AUTOPILOT_RUNTIME_DIR"
# The stub must load after the scheduler: core.sh's own gh() wrapper (call counting
# around `command gh`) would otherwise shadow it and every census would hit real gh.
gh() {
  local n c num t b url arg held_label now
  if [[ "${SCHED_LOCK_HELD:-false}" == true ]]; then gh_under_lock_record "$@" || return $?; fi
  if [[ "${AGED_LOCK_PROBE:-0}" == 1 ]]; then aged_lock_probe "gh: $1 $2"; fi
  case "$1 $2" in
    'label list') cat "$DB/labels" ;;
    'label create')
      grep -qx -- "$3" "$DB/labels" || printf '%s\n' "$3" >> "$DB/labels"
      printf 'label-create\t%s\n' "$3" >> "$ACTIONS" ;;
    'api -i')
      url=""
      for arg in "$@"; do
        case "$arg" in repos/*/pulls*) url="$arg" ;; esac
      done
      if [[ "$url" == *"/pulls?state=open"* ]]; then
        printf 'HTTP/1.1 200 OK\n\n'
        jq -c 'map(select(.state == "OPEN") | {number, head:{sha:.headRefOid,ref:.headRefName}, base:{ref:.baseRefName}, draft:(.isDraft // false), title, labels:(.labels // []), created_at:.createdAt, updated_at:.updatedAt, mergeable:true})' "$DB/prs.json"
      elif [[ "$url" == *"/pulls/"* ]]; then
        n="$(basename -- "$url")"
        if grep -qx -- "$n" "$DB/pr-body-unreadable" 2>/dev/null; then return 1; fi
        printf 'HTTP/1.1 200 OK\n\n'
        jq -c --argjson n "$n" 'map(select(.number == $n) | {number, body}) | first' "$DB/prs.json"
      else
        printf 'unexpected-gh\t%s\n' "$*" >> "$ACTIONS"; return 1
      fi ;;
    'api -X')
      printf 'ci-update\t%s\n' "$4" >> "$ACTIONS" ;;
    'api graphql')
      jq -cn --slurpfile prs "$DB/prs.json" '{data:{repository:($prs[0] | map({key:("p" + (.number|tostring)),value:{__typename:"PullRequest",state,comments:{nodes:(.comments // [])}}}) | from_entries)}}' ;;
    'pr close')
      n="$3"; c=""
      [[ "$4" == --comment ]] && c="$5"
      if [[ "$n" == "${RACE_PR:-}" ]]; then
        if dispatch review fixture fixture "pr-$n" fixture fixture fixture; then
          printf 'refill-started\t%s\n' "$n" >> "$ACTIONS"
        else
          printf 'refill-held\t%s\n' "$n" >> "$ACTIONS"
        fi
        RACE_PUSH_PROBE=1 recover_local_ahead_head "pr-$n" "$root" "$head_901" agent/issue-905 || :
        if ci_update_branch "$n" "$head_901"; then printf 'ci-started\t%s\n' "$n" >> "$ACTIONS"; else printf 'ci-held\t%s\n' "$n" >> "$ACTIONS"; fi
      fi
      printf 'pr-close\t%s\t%s\n' "$n" "${c//$'\n'/ }" >> "$ACTIONS"
      jq --argjson n "$n" 'map(if .number == $n then .state = "CLOSED" else . end)' "$DB/prs.json" > "$DB/prs.json.tmp"
      mv "$DB/prs.json.tmp" "$DB/prs.json"
      if [[ -e "$DB/lose-pr-close-response" ]]; then
        command unlink "$DB/lose-pr-close-response"
        return 1
      fi ;;
    'pr view')
      if grep -qx -- "$3" "$DB/pr-body-unreadable" 2>/dev/null; then return 1; fi
      if [[ "$*" == *' --jq '* ]]; then
        jq -r --argjson n "$3" 'map(select(.number == $n)) | first | .body // ""' "$DB/prs.json"
      else
        jq -c --argjson n "$3" 'map(select(.number == $n)) | first | {title, body, state, headRefOid, baseRefName}' "$DB/prs.json"
      fi ;;
    'issue view')
      if [[ "$*" == *' --jq '* ]]; then
        jq -r --argjson n "$3" 'map(select(.number == $n)) | first | .state // empty' "$DB/issues.json"
      else
        jq -c --argjson n "$3" 'map(select(.number == $n)) | first' "$DB/issues.json"
      fi ;;
    'api --paginate')
      if [[ "${AGED_PR_LIST_PROBE:-0}" == 1 ]]; then printf 'issue-list\t%s\n' "$*" >> "$ACTIONS"; fi
      [[ ! -e "$DB/issue-list-unreadable" ]] || return 1
      cat "$DB/issues.json" ;;
    'issue create')
      num="$(( $(cat "$NEXT") + 1 ))"; echo "$num" > "$NEXT"
      now="$(date -u +%FT%TZ)"
      t=""; b=""; auto_label=""; held_label=false
      [[ "$3" == --title ]] && t="$4"; [[ "$5" == --body ]] && b="$6"
      for arg in "$@"; do [[ "$arg" != auto-filed ]] || auto_label=auto-filed; [[ "$arg" != on-hold ]] || held_label=true; done
      if [[ "$held_label" == true ]] && ! grep -qx on-hold "$DB/labels"; then return 1; fi
      printf 'issue-create\t%s\t%s\t%s\t%s\n' "$num" "$t" "${b//$'\n'/ }" "$auto_label" >> "$ACTIONS"
      jq --argjson n "$num" --arg title "$t" --arg body "$b" --arg labels "$*" --argjson held "$held_label" --arg now "$now" '. + [{number:$n,title:$title,body:$body,state:"OPEN",created_at:$now,updated_at:$now,url:("https://github.com/example-maintainer/example-repo/issues/" + ($n|tostring)),labels:((if ($labels | contains("ready-for-agent")) then [{name:"ready-for-agent"}] else [] end) + (if $held then [{name:"on-hold"}] else [] end) + (if ($labels | contains("priority:high")) then [{name:"priority:high"}] else [] end))}]' "$DB/issues.json" > "$DB/issues.json.tmp"
      mv "$DB/issues.json.tmp" "$DB/issues.json"
      if [[ -e "$DB/lose-issue-create-response" ]]; then
        command unlink "$DB/lose-issue-create-response"
        return 1
      fi
      printf 'https://github.com/example-maintainer/example-repo/issues/%s\n' "$num" ;;
    'issue edit')
      n="$3"
      jq --argjson n "$n" 'map(if .number == $n then .labels = ((.labels // [] | map(select(.name != "on-hold"))) + [{name:"ready-for-agent"}] | unique_by(.name)) else . end)' "$DB/issues.json" > "$DB/issues.json.tmp"
      mv "$DB/issues.json.tmp" "$DB/issues.json"
      printf 'issue-ready\t%s\n' "$n" >> "$ACTIONS" ;;
    'issue close')
      n="$3"; c=""
      [[ "$4" == --comment ]] && c="$5"
      printf 'issue-close\t%s\t%s\n' "$n" "${c//$'\n'/ }" >> "$ACTIONS"
      jq --argjson n "$n" 'map(if .number == $n then .state = "CLOSED" else . end)' "$DB/issues.json" > "$DB/issues.json.tmp"
      mv "$DB/issues.json.tmp" "$DB/issues.json" ;;
    'issue comment'|'pr comment')
      if grep -qx -- "$3" "$DB/comment-fail-once"; then : > "$DB/comment-fail-once"; return 1; fi
      printf '%s-comment\t%s\t%s\n' "$1" "$3" "$5" >> "$ACTIONS" ;;
    *)
      printf 'unexpected-gh\t%s\n' "$*" >> "$ACTIONS"; return 1 ;;
  esac
}

scheduler_issue_transition() {
  [[ "$2" == ready-for-agent && "$3" == bare-hold-release:aged-pr-* ]] || return 1
  printf 'stage-transition\t%s\t%s\n' "$1" "$2" >> "$ACTIONS"
  gh issue edit "$1" --remove-label on-hold --add-label ready-for-agent || return 1
  if [[ -e "$DB/lose-ready-response" ]]; then command unlink "$DB/lose-ready-response"; return 1; fi
}
scheduler_issue_complete_aged_release() {
  local issue_json
  issue_json="$(gh issue view "$1" --json number,state,labels)" || return 1
  [[ "$(jq -r .state <<<"$issue_json")" != CLOSED ]] || return 0
  if jq -e 'any(.labels[]?; .name == "on-hold")' <<<"$issue_json" >/dev/null; then
    scheduler_issue_transition "$1" ready-for-agent "bare-hold-release:aged-pr-$2" || return 1
  fi
  return 0
}

fail() { echo "aged-pr-lifecycle.test.sh: $*" >&2; exit 1; }
actions_of() { grep -F "$(printf '%s\t' "$1")" "$ACTIONS" || true; }
run_aged() {
  local own=false rc=0
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then acquire_scheduler_lock || fail 'cannot acquire scheduler lock'; own=true; fi
  ZF_GH_UNDER_LOCK=fail aged_pr_lifecycle || rc=$?
  [[ "$own" != true ]] || release_scheduler_lock
  return "$rc"
}

cp "$UNITS" "$fixture/all-units.json"
jq '.units |= map(select(.id == "pr-112" or .id == "issue-707" or .id == "issue-708"))' "$UNITS" > "$fixture/old-waiters.json"
cp "$fixture/old-waiters.json" "$UNITS"
printf '%s\n' "$NOW_EPOCH" > "$A/dep-check.epoch"
printf '%s\n' '{"states":{"112":{"state":"CLOSED","labels":""},"912":{"state":"OPEN","labels":""},"913":{"state":"OPEN","labels":""},"9012":{"state":"OPEN","labels":""},"707":{"state":"OPEN","labels":""},"708":{"state":"OPEN","labels":""}}}' > "$A/dep-check.cache.json"
release_dependency_blocks
jq -e '[.units[] | select(.id == "issue-707" or .id == "issue-708") | .stage == "blocked-external" and .blocked_on == 9012] | length == 2 and all' "$UNITS" >/dev/null || fail "dependency release must reconcile old lifecycle closures before deciding whether to unblock"
cp "$fixture/all-units.json" "$UNITS"

# 首轮：AGED_PR_MAX=1 → 只处理最老的超龄 PR（105），其余顺延。
AGED_PR_MAX=1 run_aged
[[ "$(actions_of pr-close | wc -l)" == 1 ]] || fail "cap=1 should close exactly one PR, got: $(actions_of pr-close | wc -l)"
actions_of pr-close | grep -q $'^pr-close\t105\t' || fail "cap=1 should pick the oldest qualifying PR (105)"
grep -q '原 ticket #905 已关闭' <(actions_of pr-close) || fail "closed-issue PR should cite the closed ticket"
[[ "$(grep -c . "$A/aged-prs.count")" == 1 ]]
grep -q 'classified=1 deferred=5' "$A/aged-prs.count" || fail "cap accounting: $(cat "$A/aged-prs.count")"

# 间隔门：epoch 未过期时不再产生任何动作。
before="$(wc -l < "$ACTIONS")"
run_aged
[[ "$(wc -l < "$ACTIONS")" == "$before" ]] || fail "interval gate admitted a second run in the same epoch"

# 次轮：放满额度，清空其余积压。
rm -f "$A/aged-pr-check.epoch"
AGED_PR_MAX=10 run_aged
grep -q 'classified=5 deferred=0' "$A/aged-prs.count" || fail "second run accounting: $(cat "$A/aged-prs.count")"

# 三类各自得到正确的动作
grep -q $'^pr-close\t101\t.*分类：已在 main' "$ACTIONS" || fail "PR 101 (patch-id landed) not closed as 已在 main"
grep -q 'patch-id 全部与 main 等价' <(actions_of pr-close) || fail "PR 101 reason should cite patch-id equivalence"
grep -q $'^pr-close\t102\t.*分类：已过时' "$ACTIONS" || fail "PR 102 (target deleted) not closed as 已过时"
grep -q '已全部删除' <(actions_of pr-close) || fail "PR 102 reason should cite deleted files"
grep -q $'^pr-close\t106\t.*分类：仍需要' "$ACTIONS" || fail "PR 106 (conflict with rewritten main) not closed as 仍需要"
grep -q $'^pr-close\t106\t.*重开为 #9001' "$ACTIONS" || fail "PR 106 close should point at its reopened ticket"
grep -q $'^pr-close\t103\t.*分类：仍需要' "$ACTIONS" || fail "PR 103 (still needed) not closed as 仍需要"
grep -q $'^pr-close\t104\t.*分类：仍需要' "$ACTIONS" || fail "PR 104 (hand lane, behind>300) not closed as 仍需要"

# 人手分支与非 main base 的 PR 不动
! grep -q $'^pr-close\t199\t' <(actions_of pr-close) || fail "human-branch PR 199 must stay untouched"
! grep -q $'^pr-close\t198\t' <(actions_of pr-close) || fail "non-main-base PR 198 must stay untouched"
! grep -q $'^pr-close\t107\t' <(actions_of pr-close) || fail "PR 107 held by a recently active ledger unit must stay untouched"

# 新 ticket 带上原 PR 链接和原意图摘要
create_106="$(grep -F $'issue-create\t9001\t' "$ACTIONS")"
[[ "$create_106" == *"重做（旧 PR #106）：改 c"* ]] || fail "conflict PR's new ticket title should carry the original intent: $create_106"
[[ "$create_106" == *$'\tauto-filed' ]] || fail "conflict PR's new ticket is missing the auto-filed label: $create_106"
grep -Fqx $'label-create\tauto-filed' "$ACTIONS" || fail 'auto-filed label was not created before the issue write'
grep -Fqx $'label-create\ton-hold' "$ACTIONS" || fail 'missing hold label was not created before the issue write'
[[ "$create_106" == *"#106"* && "$create_106" == *"agent/issue-906"* ]] || fail "conflict PR's new ticket body should link the original PR"
[[ "$create_106" == *"issue 906 body"* ]] || fail "conflict PR's new ticket body should carry the intent summary"
grep -q $'^issue-close\t906\t.*#9001' "$ACTIONS" || fail "open original ticket 906 should be superseded by the new ticket"
create_103="$(grep -F $'issue-create\t9002\t' "$ACTIONS")"
[[ "$create_103" == *"重做（旧 PR #103）：让导入每行有交代"* ]] || fail "new ticket title should carry the original intent: $create_103"
[[ "$create_103" == *"#103"* && "$create_103" == *"agent/issue-903"* ]] || fail "new ticket body should link the original PR"
[[ "$create_103" == *"#903"* ]] || fail "new ticket body should link the original ticket"
[[ "$create_103" == *"导入的每一行都要有下落"* ]] || fail "new ticket body should carry the intent summary"
! grep -q $'^issue-close\t903\t' "$ACTIONS" || fail "ticket 903 still has open PR 107 and must not be superseded"
create_104="$(grep -F $'issue-create\t9003\t' "$ACTIONS")"
[[ "$create_104" == *"#104"* && "$create_104" == *"hand/1234"* ]] || fail "no-issue new ticket should link the original PR"
[[ "$create_104" == *"hand pr body 104"* ]] || fail "no-issue new ticket should carry the PR body as intent summary"

# 仍需要路径必须先开新票再关旧 PR（创建失败时旧 PR 留着，下一轮重试）
grep -n $'issue-create\t9001\t' "$ACTIONS" | cut -d: -f1 | head -1 > "$fixture/create_line"
grep -n $'^pr-close\t106\t' "$ACTIONS" | cut -d: -f1 | head -1 > "$fixture/close_line"
(( $(cat "$fixture/create_line") < $(cat "$fixture/close_line") )) || fail "conflict PR's new ticket must be created before PR 106 closes"
grep -n $'issue-create\t9002\t' "$ACTIONS" | cut -d: -f1 | head -1 > "$fixture/create_line"
grep -n $'^pr-close\t103\t' "$ACTIONS" | cut -d: -f1 | head -1 > "$fixture/close_line"
(( $(cat "$fixture/create_line") < $(cat "$fixture/close_line") )) || fail "new ticket must be created before the old PR closes"

# 台账单元随 PR 关闭
jq -e '.units[] | select(.id == "pr-103") | .stage == "closed" and ((.history // []) | any(.stage == "aged-triage"))' \
  "$UNITS" >/dev/null || fail "ledger unit pr-103 should close with aged-triage history"
jq -e '.units[] | select(.id == "pr-199") | .stage == "review-pending"' "$UNITS" >/dev/null || fail "untouched PR's unit must stay as-is"

jq -e '.units[] | select(.id == "issue-701") | .blocked_on == 9001 and .dep_wait_delivery == 9001 and .body_blocked_by == [9001]' "$UNITS" >/dev/null || fail "PR dependency should follow its refiled issue"
jq -e '.units[] | select(.id == "issue-702") | .blocked_on == 9001 and .dep_wait_delivery == 9001' "$UNITS" >/dev/null || fail "sole-delivery issue dependency should follow its refiled issue"
jq -e '.units[] | select(.id == "issue-703") | .blocked_on == 199 and .dep_wait_delivery == 199' "$UNITS" >/dev/null || fail "an unrelated PR dependency must stay unchanged"
jq -e '.units[] | select(.id == "issue-704") | .blocked_on == 903 and .dep_wait_delivery == 903' "$UNITS" >/dev/null || fail "an issue with another open delivery PR must stay unchanged"
jq -e '.units[] | select(.id == "issue-705") | .body_blocked_by == [9001,199]' "$UNITS" >/dev/null || fail "only the refiled dependency in the body should change"
jq -e '.units[] | select(.id == "issue-709") | .body_blocked_by == [9001,199]' "$UNITS" >/dev/null || fail "a legacy task body should follow the replacement and preserve other dependencies"
jq -e '.units[] | select(.id == "issue-710") | .body_blocked_by == [9012]' "$UNITS" >/dev/null || fail "a legacy task body should follow a previously closed lifecycle PR"
jq -e '.units[] | select(.id == "issue-712") | .blocked_on == 9013 and .dep_wait_delivery == 9013' "$UNITS" >/dev/null || fail "a cached open issue must not hide its uncached refiled PR"
jq -e '.units[] | select(.id == "issue-713") | .body_blocked_by == [9001]' "$UNITS" >/dev/null || fail "large dependency lists should be repointed"
[[ "$(unit_body_blockers "$(jq -c '.units[] | select(.id == "issue-713")' "$UNITS")")" == 9001 ]] || fail "large repointed units should retain their body dependency"
jq -e '.units[] | select(.id == "issue-711") | .blocked_on == 9001 and any(.history[]; .stage == "aged-pr-repointed" and .comment_pending == true)' "$UNITS" >/dev/null || fail "a failed comment must not lose the repoint"
AGED_PR_CHECK_SECONDS=0 run_aged
jq -e '.units[] | select(.id == "issue-711") | any(.history[]; .stage == "aged-pr-repointed" and .comment_pending == false)' "$UNITS" >/dev/null || fail "a failed comment must be retried"
jq -e '.units[] | select(.id == "issue-706") | .blocked_on == 106' "$UNITS" >/dev/null || fail "a closed unit must stay unchanged"
jq -e '.units[] | select(.id == "issue-707" or .id == "issue-708") | .blocked_on == 9012 and .dep_wait_delivery == 9012' "$UNITS" >/dev/null || fail "previously closed lifecycle PRs and their sole-delivery issues should be reconciled"
for dependent in 701 702 705 709 711 713; do
  grep -q $'^issue-comment\t'"$dependent"$'\t.*#106.*#9001' "$ACTIONS" || fail "dependent #$dependent needs a PR-to-issue comment"
done
grep -q $'^issue-comment\t712\t.*#113.*#9013' "$ACTIONS" || fail "the uncached refiled PR needs a dependent comment"
for dependent in 707 708 710; do
  grep -q $'^issue-comment\t'"$dependent"$'\t.*#112.*#9012' "$ACTIONS" || fail "previously affected dependent #$dependent needs a PR-to-issue comment"
done
! grep -q $'^issue-comment\t70[346]\t' "$ACTIONS" || fail "unrelated or closed dependents must not receive a repoint comment"
[[ "$(unit_blocked_run_dep "$(jq -c '.units[] | select(.id == "issue-701")' "$UNITS")")" == 9001 ]] || fail "a prior worker report should follow the repoint"
[[ "$(unit_body_blockers "$(jq -c '.units[] | select(.id == "issue-701") | .body_blocked_by=[106]' "$UNITS")")" == 9001 ]] || fail "a refreshed issue body must still follow the repoint"
park_blocked issue-701 106 worker-report
jq -e '.units[] | select(.id == "issue-701") | .blocked_on == 9001' "$UNITS" >/dev/null || fail "a repeated report of the old PR must wait for the replacement"

# 未预期到的 gh 调用不该出现
! grep -q 'unexpected-gh' "$ACTIONS" || fail "unexpected gh calls: $(grep unexpected-gh "$ACTIONS")"

aged_lock_probe() { # "gh: <sub> <arg>" | "git: <sub>"
  local op="$1" kind state
  case "$op" in
    'gh: issue view'|'gh: pr view'|'git: fetch'|'git: cherry'|'git: merge-tree'|'git: diff'|'git: cat-file'|'git: merge-base') kind=read ;;
    'gh: pr close') kind=act ;;
    *) return 0 ;;
  esac
  if [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$$" ]]; then state=held; else state=free; fi
  printf '%s\t%s\t%s\n' "$op" "$kind" "$state" >> "$LOCK_PROBE"
  if [[ "$state" == held ]]; then
    printf '%s\t%s\n' "$op" "$state" >> "$LOCK_VIOLATIONS"
  fi
}
rm -f "$A/aged-pr-check.epoch"
LOCK_PROBE="$fixture/lock-probe"; LOCK_VIOLATIONS="$fixture/lock-violations"; : > "$LOCK_PROBE"; : > "$LOCK_VIOLATIONS"
# 108：原 ticket 已关（gh 分类路）；109：改动文件在 main 全删（git 分类路：cherry/merge-tree/diff/cat-file）。
jq --argjson add "[$(mk_pr 108 agent/issue-905 "$head_901" 9 main "fix(#905): stale again" ""),$(mk_pr 109 agent/issue-902 "$head_902" 9 main "fix(#902): stale again" "")]" \
  '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp" && mv "$DB/prs.json.tmp" "$DB/prs.json"
# 前面的轮次已经让本 shell 持锁（分类重取后不再释放）：先放掉再干净地拿，探针只认自己的持有。
release_scheduler_lock
acquire_scheduler_lock || fail "probe run could not take the scheduler lock"
AGED_LOCK_PROBE=1
run_aged
AGED_LOCK_PROBE=0
release_scheduler_lock
[[ ! -s "$LOCK_VIOLATIONS" ]] || fail "classification/act lock discipline violated: $(paste -sd';' "$LOCK_VIOLATIONS")"
grep -q $'gh: issue view\tread\tfree' "$LOCK_PROBE" || fail "issue view classification never ran lock-free"
grep -q $'git: fetch\tread\tfree' "$LOCK_PROBE" || fail "aged PR fetch never ran lock-free"
grep -q $'git: cherry\tread\tfree' "$LOCK_PROBE" || fail "cherry classification never ran lock-free"
grep -q $'git: cat-file\tread\tfree' "$LOCK_PROBE" || fail "cat-file classification never ran lock-free"
grep -q $'gh: pr close\tact\tfree' "$LOCK_PROBE" || fail "aged_pr_close did not run outside the lock"
actions_of pr-close | grep -q $'^pr-close\t108\t' || fail "probe run should close PR 108 (closed ticket)"
actions_of pr-close | grep -q $'^pr-close\t109\t' || fail "probe run should close PR 109 (deleted targets)"

# 110：正文可读 → 新 ticket 的意图正文就是这条 PR 正文（census 缺 body 不再变成字面 "null"）；
# 111：正文读失败 → 什么都不做（不开新票、不关 PR），留到下一轮重试。
printf '111\n' > "$DB/pr-body-unreadable"
jq --argjson add "[$(mk_pr 110 hand/5678 "$head_903" 9 main "hand follow-up" "hand pr body 110"),$(mk_pr 111 hand/6789 "$head_903" 9 main "hand body unreadable" "hand pr body 111")]" \
  '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp" && mv "$DB/prs.json.tmp" "$DB/prs.json"
tick_prs_changed # 上一轮的进程内 census 缓存作废：新加的 PR 要重新列表才可见
rm -f "$A/aged-pr-check.epoch"
creates_before="$(grep -c $'^issue-create\t' "$ACTIONS")"
run_aged
create_110="$(grep -F $'issue-create\t9004\t' "$ACTIONS")"
[[ "$create_110" == *"重做（旧 PR #110）：hand follow-up"* ]] || fail "no-issue new ticket title should come from the census row: $create_110"
[[ "$create_110" == *"hand pr body 110"* ]] || fail "no-issue new ticket body should be the on-demand PR body: $create_110"
[[ "$create_110" != *'"title"'* ]] || fail "intent body leaked the whole pr-view JSON instead of the body text: $create_110"
grep -q $'^pr-close\t110\t.*分类：仍需要' "$ACTIONS" || fail "PR 110 (body readable) should close as 仍需要"
[[ "$(grep -c $'^issue-create\t' "$ACTIONS")" == "$((creates_before + 1))" ]] \
  || fail "body-unreadable PR must not file a ticket: $(grep -c $'^issue-create\t' "$ACTIONS") creates, expected $((creates_before + 1))"
! grep -q $'^pr-close\t111\t' <(actions_of pr-close) || fail "body-unreadable PR 111 must stay open for the next round"
grep -q 'aged PR#111: pr view failed; retry next round' "$LOG" || fail "body-unreadable PR should log the retry message"

dispatch_start() { printf 'started\n' >> "$fixture/dispatch-started"; }
git -C "$root" checkout -q -b agent/issue-905 "$head_901"
git -C "$root" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m ahead
git -C "$root" checkout -q main
jq --argjson add "[$(mk_pr 214 agent/issue-905 "$head_901" 10 main "reserved close" "")]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
jq '.units += [{id:"pr-214",stage:"review-pending",pr:214,issue:905,branch:"agent/issue-905"}]' "$UNITS" > "$UNITS.tmp"
mv "$UNITS.tmp" "$UNITS"
tick_prs_changed
command unlink "$A/aged-pr-check.epoch"
RACE_PR=214 run_aged
grep -Fqx $'refill-held\t214' "$ACTIONS" || fail 'refill started a PR while its close was in flight'
grep -Fqx $'ci-held\t214' "$ACTIONS" || fail 'CI updated a PR while its close was in flight'
! grep -q '^refill-pushed' "$ACTIONS" || fail 'refill pushed to a PR while its close was in flight'
! grep -q '^ci-update' "$ACTIONS" || fail 'CI sent an update for a reserved PR'
[[ ! -e "$fixture/dispatch-started" ]] || fail 'reserved PR reached worker launch'

jq --argjson add "[$(mk_pr 213 agent/issue-914 "$head_903" 10 main "recover creation" "")]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
jq '. + [{number:914,state:"OPEN",title:"recover original",body:"original intent",labels:[{name:"ready-for-agent"},{name:"priority:high"}]}]' "$DB/issues.json" > "$DB/issues.json.tmp"
jq '.units += [{id:"issue-714",issue:714,stage:"blocked-external",blocked_on:213,dep_wait_delivery:213,history:[]}]' "$UNITS" > "$UNITS.tmp"
mv "$UNITS.tmp" "$UNITS"
mv "$DB/issues.json.tmp" "$DB/issues.json"
tick_prs_changed
command unlink "$A/aged-pr-check.epoch"
: > "$DB/lose-issue-create-response"
run_aged
replacement="$(jq -r '[.[] | select(.title | contains("旧 PR #213"))][0].number // empty' "$DB/issues.json")"
[[ "$replacement" =~ ^[0-9]+$ ]] || fail 'the simulated interrupted create did not create an issue'
jq -e --argjson n "$replacement" 'any(.[]; .number == $n and any(.labels[]?; .name == "on-hold") and all(.labels[]?; .name != "ready-for-agent"))' "$DB/issues.json" >/dev/null || fail 'replacement did not stay on hold before the old issue was retired'
jq -e '.units[] | select(.id == "issue-714") | .blocked_on == 213' "$UNITS" >/dev/null || fail 'interrupted creation changed the dependent before PR closure'
: > "$DB/lose-pr-close-response"
run_aged
jq -e 'any(.[]; .number == 213 and .state == "CLOSED")' "$DB/prs.json" >/dev/null || fail 'the interrupted close did not close the old PR'
jq -e '.units[] | select(.id == "issue-714") | .blocked_on == 213' "$UNITS" >/dev/null || fail 'the dependent changed before close recovery'
run_aged
jq -e --argjson n "$replacement" 'any(.[]; .number == 914 and .state == "CLOSED") and any(.[]; .number == $n and .state == "OPEN" and any(.labels[]?; .name == "ready-for-agent") and all(.labels[]?; .name != "on-hold")) and ([.[] | select(.title | contains("旧 PR #213"))] | length == 1)' "$DB/issues.json" >/dev/null || fail 'the next tick did not recover the interrupted issue creation without duplicating runnable work'
grep -q $'^pr-close\t213\t' "$ACTIONS" || fail 'the recovered replacement left the old PR open'
jq -e --argjson n "$replacement" 'any(.[]; .number == $n and any(.labels[]?; .name == "priority:high"))' "$DB/issues.json" >/dev/null || fail 'replacement did not carry the intent priority label'
jq -e --argjson n "$replacement" '.units[] | select(.id == "issue-714") | .blocked_on == $n and .dep_wait_delivery == $n' "$UNITS" >/dev/null || fail 'recovery did not repoint the dependent'
grep -q $'^issue-comment\t714\t.*#213.*#'"$replacement" "$ACTIONS" || fail 'recovery did not explain the repoint'

jq --argjson add "[$(mk_pr 114 agent/issue-905 "$head_901" 10 main "recover close" "")]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
jq '.units += [{id:"pr-114",stage:"review-pending",pr:114,issue:905,branch:"agent/issue-905"}]' "$UNITS" > "$UNITS.tmp"
mv "$UNITS.tmp" "$UNITS"
tick_prs_changed
command unlink "$A/aged-pr-check.epoch"
: > "$DB/lose-pr-close-response"
run_aged
run_aged
jq -e 'any(.units[]; .id == "pr-114" and .stage == "closed")' "$UNITS" >/dev/null || fail 'the next tick did not recover an interrupted PR close'

jq --argjson add "[$(mk_pr 115 agent/issue-905 "$head_901" 10 main "retry admission" "")]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
tick_prs_changed
command unlink "$A/aged-pr-check.epoch"
exec {admission_busy_fd}>"$A/.aged-pr-admission.lock"
flock -s "$admission_busy_fd"
AGED_PR_ADMISSION_WAIT_SECONDS=1 run_aged
[[ ! -e "$A/aged-pr-check.epoch" ]] || fail 'busy admission deferred the next attempt for the whole scan interval'
exec {admission_busy_fd}>&-
run_aged
grep -q $'^pr-close\t115\t' "$ACTIONS" || fail 'the next tick did not retry admission contention'

jq --argjson add "[$(mk_pr 116 agent/issue-905 "$head_901" 10 main "active self-check" "")]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
jq --argjson pid "$$" '.units += [{id:"pr-116",stage:"review-pending",pr:116,issue:905,branch:"agent/issue-905",self_check_pid:$pid}]' "$UNITS" > "$UNITS.tmp"
mv "$UNITS.tmp" "$UNITS"
tick_prs_changed
command unlink "$A/aged-pr-check.epoch"
run_aged
! grep -q $'^pr-close\t116\t' "$ACTIONS" || fail 'an active self-check lost its PR'
[[ ! -e "$A/aged-pr-check.epoch" ]] || fail 'an active self-check deferred retry for the whole scan interval'
jq '(.units[] | select(.id == "pr-116")) |= del(.self_check_pid)' "$UNITS" > "$UNITS.tmp"
mv "$UNITS.tmp" "$UNITS"
run_aged
grep -q $'^pr-close\t116\t' "$ACTIONS" || fail 'the next tick did not retry after the self-check finished'

jq --argjson add "[$(mk_pr 117 hand/1234 "$head_903" 10 main "linked hand PR" "hand work")]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
jq '. + [{number:917,state:"OPEN",title:"hand issue",body:"hand intent",labels:[{name:"ready-for-agent"}]}]' "$DB/issues.json" > "$DB/issues.json.tmp"
mv "$DB/issues.json.tmp" "$DB/issues.json"
jq '.units += [{id:"pr-117",stage:"review-pending",pr:117,issue:917,branch:"hand/1234"}]' "$UNITS" > "$UNITS.tmp"
mv "$UNITS.tmp" "$UNITS"
tick_prs_changed
command unlink "$A/aged-pr-check.epoch"
run_aged
jq -e 'any(.[]; .number == 917 and .state == "CLOSED") and any(.[]; (.title | contains("旧 PR #117")) and any(.labels[]?; .name == "ready-for-agent"))' "$DB/issues.json" >/dev/null || fail 'hand PR replacement left its linked issue runnable'

jq --argjson add "[$(mk_pr 119 agent/issue-905 "$head_901" 10 main "fair reservation" "")]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
tick_prs_changed
command unlink "$A/aged-pr-check.epoch"
parent_bash="$BASHPID"
blocking_admission() {
  : > "$fixture/reader-started"
  for _ in {1..200}; do aged_pr_admission_yield_requested && break; read -r -t 0.05 <> <(:) || :; done
  aged_pr_admission_yield_requested || return 1
  [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || :)" != "$parent_bash" ]] || : > "$fixture/writer-held-scheduler"
  if (unset AGED_PR_ADMISSION_FD; aged_pr_admission_run true); then : > "$fixture/reader-overtook-writer"; fi
  : > "$fixture/reader-yielded"
}
aged_pr_admission_run blocking_admission & reader_pid=$!
for _ in {1..100}; do [[ ! -e "$fixture/reader-started" ]] || break; read -r -t 0.05 <> <(:) || :; done
[[ -e "$fixture/reader-started" ]] || fail 'admission reader did not start'
run_aged
wait "$reader_pid" || fail 'admission reader never observed the waiting reservation'
[[ -e "$fixture/reader-yielded" && ! -e "$fixture/writer-held-scheduler" && ! -e "$fixture/reader-overtook-writer" ]] || fail 'reservation did not wait fairly outside the scheduler lock'
grep -q $'^pr-close\t119\t' "$ACTIONS" || fail 'waiting reservation did not proceed after admission yielded'

jq --argjson add "[$(mk_pr 118 agent/issue-918 "$head_903" 10 main "recover release" "")]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
jq '. + [{number:918,state:"OPEN",title:"release issue",body:"release intent",labels:[{name:"ready-for-agent"}]}]' "$DB/issues.json" > "$DB/issues.json.tmp"
mv "$DB/issues.json.tmp" "$DB/issues.json"
tick_prs_changed
command unlink "$A/aged-pr-check.epoch"
: > "$DB/lose-ready-response"
run_aged
released="$(jq -r '[.[] | select(.title | contains("旧 PR #118"))][0].number // empty' "$DB/issues.json")"
[[ "$released" =~ ^[0-9]+$ ]] || fail 'release fixture did not create a replacement'
jq --argjson n "$released" 'map(if .number == $n then .labels = [{name:"needs-advisor"}] else . end)' "$DB/issues.json" > "$DB/issues.json.tmp"
mv "$DB/issues.json.tmp" "$DB/issues.json"
run_aged
jq -e --argjson n "$released" 'any(.[]; .number == $n and any(.labels[]?; .name == "needs-advisor") and all(.labels[]?; .name != "ready-for-agent"))' "$DB/issues.json" >/dev/null || fail 'recovery overwrote a later issue stage'
[[ ! -e "$A/.aged-pr-reservations/pr-118.json" ]] || fail 'recovery retained a reservation after the replacement advanced'

jq --argjson add "[$(mk_pr 120 agent/issue-920 "$head_903" 10 main "recover closed release" "")]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
jq '. + [{number:920,state:"OPEN",title:"closed release issue",body:"release intent",labels:[{name:"ready-for-agent"}]}]' "$DB/issues.json" > "$DB/issues.json.tmp"
mv "$DB/issues.json.tmp" "$DB/issues.json"
tick_prs_changed
command unlink "$A/aged-pr-check.epoch"
: > "$DB/lose-ready-response"
run_aged
released_closed="$(jq -r '[.[] | select(.title | contains("旧 PR #120"))][0].number // empty' "$DB/issues.json")"
[[ "$released_closed" =~ ^[0-9]+$ ]] || fail 'closed-release fixture did not create a replacement'
jq --argjson n "$released_closed" 'map(if .number == $n then .state="CLOSED" else . end)' "$DB/issues.json" > "$DB/issues.json.tmp"
mv "$DB/issues.json.tmp" "$DB/issues.json"
run_aged
[[ ! -e "$A/.aged-pr-reservations/pr-120.json" ]] || fail 'recovery retained a reservation after the replacement closed'

aged_pr_batch_record() {
  jq -cn --argjson pr "$1" --arg since "$2" --arg title "$3" --arg head "$head_903" \
    '{pr:$pr,issue:0,branch:"agent/issue-903",head:$head,created:"2026-01-01T00:00:00Z",age:999,behind:999,action:"reopen",class:"仍需要",reason:"intent",title:$title,body:"batch intent",since:$since,replacement:null,pr_closed:false,issue_closed:false,unit_closed:false}'
}
jq --argjson add "[$(mk_pr 210 agent/issue-903 "$head_903" 10 main "batch retry" "") ]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
mkdir -p "$A/.aged-pr-reservations"
aged_pr_batch_record 210 2026-01-01T00:00:00Z 'batch retry' > "$A/.aged-pr-reservations/pr-210.json"
aged_pr_batch_record 210 2026-01-03T00:00:00Z 'batch retry' > "$A/.aged-pr-reservations/pr-211.json"
batch_lists_before="$(grep -c '^issue-list' "$ACTIONS" || true)"
batch_creates_before="$(grep -c $'^issue-create\t' "$ACTIONS" || true)"
AGED_PR_LIST_PROBE=1 aged_pr_recover
batch_lists_after="$(grep -c '^issue-list' "$ACTIONS" || true)"
batch_creates_after="$(grep -c $'^issue-create\t' "$ACTIONS" || true)"
[[ "$((batch_lists_after - batch_lists_before))" == 1 ]] || fail 'reopen recovery batch should share one issue-list read'
[[ "$((batch_creates_after - batch_creates_before))" == 1 ]] || fail 'a repeated reservation should reuse the replacement created earlier in the batch'
grep -q 'since=2026-01-01T00:00:00Z' <(grep '^issue-list' "$ACTIONS" | tail -n 1) || fail 'batch issue-list read should start at the oldest reservation'
batch_replacement="$(jq -r '[.[] | select(.title == "重做（旧 PR #210）：batch retry" and .state == "OPEN")][0].number // empty' "$DB/issues.json")"
[[ "$batch_replacement" =~ ^[0-9]+$ ]] || fail 'batch recovery did not retain its replacement issue'
[[ ! -e "$A/.aged-pr-reservations/pr-210.json" && ! -e "$A/.aged-pr-reservations/pr-211.json" ]] || fail 'successful repeated reservations were not retired'

jq --argjson add "[$(mk_pr 212 agent/issue-903 "$head_903" 10 main "unreadable issue list" "") ]" '. + $add' "$DB/prs.json" > "$DB/prs.json.tmp"
mv "$DB/prs.json.tmp" "$DB/prs.json"
unreadable_title='重做（旧 PR #212）：unreadable issue list'
jq --arg title "$unreadable_title" '. + [{number:9876,state:"OPEN",title:$title,body:"prior replacement",labels:[]}]' "$DB/issues.json" > "$DB/issues.json.tmp"
mv "$DB/issues.json.tmp" "$DB/issues.json"
aged_pr_batch_record 212 2026-01-05T00:00:00Z 'unreadable issue list' > "$A/.aged-pr-reservations/pr-212.json"
batch_lists_before="$(grep -c '^issue-list' "$ACTIONS" || true)"
batch_creates_before="$(grep -c $'^issue-create\t' "$ACTIONS" || true)"
: > "$DB/issue-list-unreadable"
AGED_PR_LIST_PROBE=1 aged_pr_recover
command unlink "$DB/issue-list-unreadable"
batch_lists_after="$(grep -c '^issue-list' "$ACTIONS" || true)"
batch_creates_after="$(grep -c $'^issue-create\t' "$ACTIONS" || true)"
[[ "$((batch_lists_after - batch_lists_before))" == 1 ]] || fail 'unreadable recovery batch should make only one issue-list read'
[[ "$batch_creates_after" == "$batch_creates_before" ]] || fail 'unreadable issue list must not create a duplicate replacement'
[[ -e "$A/.aged-pr-reservations/pr-212.json" ]] || fail 'unreadable issue list must leave its reservation for retry'
[[ "$(jq -r '.[] | select(.number == 212) | .state' "$DB/prs.json")" == OPEN ]] || fail 'unreadable issue list must leave the original PR open'
[[ "$(jq --arg title "$unreadable_title" '[.[] | select(.title == $title and .state == "OPEN")] | length' "$DB/issues.json")" == 1 ]] || fail 'unreadable issue list must not duplicate the prior replacement'

(
  source "$repo_root/engine/coord.sh"
  ZF_COORD=on
  coord_new_owner() { printf 'fixture-owner\n'; }
  coord_acquire() { [[ "$1" == issue-4242 ]]; }
  coord_release() { :; }
  coord_assert_owned() { [[ "$1" == ticket:issue-4242 && "${ZF_COORD_OWNER:-}" == fixture-owner ]]; }
  gh() { printf '%s\n' '{"number":4242,"state":"OPEN","labels":[{"name":"on-hold"}]}'; }
  scheduler_issue_complete_aged_release() { coord_assert_write_scope fixture && [[ "$1" == 4242 && "$2" == 118 ]]; }
  prn=118
  aged_pr_make_ready 4242 || fail 'replacement transition lacked its ticket coordination scope'
)

mkdir -p "$root/engine/night" "$MAIN_RED_DIR"
cat > "$root/engine/night/main-ci-recovery.sh" <<'SH'
printf x > "$ADMISSION_PROBE_STARTED"
while [[ ! -e "$ADMISSION_PROBE_RELEASE" ]]; do read -r -t 0.05 <> <(:) || :; done
printf 'fallback=fixture\n'
SH
export ADMISSION_PROBE_STARTED="$fixture/attribution-started" ADMISSION_PROBE_RELEASE="$fixture/attribution-release"
ZF_ENGINE_DIR="$root/engine" aged_pr_admission_run main_red_launch "$head_901" 123 1
for _ in {1..100}; do [[ ! -e "$ADMISSION_PROBE_STARTED" ]] || break; read -r -t 0.05 <> <(:) || :; done
[[ -e "$ADMISSION_PROBE_STARTED" ]] || fail 'attribution did not start'
exec {admission_probe_fd}>"$A/.aged-pr-admission.lock"
flock -x -n "$admission_probe_fd" || fail 'detached attribution kept the admission lock'
exec {admission_probe_fd}>&-
: > "$ADMISSION_PROBE_RELEASE"
jq '.units |= map(select(.id == "issue-701" or .id == "issue-702"))' "$UNITS" > "$fixture/waiters.json"
cp "$fixture/waiters.json" "$UNITS"
printf '%s\n' "$NOW_EPOCH" > "$A/dep-check.epoch"
printf '%s\n' '{"states":{"9001":{"state":"OPEN","labels":""},"701":{"state":"OPEN","labels":""},"702":{"state":"OPEN","labels":""}}}' > "$A/dep-check.cache.json"
release_dependency_blocks
jq -e '[.units[] | select(.id == "issue-701" or .id == "issue-702") | .stage == "blocked-external" and .blocked_on == 9001] | length == 2 and all' "$UNITS" >/dev/null || fail "refiled issue must hold both dependents while open"
jq '.units += [{"id":"issue-9001","issue":9001,"stage":"merged","history":[]}]' "$UNITS" > "$fixture/delivered.json"
cp "$fixture/delivered.json" "$UNITS"
release_dependency_blocks
jq -e '[.units[] | select(.id == "issue-701" or .id == "issue-702") | .stage == "implement-pending" and .blocked_on == null and .dep_wait_delivery == null] | length == 2 and all' "$UNITS" >/dev/null || fail "delivery of the refiled issue should release both dependents normally"

echo "aged-pr-lifecycle.test.sh: all assertions passed"
