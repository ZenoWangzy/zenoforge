#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
python3 - "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" <<'PY'
import importlib.machinery
import importlib.util
import datetime
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch

script = Path(sys.argv[1]) / 'bin' / 'tput-watch'
sys.path.insert(0, str(script.parent))
import tput_watch_history

def load_watch(release_unit):
    with patch.dict(os.environ):
        if release_unit is None:
            os.environ.pop('ZF_RELEASE_UNIT', None)
        else:
            os.environ['ZF_RELEASE_UNIT'] = release_unit
        loader = importlib.machinery.SourceFileLoader('tput_watch', str(script))
        spec = importlib.util.spec_from_file_location('tput_watch', script, loader=loader)
        watch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(watch)
    return watch

custom = load_watch('other-batch')
custom_calls = []
deployed_sha = '0123456789abcdef0'

def custom_command(args, **kwargs):
    custom_calls.append(args)
    return subprocess.CompletedProcess(args, 0, stdout=f'[1000.5] deployed={deployed_sha}\n', stderr='')

custom.command = custom_command
product_shas = []
custom.product_commit_age = lambda sha: (product_shas.append(sha) or (2, 1))
assert custom.release_lag_alert([], 3602) == (
    f'release_lag:{deployed_sha}',
    'ALERT release_lag value=oldest_product=60m:commits=2:deployed=012345678 bound=>60m hint=check_release_batch_and_dispatch_latest_product_main',
)
assert product_shas == [deployed_sha]
assert custom_calls[0][custom_calls[0].index('-u') + 1] == 'other-batch'
assert custom.release_is_running([{'ActiveState': 'active', 'Id': 'other-batch.service'}])
assert custom.release_is_running([{'ActiveState': 'active', 'Id': 'release-loop-next.service'}])

missing = load_watch(None)
missing_calls = []
missing.command = lambda args, **kwargs: missing_calls.append(args)
assert missing.release_lag_alert([], 0) is None
assert missing_calls == []

def full_history_train_oracle(scratch):
    events = []
    sequence = 0
    for file_index, name in enumerate(('merge-events.log', 'queue.log')):
        path = scratch / 'prs' / name
        try:
            lines = path.read_text(errors='replace').splitlines()
            fallback_time = path.stat().st_mtime
        except OSError:
            continue
        for line_index, line in enumerate(lines):
            match = re.search(r'\bTRAIN\s+(RED|GREEN|LANDED)\s+(b\d+(?:-[A-Za-z0-9-]+)?)\b', line, re.IGNORECASE)
            if not match and name == 'queue.log':
                match = re.search(r'\b(red|green)\s+(b\d+(?:-[A-Za-z0-9-]+)?)\b', line, re.IGNORECASE)
            if not match:
                continue
            stamp = re.search(r'\[(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ?)\]', line)
            order = fallback_time
            if stamp:
                order = datetime.datetime.fromisoformat(stamp.group(1).replace('Z', '+00:00')).timestamp()
            status = 'RED' if match.group(1).upper() == 'RED' else 'GREEN'
            sequence += 1
            events.append((order, sequence + file_index * (len(lines) + 1) + line_index, match.group(2), status))
    latest = {}
    for order, sequence, train, status in events:
        current = latest.get(train)
        if current is None or (order, sequence) >= current[:2]:
            latest[train] = (order, sequence, status)
    ordered = sorted(((row[0], row[1], train, row[2]) for train, row in latest.items()), reverse=True)
    return [(train, status) for _, _, train, status in ordered[:4]]

def full_history_worker_oracle(scratch, units, queued):
    rounds = {}
    rounds_path = scratch / 'luna' / 'rounds.log'
    for line in rounds_path.read_text(errors='replace').splitlines():
        match = re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\s+(\S+)\s+\S+\s+rc=(-?\d+)', line.strip())
        if not match or int(match.group(2)) == 0:
            continue
        tickets = re.findall(r'(?<![A-Za-z0-9])(\d{3,})(?!\d)', match.group(1))
        if tickets:
            rounds[tickets[-1]] = rounds.get(tickets[-1], 0) + 1
    landed = set()
    for line in (scratch / 'prs' / 'merge-events.log').read_text(errors='replace').splitlines():
        match = re.search(r'\bTRAIN LANDED\b.*?\bprs=([^;]+)', line, re.IGNORECASE)
        if match:
            landed.update(re.findall(r'(?<![A-Za-z0-9])(\d{3,})(?!\d)', match.group(1)))
    active = set()
    for unit in units:
        match = re.fullmatch(r'luna-(.+)-\d+\.scope', unit.get('Id', ''))
        tickets = re.findall(r'(?<![A-Za-z0-9])(\d{3,})(?!\d)', match.group(1)) if match else []
        if unit.get('ActiveState') == 'active' and tickets:
            active.add(tickets[-1])
    expected = []
    for ticket in sorted(rounds, key=lambda value: (int(value), value)):
        if rounds[ticket] < 3:
            continue
        is_active = ticket in active
        queued_open = ticket in queued and ticket not in landed
        if is_active or queued_open:
            expected.append((
                f'worker_rounds:{ticket}',
                f'ALERT worker_rounds value=ticket={ticket}:failed_rounds={rounds[ticket]}:active_worker={str(is_active).lower()}:queued_open={str(queued_open).lower()} bound=>=3 hint=split_or_recut_ticket_before_another_round',
            ))
    return expected

def make_history_case(stale_rows):
    scratch = Path(os.environ['ZF_AGENT_TEST_ROOT']) / f'tput-watch-history-{stale_rows}'
    (scratch / 'prs').mkdir(parents=True, exist_ok=True)
    (scratch / 'luna').mkdir(parents=True, exist_ok=True)
    with (scratch / 'luna' / 'rounds.log').open('w') as rounds:
        for _ in range(stale_rows):
            rounds.write('2020-01-01T00:00:00Z stale-worker gpt-6-luna rc=1\n')
        rounds.write('2026-12-03T10:00:00Z go1-2488 gpt-6-luna rc=1\n')
        rounds.write('2026-12-03T10:01:00Z go2-2488 gpt-6-luna rc=75\n')
        rounds.write('2026-12-03T10:02:00Z go3-2488 gpt-6-luna rc=1\n')
        rounds.write('2026-12-03T10:03:00Z go1-2489 gpt-6-luna rc=1\n')
        rounds.write('2026-12-03T10:04:00Z go2-2489 gpt-6-luna rc=1\n')
        rounds.write('2026-12-03T10:05:00Z go3-2489 gpt-6-luna rc=1\n')
    with (scratch / 'prs' / 'queue.log').open('w') as queue_log:
        for index in range(stale_rows // 10):
            queue_log.write(f'[2020-01-01T00:00:00Z] TRAIN RED b{300000 + index}\n')
        queue_log.write('[2026-12-03T10:05:00Z] GREEN #2488\n')
        queue_log.write('[2026-12-03T10:06:00Z] GREEN #2489\n')
        queue_log.write('[2026-12-03T11:00:00Z] RED b1005\n')
    with (scratch / 'prs' / 'merge-events.log').open('w') as merge_log:
        for index in range(stale_rows // 10):
            merge_log.write(f'[2020-01-01T00:00:00Z] TRAIN GREEN b{400000 + index}\n')
        merge_log.write('[2026-12-03T09:00:00Z] TRAIN GREEN b1002\n')
        merge_log.write('[2026-12-03T09:30:00Z] TRAIN RED b1003\n')
        merge_log.write('[2026-12-03T10:00:00Z] TRAIN GREEN b1004\n')
        merge_log.write('[2026-12-03T08:30:00Z] TRAIN LANDED b0999 prs=2489;\n')
    (scratch / 'prs' / 'queue.txt').write_text('2488 pending\n2489 pending\n')
    (scratch / 'prs' / 'queue-runs.json').write_text(json.dumps([
        {'status': 'completed', 'conclusion': 'success', 'pull_requests': [{'number': 2488}]},
    ]))
    return scratch

def check_history_case(stale_rows):
    scratch = make_history_case(stale_rows)
    watch = load_watch(None)
    watch.SCRATCH = scratch
    history = tput_watch_history.History(scratch)
    raw, queued, green = watch.read_queue(history)
    assert raw == '2488 pending\n2489 pending\n'
    assert queued == {'2488', '2489'}
    assert green == {'2488', '2489'}
    assert watch.train_outcomes(history) == full_history_train_oracle(scratch) == [
        ('b1005', 'RED'), ('b1004', 'GREEN'), ('b1003', 'RED'), ('b1002', 'GREEN'),
    ]
    assert watch.train_red_alert(history) == (
        'train_red_rate:latest-four',
        'ALERT train_red_rate value=2/4:trains=b1005,b1004,b1003,b1002 bound=>=2/4 hint=bisect_recent_red_trains_before_dispatch',
    )
    watch.command = lambda args, **kwargs: subprocess.CompletedProcess(args, 0, stdout='', stderr='')
    assert watch.train_and_landed_prs(history) == (set(), {'2489'})
    units = [{'ActiveState': 'active', 'Id': 'luna-go3-2488-123.scope'}]
    assert watch.worker_round_alerts(units, history) == full_history_worker_oracle(scratch, units, queued) == [
        ('worker_rounds:2488', 'ALERT worker_rounds value=ticket=2488:failed_rounds=3:active_worker=true:queued_open=true bound=>=3 hint=split_or_recut_ticket_before_another_round'),
    ]
    assert history.bytes_read == {
        'queue.log': min((scratch / 'prs' / 'queue.log').stat().st_size, tput_watch_history.MAX_HISTORY_BYTES),
        'merge-events.log': min((scratch / 'prs' / 'merge-events.log').stat().st_size, tput_watch_history.MAX_HISTORY_BYTES),
        'rounds.log': min((scratch / 'luna' / 'rounds.log').stat().st_size, tput_watch_history.MAX_HISTORY_BYTES),
    }
    assert all(count <= tput_watch_history.MAX_HISTORY_BYTES for count in history.bytes_read.values())
    return history.bytes_read

small_history_reads = check_history_case(100000)
large_history_reads = check_history_case(200000)
assert small_history_reads == large_history_reads
print('tput-watch-release-unit.test.sh: pass')
PY
