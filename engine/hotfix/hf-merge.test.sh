#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../test-env.sh"
p=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d); trap 'rm -rf -- "$t" "$test_env_root"' EXIT
export HEAD_SHA=0123456789abcdef0123456789abcdef01234567
export ZF_ACCEPTANCE_USER=synthetic-acceptance-actor
# hf-merge reads the required names from required-pr-checks.json; the stub builds its
# rollup from the same file so the canned answer cannot drift from the merge bar again.
mkdir -p "$t/repo/.zenoforge/mac-autopilot" "$t/repo/tools"
printf "#!/usr/bin/env bash\nexit 0\n" > "$t/repo/tools/merge-pr.sh"
printf '{"required":["Config required check"]}\n' \
  > "$t/repo/.zenoforge/mac-autopilot/required-pr-checks.json"
export ZF_REPO_DIR="$t/repo" ZF_ENGINE_DIR="$(cd -- "$p/.." && pwd -P)"
export REQ="$t/repo/.zenoforge/mac-autopilot/required-pr-checks.json"
cat > "$t/gh" <<'STUB'
#!/usr/bin/env bash
[[ -z ${GH_TOKEN+x} ]]
case "$1 $2" in
 'pr view')
   if [[ "$*" == *'--json files'* ]]; then
     printf '%s\n' 'engine/hotfix/hf-merge.sh'
   else
     jq -cn --arg label "${LABEL:-hotfix}" --arg gate "${GATE:-SUCCESS}" \
       --arg accepted_by "$ZF_ACCEPTANCE_USER" \
       --arg head "$HEAD_SHA" \
       --arg acc "${ACC_HEAD:-0123456789abcdef0123456789abcdef01234567}" \
       --argjson required "$(jq -c '.required' "$REQ")" '
       def row(name; concl): {name:name,status:"COMPLETED",conclusion:concl,startedAt:"2026-10-30T00:00:00Z",detailsUrl:"https://github.com/example-maintainer/example-repo/actions/runs/100/job/101"};
       {title:"Fix",state:"OPEN",labels:[{name:$label}],headRefOid:$head,
        body:("<!-- vecta-hotfix-acceptance:start -->" + ({schema:"example.hotfix-acceptance/v1",status:"passed",accepted_by:$accepted_by,accepted_head_sha:$acc,evidence:"fixture verified the fix"}|tojson) + "<!-- vecta-hotfix-acceptance:end -->"),
        statusCheckRollup:($required|map(row(.;$gate)))}'
   fi ;;
 'pr merge') printf '%s\n' "$@" > "$LOG" ;;
esac
STUB
chmod +x "$t/gh"; export PATH="$t:$PATH" LOG="$t/log" GH_TOKEN=secret FAKE_GH="$t/gh"
gh() { "$FAKE_GH" "$@"; }
export -f gh
LABEL=other "$p/hf-merge.sh" 12 && exit 1
LABEL=hotfix GATE=FAILURE "$p/hf-merge.sh" 12 && exit 1
LABEL=hotfix "$p/hf-merge.sh" 12
grep -Fxq 'Fix [hotfix] (#12)' "$LOG"
mapfile -t merge_args < "$LOG"
matched_head=0
for ((i = 0; i < ${#merge_args[@]} - 1; i++)); do
  if [[ "${merge_args[$i]}" == --match-head-commit && "${merge_args[$((i + 1))]}" == "$HEAD_SHA" ]]; then
    matched_head=1
    break
  fi
done
[[ "$matched_head" == 1 ]]
grep -Fxq -- --repo "$LOG" && grep -Fxq -- ZenoWangzy/zenoforge "$LOG" || { echo 'hf-merge did not pass --repo to the engine merge'; exit 1; }
LABEL=hotfix GATE=IN_PROGRESS "$p/hf-merge.sh" 12 && exit 1
# Acceptance is checked from the PR body, with no separate CI check: a stale accepted head refuses.
LABEL=hotfix ACC_HEAD=fedcba9876543210fedcba9876543210fedcba98 "$p/hf-merge.sh" 12 && exit 1
true
