import json
import os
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
    def test_fingerprint_tracks_configured_target_runtime(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            current_runtime = root / "current" / "runtime"
            current_runtime.mkdir(parents=True)
            target_root = root / "target"
            target_runtime = target_root / "checkout" / ".scratch-supervisor" / "autopi"
            target_runtime.mkdir(parents=True)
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
                (target_runtime / "units.json").write_text('{"units":[{"id":"one"}]}')
                after = dashboard_views.dashboard_input_fingerprint(str(root / "scheduler.sh"), "scheduler-sha")

        self.assertNotEqual(before, renamed)
        self.assertNotEqual(renamed, after)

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
