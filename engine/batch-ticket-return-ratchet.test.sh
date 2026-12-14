#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

# A per-ticket failure in the advisor or triage for-n loop must skip that ticket; a `|| return` there drops the batch.
# dispatch_policy_unit returns 80 for a per-ticket spend skip or route failure, so its recut caller must handle 80.
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# The first `for n in` loop of one function, from that line through the matching `done`.
batch_loop_body() {
  awk -v fn="$2" '
    index($0, fn "() {") == 1 { inside = 1; next }
    inside && /^}/ { exit }
    inside && !loop && /^[ \t]*for n in / {
      loop = 1; match($0, /^[ \t]*/); indent = substr($0, 1, RLENGTH); print; next
    }
    loop { print; if ($0 == indent "done") exit }
  ' "$1"
}

# The recut caller's case on dispatch_policy_unit's status, from its `if` line through `esac`.
recut_case_body() {
  awk '
    /if dispatch_policy_unit recut / { inside = 1 }
    inside { print; if ($0 ~ /^[ \t]*esac$/) exit }
  ' "$1"
}

batch_ticket_return_ratchet() {
  local advisor_file="$1" pipeline_file="$2" fn source_file body case_body fail=0
  for fn in dispatch_advisor_batch dispatch_triage_batch; do
    if [ "$fn" = dispatch_advisor_batch ]; then source_file="$advisor_file"; else source_file="$pipeline_file"; fi
    body="$(batch_loop_body "$source_file" "$fn")"
    if [[ -z "$body" ]]; then
      printf 'REFUSAL found="%s has no for-n loop" alternative="restore the per-ticket for-n loop and skip ticket-specific failures with continue" documented_in=docs/enforced-rules.md\n' "$fn"; fail=1; continue
    fi
    if grep -q -F '|| return' <<< "$body"; then
      printf 'REFUSAL found="%s returns on a per-ticket failure" alternative="skip that ticket with continue" documented_in=docs/enforced-rules.md; offending lines:\n' "$fn"
      grep -F '|| return' <<< "$body" | sed 's/^/  /'
      fail=1
    fi
  done
  case_body="$(recut_case_body "$pipeline_file")"
  if ! grep -qE '^[[:space:]]*([0-9]+\|)*80(\|[0-9]+)*\)' <<< "$case_body"; then # 80) alone or in an alternation such as 78|80) (#1403)
    printf 'REFUSAL found="recut caller case on dispatch_policy_unit has no 80 arm" alternative="add an 80 arm that continues the batch on a spend skip" documented_in=docs/enforced-rules.md\n'
    fail=1
  fi
  (( fail == 0 )) || return 1
  printf 'batch ticket return ratchet ok\n'
}

pipeline="$script_dir/issue-pipeline.sh"
advisor="$script_dir/issue-pipeline-advisor.sh"
if ! batch_ticket_return_ratchet "$advisor" "$pipeline" > "$test_env_root/clean.txt" 2>&1; then
  printf 'batch-ticket-return-ratchet.test.sh: the real issue-pipeline.sh fails: %s\n' "$(cat "$test_env_root/clean.txt")" >&2
  exit 1
fi

fixture_dir="$(mktemp -d "$test_env_root/batch-ticket-return.XXXXXX")"
# Injected: a route/status failure returns from the advisor and triage loops again.
sed 's/\(budget_result="$(issue_spend_budget_status "$n")"\) || {[^}]*}/\1 || return 1/' "$pipeline" > "$fixture_dir/return.sh"
sed 's/\(budget_result="$(issue_spend_budget_status "$n")"\) || {[^}]*}/\1 || return 1/' "$advisor" > "$fixture_dir/return-advisor.sh"
if batch_ticket_return_ratchet "$fixture_dir/return-advisor.sh" "$fixture_dir/return.sh" > "$fixture_dir/out.txt" 2>&1; then
  printf 'batch-ticket-return-ratchet.test.sh: a for-n loop return passed\n' >&2
  exit 1
fi
if ! grep -Fq 'REFUSAL found="dispatch_advisor_batch returns on a per-ticket failure" alternative=' "$fixture_dir/out.txt" || ! grep -Fq 'REFUSAL found="dispatch_triage_batch returns on a per-ticket failure" alternative=' "$fixture_dir/out.txt"; then
  printf 'batch-ticket-return-ratchet.test.sh: for-n failure was unexpected: %s\n' "$(cat "$fixture_dir/out.txt")" >&2
  exit 1
fi

# Injected: the recut caller loses its 80) arm.
sed -E '/^[[:space:]]*([0-9]+\|)*80(\|[0-9]+)*\) continue ;;$/d' "$pipeline" > "$fixture_dir/no-80.sh"
if batch_ticket_return_ratchet "$advisor" "$fixture_dir/no-80.sh" > "$fixture_dir/out.txt" 2>&1; then
  printf 'batch-ticket-return-ratchet.test.sh: a recut case without 80) passed\n' >&2
  exit 1
fi
if ! grep -Fq 'found="recut caller case on dispatch_policy_unit has no 80 arm" alternative=' "$fixture_dir/out.txt"; then
  printf 'batch-ticket-return-ratchet.test.sh: missing-80 failure was unexpected: %s\n' "$(cat "$fixture_dir/out.txt")" >&2
  exit 1
fi

echo 'batch-ticket-return-ratchet.test.sh: all assertions passed'
