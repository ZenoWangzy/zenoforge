# Helpers for the review contract carried in the PR body and existing
# review-findings records. Source this file from the scheduler; it deliberately
# leaves stage transitions and the existing findings parser with the scheduler.

# The previous 0% first-pass approval rate and 91% rework/recheck token share
# were driven in part by reviewers reporting out-of-scope findings as blockers.
# Pull the implementer's validated contract out of its report for the scheduler
# to place in the PR body. Return compact JSON or fail when no usable block is
# present, so the reviewer never silently receives an absent contract.
contract_block_of() { # implement-report → compact JSON object
  local raw
  raw="$(awk '/^```contract[[:space:]]*$/{on=1;buf="";last="";next} on&&/^```[[:space:]]*$/{last=buf;on=0;next} on{buf=buf $0 "\n"} END{printf "%s", last}' "$1" 2>/dev/null)"
  [[ -n "${raw//[[:space:]]/}" ]] || return 1
  jq -ce 'if type=="object"
      and (.acceptance_criteria|type)=="array" and all(.acceptance_criteria[]; type=="string")
      and (.intended_files|type)=="array" and all(.intended_files[]; type=="string")
      and (.behavior_changes|type)=="array" and all(.behavior_changes[]; type=="string")
      and (.tests_added|type)=="array" and all(.tests_added[]; type=="string")
    then {acceptance_criteria,intended_files,behavior_changes,tests_added} else empty end' <<<"$raw" 2>/dev/null
}

review_test_assessment_block_of() {
  local report="$1" count raw block
  count="$(grep -Ec '^(```|~~~)review-test-assessment[[:space:]]*$' "$report" 2>/dev/null || true)"
  if [[ "$count" == 0 ]]; then
    printf '{"status":"missing","assessments":[]}\n'
    return 0
  fi
  if [[ "$count" != 1 ]]; then
    printf '{"status":"invalid","assessments":[]}\n'
    return 0
  fi
  if ! raw="$(awk '/^(```|~~~)review-test-assessment[[:space:]]*$/{on=1;f=substr($0,1,3);buf="";next} on&&$0 ~ ("^" f "[[:space:]]*$"){printf "%s",buf;closed=1;exit} on{buf=buf $0 "\n"} END{if(!closed)exit 1}' "$report" 2>/dev/null)"; then
    printf '{"status":"invalid","assessments":[]}\n'
    return 0
  fi
  block="$(jq -ce '
    def line: type=="string" and test("\\S") and test("^[^\\r\\n]+$");
    def assessment: type=="object" and keys==["behavior","cases","classification","command","evidence","id","output","reason"]
      and (.id|line) and (.behavior|line) and (.reason|line)
      and (.cases|type)=="array" and all(.cases[]; line)
      and (.classification|IN("sufficient","missing","partial","redundant","insufficient-evidence"))
      and (.evidence|IN("static","reproduced","not-run"))
      and ((if .evidence=="reproduced" then (.command|line) and (.output|type)=="string" and (.output|test("\\S"))
            else .command=="" and .output=="" end))
      and (.evidence!="not-run" or .classification=="insufficient-evidence")
      and (if .classification=="redundant" then (.cases|length)>=2 else true end);
    if type=="object" and keys==["assessments"] and (.assessments|type)=="array"
      and all(.assessments[]; assessment)
      and (([.assessments[].id]|length)==([.assessments[].id]|unique|length))
      and (([.assessments|to_entries[]|select(.value.classification=="missing" or .value.classification=="partial")|.key]|first // null) as $gap
        | ([.assessments|to_entries[]|select(.value.classification=="redundant")|.key]|first // null) as $redundant
        | $gap==null or $redundant==null or $gap<$redundant)
    then . else empty end' <<<"$raw" 2>/dev/null)" || {
    printf '{"status":"invalid","assessments":[]}\n'
    return 0
  }
  jq -cn --argjson block "$block" '{status:"ok",assessments:$block.assessments}'
}

# review_findings_block is the already-normalized array from the existing
# review-findings parser. Keep the report schema unchanged; derive a durable
# per-finding relation from the prompt's marker in the existing summary field.
# `unclassified` preserves legacy findings that predate the contract prompt.
review_findings_with_contract_relation() { # normalized findings JSON → enriched state JSON
  jq -ce 'if type!="array" then empty else map(. + {
    contract_relation: (if (.summary|type)=="string" and (.summary|startswith("[contract: in] ")) then "in-contract"
      elif (.summary|type)=="string" and (.summary|startswith("[contract: out] ")) then "out-of-contract"
      else "unclassified" end)
  }) end' <<<"$1" 2>/dev/null
}

# Blocking findings that repeat become mechanical rules. A reviewer-supplied `class` is exact; otherwise the
# normalized rule, repository path and 20-line range identify the finding.
review_finding_class_key() { # normalized finding JSON → stable slug, at most 50 chars
  local finding="$1" slug basis
  slug="$(jq -r 'if (.class|type)=="string" and (.class|test("^[a-z0-9][a-z0-9-]{0,49}$")) then .class else "" end' <<<"$finding" 2>/dev/null)" || return 0
  if [[ -z "$slug" ]]; then
    basis="$(jq -r '
      . as $f
      | ([$f.rule_id, $f.rule, $f.title] | map(select(type=="string" and length>0)) | first // ""
          | gsub("^\\s+|\\s+$"; "") | ascii_downcase | gsub("\\s+"; " ")) as $rule
      | ([$f.file, $f.path] | map(select(type=="string" and length>0)) | first // ""
          | gsub("^\\s+|\\s+$"; "") | gsub("\\\\"; "/") | gsub("^\\./+"; "") | gsub("/+"; "/")) as $file
      | if $rule != "" and $file != "" and ($f.line|type)=="number" and $f.line>0 and $f.line==($f.line|floor)
        then (((($f.line - 1) / 20) | floor) * 20 + 1) as $start | [$rule, $file, $start, ($start + 19)] | @json
        else "" end' <<<"$finding" 2>/dev/null)" || return 0
    [[ -n "$basis" ]] || return 0
    slug="finding-$(printf '%s' "$basis" | sha1sum | cut -c1-12)"
  fi
  printf '%s\n' "$slug"
}

# Counts each class once per unit in the state file (a rereview of the same unit does not count again). The second unit
# with a class opens one rule ticket through pipeline-issue-upsert; later units add to it there. The count is saved only
# after that write succeeds, so a failed write is retried. The evidence sidecar keeps the units and the first finding.
review_findings_record_classes() { # normalized findings JSON, state file, upsert script, unit → rc 1 when a ticket write failed
  local findings="$1" state="$2" upsert="$3" unit="$4" evidence="$2.evidence"
  mkdir -p -- "$(dirname -- "$state")" || return 1
  (
    flock -x 9
    declare -A seen=()
    local rc=0 finding key count body first first_file finding_file engine_finding
    local -a upsert_args=()
    [[ -s "$state" ]] || printf '{}\n' > "$state"
    [[ -s "$evidence" ]] || printf '{}\n' > "$evidence"
    while IFS= read -r finding; do
      key="$(review_finding_class_key "$finding")"
      [[ -n "$key" && -z "${seen[$key]:-}" ]] || continue
      seen[$key]=1
      jq -e --arg k "$key" --arg u "$unit" '(.[$k].units // []) | index($u) == null' "$evidence" >/dev/null || continue
      count="$(jq -r --arg k "$key" '(.[$k] // 0) + 1' "$state")" || { rc=1; continue; }
      first="$(jq -r --arg k "$key" '.[$k].first // empty | "unit `\(.unit)`, \(.file):\(.line): \(.summary)"' "$evidence")"
      first_file="$(jq -r --arg k "$key" '.[$k].first.file // ""' "$evidence")"
      finding_file="$(jq -r '.file // .path // ""' <<<"$finding")"
      if (( count >= 2 )); then
        body="$(mktemp)"
        engine_finding=0
        if [[ "$first_file" == engine/* || "$finding_file" == engine/* ]]; then
          engine_finding=1
          printf 'Roadmap: #1520\n\n' > "$body"
        fi
        printf 'Blocking review finding class `%s` recurred in unit `%s`.\n\n- This finding: %s\n- Earlier finding: %s\n\nAdd a deterministic check that makes this finding impossible: a lint, a test, a type or a structure rule. A check, not another review comment.\n' \
          "$key" "$unit" "$(jq -r '"\(.file):\(.line): \(.summary)"' <<<"$finding")" "${first:-not recorded}" >> "$body"
        upsert_args=(--lane pipeline-system --class "review-$key" --title "Repeated review finding: $key" \
          --body-file "$body" --label principle-encode-lessons-in-structure)
        if (( engine_finding )); then
          upsert_args+=(--repo ZenoWangzy/zenoforge --label ready-for-agent)
        fi
        if ! bash "$upsert" "${upsert_args[@]}" >/dev/null; then
          rc=1
          rm -f -- "$body"
          continue
        fi
        rm -f -- "$body"
      fi
      jq --arg k "$key" --argjson n "$count" '.[$k] = $n' "$state" > "$state.tmp" && mv -- "$state.tmp" "$state" || rc=1
      jq --arg k "$key" --arg u "$unit" --argjson f "$(jq -c --arg u "$unit" '{unit:$u,file,line,summary}' <<<"$finding")" \
        '.[$k].units += [$u] | .[$k].first //= $f' "$evidence" > "$evidence.tmp" && mv -- "$evidence.tmp" "$evidence" || rc=1
    done < <(jq -c '.[] | select(.status=="open" and (.severity=="P0" or .severity=="P1"))' <<<"$findings" 2>/dev/null)
    exit "$rc"
  ) 9>"$state.lock"
}
review_verdict_record() {
  jq -ce '
    def severity_rank: {"P0":4,"P1":3,"P2":2,"P3":1}[.] // 0;
    def finding_key: [.id, (.file // null), (.line // null)] | @json;
    def observation_count:
      if (.observation_count | type) == "number" and .observation_count >= 1 then .observation_count else 1 end;
    def merge_findings:
      reduce .[] as $finding ({};
        ($finding | finding_key) as $key
        | if has($key) then
            .[$key] as $previous
            | .[$key] = (($previous * $finding)
              | .severity = (if ($previous.severity | severity_rank) >= ($finding.severity | severity_rank)
                  then $previous.severity else $finding.severity end)
              | .observation_count = (($previous | observation_count) + ($finding | observation_count)))
          else
            .[$key] = ($finding | .observation_count = (observation_count))
          end)
      | to_entries | map(.value);
    def disposition_key: [.id, (.file // null), (.line // null)] | @json;
    def merge_dispositions:
      reduce .[] as $disposition ({};
        ($disposition | disposition_key) as $key
        | .[$key] = $disposition)
      | to_entries | map(.value);
    .findings = ((.findings // []) | merge_findings)
    | .dispositions = ((.dispositions // []) | merge_dispositions)
  ' <<<"$1" 2>/dev/null
}
# row 440 (PR 6654, 2026-11-14): a review that gave no VERDICT, no findings block or INPUT_INCOMPLETE judged nothing; its escalation names the report. Repairs must not resume the implementer's session for it.
last_review_side_failed() { # unit-json → 0 when the latest review-side event is a review failure
  jqf -e '[(.history // [])[] | select(.stage | IN("review-approve", "review-request-changes", "review-block", "verdict-missing", "review-findings-missing", "supervisor-escalated"))] | last
    | (.stage == "verdict-missing" or .stage == "review-findings-missing" or .stage == "review-block"
       or (.stage == "supervisor-escalated" and ((.result // "") | test("review[^ ]*\\.md"))))' <<<"$1" >/dev/null 2>&1
}
