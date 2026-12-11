import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from datetime import datetime, timezone
from io import StringIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import issue_flow
import issue_flow_index
import issue_flow_sources


class IssueFlowIntegration(unittest.TestCase):
    def test_cli_defaults_to_configured_factory_repo(self):
        repo = "fixture/factory"
        now = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        source_data = {"repo": repo, "fetched_epoch": now.timestamp(),
                       "fetched_at": issue_flow.iso_time(now), "issues": [], "pulls": [], "limited": False}
        output = StringIO()
        with tempfile.TemporaryDirectory() as home, \
                patch.dict(os.environ, {"ZF_FACTORY_REPO": repo, "ZF_REPO": "fixture/fallback"}), \
                patch.object(issue_flow_sources, "fetch_sources", return_value=source_data) as fetch_sources, \
                patch.object(issue_flow_index, "read_events", return_value=([], [])), \
                patch.object(sys, "argv", ["issue_flow.py", "--home", home, "--now", str(now.timestamp())]), \
                redirect_stdout(output):
            self.assertEqual(issue_flow.main(), 0)
        self.assertEqual(json.loads(output.getvalue())["report"]["repo"], repo)
        fetch_sources.assert_called_once_with(repo, now, None)

    def test_default_report_loaders_follow_factory_repo_then_repo_then_compatibility_default(self):
        now = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        compatibility_repo = "fixture/compatibility"
        cases = (
            ({"ZF_FACTORY_REPO": "fixture/factory", "ZF_REPO": "fixture/repo"}, "fixture/factory"),
            ({"ZF_FACTORY_REPO": "", "ZF_REPO": "fixture/repo"}, "fixture/repo"),
            ({"ZF_FACTORY_REPO": "", "ZF_REPO": ""}, compatibility_repo),
        )
        for environment, expected_repo in cases:
            source_data = {"repo": expected_repo, "fetched_epoch": now.timestamp(),
                           "fetched_at": issue_flow.iso_time(now), "issues": [], "pulls": [], "limited": False}
            for loader in (issue_flow.load_report, issue_flow.load_dashboard_view):
                with self.subTest(environment=environment, loader=loader.__name__), \
                        tempfile.TemporaryDirectory() as home, \
                        patch.dict(os.environ, environment), \
                        patch.object(issue_flow, "ZENOFORGE_REPO", compatibility_repo), \
                        patch.object(issue_flow_sources, "fetch_sources", return_value=source_data) as fetch_sources, \
                        patch.object(issue_flow_index, "read_events", return_value=([], [])):
                    result = loader(home, now=now, units=[])
                report = result if loader is issue_flow.load_report else result["report"]
                self.assertEqual(report["repo"], expected_repo)
                fetch_sources.assert_called_once_with(expected_repo, now, None)

    def test_closed_pull_reference_links_older_pull_data_to_issue(self):
        repo = "fixture/issue-flow"
        now = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        issue = {"repo": repo, "number": 2054, "title": "delayed close",
                 "url": "https://github.com/fixture/issue-flow/issues/2054", "state": "CLOSED",
                 "createdAt": "2026-11-29T00:00:00Z", "closedAt": "2026-11-29T07:00:00Z",
                 "closedByPullRequestsReferences": [{"number": 7054,
                     "url": "https://github.com/fixture/issue-flow/pull/7054",
                     "repository": {"name": "issue-flow", "owner": {"login": "fixture"}}}]}
        pull = {"repo": repo, "number": 7054, "url": "https://github.com/fixture/issue-flow/pull/7054",
                "createdAt": "2026-11-29T04:00:00Z", "mergedAt": "2026-11-29T06:00:00Z"}
        worker = self.worker(repo, 2054, "delayed-worker", "2026-11-29T01:00:00Z", "2026-11-29T02:00:00Z")
        report = issue_flow.build_report(repo, [issue], [pull], [worker], [], now=now)
        item = report["items"][0]
        self.assertEqual(item["pr_created_at"], "2026-11-29T04:00:00Z")
        self.assertEqual(item["merged_at"], "2026-11-29T06:00:00Z")
        self.assertEqual(item["segments"]["pr_to_merge"]["seconds"], 7200)
        self.assertEqual(item["segments"]["merge_to_closed"]["seconds"], 3600)

    def test_closed_issue_uses_the_merged_pull_request(self):
        repo = "fixture/issue-flow"
        repo_ref = {"name": "issue-flow", "owner": {"login": "fixture"}}
        now = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        issue = {"repo": repo, "number": 2051, "title": "retry pull request", "url": "https://github.com/fixture/issue-flow/issues/2051",
                 "state": "CLOSED", "createdAt": "2026-11-29T00:00:00Z", "closedAt": "2026-11-29T07:00:00Z"}
        pulls = [
            {"repo": repo, "number": 7041, "url": "https://github.com/fixture/issue-flow/pull/7041",
             "createdAt": "2026-11-29T03:00:00Z", "mergedAt": None,
             "closingIssuesReferences": [{"number": 2051, "repository": repo_ref}]},
            {"repo": repo, "number": 7051, "url": "https://github.com/fixture/issue-flow/pull/7051",
             "createdAt": "2026-11-29T04:00:00Z", "mergedAt": "2026-11-29T06:00:00Z",
             "closingIssuesReferences": [{"number": 2051, "repository": repo_ref}]},
        ]
        merge = {"repo": repo, "event_type": "merged", "issue": 2051, "pr_number": 7051, "ts": "2026-11-29T06:00:00Z"}
        report = issue_flow.build_report(
            repo, [issue], pulls, [self.worker(repo, 2051, "retry-worker", "2026-11-29T01:00:00Z", "2026-11-29T02:00:00Z")],
            [merge], now=now)
        item = report["items"][0]
        self.assertEqual(item["pr_created_at"], "2026-11-29T04:00:00Z")
        self.assertEqual(item["merged_at"], "2026-11-29T06:00:00Z")
        self.assertEqual(item["segments"]["first_worker_to_pr"]["seconds"], 10800)
        self.assertEqual(item["segments"]["pr_to_merge"]["seconds"], 7200)
        self.assertEqual(item["segments"]["merge_to_closed"]["seconds"], 3600)

    def test_daily_and_dashboard_share_repo_scoped_ticket_flow(self):
        repo = "fixture/issue-flow"
        repo_ref = {"name": "issue-flow", "owner": {"login": "fixture"}}
        other_repo_ref = {"name": "other", "owner": {"login": "team"}}
        now = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        issues = [
            {"repo": repo, "number": 2047, "title": "current closed", "url": "https://github.com/fixture/issue-flow/issues/2047", "state": "CLOSED", "createdAt": "2026-11-30T00:00:00Z", "closedAt": "2026-11-30T08:00:00Z"},
            {"repo": "team/other", "number": 2047, "title": "other repo", "url": "https://github.com/team/other/issues/2047", "state": "CLOSED", "createdAt": "2026-11-28T00:00:00Z", "closedAt": "2026-11-28T04:00:00Z"},
            {"repo": repo, "number": 2020, "title": "previous closed", "url": "https://github.com/fixture/issue-flow/issues/2020", "state": "CLOSED", "createdAt": "2026-11-22T00:00:00Z", "closedAt": "2026-11-22T09:00:00Z"},
            {"repo": repo, "number": 2048, "title": "missing creation", "url": "https://github.com/fixture/issue-flow/issues/2048", "state": "CLOSED", "createdAt": None, "closedAt": "2026-11-29T12:00:00Z"},
            {"repo": repo, "number": 2046, "title": "missing close time", "url": "https://github.com/fixture/issue-flow/issues/2046", "state": "CLOSED", "createdAt": "2026-11-29T00:00:00Z", "closedAt": None},
            {"repo": repo, "number": 2050, "title": "missing worker start", "url": "https://github.com/fixture/issue-flow/issues/2050", "state": "CLOSED", "createdAt": "2026-11-29T00:00:00Z", "closedAt": "2026-11-29T10:00:00Z"},
            {"repo": repo, "number": 2049, "title": "still open", "url": "https://github.com/fixture/issue-flow/issues/2049", "state": "OPEN", "createdAt": "2026-12-01T00:00:00Z", "closedAt": None},
            {"repo": repo, "number": 2010, "title": "older closed", "url": "https://github.com/fixture/issue-flow/issues/2010", "state": "CLOSED", "createdAt": "2026-10-01T01:00:00Z", "closedAt": "2026-10-02T08:00:00Z",
             "closedByPullRequestsReferences": {"nodes": [{"number": 7010,
                 "url": "https://github.com/fixture/issue-flow/pull/7010", "repository": repo_ref}],
                 "pageInfo": {"hasNextPage": False, "endCursor": None}}},
        ]
        pulls = [
            {"repo": repo, "number": 7047, "url": "https://github.com/fixture/issue-flow/pull/7047", "createdAt": "2026-11-30T04:00:00Z", "mergedAt": "2026-11-30T07:00:00Z", "closingIssuesReferences": [{"number": 2047, "repository": repo_ref}]},
            {"repo": repo, "number": 7060, "url": "https://github.com/fixture/issue-flow/pull/7060", "createdAt": "2026-11-30T04:30:00Z", "mergedAt": "2026-11-30T07:30:00Z", "closingIssuesReferences": [{"number": 2047, "repository": other_repo_ref}]},
            {"repo": "team/other", "number": 7047, "url": "https://github.com/team/other/pull/7047", "createdAt": "2026-11-28T02:00:00Z", "mergedAt": "2026-11-28T03:00:00Z", "closingIssuesReferences": [{"number": 2047}]},
            {"repo": repo, "number": 7020, "url": "https://github.com/fixture/issue-flow/pull/7020", "createdAt": "2026-11-22T03:00:00Z", "mergedAt": "2026-11-22T07:00:00Z", "closingIssuesReferences": [{"number": 2020, "repository": repo_ref}]},
            {"repo": repo, "number": 7048, "url": "https://github.com/fixture/issue-flow/pull/7048", "createdAt": "2026-11-29T03:00:00Z", "mergedAt": "2026-11-29T06:00:00Z", "closingIssuesReferences": [{"number": 2048, "repository": repo_ref}]},
            {"repo": repo, "number": 7050, "url": "https://github.com/fixture/issue-flow/pull/7050", "createdAt": "2026-11-29T03:00:00Z", "mergedAt": "2026-11-29T07:00:00Z", "closingIssuesReferences": [{"number": 2050, "repository": repo_ref}]},
            {"repo": repo, "number": 7049, "url": "https://github.com/fixture/issue-flow/pull/7049", "createdAt": "2026-12-01T03:00:00Z", "mergedAt": None, "closingIssuesReferences": [{"number": 2049, "repository": repo_ref}]},
            {"repo": repo, "number": 7059, "url": "https://github.com/fixture/issue-flow/pull/7059", "createdAt": "2026-12-01T03:30:00Z", "mergedAt": "2026-12-01T04:00:00Z", "closingIssuesReferences": [{"number": 2049, "repository": repo_ref}]},
            {"repo": repo, "number": 7010, "url": "https://github.com/fixture/issue-flow/pull/7010", "createdAt": "2026-10-01T04:00:00Z", "mergedAt": "2026-10-02T06:00:00Z", "closingIssuesReferences": [{"number": 2010, "repository": repo_ref}]},
        ]
        workers = [
            self.worker(repo, 2047, "run-a", "2026-11-30T00:30:00Z", "2026-11-30T02:00:00Z"),
            self.worker(repo, 2047, "run-b", "2026-11-30T01:00:00Z", "2026-11-30T03:00:00Z"),
            self.worker("team/other", 2047, "other-run", "2026-11-28T00:15:00Z", "2026-11-28T05:00:00Z"),
            self.worker(repo, 2020, "previous-run", "2026-11-22T01:00:00Z", "2026-11-22T02:00:00Z"),
            self.worker(repo, 2048, "missing-created-run", "2026-11-29T01:00:00Z", "2026-11-29T02:00:00Z"),
            self.worker(repo, 2050, "missing-start-run", None, "2026-11-29T02:00:00Z"),
            self.worker(repo, 2049, "open-run", "2026-12-01T01:00:00Z", "2026-12-01T02:00:00Z"),
            self.worker(repo, 2010, "old-run", "2026-10-01T02:00:00Z", "2026-10-01T03:00:00Z"),
        ]
        merges = [
            {"repo": repo, "event_type": "merged", "issue": number, "pr_number": str(pr), "ts": merged}
            for number, pr, merged in [
                (2047, 7047, "2026-11-30T07:00:00Z"),
                (2020, 7020, "2026-11-22T07:00:00Z"),
                (2048, 7048, "2026-11-29T06:00:00Z"),
                (2050, 7050, "2026-11-29T07:00:00Z"),
                (2010, 7010, "2026-10-02T06:00:00Z"),
            ]
        ]
        units = [
            {"repo": "team/other", "issue": 2047, "pr": 7999,
             "history": [{"stage": "pr-opened", "at": "2026-11-30T00:10:00Z", "result": "PR#7999"}]},
            {"issue": 2047, "pr": 7998,
             "history": [{"stage": "pr-opened", "at": "2026-11-30T00:20:00Z", "result": "PR#7998"}]},
        ]

        source_data = {"repo": repo, "fetched_epoch": now.timestamp(), "fetched_at": "2026-12-02T12:00:00Z",
                       "issues": issues, "pulls": pulls, "limited": False, "issue_history_version": 3}
        output = StringIO()
        with tempfile.TemporaryDirectory() as home, \
                patch.dict(os.environ, {"ZF_FACTORY_REPO": "fixture/configured", "ZF_REPO": "fixture/fallback"}), \
                patch.object(issue_flow_sources, "fetch_sources", return_value=source_data), \
                patch.object(issue_flow_index, "read_events", return_value=(workers, merges)), \
                patch.object(issue_flow.ledger_history, "load_units", return_value=units), \
                patch.object(sys, "argv", ["issue_flow.py", "--home", home, "--repo", repo,
                                            "--now", str(now.timestamp())]), redirect_stdout(output):
            self.assertEqual(issue_flow.main(), 0)
            daily = json.loads(output.getvalue())
            dashboard = issue_flow.load_dashboard_view(home, repo, now, units=units)
        self.assertEqual(daily["report"]["repo"], repo)
        report = daily["report"]
        items = {row["issue"]: row for row in report["items"]}
        current = report["weeks"]["current"]
        previous = report["weeks"]["previous"]

        self.assertEqual(set(items), {2047, 2020, 2046, 2048, 2050, 2049, 2010})
        self.assertEqual(items[2010]["segments"]["created_to_first_worker"]["seconds"], 3600)
        self.assertEqual(items[2010]["segments"]["first_worker_to_pr"]["seconds"], 7200)
        self.assertEqual(items[2010]["segments"]["pr_to_merge"]["seconds"], 93600)
        self.assertEqual(items[2010]["segments"]["merge_to_closed"]["seconds"], 7200)
        self.assertEqual(items[2047]["segments"]["created_to_first_worker"]["seconds"], 1800)
        self.assertEqual(items[2047]["segments"]["first_worker_to_pr"]["seconds"], 12600)
        self.assertEqual(items[2047]["segments"]["pr_to_merge"]["seconds"], 10800)
        self.assertEqual(items[2047]["pr_created_at"], "2026-11-30T04:00:00Z")
        self.assertEqual(items[2047]["segments"]["merge_to_closed"]["seconds"], 3600)
        self.assertEqual(items[2047]["active_seconds"], 9000)
        self.assertEqual(items[2047]["active_intervals"], [{"start": "2026-11-30T00:30:00Z",
                                                               "end": "2026-11-30T03:00:00Z",
                                                               "seconds": 9000.0}])
        self.assertEqual(items[2047]["worker_evidence"], [
            {"event_id": "run-a", "unit_key": "run-a", "stage": "implement",
             "start": "2026-11-30T00:30:00Z", "end": "2026-11-30T02:00:00Z", "status": "known", "reason": None},
            {"event_id": "run-b", "unit_key": "run-b", "stage": "implement",
             "start": "2026-11-30T01:00:00Z", "end": "2026-11-30T03:00:00Z", "status": "known", "reason": None},
        ])
        self.assertNotIn("url", items[2047]["active_source"])
        self.assertEqual(items[2047]["total_seconds"], 28800)
        self.assertEqual(items[2047]["flow_efficiency_pct"], 31.25)
        self.assertEqual(items[2048]["segments"]["created_to_first_worker"]["seconds"], None)
        self.assertEqual(items[2048]["flow_efficiency_pct"], None)
        self.assertEqual(items[2046]["state"], "CLOSED")
        self.assertEqual(items[2046]["closed_at"], None)
        self.assertEqual(items[2046]["segments"]["merge_to_closed"]["seconds"], None)
        self.assertEqual(items[2046]["efficiency_reason"], "工单关闭时间未知")
        self.assertEqual(items[2050]["segments"]["created_to_first_worker"]["seconds"], None)
        self.assertEqual(items[2050]["active_seconds"], None)
        self.assertEqual(items[2050]["worker_evidence"][0]["status"], "unknown")
        self.assertEqual(items[2049]["segments"]["pr_to_merge"]["seconds"], None)
        self.assertEqual(items[2049]["pr_created_at"], "2026-12-01T03:00:00Z")
        self.assertEqual(items[2049]["merged_at"], None)
        self.assertEqual(items[2049]["flow_efficiency_pct"], None)
        self.assertIsNone(current["closed_tickets"])
        self.assertEqual(current["observed_closed_tickets"], 3)
        self.assertEqual(current["metrics"]["created_to_first_worker"]["sample_count"], 1)
        self.assertIsNone(current["metrics"]["created_to_first_worker"]["eligible_count"])
        self.assertIsNone(current["metrics"]["created_to_first_worker"]["coverage_pct"])
        self.assertEqual(current["metrics"]["flow_efficiency"]["p50_pct"], 31.25)
        self.assertEqual(current["metrics"]["flow_efficiency"]["p90_pct"], 31.25)
        self.assertEqual(current["metrics"]["flow_efficiency"]["sample_count"], 1)
        self.assertIsNone(previous["closed_tickets"])
        self.assertEqual(previous["observed_closed_tickets"], 1)
        self.assertEqual(previous["metrics"]["created_to_first_worker"]["p50_seconds"], 3600)
        self.assertEqual(previous["metrics"]["flow_efficiency"]["p50_pct"], 11.11)
        self.assertEqual(previous["metrics"]["flow_efficiency"]["p90_pct"], 11.11)

        self.assertEqual(daily["html"], dashboard["html"])
        self.assertEqual(daily["report"], dashboard["report"])
        for view in (daily, dashboard):
            self.assertIn("本周（近七天）", view["html"])
            self.assertIn("前一周（此前七天）", view["html"])
            self.assertIn("31.25%", view["html"])
            self.assertIn("11.11%", view["html"])
            self.assertIn("1个样本，覆盖率未知", view["html"])
            self.assertNotIn("1/3个样本", view["html"])
            self.assertNotIn("1/1个样本", view["html"])
            for duration in ("30分钟", "3.5小时", "3小时", "1小时"):
                self.assertIn(duration, view["html"])
            self.assertIn("2026-11-30T00:30:00Z", view["html"])
            self.assertIn("未知", view["html"])
        self.assertIn("2026-11-30T00:00:00Z 至 2026-11-30T08:00:00Z", view["html"])
        self.assertIn("run-a", view["html"])
        self.assertIn("run-b", view["html"])
        self.assertIn("31.25%", daily["summary"])
        self.assertIn("11.11%", daily["summary"])
        self.assertIn("1个样本，覆盖率未知", daily["summary"])
        self.assertNotIn("1/3个样本", daily["summary"])
        self.assertNotIn("1/1个样本", daily["summary"])
        self.assertIn("历史代理值 10.76%", daily["summary"])
        self.assertFalse(any(character.isascii() and character.isalpha() for character in daily["summary"]))
        self.assertIn("AI 员工运行账", daily["html"])
        self.assertIn("拉取请求创建时间", daily["html"])
        self.assertIn("未知", daily["html"])
        self.assertIn("/issues/2047", daily["html"])
        self.assertNotIn("/team/other/", daily["html"])

    def test_fetch_sources_includes_closed_issues_older_than_two_weeks(self):
        repo = "fixture/issue-flow"
        no_closed_pulls = {"nodes": [], "pageInfo": {"hasNextPage": False, "endCursor": None}}
        issue = {"repo": repo, "number": 2010, "state": "CLOSED", "closedAt": "2026-10-02T08:00:00Z",
                 "closedByPullRequestsReferences": no_closed_pulls}
        first = {"repo": repo, "number": 2011, "state": "OPEN", "createdAt": "2026-10-01T00:00:00Z",
                 "closedByPullRequestsReferences": no_closed_pulls}
        commands = []

        def run_gh(command, **_kwargs):
            commands.append(command)
            if command[:3] == ["gh", "api", "graphql"]:
                after = any(value == "after=cursor-1" for value in command)
                page = {"totalCount": 2, "nodes": [issue] if after else [first],
                        "pageInfo": {"hasNextPage": not after, "endCursor": "cursor-1" if not after else None}}
                payload = {"data": {"repository": {"issues": page}}}
            else:
                payload = []
            return SimpleNamespace(returncode=0, stdout=json.dumps(payload))

        with patch.object(issue_flow_sources.gh_caller, "run_gh", side_effect=run_gh):
            sources = issue_flow_sources.fetch_sources(repo, datetime(2026, 12, 2, tzinfo=timezone.utc))

        pages = [command for command in commands if command[:3] == ["gh", "api", "graphql"]]
        self.assertEqual(len(pages), 2)
        self.assertTrue(any("after=cursor-1" in command for command in pages))
        self.assertEqual({row["number"] for row in sources["issues"]}, {2010, 2011})
        self.assertTrue(sources["issue_history_initialized"])
        self.assertTrue(sources["issue_history_complete"])
        self.assertEqual(sources["issue_history_version"], 3)

    def test_fetch_sources_paginates_closed_pull_references(self):
        repo = "fixture/issue-flow"
        repo_identity = {"name": "issue-flow", "owner": {"login": "fixture"}}
        first_references = [{"number": number, "url": f"https://github.com/fixture/issue-flow/pull/{number}",
                             "repository": repo_identity} for number in range(1, 101)]
        last_reference = {"number": 101, "url": "https://github.com/fixture/issue-flow/pull/101",
                          "repository": repo_identity}
        commands = []

        def run_gh(command, **_kwargs):
            commands.append(command)
            if command[:3] == ["gh", "api", "graphql"]:
                if "number=2100" in command:
                    issue_payload = {"number": 2100, "closedByPullRequestsReferences": {
                        "nodes": [last_reference], "pageInfo": {"hasNextPage": False, "endCursor": None}}}
                    payload = {"data": {"repository": {"issue": issue_payload}}}
                else:
                    issue = {"number": 2100, "state": "CLOSED", "createdAt": "2026-10-01T00:00:00Z",
                             "closedAt": "2026-10-02T00:00:00Z", "closedByPullRequestsReferences": {
                                 "nodes": first_references,
                                 "pageInfo": {"hasNextPage": True, "endCursor": "ref-cursor-1"}}}
                    page = {"totalCount": 1, "nodes": [issue],
                            "pageInfo": {"hasNextPage": False, "endCursor": None}}
                    payload = {"data": {"repository": {"issues": page}}}
            else:
                payload = []
            return SimpleNamespace(returncode=0, stdout=json.dumps(payload))

        with patch.object(issue_flow_sources.gh_caller, "run_gh", side_effect=run_gh):
            sources = issue_flow_sources.fetch_sources(repo, datetime(2026, 12, 2, tzinfo=timezone.utc))

        reference_pages = [command for command in commands if command[:3] == ["gh", "api", "graphql"]
                           and "number=2100" in command]
        self.assertEqual(len(reference_pages), 1)
        history_query = next(value for command in commands if command[:3] == ["gh", "api", "graphql"]
                             and "number=2100" not in command for value in command if value.startswith("query="))
        references_query = next(value for value in reference_pages[0] if value.startswith("query="))
        self.assertIn("includeClosedPrs: true", history_query)
        self.assertIn("includeClosedPrs: true", references_query)
        references = issue_flow_sources.closed_pull_references(sources["issues"], repo)[2100]
        self.assertEqual(set(references), set(range(1, 102)))

    def test_fetch_sources_reuses_closed_history_and_refreshes_recent_closures(self):
        repo = "fixture/issue-flow"
        old_reference = {"number": 6100, "url": "https://github.com/fixture/issue-flow/pull/6100",
                         "repository": {"name": "issue-flow", "owner": {"login": "fixture"}}}
        old = {"repo": repo, "number": 2010, "state": "CLOSED", "closedAt": "2026-10-02T08:00:00Z",
               "closedByPullRequestsReferences": {"nodes": [old_reference],
                                                   "pageInfo": {"hasNextPage": False, "endCursor": None}}}
        recent = {"repo": repo, "number": 2071, "state": "CLOSED", "closedAt": "2026-12-01T08:00:00Z"}
        previous = {"issues": [old], "issue_history_initialized": True, "issue_history_complete": True,
                    "issue_history_version": 3}
        commands = []

        def run_gh(command, **_kwargs):
            commands.append(command)
            state = command[command.index("--state") + 1] if "--state" in command else None
            rows = [recent] if command[1:3] == ["issue", "list"] and state == "all" else []
            return SimpleNamespace(returncode=0, stdout=json.dumps(rows))

        with patch.object(issue_flow_sources.gh_caller, "run_gh", side_effect=run_gh):
            sources = issue_flow_sources.fetch_sources(
                repo, datetime(2026, 12, 2, tzinfo=timezone.utc), previous)

        update_command = next(command for command in commands if command[1:3] == ["issue", "list"]
                              and command[command.index("--state") + 1] == "all")
        self.assertIn("--search", update_command)
        self.assertFalse(any(command[:3] == ["gh", "api", "graphql"] for command in commands))
        self.assertEqual({row["number"] for row in sources["issues"]}, {2010, 2071})
        self.assertTrue(sources["issue_history_complete"])
        references = issue_flow_sources.closed_pull_references(sources["issues"], repo)
        self.assertEqual(set(references[2010]), {6100})

    def test_load_report_document_refreshes_old_reference_cache_schema(self):
        repo = "fixture/issue-flow"
        now = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        previous = {"repo": repo, "fetched_epoch": now.timestamp(), "fetched_at": "2026-12-02T12:00:00Z",
                    "issues": [], "pulls": [], "limited": False, "issue_history_complete": True,
                    "issue_history_version": 2}
        refreshed = {**previous, "issue_history_version": 3}
        old_report = {"repo": repo, "fetched_epoch": now.timestamp(), "report": {
            "schema": "zf-issue-flow/v1", "repo": repo}, "html": "old"}

        with tempfile.TemporaryDirectory() as home:
            issue_flow._write_cache(issue_flow._cache_path(home, repo, "sources"), previous)
            issue_flow._write_cache(issue_flow._cache_path(home, repo, "report"), old_report)
            with patch.object(issue_flow_sources, "fetch_sources", return_value=refreshed) as fetch_sources, \
                    patch.object(issue_flow_index, "read_events", return_value=([], [])):
                document = issue_flow._load_report_document(home, repo, now, units=[])

        fetch_sources.assert_called_once_with(repo, now, previous)
        self.assertEqual(document["report"]["schema"], "zf-issue-flow/v2")

    @staticmethod
    def worker(repo, issue, event_id, start, end):
        row = {
            "schema_version": 1,
            "record_type": "event",
            "event_type": "unit-end",
            "event_id": event_id,
            "repo": repo,
            "ts": end,
            "host": "fixture",
            "unit": {"key": event_id, "stage": "implement"},
            "tickets": [issue],
            "models": [],
        }
        if start is not None:
            row["start_ts"] = start
        return row

    def test_ledger_index_reads_appends_and_keeps_repository_scope(self):
        repo = "fixture/issue-flow"
        with tempfile.TemporaryDirectory() as temporary:
            metrics = Path(temporary) / "metrics"
            metrics.mkdir()
            unit_path = metrics / "units-2026-11.jsonl"
            efficiency_path = metrics / "efficiency-2026-11.jsonl"
            first = self.worker(repo, 2047, "run-a", "2026-11-30T00:30:00Z", "2026-11-30T01:00:00Z")
            other = self.worker("team/other", 2047, "other-run", "2026-11-30T00:00:00Z", "2026-11-30T02:00:00Z")
            merge = {"repo": repo, "event_type": "merged", "event_id": "merge-a", "issue": 2047,
                     "pr_number": 7047, "ts": "2026-11-30T07:00:00Z"}
            unit_path.write_text("\n".join(json.dumps(row) for row in (first, other)) + "\n", encoding="utf-8")
            efficiency_path.write_text(json.dumps(merge) + "\n", encoding="utf-8")

            workers, efficiency = issue_flow_index.read_events(temporary, repo, [2047], datetime(2026, 12, 2, tzinfo=timezone.utc))
            self.assertEqual([row["event_id"] for row in workers], ["run-a"])
            self.assertEqual([row["event_id"] for row in efficiency], ["merge-a"])

            close = {"repo": repo, "event_type": "ticket-closed", "event_id": "close-a", "issue": 2047,
                     "ts": "2026-11-30T08:00:00Z"}
            with unit_path.open("a", encoding="utf-8") as output:
                output.write(json.dumps(self.worker(repo, 2047, "run-b", "2026-11-30T02:00:00Z",
                                                    "2026-11-30T02:30:00Z")) + "\n")
            with efficiency_path.open("a", encoding="utf-8") as output:
                output.write(json.dumps(close) + "\n")

            workers, efficiency = issue_flow_index.read_events(temporary, repo, [2047], datetime(2026, 12, 2, tzinfo=timezone.utc))
            self.assertEqual({row["event_id"] for row in workers}, {"run-a", "run-b"})
            self.assertEqual({row["event_id"] for row in efficiency}, {"merge-a", "close-a"})
            workers, efficiency = issue_flow_index.read_events(temporary, repo, [2047], datetime(2026, 12, 2, tzinfo=timezone.utc))
            self.assertEqual(len(workers), 2)
            self.assertEqual(len(efficiency), 2)

    def test_missing_unit_ledger_marks_flow_coverage_unknown(self):
        repo = "fixture/issue-flow"
        now = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        issue = {"repo": repo, "number": 2052, "state": "CLOSED",
                 "createdAt": "2026-11-29T00:00:00Z", "closedAt": "2026-11-29T07:00:00Z"}
        with tempfile.TemporaryDirectory() as temporary:
            with self.assertRaises(FileNotFoundError):
                issue_flow_index.read_events(temporary, repo, [2052], now)
        report = issue_flow.build_report(repo, [issue], [], [], [], now=now,
                                         source_complete=False, source_error="工单流动事件索引不可用")
        metric = report["weeks"]["current"]["metrics"]["flow_efficiency"]
        self.assertFalse(report["source_complete"])
        self.assertIsNotNone(report["source_error"])
        self.assertIsNone(metric["eligible_count"])
        self.assertIsNone(metric["coverage_pct"])

    def test_legacy_worker_without_repo_is_not_attributed_to_factory(self):
        repo = "fixture/issue-flow"
        now = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        with tempfile.TemporaryDirectory() as temporary:
            metrics = Path(temporary) / "metrics"
            metrics.mkdir()
            row = self.worker(repo, 2053, "legacy-worker", "2026-11-29T01:00:00Z", "2026-11-29T02:00:00Z")
            row.pop("repo")
            (metrics / "units-2026-11.jsonl").write_text(json.dumps(row) + "\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                issue_flow_index.read_events(temporary, repo, [2053], now)
        issue = {"repo": repo, "number": 2053, "state": "CLOSED",
                 "createdAt": "2026-11-29T00:00:00Z", "closedAt": "2026-11-29T07:00:00Z"}
        report = issue_flow.build_report(repo, [issue], [], [], [], now=now,
                                         source_complete=False, source_error="工单流动事件索引不可用")
        item = next(row for row in report["items"] if row["issue"] == 2053)
        self.assertIsNone(item["active_seconds"])
        self.assertFalse(report["source_complete"])
        self.assertIsNotNone(report["source_error"])


if __name__ == "__main__":
    unittest.main()
