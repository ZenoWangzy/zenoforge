zf_worker_brief_check() {
  local brief=$1 repo=${2:-zenoforge} read_only=0 last_section merge
  local -a missing=()
  grep -qE '^Kind: read-only[[:space:]]*$' "$brief" && read_only=1
  if ! awk '
    {
      theory = /Theory:[[:space:]]*(cybernetics|systems|information)([^[:alnum:]_]|$)/
      if (candidate && theory) found = 1
      candidate = 0
      solution = /https?:\/\/[^[:space:]]+/ || /#[0-9]+([^[:alnum:]_]|$)/ ||
        /([Ii]ssue|[Pp][Rr])[[:space:]]+[0-9]+([^[:alnum:]_]|$)/ ||
        /([[:alnum:]_.~-]+\/)+[[:alnum:]_.~-]+|\/[[:alnum:]_.~-]+/ ||
        /(^|[^[:alnum:]_.~-])[[:alnum:]_-]+\.[[:alnum:]_-]+/
      if (/^Prior art:/ && solution) { if (theory) found = 1; candidate = 1 }
    }
    END { exit !found }
  ' "$brief"; then
    missing+=('Prior art: https://docs.github.com/en/rest/issues/timeline Theory: systems')
  fi
  grep -qE '^Existing path: .{8,}' "$brief" || missing+=('Existing path: none, no comparable path')
  if (( ! read_only )); then
    grep -qE '^History checked: \S' "$brief" || missing+=('History checked: none')
    if [[ $repo == zenoforge ]]; then
      merge=$(grep -m1 -oE '^Merge: (lane|review-hold)\b' "$brief" | cut -d' ' -f2) || :
      if [[ -z $merge ]]; then
        missing+=('Merge: lane')
      elif [[ $merge == review-hold ]]; then
        grep -qE '^Known defect: .{8,}' "$brief" || missing+=('Known defect: an existing failure remains')
        grep -qE '(Start branch|existing branch) `[^`]+`' "$brief" || missing+=('Start branch `agent/example`')
      fi
    fi
  fi
  last_section=$(tac "$brief" | sed '/^## /q' | tac)
  if { (( read_only )) || grep -qiE 'peak RSS|wall time|latency|measure (before|first)' "$brief" ||
    sed '/^Common rules (/,$d' "$brief" | grep -qiE 'malformed|invalid (line|format|record|input)'; } &&
    ! grep -qE '^Real shape: .{12,}' "$brief"; then
    missing+=('Real shape: one input record from the fixture')
  fi
  if grep -qE 'not ok - ' <<<"$last_section" && ! grep -qE '^Real shape: .{12,}' <<<"$last_section"; then
    missing+=('Real shape: the assertion source in this section')
  fi
  if (( ! read_only )) && grep -qiE 'this red is yours|your (PR|change) makes .* red' <<<"$last_section" &&
    ! grep -qE '^Base check: .{20,}' <<<"$last_section"; then
    missing+=('Base check: sibling run passed at the same base')
  fi
  if ((${#missing[@]})); then
    printf 'worker: brief lacks required lines; examples:\n' >&2
    printf '  %s\n' "${missing[@]}" >&2
    return 2
  fi
}

zf_worker_target_repo() {
  local cwd=$1 identity_dir
  identity_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../mac-autopilot" && pwd -P) || return 1
  python3 - "$identity_dir" "$cwd" <<'PY'
import sys

sys.path.insert(0, sys.argv[1])
from repo_identity import origin_repo

repo = origin_repo(sys.argv[2])
if repo is None:
    raise SystemExit(1)
print(repo)
PY
}

zf_worker_mark_issue_eligible() {
  local brief=$1 cwd=$2 transition_cli=$3 issue target_repo expected_repository=${4:-ZenoWangzy/zenoforge} transition_error transition_status
  ZF_WORKER_ELIGIBILITY_ERROR=''
  grep -qE '^Kind: read-only[[:space:]]*$' "$brief" && return 0
  if ! target_repo=$(zf_worker_target_repo "$cwd"); then
    printf '%s\n' 'worker: target repository identity is missing or malformed; refusing issue eligibility' >&2
    return 1
  fi
  [[ ${target_repo,,} == ${expected_repository,,} ]] || return 0
  issue=$(sed -nE 's/^(Refs|Issue|Ticket|Zenoforge ticket)[^#]*#([1-9][0-9]*)([^0-9].*)?$/\2/p' "$brief" | head -1)
  [[ $issue =~ ^[1-9][0-9]*$ ]] || return 0
  if transition_error="$(ZF_REPO=ZenoWangzy/zenoforge bash "$transition_cli" "$issue" ready-for-agent zf-launch 2>&1 >/dev/null)"; then
    return 0
  else
    transition_status=$?
    ZF_WORKER_ELIGIBILITY_ERROR="$(printf '%s' "$transition_error" | tr '\r\n\t' '   ' | sed -E 's/ +/ /g; s/^ //; s/ $//')"
    return "$transition_status"
  fi
}
