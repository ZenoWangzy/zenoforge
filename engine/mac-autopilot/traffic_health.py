import math
import statistics
from datetime import datetime, timedelta, timezone

import traffic_trend

METRIC_ID = "host.network_gb_per_day"
LOOKBACK_DAYS = 30
VALUE_WINDOW_DAYS = 14
CRITERIA = {
    METRIC_ID: ("host", "daily wire traffic total, GB (dynamic bounds after 7 complete days in 30 days)", 0, -1, True),
}
MEANING = {
    METRIC_ID: "最近 14 个 UTC 日内最新完整日的收发流量总和；不完整日跳过，没有可读完整日则无读数；30 日内至少 7 个完整日后，最近最多 14 个完整日的中位数为健康界、p90 为告警界，向上取整到 GB。",
}
SOURCE = {
    METRIC_ID: "metrics/traffic-<UTC date>.jsonl daily totals: rx_bytes + tx_bytes; newest complete day in the 14-day value window; baseline scans 30 UTC days and uses up to 14 complete days after at least 7 samples",
}


def complete_days(agent_home):
    return [row for row in traffic_trend.days(agent_home, count=LOOKBACK_DAYS) if not row["partial"]]


def collect(agent_home, criteria=None, standard_bases=None, sample_counts=None):
    days = complete_days(agent_home)
    value_start = (datetime.now(timezone.utc).date() - timedelta(days=VALUE_WINDOW_DAYS - 1)).isoformat()
    day = next((row for row in reversed(days) if row["day"] >= value_start), None)
    if day is None:
        return None, None
    categories = day["category_rx_gb"]
    largest = max(categories, key=categories.get, default=None)
    category = str(largest).replace("\r", " ").replace("\n", " ") if largest is not None else None
    detail = f"largest-category={category}" if category is not None else None
    limits = _baseline(days)
    if limits and criteria is not None and sample_counts is not None:
        sample_counts[METRIC_ID] = limits["samples"]
        if standard_bases is not None and METRIC_ID not in standard_bases:
            node, desc, _, _, _ = criteria[METRIC_ID]
            criteria[METRIC_ID] = (node, desc, limits["healthy"], limits["unhealthy"], False)
            standard_bases[METRIC_ID] = (
                f"{limits['samples']} complete UTC days {limits['start']} through {limits['end']}; "
                f"median={limits['healthy']} GB, p90={limits['unhealthy']} GB, rounded up"
            )
    return day["rx_gb"] + day["tx_gb"], detail


def _baseline(days):
    observations = []
    for row in days:
        value = row["rx_gb"] + row["tx_gb"]
        if math.isfinite(value) and value >= 0:
            observations.append((row["day"], value))
    if len(observations) < 7:
        return None
    observations = observations[-14:]
    values = sorted(value for _, value in observations)
    p90_index = min(len(values) - 1, round(.9 * (len(values) - 1)))
    return {
        "healthy": math.ceil(statistics.median(values)),
        "unhealthy": math.ceil(values[p90_index]),
        "samples": len(values),
        "start": observations[0][0],
        "end": observations[-1][0],
    }


def baseline(agent_home):
    return _baseline(complete_days(agent_home))
