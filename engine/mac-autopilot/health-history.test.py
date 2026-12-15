import gzip
import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

import health_history
import harvest_health
import ledger_history
import node_health
import release_queue
import release_deps_health
import scheduler_cpu_health
import station_health


NOW = datetime(2026, 11, 24, tzinfo=timezone.utc)
HERE = Path(__file__).resolve().parent


def stamp(value):
    return value.strftime('%Y-%m-%dT%H:%M:%SZ')


def unit(number, end, admitted):
    rows = [{'stage': 'pending', 'at': stamp(end - timedelta(minutes=2))}]
    if admitted:
        rows.append({'stage': 'write-start', 'work_type': 'implement', 'at': stamp(end - timedelta(minutes=1))})
    else:
        rows.insert(0, {'stage': 'write-start', 'work_type': 'implement', 'at': stamp(end - timedelta(days=2))})
    rows.append({'stage': 'write-end', 'at': stamp(end)})
    return {'id': f'issue-{number}', 'stage': 'merged', 'history': rows}


class HealthHistoryTest(unittest.TestCase):
    def test_release_queue_keeps_waiting_count_without_repository_ancestry(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root) / 'agent'
            (home / 'state').mkdir(parents=True)
            live_sha = subprocess.run(
                ['git', '-C', str(HERE.parents[1]), 'rev-parse', 'HEAD'],
                text=True, capture_output=True, check=True).stdout.strip()
            (home / 'state' / 'live-sha.json').write_text(json.dumps({
                'sha': live_sha, 'at': stamp(NOW), 'source': 'test',
            }))
            state = {'state': 'awaiting-release', 'deploy_state': 'pending',
                     'state_changed_at': stamp(NOW),
                     'run': {'evidence': {'merged_pr': {'merge_sha': 'f' * 40}}}}

            summary = release_queue.summarize(
                [(301, state)], {301}, str(home), str(Path(root) / 'not-a-repository'), NOW)

            self.assertTrue(summary['available'])
            self.assertEqual(summary['waiting'], 1)
            self.assertIsNone(summary['merged_not_deployed']['count'])
            self.assertIsNone(summary['deployed_not_closed']['count'])
            self.assertEqual(release_queue.report_line(summary),
                             'release queue: waiting=1 oldest=0h merged-not-deployed=NO-DATA deployed-not-closed=NO-DATA')

    def test_release_queue_keeps_waiting_count_without_live_sha(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root) / 'agent'
            (home / 'state').mkdir(parents=True)
            state = {'state': 'awaiting-release', 'deploy_state': 'pending',
                     'state_changed_at': stamp(NOW),
                     'run': {'evidence': {'merged_pr': {'merge_sha': 'f' * 40}}}}

            summary = release_queue.summarize(
                [(302, state)], {302}, str(home), str(HERE.parents[1]), NOW)

            self.assertTrue(summary['available'])
            self.assertEqual(summary['waiting'], 1)
            self.assertIsNone(summary['merged_not_deployed']['count'])
            self.assertIsNone(summary['deployed_not_closed']['count'])
            self.assertEqual(release_queue.report_line(summary),
                             'release queue: waiting=1 oldest=0h merged-not-deployed=NO-DATA deployed-not-closed=NO-DATA')

    def test_release_queue_splits_tickets_using_real_git_ancestry(self):
        with tempfile.TemporaryDirectory() as root:
            repo = Path(root) / 'repo'
            repo.mkdir()

            def git(*args):
                return subprocess.run(
                    ['git', '-C', str(repo), *args], text=True,
                    capture_output=True, check=True).stdout.strip()

            git('init', '-q')
            git('config', 'user.name', 'Fixture')
            git('config', 'user.email', 'fixture@example.invalid')

            def commit(path, contents):
                target = repo / path
                target.write_text(contents)
                git('add', path)
                git('commit', '-q', '-m', path)
                return git('rev-parse', 'HEAD')

            deployed_sha = commit('base.txt', 'base\n')
            live_sha = commit('live.txt', 'live\n')
            merged_sha = commit('merged.txt', 'merged\n')
            home = Path(root) / 'agent'
            (home / 'state').mkdir(parents=True)
            (home / 'state' / 'live-sha.json').write_text(json.dumps({
                'sha': live_sha, 'at': stamp(NOW), 'source': 'test',
            }))
            states = [
                (303, {'state': 'awaiting-release', 'deploy_state': 'pending',
                       'state_changed_at': stamp(NOW - timedelta(hours=48)),
                       'run': {'evidence': {'merged_pr': {'merge_sha': deployed_sha}}}}),
                (304, {'state': 'awaiting-release', 'deploy_state': 'pending',
                       'state_changed_at': stamp(NOW - timedelta(hours=24)),
                       'run': {'evidence': {'merged_pr': {'merge_sha': merged_sha}}}}),
            ]

            summary = release_queue.summarize(states, {303, 304}, str(home), str(repo), NOW)

            self.assertTrue(summary['available'])
            self.assertEqual(summary['waiting'], 2)
            self.assertEqual(summary['merged_not_deployed']['count'], 1)
            self.assertEqual(summary['merged_not_deployed']['oldest_wait_hours'], 24.0)
            self.assertEqual(summary['deployed_not_closed']['count'], 1)
            self.assertEqual(summary['deployed_not_closed']['oldest_wait_hours'], 48.0)

    def test_station_replay_excludes_future_and_leaves_live_files_alone(self):
        with tempfile.TemporaryDirectory() as root:
            runtime, home = Path(root) / 'runtime', Path(root) / 'agent'
            runtime.mkdir()
            (home / 'logs').mkdir(parents=True)
            (home / 'state').mkdir()
            before = [unit(i, NOW - timedelta(minutes=2), i < 80) for i in range(165)]
            after = [unit(i + 165, NOW + timedelta(minutes=10), True) for i in range(103)]
            (runtime / 'units.json').write_text(json.dumps({'units': before + after}))
            (runtime / 'scheduler.log').write_text(
                f'[{stamp(NOW)}] dispatch type=review unit=issue-0\n'
                f'[{stamp(NOW + timedelta(seconds=1))}] dispatch type=review unit=issue-1\n')
            (runtime / 'station-health.json').write_text('live json')
            (runtime / 'station-health.txt').write_text('live text')
            result = subprocess.run([sys.executable, str(HERE / 'station_health.py'), '--runtime', str(runtime),
                                     '--agent-home', str(home), '--now', stamp(NOW), '--alert'],
                                    text=True, capture_output=True, check=True)
            doc = json.loads(result.stdout)
            self.assertEqual(doc['stations']['implement']['out_24h'], 165)
            self.assertEqual(doc['admission_gaps']['implement']['n'], 80)
            self.assertEqual(doc['stations']['implement']['last_out'], stamp(NOW - timedelta(minutes=2)))
            self.assertEqual(doc['admission_gaps']['review']['n'], 1)
            self.assertIsNone(doc['stations']['implement']['waiting'])
            self.assertIsNone(doc['stations']['implement']['status'])
            self.assertEqual((runtime / 'station-health.json').read_text(), 'live json')
            self.assertEqual((runtime / 'station-health.txt').read_text(), 'live text')
            self.assertFalse((runtime / 'alerts' / 'node-health.md').exists())
            self.assertFalse(list(runtime.glob('health-history/*.jsonl')))

    def test_missing_history_is_unknown_instead_of_zero(self):
        with tempfile.TemporaryDirectory() as root:
            runtime, home = Path(root) / 'runtime', Path(root) / 'agent'
            runtime.mkdir()
            (home / 'logs').mkdir(parents=True)
            (home / 'state').mkdir()
            (runtime / 'units.json').write_text('{"units":[]}')
            result = subprocess.run([sys.executable, str(HERE / 'station_health.py'), '--runtime', str(runtime),
                                     '--agent-home', str(home), '--now', stamp(NOW)],
                                    text=True, capture_output=True, check=True)
            doc = json.loads(result.stdout)
            self.assertTrue(all(row['out_24h'] is None for row in doc['stations'].values()))
            self.assertTrue(all(row['n'] is None for row in doc['admission_gaps'].values()))

    def test_release_future_cannot_replace_earlier_output(self):
        with tempfile.TemporaryDirectory() as root:
            runtime, home = Path(root) / 'runtime', Path(root) / 'agent'
            (runtime / 'alerts').mkdir(parents=True)
            (home / 'logs').mkdir(parents=True)
            (runtime / 'alerts' / 'events.md').write_text(
                f'[{stamp(NOW - timedelta(minutes=1))}] release-retained: deployed=abcdef1 tracker=#none held=[]\n'
                f'[{stamp(NOW + timedelta(seconds=1))}] release-closer: deployed=abcdef1 closed=[1, 2]\n')
            detail = []
            with patch.object(station_health, 'production_deployments', return_value=[]):
                events = station_health.outs([], str(runtime), str(home), NOW, [], detail)
            self.assertEqual(events['release'], [(NOW - timedelta(minutes=1), 1)])
            self.assertEqual(detail[0]['source'], 'release-retained')

    def test_release_queues_use_open_census_and_production_ancestry(self):
        with tempfile.TemporaryDirectory() as root:
            runtime, home = Path(root) / 'runtime', Path(root) / 'agent'
            runtime.mkdir()
            (home / 'state').mkdir(parents=True)
            deployed_sha = subprocess.run(
                ['git', '-C', str(HERE.parents[1]), 'rev-parse', 'HEAD'],
                text=True, capture_output=True, check=True).stdout.strip()

            def write_state(number, changed_at, merge_sha):
                state = {'state': 'awaiting-release', 'deploy_state': 'pending',
                         'state_changed_at': stamp(changed_at),
                         'run': {'evidence': {'merged_pr': {'merge_sha': merge_sha}}}}
                (home / 'state' / f'{number}.json').write_text(json.dumps(state))

            write_state(201, NOW - timedelta(days=3), 'f' * 40)
            write_state(202, NOW - timedelta(days=2), 'e' * 40)
            write_state(203, NOW - timedelta(days=1), deployed_sha)
            (runtime / 'awaiting-release-census.json').write_text(json.dumps({
                'schema': 1, 'created_at': NOW.timestamp(), 'complete': True,
                'issues': [{'number': 202, 'state': 'OPEN'}, {'number': 203, 'state': 'OPEN'}],
            }))
            (home / 'state' / 'live-sha.json').write_text(json.dumps({
                'sha': deployed_sha, 'at': stamp(NOW), 'source': 'test',
            }))

            class Clock(datetime):
                @classmethod
                def now(cls, tz=None):
                    return NOW.astimezone(tz) if tz else NOW.replace(tzinfo=None)

            argv = ['station_health.py', '--runtime', str(runtime), '--agent-home', str(home)]
            with patch.object(station_health, 'datetime', Clock), patch.object(sys, 'argv', argv), \
                    patch.object(station_health, 'production_deployments', return_value=[]):
                station_health.main()

            sample = json.loads((runtime / 'station-health.json').read_text())
            self.assertEqual(sample['stations']['release']['waiting'], 2)
            queues = sample['release_queue']
            self.assertEqual(queues['waiting'], 2)
            self.assertEqual(queues['merged_not_deployed'], {'count': 1, 'oldest_wait_hours': 48.0})
            self.assertEqual(queues['deployed_not_closed'], {'count': 1, 'oldest_wait_hours': 24.0})

    def test_node_release_report_keeps_queue_visible_when_batch_wait_is_zero(self):
        with tempfile.TemporaryDirectory() as root:
            runtime, home = Path(root) / 'runtime', Path(root) / 'agent'
            runtime.mkdir()
            (home / 'state').mkdir(parents=True)
            deployed_sha = subprocess.run(
                ['git', '-C', str(HERE.parents[1]), 'rev-parse', 'HEAD'],
                text=True, capture_output=True, check=True).stdout.strip()
            (runtime / 'awaiting-release-census.json').write_text(json.dumps({
                'schema': 1, 'created_at': NOW.timestamp(), 'complete': True,
                'issues': [{'number': 204, 'state': 'OPEN'}],
            }))
            (home / 'state' / 'live-sha.json').write_text(json.dumps({
                'sha': deployed_sha, 'at': stamp(NOW), 'source': 'test',
            }))
            (home / 'state' / '204.json').write_text(json.dumps({
                'state': 'awaiting-release', 'deploy_state': 'pending',
                'state_changed_at': stamp(NOW - timedelta(days=3)),
                'run': {'evidence': {'merged_pr': {'merge_sha': 'f' * 40}}},
            }))

            summary = release_queue.read_summary(str(runtime), str(home), NOW)
            report = release_queue.report_line(summary)
            self.assertEqual(summary['waiting'], 1)
            self.assertEqual(summary['oldest_wait_hours'], 72.0)
            self.assertEqual(report, 'release queue: waiting=1 oldest=72h merged-not-deployed=1/72h deployed-not-closed=0/none')

    def test_archived_scheduler_lines_include_retained_logs_and_exclude_future(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / 'scheduler.log'
            old = f'[{stamp(NOW - timedelta(days=29))}] old\n'
            recent = f'[{stamp(NOW)}] recent\n'
            future = f'[{stamp(NOW + timedelta(seconds=1))}] future\n'
            with gzip.open(str(path) + '.20261101T000000000000000.gz', 'wt') as out:
                out.write(old)
            Path(str(path) + '.1').write_text(recent)
            path.write_text(future)
            rows, future_count = ledger_history.scheduler_log_lines(str(path), NOW, history=True, strict=True)
            self.assertEqual(rows, [old, recent])
            self.assertEqual(future_count, 1)

    def test_node_scheduler_metrics_use_rotation_and_keep_missing_data_unknown(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / 'scheduler.log'
            before_window = stamp(NOW - timedelta(hours=6))
            previous = stamp(NOW - timedelta(minutes=2))
            current = stamp(NOW - timedelta(minutes=1))
            future = stamp(NOW + timedelta(seconds=1))
            Path(str(path) + '.1').write_text(
                f'[{before_window}] harvest-station done\n'
                f'[{previous}] harvest-station done secs=1 phases=rotated:1s/0gh/cpu=1.000s\n'
                f'[{before_window}] release-deps done\n[{previous}] release-deps done\n')
            path.write_text(
                f'[{current}] harvest-station done secs=1 phases=active:1s/0gh/cpu=2.000s\n'
                f'[{future}] harvest-station done\n'
                f'[{current}] release-deps done\n[{future}] release-deps done\n')

            lines, future_count = ledger_history.scheduler_health_log_lines(str(path), NOW)
            self.assertEqual(future_count, 2)
            samples = {}
            since = NOW - timedelta(hours=5)
            harvest = harvest_health.metrics(lines, since, NOW, node_health.ts, node_health.pct, samples)
            release_deps = release_deps_health.metrics(lines, since, NOW, node_health.ts, node_health.pct, samples)
            self.assertEqual(harvest, {harvest_health.ID: 60.0})
            self.assertEqual(release_deps, {release_deps_health.ID: 60.0})
            self.assertEqual(samples, {harvest_health.ID: 1, release_deps_health.ID: 1})
            cpu = scheduler_cpu_health.collect(lines, root, NOW, current=False)
            self.assertEqual(cpu['top_phases'], [
                {'name': 'active', 'cpu_seconds': 2.0},
                {'name': 'rotated', 'cpu_seconds': 1.0},
            ])

            missing, _ = ledger_history.scheduler_health_log_lines(str(Path(root) / 'missing.log'), NOW)
            self.assertIsNone(missing)
            no_data = {
                **harvest_health.metrics(missing, since, NOW, node_health.ts, node_health.pct),
                **release_deps_health.metrics(missing, since, NOW, node_health.ts, node_health.pct),
            }
            for metric_id, value in no_data.items():
                self.assertIsNone(value)
                self.assertEqual(node_health.score({metric_id: value}, {metric_id: node_health.CRITERIA[metric_id]})[0][-1], 'NO-DATA')

    def test_monthly_samples_round_trip_without_backfilling_missing_samples(self):
        with tempfile.TemporaryDirectory() as root:
            node = {'generated_at': stamp(NOW), 'metrics': [{'id': 'host.cpu', 'value': 23}]}
            station = {'at': stamp(NOW), 'stations': {'implement': {'waiting': 4}}}
            health_history.append(root, 'node', NOW, node)
            health_history.append(root, 'station', NOW, station)
            health_history.append(root, 'station', NOW + timedelta(seconds=1), station | {'at': stamp(NOW + timedelta(seconds=1))})
            self.assertEqual(health_history.at(root, 'node', NOW), node)
            self.assertEqual(health_history.at(root, 'station', NOW), station)
            self.assertIsNone(health_history.at(root, 'station', NOW - timedelta(seconds=1)))
            rows = [json.loads(line) for line in (Path(root) / 'health-history' / 'station-2026-11.jsonl').read_text().splitlines()]
            self.assertEqual([row['source'] for row in rows], ['station_health.py', 'station_health.py'])
            self.assertEqual([row['sample'] for row in rows], [station, station | {'at': stamp(NOW + timedelta(seconds=1))}])

    def test_history_keeps_current_and_two_prior_utc_months(self):
        with tempfile.TemporaryDirectory() as root:
            samples = {'node': {}, 'station': {}}
            for month in (8, 9, 10):
                when = datetime(2026, month, 15, tzinfo=timezone.utc)
                samples['node'][month] = {'generated_at': stamp(when), 'metrics': [{'id': 'host.cpu', 'value': month}]}
                samples['station'][month] = {'at': stamp(when), 'stations': {'implement': {'waiting': month}}}
                health_history.append(root, 'node', when, samples['node'][month])
                health_history.append(root, 'station', when, samples['station'][month])

            current = datetime(2026, 12, 1, 12, tzinfo=timezone(timedelta(hours=13)))
            current_utc = current.astimezone(timezone.utc)
            samples['node'][11] = {'generated_at': stamp(current_utc), 'metrics': [{'id': 'host.cpu', 'value': 11}]}
            samples['station'][11] = {'at': stamp(current_utc), 'stations': {'implement': {'waiting': 11}}}
            health_history.append(root, 'node', current, samples['node'][11])
            health_history.append(root, 'station', current, samples['station'][11])

            history = Path(root) / 'health-history'
            self.assertEqual(sorted(path.name for path in history.glob('*.jsonl')),
                             ['node-2026-09.jsonl', 'node-2026-10.jsonl', 'node-2026-11.jsonl',
                              'station-2026-09.jsonl', 'station-2026-10.jsonl', 'station-2026-11.jsonl'])
            for kind in ('node', 'station'):
                self.assertIsNone(health_history.at(root, kind, datetime(2026, 8, 15, tzinfo=timezone.utc)))
                for month in (9, 10, 11):
                    when = current_utc if month == 11 else datetime(2026, month, 15, tzinfo=timezone.utc)
                    self.assertEqual(health_history.at(root, kind, when), samples[kind][month])

    def test_live_station_sample_is_recorded_and_replayed(self):
        with tempfile.TemporaryDirectory() as root:
            runtime, home = Path(root) / 'runtime', Path(root) / 'agent'
            runtime.mkdir()
            (home / 'logs').mkdir(parents=True)
            (home / 'state').mkdir()
            (runtime / 'units.json').write_text('{"units":[]}')

            class Clock(datetime):
                @classmethod
                def now(cls, tz=None):
                    return NOW.astimezone(tz) if tz else NOW.replace(tzinfo=None)

            argv = ['station_health.py', '--runtime', str(runtime), '--agent-home', str(home)]
            with patch.object(station_health, 'datetime', Clock), patch.object(sys, 'argv', argv), \
                    patch.object(station_health, 'production_deployments', return_value=[]):
                station_health.main()
            sample = json.loads((runtime / 'station-health.json').read_text())
            self.assertEqual(health_history.at(runtime, 'station', NOW), sample)
            result = subprocess.run([sys.executable, str(HERE / 'station_health.py'), '--runtime', str(runtime),
                                     '--agent-home', str(home), '--now', stamp(NOW)],
                                    text=True, capture_output=True, check=True)
            self.assertEqual(json.loads(result.stdout), sample)
            self.assertEqual(len((runtime / 'health-history' / 'station-2026-11.jsonl').read_text().splitlines()), 1)

    def test_node_replay_returns_recorded_sample_or_unknown_values(self):
        with tempfile.TemporaryDirectory() as root:
            runtime = Path(root)
            sample = {'generated_at': stamp(NOW), 'metrics': [{'id': 'host.cpu', 'value': 23}]}
            health_history.append(root, 'node', NOW, sample)
            output = runtime / 'replay.json'
            cmd = [sys.executable, str(HERE / 'node_health.py'), '--runtime', root, '--json', str(output), '--now']
            recorded = subprocess.run(cmd + [stamp(NOW)], text=True, capture_output=True, check=True)
            self.assertIn("host.cpu", recorded.stdout)
            self.assertIn("23", recorded.stdout)
            self.assertEqual(json.loads(output.read_text()), sample)
            subprocess.run(cmd + [stamp(NOW + timedelta(seconds=1))], text=True, capture_output=True, check=True)
            missing = json.loads(output.read_text())
            self.assertTrue(missing['metrics'])
            self.assertTrue(all(row['value'] is None and row['status'] == 'NO-DATA' for row in missing['metrics']))
            self.assertEqual(len((runtime / 'health-history' / 'node-2026-11.jsonl').read_text().splitlines()), 1)

    def test_historical_node_does_not_overwrite_live_sample(self):
        with tempfile.TemporaryDirectory() as root:
            runtime = Path(root)
            live = runtime / 'node-health.json'
            live.write_text('live node')
            result = subprocess.run([sys.executable, str(HERE / 'node_health.py'), '--runtime', root,
                                     '--now', stamp(NOW), '--json', str(live)], text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(live.read_text(), 'live node')
            self.assertFalse(list(runtime.glob('health-history/*.jsonl')))

    def test_quota_wrapper_replays_saved_data_without_recalculating_or_overwriting_live(self):
        with tempfile.TemporaryDirectory() as root:
            runtime = Path(root)
            live, output = runtime / 'node-health.json', runtime / 'replay.json'
            live.write_text('live node')
            sample = {'generated_at': stamp(NOW), 'window_hours': 5,
                      'metrics': [{'id': 'host.cpu', 'value': 23}],
                      'quota_spend': {'rows': [{'source': 'recorded', 'raw_tokens': 42}], 'unavailable': []}}
            health_history.append(root, 'node', NOW, sample)
            cmd = [sys.executable, str(HERE / 'quota_spend.py'), '--runtime', root, '--now', stamp(NOW), '--json']
            subprocess.run(cmd + [str(output)], text=True, capture_output=True, check=True)
            self.assertEqual(json.loads(output.read_text()), sample)
            result = subprocess.run(cmd + [str(live)], text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(live.read_text(), 'live node')
            missing = subprocess.run([sys.executable, str(HERE / 'quota_spend.py'), '--runtime', root,
                                      '--now', stamp(NOW + timedelta(seconds=1)), '--json', str(output)],
                                     text=True, capture_output=True, check=True)
            self.assertIn('NO-DATA', missing.stdout)
            self.assertNotIn('quota_spend', json.loads(output.read_text()))
            self.assertEqual(len((runtime / 'health-history' / 'node-2026-11.jsonl').read_text().splitlines()), 1)


if __name__ == '__main__':
    unittest.main()
