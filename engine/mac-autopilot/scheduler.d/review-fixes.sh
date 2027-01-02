reviewer_git_name() { printf 'Zenoforge reviewer (%s/%s)' "$1" "$2"; }
reviewer_git_email() { printf 'zenoforge-reviewer@users.noreply.github.com'; }
reviewer_git_identity_configure() { # worktree provider model
  local dir="$1" provider="$2" model="$3"
  [[ -n "$dir" ]] && git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
  git -C "$dir" config user.name "$(reviewer_git_name "$provider" "$model")" \
    && git -C "$dir" config user.email "$(reviewer_git_email)"
}

review_fix_refusal_report() { # parsed findings reason unit head → report basename
  local parsed="$1" reason="$2" unit="$3" head="$4" safe_id out block
  safe_id="$(tr -c 'A-Za-z0-9._-' '-' <<<"$unit" | sed 's/-$//')"
  out="review-fix-refused-${safe_id}-${head:0:12}.md"
  if [[ -n "$parsed" ]]; then
    block="$(jq -c --rawfile reason <(printf '%s' "$reason") '
      .findings |= (if any(.[]; .status=="fixed-in-review") then
        map(if .status=="fixed-in-review" then
          .status="open"
          | .summary=((.summary // .id) + " Reviewer fix refused: " + $reason)
          | .rerun_command="push the fix commit and wait for PR CI"
          | .rerun_output=$reason
          | del(.commit_sha,.test)
        else . end)
      else . + [{id:"RF1",severity:"P1",file:"review-fix",line:1,rule:"Review fix gate",status:"open",
        summary:("Reviewer changed the PR head outside the in-review fix contract: " + $reason),
        introduced_by:"candidate",base_evidence:"The reviewed head did not contain this commit.",
        rerun_command:"push the fix commit and wait for PR CI",rerun_output:$reason}]
      end) | {findings:.findings,dispositions:[]}' <<<"$parsed")" || return 1
  else
    block="$(jq -cn --rawfile reason <(printf '%s' "$reason") '{findings:[{id:"RF1",severity:"P1",file:"review-fix",line:1,rule:"Review fix gate",status:"open",
      summary:("Reviewer changed the PR head outside the in-review fix contract: " + $reason),
      introduced_by:"candidate",base_evidence:"The reviewed head did not contain this commit.",
      rerun_command:"push the fix commit and wait for PR CI",rerun_output:$reason}],dispositions:[]}')" || return 1
  fi
  {
    printf '# Reviewer fix gate\n\nREQUEST-CHANGES: %s\n\nVERDICT: NOT_READY\n\n' "$reason"
    printf '```review-findings\n%s\n```\n' "$block"
  } > "$SUP/$out" || return 1
  printf '%s\n' "$out"
}

review_fix_result() { # action verdict sha pr-head reason [report]
  jq -cn --arg action "$1" --arg verdict "$2" --arg sha "$3" --arg pr_head "$4" --arg reason "$5" --arg report "${6:-}" \
    '{action:$action,verdict:$verdict,sha:$sha,pr_head:$pr_head,reason:$reason} + (if $report=="" then {} else {report:$report} end)'
}

review_fix_test_path_valid() { # repo-relative test path
  [[ -n "$1" && "$1" != /* && "$1" != *$'\n'* && "$1" != *$'\r'* ]] || return 1
  [[ "$1" != *[[:space:]]* ]] || return 1
  [[ "$1" != -* ]] || return 1
  [[ "/$1/" != *"/../"* && "/$1/" != *"/./"* ]]
}

review_fix_source_path_valid() { # repository-relative source path; reject tests and non-code files
  [[ -n "$1" && "$1" != /* && "$1" != *[[:space:]]* && "$1" != -* \
    && "/$1/" != *"/../"* && "/$1/" != *"/./"* ]] || return 1
  case "$1" in
    *.sh|*.bash|*.js|*.mjs|*.cjs|*.ts|*.tsx|*.jsx|*.py|*.go|*.rs|*.java|*.c|*.h|*.cc|*.cpp|*.rb|*.php|*.sql) ;;
    *) return 1 ;;
  esac
  case "$1" in *.test.*|*.spec.*) return 1 ;; esac
}

review_fix_gate() { # repo base-sha current-pr-head report provider model branch lane observed-pr-head unit → JSON result
  local repo="$1" base="$2" current="$3" report="$4" provider="$5" model="$6" branch="$7" lane="$8" observed="$9" unit="${10}"
  local parsed='' fixed_count=0 finding file test_path commit_sha parent author_name author_email committer_name committer_email base_author_name base_author_email expected_name expected_email status repo_head repo_is_git=false source_numstat adds dels source_lines reason='' refusal_report='' actual_branch
  parsed="$(findings_block_of "$report" 2>/dev/null || true)"
  if [[ -n "$parsed" ]]; then fixed_count="$(jq -r '[.findings[] | select(.status=="fixed-in-review")] | length' <<<"$parsed")" || fixed_count=0; fi
  [[ "$fixed_count" =~ ^[0-9]+$ ]] || fixed_count=0
  status="$(git -C "$repo" status --porcelain --untracked-files=all 2>/dev/null || true)"
  actual_branch="$(git -C "$repo" symbolic-ref --short -q HEAD 2>/dev/null || true)"
  if (( fixed_count == 0 )); then
    if [[ -n "$repo" ]] && git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      repo_is_git=true; repo_head="$(git -C "$repo" rev-parse HEAD 2>/dev/null || true)"
    fi
    if [[ ( "$repo_is_git" == true && ( -n "$status" || "$repo_head" != "$base" ) ) \
       || ( "$lane" == pr && ( ! "$observed" =~ ^[0-9a-f]{40}$ || "$current" != "$observed" ) ) ]]; then
      reason='the reviewer changed the worktree or PR head without a fixed-in-review finding'
    else
      review_fix_result approve READY "$base" "$observed" ''
      return 0
    fi
  else
    finding="$(jq -c '[.findings[] | select(.status=="fixed-in-review")][0]' <<<"$parsed")"
    file="$(jq -r '.file' <<<"$finding")"
    test_path="$(jq -r '.test.path' <<<"$finding")"
    commit_sha="$(jq -r '.commit_sha' <<<"$finding")"
    if [[ "$lane" != pr ]]; then reason='in-review fixes require a PR branch';
    elif (( fixed_count != 1 )); then reason='one review pass may fix only one finding';
    elif [[ ! "$base" =~ ^[0-9a-f]{40}$ || "$current" != "$commit_sha" || "$current" == "$base" ]]; then reason='the reported fix commit is not the observed PR head';
    elif [[ "$(git -C "$repo" rev-parse HEAD 2>/dev/null)" != "$current" || -n "$status" ]]; then reason='the pushed fix commit is not the clean worktree head';
    elif [[ ! "$branch" =~ ^[A-Za-z0-9._/-]+$ || "$actual_branch" != "$branch" || "$branch" == main ]]; then reason='the fix is not on the unit branch';
    else
      parent="$(git -C "$repo" rev-parse "$current^" 2>/dev/null || true)"
      author_name="$(git -C "$repo" show -s --format=%an "$current" 2>/dev/null || true)"
      author_email="$(git -C "$repo" show -s --format=%ae "$current" 2>/dev/null || true)"
      committer_name="$(git -C "$repo" show -s --format=%cn "$current" 2>/dev/null || true)"
      committer_email="$(git -C "$repo" show -s --format=%ce "$current" 2>/dev/null || true)"
      expected_name="$(reviewer_git_name "$provider" "$model")"
      expected_email="$(reviewer_git_email)"
      base_author_name="$(git -C "$repo" show -s --format=%an "$base" 2>/dev/null || true)"
      base_author_email="$(git -C "$repo" show -s --format=%ae "$base" 2>/dev/null || true)"
      if [[ "$parent" != "$base" ]]; then reason='the reviewer fix must be one commit directly on the reviewed head';
      elif [[ "$author_name" != "$expected_name" || "$author_email" != "$expected_email" \
        || "$committer_name" != "$expected_name" || "$committer_email" != "$expected_email" ]]; then reason='the fix commit does not carry the dispatched reviewer identity';
      elif [[ "$author_name" == "$base_author_name" && "$author_email" == "$base_author_email" ]]; then reason='the reviewer is the author of the reviewed head';
      elif ! review_fix_source_path_valid "$file"; then reason='the finding path is not a repository-relative source file';
      elif ! review_fix_test_path_valid "$test_path"; then reason='the named regression test path is not safe';
      elif [[ "$file" == "$test_path" ]]; then reason='the source file and regression test must be distinct files';
      elif ! git -C "$repo" cat-file -e "$current:$test_path" 2>/dev/null; then reason='the named regression test is absent from the fix commit';
      elif [[ "$(git -C "$repo" diff-tree --no-commit-id --name-only -r --no-renames "$current" 2>/dev/null | sort -u | tr '\n' ' ')" != "$(printf '%s\n' "$file" "$test_path" | sort -u | tr '\n' ' ')" ]]; then reason='the fix commit changes files outside the finding and its regression test';
      else
        source_numstat="$(git -C "$repo" --literal-pathspecs diff --numstat "$base" "$current" -- "$file" 2>/dev/null)"
        read -r adds dels _ <<<"$source_numstat"
        if [[ ! "$adds" =~ ^[0-9]+$ || ! "$dels" =~ ^[0-9]+$ ]]; then reason='the source-file change is not a text diff';
        else
          source_lines=$((adds + dels))
          if (( source_lines > 20 )); then reason="the source-file fix changes $source_lines lines (limit 20)";
          elif [[ "$(git -C "$repo" rev-parse HEAD 2>/dev/null)" != "$current" || -n "$(git -C "$repo" status --porcelain --untracked-files=all 2>/dev/null)" ]]; then reason='the reviewer changed the fix commit or left a dirty worktree';
          else
            review_fix_result approve READY "$current" "$current" ''
            return 0
          fi
        fi
      fi
    fi
  fi
  refusal_report="$(review_fix_refusal_report "$parsed" "$reason" "$unit" "${current:-$base}")" || return 1
  review_fix_result request-changes NOT_READY "${current:-$base}" "${current:-$observed}" "$reason" "$refusal_report"
}

review_harvest_gate() { # worker-json report-path unit worker-type; sets harvest's v, wsha, wprhead, report and rep
  local worker="$1" path="$2" unit="$3" type="$4" workdir base current pr provider model branch lane observed result report_name
  v="$(verdict_of "$path")"
  [[ "$type" == review || "$type" == rereview ]] || return 0
  [[ "$v" == READY ]] || return 0
  workdir="$(jqf -r '.workdir // empty' <<<"$worker")"
  base="$(jqf -r '.sha // empty' <<<"$worker")"
  observed="$(jqf -r '.pr_head // empty' <<<"$worker")"
  pr="$(unit_field "$unit" '.pr // empty')"
  provider="$(jqf -r '.provider // empty' <<<"$worker")"
  model="$(jqf -r '.model // empty' <<<"$worker")"
  branch="$(unit_field "$unit" '.branch // empty')"
  lane="$(unit_field "$unit" '.lane // empty')"
  current="$observed"
  [[ "$lane" != pr ]] || current="$(tick_pr_head "$pr" 2>/dev/null || true)"
  result="$(review_fix_gate "$workdir" "$base" "$current" "$path" "$provider" "$model" "$branch" "$lane" "$observed" "$unit")" || return 1
  v="$(jqf -r '.verdict' <<<"$result")"
  wsha="$(jqf -r '.sha' <<<"$result")"
  wprhead="$(jqf -r '.pr_head' <<<"$result")"
  w="$(jqf --arg sha "$wsha" --arg pr_head "$wprhead" '.sha=$sha | .pr_head=$pr_head' <<<"$worker")" || return 1
  report_name="$(jqf -r '.report // empty' <<<"$result")"
  if [[ -n "$report_name" ]]; then report="$report_name"; rep="$SUP/$report_name"; fi
}

review_findings_raw_block() {
  awk '/^(```|~~~)review-findings[[:space:]]*$/{on=1;buf="";last="";f=substr($0,1,3);next} on&&$0 ~ ("^" f "[[:space:]]*$"){last=buf;on=0;next} on{buf=buf $0 "\n"} END{printf "%s", last}' "$1" 2>/dev/null
}

review_findings_attempt_data() {
  local report="$1" block raw normalized
  block="$(findings_block_of "$report")" || return 1
  raw="$(review_findings_raw_block "$report")" || return 1
  normalized="$(jqf -c '.findings' <<<"$block")" || return 1
  jqf -c --argjson normalized "$normalized" '
    (if type == "object" then (.findings // []) else . end) as $raw
    | $normalized
    | map(. as $finding
      | (($raw[]? | select(.id == $finding.id)) // {}) as $source
      | . + {rerun_command:($source.rerun_command // ""),rerun_output:($source.rerun_output // "")})' <<<"$raw"
}

review_findings_reconcile_filter() {
  local rec="$1" filter
  filter="$(cat <<'EOF'
(
  def finding_key: [(.file // ""), ((.line // 0) | tostring), (.severity // ""), (.rule // ""), (.class // ""), (.summary // "")] | join("|");
  def with_key: . + {_finding_key:(._finding_key // finding_key)};
  def numeric_id: if (.id | type) == "string" and (.id | test("^F[0-9]+$")) then (.id | ltrimstr("F") | tonumber) else 0 end;
  . as $unit
  | ($unit.review_findings // []) as $history
  | (__REC__ + {round:(($unit.history // []) | map(select(.stage == "review-request-changes")) | length)}) as $round
  | [$history[]? | (.all_findings // .findings // [])[]? | with_key] as $prior
  | ($prior | map(.id) | unique) as $prior_ids
  | ((($prior | map(numeric_id) | max) // 0) + 1) as $initial_next
  | if $round.block != "ok" then
      .review_findings = ($history + [$round])
    else
      (reduce ($round.all_findings // [])[] as $candidate
        ({used:[],next:$initial_next,findings:[]};
          . as $state
          | ($candidate | with_key) as $fresh
          | ([$prior[] | select(._finding_key == $fresh._finding_key)
              | .id as $pid | select(($state.used | index($pid)) == null)] | last // null) as $match
          | (if $match != null then $match.id
             elif ($fresh.id | type) == "string"
               and ($fresh.id | length) > 0
               and ($prior_ids | index($fresh.id)) == null
               and ($state.used | index($fresh.id)) == null then $fresh.id
             else "F\($state.next)" end) as $id
          | (($match.attempts // $fresh.attempts) // []) as $old_attempts
          | ($old_attempts + [{round:$round.round,report:$round.report,at:$round.at,
              rerun_command:($fresh.rerun_command // ""),rerun_output:($fresh.rerun_output // ""),
              status:$fresh.status,disposition:null}]) as $attempts
          | ($fresh + {id:$id,_source_id:$fresh.id,_finding_key:$fresh._finding_key,attempts:$attempts}) as $merged
          | .used += [$id]
          | .next = (if ($id | test("^F[0-9]+$")) and (($id | ltrimstr("F") | tonumber) >= .next)
                     then ($id | ltrimstr("F") | tonumber) + 1 else .next end)
          | .findings += [$merged]))
      | .findings as $mapped
      | ($round | .all_findings=$mapped | .findings=[$mapped[] | select(.severity == "P0" or .severity == "P1")]) as $updated
      | $unit | .review_findings = ($history + [$updated])
    end
)
EOF
  )"
  filter="${filter//__REC__/"$rec"}"
  printf '%s' "$filter"
}

review_findings_update() {
  local block rec attempts prompt_version worker reason
  local assessment
  worker="${3-}"
  [[ -n "$worker" ]] || worker='{}'
  prompt_version="$(jqf -r --arg report "$2" 'if (.type == "review" or .type == "rereview") and .report == $report and (.prompt_version | type == "string" and test("^[0-9a-f]{64}$")) then .prompt_version else empty end' <<<"$worker")"
  if block="$(findings_block_of "$1")"; then
    attempts="$(review_findings_attempt_data "$1")" || return 1
    rec="$(jqf -c --arg report "$2" --arg at "$STAMP" --argjson findings "$attempts" '{block:"ok",report:$report,at:$at,findings:[$findings[] | select(.severity=="P0" or .severity=="P1")],all_findings:$findings,dispositions:[],dropped,dropped_findings}' <<<"$block")" || return 1
  else
    rec='{"block":"missing","findings":[],"dispositions":[]}'
  fi
  assessment="$(review_test_assessment_block_of "$1")" || assessment='{"status":"invalid","assessments":[]}'
  rec="$(jqf -c --argjson assessment "$assessment" '. + {test_assessment:$assessment}' <<<"$rec")" || return 1
  if [[ -n "$prompt_version" ]]; then
    rec="$(jqf --arg version "$prompt_version" '. + {prompt:"engine/prompts/review-contract.md",prompt_version:$version}' <<<"$rec")" || return 1
  fi
  reason="$(jqf -r '([.findings[0].rule?, .findings[0].severity?] | map(select(type=="string" and length>0)) | first // "")[:48]' <<<"$rec")"
  printf ' | %s' "$(review_findings_reconcile_filter "$rec")"
  if [[ -n "$reason" ]]; then
    printf ' | if ((.history // []) | length) > 0 then .history[-1].reason=%s else . end' "$(jqf -cn --rawfile value <(printf '%s' "$reason") '$value')"
  fi
}

review_dispositions_update() {
  local block record expected filter
  expected="$(jqf -c '[.review_findings[-1] | (.all_findings // .findings // [])[]?.id] | sort' <<<"$2")"
  if block="$(findings_block_of "$1")" && [[ "$(jqf -r '.legacy // false' <<<"$block")" == false ]]; then
    record="$(jqf -c --argjson expected "$expected" --argjson latest "$2" '
      .dispositions as $d
      | [$d[] | select(.disposition!="owner-waived")] as $author
      | [$latest.review_findings[-1] | (.all_findings // .findings // [])[]?] as $findings
      | ($author | map(. as $disposition
          | ([ $findings[] | select(.id == $disposition.id or (._source_id // "") == $disposition.id) | .id] | first // $disposition.id) as $id
          | .id=$id)) as $mapped
      | (($author|length)==($d|length) and ([$mapped[].id] | sort)==$expected) as $complete
      | {disposition_block:(if $complete then "ok" else "incomplete" end),dispositions:$mapped}' <<<"$block")"
  else
    record='{"disposition_block":"missing","dispositions":[]}'
  fi
  filter="$(cat <<'EOF'
 | .review_findings = ((.review_findings // []) as $history | (__REC__) as $record
   | if ($history | length) == 0 then $history else
       def apply_disposition:
         . as $finding
         | ([$record.dispositions[]? | select(.id == $finding.id or .id == ($finding._source_id // ""))] | first // null) as $d
         | if $d == null then .
           else .attempts = (if (.attempts | type) == "array" and (.attempts | length) > 0
             then .attempts[0:-1] + [(.attempts[-1] + {disposition:$d.disposition,disposition_reason:$d.reason})]
             else [{round:null,report:null,at:null,rerun_command:(.rerun_command // ""),rerun_output:(.rerun_output // ""),status:.status,disposition:$d.disposition,disposition_reason:$d.reason}]
             end)
           end;
       ($history[-1]) as $latest
       | ($latest.all_findings // $latest.findings // []) | map(apply_disposition) as $updated
       | $history[0:-1] + [($latest + $record | .all_findings=$updated | .findings=[$updated[] | select(.severity == "P0" or .severity == "P1")])]
     end)
EOF
  )"
  filter="${filter//__REC__/"$record"}"
  printf '%s' "$filter"
}
