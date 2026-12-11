"""Traffic readers for the dashboard: today's hourly samples and the multi-day trend.
Both read the sampler's metrics/traffic-<UTC day>.jsonl files. The last line of a day's file holds that day's totals.
Readers skip what they cannot read and never raise, so one bad day cannot break the dashboard."""
import json, os
from collections import deque
from datetime import datetime, timedelta, timezone

def _day_path(agent_home, day):
    return os.path.join(agent_home, f"metrics/traffic-{day:%Y-%m-%d}.jsonl")

def _partial(coverage):
    # shortcut: the daily coverage schema is written by the sampler, which is not in this repo; only explicit gap markers count as partial, upgrade when the producer's schema is pinned.
    if isinstance(coverage, dict):
        return bool(coverage.get("gaps") or coverage.get("partial") or coverage.get("complete") is False)
    return isinstance(coverage, str) and ("gap" in coverage.lower() or "partial" in coverage.lower())

def _read_day(path, day):
    try:
        with open(path) as stream:
            last = None
            for line in stream:
                if line.strip():
                    last = line
        daily = json.loads(last)["daily"]
        return {
            "day": day.isoformat(),
            "rx_gb": daily["rx_bytes"] / 1e9,
            "tx_gb": daily["tx_bytes"] / 1e9,
            "category_rx_gb": {k: v / 1e9 for k, v in (daily.get("category_rx_bytes") or {}).items()},
            "coverage": daily.get("coverage"),
            "partial": _partial(daily.get("coverage")),
        }
    except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError):
        return None

def history(agent_home):
    """Today's hourly samples, last 180 rows: [{"t", "gbh"}]."""
    lines = deque(maxlen=180)
    try:
        with open(_day_path(agent_home, datetime.now(timezone.utc).date())) as stream:
            for line in stream:
                if line.strip():
                    lines.append(line)
    except (OSError, ValueError):
        pass
    rows = []
    for line in lines:
        try:
            row = json.loads(line)
        except ValueError:
            break
        rows.append({"t": row.get("sampled_epoch"), "gbh": row.get("gb_per_hour")})
    return rows

def days(agent_home, count=14):
    """Readable daily totals from the last count UTC days, oldest first."""
    out = []
    today = datetime.now(timezone.utc).date()
    for back in range(count - 1, -1, -1):
        day = today - timedelta(days=back)
        row = _read_day(_day_path(agent_home, day), day)
        if row is not None:
            out.append(row)
    return out
