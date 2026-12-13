import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
ENGINE = HERE.parent
sys.path.insert(0, str(HERE))
import roi_ledger
import roi_collect
import roi_rollup


class RepositoryLedger(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.now = datetime.now(timezone.utc)

    def event(self, repo, run, issue=42):
        return {
            "schema_version": 1, "record_type": "event", "event_type": "unit-end",
            "event_id": run, "repo": repo, "ts": self.now.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "host": "test", "unit": {"key": run, "stage": "implement"},
            "tickets": [issue], "wall_s": 60, "models": [{"tokens": 25}],
        }

    def write_raw(self, filename, rows):
        directory = self.home / "metrics"
        directory.mkdir(exist_ok=True)
        (directory / filename).write_text("".join(json.dumps(row) + "\n" for row in rows))

    def test_equal_issue_numbers_stay_in_their_repository_after_replay(self):
        first = self.event("team/one", "same-run")
        second = self.event("team/two", "same-run")
        self.assertEqual(roi_ledger.append_rows(self.home, [first, second])["appended"], 2)
        self.assertEqual(roi_ledger.append_rows(self.home, [first, second])["unchanged"], 2)
        self.assertEqual([event["repo"] for event in roi_rollup.repo_events(self.home, "team/one")], ["team/one"])
        self.assertEqual([event["repo"] for event in roi_rollup.repo_events(self.home, "team/two")], ["team/two"])
        with patch.object(roi_rollup, "_issue_created", return_value={}), \
             patch.object(roi_rollup, "_reverted_shas", return_value={}):
            one = roi_rollup.tickets_report(self.home, repo="team/one", now=self.now, units=None)
            two = roi_rollup.tickets_report(self.home, repo="team/two", now=self.now, units=None)
        for repo, report in (("team/one", one), ("team/two", two)):
            self.assertEqual(report["totals"]["unit_rows"], 1)
            self.assertEqual([(t["repo"], t["ticket"], t["units"], t["tokens"]) for t in report["tickets"]],
                             [(repo, 42, 1, 25)])

    def test_missing_repository_is_rejected_on_append_and_read_but_auditable(self):
        missing = self.event(None, "old-run")
        del missing["repo"]
        with self.assertRaisesRegex(ValueError, "repo"):
            roi_ledger.append_rows(self.home, [missing])
        self.write_raw("units-2026-10.jsonl", [missing])
        with self.assertRaisesRegex(ValueError, "repo"):
            roi_ledger.read_events(self.home)
        audit = roi_rollup.legacy_audit(self.home)
        self.assertEqual(audit["unit_events"][0]["repo"], "unknown")
        self.assertEqual(audit["unit_events"][0]["models"], [{"tokens": 25}])

    def test_legacy_unit_event_belongs_to_factory_repository(self):
        missing = self.event(None, "old-run")
        del missing["repo"]
        self.write_raw("units-2026-10.jsonl", [missing])
        with patch.dict(os.environ, {"ZF_FACTORY_REPO": "team/factory"}):
            self.assertEqual(roi_rollup.repo_events(self.home, "team/one"), [])
            events = roi_rollup.repo_events(self.home, "team/factory")
            self.assertEqual(events[0]["repo"], "team/factory")
            import factory_trend
            self.assertEqual(factory_trend.archive(events, [], set())[0]["repo"], "team/factory")
            cache = self.root / "cache.json"
            cache.write_text(json.dumps({"repo": "team/factory", "tickets": []}))
            with patch.dict(os.environ, {"ZF_REPO": "team/one"}):
                result = factory_trend.collect(str(self.home), [], set(), str(self.root), str(cache),
                                               runtime=str(self.root), worktree_root=str(self.root), repo_root=str(self.root))
            self.assertEqual(result["archive"][0]["repo"], "team/factory")

    def test_legacy_efficiency_attribution_requires_repository(self):
        self.write_raw("efficiency-2026-10.jsonl", [
            {"event_type": "merged", "ts": self.now.isoformat(), "issue": 42, "sha": "abc"}
        ])
        with patch.object(roi_rollup, "_issue_created", return_value={}):
            with self.assertRaisesRegex(ValueError, "repo"):
                roi_rollup.tickets_report(self.home, repo="team/one", now=self.now, units=None)
        self.assertEqual(roi_rollup.legacy_audit(self.home)["efficiency_events"][0]["repo"], "unknown")
        with patch.dict(os.environ, {"ZF_FACTORY_REPO": "team/factory"}), \
             patch.object(roi_rollup, "_issue_created", return_value={}), \
             patch.object(roi_rollup, "_reverted_shas", return_value={}):
            report = roi_rollup.tickets_report(self.home, repo="team/factory", now=self.now, units=None)
            self.assertEqual(report["tickets"][0]["ticket"], 42)

    def test_old_worker_log_without_repository_is_not_reassigned(self):
        supervisor = self.root / "supervisor"
        (supervisor / "autopi").mkdir(parents=True)
        (supervisor / "impl-issue-42-20261020T120000Z.worker.log").write_text("usage unavailable\n")
        with patch.dict(os.environ, {"ZF_REPO": "team/one"}):
            result = roi_collect.collect(self.home, supervisor, supervisor / "autopi")
        self.assertEqual(result["missing_repo"], 1)
        self.assertEqual(roi_ledger.read_events(self.home), [])

    def test_unit_loop_scope_saves_repository_with_worker_log(self):
        supervisor = self.root / "supervisor"
        (supervisor / "autopi").mkdir(parents=True)
        log = supervisor / "impl-issue-42-20261020T120000Z.worker.log"
        script = ('source "$1"; worker_scope_prepare() { WORKER_SCOPE_MODE=pidfile; }; '
                  'worker_scope_launch "$2/pid" "$2" "$3" -- printf "%s\\n" "usage unavailable"; '
                  'wait "$WORKER_SCOPE_PID"')
        env = {**os.environ, "REPO": "team/two", "ZF_REPO": "team/two"}
        result = subprocess.run(["bash", "-c", script, "scope", str(ENGINE / "mac-autopilot" / "scheduler.d" / "worker-scope.sh"),
                                 str(supervisor), str(log)], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        collected = roi_collect.collect(self.home, supervisor, supervisor / "autopi")
        self.assertEqual((collected["appended"], collected["missing_repo"]), (1, 0))
        (row,) = roi_ledger.read_events(self.home)
        self.assertEqual((row["repo"], row["tickets"]), ("team/two", [42]))

    def test_delivery_outcomes_do_not_cross_repository_boundaries(self):
        roi_ledger.append_rows(self.home, [self.event("team/one", "run-one"), self.event("team/two", "run-two")])
        self.write_raw("efficiency-2026-10.jsonl", [
            {"event_type": "merged", "repo": "team/one", "ts": self.now.isoformat(), "issue": 42, "sha": "abc"},
            {"event_type": "ticket-closed", "repo": "team/two", "ts": self.now.isoformat(), "issue": 42},
        ])
        with patch.object(roi_rollup, "_issue_created", return_value={}), \
             patch.object(roi_rollup, "_reverted_shas", return_value={}):
            one = roi_rollup.tickets_report(self.home, repo="team/one", now=self.now, units=None)
            two = roi_rollup.tickets_report(self.home, repo="team/two", now=self.now, units=None)
        self.assertEqual(one["tickets"][0]["outcome"], "landed")
        self.assertEqual(two["tickets"][0]["outcome"], "closed-unmerged")

    def test_unknown_token_counts_remain_unknown_in_totals(self):
        known = self.event("team/one", "known")
        missing = self.event("team/one", "missing")
        missing["models"] = [{"tokens": None}]
        roi_ledger.append_rows(self.home, [known, missing])
        with patch.object(roi_rollup, "_issue_created", return_value={}):
            report = roi_rollup.tickets_report(self.home, repo="team/one", now=self.now, units=None)
        self.assertIsNone(report["totals"]["tokens"])
        self.assertIsNone(report["by_day"][0]["tokens"])

    def test_efficiency_sink_records_the_repository_at_write_time(self):
        row = {"event_type": "ticket-closed", "ts": self.now.isoformat(), "issue": 42}
        script = 'source "$1"; efficiency_metrics_append_rows "$2"'
        env = {**os.environ, "AGENT_HOME": str(self.home), "REPO": "team/one", "ZF_REPO": "team/one"}
        result = subprocess.run(["bash", "-c", script, "sink", str(ENGINE / "lib.d" / "issue-state.sh"),
                                 json.dumps(row)], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(roi_rollup.legacy_audit(self.home)["efficiency_events"][0]["repo"], "team/one")

    def test_worker_exit_records_distinct_runs_and_replay_is_idempotent(self):
        repo = self.root / "checkout"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "remote", "add", "origin", "https://github.com/team/one.git"], check=True)
        prompt = self.root / "prompt.md"
        prompt.write_text("Issue: #42\n")
        env = {**os.environ, "AGENT_HOME": str(self.home), "ZF_HOME": str(self.home),
               "WORKER_SCRATCH_ROOT": str(self.root / "scratch"), "WORKER_BACKEND": "invalid"}
        for _ in range(2):
            completed = subprocess.run(["bash", str(ENGINE / "bin" / "worker"), "issue-42", str(repo), str(prompt)],
                                       env=env, capture_output=True, text=True)
            self.assertEqual(completed.returncode, 2, completed.stderr)
        rows = roi_ledger.read_events(self.home)
        self.assertEqual(len(rows), 2)
        self.assertEqual(len({row["event_id"] for row in rows}), 2)
        self.assertTrue(all(row["repo"] == "team/one" and row["tickets"] == [42] for row in rows))
        self.assertTrue(all(row["models"][0]["tokens"] is None for row in rows))
        replay = subprocess.run([sys.executable, str(HERE / "roi_collect.py"), "--home", str(self.home), "--replay"],
                                env=env, capture_output=True, text=True)
        self.assertEqual(replay.returncode, 0, replay.stderr)
        self.assertEqual(len(roi_ledger.read_events(self.home)), 2)

    def test_successful_worker_keeps_its_observed_usage(self):
        repo = self.root / "checkout"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "remote", "add", "origin", "git@github.com:team/two.git"], check=True)
        prompt = self.root / "prompt.md"
        prompt.write_text("Issue: #42\n")
        fake_engine = self.root / "engine"
        (fake_engine / "bin").mkdir(parents=True)
        shutil.copy(ENGINE / "bin" / "worker", fake_engine / "bin" / "worker")
        (fake_engine / "mac-autopilot").symlink_to(HERE, target_is_directory=True)
        (fake_engine / "bin" / "worker-remote.py").write_text('print("local")\n')
        backend = fake_engine / "bin" / "luna"
        backend.write_text('#!/usr/bin/env bash\nd="$WORKER_SCRATCH_ROOT/luna/$1"\n'
                           'printf "%s\\n" "$$" > "$d/codex.pid"\n'
                           'printf "%s\\n" \'{"type":"thread.started","thread_id":"aaaaaaaa-0000-0000-0000-000000000001"}\' '
                           '\'{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10}}\' > "$d/events.jsonl"\n')
        backend.chmod(0o755)
        env = {**os.environ, "AGENT_HOME": str(self.home), "ZF_HOME": str(self.home),
               "WORKER_SCRATCH_ROOT": str(self.root / "scratch"), "WORKER_BACKEND": "luna",
               "WORKER_HEALTH_INTERVAL_SECONDS": "0.1"}
        result = subprocess.run(["bash", str(fake_engine / "bin" / "worker"), "issue-42", str(repo), str(prompt)],
                                env=env, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        (row,) = roi_ledger.read_events(self.home)
        self.assertEqual((row["repo"], row["tickets"]), ("team/two", [42]))
        self.assertEqual(tuple(row["models"][0][field] for field in ("input", "cached", "output", "tokens")),
                         (100, 40, 10, 110))

    def test_worker_refuses_to_start_without_a_durable_event(self):
        repo = self.root / "checkout"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "remote", "add", "origin", "https://github.com/team/one.git"], check=True)
        prompt = self.root / "prompt.md"
        prompt.write_text("Issue: #42\n")
        fake_engine = self.root / "engine"
        (fake_engine / "bin").mkdir(parents=True)
        shutil.copy(ENGINE / "bin" / "worker", fake_engine / "bin" / "worker")
        (fake_engine / "mac-autopilot").symlink_to(HERE, target_is_directory=True)
        (fake_engine / "bin" / "worker-remote.py").write_text('print("local")\n')
        marker = self.root / "backend-started"
        backend = fake_engine / "bin" / "luna"
        backend.write_text('#!/usr/bin/env bash\nprintf started > "$WORKER_BACKEND_MARKER"\nexit 0\n')
        backend.chmod(0o755)
        unusable_home = self.root / "not-a-directory"
        unusable_home.write_text("file")
        env = {**os.environ, "AGENT_HOME": str(unusable_home), "ZF_HOME": str(unusable_home),
               "WORKER_SCRATCH_ROOT": str(self.root / "scratch"), "WORKER_BACKEND": "luna",
               "WORKER_BACKEND_MARKER": str(marker), "WORKER_HEALTH_INTERVAL_SECONDS": "0.1"}
        result = subprocess.run(["bash", str(fake_engine / "bin" / "worker"), "issue-42", str(repo), str(prompt)],
                                env=env, capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertFalse(marker.exists())

    def test_worker_refuses_to_start_without_repository_identity(self):
        repo = self.root / "checkout"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        prompt = self.root / "prompt.md"
        prompt.write_text("Issue: #42\n")
        fake_engine = self.root / "engine"
        (fake_engine / "bin").mkdir(parents=True)
        shutil.copy(ENGINE / "bin" / "worker", fake_engine / "bin" / "worker")
        (fake_engine / "mac-autopilot").symlink_to(HERE, target_is_directory=True)
        (fake_engine / "bin" / "worker-remote.py").write_text('print("local")\n')
        marker = self.root / "backend-started"
        backend = fake_engine / "bin" / "luna"
        backend.write_text('#!/usr/bin/env bash\nd="$WORKER_SCRATCH_ROOT/luna/$1"\n'
                           'printf started > "$WORKER_BACKEND_MARKER"\n'
                           'printf "%s\\n" \'{"type":"thread.started","thread_id":"aaaaaaaa-0000-0000-0000-000000000001"}\' '
                           '\'{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10}}\' > "$d/events.jsonl"\n')
        backend.chmod(0o755)
        env = {**os.environ, "AGENT_HOME": str(self.home), "ZF_HOME": str(self.home),
               "WORKER_SCRATCH_ROOT": str(self.root / "scratch"), "WORKER_BACKEND": "luna",
               "WORKER_BACKEND_MARKER": str(marker), "WORKER_HEALTH_INTERVAL_SECONDS": "0.1"}
        result = subprocess.run(["bash", str(fake_engine / "bin" / "worker"), "issue-42", str(repo), str(prompt)],
                                env=env, capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertFalse(marker.exists())


if __name__ == "__main__":
    unittest.main()
