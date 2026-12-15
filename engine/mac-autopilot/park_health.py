import json
from datetime import datetime, timezone
from pathlib import Path

CATEGORIES = ("session-owned", "issue-held", "on-hold", "ticket-stop-loss", "recut-children", "dep-dead-repeat")
DEFAULT_LIMITS = {
    "session-owned": 24,
    "issue-held": 168,
    "on-hold": 168,
    "ticket-stop-loss": 72,
    "recut-children": 168,
    "dep-dead-repeat": 72,
}
SLUGS = {category: category.replace("-", "_") for category in CATEGORIES}
CRITERIA = {
    "flow.wait_stage_p90_hours": ("flow", "p90 age of units waiting on a predecessor or a park, hours", 80, 160, False),
    "flow.wait_stage_units": ("flow", "units waiting on a predecessor or a park (measured, no bound)", 0, -1, True),
}
MEANING = {
    "flow.wait_stage_p90_hours": "units.json 中 blocked-external（等前序单）与 parked（止损挂起）的在途单，自进入该阶段的最后事件起算的 p90 小时；不计入上一行的最差阶段。高 = 有一串单长期等同一个前序，去单元表找前序。",
    "flow.wait_stage_units": "同上两个阶段的在途单数，只计数，不设阈值。",
}
SOURCE = {
    "flow.wait_stage_p90_hours": "units.json 在途单 stage 为 blocked-external 或 parked：最后事件时间 → now，取 p90",
    "flow.wait_stage_units": "units.json 在途单 stage 为 blocked-external 或 parked 的个数",
}
PARK_STAGES = {
    "session-owned": ("session-owned-release",),
    "issue-held": ("supervisor-issue-held",),
    "on-hold": ("size-recut-held",),
    "ticket-stop-loss": ("supervisor-budget-park",),
    "recut-children": ("supervisor-budget-park",),
    "dep-dead-repeat": ("supervisor-park",),
}
for category in CATEGORIES:
    slug = SLUGS[category]
    label = f"{category} park"
    for measure, description, healthy, unhealthy in (
        ("count", f"live {label} count", 0, -1),
        ("oldest_hours", f"oldest live {label} age in hours", DEFAULT_LIMITS[category], DEFAULT_LIMITS[category]),
        ("exits_24h", f"automated {label} exits in the last 24 hours", 0, -1),
    ):
        metric = f"flow.park_{slug}_{measure}"
        CRITERIA[metric] = ("flow", description, healthy, unhealthy, measure != "oldest_hours")
        MEANING[metric] = (
            f"当前 {category} park 的在途单数。"
            if measure == "count" else
            f"当前 {category} park 中最老单元的停放时长；超过配置项 park_expiry_hours.{category} 即触发过期出口。"
            "没有匹配的停放历史、parked_at 或首条 history 时间时会告警。"
            if measure == "oldest_hours" else
            f"过去滚动 24 小时中，{category} park 通过自动过期出口离开停放状态的次数。"
        )
        SOURCE[metric] = (
            "units.json 当前 stage=parked 且 parked_reason 匹配该类别的行数"
            if measure == "count" else
            "units.json 匹配类别的 parked 单元：匹配阶段 history.at，其次 parked_at，再次首条 history.at；日期全部缺失且 count 大于 0 时告警"
            if measure == "oldest_hours" else
            "units.json 与 units-archive.json 中按类别标记的 park-expiry-exit 历史，滚动 24 小时"
        )


def metric_id(category, measure):
    return f"flow.park_{SLUGS[category]}_{measure}"


def limits_from_config(config):
    configured = config.get("park_expiry_hours") if isinstance(config, dict) else None
    if not isinstance(configured, dict):
        return dict(DEFAULT_LIMITS)
    return {
        category: configured.get(category)
        if type(configured.get(category)) is int and configured[category] > 0
        else DEFAULT_LIMITS[category]
        for category in CATEGORIES
    }


def install_limits(criteria, limits):
    for category in CATEGORIES:
        metric = metric_id(category, "oldest_hours")
        node, description, _, _, higher = criteria[metric]
        criteria[metric] = (node, description, limits[category], limits[category], higher)


def _read_rows(path, missing_ok):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return [] if missing_ok else None
    except (OSError, ValueError):
        return None
    rows = data.get("units") if isinstance(data, dict) else None
    return rows if isinstance(rows, list) else None


def _time(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed.replace(tzinfo=timezone.utc) if parsed.tzinfo is None else parsed.astimezone(timezone.utc)


def _history(unit):
    history = unit.get("history")
    return history if isinstance(history, list) else []


def _unit_age(unit, now):
    stages = PARK_STAGES.get(unit.get("parked_reason"), ())
    history = _history(unit)
    parked_times = [
        _time(row.get("at"))
        for row in history
        if isinstance(row, dict) and row.get("stage") in stages
    ]
    parked_times = [value for value in parked_times if value is not None]
    parked_time = max(parked_times) if parked_times else None
    parked_at = _time(unit.get("parked_at"))
    if parked_at is not None and (parked_time is None or parked_at > parked_time):
        parked_time = parked_at
    if parked_time is None and history and isinstance(history[0], dict):
        parked_time = _time(history[0].get("at"))
    return max(0.0, (now - parked_time).total_seconds() / 3600) if parked_time is not None else None


def collect(runtime, now):
    live = _read_rows(Path(runtime) / "units.json", missing_ok=False)
    archive = _read_rows(Path(runtime) / "units-archive.json", missing_ok=True)
    metrics = {}
    live_ok = live is not None
    archive_ok = archive is not None
    for category in CATEGORIES:
        rows = [unit for unit in live if isinstance(unit, dict) and unit.get("stage") == "parked" and unit.get("parked_reason") == category] if live_ok else []
        ages = [age for unit in rows if (age := _unit_age(unit, now)) is not None]
        metrics[metric_id(category, "count")] = len(rows) if live_ok else None
        metrics[metric_id(category, "oldest_hours")] = round(max(ages), 1) if ages else (0.0 if live_ok and not rows else None)
        if not live_ok or not archive_ok:
            metrics[metric_id(category, "exits_24h")] = None
            continue
        units = {unit.get("id"): unit for unit in archive if isinstance(unit, dict) and unit.get("id")}
        units.update({unit.get("id"): unit for unit in live if isinstance(unit, dict) and unit.get("id")})
        exits = 0
        for unit in units.values():
            for event in _history(unit):
                if not isinstance(event, dict) or event.get("stage") != "park-expiry-exit":
                    continue
                if f"category={category} " not in f"{event.get('result', '')} ":
                    continue
                at = _time(event.get("at"))
                if at is not None and 0 <= (now - at).total_seconds() <= 24 * 3600:
                    exits += 1
        metrics[metric_id(category, "exits_24h")] = exits
    return metrics
