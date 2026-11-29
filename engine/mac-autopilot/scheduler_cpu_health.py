import json
import os
import re
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path


PHASE = re.compile(r"(?P<name>[A-Za-z0-9_-]+):[0-9]+s/[0-9]+gh/cpu=(?P<cpu>[0-9]+\.[0-9]{3})s")


def scheduler_stat():
    try:
        for line in Path("/proc/self/cgroup").read_text().splitlines():
            if not line.startswith("0::"):
                continue
            parts = Path(line[3:]).parts
            for index, part in enumerate(parts):
                if part.endswith("-autopilot-scheduler.service"):
                    return Path("/sys/fs/cgroup").joinpath(*parts[1:index + 1], "cpu.stat")
    except OSError:
        pass
    return None


def phase_totals(rows, runtime, now):
    totals = defaultdict(float)
    cutoff = now - timedelta(hours=1)
    rotated = Path(runtime) / "scheduler.log.1"
    try:
        with rotated.open(encoding="utf-8", errors="replace") as source:
            rows = list(rows or []) + list(source)
    except OSError:
        rows = rows or []
    for line in rows:
        if not any(marker in line for marker in ("tick-phases ", "dispatch-station done ", "harvest-station done ")):
            continue
        try:
            stamp = datetime.strptime(line[1:21], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        except ValueError:
            continue
        duration = re.search(r"(?:^|\s)secs=(\d+)(?:\s|$)", line)
        if duration:
            stamp += timedelta(seconds=int(duration.group(1)))
        if not cutoff <= stamp <= now:
            continue
        match = re.search(r"(?:^|\s)phases=([^\s]+)", line)
        if not match:
            continue
        for entry in match.group(1).split(","):
            phase = PHASE.fullmatch(entry)
            if phase:
                totals[phase.group("name")] += float(phase.group("cpu"))
    return [{"name": name, "cpu_seconds": round(value, 3)}
            for name, value in sorted(totals.items(), key=lambda item: (-item[1], item[0]))[:3]]


def collect(rows, runtime, now, stat_path=None, sample=True, current=True):
    result = {"cpu_seconds_per_hour": None, "observation_seconds": None,
              "top_phases": phase_totals(rows, runtime, now)}
    if not current:
        return result
    state = Path(runtime) / ".scheduler-cpu-samples.json"
    if stat_path is None:
        stat_path = scheduler_stat()
        if stat_path is None:
            sample = False
            try:
                stat_path = Path(json.loads(state.read_text())["source"][0])
            except (OSError, ValueError, TypeError, KeyError, IndexError):
                return result
    stat_path = Path(stat_path)
    try:
        identity = stat_path.stat()
        usage = next(int(line.split()[1]) for line in stat_path.read_text().splitlines()
                     if line.startswith("usage_usec "))
    except (OSError, ValueError, IndexError, StopIteration):
        return result
    source = [str(stat_path), identity.st_dev, identity.st_ino]
    try:
        saved = json.loads(state.read_text())
        samples = saved["samples"] if saved["source"] == source else []
        samples = [(float(at), int(value)) for at, value in samples if float(at) < now.timestamp()]
    except (OSError, ValueError, TypeError, KeyError, json.JSONDecodeError):
        samples = []
    samples.sort()
    if samples and samples[-1][1] > usage:
        samples = []
    cutoff = now.timestamp() - 3600
    before = [sample for sample in samples if cutoff - 3600 <= sample[0] <= cutoff]
    if before:
        at, previous = before[-1]
        elapsed = now.timestamp() - at
        result["observation_seconds"] = elapsed
        result["cpu_seconds_per_hour"] = round((usage - previous) / 1000000 * 3600 / elapsed, 3)
    samples = before[-1:] + [sample for sample in samples if sample[0] > cutoff]
    samples.append((now.timestamp(), usage))
    if sample:
        try:
            tmp = state.with_name(state.name + ".tmp")
            tmp.write_text(json.dumps({"source": source, "samples": samples}))
            os.replace(tmp, state)
        except OSError:
            pass
    return result


def print_summary(result):
    rate = result["cpu_seconds_per_hour"]
    shown = "NO-DATA" if rate is None else f"{rate:.3f}s/hour over {result['observation_seconds']:.0f}s"
    phases = ", ".join(f"{row['name']}={row['cpu_seconds']:.3f}s" for row in result["top_phases"]) or "NO-DATA"
    print(f"scheduler control-plane CPU (service cgroup): {shown}; top phases (last hour): {phases}")
