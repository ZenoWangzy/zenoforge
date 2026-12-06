#!/usr/bin/env bash
# ci_spend.py：CI runner 时间里改变不了结论的部分——被取消的 job、未获批即被取代的 PR head、[skip ci] 提交上的产品 Postsubmit（L64/L65）。
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fail() { echo "ci_spend.test.sh: $*" >&2; exit 1; }
a="$test_env_root/ci-spend"; mkdir -p "$a"
A1=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; A2=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
B1=cccccccccccccccccccccccccccccccccccccccc; B2=dddddddddddddddddddddddddddddddddddddddd
echo "{\"units\":[{\"id\":\"pr-2\",\"pr\":2,\"stage\":\"review-pending\",\"history\":[{\"stage\":\"review-approve\",\"result\":\"$B1\"}]},{\"id\":\"pr-3\",\"pr\":3,\"stage\":\"review-pending\",\"history\":[]}]}" > "$a/units.json"
job() { printf '{"conclusion":"%s","started_at":"2026-10-21T10:00:00Z","completed_at":"2026-10-21T10:%s:00Z","runner_name":"%s"}' "$1" "$2" "${3-r1}"; }
run() { printf '{"id":%s,"name":"%s","event":"%s","head_branch":"%s","head_sha":"%s","status":"completed","created_at":"2026-10-21T%s:00Z","head_commit":{"message":"%s"}}' "$@"; }
cat > "$a/fixture.json" <<JSON
{"runs":[
 $(run 1 CI pull_request agent/a "$A1" 10:00 "feat: a"),
 $(run 2 CI pull_request agent/a "$A2" 11:00 "fix: a"),
 $(run 3 CI pull_request agent/b "$B1" 10:00 "feat: b"),
 $(run 4 CI pull_request agent/b "$B2" 11:00 "fix: b"),
 $(run 5 CI workflow_dispatch main "$A2" 11:30 "[skip ci] fix(agent): x"),
 $(run 6 CI push main "$B2" 11:40 "feat: merged"),
 {"id":7,"name":"public-text","event":"pull_request","head_branch":"agent/issue-3012",
  "head_sha":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","status":"completed","conclusion":"startup_failure",
  "run_attempt":1,"created_at":"2026-10-21T11:50:00Z","pull_requests":[{"number":3012}]}],
 "prs":[
  {"number":2,"additions":900,"deletions":200,"files":[
   {"path":"tests/parser.py","additions":300},
   {"path":"src/parser.test.ts","additions":300},
   {"path":"src/parser.ts","additions":300}]},
  {"number":3,"additions":900,"deletions":0,"files":[{"path":"src/product.py","additions":900}]}
 ],
 "jobs":{
  "1":[$(job success 10)],
  "2":[$(job success 20),$(job cancelled 05),$(job cancelled 30 "")],
  "3":[$(job failure 08)],
  "4":[$(job success 12)],
  "5":[$(job success 32)],
  "6":[$(job success 40)]}}
JSON
python3 - "$a/fixture.json" <<'FILES'
import json, sys
path = sys.argv[1]
fixture = json.load(open(path))
files = [{"path":f"src/product-{i}.py", "additions":6} for i in range(100)]
files.append({"path":"tests/test-late.py", "additions":300})
fixture["prs"].append({"number":4, "additions":900, "deletions":0, "files":files})
with open(path, "w") as stream:
    json.dump(fixture, stream)
FILES
out="$(python3 "$script_dir/ci_spend.py" --runtime "$a" --hours 5 --now 2026-10-21T12:00:00Z --fixture "$a/fixture.json")"
# 总计 10+25+8+12+32+40=127（无 runner 的排队取消不计）；浪费：run1 被取代且未获批 10、run2 取消 5、run5 非产品 Postsubmit 32；
# run3 被取代但获批过（B1），不算浪费。
got="$(jq -c '[.total_min, .waste_min, .by_reason.superseded_unapproved, .by_reason.cancelled, .by_reason.nonproduct_postsubmit]' "$a/ci-spend.json")"
[[ "$got" == '[127,47,10,5,32]' ]] || fail "classification wrong: $got ($out)"
[[ "$(jq -r .waste_pct "$a/ci-spend.json")" == 37.0 ]] || fail "waste share wrong: $(jq -r .waste_pct "$a/ci-spend.json")"
jq -e '.pr_failed_cancelled_pct > 23.6 and .pr_failed_cancelled_pct < 23.7' "$a/ci-spend.json" >/dev/null || fail "failed and cancelled PR runner share wrong: $(jq -r .pr_failed_cancelled_pct "$a/ci-spend.json")"
grep -Fq 'PR-WORKFLOW-STARTUP-FAILURE reader=ci_spend.py run=7 attempt=1 event=pull_request workflow=public-text PRs=3012 head=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee' "$a/alerts/node-health.md" \
  || fail 'PR startup_failure alert did not name its reader and run'
grep -Fxq '  success main CI 72min' <<<"$out" && grep -Fxq '  cancelled agent/a CI 5min' <<<"$out" || fail "breakdown rows wrong: $out"
# 已完成 run 的 job 分钟进缓存，下一次采样不再取
jq -e 'has("1") and has("6")' "$a/ci-spend-cache.json" >/dev/null || fail 'completed runs not cached'
jq '.jobs = {}' "$a/fixture.json" > "$a/fixture2.json"
python3 "$script_dir/ci_spend.py" --runtime "$a" --hours 5 --now 2026-10-21T12:00:00Z --fixture "$a/fixture2.json" >/dev/null
[[ "$(jq -r .total_min "$a/ci-spend.json")" == 127 ]] || fail 'cached job minutes not reused'
[[ "$(grep -c 'PR-WORKFLOW-STARTUP-FAILURE reader=ci_spend.py run=7 attempt=1' "$a/alerts/node-health.md")" == 1 ]] || fail 'startup_failure alert was duplicated for the same run attempt'
jq -e '.lines == {"2":1100,"3":900,"4":900} and .nontest_added == {"2":300,"3":900,"4":600}' "$a/pr-sizes.json" >/dev/null \
  || fail "fixture PR sizes or non-test additions wrong: $(cat "$a/pr-sizes.json" 2>/dev/null)"
python3 - "$script_dir" <<'CHECK' || fail 'test-path classification changed'
import sys
sys.path.insert(0, sys.argv[1])
import node_health as n
tests = ["test/a", "tests/a", "__tests__/a", "fixture/a", "fixtures/a", "__snapshots__/a",
         "eval/a", "eval-ci/a", "eval_data/a", "src/a.test.py", "src/a.spec.ts", "src/a.snap"]
products = ["contest/a", "src/mytests/a", "src/a.snapshot", "src/test_a.py"]
assert all(n.is_test_path(path) for path in tests), tests
assert not any(n.is_test_path(path) for path in products), products
CHECK
python3 - "$script_dir" "$a" <<'CHECK' || fail 'fixture non-test added-line share or size bands wrong'
import datetime as dt, json, sys
sys.path.insert(0, sys.argv[1])
import node_health as n
root = sys.argv[2]
units = json.load(open(root + "/units.json"))["units"]
sizes = json.load(open(root + "/pr-sizes.json"))
now = dt.datetime(2026, 10, 21, 12, tzinfo=dt.timezone.utc)
rows, large = n.rework_by_size(units, sizes["lines"], sizes["nontest_added"], now-dt.timedelta(days=30), now)
assert large == 50.0, large
assert [row["units"] for row in rows] == [0, 0, 2, 0], rows
CHECK

# The previous 500-PR census omitted 41 active-window ledger PRs in #4482.
# A real sampling run queries ledger PRs, refreshes open heads, and reuses
# immutable merged sizes; a failed query leaves the missing size visible.
cat > "$a/units.json" <<'JSON'
{"units":[
 {"id":"pr-201","pr":201,"stage":"merged","history":[{"stage":"merged","at":"2026-10-20T12:00:00Z"}]},
 {"id":"pr-202","pr":202,"stage":"review-pending","history":[]},
 {"id":"pr-203","pr":203,"stage":"merged","history":[{"stage":"merged","at":"2026-10-20T12:00:00Z"}]},
 {"id":"pr-204","pr":204,"stage":"merged","history":[{"stage":"merged","at":"2026-08-01T12:00:00Z"}]}
]}
JSON
echo '{"lines":{"201":400,"203":500},"states":{"201":"MERGED","203":"MERGED"},"nontest_added":{"201":999,"203":999}}' > "$a/pr-sizes.json"
python3 - "$a/pr-data.json" <<'DATA'
import json, sys
nodes = [{"path":f"src/product-{i}.py", "additions":6} for i in range(100)]
json.dump({
    "201":{"additions":400,"deletions":0,"state":"MERGED",
          "files":{"totalCount":1,"nodes":[{"path":"src/old.py","additions":400}],"pageInfo":{"hasNextPage":False,"endCursor":None}}},
    "202":{"additions":900,"deletions":0,"state":"OPEN",
          "files":{"totalCount":101,"nodes":nodes,"pageInfo":{"hasNextPage":True,"endCursor":"files-page-1"}},
          "nextPages":{"files-page-1":{"totalCount":101,"nodes":[{"path":"tests/test-late.py","additions":300}],
                                         "pageInfo":{"hasNextPage":False,"endCursor":None}}}},
    "203":{"additions":200,"deletions":300,"state":"MERGED",
          "files":{"totalCount":2,"nodes":[{"path":"src/a.py","additions":120},
                                                {"path":"src/b.py","additions":80}],"pageInfo":{"hasNextPage":False,"endCursor":None}}},
}, open(sys.argv[1], "w"))
DATA
cat > "$a/gh-real" <<'PY'
#!/usr/bin/env python3
import json, os, re, sys
from pathlib import Path
root = Path(os.environ["SIZE_TEST_ROOT"])
args = sys.argv[1:]
if args[:3] == ["api", "--paginate", "--slurp"]:
    path = args[3]
    with (root / "api.log").open("a") as out:
        out.write(path + "\n")
    job = re.search(r"actions/runs/(\d+)/jobs", path)
    if job:
        print(json.dumps([{"jobs": json.loads((root / f"jobs-{job.group(1)}.json").read_text())}]))
    elif (root / "runs.json").exists():
        print((root / "runs.json").read_text())
    else:
        print(json.dumps([{"workflow_runs": []}]))
elif args[:2] == ["api", "graphql"]:
    query = " ".join(args)
    numbers = re.findall(r"p(\d+):pullRequest\(number:\d+\)", query)
    cursors = dict(re.findall(r'p(\d+):pullRequest\(number:\d+\)\s*\{[^{}]*?files\(first:100,after:"([^"]+)"\)', query))
    with (root / "queries.log").open("a") as out:
        out.write(",".join(numbers) + "\n")
    with (root / "fields.log").open("a") as out:
        out.write(" ".join(args) + "\n")
    if (root / "query-failed").exists():
        sys.exit(1)
    data = json.loads((root / "pr-data.json").read_text())
    result = {}
    for n in numbers:
        pr = data.get(n)
        if isinstance(pr, dict):
            pr = dict(pr)
            pages = pr.pop("nextPages", {})
            if n in cursors:
                page = pages.get(cursors[n])
                if (root / "incomplete-page").exists() and n == "202":
                    page = {"totalCount":101,"nodes":[],"pageInfo":{"hasNextPage":False,"endCursor":None}}
                if page is not None:
                    pr["files"] = page
            result["p" + n] = pr
        else:
            result["p" + n] = pr
    print(json.dumps({"data": {"repository": result}}))
else:
    print("[]")
PY
chmod +x "$a/gh-real"
export SIZE_TEST_ROOT="$a" ZF_GH_REAL_CLI="$a/gh-real"
export PATH="$script_dir/../gh-shim:$PATH"
python3 "$script_dir/ci_spend.py" --runtime "$a" --hours 5 --now 2026-10-21T12:00:00Z >/dev/null
jq -e '.nontest_added_version == 2 and .lines == {"201":400,"202":900,"203":500} and .states == {"201":"MERGED","202":"OPEN","203":"MERGED"} and .nontest_added == {"201":400,"202":600,"203":200}' "$a/pr-sizes.json" >/dev/null \
  || fail 'ledger PR batch omitted sizes, non-test additions, or the undated active PR'
[[ "$(head -1 "$a/queries.log")" == '201,202,203' && "$(tail -1 "$a/queries.log")" == '202' ]] || fail 'old cache migration, closed-PR reuse, or file pagination is wrong'
grep -q 'files(first:100)' "$a/fields.log" || fail 'GitHub query omitted the first 100 changed files'
touch "$a/incomplete-page"
python3 "$script_dir/ci_spend.py" --runtime "$a" --hours 5 --now 2026-10-21T12:15:00Z >/dev/null
jq -e '.lines["202"] == 900 and (.nontest_added | has("202") | not)' "$a/pr-sizes.json" >/dev/null \
  || fail 'an incomplete file page reported an exact partial count'
cat > "$a/pr-data.json" <<'JSON'
{"202":{"additions":50,"deletions":50,"state":"OPEN","files":{"totalCount":1,"nodes":[{"path":"src/new.py","additions":50}],"pageInfo":{"hasNextPage":false,"endCursor":null}}},
 "203":{"additions":999,"deletions":999,"state":"MERGED","files":{"totalCount":1,"nodes":[{"path":"src/old.py","additions":999}],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}
JSON
python3 "$script_dir/ci_spend.py" --runtime "$a" --hours 5 --now 2026-10-21T12:30:00Z >/dev/null
jq -e '.lines == {"201":400,"202":100,"203":500} and .nontest_added == {"201":400,"202":50,"203":200}' "$a/pr-sizes.json" >/dev/null \
  || fail 'open PR size was not refreshed or merged size was not reused'
[[ "$(tail -1 "$a/queries.log")" == '202' ]] || fail 'the second sample fetched immutable PR sizes again'
# --repo names the repo in the runs, jobs and GraphQL calls; cold job fetches run in parallel and feed the breakdown.
: > "$a/api.log"
cat > "$a/runs.json" <<JSON
[{"workflow_runs":[$(run 901 CI pull_request agent/x "$A1" 12:10 "feat: x"),$(run 902 CI pull_request agent/y "$A2" 12:20 "fix: y")]}]
JSON
echo "[$(job success 13)]" > "$a/jobs-901.json"
echo "[$(job failure 04)]" > "$a/jobs-902.json"
python3 "$script_dir/ci_spend.py" --runtime "$a" --hours 5 --now 2026-10-21T12:30:00Z --repo test/product > "$a/repo.out"
grep -qx 'repos/test/product/actions/runs/901/jobs?filter=all&per_page=100' "$a/api.log" && grep -q '^repos/test/product/actions/runs?' "$a/api.log" \
  || fail "--repo not used for the runs and jobs calls: $(cat "$a/api.log")"
grep -q 'repository(owner:"test",name:"product")' "$a/fields.log" || fail '--repo not used for PR size queries'
grep -Fxq '  success agent/x CI 13min' "$a/repo.out" && grep -Fxq '  failure agent/y CI 4min' "$a/repo.out" || fail "breakdown rows missing: $(cat "$a/repo.out")"
[[ "$(jq -r .total_min "$a/ci-spend.json")" == 17 ]] || fail "parallel job minutes wrong: $(jq -r .total_min "$a/ci-spend.json")"
if python3 "$script_dir/ci_spend.py" --runtime "$a" --repo 'bad/../x' >/dev/null 2>&1; then fail '--repo accepted a path'; fi
rm -f "$a/runs.json"
touch "$a/query-failed"
python3 "$script_dir/ci_spend.py" --runtime "$a" --hours 5 --now 2026-10-21T13:00:00Z >/dev/null
jq -e '(.lines | has("202") | not) and (.nontest_added | has("202") | not) and .lines["201"] == 400 and .lines["203"] == 500' "$a/pr-sizes.json" >/dev/null \
  || fail 'a failed size query reused an unverified open PR size'
# approval-carried: the merge sha in "clean main merge <sha> on approved <sha>" counts as approved, and a failed superseded run is not waste.
# Expected superseded_unapproved = 6 min: only run 15 (superseded, unapproved, all green) counts.
c="$a/carry"; mkdir -p "$c"
H=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee; N=ffffffffffffffffffffffffffffffffffffffff; G=1111111111111111111111111111111111111111
K=2222222222222222222222222222222222222222; J=3333333333333333333333333333333333333333; M=4444444444444444444444444444444444444444
echo "{\"units\":[{\"id\":\"pr-40\",\"pr\":40,\"stage\":\"review-pending\",\"history\":[{\"stage\":\"approval-carried\",\"result\":\"clean main merge $H on approved $J\"}]}]}" > "$c/units.json"
cat > "$c/fixture.json" <<JSON
{"runs":[
 $(run 11 CI pull_request agent/c "$H" 10:00 "feat: c"),
 $(run 12 CI pull_request agent/c "$N" 11:00 "fix: c"),
 $(run 13 CI pull_request agent/d "$G" 10:00 "feat: d"),
 $(run 14 CI pull_request agent/d "$K" 11:00 "fix: d"),
 $(run 15 CI pull_request agent/e "$J" 10:00 "feat: e"),
 $(run 16 CI pull_request agent/e "$M" 11:00 "fix: e")],
 "jobs":{"11":[$(job success 10)],"13":[$(job failure 08)],"15":[$(job success 06)]}}
JSON
python3 "$script_dir/ci_spend.py" --runtime "$c" --hours 5 --now 2026-10-21T12:00:00Z --fixture "$c/fixture.json" >/dev/null
[[ "$(jq -r .by_reason.superseded_unapproved "$c/ci-spend.json")" == 6 ]] \
  || fail "approval-carried or failed-superseded case wrong: $(cat "$c/ci-spend.json")"
m="$test_env_root/ci-spend-main"; mkdir -p "$m"; echo '{"units":[]}' > "$m/units.json"
mrun() { printf '{"id":%s,"name":"engine-tests","event":"push","head_branch":"main","head_sha":"%s","status":"completed","conclusion":"%s","created_at":"2026-10-21T%s:00Z","updated_at":"2026-10-21T%s:00Z","head_commit":{"message":"m"}}' "$1" "$A1" "$2" "$3" "$4"; }
cat > "$m/fixture.json" <<JSON
{"runs":[],"engine_runs":[
 $(mrun 10 failure 10:00 10:20),
 $(mrun 11 cancelled 10:05 10:06),
 $(mrun 12 cancelled 10:10 10:12),
 $(mrun 13 success 10:30 10:50)],
 "jobs":{"10":[$(job failure 20)],"11":[],"12":[$(job cancelled 02)],"13":[$(job success 20)]}}
JSON
python3 "$script_dir/ci_spend.py" --runtime "$m" --hours 5 --now 2026-10-21T12:00:00Z --fixture "$m/fixture.json" >/dev/null
jq -e '.main_push == {replaced_while_queued:1,cancelled:1,covered_merges:4,merge_to_cover_median_min:40,merge_to_cover_max_min:45,red_episodes:1,red_longest_min:30,red_open_min:null}' "$m/ci-spend.json" >/dev/null \
  || fail "main push numbers wrong: $(jq -c .main_push "$m/ci-spend.json")"
pr_share_case() {
  local label="$1" failed_seconds="$2" success_seconds="$3" expected="$4"
  local root="$test_env_root/ci-spend-$label" failed_end success_end jobs
  mkdir -p "$root"; echo '{"units":[]}' > "$root/units.json"
  printf -v failed_end '%02d' "$failed_seconds"
  jobs="{\"conclusion\":\"failure\",\"started_at\":\"2026-10-21T10:00:00Z\",\"completed_at\":\"2026-10-21T10:00:${failed_end}Z\",\"runner_name\":\"r1\"}"
  if (( success_seconds > 0 )); then
    printf -v success_end '%02d' "$success_seconds"
    jobs+=",{\"conclusion\":\"success\",\"started_at\":\"2026-10-21T10:00:00Z\",\"completed_at\":\"2026-10-21T10:00:${success_end}Z\",\"runner_name\":\"r1\"}"
  fi
  cat > "$root/fixture.json" <<JSON
{"runs":[{"id":1,"name":"CI","event":"pull_request","head_branch":"agent/precision","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","status":"completed","created_at":"2026-10-21T10:00:00Z","head_commit":{"message":"feat"}}],"jobs":{"1":[$jobs]}}
JSON
  python3 "$script_dir/ci_spend.py" --runtime "$root" --hours 5 --now 2026-10-21T12:00:00Z --fixture "$root/fixture.json" >/dev/null
  jq -e ".pr_failed_cancelled_pct == $expected" "$root/ci-spend.json" >/dev/null || fail "a $expected% PR runner share was not preserved"
}
pr_share_case 20 1 4 20
pr_share_case 100 5 0 100
wall_run() { printf '{"id":%s,"name":"CI","event":"%s","head_branch":"agent/wall","head_sha":"%s","status":"completed","created_at":"2026-10-21T09:00:00Z","run_started_at":"2026-10-21T10:00:00Z","updated_at":"2026-10-21T%s:00Z"}' "$1" "$2" "$3" "$4"; }
w="$test_env_root/ci-spend-wall-three"; mkdir -p "$w"; echo '{"units":[]}' > "$w/units.json"
cat > "$w/fixture.json" <<JSON
{"runs":[
 $(wall_run 701 pull_request "$A1" 10:10),
 $(wall_run 702 pull_request "$A2" 10:20),
 $(wall_run 703 pull_request_target "$B1" 10:40),
 $(wall_run 704 push "$B2" 11:30)],"jobs":{}}
JSON
wall_out="$(python3 "$script_dir/ci_spend.py" --runtime "$w" --now 2026-10-21T12:00:00Z --fixture "$w/fixture.json")"
grep -Fq 'pr_wall_p50_min=20.0' <<<"$wall_out" || fail "PR wall median did not exclude push run: $wall_out"
jq -e '.pr_wall_p50_min == null and .pr_wall_p90_min == null' "$w/ci-spend.json" >/dev/null \
  || fail "small PR wall sample should not be scored: $(jq -c '[.pr_wall_p50_min,.pr_wall_p90_min]' "$w/ci-spend.json")"
w="$test_env_root/ci-spend-wall-five"; mkdir -p "$w"; echo '{"units":[]}' > "$w/units.json"
cat > "$w/fixture.json" <<JSON
{"runs":[
 $(wall_run 711 pull_request "$A1" 10:10),
 $(wall_run 712 pull_request "$A2" 10:20),
 $(wall_run 713 pull_request_target "$B1" 10:40),
 $(wall_run 714 pull_request_target "$B2" 10:20),
 $(wall_run 715 pull_request "$A1" 10:20),
 $(wall_run 716 push "$A2" 11:30)],"jobs":{}}
JSON
python3 "$script_dir/ci_spend.py" --runtime "$w" --now 2026-10-21T12:00:00Z --fixture "$w/fixture.json" >/dev/null
jq -e '.pr_wall_p50_min == 20 and .pr_wall_p90_min == 40' "$w/ci-spend.json" >/dev/null \
  || fail "PR wall percentiles or five-run threshold wrong: $(jq -c '[.pr_wall_p50_min,.pr_wall_p90_min]' "$w/ci-spend.json")"
echo 'ci_spend.test.sh: PASS'
