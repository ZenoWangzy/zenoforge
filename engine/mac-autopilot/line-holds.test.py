import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

import line_holds


class LineHoldAlertTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        self.runtime = root / 'autopi'
        self.agent_home = root / 'agent-home'
        alerts = self.runtime / 'alerts'
        alerts.mkdir(parents=True)
        self.agent_home.mkdir()
        (self.runtime / 'config.json').write_text(
            json.dumps({'release_train': {'enabled': False}}), encoding='utf-8')
        self.events = alerts / 'events.md'
        self.history = ''.join(
            f'[2026-01-01T00:00:00Z] retained-event index={index:05d}\n'
            for index in range(20000))
        self.events.write_text(self.history, encoding='utf-8')

    def tearDown(self):
        self.temp.cleanup()

    def alert(self, at):
        line_holds.alert(str(self.runtime), str(self.agent_home), '', at)

    def hold_events(self):
        return [line for line in self.events.read_text(encoding='utf-8').splitlines()
                if 'LINE-HOLD-VIOLATION hold=release_train.enabled' in line]

    def test_alerts_once_per_utc_day_without_changing_event_history(self):
        self.alert(datetime(2026, 10, 19, 23, 59, tzinfo=timezone.utc))
        first = self.events.read_text(encoding='utf-8')
        self.assertTrue(first.startswith(self.history))
        self.assertEqual([
            '[2026-10-19T23:59:00Z] LINE-HOLD-VIOLATION hold=release_train.enabled '
            'owner=missing reason=missing problem=no-owner '
            'action=re-register-with-owner-and-expiry-or-release'
        ], self.hold_events())

        self.alert(datetime(2026, 10, 19, 23, 59, 30, tzinfo=timezone.utc))
        self.assertEqual(first, self.events.read_text(encoding='utf-8'))

        self.alert(datetime(2026, 10, 20, 0, 1, tzinfo=timezone.utc))
        self.assertTrue(self.events.read_text(encoding='utf-8').startswith(self.history))
        self.assertEqual([
            '[2026-10-19T23:59:00Z] LINE-HOLD-VIOLATION hold=release_train.enabled '
            'owner=missing reason=missing problem=no-owner '
            'action=re-register-with-owner-and-expiry-or-release',
            '[2026-10-20T00:01:00Z] LINE-HOLD-VIOLATION hold=release_train.enabled '
            'owner=missing reason=missing problem=no-owner '
            'action=re-register-with-owner-and-expiry-or-release'
        ], self.hold_events())

        state = json.loads((self.runtime / 'alerts' / 'line-holds-seen.json').read_text(encoding='utf-8'))
        self.assertEqual({'day': '2026-10-20', 'holds': ['release_train.enabled']}, state)

    def test_existing_today_alert_seeds_state_before_rollover(self):
        prior = (
            '[2026-10-19T08:00:00Z] LINE-HOLD-VIOLATION hold=release_train.enabled '
            'owner=missing reason=missing problem=no-owner '
            'action=re-register-with-owner-and-expiry-or-release')
        self.events.write_text(self.history + prior + '\n', encoding='utf-8')
        once = self.agent_home / 'supervisor-inbox.once'
        once.write_text(
            f'{int(datetime.now(timezone.utc).timestamp())}\tline-hold:release_train.enabled:2026-10-19\n',
            encoding='utf-8')

        self.alert(datetime(2026, 10, 19, 23, 59, tzinfo=timezone.utc))
        first = self.history + prior + '\n'
        self.assertEqual(first, self.events.read_text(encoding='utf-8'))
        self.assertEqual([prior], self.hold_events())
        state = json.loads((self.runtime / 'alerts' / 'line-holds-seen.json').read_text(encoding='utf-8'))
        self.assertEqual({'day': '2026-10-19', 'holds': ['release_train.enabled']}, state)

        self.alert(datetime(2026, 10, 19, 23, 59, 30, tzinfo=timezone.utc))
        self.assertEqual(first, self.events.read_text(encoding='utf-8'))

        self.alert(datetime(2026, 10, 20, 0, 1, tzinfo=timezone.utc))
        self.assertEqual([
            prior,
            '[2026-10-20T00:01:00Z] LINE-HOLD-VIOLATION hold=release_train.enabled '
            'owner=missing reason=missing problem=no-owner '
            'action=re-register-with-owner-and-expiry-or-release'
        ], self.hold_events())


if __name__ == '__main__':
    unittest.main()
