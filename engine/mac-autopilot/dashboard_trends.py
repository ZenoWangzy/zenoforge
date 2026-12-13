import json
import math
import os
import tempfile


def _number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if not math.isfinite(value):
        return None
    return value


def read(path, bucket_seconds, retention_days):
    try:
        with open(path, encoding="utf-8") as source:
            state = json.load(source)
        if state.get("schema") == 1 and state.get("bucket_seconds") == bucket_seconds \
                and state.get("retention_days") == retention_days and isinstance(state.get("series"), dict):
            return state
    except (OSError, ValueError, AttributeError):
        pass
    return {"schema": 1, "bucket_seconds": bucket_seconds, "retention_days": retention_days, "series": {}}


def record(path, values, now, bucket_seconds, retention_days):
    state = read(path, bucket_seconds, retention_days)
    bucket = int(now // bucket_seconds) * bucket_seconds
    cutoff = bucket - retention_days * 86400
    for name, samples in tuple(state["series"].items()):
        if not isinstance(samples, list):
            state["series"][name] = []
            continue
        state["series"][name] = [sample for sample in samples
                                 if isinstance(sample, dict) and isinstance(sample.get("t"), int)
                                 and sample["t"] >= cutoff]
    for name, value in values.items():
        samples = state["series"].setdefault(name, [])
        point = {"t": bucket, "v": _number(value)}
        existing = next((index for index, sample in enumerate(samples) if sample.get("t") == bucket), None)
        if existing is None:
            samples.append(point)
        else:
            samples[existing] = point
        samples.sort(key=lambda sample: sample["t"])
    encoded = json.dumps(state, separators=(",", ":"), sort_keys=True) + "\n"
    try:
        with open(path, encoding="utf-8") as source:
            if source.read() == encoded:
                return state
    except (OSError, ValueError):
        pass
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".dashboard-trends-", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as target:
            target.write(encoded)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return state


def usable_points(points):
    return [point for point in points if isinstance(point, dict) and _number(point.get("v")) is not None]
