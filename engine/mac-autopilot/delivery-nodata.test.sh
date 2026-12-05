#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
python3 -I - "$script_dir" "$test_env_root" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
from contextlib import redirect_stderr
import io
import json
import os
import subprocess
import sys
from unittest import mock

sys.path.insert(0, sys.argv[1])
import node_health as health

test_root = Path(sys.argv[2])

# Engine version directories are immutable and have no Git metadata of their own.
version_id = "engine-build-fixture"
version_source = test_root / "engine-versions" / version_id / "engine" / "mac-autopilot"
version_source.mkdir(parents=True)
real_run = health.subprocess.run

def unexpected_git(*args, **kwargs):
    raise AssertionError("source_commit tried git inside an immutable engine version")

health.subprocess.run = unexpected_git
try:
    assert health.source_commit(str(version_source)) == version_id
finally:
    health.subprocess.run = real_run

now = datetime(2026, 11, 13, 22, 24, 25, tzinfo=timezone.utc)
acceptances = [{"issue": 101, "sha": "b" * 40, "at": "2026-11-12T12:00:00Z"}]
timeout_bin = test_root / "timeout-gh-bin"
timeout_bin.mkdir()
timeout_gh = timeout_bin / "gh"
timeout_gh.write_text("#!/bin/sh\nexec python3 -c 'import time; time.sleep(2)'\n")
timeout_gh.chmod(0o755)
old_timeout = health.GH_DELIVERY_CENSUS_TIMEOUT
health.GH_DELIVERY_CENSUS_TIMEOUT = 0.05
unavailable = {}
stderr = io.StringIO()
with mock.patch.dict(os.environ, {"PATH": str(timeout_bin) + os.pathsep + os.environ["PATH"]}):
    with redirect_stderr(stderr):
        issue_rows, pr_rows = health.gh_delivery_rows(
            "example-maintainer/example-repo", now, units=[], release_events=acceptances,
            delivery_unavailable=unavailable)
health.GH_DELIVERY_CENSUS_TIMEOUT = old_timeout

assert issue_rows is None and pr_rows is None, (issue_rows, pr_rows)
timed_out_metrics = health.delivery_metrics(
    [], issue_rows, pr_rows, acceptances, [], now,
    "example-maintainer/example-repo", reverted_merge_times={}, delivery_unavailable=unavailable)
metric_id = "delivery.revert_rate_30d_pct"
value = timed_out_metrics["values"][metric_id]
assert value is None, timed_out_metrics
assert timed_out_metrics["details"]["accepted_units_30d"] == 1, timed_out_metrics
assert timed_out_metrics["details"]["lead_time_samples_30d"] is None, timed_out_metrics
timeout_reasons = {"issues": "timeout 0.05s", "prs": "timeout 0.05s"}
assert unavailable == timeout_reasons, unavailable
assert timed_out_metrics["details"]["delivery_unavailable"] == timeout_reasons, timed_out_metrics["details"]
assert json.loads(json.dumps({"delivery": timed_out_metrics["details"]}))["delivery"]["delivery_unavailable"] == timeout_reasons
assert stderr.getvalue().splitlines() == [
    "node_health: delivery input issues unavailable: timeout 0.05s",
    "node_health: delivery input prs unavailable: timeout 0.05s",
], stderr.getvalue()
assert health.status_of(value, *health.CRITERIA[metric_id][2:]) == "NO-DATA"

# A complete census with no matching revert markers is the distinct, measured 0.0 case.
merge_sha = "a" * 40
complete_inputs = (
    [{"id": "issue-101", "issue": 101, "pr": 201, "merge_sha": merge_sha,
      "history": [{"stage": "merged", "at": "2026-11-10T10:00:00Z"}]}],
    [{"number": 101, "createdAt": "2026-11-09T12:00:00Z"}],
    [{"number": 201, "mergedAt": "2026-11-10T10:00:00Z",
      "mergeCommit": {"oid": merge_sha}}],
    [{"issue": 101, "sha": "c" * 40, "at": "2026-11-10T12:00:00Z"}],
)
complete = health.delivery_metrics(
    *complete_inputs, [], now, "example-maintainer/example-repo", reverted_merge_times={})
assert complete["values"][metric_id] == 0.0, complete
assert health.status_of(complete["values"][metric_id], *health.CRITERIA[metric_id][2:]) == "OK"

# A failed Git revert census is different from a successful census with no revert markers.
unreadable_reverts = health.delivery_metrics(
    *complete_inputs, [], now, "example-maintainer/example-repo", reverted_merge_times=None)
assert unreadable_reverts["values"][metric_id] is None, unreadable_reverts
assert health.status_of(None, *health.CRITERIA[metric_id][2:]) == "NO-DATA"

real_run = health.subprocess.run
def timeout_git(command, *args, **kwargs):
    raise subprocess.TimeoutExpired(command, kwargs.get("timeout"))
health.subprocess.run = timeout_git
revert_unavailable = {}
revert_stderr = io.StringIO()
try:
    with redirect_stderr(revert_stderr):
        assert health.git_revert_times("missing-repo", delivery_unavailable=revert_unavailable) is None
finally:
    health.subprocess.run = real_run
revert_metrics = health.delivery_metrics(
    *complete_inputs, [], now, "example-maintainer/example-repo", reverted_merge_times=None,
    delivery_unavailable=revert_unavailable)
assert revert_unavailable == {"reverts": "timeout 20s"}, revert_unavailable
assert revert_metrics["details"]["delivery_unavailable"] == revert_unavailable, revert_metrics
assert revert_stderr.getvalue().splitlines() == [
    "node_health: delivery input reverts unavailable: timeout 20s"
], revert_stderr.getvalue()

abbreviated_root = test_root / "abbreviated-revert-git"
abbreviated_root.mkdir()
def abbreviated_git(*args, env=None):
    return subprocess.run(["git", *args], cwd=abbreviated_root, check=True, text=True, capture_output=True, env=env)
abbreviated_git("init", "-b", "main")
abbreviated_git("config", "user.name", "fixture")
abbreviated_git("config", "user.email", "fixture@example.test")
(abbreviated_root / "change.txt").write_text("merged change\n")
abbreviated_git("add", "change.txt")
merged_at = datetime(2026, 11, 9, 12, 0, tzinfo=timezone.utc)
merge_git_date = merged_at.strftime("%Y-%m-%dT%H:%M:%SZ")
merge_env = dict(os.environ, GIT_AUTHOR_DATE=merge_git_date, GIT_COMMITTER_DATE=merge_git_date)
abbreviated_git("commit", "-m", "merged change", env=merge_env)
abbreviated_merge_sha = abbreviated_git("rev-parse", "HEAD").stdout.strip()
reverted_at = datetime(2026, 11, 10, 12, 0, tzinfo=timezone.utc)
revert_git_date = reverted_at.strftime("%Y-%m-%dT%H:%M:%SZ")
revert_env = dict(os.environ, GIT_AUTHOR_DATE=revert_git_date, GIT_COMMITTER_DATE=revert_git_date)
abbreviated_git("commit", "--allow-empty", "-m", f"This reverts commit {abbreviated_merge_sha[:12]}.", env=revert_env)
revert_sha = abbreviated_git("rev-parse", "HEAD").stdout.strip()
abbreviated_git("update-ref", "refs/remotes/origin/main", "HEAD")
revert_shas = {}
reverted = health.git_revert_times(str(abbreviated_root), "refs/remotes/origin/main", revert_shas=revert_shas)
assert reverted == {abbreviated_merge_sha: reverted_at}, reverted
assert revert_shas == {abbreviated_merge_sha: revert_sha}, revert_shas
rate, reverted_units = health.delivery_diagnostics.merge_revert_rate(
    [({"id": "merged-1", "merge_sha": abbreviated_merge_sha}, merged_at)], reverted, revert_shas,
    datetime(2026, 11, 11, 12, 0, tzinfo=timezone.utc))
assert rate == 100 and reverted_units == [
    {"unit": "merged-1", "merge_sha": abbreviated_merge_sha, "revert_sha": revert_sha}
], (rate, reverted_units)

# Last good census: a refused issue list uses the stored rows, labelled with their fetch time, for 24 h only.
store_root = test_root / "runtime-last-good"
store_root.mkdir()
store_path = str(store_root / health.delivery_diagnostics.LAST_GOOD)
fake_bin = test_root / "fake-gh-census-bin"
fake_bin.mkdir()
fake_gh = fake_bin / "gh"
fake_gh.write_text(
    "#!/bin/sh\n"
    "case \"$1 $2\" in\n"
    "  \"issue list\") if [ -n \"$FAKE_GH_ISSUES_REFUSED\" ]; then echo 'rate limited' >&2; exit 75; fi\n"
    "    echo '[{\"number\":101,\"createdAt\":\"2026-11-09T12:00:00Z\"}]' ;;\n"
    "  \"api graphql\") echo '{\"data\":{\"search\":{\"pageInfo\":{\"hasNextPage\":false,\"endCursor\":null},"
    "\"nodes\":[{\"number\":201,\"mergedAt\":\"2026-11-10T10:00:00Z\",\"mergeCommit\":{\"oid\":\"" + merge_sha + "\"}}]}}}' ;;\n"
    "  *) exit 1 ;;\n"
    "esac\n")
fake_gh.chmod(0o755)

def census(at, env, path=store_path):
    unavailable, served, stderr = {}, {}, io.StringIO()
    with mock.patch.dict(os.environ, {"PATH": str(fake_bin) + os.pathsep + os.environ["PATH"], **env}):
        with redirect_stderr(stderr):
            issues, prs = health.gh_delivery_rows(
                "example-maintainer/example-repo", at, units=complete_inputs[0], release_events=complete_inputs[3],
                delivery_unavailable=unavailable, last_good_path=path, served=served)
    metrics = health.delivery_metrics(
        complete_inputs[0], issues, prs, complete_inputs[3], [], at, "example-maintainer/example-repo",
        reverted_merge_times={}, delivery_unavailable=unavailable, rows_from=served.get("rows_from"))
    return metrics, stderr.getvalue().splitlines(), served

fresh, fresh_stderr, fresh_served = census(now, {})
saved = json.loads(Path(store_path).read_text())
assert saved["at"] == "2026-11-13T22:24:25Z" and len(saved["issues"]) == 1 and len(saved["prs"]) == 1, saved
assert fresh["values"]["delivery.revert_rate_30d_pct"] == 0.0 and fresh["values"]["delivery.unlinked_units_30d"] == 0, fresh
assert fresh_stderr == [] and fresh_served == {} and fresh["details"]["rows_from"] is None, (fresh_stderr, fresh_served)
assert not any(health.delivery_diagnostics.data_at(mid, fresh["details"]["rows_from"]) for mid in fresh["values"]), "fresh rows carry no data time"

refused, refused_stderr, refused_served = census(now, {"FAKE_GH_ISSUES_REFUSED": "1"})
for metric_id in ("delivery.revert_rate_30d_pct", "delivery.unlinked_units_30d"):
    assert refused["values"][metric_id] is not None and refused["values"][metric_id] == fresh["values"][metric_id], (metric_id, refused["values"])
assert refused_served == {"rows_from": "2026-11-13T22:24Z"} and refused["details"]["rows_from"] == "2026-11-13T22:24Z", refused["details"]
refused_data_at = {mid: health.delivery_diagnostics.data_at(mid, refused["details"]["rows_from"]) for mid in refused["values"] if mid.startswith("delivery.")}
assert refused_data_at["delivery.revert_rate_30d_pct"] == {"data_at": "2026-11-13T22:24Z"}, refused_data_at
assert refused_data_at["delivery.unlinked_units_30d"] == {"data_at": "2026-11-13T22:24Z"}, refused_data_at
assert all(value == {"data_at": "2026-11-13T22:24Z"} for value in refused_data_at.values()), refused_data_at
assert health.delivery_diagnostics.data_at("host.github_net_failures_per_hour", refused["details"]["rows_from"]) == {}, "non-delivery rows get no data time"
assert refused_stderr == [
    "node_health: delivery input issues unavailable: rc 75: rate limited",
    "node_health: delivery input issues unavailable: rc 75: rate limited; using rows from 2026-11-13T22:24Z",
], refused_stderr
assert json.loads(Path(store_path).read_text())["at"] == "2026-11-13T22:24:25Z"

stale_at = now + timedelta(hours=25)
stale, stale_stderr, stale_served = census(stale_at, {"FAKE_GH_ISSUES_REFUSED": "1"})
assert stale["values"]["delivery.revert_rate_30d_pct"] is None and stale["values"]["delivery.unlinked_units_30d"] is None, stale["values"]
assert health.status_of(stale["values"]["delivery.revert_rate_30d_pct"], *health.CRITERIA["delivery.revert_rate_30d_pct"][2:]) == "NO-DATA"
assert stale_served == {} and stale_stderr == ["node_health: delivery input issues unavailable: rc 75: rate limited"], stale_stderr
assert not any(health.delivery_diagnostics.data_at(mid, stale["details"]["rows_from"]) for mid in stale["values"]), "a stale store must not date any row"

empty, empty_stderr, empty_served = census(now, {"FAKE_GH_ISSUES_REFUSED": "1"}, str(store_root / "absent.json"))
assert empty["values"]["delivery.revert_rate_30d_pct"] is None and empty["values"]["delivery.unlinked_units_30d"] is None, empty["values"]
assert empty_served == {} and len(empty_stderr) == 1, empty_stderr
assert not any(health.delivery_diagnostics.data_at(mid, empty["details"]["rows_from"]) for mid in empty["values"]), "no store, no data time"

print("delivery no-data causes: PASS")
PY
