import traffic_trend

METRIC_ID = "host.network_gb_per_day"
CRITERIA = {
    METRIC_ID: ("host", "daily wire traffic total, GB (measured, no bound)", 0, -1, True),
}
MEANING = {
    METRIC_ID: "最新完整 UTC 日的收发流量总和；不完整日跳过，没有可读完整日则无读数。",
}
SOURCE = {
    METRIC_ID: "metrics/traffic-<UTC date>.jsonl daily totals: rx_bytes + tx_bytes; newest complete day, partial days skipped",
}


def collect(agent_home):
    day = next((row for row in reversed(traffic_trend.days(agent_home)) if not row["partial"]), None)
    if day is None:
        return None, None
    categories = day["category_rx_gb"]
    largest = max(categories, key=categories.get, default=None)
    category = str(largest).replace("\r", " ").replace("\n", " ") if largest is not None else None
    detail = f"largest-category={category}" if category is not None else None
    return day["rx_gb"] + day["tx_gb"], detail
