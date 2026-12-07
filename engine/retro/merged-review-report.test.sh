#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/merged-review-report"
mkdir -p "$fixture/bin" "$fixture/reviews"

cat >"$fixture/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$1:$2" in
  api:graphql) cat "$GH_SEARCH_JSON" ;;
  issue:view)
    case "$3" in
      101) printf '%s\n' '{"number":101,"createdAt":"2026-11-01T00:00:00Z"}' ;;
      102) printf '%s\n' '{"number":102,"createdAt":"2026-11-02T00:00:00Z"}' ;;
      103) printf '%s\n' '{"number":103,"createdAt":"2026-11-03T00:00:00Z"}' ;;
      *) exit 2 ;;
    esac
    ;;
  *) exit 2 ;;
esac
SH
chmod +x "$fixture/bin/gh"

cat >"$fixture/prs.json" <<'JSON'
{"data":{"search":{"issueCount":4,"nodes":[
  {"number":7001,"mergedAt":"2026-12-06T11:00:00Z","headRefName":"agent/issue-101","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","mergeCommit":{"oid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},"body":"Refs #101","closingIssuesReferences":{"nodes":[]}},
  {"number":7002,"mergedAt":"2026-12-06T12:00:00Z","headRefName":"feature/unknown","headRefOid":"cccccccccccccccccccccccccccccccccccccccc","mergeCommit":{"oid":"dddddddddddddddddddddddddddddddddddddddd"},"body":"Refs #102","closingIssuesReferences":{"nodes":[]}},
  {"number":7003,"mergedAt":"2026-12-06T13:00:00Z","headRefName":"agent/issue-103","headRefOid":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","mergeCommit":{"oid":"ffffffffffffffffffffffffffffffffffffffff"},"body":"Refs #103","closingIssuesReferences":{"nodes":[]}},
  {"number":7004,"mergedAt":"2026-12-07T00:05:00Z","headRefName":"agent/issue-104","headRefOid":"1111111111111111111111111111111111111111","mergeCommit":{"oid":"2222222222222222222222222222222222222222"},"body":"Refs #104","closingIssuesReferences":{"nodes":[]}}
],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}
JSON

printf '%s\n' 'VERDICT: NOT_READY' >"$fixture/reviews/review-7001-20261206T070000Z.md"
printf '%s\n' 'VERDICT: READY' >"$fixture/reviews/review-7001-r-20261206T090000Z.md"
printf '%s\n' 'VERDICT: READY' >"$fixture/reviews/review-7002-20261206T060000Z.md"
printf '%s\n' 'No verdict in this report' >"$fixture/reviews/review-7003-20261206T080000Z.md"
printf '%s\n' 'VERDICT: READY' >"$fixture/reviews/review-7004-20261206T000000Z.md"

export PATH="$fixture/bin:$PATH"
export GH_SEARCH_JSON="$fixture/prs.json"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/reviews"
bash "$here/merged-review-report.sh" 2026-12-06 --repo example/repo >"$fixture/report.txt"

grep -Fq 'Merged PR SHAs: 3' "$fixture/report.txt"
grep -Fq 'SHA coverage: 2/3 (66.7%)' "$fixture/report.txt"
grep -Fq 'First-pass rate: 1/2 (50.0%)' "$fixture/report.txt"
grep -Fq $'#7001\tbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\t#101\t2026-11-01T00:00:00Z\tNOT_READY\treview-7001-20261206T070000Z.md' "$fixture/report.txt"
grep -Fq $'#7002\tdddddddddddddddddddddddddddddddddddddddd\tcccccccccccccccccccccccccccccccccccccccc\t#102\t2026-11-02T00:00:00Z\tREADY\treview-7002-20261206T060000Z.md' "$fixture/report.txt"
grep -Fq $'#7003\tffffffffffffffffffffffffffffffffffffffff\teeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\t#103\t2026-11-03T00:00:00Z\tMISSING\t' "$fixture/report.txt"
if grep -Fq '#7004' "$fixture/report.txt"; then
  exit 1
fi
