#!/usr/bin/env python3
import fcntl
import json
import math
import os
from pathlib import Path
import sys
import time
import uuid


def number(obj, key):
    value = obj[key]
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError(key)
    return value


def main():
    mode, filename = sys.argv[1:3]
    sample_file = Path(filename)
    state_path = sample_file.parent / 'native-admission.json'
    lock_path = sample_file.parent / 'native-admission.lock'
    with lock_path.open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            state = json.loads(state_path.read_text())
            if not isinstance(state, dict) or not isinstance(state.get('tokens'), list) or not all(isinstance(v, str) for v in state['tokens']):
                raise ValueError('invalid admission state')
        except FileNotFoundError:
            state = {'window': None, 'tokens': []}
        if mode not in ('probe', 'reserve'):
            raise ValueError('invalid mode')
        sample = json.loads(sample_file.read_text())
        policy, window, memory = sample['scheduler'], sample['window'], sample['memory']
        now = time.time()
        tick, span = number(policy, 'sample_seconds'), number(policy, 'window_seconds')
        urgent, target, ceiling = (number(policy, key) for key in ('cpu_urgent_below_pct', 'cpu_min_pct', 'cpu_ceiling_pct'))
        observed, window_at = number(sample, 'at'), number(window, 'at')
        mean, current = number(window, 'mean_cpu_pct'), number(sample, 'cpu_pct')
        samples = window['cpu_samples_pct']
        if not (0 < tick <= span and 0 <= urgent < target < ceiling <= 100 and
                -tick <= now - observed <= tick * 3 and -tick <= now - window_at <= span + tick * 3 and
                isinstance(samples, list) and len(samples) >= math.ceil(span / tick) and
                number(window, 'samples') == len(samples) and
                all(isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v) and 0 <= v <= 100 for v in samples) and
                0 <= mean <= 100 and 0 <= current <= 100 and
                abs(mean - sum(samples) / len(samples)) < 0.01 and
                sample['boot'] == Path('/proc/sys/kernel/random/boot_id').read_text().strip()):
            raise ValueError('invalid or stale resource sample')
        available, reserve, worker = (number(memory, key) for key in ('available_mib', 'reserve_mib', 'worker_mib'))
        oom = number(memory, 'oom_events')
        if available < 0 or reserve <= 0 or worker <= 0 or oom < 0 or not isinstance(memory['reclaim_first'], bool):
            raise ValueError('invalid memory sample')
        if current >= ceiling or mean >= target or memory['reclaim_first'] or oom > 0:
            return 1
        cores = os.cpu_count()
        if cores and hasattr(os, 'sched_getaffinity'):
            cores = min(cores, len(os.sched_getaffinity(0)))
        if not cores:
            raise ValueError('CPU count unavailable')
        cpu_slots = max(1, math.floor((target - mean) * cores / 100))
        memory_slots = max(0, math.floor((available - reserve) / worker))
        key = f"{sample['boot']}:{window_at}"
        if state.get('boot') == sample['boot'] and window_at < state.get('window_at', 0):
            raise ValueError('resource window moved backwards')
        if state.get('window') != key:
            state = {'window': key, 'boot': sample['boot'], 'window_at': window_at, 'tokens': []}
        if len(state['tokens']) >= min(cpu_slots, memory_slots):
            return 1
        if mode == 'reserve':
            token = uuid.uuid4().hex
            state['tokens'].append(token)
            write_state(state_path, state)
            print(token)
        else:
            print(('urgent' if mean < urgent else 'add') + ':' + key)
        return 0


def write_state(path, state):
    tmp = path.with_name(path.name + '.' + str(os.getpid()) + '.tmp')
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as stream:
        json.dump(state, stream, separators=(',', ':'))
    os.replace(tmp, path)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, TypeError, IndexError, json.JSONDecodeError) as error:
        print(f'resource admission: {error}', file=sys.stderr)
        sys.exit(1)
