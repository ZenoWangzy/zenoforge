_AGENT_LIB_DIR="${_AGENT_LIB_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)}" # a module sourced without lib.sh (land snapshot) still finds the lib dir

# 2026-09-12 issue #1098: the triage model returned risk_class=P2 together
# with state=ready-for-agent in the SAME response — directly contradicting
# prompts/triage.md's own rule that ready-for-agent requires P0/P1. run-
# triage.sh applied the label verbatim; the only thing that stopped an
# unauthorized implement dispatch was a human manually flipping the
# AGENT_PIPELINE repo variable back to `triage`. The autonomy set (which
# risk_class/level/phase combinations may ever reach ready-for-agent) is the
# maintainer's safety boundary, and enforcing it with prose inside a prompt
# measures under 2% compliance (a standing project ruling on
# this exact pattern: enforce rules with hooks, not prose) — so it is
# re-derived here in code from the same three fields the prompt's own rule
# is defined over, independent of whatever state the model claims.
#
# Only ever narrows: a $state that isn't already ready-for-agent is returned
# unchanged, because this gate exists to catch an over-admission, never to
# grant autonomy the model itself withheld. Unrecognized or empty risk_class/
# level fails closed (falls through to the `*` case below), the same
# fail-closed shape run-triage.sh already uses for a garbage/unset
# AGENT_PHASE. Phase 3's L2 admission still requires the GitNexus impact
# check described in prompts/triage.md step 5 — that check runs inside the
# model's own triage pass (it has no way to invoke gitnexus from here), so
# this function only re-checks the level/phase shape, not the impact result.
# Same fail-closed pattern run-triage.sh has always used for AGENT_PHASE:
# unset, unreadable, or any value other than 2/3 falls back to 2, the
# conservative default, never 3. Shared (2026-09-12 review, item 1) so
# run-triage.sh's per-run read and issue-pipeline.sh's dispatch-time gate
# recomputation (section (c), below) read this exactly the same way and can
# never drift onto two different fallback values.
read_agent_phase() {
  local phase
  phase="$(gh variable get AGENT_PHASE --repo "$REPO" 2>/dev/null || echo 2)"
  case "$phase" in
    2|3) echo "$phase" ;;
    *) echo 2 ;;
  esac
}


# 2026-11-21 queue row 897: AGENT_PIPELINE is the kill switch — `off`
# stops the issue loop — and gh exits nonzero both when the read fails
# and when the variable does not exist, so a failed read is retried
# through gh api, whose error text carries the HTTP status. Three cases:
# a value really read is stripped, remembered in
# $AGENT_HOME/agent-pipeline-last and printed; the variable missing
# (HTTP 404) is off, remembered like a value that was read — deleting
# the variable must stop the factory; a failed read reuses the last
# value read for 30 minutes at most (the remember file's mtime), then
# answers off, writes one stderr line and one supervisor notice an
# hour. An answer that fits neither case clearly is treated as a failed
# read and quotes the error's first line; a failed notice or
# remember-write never fails the read. The call sites keep their own
# allowlist case, so an unknown value that WAS successfully read still
# maps to off there, unchanged.
read_agent_pipeline() {
  local value err err_file age note last="$AGENT_HOME/agent-pipeline-last"
  err_file="$(mktemp "${TMPDIR:-/tmp}/agent-pipeline-read.XXXXXX")" || err_file="$last.read-err"
  # The gh api retry runs only once the first read has failed; its error
  # text carries the HTTP status a bare exit code cannot show.
  if value="$(gh variable get AGENT_PIPELINE --repo "$REPO" 2>"$err_file")" \
    || value="$(gh api "repos/$REPO/actions/variables/AGENT_PIPELINE" --jq .value 2>"$err_file")"; then
    rm -f -- "$err_file"
    value="${value//[[:space:]]/}"
    printf '%s\n' "$value" > "$last" 2>/dev/null \
      || echo "read_agent_pipeline: could not persist the last AGENT_PIPELINE value" >&2
    printf '%s\n' "$value"
    return 0
  fi
  err="$(head -n 1 -- "$err_file" 2>/dev/null || true)"
  rm -f -- "$err_file"
  if grep -qF '(HTTP 404)' <<<"$err"; then
    printf 'off\n' > "$last" 2>/dev/null \
      || echo "read_agent_pipeline: could not persist the last AGENT_PIPELINE value" >&2
    printf 'off\n'
    return 0
  fi
  note=""
  if [ -n "$err" ] && ! grep -qiE 'rate limit|timeout|timed out|deadline|connection|refus|resolv|resolution|network|EOF|\(HTTP [0-9]{3}\)' <<<"$err"; then
    note=" (unrecognized answer: $err)"
  fi
  value="$(cat "$last" 2>/dev/null || true)"
  if [ -z "$value" ]; then
    echo "read_agent_pipeline: AGENT_PIPELINE read failed; no earlier value read; using off$note" >&2
    printf 'off\n'
    return 0
  fi
  age="$(( $(date +%s) - $(stat -c %Y -- "$last" 2>/dev/null || date +%s) ))"
  if [ "$age" -gt 1800 ]; then
    echo "read_agent_pipeline: AGENT_PIPELINE read failed; the remembered value $value is too old (${age}s, past the 30-minute reuse limit); using off$note" >&2
    supervisor_inbox_append_once "agent-pipeline-stale:$(date -u +%Y-%m-%dT%H)" \
      "agent-pipeline-stale AGENT_PIPELINE read failed; the last value read is ${age}s old, past the 30-minute reuse limit; answering off" || :
    printf 'off\n'
    return 0
  fi
  echo "read_agent_pipeline: AGENT_PIPELINE read failed; using the last value read: $value$note" >&2
  printf '%s\n' "$value"
}


enforce_autonomy_gate() {
  local state="$1" risk_class="$2" level="$3" phase="$4"
  if [ "$state" != "ready-for-agent" ]; then
    echo "$state"
    return 0
  fi
  case "$risk_class" in
    P0|P1) ;;
    *) echo "ready-for-human"; return 0 ;;
  esac
  case "$level" in
    L0|L1) ;;
    L2) [ "$phase" = "3" ] || { echo "ready-for-human"; return 0; } ;;
    *) echo "ready-for-human"; return 0 ;;
  esac
  echo "ready-for-agent"
}


# 2026-09-13 issues #1130-#1137: a Mac-side /wayfinder -> to-spec -> to-tickets
# run stamps ready-for-agent on every ticket it creates, with no triage ever
# having run -- these issues have NO state file at all. issue-pipeline.sh's
# section (c) used to read risk_class/level straight off state_read()'s
# default ({"attempts":0}, both fields empty) and hand that to
# enforce_autonomy_gate(), which fails closed on empty fields exactly the
# same way it fails closed on a genuinely oversized P2/L3 issue -- both
# landed on ready-for-human plus an email telling the maintainer something was
# "outside the permitted range" and asking him to adjust permissions, which
# is not actionable for an issue nobody ever measured. "Not yet measured" and
# "measured and too big" are different situations and need different
# destinations; this function is what tells them apart.
#
# Deliberately three-way, not a boolean: "no state file" and "a state file
# that exists but was never classified" (an attempts-only file left by a
# failed prior triage or implement-dispatch attempt -- state_bump_attempts()
# only ever touches .attempts, never risk_class/level) are both genuinely
# UNmeasured and route the same way (see issue-pipeline.sh's call site). A
# state file that fails to parse as JSON at all is real corruption and is
# kept as its own "malformed" outcome on purpose, NOT folded into
# "unmeasured": routing corruption straight back into needs-triage risks (a)
# state_merge()'s own read-modify-write of the SAME file next time triage
# runs on it, under this script's `set -e -o pipefail`, and (b), if the
# corruption is a symptom of a real bug in whatever wrote it rather than a
# one-off, silently re-triaging the same broken file forever with no human
# ever told -- exactly the loop this whole gate exists to avoid. "Malformed"
# instead falls through to the existing gate unchanged: empty risk_class/
# level (the same defaults a missing key already produced before this fix)
# hit enforce_autonomy_gate's `*` branch, landing on ready-for-human -- an
# existing terminal state, not a new silent loop.
# A state file that DOES carry both keys is "measured" regardless of
# whether the values are admissible -- that judgment is enforce_autonomy_
# gate's job, not this function's; garbage values there already fail closed.
triage_ready_priority_missing_issue_ids() {
  jq -r '
    .[]
    | select(all(.labels[]?; ((.name? // .) // "") | startswith("priority:") | not))
    | .number
  ' <<< "$1"
}

triage_unmeasured_issue_ids() {
  python3 -c '
import json, pathlib, sys
states = pathlib.Path(sys.argv[1])
priority_missing = set(sys.argv[2].split())
for issue in sys.stdin.read().split():
    if not issue.isdecimal() or int(issue) <= 0:
        continue
    path = states / (issue + ".json")
    if not path.is_file():
        print(issue)
        continue
    try:
        state = json.loads(path.read_text())
    except (OSError, ValueError):
        continue  # Same malformed exclusion as triage_classification_status.
    if not isinstance(state, dict):
        print(issue)
        continue
    # A merged ticket waiting for deploy keeps a stale ready label: #1145 took the only batch slot 217 times in 95 h.
    if state.get("state") == "awaiting-release" and state.get("deploy_state") == "pending" \
            and (state.get("run") or {}).get("outcome") == "merged":
        continue
    if issue in priority_missing or not ("risk_class" in state and "level" in state):
        print(issue)
' "$(zf_issue_state_dir)" "${2:-}" <<< "$1"
}

triage_ready_issue_ids() {
  local ordered_ids="$1" issue_json="$2" priority_missing_ids
  priority_missing_ids="$(triage_ready_priority_missing_issue_ids "$issue_json")" || return 1
  READY_PRIORITY_MISSING_IDS="$priority_missing_ids"
  READY_MEASURE_IDS="$(triage_unmeasured_issue_ids "$ordered_ids" "$priority_missing_ids")" || return 1
}


triage_classification_status() {
  local f="$1"
  [ -f "$f" ] || { echo unmeasured; return 0; }
  jq -e . "$f" >/dev/null 2>&1 || { echo malformed; return 0; }
  if jq -e 'has("risk_class") and has("level")' "$f" >/dev/null 2>&1; then
    echo measured
  else
    echo unmeasured
  fi
}

triage_priority_missing() {
  jq -e 'all(.labels[]?; ((.name? // .) // "") | startswith("priority:") | not)' <<< "$1" >/dev/null 2>&1
}

advisor_issue_priority_pending() {
  local number="$1" issue
  issue="$(jq -c --argjson number "$number" 'first(.[] | select(.number == $number))' <<<"${ADVISOR_QUEUE_SNAPSHOT:-[]}")" || issue=""
  if [[ -z "$issue" ]] || triage_priority_missing "$issue"; then
    echo "issue-pipeline: #$number priority classification pending; advisor dispatch waits for intake judge" >&2
    return 0
  fi
  return 1
}

triage_ready_snapshot_is_stale() {
  local issue_json="$1" state_path="$2"
  jq -e 'any(.labels[]?; .name == "ready-for-agent")' <<< "$issue_json" >/dev/null 2>&1 \
    && ! jq -e '.advisor_admission_measure_only == true' "$state_path" >/dev/null 2>&1 \
    && [ "$(triage_classification_status "$state_path")" != "unmeasured" ] \
    && ! triage_priority_missing "$issue_json"
}


# --- 2026-09-12: bounded-concurrency scheduler helpers ----------------------
# issue-pipeline.sh dispatches stage work via `systemd-run --user --unit
# zf-<stage>-<N> --collect` instead of running a wrapper script inline.
# The transient units ARE the ledger — no PID file, no lease file, no
# stale-PID reaper: `--collect` releases a unit's registration the instant
# the dispatched process exits, however it exits (normal, killed, crashed),
# which is exactly the bookkeeping a hand-rolled PID file would have to
# reimplement and could get wrong.

# "Is issue $2 already running at stage $1?" First-class in candidate
# selection for all three stages, not an afterthought: an implement run
# doesn't push for up to 2 hours and a triage run doesn't clear
# needs-triage until late in run-triage.sh, so a file-based check (an open
# PR, a stale label) can't see a still-running attempt — only the live unit
# can. Without this, a later tick would re-dispatch the same issue on top of
# an attempt that is merely still running, not stuck.
#
# 2026-09-16 fix: this used to be a bare `systemctl --user is-active
# --quiet ...`, so systemctl itself failing to even reach the user service
# manager (session bus down, XDG_RUNTIME_DIR missing) returned the SAME
# non-zero exit as "confirmed not active" -- every caller of this function
# (merge_agent_pr()'s two active-unit checks, the sweeper's CONFLICTING/
# active checks, every issue-pipeline.sh candidate loop, sweep-brief-
# banners.sh) uses the same direction, "active blocks the action", so an
# unreadable answer now fails closed the same way: treated as active,
# never treated as confirmed-inactive.
#
# Distinguishing the two needs no error-text pattern list (fragile across
# systemd versions): measured live on this box, `--quiet` suppresses
# is-active's normal state output entirely, success or not -- a query for a
# unit that plainly is not active prints NOTHING on stdout OR stderr (just
# a non-zero exit); a query that cannot even reach the service manager
# (session bus down) prints "Failed to connect ..." on stderr regardless of
# --quiet. So ANY output at all on a non-zero exit already means "systemctl
# itself is complaining", not "confirmed inactive" -- checking for that is
# simpler and more robust than matching the exact wording of a failure.
agent_memory_available_kib() {
  awk '$1 == "MemAvailable:" { print $2; found=1; exit } END { if (!found) exit 1 }' /proc/meminfo
}


agent_memory_floor_allows() {
  local stage="$1" floor_mib="${2:-2048}" available_kib floor_kib
  floor_kib=$((floor_mib * 1024))
  if ! available_kib="$(agent_memory_available_kib)" || [[ ! "$available_kib" =~ ^[0-9]+$ ]]; then
    echo "issue-pipeline: refusing $stage dispatch: cannot read MemAvailable (${floor_mib}MiB floor)" >&2
    return 1
  fi
  if [ "$available_kib" -lt "$floor_kib" ]; then
    echo "issue-pipeline: refusing $stage dispatch: MemAvailable $((available_kib / 1024))MiB is below ${floor_mib}MiB floor" >&2
    return 1
  fi
}


agent_implement_dispatch_resources_allow() {
  # Ruling crash-guard-is-memory-not-load: implement admission is memory only.
  # On 2026-10-08 a 4*nproc load check refused every implement tick at load
  # 50-62 (hand-agent tests and landing suites) with 5.7 GB free. Hand
  # dispatch keeps its own load refusal in night/dispatch.sh.
  agent_memory_floor_allows implement 3072
}


triage_single_unit_active() {
  local out
  if out="$(systemctl --user is-active --quiet "${UNIT_PREFIX_TRANSIENT}-triage-$1" 2>&1)"; then
    return 0
  fi
  if [ -n "$out" ]; then
    echo "triage_single_unit_active: systemctl --user is-active could not be queried for ${UNIT_PREFIX_TRANSIENT}-triage-$1 -- treating as ACTIVE (fail-closed): $out" >&2
    return 0
  fi
  return 1
}


triage_batch_unit_active() {
  local batch_id="${1:-}" out unit="${UNIT_PREFIX_TRANSIENT}-triage-batch"
  if [ "$batch_id" = legacy ]; then
    unit+=".service"
  elif [ -n "$batch_id" ]; then
    [[ "$batch_id" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    unit+="-$batch_id.service"
  else
    unit+="*.service"
  fi
  if ! out="$(systemctl --user list-units --no-legend --plain "$unit" 2>&1)"; then
    if [ -n "$out" ]; then
      echo "triage_batch_unit_active: systemctl --user list-units could not be queried -- treating batch as ACTIVE (fail-closed): $out" >&2
      return 0
    fi
    return 1
  fi
  if [ -n "$batch_id" ]; then
    printf '%s\n' "$out" | awk -v unit="$unit" '$1 == unit { found=1 } END { exit !found }'
  else
    printf '%s\n' "$out" | awk -v legacy="${UNIT_PREFIX_TRANSIENT}-triage-batch.service" -v dynamic="${UNIT_PREFIX_TRANSIENT}-triage-batch-owner-" '$1 == legacy || (index($1, dynamic) == 1 && substr($1, length($1) - 7) == ".service") { found=1 } END { exit !found }'
  fi
}

triage_batch_unit_count() {
  local out prefix="${UNIT_PREFIX_TRANSIENT}-triage-batch" legacy="${UNIT_PREFIX_TRANSIENT}-triage-batch.service"
  if ! out="$(systemctl --user list-units --no-legend --plain "${prefix}*.service" 2>&1)"; then
    echo "triage_batch_unit_count: systemctl --user list-units could not be queried -- treating occupancy as FULL (fail-closed): $out" >&2
    echo 999999999
    return 1
  fi
  printf '%s\n' "$out" | awk -v legacy="$legacy" -v dynamic="${prefix}-owner-" '$1 == legacy || (index($1, dynamic) == 1 && substr($1, length($1) - 7) == ".service") { count++ } END { print count + 0 }'
}

triage_batch_concurrency() {
  printf '%s\n' "${AGENT_TRIAGE_BATCH_CONCURRENCY:-2}"
}


stage_unit_active() {
  local out remote_status
  if [ "$1" = triage ] && [ "$2" = batch ]; then
    triage_batch_unit_active
    return $?
  fi
  if [[ "$2" =~ ^[1-9][0-9]*$ ]]; then
    if coord_remote_active "$1" "$2"; then return 0; else remote_status=$?; fi
    if [ "$remote_status" -ne 1 ]; then
      echo "stage_unit_active: remote claim read failed for $1/$2 -- treating as ACTIVE (fail-closed)" >&2
      return 0
    fi
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    # A host without systemd (the cihost macOS CI runner, issue #3869 family) has no
    # transient units at all: nothing can be active, so requeue must proceed.
    # Treating the missing binary as a failed query kept every Mac-hosted requeue
    # pinned on-hold and red the concluded-root-unblock suite.
    return 1
  fi
  if out="$(systemctl --user is-active --quiet "${UNIT_PREFIX_TRANSIENT}-$1-$2" 2>&1)"; then
    return 0
  fi
  if [ -n "$out" ]; then
    echo "stage_unit_active: systemctl --user is-active could not be queried for ${UNIT_PREFIX_TRANSIENT}-$1-$2 -- treating as ACTIVE (fail-closed), not confirmed-inactive: $out" >&2
    return 0
  fi
  if [ "$1" = triage ] && [ "$2" != batch ] && triage_batch_issue_active "$2"; then
    return 0
  fi
  return 1
}


# A batch is one transient unit, so its issue members need an explicit active
# snapshot for implement selection and single-issue triage checks. The file is
# only authoritative while the batch unit is active; a killed run cannot leave
# tickets stuck behind a stale marker.
triage_batch_issue_active() {
  local n="$1" marker marker_name batch_id
  for marker in "$AGENT_HOME"/triage-batch-active*.json; do
    [ -f "$marker" ] || continue
    jq -e --argjson n "$n" 'any(.issues[]?; . == $n)' "$marker" >/dev/null 2>&1 || continue
    marker_name="${marker##*/}"
    if [ "$marker_name" = triage-batch-active.json ]; then
      triage_batch_unit_active legacy && return 0
    else
      batch_id="${marker_name#triage-batch-active-}"
      batch_id="${batch_id%.json}"
      triage_batch_unit_active "$batch_id" && return 0
    fi
  done
  return 1
}


# The autopilot scheduler's own unit ledger (units.json) is the source of truth
# for "another scheduler owns this issue right now". The terminal stage set is
# the scheduler's own vocabulary (scheduler.d/intake.sh, scheduler.d/cleanup.sh);
# a unit in ANY other stage -- implement, review, rereview, ready-to-merge,
# parked, supervisor-review, ... -- still owns the ticket, whether or not a
# worker PID happens to be alive at this instant (ready-to-merge can wait for a
# CI slot with no live worker). 2026-11-03: re-triaging such tickets moved two
# in-flight units back to needs-advisor and stripped ready-for-agent mid-unit.
SCHEDULER_UNIT_TERMINAL_STAGES='merged landed closed done wontfix duplicate'
scheduler_issue_unit_inflight() { # issue [units.json] -> 0 in-flight unit / 1 none / 3 unknown
  local issue="${1:-}" units="${2:-}" runtime_dir status
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 2
  if [ -n "$units" ]; then
    runtime_dir="$(dirname -- "$units")"
  else
    runtime_dir="${MAC_AUTOPILOT_RUNTIME_DIR:-${REPO_DIR:?scheduler_issue_unit_inflight needs REPO_DIR}/.scratch-supervisor/autopi}"
    units="$runtime_dir/units.json"
  fi
  if [ ! -d "$runtime_dir" ]; then
    # No autopilot runtime directory at all (engine-only host, CI): the
    # scheduler that would own units is not deployed here, so nothing can be
    # in flight -- same reasoning as stage_unit_active() on a host without
    # systemd below. Only a PRESENT-but-unreadable ledger is unknown.
    return 1
  fi
  if [ ! -r "$units" ]; then
    echo "scheduler_issue_unit_inflight: scheduler unit ledger unavailable issue=$issue" >&2
    return 3
  fi
  if ! jq -e 'type == "object" and (.units | type) == "array"' "$units" >/dev/null 2>&1; then
    echo "scheduler_issue_unit_inflight: scheduler unit ledger malformed issue=$issue" >&2
    return 3
  fi
  jq -e --argjson issue "$issue" --arg terminal "$SCHEDULER_UNIT_TERMINAL_STAGES" '
    any(.units[]; (.issue // null) == $issue and ((.stage // "") | IN($terminal | split(" ")[]) | not))
  ' "$units" >/dev/null 2>&1 && return 0
  status=$?
  if [ "$status" -eq 1 ]; then return 1; fi
  echo "scheduler_issue_unit_inflight: scheduler unit ledger read failed issue=$issue status=$status" >&2
  return 3
}


# Validate one triage result against the checked-in schema using the schema's
# current required/types/enums/items rules. Missing or malformed external
# judgment is normalized to false on the validation copy, so it cannot strand
# an otherwise valid ticket outside the implement lane. jq remains the only
# runtime dependency.
#
# Row 897 round 2: triage_result_schema_failure is the single source of the
# rules -- it prints the first failing path and why (for example
# "entry_surface: value not in enum", "notes_md: missing",
# "foo: property not allowed") and prints nothing when the record matches.
# triage_result_matches_schema is its yes/no view, so the check and the
# naming cannot drift apart.
triage_result_schema_failure() {
  local result_file="$1" schema_file="${2:-$(zf_config_file prompts/triage.schema.json)}"
  jq -r --slurpfile schema "$schema_file" '
    def has_external_judgment:
      (.external_deliverable | type) == "object"
      and (.external_deliverable.required | type) == "boolean"
      and (.external_deliverable.location | type) == "string"
      and (.external_deliverable.reason | type) == "string"
      and (.external_deliverable | keys | sort) == ["location", "reason", "required"];
    def join_path($base; $key):
      if $base == "" then $key else "\($base).\($key)" end;
    def failure($s; $p):
      . as $v
      | (if ($s.type // null) != null then
          (if $s.type == "integer" then
             (if ($v | type) == "number" and $v == ($v | floor) then empty else "\($p): not an integer" end)
           elif ($s.type | type) == "array" then
             (if any($s.type[]; . == ($v | type)) then empty else "\($p): type must be one of \($s.type | tostring)" end)
           else
             (if ($v | type) == $s.type then empty else "\($p): type must be \($s.type)" end)
           end)
         else empty end),
        (if ($s.enum // null) != null then
           (if any($s.enum[]; . == $v) then empty else "\($p): value not in enum" end)
         else empty end),
        (if $s.minimum == null then empty
         elif ($v | type) == "number" and $v >= $s.minimum then empty
         else "\($p): below minimum \($s.minimum)" end),
        (if ($v | type) == "object" then
           (($s.required // [])[] | . as $key |
              (if ($v | has($key)) then empty else "\(join_path($p; $key)): missing" end)),
           (if $s.additionalProperties == false then
              ($v | keys[] | . as $key |
                 (if (($s.properties // {}) | has($key)) then empty else "\(join_path($p; $key)): property not allowed" end))
            else empty end),
           (($s.properties // {}) | to_entries[] | . as $property |
              (if ($v | has($property.key)) then
                 $v[$property.key] | failure($property.value; join_path($p; $property.key))
               else empty end))
         elif ($v | type) == "array" then
           (if $s.items == null then empty
            else (range(0; ($v | length)) as $i | ($v[$i] | failure($s.items; "\($p)[\($i)]")))
            end)
         else empty end);
    . as $input
    | (if has_external_judgment then $input
       else $input + {external_deliverable:{required:false,location:"",reason:""}}
       end) as $result
    | [($result | failure($schema[0]; ""))] | .[0] // empty
  ' "$result_file" 2>/dev/null || echo "result record is not a readable JSON object"
}

triage_result_matches_schema() {
  [ -z "$(triage_result_schema_failure "$@")" ]
}


# Stage occupancy for the cap check: how many zf-<stage>-* units are
# currently loaded at all (active, activating, or deactivating)? `--collect`
# means a finished unit is gone from this count the instant it exits, not
# lingering as "inactive" — the ledger self-cleans, nothing here prunes it.
#
# 2026-09-16 fix: the old `2>/dev/null | wc -l` discarded systemctl's own
# failure, so a session-bus outage read as "zero units loaded" -- the
# scheduler's cap arithmetic (cap_slots_remaining()) then saw every stage
# as empty and over-dispatched into an outage it could not even observe.
# Unlike stage_unit_active() above, `list-units` genuinely can print
# nothing on a NORMAL success too (zero matching units, the common case) --
# so the signal here is the exit code, not output emptiness: measured live,
# a real zero-match query exits 0, only a genuine manager-unreachable
# failure exits non-zero. On that failure this prints a huge sentinel count
# instead of 0: cap_slots_remaining() clamps `cap - count` at 0, so every
# caller sees zero free slots (fail closed) with no call-site change
# needed.
stage_unit_count() {
  local out
  if ! out="$(systemctl --user list-units --no-legend --plain "${UNIT_PREFIX_TRANSIENT}-$1-*" 2>&1)"; then
    echo "stage_unit_count: systemctl --user list-units could not be queried for stage $1 -- treating occupancy as FULL (fail-closed), not zero: $out" >&2
    echo 999999999
    return 1
  fi
  # `grep -c .` exits 1 when it counts zero lines. Zero running units is a
  # legitimate answer here, not an error, but that exit status used to be this
  # function's own -- and a BARE assignment (`x=$(stage_unit_count ...)`)
  # inherits the command substitution's status, so under `set -e` an idle
  # stage killed the caller outright. The five call sites in
  # issue-pipeline.sh survived only because they pass this through as an
  # ARGUMENT to cap_slots_remaining, where the outer command's status wins;
  # local metrics' bare-assignment site, so it was the one that died -- and
  # only on an idle stage, which is why this sat latent.
  # A real grep failure (exit 2+) still fails closed like the systemctl one
  # above; only the count-was-zero exit is absorbed.
  local count status=0
  # The autopilot release train runs as zf-release-train.service; it delegates to the release slice and is
  # not a release slot. Counting it made RELEASE_CAP=1 always full (2026-10-22: every candidate
  # gate=capacity slots-exhausted while only the train ran).
  count="$(printf '%s\n' "$out" | grep -vc -e '^$' -e "^${UNIT_PREFIX_TRANSIENT}-release-train\\.service")" || status=$?
  if [ "$status" -gt 1 ]; then
    echo "stage_unit_count: grep failed (exit $status) counting units for stage $1 -- treating occupancy as FULL (fail-closed), not zero" >&2
    echo 999999999
    return 1
  fi
  printf '%s\n' "${count:-0}"
}


# A freshness-blocked triage result stays in its current label. Keep it out of
# both triage selection pools until the shared GitNexus refresh window opens,
# so a priority:top ticket cannot consume the only slot on every timer tick.
triage_retry_deferred() {
  local n="$1" now="$2" retry_after
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  retry_after="$(state_read "$n" | jq -r '.triage_retry_after_epoch // 0')"
  [[ "$retry_after" =~ ^[0-9]+$ ]] || return 1
  [ "$retry_after" -gt "$now" ]
}


# Return the last three completed analyze exit codes only when all failed.
gitnexus_recent_analyze_failure_codes() {
  local memory_log="${1:-$AGENT_HOME/night/gitnexus-analyze-memory.tsv}"
  [ -r "$memory_log" ] || return 1
  awk -F '\t' '
    $1 == "run" {
      if ($7 ~ /^[0-9]+$/ && ($7 + 0) > 0) {
        codes = codes (codes == "" ? "" : ",") $7
        consecutive++
        if (consecutive > 3) {
          sub(/^[^,]*,/, "", codes)
          consecutive = 3
        }
      } else {
        codes = ""
        consecutive = 0
      }
    }
    END {
      if (consecutive >= 3) print codes
      else exit 1
    }
  ' "$memory_log"
}


# Record the first failed L2 freshness window for an unchanged issue. Return 0
# while its bounded deferral remains active, 1 after expiry, and 2 on state or
# clock failure.
triage_freshness_deferral_active() {
  local n="$1" issue_updated_at="$2" now="${3:-$(date +%s)}" prior_updated_at since updated_at_json age failure_codes
  TRIAGE_FRESHNESS_DEFERRAL_SKIP_REASON=""
  if failure_codes="$(gitnexus_recent_analyze_failure_codes)"; then
    TRIAGE_FRESHNESS_DEFERRAL_SKIP_REASON="last 3 GitNexus analyze runs failed (exit codes $failure_codes)"
    return 1
  fi
  [[ "$now" =~ ^[0-9]+$ && -n "$issue_updated_at" ]] || return 2
  prior_updated_at="$(state_read "$n" | jq -r '.triage_freshness_deferred_issue_updated_at // empty')" || return 2
  since="$(state_read "$n" | jq -r '.triage_freshness_deferred_since_epoch // empty')" || return 2
  if [ "$prior_updated_at" != "$issue_updated_at" ] || ! [[ "$since" =~ ^[0-9]+$ ]]; then
    since="$now"
    updated_at_json="$(jq -nc --arg value "$issue_updated_at" '$value')" || return 2
    state_merge "$n" ". + {triage_freshness_deferred_issue_updated_at: $updated_at_json, triage_freshness_deferred_since_epoch: $since}" || return 2
  fi
  age=$((now - since))
  (( age < TRIAGE_FRESHNESS_MAX_DEFER_SECONDS ))
}


# An unchanged issue stays out of the batch while its bounded deferral is
# active. Once expired, send it through triage with the L2 gate fail-closed.
triage_freshness_redefer_unchanged_issue() {
  local n="$1" issue_snapshot_file="$2" freshness_note="$3" issue_updated_at prior_updated_at live_issue_json live_updated_at now retry_after
  local active_status failure_codes
  [[ "$freshness_note" == "NOT confirmed"* ]] || return 1
  issue_updated_at="$(jq -r '.updatedAt // empty' "$issue_snapshot_file" 2>/dev/null)" || return 1
  [ -n "$issue_updated_at" ] || return 1
  prior_updated_at="$(state_read "$n" | jq -r '.triage_freshness_deferred_issue_updated_at // empty')"
  [ "$issue_updated_at" = "$prior_updated_at" ] || return 1
  if failure_codes="$(gitnexus_recent_analyze_failure_codes)"; then
    echo "run-triage-batch: #$n freshness deferral skipped: last 3 GitNexus analyze runs failed (exit codes $failure_codes); triaging with the phase-3 L2 gate closed" >&2
    return 1
  fi
  if ! live_issue_json="$(gh_timeout 30s issue view "$n" --repo "$REPO" --json updatedAt 2>/dev/null)"; then
    echo "run-triage-batch: #$n could not confirm unchanged issue version; keeping it in this batch" >&2
    return 1
  fi
  live_updated_at="$(jq -r '.updatedAt // empty' <<< "$live_issue_json" 2>/dev/null)" || return 1
  [ "$live_updated_at" = "$issue_updated_at" ] || return 1
  now="$(date +%s)" || return 1
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  if triage_freshness_deferral_active "$n" "$issue_updated_at" "$now"; then
    :
  else
    active_status=$?
    if [ "$active_status" -eq 1 ]; then
      echo "run-triage-batch: #$n freshness deferral expired; triaging with the phase-3 L2 gate closed" >&2
      return 1
    fi
    return 2
  fi
  retry_after=$((now + GITNEXUS_REFRESH_MIN_INTERVAL_SECONDS))
  state_merge "$n" ". + {triage_retry_after_epoch: $retry_after}" || return 2
  echo "run-triage-batch: #$n unchanged after prior L2 freshness deferral; freshness still unconfirmed, retry after $retry_after" >&2
  return 0
}


# Issue numbers behind every currently active zf-<stage>-* unit, one per
# line. Used to derive (never store) implement's package-exclusion set — see
# expected_packages_collide() below.
stage_active_issues() {
  systemctl --user list-units --no-legend --plain "${UNIT_PREFIX_TRANSIENT}-$1-*" 2>/dev/null \
    | awk '{print $1}' | sed -E "s/^${UNIT_PREFIX_TRANSIENT}-$1-([0-9]+)\\.service\$/\\1/"
}


# How many more of this stage's cap are free right now? Clamped at 0 so a
# cap lowered below the current in-flight count never goes negative and
# wraps a `for`-loop's `[ "$slots" -le 0 ] && break` guard into "unlimited."
cap_slots_remaining() {
  local cap="$1" count="$2" slots
  slots=$((cap - count))
  [ "$slots" -lt 0 ] && slots=0
  echo "$slots"
}

# run-release.sh refuses with 75 when the production Deployment record is unreadable (baseline selection), so a unit
# launched on an unreadable record only ends in a refusal. Read it with the runner's own reader first; an empty list
# is readable (the runner bootstraps its baseline). Returns 75 so dispatch_release_batch leaves the anchor pending.
release_deployment_record_readable() {
  bash "${ZF_ENGINE_DIR:?}/production-deployment-read.sh" "$REPO" >/dev/null 2>&1 && return 0
  echo "issue-pipeline: production Deployment record is unreadable; release batch not dispatched" >&2
  return 75
}
