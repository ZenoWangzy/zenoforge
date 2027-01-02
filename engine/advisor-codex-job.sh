#!/usr/bin/env bash
set -euo pipefail
job_dir="${1:?}" identity="${2:?}" repo="${3:?}" job_id="${4:?}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
status=1
finish() { declare -F codex_budget_release >/dev/null && codex_budget_release "advisor:$job_id" || true; printf '%s\n' "$status" > "$job_dir/done.tmp"; mv "$job_dir/done.tmp" "$job_dir/done"; }
trap finish EXIT
source "$script_dir/lib.sh"
codex_budget_adopt "advisor:$job_id" || exit 75
if codex_start_held; then status=75; exit "$status"; fi
source "$script_dir/lib.d/parked-issues.sh"
jq -e '.members | type == "array" and length > 0 and all(.[]; .issue | type == "number" and . > 0 and floor == .)' "$job_dir/manifest.json" >/dev/null || exit 1
while IFS= read -r issue; do
  if zf_issue_parked "$issue"; then echo "advisor: parked cohort member $issue" > "$job_dir/answer.err"; status=75; exit "$status"; fi
done < <(jq -r '.members[].issue' "$job_dir/manifest.json")
[[ "$identity" =~ ^codex:([A-Za-z0-9._-]+):([A-Za-z0-9_-]+)$ ]] || exit 64
model="${BASH_REMATCH[1]}" effort="${BASH_REMATCH[2]}"
status=0
run_codex_text "$repo" "$model" "$effort" 85 "$job_dir/question.txt" "$job_dir/answer.err" "$model" advisor > "$job_dir/answer.out" || status=$?
exit "$status"
