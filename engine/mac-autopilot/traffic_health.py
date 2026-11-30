import math
import statistics

import traffic_trend

METRIC_ID = "host.network_gb_per_day"
CRITERIA = {
    METRIC_ID: ("host", "daily wire traffic total, GB (measured; dynamic bounds after 7 complete days)", 0, -1, True),
}
MEANING = {
    METRIC_ID: "最新完整 UTC 日的收发流量总和；不完整日跳过，没有可读完整日则无读数；至少 7 个完整日后，最近最多 14 个完整日的中位数为健康界、p90 为告警界，向上取整到 GB。",
}
SOURCE = {
    METRIC_ID: "metrics/traffic-<UTC date>.jsonl daily totals: rx_bytes + tx_bytes; newest complete day, partial days skipped; from 7 complete days, ceil median/p90 bounds over the latest 14 complete days",
}


def complete_days(agent_home):
    return [row for row in traffic_trend.days(agent_home) if not row["partial"]]


def collect(agent_home):
    day = next(reversed(complete_days(agent_home)), None)
    if day is None:
        return None, None
    categories = day["category_rx_gb"]
    largest = max(categories, key=categories.get, default=None)
    category = str(largest).replace("\r", " ").replace("\n", " ") if largest is not None else None
    detail = f"largest-category={category}" if category is not None else None
    return day["rx_gb"] + day["tx_gb"], detail


def baseline(agent_home):
    observations = []
    for row in complete_days(agent_home):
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
