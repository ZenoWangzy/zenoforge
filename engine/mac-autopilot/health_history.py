import json
import os
from datetime import datetime, timezone
from pathlib import Path


SOURCES = {'node': 'node_health.py', 'station': 'station_health.py'}


def append(runtime, kind, at, sample):
    when = at.astimezone(timezone.utc)
    directory = Path(runtime) / 'health-history'
    directory.mkdir(parents=True, exist_ok=True)
    row = {'at': when.strftime('%Y-%m-%dT%H:%M:%SZ'), 'source': SOURCES[kind], 'sample': sample}
    data = (json.dumps(row, ensure_ascii=False, separators=(',', ':')) + '\n').encode('utf-8')
    fd = os.open(directory / f'{kind}-{when:%Y-%m}.jsonl', os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    try:
        if os.write(fd, data) != len(data):
            raise OSError('incomplete health history write')
    finally:
        os.close(fd)
    current_month = when.year * 12 + when.month
    for shard in directory.glob(f'{kind}-????-??.jsonl'):
        try:
            month = datetime.strptime(shard.name, f'{kind}-%Y-%m.jsonl')
        except ValueError:
            continue
        if month.year * 12 + month.month < current_month - 2:
            shard.unlink()


def at(runtime, kind, when):
    timestamp = when.astimezone(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    path = Path(runtime) / 'health-history' / f'{kind}-{timestamp[:7]}.jsonl'
    sample = None
    try:
        with path.open(encoding='utf-8') as source:
            for line in source:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict) and row.get('at') == timestamp and row.get('source') == SOURCES[kind]:
                    sample = row.get('sample')
    except FileNotFoundError:
        pass
    return sample


def replay_node(args, now, criteria):
    if args.json and os.path.realpath(args.json) == os.path.realpath(os.path.join(args.runtime, 'node-health.json')):
        raise SystemExit('historical replay cannot overwrite node-health.json')
    sample = at(args.runtime, 'node', now)
    recorded = sample is not None
    if not recorded:
        timestamp = now.strftime('%Y-%m-%dT%H:%M:%SZ')
        sample = {'generated': timestamp, 'generated_at': timestamp, 'source_commit': None,
                  'metrics': [{'id': mid, 'node': spec[0], 'value': None, 'status': 'NO-DATA'}
                              for mid, spec in criteria.items()]}
    print(f"node health {sample['generated_at']} " + ('recorded sample' if recorded else 'NO-DATA'))
    for metric in sample.get('metrics', []):
        value = metric.get('value')
        shown = '-' if value is None else f'{value:.0f}' if isinstance(value, (int, float)) else str(value)
        print(f"  {metric.get('node', ''):<12} {metric.get('id', ''):<48} {shown:>7}  {metric.get('status', 'NO-DATA')}")
    if args.json:
        with open(args.json, 'w', encoding='utf-8') as out:
            json.dump(sample, out, ensure_ascii=False)
