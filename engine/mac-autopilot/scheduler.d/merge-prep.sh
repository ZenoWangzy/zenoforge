
declare -gA PR_BRANCH_WRITER_CACHE=()
pr_factory_identity_aliases() {
  local now
  now="$(date -u +%FT%TZ)" || return 1
  jqf -cn --arg now "$now" '
    [{email:"migration-safety-scratch@example.test",expires_at:"2027-02-01T00:00:00Z"}]
    | map(select(.expires_at > $now) | .email)
  '
}
scheduler_checkout_identity_reconcile() {
  local configured_name="$1" configured_email="$2" checkout_name checkout_email attempt config_scope=--local
  [[ -e "$ROOT/.git" ]] || return 0
  if [[ "$(git -C "$ROOT" config --bool --get extensions.worktreeConfig 2>/dev/null || true)" == true ]]; then
    config_scope=--worktree
  fi
  checkout_name="$(git -C "$ROOT" config --get user.name 2>/dev/null || true)"
  checkout_email="$(git -C "$ROOT" config --get user.email 2>/dev/null || true)"
  [[ "$checkout_name" == "$configured_name" && "$checkout_email" == "$configured_email" ]] && return 0
  say "factory=$ZF_FACTORY_NAME CHECKOUT-GIT-IDENTITY-MISMATCH; restoring configured checkout identity"
  mkdir -p "$A/alerts" 2>/dev/null || :
  printf '[%s] CHECKOUT-GIT-IDENTITY-MISMATCH restoring configured checkout identity\n' "$STAMP" >> "$A/alerts/events.md" 2>/dev/null || :
  for attempt in 1 2 3; do
    git -C "$ROOT" config "$config_scope" --replace-all user.name "$configured_name" || :
    git -C "$ROOT" config "$config_scope" --replace-all user.email "$configured_email" || :
    checkout_name="$(git -C "$ROOT" config --get user.name 2>/dev/null || true)"
    checkout_email="$(git -C "$ROOT" config --get user.email 2>/dev/null || true)"
    [[ "$checkout_name" == "$configured_name" && "$checkout_email" == "$configured_email" ]] && return 0
    (( attempt == 3 )) || sleep 1
  done
  say "factory=$ZF_FACTORY_NAME CHECKOUT-GIT-IDENTITY-RESTORE-FAILED; scheduler stopped"
  printf '[%s] CHECKOUT-GIT-IDENTITY-RESTORE-FAILED scheduler stopped\n' "$STAMP" >> "$A/alerts/events.md" 2>/dev/null || :
  return 1
}
BRANCH_OWNERSHIP_POLICY_VERSION=2
pr_branch_ownership_policy() {
  local factory_name="${1,,}" factory_email="${2,,}" state teammates factory_login factory_aliases owner repo
  state="$(hand_priority_state_file)" || return 1
  teammates="$(jqf -ce 'if type=="object" and ((.teammate_pr_authors // []) | type)=="array" and all((.teammate_pr_authors // [])[]; type=="string") then ((.teammate_pr_authors // []) | map(ascii_downcase)) else error("invalid teammate_pr_authors") end' "$state")" || return 1
  factory_login=""
  if [[ "$factory_email" == *@users.noreply.github.com ]]; then
    factory_login="${factory_email%@users.noreply.github.com}"
    factory_login="${factory_login##*+}"
  fi
  [[ -n "$factory_login" ]] || factory_login="$factory_name"
  factory_login="${factory_login,,}"
  factory_aliases="$(pr_factory_identity_aliases)" || return 1
  repo="${GH_REPO:-}"
  owner=""
  [[ "$repo" != */* ]] || owner="${repo%%/*}"
  jqf -cn --argjson teammates "$teammates" --argjson aliases "$factory_aliases" --arg owner "${owner,,}" --arg repo "$repo" --arg email "$factory_email" --arg login "$factory_login" \
    '{teammates:$teammates,owner:$owner,repo:$repo,factory_email:$email,factory_email_aliases:$aliases,factory_login:($login|ascii_downcase),owner_author:"commits"}'
}
pr_branch_ownership_status() {
  local pr="$1" expected="$2" configured_name="$3" configured_email="$4" pr_doc="${5:-}" policy teammates owner factory_email factory_aliases factory_login author live_owner head head_ref commits current_head commit_rows commit_count status
  policy="$(pr_branch_ownership_policy "$configured_name" "$configured_email")" || return 1
  teammates="$(jqf -c '.teammates' <<<"$policy")" || return 1
  owner="$(jqf -r '.owner // empty' <<<"$policy")" || return 1
  factory_email="$(jqf -r '.factory_email // empty' <<<"$policy")" || return 1
  factory_aliases="$(jqf -c '.factory_email_aliases // []' <<<"$policy")" || return 1
  factory_login="$(jqf -r '.factory_login // empty' <<<"$policy")" || return 1
  [[ -n "$pr_doc" ]] || pr_doc="$(gh api "repos/{owner}/{repo}/pulls/$pr" 2>/dev/null)" || return 1
  head="$(jqf -r '.head.sha // empty' <<<"$pr_doc")" || return 1
  head_ref="$(jqf -r '.head.ref // empty' <<<"$pr_doc")" || return 1
  author="$(jqf -r '.user.login // empty' <<<"$pr_doc")" || return 1
  live_owner="$(jqf -r '.base.repo.owner.login // empty' <<<"$pr_doc")" || return 1
  [[ "$head" =~ $SHA_RE && -n "$author" && -n "$live_owner" ]] || return 1
  [[ -z "$expected" || "$head" == "$expected" ]] || return 1
  [[ -z "$owner" || "${owner,,}" == "${live_owner,,}" ]] || return 1
  owner="${live_owner,,}"
  if jqf -e --arg login "${author,,}" --argjson teammates "$teammates" '($teammates | index($login)) != null' <<<null >/dev/null 2>&1; then
    printf 'teammate-owned\t%s\n' "$head"
    return 0
  fi
  commits="$(gh api --paginate "repos/{owner}/{repo}/pulls/$pr/commits?per_page=100" 2>/dev/null)" || return 1
  commit_rows="$(jqf -cs 'add // [] | map({sha:(.sha // ""),login:(.author.login // ""),committer_login:(.committer.login // ""),email:(.commit.author.email // ""),message:(.commit.message // ""),parent_shas:(.parents // [] | map(.sha // ""))}) | .[]' <<<"$commits")" || return 1
  commit_count="$(jqf -s 'length' <<<"$commit_rows")" || return 1; [[ "$commit_count" =~ ^[0-9]+$ ]] && (( commit_count > 0 && commit_count < 250 )) || return 1
  pr_doc="$(gh api "repos/{owner}/{repo}/pulls/$pr" 2>/dev/null)" || return 1
  current_head="$(jqf -r '.head.sha // empty' <<<"$pr_doc")" || return 1
  [[ "$current_head" == "$head" ]] || return 1
  status="$(jqf -sr --argjson teammates "$teammates" --argjson factory_aliases "$factory_aliases" --arg owner "$owner" --arg factory_email "$factory_email" --arg factory_login "$factory_login" --arg head_ref "$head_ref" '
    def commit_login:
      ((.login // "") | ascii_downcase) as $login
      | if $login != "" then $login else
          ((.email // "") | ascii_downcase | split("@")[0] | if contains("+") then split("+")[-1] else . end)
        end;
    def factory_authored:
      ((.email // "") | ascii_downcase) as $email
      | $email == $factory_email or (($factory_aliases | index($email)) != null)
        or ($factory_login != "" and (commit_login == $factory_login));
    def update_branch_merge($owned_heads):
      . as $commit
      | ($commit.message // "") as $message
      | ($message | capture("^Merge branch \u0027(?<base>[^\u0027]+)\u0027 into (?<head>.+)$")? // {}) as $merge
      | ($commit.parent_shas // []) as $parents
      | ($head_ref != "") and (($commit.committer_login // "") | ascii_downcase) == "web-flow"
        and ($merge.base // "") != "" and ($merge.head // "") == $head_ref
        and ($parents | length) == 2 and $parents[0] != ""
        and (($owned_heads | index($parents[0])) != null);
    . as $commits
    | (reduce range(0; ($commits | length)) as $i (
        {owned_heads:[],later_logins:[]};
        . as $previous
        | $commits[$i] as $commit
        | if ($commit | factory_authored) then
            .later_logins = []
            | if $commit.sha != "" then .owned_heads += [$commit.sha] else . end
          elif ($commit | update_branch_merge($previous.owned_heads)) then
            .later_logins = []
            | if $commit.sha != "" then .owned_heads += [$commit.sha] else . end
          else .later_logins += [($commit | commit_login)] end
      )) as $ownership
    | if any($ownership.later_logins[]; . as $login | $login == $owner or (($teammates | index($login)) != null)) then "teammate-owned"
      elif any($ownership.later_logins[]; . != $factory_login) then "unknown"
      else "factory-owned" end
  ' <<<"$commit_rows")" || return 1
  [[ "$status" == teammate-owned || "$status" == factory-owned ]] || return 1
  printf '%s\t%s\n' "$status" "$head"
}
pr_branch_writer_gate() {
  local id="${1:-}" pr="${2:-}" expected="${3:-}" policy policy_hash result status head cache_key log_dir log_marker repo_hash pr_doc author live_owner owner teammates
  [[ "$pr" =~ ^[1-9][0-9]*$ ]] || { say "branch ownership unavailable PR#${pr:-unknown}; branch write refused"; return 1; }
  [[ "$expected" =~ $SHA_RE ]] || expected=""
  policy="$(pr_branch_ownership_policy "$ZF_AGENT_GIT_USER_NAME" "$ZF_AGENT_GIT_USER_EMAIL")" || { say "branch ownership unavailable PR#$pr head=${expected:-unknown}; branch write refused"; return 1; }
  policy_hash="$(printf '%s\n%s\n' "$BRANCH_OWNERSHIP_POLICY_VERSION" "$policy" | sha256sum | awk '{print $1}')" || return 1
  pr_doc="$(gh api "repos/{owner}/{repo}/pulls/$pr" 2>/dev/null)" || { say "branch ownership unavailable PR#$pr head=${expected:-unknown}; branch write refused"; return 1; }
  head="$(jqf -r '.head.sha // empty' <<<"$pr_doc")"; author="$(jqf -r '.user.login // empty' <<<"$pr_doc")"; live_owner="$(jqf -r '.base.repo.owner.login // empty' <<<"$pr_doc")"
  owner="$(jqf -r '.owner // empty' <<<"$policy")"; teammates="$(jqf -c '.teammates' <<<"$policy")"
  [[ "$head" =~ $SHA_RE && -n "$author" && -n "$live_owner" && ( -z "$expected" || "$head" == "$expected" ) \
    && ( -z "$owner" || "${owner,,}" == "${live_owner,,}" ) ]] \
    || { say "branch ownership unavailable PR#$pr expected=${expected:-unknown} actual=${head:-unknown}; branch write refused"; return 1; }
  expected="$head"
  if jqf -e --arg login "${author,,}" --argjson teammates "$teammates" '($teammates | index($login)) != null' <<<null >/dev/null 2>&1; then
    status=teammate-owned
  elif [[ -n "$id" && "$(unit_field "$id" '.branch_writer_checked_head // empty')" == "$expected" \
      && "$(unit_field "$id" '.branch_writer_checked_policy // empty')" == "$policy_hash" ]]; then
    [[ "$(unit_field "$id" '.branch_writer_teammate_owned // false')" == true ]] && status=teammate-owned || status=factory-owned
  fi
  cache_key="$pr:${expected:-unknown}:$policy_hash"
  if [[ -z "${status:-}" && -n "${PR_BRANCH_WRITER_CACHE[$cache_key]+cached}" ]]; then
    status="${PR_BRANCH_WRITER_CACHE[$cache_key]}"
  fi
  if [[ -z "${status:-}" ]]; then
    result="$(pr_branch_ownership_status "$pr" "$expected" "$ZF_AGENT_GIT_USER_NAME" "$ZF_AGENT_GIT_USER_EMAIL" "$pr_doc")" || result=""
    status="${result%%$'\t'*}"
    head="${result#*$'\t'}"
    [[ "$head" =~ $SHA_RE ]] || head="$expected"
  fi
  if [[ "$status" == factory-owned ]]; then
    PR_BRANCH_WRITER_CACHE["$pr:$head:$policy_hash"]=factory-owned
    if [[ -n "$id" ]]; then
      set_unit "$id" ".branch_writer_checked_head=$(js "$head") | .branch_writer_checked_policy=$(js "$policy_hash") | .branch_writer_teammate_owned=false" || return 1
    fi
    return 0
  fi
  if [[ "$status" == teammate-owned ]]; then
    PR_BRANCH_WRITER_CACHE["$pr:$head:$policy_hash"]=teammate-owned
    if [[ -n "$id" ]]; then
      set_unit "$id" ".branch_writer_checked_head=$(js "$head") | .branch_writer_checked_policy=$(js "$policy_hash") | .branch_writer_teammate_owned=true" || return 1
    fi
    repo_hash="$(jqf -r '.repo' <<<"$policy" | sha256sum | awk '{print $1}')"
    log_dir="$A/.teammate-owned-pr-heads/$repo_hash/$pr"; log_marker="$log_dir/$head"
    if mkdir -p "$log_dir" && mkdir "$log_marker" 2>/dev/null; then say "teammate-owned PR#$pr head=$head"
    elif [[ ! -d "$log_marker" ]]; then say "teammate-owned PR#$pr head=$head (log persistence unavailable)"; fi
    return 1
  fi
  say "branch ownership unavailable PR#$pr head=${head:-${expected:-unknown}}; branch write refused"
  return 1
}
pr_branch_writer_gate_for_branch() {
  local id="${1:-}" branch="${2:-}" expected="${3:-}" pr row census_head
  pr=""; [[ -z "$id" ]] || pr="$(unit_field "$id" '.pr // empty')"
  if [[ "$pr" =~ ^[1-9][0-9]*$ ]]; then pr_branch_writer_gate "$id" "$pr" "$expected"; return $?; fi
  [[ -n "$branch" ]] || { say "branch ownership unavailable unit=${id:-unknown} branch=unknown; branch write refused"; return 1; }
  tick_prs_prime || { say "branch ownership unavailable unit=${id:-unknown} branch=$branch; branch write refused"; return 1; }
  [[ -n "${TICK_PRS:-}" ]] || { say "branch ownership unavailable unit=${id:-unknown} branch=$branch; branch write refused"; return 1; }
  row="$(jqf -r --arg branch "$branch" '
    [.[] | select(.headRefName == $branch)]
    | if length == 0 then "" elif length == 1 then [.[0].number, (.[0].headRefOid // "")] | @tsv else error("ambiguous branch PR") end
  ' <<<"$TICK_PRS")" || { say "branch ownership unavailable unit=${id:-unknown} branch=$branch; branch write refused"; return 1; }
  [[ -n "$row" ]] || return 0
  IFS=$'\t' read -r pr census_head <<<"$row"
  [[ "$pr" =~ ^[1-9][0-9]*$ && "$census_head" =~ $SHA_RE ]] \
    || { say "branch ownership unavailable unit=${id:-unknown} branch=$branch; branch write refused"; return 1; }
  if [[ -n "$expected" && "$expected" != "$census_head" ]]; then
    say "branch ownership unavailable PR#$pr branch=$branch expected=$expected census=$census_head; branch write refused"
    return 1
  fi
  pr_branch_writer_gate "$id" "$pr" "${expected:-$census_head}"
}

pr_behind_main() { # pr head → 0 = head 不含当前 origin/main
  git -C "$ROOT" fetch -q origin "refs/pull/$1/head" 2>/dev/null || return 1
  [[ "$(git -C "$ROOT" rev-parse --verify 'FETCH_HEAD^{commit}' 2>/dev/null)" == "$2" ]] || return 1
  ! git -C "$ROOT" merge-base --is-ancestor refs/remotes/origin/main "$2" 2>/dev/null
}
# head 是 approved 与 main 某提交的干净两亲合并（GitHub update-branch 的产物）：PR 自身改动没变，批准沿用，不再全量复审。
approval_carries() { # pr approved head
  local p1 p2 extra tree
  git -C "$ROOT" fetch -q origin "refs/pull/$1/head" 2>/dev/null || return 1
  [[ "$(git -C "$ROOT" rev-parse --verify 'FETCH_HEAD^{commit}' 2>/dev/null)" == "$3" ]] || return 1
  read -r _ p1 p2 extra <<<"$(git -C "$ROOT" rev-list --parents -n1 "$3" 2>/dev/null)"
  [[ "$p1" == "$2" && "$p2" =~ $SHA_RE && -z "$extra" ]] || return 1
  # update-branch merges GitHub's newest main, which the local origin/main may not have yet (10-28: every carry
  # after a fresh merge went stale, costing a rereview + self-check + CI per main advance).
  git -C "$ROOT" merge-base --is-ancestor "$p2" refs/remotes/origin/main 2>/dev/null \
    || { git -C "$ROOT" fetch -q origin refs/heads/main 2>/dev/null && git -C "$ROOT" merge-base --is-ancestor "$p2" FETCH_HEAD 2>/dev/null; } \
    || return 1
  tree="$(git -C "$ROOT" merge-tree --write-tree "$p1" "$p2" 2>/dev/null)" || return 1
  [[ "$tree" == "$(git -C "$ROOT" rev-parse "$3^{tree}" 2>/dev/null)" ]]
}

# ---------- 3. 串行 merge queue + 合并后 exact-SHA suites 验证 ----------
main_red_launch() { # sha run-id attempt → 后台写 $MAIN_RED_DIR/<sha>.report，一行 culprit=… 或 fallback=…
  local sha="$1" run="$2" attempt="$3" report="$MAIN_RED_DIR/$1.report"
  [[ -f "${ZF_ENGINE_DIR:-$ROOT/engine}/night/main-ci-recovery.sh" ]] || { echo "fallback=worker-missing" > "$report"; return 0; }
  ({ ! declare -F aged_pr_admission_child_close >/dev/null || aged_pr_admission_child_close; } && cd "$ROOT" && exec setsid timeout -k 5 330 bash -c '
    out="$(ZF_REPO_DIR="$1" bash "$1/engine/night/main-ci-recovery.sh" attribute-red "$2" "$3" "$4" 2>/dev/null | tail -n 1)"
    printf "%s\n" "${out:-fallback=attribution-failed}" > "$5.tmp" && mv "$5.tmp" "$5"' _ "$ROOT" "$run" "$attempt" "$sha" "$report") > /dev/null 2>&1 < /dev/null &
  printf '%s\n' "$!" > "$MAIN_RED_DIR/$sha.started"
}
main_red_start() { : > "$MAIN_RED_DIR/$1.started"; main_red_launch "$@"; }
main_red_attribution() {
  local sha="$1" run="$2" attempt="$3" dir="$MAIN_RED_DIR" report line culprit suite started pid started_epoch
  MAIN_RED_REVERTED=0; MAIN_RED_PENDING=0
  [[ "$sha" =~ $SHA_RE && "$run" =~ ^[0-9]+$ && "$attempt" =~ ^[1-9][0-9]*$ ]] || return 0
  report="$dir/$sha.report"
  started="$dir/$sha.started"
  mkdir -p "$dir" || return 0
  if [[ -e "$dir/$sha.reverted" ]]; then MAIN_RED_REVERTED=1; return 0; fi
  [[ ! -e "$dir/$sha.revert-failed" ]] || return 0
  if [[ ! -e "$started" && ! -s "$report" ]]; then
    main_red_start "$sha" "$run" "$attempt"
    say "main red $sha run=$run attempt=$attempt: reproduction started"
  fi
  if [[ ! -s "$report" ]]; then
    pid="$(head -n 1 "$started" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
      MAIN_RED_PENDING=1
      return 0
    fi
    started_epoch="$(stat -c %Y "$started" 2>/dev/null || echo 0)"
    if (( NOW_EPOCH - started_epoch >= 420 )) && [[ ! -s "$report" ]]; then
      main_red_start "$sha" "$run" "$attempt"
      say "main red $sha run=$run attempt=$attempt: stale attribution restarted"
    fi
    if [[ ! -s "$report" ]]; then
      started_epoch="$(stat -c %Y "$started" 2>/dev/null || echo 0)"
      (( NOW_EPOCH - started_epoch < 420 )) && MAIN_RED_PENDING=1
      return 0
    fi
  fi
  [[ ! -e "$dir/$sha.attributed" ]] || return 0
  line="$(head -n 1 "$report")"
  [[ "$line" == culprit=* ]] || return 0
  culprit="${line#culprit=}"; culprit="${culprit%% *}"
  suite="${line#*suite=}"; suite="${suite%% *}"
  [[ "$culprit" =~ $SHA_RE ]] || return 0
  : > "$dir/$sha.attributed"
  say "main red $sha: culprit $culprit failed $suite; repair continues through the PR lane"
}

ci_classify_run() { # exact run metadata + failed-step logs; retry budget is deliberately separate
  local run="$1" expected_sha="$2" run_sha status conclusion failed_log failed_checks judge_input judge_output judged_class
  CI_CLASS=unknown; CI_RUN_ID="$(jqf -r '.databaseId // empty' <<<"$run")"
  CI_RUN_ATTEMPT="$(jqf -r '.attempt | select(type=="number" and .>0 and floor==.)' <<<"$run")"
  run_sha="$(jqf -r '.headSha // empty' <<<"$run")"
  status="$(jqf -r '.status // empty' <<<"$run")"
  conclusion="$(jqf -r '.conclusion // empty' <<<"$run")"
  CI_REASON="$(main_gate_workflow) ${status:-missing}/${conclusion:-no-verdict} on $expected_sha"
  [[ "$run_sha" == "$expected_sha" && "$expected_sha" =~ ^[0-9a-f]{40}$ ]] || return 0
  [[ "$status" == completed ]] || return 0
  if [[ "$conclusion" == success ]]; then CI_CLASS=pass; return 0; fi
  # Cancelled, timed out, skipped and missing verdicts do not establish a regression.
  [[ "$conclusion" == failure && "$CI_RUN_ID" =~ ^[0-9]+$ ]] || return 0
  # check-runs 按 SHA 汇总该提交最新的失败检查名；读不出来只少一段文本，不影响分类。
  failed_checks="$(main_red_failed_checks "$expected_sha" 2>/dev/null | jqf -r '.[]?' 2>/dev/null | sort -u | paste -sd ';' - || true)"
  if [[ -n "$failed_checks" ]]; then CI_REASON="$CI_REASON; failing checks: $failed_checks"; fi
  if [[ ! "$CI_RUN_ATTEMPT" =~ ^[1-9][0-9]*$ ]]; then
    CI_REASON="$CI_REASON; run attempt unavailable, supervisor reconciliation required"
    return 0
  fi
  if ! failed_log="$(gh run view "$CI_RUN_ID" --attempt "$CI_RUN_ATTEMPT" --log-failed 2>/dev/null)"; then
    CI_REASON="$CI_REASON; failed logs unavailable"
    return 0
  fi
  CI_CLASS="$(printf '%s\n' "$failed_log" | python3 -c '
import re, sys
lines = sys.stdin.read().splitlines()
code = re.compile(r"FAILED suite=|\bnot ok \d+(?:\s|$)|(?:^|\s)(?-i:FAIL|FAILED)\s+\S|\b(?:AssertionError|SyntaxError|ReferenceError)\b|\berror TS\d+:|\b(?:Tests?|Suites?):[^\n]*\b[1-9]\d* failed\b|\b[1-9]\d* (?:tests?|suites?) (?:failed|failing)\b|\btest(?: case)? timed out", re.I)
network = re.compile(r"gnutls|curl: \((?:5|6|7|18|28|35|52|55|56|60)\)|could not resolve (?:host|proxy)|ECONNRESET|ETIMEDOUT|EAI_AGAIN|connection (?:reset|timed out)|failed to connect to|couldn.?t connect to|network is unreachable|TLS connection was non-properly terminated", re.I)
failed = re.compile(r"\b(?:fatal|error|failed|failure|exception)\b|timed out|##\[error\]", re.I)
wrapper = re.compile(r"(?:Error: )?Process completed with exit code \d+\.?$|The process .+ failed with exit code \d+\.?$", re.I)
suite_timeout = re.compile(r"FAILED suite=\S+.* timed out after \d+s\s*$", re.I)
if any(code.search(suite_timeout.sub("", line)) for line in lines):
    print("code")
elif any(network.search(line) or suite_timeout.search(line) for line in lines) and not any(failed.search(line) and not network.search(line) and not suite_timeout.search(line) and not wrapper.search(line) for line in lines):
    print("infra")
else:
    print("unknown")
')"
  [[ "$CI_CLASS" == infra || "$CI_CLASS" == code ]] || CI_CLASS=unknown
  judge_input="$(jqf -cn --arg event_id "ci:$CI_RUN_ID:$CI_RUN_ATTEMPT" \
    --arg current "$CI_CLASS" --arg sha "$expected_sha" \
    --arg failedLog "$(tail -c 12000 <<<"$failed_log")" \
    '{event_id:$event_id,currentDecision:$current,sha:$sha,failedLog:$failedLog}')"
  judge_output=""
  if [[ -n "${TYPESAFE_API_KEY:-}${TYPESAFE_ENV_FILE:-}" ]]; then
    judge_output="$(printf '%s\n' "$judge_input" | bash "${ZF_ENGINE_DIR:-$ROOT/engine}/ts-judge.sh" ci-failure 2>/dev/null || true)"
  fi
  judged_class="$(jqf -r 'select(.status=="answered" and .adopted==true) | .decision // empty' <<<"$judge_output" 2>/dev/null || true)"
  case "$judged_class" in
    code|infra|flaky) CI_CLASS="$judged_class" ;;
  esac
}

ci_failure_retry_status() { # exact SHA, current run, existing reservation (null if unused)
  local sha="$1" run="$2" reserved="$3"
  CI_RETRY_ACTION=hold; CI_RETRY_RECORD=""
  if [[ ! "$CI_RUN_ID" =~ ^[0-9]+$ || ! "${CI_RUN_ATTEMPT:-}" =~ ^[1-9][0-9]*$ ]] \
    || ! jqf -e --arg sha "$sha" '.headSha==$sha and .status=="completed" and .conclusion=="failure"' <<<"$run" >/dev/null; then
    CI_REASON="$CI_REASON; retry identity unavailable, supervisor reconciliation required"
    return 0
  fi
  if [[ "$reserved" == null ]]; then
    CI_RETRY_RECORD="$(jqf -cn --arg sha "$sha" --arg wf "$(main_gate_workflow)" --arg run "$CI_RUN_ID" --argjson attempt "$CI_RUN_ATTEMPT" --arg at "$STAMP" \
      '{sha:$sha,workflow:$wf,run_id:$run,attempt:$attempt,requested_at:$at}')"
    CI_RETRY_ACTION=request
  elif jqf -e --arg sha "$sha" --arg run "$CI_RUN_ID" --arg wf "$(main_gate_workflow)" --argjson attempt "$CI_RUN_ATTEMPT" '
    type=="object" and .sha==$sha and .workflow==$wf and (.run_id|tostring)==$run
    and (.attempt | type=="number" and .>0 and floor==.) and .attempt < $attempt
  ' <<<"$reserved" >/dev/null 2>&1; then
    # Server evidence reconciles even an unconfirmed rerun request; polling the old red does not.
    CI_RETRY_ACTION=observed
    CI_REASON="$CI_REASON; later completed attempt $CI_RUN_ATTEMPT observed after the reserved rerun (1/1)"
  else
    CI_REASON="$CI_REASON; retry already reserved (1/1), no proven later attempt; supervisor reconciliation required"
  fi
}

# 失败只有 per-suite 超时、没有任何 not ok：CI 机负载导致（2026-10-20 land-queue.test.sh 在 492s 上限被杀，
# 把产品 PR #3859 白白回退）。按基础设施处理：重跑一次失败 job，不回退、不当代码裁决。
suites_timeout_only() { # log-failed text
  grep -qE 'FAILED suite=.* timed out after' <<<"$1" || return 1
  ! grep -qE 'not ok [0-9]+ -' <<<"$1" && ! grep -E 'FAILED suite=' <<<"$1" | grep -vq 'timed out after'
}

# main 门禁读 run 的工作流名由仓库配置 merge_gate.main_workflow 指定；未配置保持 "Pipeline suites"。
main_gate_workflow() { # → 门禁取 main run 的工作流名（gh run list --workflow 的实参）
  local w
  w="$(jqf -r '.merge_gate.main_workflow // "" | select(type == "string") | gsub("^\\s+|\\s+$"; "") | select(length > 0)' <<<"${CFG:-}" 2>/dev/null)" || w=""
  printf '%s\n' "${w:-Pipeline suites}"
}

# main-suites 门禁的仓库适用性：流水线套件已迁至 Zenoforge 的 merge-pr/engine shards；没有
# pipeline-suites.yml 的仓库无法产生这项门禁的 verdict。merge_gate.pipeline_suites=off
# 显式退役；auto（默认）以 origin/main 是否还有该工作流为准（与 land-direct-main 落地派发同一检查）——
# 还有的仓库照旧门禁，没有的退役并只告警一次。origin/main 读不出来算没有退役证据，保持原门禁。
# 配置了替代门禁工作流（merge_gate.main_workflow ≠ Pipeline suites）的仓库不随 pipeline-suites.yml 的消失
# 退役：操作者已点名接替者；该工作流若也不在了，gh run list 不返 run，走既有 missing 处理（GATE unknown、
# 流水线 PR 挂起），而不是退役后的静默放行。
merge_gate_suites_active() { # → 0=门禁适用本仓库；非 0=退役（MERGE_GATE_SUITES_NOTE 为一次性告警文本）
  MERGE_GATE_SUITES_NOTE=""
  if [[ "$(jqf -r '.merge_gate.pipeline_suites // "auto"' <<<"${CFG:-}" 2>/dev/null)" == off ]]; then
    MERGE_GATE_SUITES_NOTE="GATE pipeline-suites retired by config (merge_gate.pipeline_suites=off); pipeline PRs merge on their own head checks, main CI verifies after merge"
    return 1
  fi
  [[ "$(main_gate_workflow)" == "Pipeline suites" ]] || return 0
  git -C "$ROOT" rev-parse -q --verify refs/remotes/origin/main >/dev/null 2>&1 || return 0
  git -C "$ROOT" cat-file -e "refs/remotes/origin/main:.github/workflows/pipeline-suites.yml" 2>/dev/null && return 0
  MERGE_GATE_SUITES_NOTE="GATE pipeline-suites retired: .github/workflows/pipeline-suites.yml absent from origin/main, no suites verdict can arrive; pipeline PRs merge on their own head checks, main CI verifies after merge; restore the workflow or set merge_gate.pipeline_suites in config if this is unexpected"
  return 1
}

# 门禁候选：从 origin/main HEAD 往回，直到第一个非 [skip ci] 提交为止（含）。
# [skip ci] 提交通常没有 suites run（L7），但 land-direct-main 会为落地提交手动派发一次，有 run 就用它。
pipeline_path_re() { # pipeline-suites.yml 的 paths → 正则（** 任意，* 不跨目录）
  # 替代门禁工作流按 push 触发、每个 main 提交都有 run：没有 suites 路径过滤，eval 链停在第一个非 [skip ci] 提交。
  [[ "$(main_gate_workflow)" == "Pipeline suites" ]] || return 0
  sed -n "/^  pull_request:/,/^  [a-z_]*:\$/p" "$ROOT/.github/workflows/pipeline-suites.yml" 2>/dev/null \
    | sed -nE "s/^ *- '([^']+)'.*/\\1/p" \
    | sed -E 's/[.]/\\./g; s/[*][*]/@@/g; s/[*]/[^\/]*/g; s/@@/.*/g; s/^/^/; s/$/$/' | paste -sd'|'
}
gate_eval_sha() {
  # 只看最新的「非 [skip ci]」提交会让流水线 PR 饿死：产品合并频繁，最新提交的套件总在排队（2026-10-20 #3857/#3862/#3868 等 4–15 小时）。
  # 产品提交不改流水线路径，旧提交的套件结论对它仍然成立：一直往前走，直到第一个改了流水线路径的非 [skip ci] 提交（含）。
  local sha re
  re="$(pipeline_path_re)"
  for sha in $(git -C "$ROOT" log -n 30 --format=%H refs/remotes/origin/main 2>/dev/null); do
    printf '%s\n' "$sha"
    git -C "$ROOT" log -1 --format=%B "$sha" | grep -qiE '\[(skip ci|ci skip|no ci|skip actions|actions skip)\]' && continue
    [[ -n "$re" ]] && ! git -C "$ROOT" diff-tree --no-commit-id --name-only -r "$sha" 2>/dev/null | grep -qE "$re" && continue
    return 0
  done
}
main_suites_load() {
  [[ "$MAIN_SUITES_RUNS_LOADED" != true ]] || return 0
  MAIN_SUITES_RUNS_LOADED=true
  local query_seconds started=$SECONDS
  MAIN_SUITES_RUNS="$(gh_run_list_cached --workflow "$(main_gate_workflow)" --branch main --limit 100)" || MAIN_SUITES_RUNS=""
  jqf -e 'type=="array"' <<<"$MAIN_SUITES_RUNS" >/dev/null || MAIN_SUITES_RUNS=""
  query_seconds=$((SECONDS - started))
  (( query_seconds < 2 )) || say "merge detail main_suites_query=${query_seconds}s"
}
suites_run_for() { # sha → 该提交最新一次 Pipeline suites run（JSON，无则空）
  main_suites_load
  [[ -n "$MAIN_SUITES_RUNS" ]] || return 0
  jqf --arg sha "$1" 'map(select(.headSha==$sha)) | sort_by(.createdAt) | last // empty' <<<"$MAIN_SUITES_RUNS"
}

gate_note() { # 门禁状态只在变化时写 alerts/gate.md，避免每拍刷屏触发 bell
  local last="$A/.gate-last"
  [[ "$(cat "$last" 2>/dev/null)" == "$1" ]] && return 0
  echo "[$STAMP] $1" >> "$A/alerts/gate.md"
  printf '%s\n' "$1" > "$last"
}

retry_blocked_units() { # BLOCK 只在 head 变了，或 main 已推进且该单元尚未因此重评过时重派
  local id pr head reviewed blocked_main retries
  tick_prs_prime
  while IFS=$'\t' read -r id pr reviewed blocked_main retries; do
    [[ -n "$id" && -n "$pr" ]] || continue
    head="$(tick_pr_head "$pr")"
    [[ "$head" =~ $SHA_RE ]] || continue
    if [[ "$head" != "$reviewed" ]]; then
      set_unit "$id" "$(hist block-retry "head moved to $head") | .stage=\"rereview-pending\""
      say "blocked unit=$id head moved -> rereview-pending"
    elif [[ "$blocked_main" != "$MAIN_HEAD" ]] && (( retries < 1 )); then
      set_unit "$id" "$(hist block-retry "main moved to $MAIN_HEAD") | .stage=\"review-pending\" | .block_retries=$((retries+1))"
      say "blocked unit=$id main moved -> one fresh review"
    fi
  done < <(jqf -r '.units[] | select(.stage=="blocked-external" and .blocked_on == null and .size_recut_pending != true and ((.note // "") | contains("CONFLICTED") | not)) | [.id, (.pr // "" | tostring), (.reviewed_sha // ""), (.blocked_main_sha // ""), (.block_retries // 0 | tostring)] | @tsv' "$UNITS")
}

# 2026-11-08 PR#5707: run-release.test.sh tests were red on main and fixed at 11491f2f88; PRs whose base lacks the fix stayed red
# and nothing rebased them (head ran update-branch by hand on 4). A ready-to-merge PR with a completed failed check that is behind
# main and mergeable gets one server-side update-branch before any repair, rerun or wait: a stale base is refreshed before we spend a
# repair on it. The original .behind_main_hops key tracked failed-check sets because update-branch changes the head, so a head-SHA key
# could not stop a loop; a red on the new head then took the existing paths.
# 2026-11-17 PR#6620 took three update-branch hops in 81 minutes; all three update-on-failure paths now share one hop per fresh review approval.
ci_stale_base_hop_available() { # id
  jq -e --arg id "$1" '
    any(.units[]; .id == $id and
      (if (.stale_base_hop_used | type) == "boolean" then .stale_base_hop_used == false
       else
         (.history // []) as $history
         | ([$history | to_entries[] | select(.value.stage == "review-approve") | .key] | max // -1) as $approval
         | all($history | to_entries[] | select(.key > $approval);
             .value.stage | IN("ci-red-update-branch", "ci-red-behind-main-update", "ci-stale-base-update") | not)
       end))
  ' "$UNITS" >/dev/null 2>&1
}
ci_red_behind_main_hop() { # id pr head fails-csv -> 0 = branch updated
  [[ -n "$4" ]] || return 1
  ci_stale_base_hop_available "$1" || return 1
  pr_behind_main "$2" "$3" || return 1
  [[ "$(tick_pr_mergeable "$2")" == MERGEABLE ]] || return 1
  ci_update_branch "$2" "$3" || return 1
  set_unit "$1" "$(hist ci-red-behind-main-update "$4 failed on a head behind main $MAIN_HEAD") | .stale_base_hop_used=true | .ci_rerun_sha=$(js "$3")"
  say "merge skipped PR#$2 (check failed: $4; head behind main, stale base) -> update-branch at $3, CI reruns once"
}
