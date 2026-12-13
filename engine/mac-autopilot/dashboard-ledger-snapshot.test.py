import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))

import dashboard_targets
import dashboard_views
import roi_rollup


class DashboardLedgerSnapshotTest(unittest.TestCase):
    def _worker_cache_fixture(self, root):
        runtime = root / "runtime"
        runtime.mkdir()
        agent_home = root / "agent"
        agent_home.mkdir()
        factory_home = root / "factory"
        factory_home.mkdir()
        luna_root = root / "luna"
        run_dir = luna_root / "run-1"
        run_dir.mkdir(parents=True)
        for filename in ("backend", "events.jsonl", "stderr.log", "stdout.log"):
            (run_dir / filename).write_text("before\n")
        output = runtime / "dashboard.data.js"
        output.write_text("published")
        config = root / "factories.json"
        config.write_text(json.dumps({"schema_version": 1, "factories": []}))
        marker = runtime / ".dashboard-views-inputs.json"
        environment = {
            "AGENT_HOME": str(agent_home),
            "HOME": str(root / "home"),
            "MAC_AUTOPILOT_ROOT": str(root),
            "MAC_AUTOPILOT_RUNTIME_DIR": str(runtime),
            "MAC_AUTOPILOT_SUPERVISOR_DIR": str(root),
            "ZF_FACTORY_CONFIG_FILE": str(config),
            "ZF_FACTORY_HOME": str(factory_home),
            "ZF_FACTORY_NAME": "default",
            "ZF_FACTORY_REPO": "",
            "ZF_FACTORY_TARGET_REPOSITORY": "",
            "ZF_HOST_ID": "",
            "ZF_LUNA_DIR": str(luna_root),
            "ZF_REPO": "",
        }
        return run_dir, output, marker, environment

    def test_events_change_invalidates_worker_cache(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            run_dir, output, marker, environment = self._worker_cache_fixture(root)

            with patch.dict(os.environ, environment, clear=True):
                fingerprint, _, _ = dashboard_views.dashboard_input_snapshot(
                    str(root / "scheduler.sh"), "scheduler-sha", str(marker)
                )
                cache_state = {"fingerprint": fingerprint, "rendered_at": 1000}
                self.assertTrue(dashboard_views.cached_dashboard_inputs(
                    cache_state, fingerprint, str(output), 1001
                ))

                (run_dir / "events.jsonl").write_text('{"after":2}\n')
                changed, _, _ = dashboard_views.dashboard_input_snapshot(
                    str(root / "scheduler.sh"), "scheduler-sha", str(marker)
                )

                self.assertFalse(dashboard_views.cached_dashboard_inputs(
                    cache_state, changed, str(output), 1001
                ))

    def test_backend_and_worker_logs_invalidate_worker_cache(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            run_dir, output, marker, environment = self._worker_cache_fixture(root)

            with patch.dict(os.environ, environment, clear=True):
                for filename in ("backend", "stderr.log", "stdout.log"):
                    with self.subTest(filename=filename):
                        fingerprint, _, _ = dashboard_views.dashboard_input_snapshot(
                            str(root / "scheduler.sh"), "scheduler-sha", str(marker)
                        )
                        cache_state = {"fingerprint": fingerprint, "rendered_at": 1000}
                        (run_dir / filename).write_text("after\n")
                        changed, _, _ = dashboard_views.dashboard_input_snapshot(
                            str(root / "scheduler.sh"), "scheduler-sha", str(marker)
                        )

                        self.assertFalse(dashboard_views.cached_dashboard_inputs(
                            cache_state, changed, str(output), 1001
                        ))

    def test_pid_liveness_invalidates_worker_cache(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            run_dir, output, marker, environment = self._worker_cache_fixture(root)
            process = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
            pid_file = run_dir / "wrapper.pid"
            pid_file.write_text(f"{process.pid}\n")

            try:
                with patch.dict(os.environ, environment, clear=True):
                    fingerprint, _, _ = dashboard_views.dashboard_input_snapshot(
                        str(root / "scheduler.sh"), "scheduler-sha", str(marker)
                    )
                    cache_state = {"fingerprint": fingerprint, "rendered_at": 1000}
                    process.terminate()
                    process.wait(timeout=5)
                    changed, _, _ = dashboard_views.dashboard_input_snapshot(
                        str(root / "scheduler.sh"), "scheduler-sha", str(marker)
                    )

                    self.assertFalse(dashboard_views.cached_dashboard_inputs(
                        cache_state, changed, str(output), 1001
                    ))
            finally:
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=5)

    def test_fingerprint_tracks_configured_target_runtime(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            current_runtime = root / "current" / "runtime"
            current_runtime.mkdir(parents=True)
            target_root = root / "target"
            target_runtime = target_root / "checkout" / ".scratch-supervisor" / "autopi"
            target_runtime.mkdir(parents=True)
            current_checkout = root / "current-checkout"
            current_checkout.mkdir()
            subprocess.run(["git", "init", "-q", str(current_checkout)], check=True)
            subprocess.run([
                "git", "-C", str(current_checkout), "remote", "add", "origin",
                "https://github.com/team/current",
            ], check=True)
            config = root / "factories.json"
            config.write_text(json.dumps({
                "schema_version": 1,
                "factories": [{
                    "name": "target", "target_repository": "team/target",
                    "state_root": str(target_root), "control_record": str(target_root / "PAUSE"),
                }],
            }))
            environment = {
                "MAC_AUTOPILOT_RUNTIME_DIR": str(current_runtime),
                "MAC_AUTOPILOT_SUPERVISOR_DIR": str(root / "current"),
                "MAC_AUTOPILOT_ROOT": str(current_checkout),
                "ZF_FACTORY_CONFIG_FILE": str(config),
                "ZF_HOST_ID": "",
                "ZF_REPO": "team/current",
                "ZF_FACTORY_NAME": "current",
                "ZF_FACTORY_HOME": str(root / "current"),
                "ZF_FACTORY_REPO": "team/current",
            }
            with patch.dict(os.environ, environment):
                before = dashboard_views.dashboard_input_fingerprint(str(root / "scheduler.sh"), "scheduler-sha")
                os.environ["ZF_FACTORY_NAME"] = "renamed"
                renamed = dashboard_views.dashboard_input_fingerprint(str(root / "scheduler.sh"), "scheduler-sha")
                os.environ["ZF_FACTORY_NAME"] = "current"
                subprocess.run([
                    "git", "-C", str(current_checkout), "remote", "set-url", "origin",
                    "https://github.com/team/renamed",
                ], check=True)
                origin_changed = dashboard_views.dashboard_input_fingerprint(
                    str(root / "scheduler.sh"), "scheduler-sha"
                )
                (target_runtime / "units.json").write_text('{"units":[{"id":"one"}]}')
                after = dashboard_views.dashboard_input_fingerprint(str(root / "scheduler.sh"), "scheduler-sha")

        self.assertNotEqual(before, renamed)
        self.assertNotEqual(before, origin_changed)
        self.assertNotEqual(origin_changed, after)

    def test_fingerprint_tracks_origin_resolved_target_runtimes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            current_runtime = root / "current" / "runtime"
            current_runtime.mkdir(parents=True)
            current_checkout = root / "current-checkout"
            current_checkout.mkdir()
            subprocess.run(["git", "init", "-q", str(current_checkout)], check=True)
            subprocess.run([
                "git", "-C", str(current_checkout), "remote", "add", "origin",
                "https://github.com/team/current",
            ], check=True)
            factory_home = root / "factory"
            factory_checkout = factory_home / "checkout"
            factory_checkout.mkdir(parents=True)
            subprocess.run(["git", "init", "-q", str(factory_checkout)], check=True)
            subprocess.run([
                "git", "-C", str(factory_checkout), "remote", "add", "origin",
                "https://github.com/team/factory",
            ], check=True)
            archive_checkout = root / "archive-checkout"
            archive_checkout.mkdir()
            subprocess.run(["git", "init", "-q", str(archive_checkout)], check=True)
            archive_origin = archive_checkout / "archive-origin.ini"
            archive_origin.write_text('[remote "origin"]\n url = https://github.com/team/archive\n')
            subprocess.run([
                "git", "-C", str(archive_checkout), "config", "--local", "include.path",
                "../archive-origin.ini",
            ], check=True)
            late_checkout = root / "late-checkout"
            late_checkout.mkdir()
            luna_checkout = root / "luna-checkout"
            luna_checkout.mkdir()
            subprocess.run(["git", "init", "-q", str(luna_checkout)], check=True)
            subprocess.run([
                "git", "-C", str(luna_checkout), "remote", "add", "origin",
                "https://github.com/team/factory",
            ], check=True)
            luna_root = root / "custom-luna"
            luna_run = luna_root / "run-1"
            luna_run.mkdir(parents=True)
            (luna_run / "cwd").write_text(f"{luna_checkout}\n")
            (luna_run / "wrapper.pid").write_text(f"{os.getpid()}\n")
            factory_runtime = factory_checkout / ".scratch-supervisor" / "autopi"
            factory_runtime.mkdir(parents=True)
            (current_runtime / "units-archive.json").write_text(json.dumps({
                "units": [
                    {"id": "archived", "workdir": str(archive_checkout)},
                    {"id": "late", "workdir": str(late_checkout)},
                ],
            }))
            current_input = current_runtime / "merge-wait-last-good.json"
            factory_input = factory_runtime / "delivery-rows-last-good.json"
            current_input.write_text("current")
            factory_input.write_text("factory")
            config = root / "factories.json"
            config.write_text(json.dumps({"schema_version": 1, "factories": []}))
            environment = {
                "AGENT_HOME": str(root / "agent"),
                "MAC_AUTOPILOT_RUNTIME_DIR": str(current_runtime),
                "MAC_AUTOPILOT_SUPERVISOR_DIR": str(root / "current"),
                "MAC_AUTOPILOT_ROOT": str(current_checkout),
                "ZF_FACTORY_CONFIG_FILE": str(config),
                "ZF_HOST_ID": "",
                "ZF_FACTORY_HOME": str(factory_home),
                "ZF_FACTORY_NAME": "current",
                "ZF_FACTORY_TARGET_REPOSITORY": "",
                "ZF_FACTORY_REPO": "",
                "ZF_REPO": "",
                "ZF_LUNA_DIR": str(luna_root),
            }
            marker = str(current_runtime / ".dashboard-views-inputs.json")
            def fingerprint():
                return dashboard_views.dashboard_input_snapshot(
                    str(root / "scheduler.sh"), "scheduler-sha", marker
                )
            with patch.dict(os.environ, environment, clear=True):
                before, archive_inputs, _ = fingerprint()
                dashboard_views.remember_dashboard_inputs(marker, before, archive_inputs)
                current_input.write_text("current changed")
                after_current, _, _ = fingerprint()
                factory_input.write_text("factory changed")
                after_factory, _, _ = fingerprint()
                archive_origin.write_text('[remote "origin"]\n url = https://github.com/team/renamed-archive\n')
                after_archive, _, _ = fingerprint()
                subprocess.run([
                    "git", "-C", str(luna_checkout), "remote", "set-url", "origin",
                    "https://github.com/team/current",
                ], check=True)
                after_luna, _, _ = fingerprint()
                subprocess.run(["git", "init", "-q", str(late_checkout)], check=True)
                subprocess.run([
                    "git", "-C", str(late_checkout), "remote", "add", "origin",
                    "https://github.com/team/late",
                ], check=True)
                after_late, _, _ = fingerprint()
                new_luna_run = luna_root / "run-2"
                new_luna_run.mkdir()
                after_new_luna, _, _ = fingerprint()
                new_luna_run.rmdir()
                after_removed_luna, _, _ = fingerprint()

        self.assertNotEqual(before, after_current)
        self.assertNotEqual(after_current, after_factory)
        self.assertNotEqual(after_factory, after_archive)
        self.assertNotEqual(after_archive, after_luna)
        self.assertNotEqual(after_luna, after_late)
        self.assertNotEqual(after_late, after_new_luna)
        self.assertNotEqual(after_new_luna, after_removed_luna)

    def test_final_stage_map_uses_supplied_unit_snapshot(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            runtime = home / "checkout" / ".scratch-supervisor" / "autopi"
            runtime.mkdir(parents=True)
            (runtime / "units.json").write_text(json.dumps({"units": [{"issue": 21, "stage": "ready-to-merge"}]}))
            (runtime / "units-archive.json").write_text(json.dumps({"units": []}))

            stages = roi_rollup._unit_final_stages(
                str(home), units=[{"issue": 21, "stage": "closed"}]
            )

        self.assertEqual(stages, {21: "closed"})

    def test_ticket_report_uses_supplied_unit_snapshot(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            runtime = home / "checkout" / ".scratch-supervisor" / "autopi"
            metrics = home / "metrics"
            runtime.mkdir(parents=True)
            metrics.mkdir()
            (runtime / "units.json").write_text(json.dumps({"units": [{"issue": 21, "stage": "implement"}]}))
            (runtime / "units-archive.json").write_text(json.dumps({"units": []}))
            event = {
                "record_type": "event", "schema_version": 1, "event_type": "unit-end",
                "event_id": "fixture-1", "host": "fixture", "ts": "2026-10-30T12:00:00Z",
                "repo": "example/fixture", "unit": {"key": "issue-21", "stage": "implement"},
                "tickets": [21], "models": [],
            }
            (metrics / "units-2026-10.jsonl").write_text(json.dumps(event) + "\n")

            with patch.dict(os.environ, {"ZF_REPO": "example/fixture"}), patch.object(roi_rollup, "_issue_created", return_value={}):
                report = roi_rollup.tickets_report(
                    str(home), days=1, repo="example/fixture", repo_root=str(home),
                    now=datetime(2026, 10, 31, tzinfo=timezone.utc),
                    units=[{"issue": 21, "stage": "closed"}],
                )

        self.assertEqual(report["tickets"][0]["outcome"], "closed-unmerged")

    def test_target_section_uses_supplied_current_unit_snapshot(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            runtime = root / "runtime"
            runtime.mkdir()
            config = root / "factories.json"
            config.write_text(json.dumps({"schema_version": 1, "factories": []}))
            units = [{"id": "issue-21", "title": "snapshot title", "repo": "example/fixture"}]

            sections, _, _ = dashboard_targets.load_target_sections(
                str(config), None, "example/fixture", "fixture", "example/fixture",
                str(runtime), str(root / "PAUSE"), now=1790000000,
                current_units=units,
            )

        self.assertEqual(sections[0]["units"], units)


if __name__ == "__main__":
    unittest.main()
