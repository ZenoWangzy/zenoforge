#!/usr/bin/env python3
"""worker_cost.py at its public seam: worker event streams in, per-unit/ticket/phase/backend
cost rows and totals out.

Run through worker_cost.test.sh. Expected numbers are worked by hand from each fixture, never
recomputed with the module's own formulas."""
import builtins
import contextlib
import io
import json
import os
import re
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock
from datetime import datetime, timedelta, timezone
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import worker_cost as wc  # noqa: E402
import roi_collect  # noqa: E402
import roi_ledger  # noqa: E402
import usage_reader  # noqa: E402
import worker_cost_memo  # noqa: E402


def write(path, lines, end="2026-10-20T12:30:00Z"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as out:
        out.write("\n".join(lines) + "\n")
    stamp = datetime.fromisoformat(end.replace("Z", "+00:00")).timestamp()
    os.utime(path, (stamp, stamp))
    return path


def codex_json_stream(session, snapshots):
    lines = [json.dumps({"type": "thread.started", "thread_id": session})]
    for usage in snapshots:
        lines.append(json.dumps({"type": "turn.started"}))
        lines.append(json.dumps({"type": "turn.completed", "usage": usage}))
    return lines


def fixture(name):
    """Usage recorded from real runs (counts only; ids and paths replaced), with the expected
    totals worked from the raw columns."""
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "usage-capture.json"),
              encoding="utf-8") as source:
        return json.load(source)[name]


class Ledger(unittest.TestCase):
    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.addCleanup(self._dir.cleanup)
        self.root = self._dir.name
        self.sup = os.path.join(self.root, "sup")
        os.makedirs(os.path.join(self.sup, "autopi"))
        self.now = datetime(2026, 10, 20, 13, 0, tzinfo=timezone.utc)

    def log(self, name, lines, end="2026-10-20T12:30:00Z"):
        return write(os.path.join(self.sup, name), lines, end)

    def workers(self, rows):
        with open(os.path.join(self.sup, "autopi", "workers.json"), "w", encoding="utf-8") as out:
            json.dump({"workers": rows}, out)

    # ---------- both stream formats parse ----------

    def test_codex_json_stream_counts_the_invocations_own_tokens(self):
        self.workers([{"log": "impl-issue-5-20261020T120000Z.worker.log", "unit": "issue-5",
                       "type": "implement", "model": "gpt-6-luna", "mode": "fresh"}])
        self.log("impl-issue-5-20261020T120000Z.worker.log", codex_json_stream(
            "aaaaaaaa-0000-0000-0000-000000000001",
            [{"input_tokens": 200_000, "cached_input_tokens": 150_000, "output_tokens": 20_000},
             {"input_tokens": 300_000, "cached_input_tokens": 200_000, "output_tokens": 30_000}]))
        row = wc.run_rows(self.sup)[0]
        self.assertEqual((row["usage"].input, row["usage"].cached, row["usage"].output),
                         (300_000, 200_000, 30_000))  # last snapshot: fresh session counters start at zero
        self.assertEqual((row["phase"], row["unit"], row["backend"]), ("implement", "issue-5", "codex"))
        self.assertEqual(row["minutes"], 30.0)

    def test_large_worker_logs_are_processed_without_unbounded_reads(self):
        name = "impl-issue-5-20261020T120000Z.worker.log"
        marker = json.dumps({"type": "pipeline.execution", "mode": "fresh"})
        session = "aaaaaaaa-0000-0000-0000-000000000001"
        rows = [marker, json.dumps({"type": "thread.started", "thread_id": session})]
        rows.extend(json.dumps({"type": "event_msg", "payload": {"type": "progress", "text": "x" * 256}})
                    for _ in range(2000))
        rows.append(json.dumps({"type": "turn.completed", "usage": {
            "input_tokens": 120_000, "cached_input_tokens": 80_000, "output_tokens": 10_000}}))
        path = self.log(name, rows)
        real_open = builtins.open

        class GuardedStream:
            def __init__(self, stream, mode):
                self.stream = stream
                self.mode = mode

            def __enter__(self):
                self.stream.__enter__()
                return self

            def __exit__(self, *args):
                return self.stream.__exit__(*args)

            def __iter__(self):
                return iter(self.stream)

            def __getattr__(self, name):
                return getattr(self.stream, name)

            def read(self, size=-1):
                file_size = os.fstat(self.stream.fileno()).st_size
                if "b" in self.mode and self.stream.tell() >= max(0, file_size - 8192):
                    return self.stream.read(size)
                raise AssertionError("worker log attempted an unbounded read")

        def guarded_open(file, mode="r", *args, **kwargs):
            stream = real_open(file, mode, *args, **kwargs)
            return GuardedStream(stream, mode) if os.fspath(file) == path else stream

        with patch("builtins.open", side_effect=guarded_open):
            row = wc.measure(path, {"type": "implement", "mode": "fresh"})
        self.assertEqual((row["backend"], row["usage"].input, row["usage"].cached, row["usage"].output),
                         ("codex", 120_000, 80_000, 10_000))

    def test_session_ids_are_extracted_without_reading_the_worker_log_whole(self):
        legacy = "aaaaaaaa-0000-0000-0000-000000000001"
        json_session = "bbbbbbbb-0000-0000-0000-000000000002"
        path = self.log("impl-issue-5-20261020T120000Z.worker.log", [
            "session id: " + legacy,
            *["worker output " + ("x" * 256) for _ in range(2000)],
            json.dumps({"type": "thread.started", "thread_id": json_session}),
        ])
        real_open = builtins.open

        class GuardedStream:
            def __init__(self, stream):
                self.stream = stream

            def __enter__(self):
                self.stream.__enter__()
                return self

            def __exit__(self, *args):
                return self.stream.__exit__(*args)

            def __iter__(self):
                return iter(self.stream)

            def read(self, *args, **kwargs):
                raise AssertionError("session ID scan attempted an unbounded read")

        def guarded_open(file, *args, **kwargs):
            stream = real_open(file, *args, **kwargs)
            return GuardedStream(stream) if os.fspath(file) == path else stream

        with patch("builtins.open", side_effect=guarded_open):
            self.assertEqual(wc.session_ids_in_log(path), {legacy, json_session})

    def test_trimmed_cost_rows_keep_aggregate_and_efficiency_values(self):
        units = [{"id": "issue-5", "issue": 5, "pr": 15, "stage": "merged",
                  "history": [{"stage": "merged", "at": "2026-10-20T12:00:00Z"}]}]
        rows = [{"unit": "issue-5", "phase": "implement", "backend": "codex", "end": self.now,
                 "minutes": 30.0, "failover": True, "usage": wc.Usage(1000, 500, 200), "footer_tokens": None,
                 "path": "/unused/path", "last": wc.Usage(1000, 500, 200), "session": "unused-session",
                 "model": "unused-model", "started_at": self.now}]
        ledger = wc.aggregate(rows, units, self.now.timestamp())
        before = wc.token_efficiency_kpis(rows, units, self.now, ledger)

        wc.trim_rows_for_aggregation(rows)

        self.assertEqual(wc.aggregate(rows, units, self.now.timestamp()), ledger)
        self.assertEqual(wc.token_efficiency_kpis(rows, units, self.now, ledger), before)
        self.assertEqual(set(rows[0]), {
            "backend", "end", "failover", "footer_tokens", "minutes", "phase", "unit", "usage",
        })

    def test_markerless_json_log_without_a_ledger_row_stays_unknown(self):
        # A trimmed ledger row cannot tell fresh from resume: the counters are not invented.
        self.log("impl-issue-5-20261020T120000Z.worker.log", codex_json_stream(
            "aaaaaaaa-0000-0000-0000-000000000001",
            [{"input_tokens": 300_000, "cached_input_tokens": 200_000, "output_tokens": 30_000}]))
        row = wc.run_rows(self.sup)[0]
        self.assertIsNone(row["usage"])

    def test_log_removed_between_the_glob_and_the_stat_is_skipped(self):
        kept, gone = "impl-issue-5-20261020T120000Z.worker.log", "impl-issue-6-20261020T120000Z.worker.log"
        stream = codex_json_stream("aaaaaaaa-0000-0000-0000-000000000001",
                                   [{"input_tokens": 300_000, "cached_input_tokens": 200_000, "output_tokens": 30_000}])
        self.log(kept, stream)
        self.log(gone, stream)
        real_glob = wc.glob.glob

        def glob_then_remove(pattern):
            found = real_glob(pattern)
            if pattern.endswith("*.worker.log") and os.path.exists(os.path.join(self.sup, gone)):
                os.remove(os.path.join(self.sup, gone))
            return found

        with mock.patch.object(wc.glob, "glob", glob_then_remove):
            rows = wc.run_rows(self.sup)
        self.assertEqual([row["log"] for row in rows], [kept])

    def test_codex_resume_subtracts_the_dispatch_baseline(self):
        self.workers([{"log": "impl-11-fix-20261020T120000Z.worker.log", "unit": "pr-11",
                       "type": "repair", "model": "gpt-6-luna",
                       "token_usage_start": {"input_tokens": 1_000_000, "cached_input_tokens": 900_000,
                                             "output_tokens": 100_000}}])
        self.log("impl-11-fix-20261020T120000Z.worker.log",
                 [json.dumps({"type": "pipeline.execution", "mode": "resume", "reason": "same-provider-model"})]
                 + codex_json_stream("aaaaaaaa-0000-0000-0000-000000000002",
                                     [{"input_tokens": 1_100_000, "cached_input_tokens": 950_000,
                                       "output_tokens": 120_000}]))
        row = wc.run_rows(self.sup)[0]
        self.assertEqual((row["usage"].input, row["usage"].cached, row["usage"].output),
                         (100_000, 50_000, 20_000))

    def test_zcode_result_line_parses_both_counter_shapes(self):
        for name, usage, expected in (
            ("review-77-20261020T120000Z.worker.log",
             {"input_tokens": 100_000, "cache_read_input_tokens": 40_000,
              "cache_creation_input_tokens": 10_000, "output_tokens": 5_000},
             (150_000, 40_000, 5_000)),  # Anthropic style: cache read and creation are input side
            ("review-78-20261020T120500Z.worker.log",
             {"input_tokens": 100_000, "cached_input_tokens": 60_000, "output_tokens": 5_000},
             (100_000, 60_000, 5_000)),  # Codex style: cached is a subset of input
        ):
            with self.subTest(log=name):
                self.log(name, [json.dumps({"type": "event"}), json.dumps({"type": "result", "usage": usage})])
                row = next(r for r in wc.run_rows(self.sup) if r["log"] == name)
                self.assertEqual((row["usage"].input, row["usage"].cached, row["usage"].output), expected)
                self.assertEqual(row["backend"], "zcode")
                self.assertEqual(row["phase"], "review")

    # ---------- usage the worker log does not carry ----------

    def test_resumed_repair_without_dispatch_baseline_starts_from_the_threads_previous_log(self):
        # workers.json trimmed both rows, so the resume has no baseline; the thread's counters at
        # the end of the earlier log are that baseline.
        fx = fixture("codex_resume")
        self.log("impl-issue-9-20261020T100000Z.worker.log", fx["prior"], "2026-10-20T10:30:00Z")
        self.log("impl-9-fix-20261020T110000Z.worker.log", fx["resume"], "2026-10-20T11:30:00Z")
        first, resumed = wc.run_rows(self.sup)
        self.assertIsNotNone(first["usage"])  # a fresh session needs no baseline
        got, want = resumed["usage"], fx["expected"]
        self.assertEqual((got.input, got.cached, got.output, got.fresh),
                         (want["input"], want["cached"], want["output"], want["fresh"]))

    def test_supervisor_stream_without_marker_or_row_is_a_fresh_session(self):
        # supervisor-arbiter.sh runs `codex exec` and never resumes: the counters start at zero.
        self.log("supervise-issue-3-20261020T120000Z.worker.log", codex_json_stream(
            "aaaaaaaa-0000-0000-0000-000000000003",
            [{"input_tokens": 90_000, "cached_input_tokens": 60_000, "output_tokens": 4_000}]))
        usage = wc.run_rows(self.sup)[0]["usage"]
        self.assertEqual((usage.input, usage.cached, usage.output), (90_000, 60_000, 4_000))

    def attached(self, name, report_end, units, **sources):
        """One stdout-report run: the log is written at the start, the report when the run ends."""
        self.log(name, ["ZCode Built-in (skipped)"] if "zcode_db" in sources else [], "2026-10-20T10:00:00Z")
        report = name[:-len(".worker.log")] + ".md"
        write(os.path.join(self.sup, report), ["report"], report_end)
        rows = wc.run_rows(self.sup)
        wc.attach_provider_usage(rows, units, **sources)
        return rows

    def test_claude_review_usage_comes_from_the_claude_project_transcript(self):
        fx = fixture("claude_review")
        clone, projects = os.path.join(self.root, "wt"), os.path.join(self.root, "projects")

        def transcript(unit, at, usage, tag):
            directory = os.path.join(projects, re.sub(r"[^A-Za-z0-9]", "-", f"{clone}/wt-{unit}"))
            os.makedirs(directory, exist_ok=True)
            with open(os.path.join(directory, f"{tag}.jsonl"), "a", encoding="utf-8") as out:
                out.write(json.dumps({"type": "assistant", "timestamp": at.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z",
                                      "message": {"id": f"{tag}-{at.timestamp()}", "usage": usage}}) + "\n")
        start = datetime(2026, 10, 20, 10, 5, tzinfo=timezone.utc)
        for item in fx["responses"]:
            usage = {k: v for k, v in item.items() if k != "offset_s"}
            transcript("issue-7", start.replace(second=0) + (timedelta(seconds=item["offset_s"] + 300)), usage, "run")
        zero = {"input_tokens": 1, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0, "output_tokens": 1}
        transcript("issue-7", datetime(2026, 10, 20, 9, 0, tzinfo=timezone.utc), zero, "earlier")  # before the run
        transcript("issue-8", start, zero, "other-unit")
        # review of PR 5 belongs to the unit issue-7 (it carries pr 5); the log name keeps only the PR number
        rows = self.attached("review-5-20261020T100000Z.worker.log", "2026-10-20T10:20:00Z",
                             [{"id": "issue-7", "pr": 5}], projects_root=projects, clone_root=clone,
                             zcode_db=os.path.join(self.root, "none.sqlite"))
        usage, want = rows[0]["usage"], fx["expected"]
        self.assertEqual((usage.input, usage.cached, usage.output, usage.fresh),
                         (want["input"], want["cached"], want["output"], want["fresh"]))
        self.assertEqual((rows[0]["backend"], rows[0]["usage_source"]), ("claude", "claude-project"))

    def test_glm_review_usage_comes_from_the_zcode_session_database(self):
        fx = fixture("zcode_review")
        clone, db = os.path.join(self.root, "wt"), os.path.join(self.root, "zcode.sqlite")
        with sqlite3.connect(db) as con:
            con.execute("create table session (id text, directory text)")
            con.execute("create table turn_usage (session_id text, started_at integer, input_tokens integer, "
                        "cache_read_input_tokens integer, output_tokens integer, reasoning_tokens integer, "
                        "cache_creation_input_tokens integer)")
            con.executemany("insert into session values (?, ?)", [("s1", f"{clone}/wt-issue-8"), ("s2", f"{clone}/wt-issue-9")])
            base = int(datetime(2026, 10, 20, 10, 5, tzinfo=timezone.utc).timestamp() * 1000)
            for item in fx["turns"]:
                con.execute("insert into turn_usage values ('s1', ?, ?, ?, ?, ?, ?)", (
                    base + item["offset_ms"], item["input_tokens"], item["cache_read_input_tokens"],
                    item["output_tokens"], item["reasoning_tokens"], item["cache_creation_input_tokens"]))
            con.execute("insert into turn_usage values ('s2', ?, 1, 0, 1, 0, 0)", (base,))  # another unit's clone
        rows = self.attached("review-6-20261020T100000Z.worker.log", "2026-10-20T10:20:00Z",
                             [{"id": "issue-8", "pr": 6}], zcode_db=db, clone_root=clone,
                             projects_root=os.path.join(self.root, "none"))
        usage, want = rows[0]["usage"], fx["expected"]
        self.assertEqual((usage.input, usage.cached, usage.output, usage.fresh),
                         (want["input"], want["cached"], want["output"], want["fresh"]))
        self.assertEqual((rows[0]["backend"], rows[0]["usage_source"]), ("zcode", "zcode-db"))

    def test_legacy_footer_and_unknown_never_invent_a_split(self):
        self.log("impl-issue-6-20261020T120000Z.worker.log", ["codex", "tokens used", "12,345", "done"])
        self.log("impl-issue-7-20261020T120100Z.worker.log", ["codex", "died before any usage"])
        rows = {r["log"]: r for r in wc.run_rows(self.sup)}
        self.assertEqual((rows["impl-issue-6-20261020T120000Z.worker.log"]["footer_tokens"],
                          rows["impl-issue-6-20261020T120000Z.worker.log"]["usage"]), (12_345, None))
        self.assertIsNone(rows["impl-issue-7-20261020T120100Z.worker.log"]["usage"])
        self.assertIsNone(rows["impl-issue-7-20261020T120100Z.worker.log"]["footer_tokens"])

    def test_gate_exit_is_zero_and_killed_runs_keep_the_last_usage_snapshot(self):
        gate = "impl-issue-8-20261020T120200Z.worker.log"
        codex = "impl-issue-9-20261020T120300Z.worker.log"
        luna_codex = "impl-issue-10-20261020T120350Z.worker.log"
        usage_event = "impl-issue-10-20261020T120400Z.worker.log"
        killed = "impl-issue-11-20261020T120500Z.worker.log"
        self.workers([
            {"log": gate, "unit": "issue-8", "type": "implement", "rc": 75, "backend_run_pid": None},
            {"log": codex, "unit": "issue-9", "type": "implement", "mode": "fresh"},
            {"log": luna_codex, "unit": "issue-10", "type": "implement", "mode": "fresh"},
            {"log": usage_event, "unit": "issue-10", "type": "implement", "provider": "zcode", "rc": 143,
             "backend_run_pid": 1234},
            {"log": killed, "unit": "issue-11", "type": "implement", "rc": 143, "backend_run_pid": 4321},
        ])
        self.log(gate, ["worker: queued at capacity gate for 1s: no backend process started (codex.pid absent; see gate-wait)"])
        self.log(codex, [
            json.dumps({"type": "pipeline.execution", "mode": "fresh"}),
            json.dumps({"type": "thread.started", "thread_id": "aaaaaaaa-0000-0000-0000-000000000009"}),
            json.dumps({"type": "turn.started"}),
            json.dumps({"type": "event_msg", "payload": {"type": "token_count", "info": {
                "total_token_usage": {"input_tokens": 321, "cached_input_tokens": 123,
                                      "output_tokens": 45}}}}),
        ])
        self.log(luna_codex, [json.dumps({"type": "turn.completed", "payload": {"usage": {
            "inputTokens": 222, "cacheReadTokens": 22, "cacheWriteTokens": 0,
            "outputTokens": 33, "totalTokens": 255}}})])
        self.log(usage_event, [json.dumps({"payload": {"type": "model_request_completed", "usage": {
            "inputTokens": 100, "cacheReadTokens": 40, "cacheWriteTokens": 0,
            "outputTokens": 25, "totalTokens": 125}}})])
        self.log(killed, [json.dumps({"type": "thread.started", "thread_id": "bbbbbbbb-0000-0000-0000-000000000011"}),
                          json.dumps({"type": "turn.started"})])
        rows = {row["log"]: row for row in wc.run_rows(self.sup)}
        counts = lambda name: None if rows[name]["usage"] is None else (
            rows[name]["usage"].input, rows[name]["usage"].cached, rows[name]["usage"].output)
        self.assertEqual(counts(gate), (0, 0, 0))
        self.assertEqual(counts(codex), (321, 123, 45))
        self.assertEqual(counts(luna_codex), (222, 22, 33))
        self.assertEqual(counts(usage_event), (100, 40, 25))
        self.assertIsNone(rows[killed]["usage"])

    def test_stall_killed_partial_codex_stream_is_one_usage_row(self):
        name = "impl-issue-12-20261020T120500Z.worker.log"
        session = "bbbbbbbb-0000-0000-0000-000000000012"
        log = self.log(name, [
            json.dumps({"type": "pipeline.execution", "mode": "fresh"}),
            json.dumps({"type": "thread.started", "thread_id": session}),
            json.dumps({"type": "turn.started"}),
            json.dumps({"type": "event_msg", "payload": {"type": "token_count", "info": {
                "total_token_usage": {"input_tokens": 321, "cached_input_tokens": 123,
                                      "output_tokens": 45}}}}),
        ])
        self.workers([{"log": name, "unit": "issue-12", "type": "implement", "model": "gpt-6-luna",
                       "mode": "fresh", "rc": 143, "harvested": True}])
        with open(log + ".pipeline-repo", "w", encoding="utf-8") as out:
            out.write("example-maintainer/example-repo\n")

        facts = usage_reader.codex_stream_facts(log)
        self.assertEqual([(u.input, u.cached, u.output) for u in facts["snapshots"]], [(321, 123, 45)])
        self.assertFalse(facts["complete"])

        event_store = os.path.join(self.root, "budget-events.json")
        usage_reader.main(["codex-ingest", log, session, "2026-10-20T12:05:00Z", event_store])
        with open(event_store, encoding="utf-8") as source:
            stored = json.load(source)["sessions"][session]
        self.assertEqual(stored["turns"], [{"in": 321, "cached": 123, "out": 45, "ts": "2026-10-20T12:05:00Z"}])
        self.assertTrue(stored["incomplete"])

        result = roi_collect.collect(self.root, self.sup, os.path.join(self.sup, "autopi"))
        self.assertEqual((result["source_rows"], result["appended"]), (1, 1))
        (row,) = roi_ledger.read_events(self.root)
        self.assertEqual((row["models"][0]["input"], row["models"][0]["cached"],
                          row["models"][0]["output"], row["models"][0]["tokens"]), (321, 123, 45, 366))
        result = roi_collect.collect(self.root, self.sup, os.path.join(self.sup, "autopi"))
        self.assertEqual((result["appended"], result["unchanged"], len(roi_ledger.read_events(self.root))), (0, 1, 1))

    # ---------- failover: an overwritten stream is counted exactly once ----------

    def test_stream_overwritten_after_failed_resume_counts_only_the_cold_run(self):
        # The dispatch row still carries the resumed session's cumulative baseline, but
        # codex-repair-run.sh truncated the log and rewrote the marker: the cold run's
        # counters start at zero, so subtracting the stale baseline would undercount and the
        # truncated resume attempt must not add anything.
        self.workers([{"log": "impl-11-fix-20261020T120000Z.worker.log", "unit": "pr-11",
                       "type": "repair", "model": "gpt-6-luna",
                       "token_usage_start": {"input_tokens": 1_000_000, "cached_input_tokens": 900_000,
                                             "output_tokens": 100_000}}])
        self.log("impl-11-fix-20261020T120000Z.worker.log",
                 [json.dumps({"type": "pipeline.execution", "mode": "fresh",
                              "reason": "resume-startup-failed", "resume_exit": 1,
                              "resume_session_id": "aaaaaaaa-0000-0000-0000-000000000002"})]
                 + codex_json_stream("bbbbbbbb-0000-0000-0000-000000000003",
                                     [{"input_tokens": 20_000, "cached_input_tokens": 5_000,
                                       "output_tokens": 3_000}]))
        row = wc.run_rows(self.sup)[0]
        self.assertEqual((row["usage"].input, row["usage"].cached, row["usage"].output), (20_000, 5_000, 3_000))
        self.assertTrue(row["failover"])

    def test_reread_is_stateless_and_cannot_double_count(self):
        self.workers([{"log": "impl-11-fix-20261020T120000Z.worker.log", "unit": "pr-11", "type": "repair",
                       "model": "gpt-6-luna",
                       "token_usage_start": {"input_tokens": 1_000_000, "cached_input_tokens": 900_000,
                                             "output_tokens": 100_000}},
                      {"log": "impl-11-20261020T110000Z.worker.log", "unit": "pr-11", "type": "implement",
                       "model": "gpt-6-luna"}])
        self.log("impl-11-fix-20261020T120000Z.worker.log",
                 [json.dumps({"type": "pipeline.execution", "mode": "resume", "reason": "same-provider-model"})]
                 + codex_json_stream("aaaaaaaa-0000-0000-0000-000000000002",
                                     [{"input_tokens": 1_100_000, "cached_input_tokens": 950_000,
                                       "output_tokens": 120_000}]))
        self.log("impl-11-20261020T110000Z.worker.log",
                 codex_json_stream("cccccccc-0000-0000-0000-000000000004",
                                   [{"input_tokens": 400_000, "cached_input_tokens": 100_000,
                                     "output_tokens": 40_000}]), end="2026-10-20T11:40:00Z")
        units = [{"id": "pr-11", "issue": 4365, "stage": "repair-pending"}]
        first = wc.aggregate(wc.run_rows(self.sup), units, self.now.timestamp())
        second = wc.aggregate(wc.run_rows(self.sup), units, self.now.timestamp())
        self.assertEqual(first["by_unit"], second["by_unit"])  # a re-scan replaces, never accumulates
        pr11 = next(u for u in first["by_unit"] if u["unit"] == "pr-11")
        self.assertEqual(pr11["runs"], 2)                       # implement + repair, each exactly once
        self.assertEqual((pr11["in"], pr11["out"]), (500_000, 60_000))   # 400k + 100k in; 40k + (120k-100k) out
        self.assertEqual(pr11["uncached"], 500_000 - 150_000)   # cached 100k + (950k-900k)
        self.assertEqual(pr11["wall_min"], 30.0 + 40.0)

    # ---------- aggregation: unit, ticket, phase, backend, 24h ----------

    def test_aggregate_groups_by_unit_ticket_phase_and_backend_with_24h_window(self):
        self.workers([
            {"log": "impl-issue-5-20261020T120000Z.worker.log", "unit": "pr-5", "type": "implement",
             "model": "gpt-6-luna"},
            {"log": "review-issue-5-20261020T123000Z.worker.log", "unit": "pr-5", "type": "rereview",
             "model": "claude-haiku-5-5"}])
        self.log("impl-issue-5-20261020T120000Z.worker.log",
                 codex_json_stream("aaaaaaaa-0000-0000-0000-000000000001",
                                   [{"input_tokens": 200_000, "cached_input_tokens": 50_000,
                                     "output_tokens": 20_000}]))
        self.log("review-issue-5-20261020T123000Z.worker.log",
                 ['{"type":"assistant","message":{"id":"m1"}}'], end="2026-10-20T12:36:00Z")
        self.log("review-77-20261020T090000Z.worker.log",
                 [json.dumps({"type": "result", "usage": {"input_tokens": 100_000,
                                                          "cache_read_input_tokens": 40_000,
                                                          "cache_creation_input_tokens": 10_000,
                                                          "output_tokens": 5_000}})], end="2026-10-20T09:20:00Z")
        units = [{"id": "pr-5", "issue": 4355, "stage": "review"},
                 {"id": "pr-77", "issue": 4366, "stage": "merged"}]
        out = wc.aggregate(wc.run_rows(self.sup), units, self.now.timestamp())
        ticket = next(t for t in out["by_ticket"] if t["ticket"] == 4355)
        self.assertEqual((ticket["in"], ticket["out"], ticket["tokens"], ticket["runs"]),
                         (200_000, 20_000, 220_000, 2))
        # the claude rereview has no usage in its worker log: it shows as an unknown run and
        # leaves the counted runs' split intact
        self.assertEqual(ticket["cached_known"], True)
        self.assertEqual(ticket["fresh"], 170_000)
        self.assertEqual(ticket["unknown_runs"], 1)
        zc = next(t for t in out["by_ticket"] if t["ticket"] == 4366)
        self.assertEqual((zc["in"], zc["cached"], zc["uncached"], zc["fresh"]),
                         (150_000, 40_000, 110_000, 115_000))
        self.assertEqual(out["by_phase"]["implement"]["raw"], 220_000)
        self.assertEqual(out["by_phase"]["rereview"]["unknown_runs"], 1)
        self.assertEqual(out["by_backend"]["zcode"]["raw"], 155_000)
        self.assertEqual(out["by_backend"]["codex"]["raw"], 220_000)
        self.assertEqual(out["by_backend"]["claude"]["unknown_runs"], 1)
        # 24h window at 13:00 covers all three runs (the oldest ended 09:20, under 4 h back)
        self.assertEqual((out["last_24h"]["runs"], out["last_24h"]["raw"]), (3, 375_000))
        unit5 = next(u for u in out["by_unit"] if u["unit"] == "pr-5")
        self.assertEqual(unit5["phases"], ["implement", "rereview"])

    def test_trimmed_worker_row_is_attributed_from_the_file_name(self):
        self.log("impl-11-fix-20261020T120000Z.worker.log",
                 [json.dumps({"type": "pipeline.execution", "mode": "fresh", "reason": "initial"})]
                 + codex_json_stream("aaaaaaaa-0000-0000-0000-000000000001",
                                     [{"input_tokens": 10_000, "cached_input_tokens": 0,
                                       "output_tokens": 1_000}]))
        self.log("review-11-r-20261020T121000Z.worker.log",
                 [json.dumps({"type": "result", "usage": {"input_tokens": 1_000, "cached_input_tokens": 0,
                                                          "output_tokens": 100}})])
        rows = {r["log"]: r for r in wc.run_rows(self.sup)}
        self.assertEqual((rows["impl-11-fix-20261020T120000Z.worker.log"]["phase"],
                          rows["impl-11-fix-20261020T120000Z.worker.log"]["unit"]),
                         ("repair", "11"))  # repair from the -fix suffix, PR key from the name
        self.assertEqual(rows["review-11-r-20261020T121000Z.worker.log"]["phase"], "rereview")

    def test_supervise_runs_reach_the_unit_metrics(self):
        # The arbiter dispatch writes supervise-<unit>-<stamp>.worker.log with worker type
        # "supervise"; the unit-end ledger (roi_collect) must carry that spend, not drop it.
        self.workers([{"log": "supervise-pr-9-20261020T120000Z.worker.log", "unit": "pr-9",
                       "type": "supervise", "model": "profile:terra"}])
        self.log("supervise-pr-9-20261020T120000Z.worker.log",
                 codex_json_stream("aaaaaaaa-0000-0000-0000-000000000009",
                                   [{"input_tokens": 50_000, "cached_input_tokens": 10_000,
                                     "output_tokens": 5_000}]))
        row = wc.run_rows(self.sup)[0]
        self.assertEqual((row["phase"], row["unit"]), ("supervise", "pr-9"))
        self.assertEqual((row["usage"].input, row["usage"].output), (50_000, 5_000))
        event = roi_collect._worker_event(row, {"pr-9": {"id": "pr-9", "issue": 4369}}, "test-host", "example-maintainer/example-repo")
        self.assertEqual(event["unit"]["stage"], "supervise")
        self.assertEqual(event["tickets"], [4369])
        self.workers([{"log": "supervise-pr-9-20261020T120000Z.worker.log", "unit": "pr-9",
                       "type": "supervise", "model": "profile:terra", "harvested": True}])
        with open(row["path"] + ".pipeline-repo", "w", encoding="utf-8") as out:
            out.write("example-maintainer/example-repo\n")
        result = roi_collect.collect(self.root, self.sup, os.path.join(self.sup, "autopi"))
        self.assertEqual((result["appended"], result["unchanged"]), (1, 0))
        (written,) = roi_ledger.read_events(self.root)
        self.assertEqual(written["unit"]["stage"], "supervise")
        self.assertEqual(written["models"][0]["input"], 50_000)
        self.assertEqual(written["models"][0]["output"], 5_000)
        # A trimmed worker row keeps the phase from the log's file-name kind.
        self.workers([])
        trimmed = wc.run_rows(self.sup)[0]
        self.assertEqual(trimmed["phase"], "supervise")
        # markerless and rowless, but the arbiter never resumes: a fresh session, counters from zero
        self.assertEqual((trimmed["usage"].input, trimmed["usage"].output), (50_000, 5_000))

    def test_trimmed_implement_row_uses_dispatched_model_from_log(self):
        name = "impl-issue-4355-20261020T120000Z.worker.log"
        self.log(name,
                 [json.dumps({"type": "pipeline.execution", "mode": "fresh",
                              "reason": "initial", "model": "gpt-6-luna"})]
                 + codex_json_stream("aaaaaaaa-0000-0000-0000-000000000001",
                                     [{"input_tokens": 10_000, "cached_input_tokens": 4_000,
                                       "output_tokens": 1_000}]))
        row = wc.run_rows(self.sup)[0]  # workers.json no longer has this harvested row
        event = roi_collect._worker_event(row, {}, "test-host", "example-maintainer/example-repo")
        self.assertEqual(event["models"][0]["model"], "gpt-6-luna")

    def test_unit_end_is_the_log_mtime_even_when_a_harvest_record_comes_later(self):
        self.log("impl-issue-4356-20261020T120000Z.worker.log",
                 codex_json_stream("aaaaaaaa-0000-0000-0000-000000000001",
                                   [{"input_tokens": 10_000, "cached_input_tokens": 0, "output_tokens": 1_000}]))
        row = wc.run_rows(self.sup)[0]
        row["finished_at"] = datetime(2026, 10, 20, 12, 40, tzinfo=timezone.utc)  # harvested 10 min after the last write
        event = roi_collect._worker_event(row, {}, "test-host", "example-maintainer/example-repo")
        self.assertEqual((event["ts"], event["wall_s"]), ("2026-10-20T12:30:00Z", 1800.0))
        harvest = dict(event, ts="2026-10-20T12:40:00Z", wall_s=2400.0)
        # Old ledgers hold both records under one event_id; the harvest record is written last here.
        home = os.path.join(self.root, "home")
        os.makedirs(os.path.join(home, "metrics"))
        with open(os.path.join(home, "metrics", "units-2026-10.jsonl"), "w", encoding="utf-8") as out:
            for record in (event, harvest):
                out.write(json.dumps(record) + "\n")
        (kept,) = roi_ledger.read_events(home)
        self.assertEqual((kept["ts"], kept["wall_s"]), ("2026-10-20T12:30:00Z", 1800.0))
        # 11-20: a re-emit whose unit key no longer resolves carries tickets []; the ticket survives either order.
        ledger = os.path.join(home, "metrics", "units-2026-10.jsonl")
        for rows in ((dict(event, tickets=[4356]), dict(event, tickets=[])), (dict(event, tickets=[]), dict(harvest, tickets=[4356]))):
            with open(ledger, "w", encoding="utf-8") as out:
                out.writelines(json.dumps(record) + "\n" for record in rows)
            (kept,) = roi_ledger.read_events(home)
            self.assertEqual((kept["ts"], kept["tickets"]), ("2026-10-20T12:30:00Z", [4356]))

    def test_ticket_spend_closes_tickets_on_merged_history_and_bounds_from_history(self):
        self.log("impl-issue-5-20261020T120000Z.worker.log",
                 codex_json_stream("aaaaaaaa-0000-0000-0000-000000000001",
                                   [{"input_tokens": 200_000, "cached_input_tokens": 50_000,
                                     "output_tokens": 20_000}]))
        units = [{"id": "issue-5", "issue": 5, "stage": "merged",
                  "history": [{"stage": "merged", "at": "2026-10-20T12:20:00Z"}]}]
        spend = wc.ticket_spend(wc.run_rows(self.sup), units)
        self.assertEqual(spend[0]["ticket"], 5)
        self.assertEqual(spend[0]["closed_at"], "2026-10-20T12:20:00Z")
        self.assertFalse(spend[0]["open"])
        bound = wc.ticket_bound([100, 200, 300, 400, 500, 600, 700, 800])
        # p50 = 500 (int(0.5*8)th value, daily_bound's convention; x1.5 -> 750), p90 = 800 (x2 -> 1600)
        self.assertEqual((bound["healthy"], bound["unhealthy"], bound["provisional"]), (750, 1600, False))
        self.assertIsNone(wc.ticket_bound([]))

    def test_trimmed_pr_keyed_logs_count_toward_the_ticket_that_owns_the_pr(self):
        # workers.json trims old rows, so review and repair logs fall back to the PR number in
        # their file name; the unit is issue-5 with pr 11, not a unit named pr-11.
        self.log("impl-issue-5-20261020T120000Z.worker.log", ["codex"], end="2026-10-20T12:10:00Z")
        self.log("review-11-20261020T121000Z.worker.log", ["codex"], end="2026-10-20T12:20:00Z")
        self.log("impl-11-fix-20261020T122000Z.worker.log", ["codex"], end="2026-10-20T12:50:00Z")
        units = [{"id": "issue-5", "issue": 5, "pr": 11,
                  "history": [{"stage": "merged", "at": "2026-10-20T12:55:00Z"}]}]
        (ticket,) = wc.ticket_spend(wc.run_rows(self.sup), units)
        self.assertEqual((ticket["ticket"], ticket["runs"], ticket["wall_min"]), (5, 3, 50.0))
        self.assertEqual([t["ticket"] for t in wc.aggregate(wc.run_rows(self.sup), units,
                                                            self.now.timestamp())["by_ticket"]], [5])

    def test_ticket_fresh_counts_uncached_input_and_output_and_skips_legacy_history(self):
        self.log("impl-issue-5-20261020T120000Z.worker.log",
                 [json.dumps({"type": "pipeline.execution", "mode": "fresh"})]
                 + codex_json_stream("aaaaaaaa-0000-0000-0000-000000000001",
                                     [{"input_tokens": 23_000_000, "cached_input_tokens": 22_310_000,
                                       "output_tokens": 10_000}]))
        self.log("impl-issue-6-20261020T120000Z.worker.log",
                 ["codex", "tokens used", "200,000", "done"])
        units = [
            {"id": "issue-5", "issue": 5,
             "history": [{"stage": "merged", "at": "2026-10-20T12:20:00Z"}]},
            {"id": "issue-6", "issue": 6,
             "history": [{"stage": "merged", "at": "2026-10-20T12:20:00Z"}]},
        ]
        spend = {ticket["ticket"]: ticket for ticket in wc.ticket_spend(wc.run_rows(self.sup), units)}
        self.assertEqual(spend[5]["fresh"], 700_000)  # 690k uncached input + 10k output
        self.assertIsNone(spend[6]["fresh"])  # a blended footer has no cache split
        self.assertIsNone(wc.ticket_bound([spend[6]["fresh"]]))  # cacheless history falls back

    def efficiency_fixture(self, count, unknown, repairs=()):
        at = (self.now - timedelta(hours=1)).isoformat().replace("+00:00", "Z")
        units = [{"id": f"issue-{i+1}", "issue": i+1, "stage": "merged", "history": [{"stage": "merged", "at": at}]} for i in range(count)]
        rows = [{"unit": f"issue-{i+1}", "phase": "repair" if i in repairs else "implement", "backend": "codex", "model": "gpt-6-luna", "end": self.now, "minutes": 1, "usage": None if i in unknown else wc.Usage(100, 40, 10), "footer_tokens": None, "failover": False} for i in range(count)]
        return units, rows

    def test_token_efficiency_uses_measured_units_and_reports_run_coverage(self):
        units, rows = self.efficiency_fixture(30, {29}, set(range(6)))
        kpis = wc.token_efficiency_kpis(rows, units, self.now)
        self.assertEqual((kpis["fresh_tokens_per_merged"], kpis["waste_pct"], kpis["repair_pct"]), (70, 0, 100*660/3190))
        self.assertEqual(kpis["coverage_pct"], dict.fromkeys(("fresh_tokens_per_merged", "waste_pct", "repair_pct"), 96.7))
        self.assertEqual(kpis["coverage_status"], dict.fromkeys(("fresh_tokens_per_merged", "waste_pct", "repair_pct"), None))
        self.assertEqual(kpis["unknown_by"], "luna-no-footer:1")

    def test_token_efficiency_warns_with_values_and_coverage_label_at_93_6_percent(self):
        units, rows = self.efficiency_fixture(47, {44, 45, 46})
        kpis = wc.token_efficiency_kpis(rows, units, self.now)
        keys = ("fresh_tokens_per_merged", "waste_pct", "repair_pct")
        self.assertEqual(kpis["coverage_pct"], dict.fromkeys(keys, 93.6))
        self.assertEqual((kpis["fresh_tokens_per_merged"], kpis["waste_pct"], kpis["repair_pct"]), (70, 0, 0))
        self.assertEqual(kpis["coverage_status"], dict.fromkeys(keys, "WARN"))
        self.assertEqual(kpis["coverage_label"], dict.fromkeys(keys, "覆盖 93.6%"))

    def test_token_efficiency_is_no_data_below_90_percent_coverage(self):
        units, rows = self.efficiency_fixture(89, set(range(80, 89)))
        kpis = wc.token_efficiency_kpis(rows, units, self.now)
        keys = ("fresh_tokens_per_merged", "waste_pct", "repair_pct")
        self.assertEqual(kpis["coverage_pct"], dict.fromkeys(keys, 89.9))
        self.assertEqual((kpis["fresh_tokens_per_merged"], kpis["waste_pct"], kpis["repair_pct"]), (None, None, None))
        self.assertEqual(kpis["coverage_status"], dict.fromkeys(keys, "NO-DATA"))


class RunRowsMemo(unittest.TestCase):
    """run_rows' memo (worker_cost_memo): a second call opens no unchanged log, a grown log or
    a changed worker record is measured again, and a corrupt or interrupted memo never costs a
    row. Expected rows come from the first, unmemoized call and from measure() itself."""

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.addCleanup(self._dir.cleanup)
        self.sup = os.path.join(self._dir.name, "sup")
        os.makedirs(os.path.join(self.sup, "autopi"))
        self.memo_path = os.path.join(self.sup, worker_cost_memo.MEMO_NAME)

    def log(self, name, lines, end="2026-10-20T12:30:00Z"):
        return write(os.path.join(self.sup, name), lines, end)

    def workers(self, rows):
        with open(os.path.join(self.sup, "autopi", "workers.json"), "w", encoding="utf-8") as out:
            json.dump({"workers": rows}, out)

    def run_rows(self):
        """run_rows with stderr captured, so the memo's own report can be asserted."""
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            rows = wc.run_rows(self.sup)
        return rows, stderr.getvalue()

    def measured(self):
        """run_rows with measure() wrapped, so every log the memo did open is named."""
        opened, original = [], wc.measure

        def counting(path, worker):
            opened.append(os.path.basename(path))
            return original(path, worker)

        wc.measure = counting
        try:
            rows, stderr = self.run_rows()
        finally:
            wc.measure = original
        return rows, stderr, opened

    def test_memo_miss_reads_each_worker_log_once_and_hit_reads_none(self):
        codex = "impl-issue-5-20261020T120000Z.worker.log"
        zcode = "review-6-20261020T120500Z.worker.log"
        zcode_events = "review-7-20261020T121000Z.worker.log"
        footer = "impl-issue-8-20261020T121500Z.worker.log"
        self.workers([
            {"log": codex, "unit": "issue-5", "type": "implement", "mode": "fresh"},
            {"log": zcode, "unit": "issue-6", "type": "review"},
            {"log": zcode_events, "unit": "issue-7", "type": "rereview"},
            {"log": footer, "unit": "issue-8", "type": "repair"},
        ])
        self.log(codex, ["x" * 60_000] + codex_json_stream(
            "aaaaaaaa-0000-0000-0000-000000000001",
            [{"input_tokens": 200, "cached_input_tokens": 150, "output_tokens": 20}]))
        self.log(zcode, [json.dumps({"type": "result", "usage": {
            "input_tokens": 100, "cache_read_input_tokens": 10,
            "cache_creation_input_tokens": 5, "output_tokens": 2}})])
        self.log(zcode_events, [json.dumps({"payload": {"type": "model_request_completed", "usage": {
            "inputTokens": 100, "cacheReadTokens": 40, "cacheWriteTokens": 10, "outputTokens": 5}}})])
        self.log(footer, ["codex", "tokens used", "12,345", "done"])
        paths = {os.path.join(self.sup, name) for name in (codex, zcode, zcode_events, footer)}
        expected_bytes = sum(os.path.getsize(path) for path in paths)
        opened = []
        read_bytes = {}
        original_open = builtins.open

        class CountedReader:
            def __init__(self, path, source):
                self.path, self.source = path, source

            def __enter__(self):
                self.source.__enter__()
                return self

            def __exit__(self, *args):
                return self.source.__exit__(*args)

            def __iter__(self):
                return self

            def __next__(self):
                value = next(self.source)
                self.count(value)
                return value

            def read(self, *args):
                value = self.source.read(*args)
                self.count(value)
                return value

            def count(self, value):
                read_bytes[self.path] = read_bytes.get(self.path, 0) + len(
                    value if isinstance(value, bytes) else value.encode("utf-8"))

            def __getattr__(self, name):
                return getattr(self.source, name)

        def count_log_open(path, *args, **kwargs):
            path = os.fspath(path)
            if path in paths:
                opened.append(path)
                return CountedReader(path, original_open(path, *args, **kwargs))
            return original_open(path, *args, **kwargs)

        with patch("builtins.open", side_effect=count_log_open):
            rows, stderr = self.run_rows()
        self.assertCountEqual(opened, list(paths))
        self.assertEqual(read_bytes, {path: os.path.getsize(path) for path in paths})
        self.assertIn(f"read_mb={round(expected_bytes / 1e6, 1)}", stderr)
        by_log = {row["log"]: row for row in rows}
        self.assertEqual((by_log[codex]["unit"], by_log[codex]["phase"], by_log[codex]["backend"],
                          by_log[codex]["usage"].input, by_log[codex]["usage"].cached,
                          by_log[codex]["usage"].output), ("issue-5", "implement", "codex", 200, 150, 20))
        self.assertEqual((by_log[zcode]["unit"], by_log[zcode]["phase"], by_log[zcode]["backend"]),
                         ("issue-6", "review", "zcode"))
        self.assertEqual((by_log[zcode]["backend"], by_log[zcode]["usage"].input,
                          by_log[zcode]["usage"].cached, by_log[zcode]["usage"].output),
                         ("zcode", 115, 10, 2))
        self.assertEqual((by_log[zcode_events]["unit"], by_log[zcode_events]["phase"],
                          by_log[zcode_events]["backend"]), ("issue-7", "rereview", "zcode"))
        self.assertEqual((by_log[zcode_events]["backend"], by_log[zcode_events]["usage"].input,
                          by_log[zcode_events]["usage"].cached, by_log[zcode_events]["usage"].output),
                         ("zcode", 100, 40, 5))
        self.assertEqual((by_log[footer]["unit"], by_log[footer]["phase"], by_log[footer]["backend"],
                          by_log[footer]["footer_tokens"], by_log[footer]["usage"]),
                         ("issue-8", "repair", "codex", 12_345, None))

        opened.clear()
        read_bytes.clear()
        with patch("builtins.open", side_effect=count_log_open):
            second, hit_stderr = self.run_rows()
        self.assertEqual(opened, [])
        self.assertEqual(read_bytes, {})
        self.assertEqual(second, rows)
        self.assertIn("files=4 hit=4 read=0 read_mb=0.0 rebuilt=0", hit_stderr)

    def test_second_call_opens_no_unchanged_log_and_returns_equal_rows(self):
        self.workers([{"log": "impl-issue-5-20261020T120000Z.worker.log", "unit": "issue-5",
                       "type": "implement", "model": "gpt-6-luna", "mode": "fresh",
                       "finished_at": "2026-10-20T12:25:00Z"}])
        self.log("impl-issue-5-20261020T120000Z.worker.log", codex_json_stream(
            "aaaaaaaa-0000-0000-0000-000000000001",
            [{"input_tokens": 200_000, "cached_input_tokens": 150_000, "output_tokens": 20_000}]))
        self.log("impl-issue-6-20261020T120500Z.worker.log", ["codex", "tokens used", "12,345", "done"],
                 end="2026-10-20T12:40:00Z")
        first, _, _ = self.measured()
        second, stderr, opened = self.measured()
        self.assertEqual(second, first)  # datetimes and Usage values included
        self.assertEqual(opened, [])
        self.assertIn("files=2 hit=2 read=0 read_mb=0.0 rebuilt=0", stderr)

    def test_a_row_whose_usage_is_none_is_a_hit_on_the_second_call(self):
        # Round-2 defect 1: usage/last None round-tripped as null but _row_in(None) raised
        # "usage shape", so footer logs (no codex/zcode usage) were remeasured on every run.
        name = "impl-issue-7-20261020T120000Z.worker.log"
        self.workers([])
        self.log(name, ["codex", "tokens used", "12,345", "done"])
        first, _, _ = self.measured()
        self.assertIsNone(first[0]["usage"])
        self.assertIsNone(first[0]["last"])
        second, stderr, opened = self.measured()
        self.assertEqual(second, first)  # None stays None on the way in, for both fields
        self.assertEqual(opened, [])
        self.assertIn("files=1 hit=1 read=0 read_mb=0.0 rebuilt=0", stderr)
        self.assertNotIn("remeasured", stderr)  # a stored None is a value, not a malformed entry

    def test_a_log_that_grew_is_measured_again(self):
        name = "impl-issue-6-20261020T120000Z.worker.log"
        self.workers([])
        self.log(name, ["codex", "tokens used", "12,345", "done"])
        first, _, _ = self.measured()
        self.assertEqual(first[0]["footer_tokens"], 12_345)
        self.log(name, ["codex", "tokens used", "145,678", "done"], end="2026-10-20T12:50:00Z")
        second, stderr, opened = self.measured()
        self.assertEqual(opened, [name])
        self.assertEqual(second[0]["footer_tokens"], 145_678)
        self.assertEqual(second[0]["minutes"], 50.0)
        self.assertIn("hit=0 read=1", stderr)

    def test_a_changed_worker_record_is_measured_again_like_a_fresh_measure(self):
        name = "impl-issue-5-20261020T120000Z.worker.log"
        self.log(name, codex_json_stream(
            "aaaaaaaa-0000-0000-0000-000000000002",
            [{"input_tokens": 200_000, "cached_input_tokens": 150_000, "output_tokens": 20_000}]))
        self.workers([{"log": name, "unit": "issue-5", "type": "implement", "mode": "resume",
                       "token_usage_start": {"input_tokens": 100_000, "cached_input_tokens": 50_000,
                                             "output_tokens": 10_000}}])
        first, _, _ = self.measured()
        self.assertEqual((first[0]["usage"].input, first[0]["usage"].cached,
                          first[0]["usage"].output), (100_000, 100_000, 10_000))
        later = {"log": name, "unit": "issue-5", "type": "implement", "mode": "resume",
                 "token_usage_start": {"input_tokens": 150_000, "cached_input_tokens": 60_000,
                                       "output_tokens": 12_000}}
        self.workers([later])  # the dispatch baseline moved; the log file itself never did
        second, _, opened = self.measured()
        self.assertEqual(opened, [name])
        self.assertEqual(second, [wc.measure(os.path.join(self.sup, name), later)])

    def test_an_unreadable_memo_file_is_rewritten_and_costs_no_row(self):
        self.workers([])
        self.log("impl-issue-6-20261020T120000Z.worker.log", ["codex", "tokens used", "12,345", "done"])
        expected, _, _ = self.measured()
        with open(self.memo_path, "w", encoding="utf-8") as out:
            out.write("{not json\n")
        rows, stderr = self.run_rows()
        self.assertEqual(rows, expected)
        self.assertIn("1 logs remeasured (unreadable memo file)", stderr)
        self.assertIn("rebuilt=1", stderr)
        with open(self.memo_path, encoding="utf-8") as source:
            self.assertEqual(json.load(source)["version"], 1)
        _, stderr = self.run_rows()
        self.assertIn("hit=1 read=0", stderr)  # the rewritten memo serves the next run

    def test_a_malformed_entry_is_remeasured_and_rewritten(self):
        self.workers([])
        self.log("impl-issue-5-20261020T120000Z.worker.log", ["codex", "tokens used", "10,000", "done"])
        self.log("impl-issue-6-20261020T120500Z.worker.log", ["codex", "tokens used", "20,000", "done"],
                 end="2026-10-20T12:40:00Z")
        expected, _, _ = self.measured()
        with open(self.memo_path, encoding="utf-8") as source:
            memo = json.load(source)
        memo["entries"]["impl-issue-5-20261020T120000Z.worker.log"]["row"] = {}  # no skeleton
        memo["entries"]["impl-issue-6-20261020T120500Z.worker.log"]["row"]["usage"] = "not a usage"
        with open(self.memo_path, "w", encoding="utf-8") as out:
            json.dump(memo, out)
        rows, stderr = self.run_rows()
        self.assertEqual(rows, expected)
        self.assertIn("2 logs remeasured (malformed memo entries)", stderr)
        _, stderr = self.run_rows()
        self.assertIn("hit=2 read=0", stderr)

    def test_a_run_killed_after_a_flush_leaves_a_memo_the_next_run_continues_from(self):
        self.workers([])
        for index in (1, 2, 3):
            self.log(f"impl-issue-{index}-20261020T12000{index}Z.worker.log",
                     ["codex", "tokens used", f"{index}0,000", "done"],
                     end=f"2026-10-20T12:{index}0:00Z")
        original, flush_rows, seen = wc.measure, worker_cost_memo.FLUSH_ROWS, []

        def killed_by_the_timeout(path, worker):
            seen.append(os.path.basename(path))
            if len(seen) == 3:
                raise KeyboardInterrupt  # the 900 s kill, mid-scan: no done(), no final flush
            return original(path, worker)

        worker_cost_memo.FLUSH_ROWS = 2  # a flush lands after the second measured log
        wc.measure = killed_by_the_timeout
        try:
            with self.assertRaises(KeyboardInterrupt):
                wc.run_rows(self.sup)
        finally:
            wc.measure, worker_cost_memo.FLUSH_ROWS = original, flush_rows
        with open(self.memo_path, encoding="utf-8") as source:
            self.assertEqual(sorted(json.load(source)["entries"]), sorted(seen[:2]))
        rows, stderr, opened = self.measured()
        self.assertEqual([r["footer_tokens"] for r in rows], [10_000, 20_000, 30_000])
        self.assertEqual(opened, [seen[2]])  # only the log the kill caught mid-scan is read again
        self.assertIn("hit=2 read=1", stderr)

    def test_a_deleted_logs_entry_is_dropped_after_a_full_run(self):
        # Round-2 defect 3: without an end-of-scan prune, a deleted log's entry stayed forever
        # and the memo file grew without bound.
        name = "impl-issue-5-20261020T120000Z.worker.log"
        gone = "impl-issue-6-20261020T120500Z.worker.log"
        self.workers([])
        self.log(name, ["codex", "tokens used", "10,000", "done"])
        self.log(gone, ["codex", "tokens used", "20,000", "done"], end="2026-10-20T12:40:00Z")
        self.measured()
        os.unlink(os.path.join(self.sup, gone))
        rows, stderr = self.run_rows()
        self.assertEqual([r["log"] for r in rows], [name])
        self.assertIn("hit=1 read=0", stderr)  # the surviving log keeps its entry
        with open(self.memo_path, encoding="utf-8") as source:
            self.assertEqual(list(json.load(source)["entries"]), [name])


class Eval(unittest.TestCase):
    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.addCleanup(self._dir.cleanup)
        self.root = self._dir.name
        self.now = datetime(2026, 10, 20, 13, 0, tzinfo=timezone.utc).timestamp()

    def results(self, label, rows, mtime):
        path = os.path.join(self.root, "eval", label, "results.json")
        write(path, [json.dumps({"label": label, "results": rows})], end=mtime)
        return path

    def test_eval_tokens_and_wall_read_from_the_runners_results(self):
        self.results("fresh-label", [
            {"tokens": 1000, "wallSeconds": 60.5, "modelWallSeconds": 40.25},
            {"tokens": 2000, "wallSeconds": 30.0, "modelWallSeconds": 20.0}], "2026-10-20T12:00:00Z")
        self.results("unknown-label", [
            {"tokens": None, "wallSeconds": 10.0, "modelWallSeconds": 5.0}], "2026-10-20T12:30:00Z")
        self.results("stale-label", [
            {"tokens": 999_999, "wallSeconds": 9.0, "modelWallSeconds": 9.0}], "2026-10-19T10:00:00Z")
        out = wc.eval_costs(os.path.join(self.root, "eval"), self.now)
        fresh = next(l for l in out["labels"] if l["label"] == "fresh-label")
        self.assertEqual((fresh["tokens"], fresh["runs"], fresh["wall_seconds"],
                          fresh["model_wall_seconds"]), (3000, 2, 90.5, 60.2))  # 40.25 rounds half-to-even
        unknown = next(l for l in out["labels"] if l["label"] == "unknown-label")
        self.assertIsNone(unknown["tokens"])  # one unknown row keeps the label's sum unknown
        self.assertEqual(unknown["unknown_tokens"], 1)
        window = out["last_24h"]
        self.assertEqual(window["labels"], 2)  # stale-label (25 h old) is outside
        self.assertIsNone(window["tokens"])    # the unknown label keeps the 24 h sum unknown too
        self.assertEqual(window["model_wall_seconds"], 65.2)


if __name__ == "__main__":
    unittest.main()
