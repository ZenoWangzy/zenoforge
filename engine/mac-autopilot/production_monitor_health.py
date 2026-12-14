import json
import os

METRIC_ID = "production.monitor_broken_streak"
CRITERIA = {
    METRIC_ID: ("production monitor", "consecutive BROKEN runs", 2, 3, False),
}
MEANING = {
    METRIC_ID: "Consecutive failures of the production anomaly monitor; the latest result text is in detail.",
}
SOURCE = {
    METRIC_ID: "night/production-monitor-last-result.json: broken_streak and detail",
}


def collect(agent_home):
    night_dir = os.environ.get("ZF_NIGHT_DIR") or os.path.join(agent_home, "night")
    path = os.path.join(night_dir, "production-monitor-last-result.json")
    try:
        with open(path, encoding="utf-8") as result_file:
            result = json.load(result_file)
    except (OSError, ValueError):
        return None, "production monitor result unavailable"
    if not isinstance(result, dict):
        return None, "production monitor result invalid"
    streak = result.get("broken_streak")
    if type(streak) is not int or streak < 0:
        streak = {"BROKEN": 1, "OK": 0}.get(result.get("verdict"))
    detail = result.get("detail")
    if not isinstance(detail, str):
        detail = "production monitor detail unavailable"
    return streak, detail


def scorecard_detail(metric_id, detail):
    return {"detail": detail} if metric_id == METRIC_ID else {}
