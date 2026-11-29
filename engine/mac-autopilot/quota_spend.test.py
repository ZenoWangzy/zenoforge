import json
import os
import re
import sqlite3
import sys
import tempfile
import unittest
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import quota_spend
import worker_cost


class QuotaSpend(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = self.temp.name
        self.sup = os.path.join(self.root, "supervisor")
        self.projects = os.path.join(self.root, "projects")
        self.codex = os.path.join(self.root, "codex")
        self.clones = os.path.join(self.root, "clones")
        self.db = os.path.join(self.root, "sessions.sqlite")
        self.gateway = os.path.join(self.root, "gateway.jsonl")
        os.makedirs(os.path.join(self.sup, "autopi"))
        os.makedirs(self.projects)
        os.makedirs(self.codex)
        self.now = datetime(2026, 10, 20, 13, 0, tzinfo=timezone.utc)
        with sqlite3.connect(self.db) as db:
            db.execute("create table session (id text, directory text)")
            db.execute("create table turn_usage (session_id text, started_at integer, input_tokens integer, cache_read_input_tokens integer, output_tokens integer, reasoning_tokens integer, cache_creation_input_tokens integer)")
        self.write_jsonl(self.gateway, [])

    def write_jsonl(self, path, records):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as output:
            for record in records:
                output.write(json.dumps(record, separators=(",", ":")) + "\n")

    def worker(self, key, stamp, end, model, records, mode="fresh", baseline=None):
        name = f"impl-{key}-{stamp}Z.worker.log"
        path = os.path.join(self.sup, name)
        self.write_jsonl(path, [{"type": "pipeline.execution", "mode": mode, "model": model}] + records)
        at = datetime.fromisoformat(end.replace("Z", "+00:00")).timestamp()
        os.utime(path, (at, at))
        return {"log": name, "unit": key, "type": "implement", "model": model,
                "mode": mode, "token_usage_start": baseline}

    def collect(self, workers):
        with open(os.path.join(self.sup, "autopi", "workers.json"), "w", encoding="utf-8") as output:
            json.dump({"workers": workers}, output)
        rows = worker_cost.run_rows(self.sup)
        worker_cost.attach_provider_usage(rows, projects_root=self.projects, clone_root=self.clones, zcode_db=self.db)
        return quota_spend.collect(rows, self.now, 3, self.projects, self.clones, self.db, self.gateway, self.codex)

    def test_hourly_attribution_uses_worker_session_and_gateway_sources(self):
        sid = "aaaaaaaa-0000-0000-0000-000000000001"
        first = {"input_tokens": 100, "cached_input_tokens": 60, "output_tokens": 10}
        later = {"input_tokens": 180, "cached_input_tokens": 110, "output_tokens": 20}
        workers = [
            self.worker("issue-1", "20261020T100500", "2026-10-20T10:30:00Z", "gpt-6",
                        [{"type": "thread.started", "thread_id": sid}, {"type": "turn.completed", "usage": first}]),
            self.worker("issue-1", "20261020T110500", "2026-10-20T11:30:00Z", "gpt-6",
                        [{"type": "thread.started", "thread_id": sid}, {"type": "turn.completed", "usage": later}],
                        mode="resume", baseline=first),
            self.worker("issue-2", "20261020T120500", "2026-10-20T12:30:00Z", "zcode",
                        [{"type": "result", "usage": {"input_tokens": 40, "cached_input_tokens": 10, "output_tokens": 5}}]),
            self.worker("issue-5", "20261020T105000", "2026-10-20T11:20:00Z", "gpt-6",
                        [{"type": "thread.started", "thread_id": "aaaaaaaa-0000-0000-0000-000000000005"},
                         {"type": "turn.completed", "usage": {"input_tokens": 70, "cached_input_tokens": 20, "output_tokens": 10}}]),
            self.worker("issue-6", "20261020T105000", "2026-10-20T11:20:00Z", "claude-model",
                        [{"type": "assistant", "message": "working"}]),
            self.worker("issue-7", "20261020T105000", "2026-10-20T10:51:00Z", "zcode",
                        [{"type": "result", "usage": {"input_tokens": 20, "cached_input_tokens": 5, "output_tokens": 3}}]),
        ]
        report = os.path.join(self.sup, "impl-issue-7-20261020T105000Z.md")
        with open(report, "w", encoding="utf-8") as output:
            output.write("finished")
        report_end = datetime(2026, 10, 20, 11, 20, tzinfo=timezone.utc).timestamp()
        os.utime(report, (report_end, report_end))
        def codex_event(stamp, inp, cached, out):
            return {"timestamp": stamp, "type": "event_msg", "payload": {"type": "token_count", "info": {
                "total_token_usage": {"input_tokens": inp, "cached_input_tokens": cached, "output_tokens": out}}}}
        self.write_jsonl(os.path.join(self.codex, "2026", "10", "20", "rollout-aaaaaaaa-0000-0000-0000-000000000005.jsonl"),
                         [codex_event("2026-10-20T10:55:00Z", 30, 10, 5), codex_event("2026-10-20T11:05:00Z", 70, 20, 10)])
        self.write_jsonl(os.path.join(self.codex, "2026", "10", "20", "rollout-aaaaaaaa-0000-0000-0000-000000000007.jsonl"),
                         [codex_event("2026-10-20T12:10:00Z", 10, 4, 2)])
        response = {"type": "assistant", "timestamp": "2026-10-20T11:15:00Z", "sessionId": "session-3",
                    "message": {"id": "response-1", "usage": {"input_tokens": 3, "cache_read_input_tokens": 20,
                                "cache_creation_input_tokens": 7, "output_tokens": 2}}}
        self.write_jsonl(os.path.join(self.projects, "independent", "transcript.jsonl"), [response, response])
        directory = re.sub(r"[^A-Za-z0-9]", "-", os.path.join(self.clones, "wt-issue-6"))
        worker_responses = [
            {"type": "assistant", "timestamp": stamp, "sessionId": "session-6",
             "message": {"id": tag, "usage": {"input_tokens": 3, "cache_read_input_tokens": 20,
                         "cache_creation_input_tokens": 7, "output_tokens": 2}}}
            for stamp, tag in (("2026-10-20T10:55:00Z", "response-1"), ("2026-10-20T11:05:00Z", "response-2"))
        ]
        self.write_jsonl(os.path.join(self.projects, directory, "session-6.jsonl"), worker_responses)
        with sqlite3.connect(self.db) as db:
            db.execute("insert into session values (?, ?)", ("session-4", "independent"))
            db.execute("insert into session values (?, ?)", ("session-2", os.path.join(self.clones, "wt-issue-2")))
            db.execute("insert into session values (?, ?)", ("session-7", os.path.join(self.clones, "wt-issue-7")))
            at = int(datetime(2026, 10, 20, 12, 10, tzinfo=timezone.utc).timestamp() * 1000)
            db.execute("insert into turn_usage values (?, ?, ?, ?, ?, ?, ?)", ("session-4", at, 70, 30, 4, 0, 0))
            db.execute("insert into turn_usage values (?, ?, ?, ?, ?, ?, ?)", ("session-2", at, 40, 10, 5, 0, 0))
            earlier = int(datetime(2026, 10, 20, 11, 10, tzinfo=timezone.utc).timestamp() * 1000)
            db.execute("insert into turn_usage values (?, ?, ?, ?, ?, ?, ?)", ("session-7", earlier, 20, 5, 3, 0, 0))
        self.write_jsonl(self.gateway, [{"timestamp": "2026-10-20T12:15:00Z", "family": "zcode", "route": "chat",
                                        "usage": {"input_tokens": 50, "cached_input_tokens": 20, "output_tokens": 6}}])
        got = self.collect(workers)
        rows = {(r["hour"], r["family"], r["source_type"], r["source"]): (r["raw_tokens"], r["fresh_tokens"])
                for r in got["rows"]}
        self.assertEqual(rows, {
            ("2026-10-20T10:00:00Z", "codex", "worker", "issue-1"): (110, 50),
            ("2026-10-20T11:00:00Z", "codex", "worker", "issue-1"): (90, 40),
            ("2026-10-20T12:00:00Z", "zcode", "worker", "issue-2"): (45, 35),
            ("2026-10-20T11:00:00Z", "claude", "session", "session-3"): (32, 12),
            ("2026-10-20T12:00:00Z", "zcode", "session", "session-4"): (74, 44),
            ("2026-10-20T12:00:00Z", "zcode", "gateway", "chat"): (56, 36),
            ("2026-10-20T10:00:00Z", "codex", "worker", "issue-5"): (35, 25),
            ("2026-10-20T11:00:00Z", "codex", "worker", "issue-5"): (45, 35),
            ("2026-10-20T12:00:00Z", "codex", "session", "aaaaaaaa-0000-0000-0000-000000000007"): (12, 8),
            ("2026-10-20T10:00:00Z", "claude", "worker", "issue-6"): (32, 12),
            ("2026-10-20T11:00:00Z", "claude", "worker", "issue-6"): (32, 12),
            ("2026-10-20T11:00:00Z", "zcode", "worker", "issue-7"): (23, 18),
        })
        self.assertEqual(got["unavailable"], [])

    def test_unreadable_sources_and_cross_hour_worker_are_explicit(self):
        workers = [self.worker("issue-9", "20261020T105000", "2026-10-20T11:10:00Z", "zcode",
                               [{"type": "result", "usage": {"input_tokens": 40, "cached_input_tokens": 10, "output_tokens": 5}}])]
        self.gateway = os.path.join(self.root, "missing-gateway.jsonl")
        self.db = os.path.join(self.root, "missing-sessions.sqlite")
        got = self.collect(workers)
        self.assertEqual(got["rows"], [])
        problems = {(r["family"], r["source_type"], r["source"]): r["reason"] for r in got["unavailable"]}
        self.assertIn("hour", problems[("zcode", "worker", "issue-9")])
        self.assertTrue(problems[("zcode", "session", "all")])
        self.assertTrue(problems[("unknown", "gateway", "all")])

    def test_unreadable_records_are_named_without_discarding_other_sources(self):
        self.write_jsonl(os.path.join(self.projects, "independent", "broken.jsonl"), [
            {"type": "assistant", "timestamp": "2026-10-20T12:15:00Z", "sessionId": "broken-session", "message": {"id": "bad"}}
        ])
        self.write_jsonl(self.gateway, [
            {"timestamp": "2026-10-20T12:15:00Z", "family": "codex", "route": "chat", "usage": {"input_tokens": 10}},
            {"timestamp": "2026-10-20T12:20:00Z", "family": "codex", "route": "other", "usage": {"input_tokens": 10, "output_tokens": 2}},
        ])
        got = self.collect([])
        problems = {(r["family"], r["source_type"], r["source"]): r["reason"] for r in got["unavailable"]}
        self.assertTrue(problems[("claude", "session", "broken-session")])
        self.assertTrue(problems[("codex", "gateway", "chat")])
        self.assertEqual(got["rows"][0]["raw_tokens"], 12)
        self.assertIsNone(got["rows"][0]["fresh_tokens"])


if __name__ == "__main__":
    unittest.main()
