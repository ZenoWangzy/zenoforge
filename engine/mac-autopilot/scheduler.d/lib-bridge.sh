# Per-item subshells (one per candidate or owner) must not `source lib.sh`: loading it costs about 0.5s.
# They source the definition-only lib.d modules they call instead; a subshell keeps those
# names out of the scheduler. Needing another lib.sh function per item means extracting it into such a module.
scheduler_scope_lib() { # module... -> source lib.d/<module>.sh into the calling subshell
  local module
  for module in "$@"; do source "$SCHEDULER_SCOPE_LIB_DIR/$module.sh" || return 1; done
}
# The lib.sh values a pure subshell cannot derive (REPO from the origin remote, lib's cwd) are read from one
# lib.sh load per scheduler process. Call it in the parent shell: a command substitution cannot cache.
scheduler_lib_context() {
  local out
  [[ "${SCHEDULER_LIB_CONTEXT_FOR:-}" == "$SCHEDULER_AGENT_LIB" ]] && return 0
  out="$(REPO_DIR="$ROOT" MODEL_POLICY_SOURCE_CHECK_ONLY=1; source "$SCHEDULER_AGENT_LIB" >/dev/null || exit 1; printf '%s\n%s\n' "$REPO" "$REPO_DIR")" || return 1
  { IFS= read -r SCHEDULER_LIB_REPO; IFS= read -r SCHEDULER_LIB_REPO_DIR; } <<<"$out"
  SCHEDULER_LIB_CONTEXT_FOR="$SCHEDULER_AGENT_LIB"
}
scheduler_jq_arg_file() (
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  jq_arg_file "$1"
)
scheduler_issue_intake_parent_reason() (
  local preserved_gh="" module local_reason local_status=0 parent_reason parent_status=0
  declare -F gh >/dev/null 2>&1 && preserved_gh="$(declare -f gh | sed '1s/^gh ()/scheduler_gh ()/')"
  module="$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d/selection-scope.sh"
  source "$module" || { printf 'parent-check-failure step=selection-scope\n'; return 2; }
  local_reason="$(issue_intake_parent_json_reason "$@")" || local_status=$?
  case "$local_status" in
    0) printf '%s' "$local_reason"; return 0 ;;
    1) return 1 ;;
    2) ;;
    *) printf 'parent-check-failure step=local-classification\n'; return 2 ;;
  esac
  scheduler_lib_context || { printf 'parent-check-failure step=lib-context\n'; return 2; }
  REPO="$SCHEDULER_LIB_REPO"
  cd "$SCHEDULER_LIB_REPO_DIR" || { printf 'parent-check-failure step=repo-cd\n'; return 2; }
  if [[ -n "$preserved_gh" ]]; then
    eval "$preserved_gh"
    TICK_INTAKE_GH_INVOKE="${TICK_INTAKE_GH_INVOKE:-scheduler_gh}"
    gh() { intake_gh_read "$@"; }
  fi
  parent_reason="$(issue_intake_parent_reason "$@")" || parent_status=$?
  if (( parent_status == 2 )) && [[ "$parent_reason" != parent-check-failure\ step=* ]]; then
    printf 'parent-check-failure step=parent-reason\n'
    return 2
  fi
  printf '%s' "$parent_reason"
  return "$parent_status"
)
scheduler_jq_arg_file() (
  REPO_DIR="$ROOT" MODEL_POLICY_SOURCE_CHECK_ONLY=1
  source "$SCHEDULER_AGENT_LIB" || return 1
  jq_arg_file "$1"
)
scheduler_issue_transition() ( # issue stage reason：通过 lib.sh 的唯一 stage-label writer
  local preserved_gh=""
  declare -F gh >/dev/null 2>&1 && preserved_gh="$(declare -f gh)"
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  [[ -z "$preserved_gh" ]] || eval "$preserved_gh"
  issue_transition "$@"
)
scheduler_issue_needs_info_transition() (
  local preserved_gh=""
  declare -F gh >/dev/null 2>&1 && preserved_gh="$(declare -f gh)"
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  [[ -z "$preserved_gh" ]] || eval "$preserved_gh"
  issue_needs_info_transition "$@"
)
scheduler_issue_needs_info_transition_after_comment() (
  local preserved_gh=""
  declare -F gh >/dev/null 2>&1 && preserved_gh="$(declare -f gh)"
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  [[ -z "$preserved_gh" ]] || eval "$preserved_gh"
  _issue_needs_info_transition_after_comment "$@"
)
scheduler_issue_needs_info_state() (
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  jqf -r '.state // "untracked"' <<< "$(state_read "$1")"
)
scheduler_issue_complete_aged_release() (
  local preserved_gh=""
  declare -F gh >/dev/null 2>&1 && preserved_gh="$(declare -f gh)"
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  scheduler_scope_lib aged-pr-reconcile || return 1
  [[ -z "$preserved_gh" ]] || eval "$preserved_gh"
  aged_pr_complete_release_live "$1" "$2"
)
scheduler_route_to_recut() ( # issue：lib.sh 的唯一 needs-recut 入口
  local issue="$1" ruling="${2:-}" ruling_ref="${3:-}" preserved_gh="" state comment_id_json=null release_patch
  declare -F gh >/dev/null 2>&1 && preserved_gh="$(declare -f gh)"
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  [[ -z "$preserved_gh" ]] || eval "$preserved_gh"
  if [[ "$ruling" == ruling ]]; then
    state="$(state_read "$issue")" || return 1
    if jq -e '.state == "on-hold"' <<< "$state" >/dev/null; then
      if ! jq -e '.hold.holder == "scheduler-stop-loss" and .hold.kind == "stop-loss"' <<< "$state" >/dev/null; then
        echo "hold_rule: #$issue is held by someone other than scheduler-stop-loss" >&2
        return 1
      fi
      [[ "$ruling_ref" =~ issuecomment-([0-9]+)$ ]] && comment_id_json="${BASH_REMATCH[1]}"
      release_patch=".hold_release_rulings = ((.hold_release_rulings // []) + [$(jq -c --argjson c "$comment_id_json" '{holder:.hold.holder,kind:.hold.kind,reason:.hold.release_condition,comment_id:$c,released_at:(now|todate)}' <<< "$state")])" || return 1
      state_requeue "$issue" release-hold hold-requeue "$release_patch" "$(jq -c .hold <<< "$state")" || return 1
    fi
  fi
  # on-hold 或 pipeline-system 的 issue 不会落到 needs-recut：只有真进了 recut 队列才算成功。
  route_to_recut "$issue" || return 1
  [[ "$(state_read "$issue" | jq -r '.state // empty')" == needs-recut ]] || { echo "issue #$issue routed to $(state_read "$issue" | jq -r '.state // "unknown"'), not needs-recut" >&2; return 1; }
)
scheduler_issue_transition_allowed() ( # issue stage reason：先验证当前持久状态能否完成 label 转移
  local issue="$1" to="$2" reason="$3" before from
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  before="$(state_read "$issue")" || return 1
  from="$(jqf -r '.state // "untracked"' <<<"$before")" || return 1
  if [[ "$to" == needs-info ]] && jqf -e '.tracker_parent == true or .state == "tracker"' <<<"$before" >/dev/null 2>&1; then
    return 1
  fi
  issue_transition_allowed "$from" "$to" "$reason"
)
scheduler_conclude_merged_pr() ( # issue pr：合入即写发布状态（#4515 单一事实源）
  local preserved_gh=""
  declare -F gh >/dev/null 2>&1 && preserved_gh="$(declare -f gh)"
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  [[ -z "$preserved_gh" ]] || eval "$preserved_gh"

  conclude_merged_run "$1" "$2" "PR #$2 was merged by the autopilot merge lane. Waiting on Postsubmit validate before release."
)
scheduler_issue_state() (
  local f lock_fd state_dir
  source "${SCHEDULER_SCOPE_LIB_DIR%/lib.d}/write-guard.sh" && agent_pipeline_write_guard 'scheduler_issue_state' "$AGENT_HOME" || return 1
  scheduler_scope_lib issue-state || return 1
  STATE_DIR="${STATE_DIR:-${ZF_STATE_DIR:-$AGENT_HOME/state}}"
  state_dir="$(zf_issue_state_dir)" || return 1
  f="$(state_file "$1")" || return 1
  # issue_transition writes state before the label and rolls back on failure.
  # Defer reconciliation while that transaction is in progress.
  mkdir -p "$state_dir" || return 1
  exec {lock_fd}>"$f.lock" || return 1
  # A transition holds the lock for milliseconds; wait it out so callers do not route past a live issue.
  local tries=0
  until flock -sn "$lock_fd"; do
    (( ++tries < 5 )) || return 1
    sleep 0.2
  done
  state_read "$1"
)
scheduler_issue_state_readonly() (
  scheduler_scope_lib issue-state || return 1
  STATE_DIR="${STATE_DIR:-${ZF_STATE_DIR:-$AGENT_HOME/state}}"
  state_read "$1"
)
scheduler_size_recut_active() (
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 0
  stage_unit_active recut "$1"
)
scheduler_recut_route() ( # issue evidence-json → one durable recut route with caller gh preserved
  local preserved_gh="" evidence="$2"
  declare -F gh >/dev/null 2>&1 && preserved_gh="$(declare -f gh)"
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  [[ -z "$preserved_gh" ]] || eval "$preserved_gh"
  route_to_recut "$1" "" "$evidence"
)
scheduler_size_recut() ( # issue lines limit unit branch head → one durable recut route
  local evidence generated_lines="${7:-0}"
  [[ "$generated_lines" =~ ^[0-9]+$ ]] || generated_lines=0
  evidence="$(jq -cn --argjson lines "$2" --argjson generated_lines "$generated_lines" --argjson limit "$3" --arg unit "$4" --arg branch "$5" --arg head "$6" '{kind:"size-admission",lines:$lines,generated_lines:$generated_lines,limit:$limit,unit:$unit,branch:$branch,head:$head}')"
  scheduler_recut_route "$1" "$evidence" || return 1
  REPO_DIR="$ROOT"
  source "$SCHEDULER_AGENT_LIB" || return 1
  # An on-hold issue stays on-hold (route_to_recut records the evidence and keeps the hold): the recut is queued behind
  # that hold, which reconcile_size_recuts parks and lifts, so it counts as routed.
  state_read "$1" | jq -e '(.state == "needs-recut" or .state == "on-hold") and .size_admission.lines > .size_admission.limit' >/dev/null
)
scheduler_footprint_filter_main() (
  local scope="$1" preserve_missing="${2:-false}" main_ref=refs/remotes/origin/main specs='' path object kept='' objects_output index
  local -a paths=() objects=()
  [[ "$preserve_missing" == true ]] && { printf '%s\n' "$scope"; return 0; }
  jq -e 'type == "array" and all(.[]; type == "string")' <<<"$scope" >/dev/null 2>&1 \
    || { printf '%s\n' "$scope"; return 0; }
  mapfile -t paths < <(jq -r '.[]' <<<"$scope")
  ((${#paths[@]})) || { printf '[]\n'; return 0; }
  # A missing/stale main ref cannot prove that a prediction is dead; keep the
  # current scope until the scheduler has a readable main tree again.
  git -C "$ROOT" cat-file -e "$main_ref^{tree}" 2>/dev/null || { printf '%s\n' "$scope"; return 0; }
  for path in "${paths[@]}"; do specs+="$main_ref:$path"$'\n'; done
  objects_output="$(printf '%s' "$specs" | git -C "$ROOT" cat-file --batch-check='%(objectname)' 2>/dev/null)" \
    || { printf '%s\n' "$scope"; return 0; }
  mapfile -t objects <<<"$objects_output"
  ((${#objects[@]} == ${#paths[@]})) || { printf '%s\n' "$scope"; return 0; }
  for object in "${objects[@]}"; do
    [[ -n "$object" ]] || { printf '%s\n' "$scope"; return 0; }
  done
  for ((index=0; index<${#paths[@]}; index++)); do
    object="${objects[$index]:-}"
    [[ -n "$object" && "$object" != *' missing' ]] || continue
    kept+="${paths[$index]}"$'\n'
  done
  printf '%s' "$kept" | jq -Rsc 'split("\n") | map(select(length > 0)) | unique'
)

scheduler_footprint() (
  local u="$1" state issue actual scope preserve_missing=false
  if [[ "$(jq -r '.footprint_source // empty' <<<"$u")" == pr-diff ]] \
    && jq -e '(.footprint | type) == "array" and (.footprint | length) > 0' <<<"$u" >/dev/null; then
    scope="$(jq -c '.footprint' <<<"$u")"
    preserve_missing=true
  else
    # Older units kept the triage package prediction beside #4510's write-end
    # record. Once a worker has produced a PR diff, preserve paths it created.
    # An empty array (a run that wrote nothing, or an empty PR-diff read) is no
    # information: it falls through to the ledger footprint and the fallbacks below.
    actual="$(jq -r '[.history[]? | select(.stage=="write-end") | .result] | last // empty' <<<"$u")"
    if jq -e 'type == "array" and length > 0' <<<"$actual" >/dev/null 2>&1; then
      scope="$(jq -c . <<<"$actual")"
      preserve_missing=true
    else
      scheduler_scope_lib selection-scope || return 1
      issue="$(jq -r '.issue // empty' <<<"$u")"
      state="$(cat "$ZF_ISSUE_STATE_DIR/$issue.json" 2>/dev/null)"; [[ -n "$state" ]] || state='{}'
      if jq -e '(.footprint // []) | length > 0' <<<"$u" >/dev/null; then
        scope="$(jq -c '.footprint' <<<"$u")"
      elif jq -e '([.expected_paths[]?, .expected_packages[]?] | length) > 0' <<<"$state" >/dev/null; then
        scope="$(selection_scope_json <<<"$state")"
      else
        scope="$(issue_change_surface_json "$u" "$(jq -r '.task // ""' <<<"$u")" '[]')"
      fi
    fi
  fi
  scheduler_footprint_filter_main "$scope" "$preserve_missing"
)

scheduler_footprint_batch() {
  local tmp rc=0
  tmp="$(mktemp -d)" || return 1
  scheduler_footprint_batch_run "$1" "$tmp" || rc=$?
  rm -rf -- "$tmp"
  return "$rc"
}
scheduler_footprint_batch_run() {
  local input="$1" tmp="$2" re p1 n k f iss t state path final filtered out val idx unit
  local -a flags=() issues=() tasks=() states=() texts=()
  re="$( (scheduler_scope_lib selection-scope && printf '%s' "$ISSUE_BODY_PATH_REGEX") )" || return 1
  p1="$(jqf -j '[.[] | .unit as $u | if ($u | type) != "object" then "1\u001e\u001e\u001e" else
    (if ($u.issue == null or $u.issue == false) then "" elif ($u.issue | type) == "number" then ($u.issue | tostring) elif ($u.issue | type) == "string" then $u.issue else null end) as $issue
    | ($u.task // "") as $t
    | if $issue == null or ($issue | index("/") != null) or ($issue | index("\u001e") != null) or ($t | type) != "string" or ($t | index("\u001e") != null) or ($t | index("\u0000") != null)
      then "1\u001e\u001e\u001e" else "0\u001e\($issue)\u001e\($t)\u001e" end
    end] | join("")' "$input")" || return 1
  while IFS= read -r -d $'\x1e' f && IFS= read -r -d $'\x1e' iss && IFS= read -r -d $'\x1e' t; do
    flags+=("$f"); issues+=("$iss"); tasks+=("$t")
  done <<< "$p1"
  n=${#flags[@]}
  (( n )) || return 0
  for ((k = 0; k < n; k++)); do
    if [[ "${flags[k]}" != 0 ]]; then states+=(''); texts+=(''); continue; fi
    path="$ZF_ISSUE_STATE_DIR/${issues[k]}.json"; state=''
    if [[ -f "$path" ]]; then { state="$(<"$path")"; } 2>/dev/null; fi
    [[ -n "$state" ]] || state='{}'
    if [[ "$state" == *$'\x1e'* ]]; then flags[k]=1; states+=(''); texts+=(''); continue; fi
    states+=("$state"); texts+=("${tasks[k]}")
  done
  printf '%s\n' "${flags[@]}" > "$tmp/flags"
  printf '%s\x1e' "${states[@]}" > "$tmp/states"
  printf '%s\x1e' "${texts[@]}" > "$tmp/texts"
  AUTOPI_BODY_RE="$re" awk 'BEGIN { RS = "\036" }
    function emit(s) { while (s != "" && match(s, ENVIRON["AUTOPI_BODY_RE"])) { print row "\t" substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH) } }
    { row = NR - 1; active = 0; c = split($0, lines, "\n")
      for (k = 1; k <= c; k++) { line = lines[k]; lower = tolower(line)
        if (lower ~ /^[[:space:]]*#{1,6}[[:space:]]*key files( and symbols)?[[:space:]]*$/ || lower ~ /^[[:space:]]*#{1,6}[[:space:]]*(fix|target|affected|implementation)[ -]*(paths|files)[[:space:]]*$/) { active = 1; continue }
        if (lower ~ /^[[:space:]]*#{1,6}[[:space:]]/) { active = 0; continue }
        if (lower ~ /^[[:space:]]*key files( and symbols)?[[:space:]]*:/ || lower ~ /^[[:space:]]*(fix|target|affected|implementation)[ -]*(paths|files)[[:space:]]*:/) { active = 1; sub(/^[^:]*:[[:space:]]*/, "", line); emit(line); continue }
        if (active && lower ~ /^[[:space:]]*[[:alpha:]][[:alnum:] _-]*:[[:space:]]*$/) { active = 0; continue }
        if (active) emit(line)
      } }' "$tmp/texts" > "$tmp/paths" || return 1
  jqf -c --slurpfile items "$input" --rawfile states "$tmp/states" --rawfile flags "$tmp/flags" --rawfile paths "$tmp/paths" -n '
    def normalize: map(sub("/+$"; "") | select(length > 0)) | [.[] | if test("^packages/[^/]+/") then (split("/")[0:2] | join("/")) else . end] | unique;
    ($items[0]) as $in
    | ($states | split("\u001e")) as $st
    | ($flags | split("\n")) as $fl
    | ($paths | split("\n") | map(select(length > 0) | split("\t") | {r: (.[0] | tonumber), p: (.[1:] | join("\t"))})
       | group_by(.r) | map({key: (.[0].r | tostring), value: [.[] | .p]}) | from_entries) as $bodies
    | [range(0; $in | length) as $k
      | $in[$k] as $it | $it.unit as $u | $it.index as $idx
      | {index: $idx} + (
        if $fl[$k] != "0" then {mode: "exact", unit: ($u | tojson)}
        elif $u.footprint_source == "pr-diff" and (($u.footprint | type) == "array") and (($u.footprint | length) > 0) then {mode: "ok", scope: $u.footprint, preserve: true}
        else
          ([$u.history[]? | select(.stage == "write-end") | .result] | last // null) as $r
          | (if $r == null then "" elif ($r | type) == "string" then $r else ($r | tojson) end) as $text
          | (if $text == "" then null else (try [($text | fromjson)] catch null) end) as $pa
          | if $text != "" and $pa == null then {mode: "exact", unit: ($u | tojson)}
            elif $pa != null and ($pa[0] | type) == "array" and (($pa[0] | length) > 0) then {mode: "ok", scope: $pa[0], preserve: true}
            elif (try ((($u.footprint // []) | length) > 0) catch false) then {mode: "exact", unit: ($u | tojson)}
            else
              (try [($st[$k] | fromjson)] catch null) as $sp
              | if $sp == null or ($sp[0] | type) != "object" then {mode: "exact", unit: ($u | tojson)}
                else ($sp[0]) as $s
                  | ($s.expected_paths // []) as $ep | ($s.expected_packages // []) as $epk
                  | if ($ep | type) != "array" or ($epk | type) != "array" or any($ep[]; type != "string") or any($epk[]; type != "string") then {mode: "exact", unit: ($u | tojson)}
                    elif (($ep | length) + ($epk | length)) > 0 then {mode: "ok", scope: (if ($ep | length) > 0 then $ep else ($epk | normalize) end), preserve: false}
                    elif (($u.expected_paths // []) | type) != "array" or (($u.expected_packages // []) | type) != "array" then {mode: "ok", scope: [], preserve: false}
                    elif any(($u.expected_packages // [])[]; type != "string") then {mode: "ok", scope: [], preserve: false}
                    else {mode: "ok", scope: (((($u.expected_paths // []) + (($u.expected_packages // []) | normalize) + ($bodies[($k | tostring)] // [])) | unique)), preserve: false}
                    end
                end
            end
        end)
    ]' > "$tmp/rows" || return 1
  jqf -j '.[] | select(.mode == "exact") | (.index | tostring), "\u001e", .unit, "\u001e"' "$tmp/rows" > "$tmp/exact-in" || return 1
  : > "$tmp/exact"
  while IFS= read -r -d $'\x1e' idx && IFS= read -r -d $'\x1e' unit; do
    out="$(scheduler_footprint "$unit")" || return 1
    val="$(printf '%s' "$out" | jqf -cs '.[0]')" || return 1
    printf '{"index":%s,"scope":%s}\n' "$idx" "$val" >> "$tmp/exact"
  done <<< "$(<"$tmp/exact-in")"
  jqf -c --slurpfile ex "$tmp/exact" --slurpfile rows "$tmp/rows" -n '
    ($ex | map({key: (.index | tostring), value: .scope}) | from_entries) as $m
    | [$rows[0][] | if .mode == "exact" then {index, scope: $m[(.index | tostring)], preserve: true} else {index, scope, preserve} end]' > "$tmp/final" || return 1
  filtered="$(footprint_filter_rows_main "$(<"$tmp/final")")" || return 1
  printf '%s' "$filtered" | jqf -c '.[] | {index, scope}'
}
