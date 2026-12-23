import json
from datetime import datetime, timedelta, timezone
from pathlib import Path

import ledger_history


METRIC_ID = "delivery.incomplete_closure_reopens_24h"
CRITERIA = {
    "intake.closed_units_open_issues": ("intake", "open ready-for-agent issues whose units all ended", 0, 10, False),
    METRIC_ID: ("delivery", "issues reopened by incomplete-closure sweep, rolling 24 h", 5, 6, False),
}
MEANING = {
    "intake.closed_units_open_issues": "issue 开着且 ready-for-agent、但单元都已结束的张数。intake 的 terminal 跳过不派 worker，也不逐行报，所以这类票会静默停住；非 0 时看体检输出列出的号（11-06 查出 8 张）。",
    METRIC_ID: "过去 24 小时内，因验收未完成或显式 Follow-up 未开放而被 sweep 重新打开的 issue 数；达到 6 才不健康，超过默认单 tick 的 5 次上限。",
}
SOURCE = {
    "intake.closed_units_open_issues": "intake-candidates.json 的候选行里，单元全部处于终态且交接 episode 已消费的 issue 数；没有候选快照时为空",
    METRIC_ID: "$AGENT_HOME/logs/incomplete-closure-reopens/YYYY-MM-DD.jsonl 中最近 24 小时成功 reopen 的事件数；文件或记录不可读时为空",
}


def incomplete_closure_reopens(agent_home, now):
    log_dir = Path(agent_home) / "logs" / "incomplete-closure-reopens"
    if now.tzinfo is None:
        return None
    cutoff = now.astimezone(timezone.utc) - timedelta(hours=24)
    end = now.astimezone(timezone.utc)
    count = 0
    day = cutoff.date()
    while day <= end.date():
        path = log_dir / f"{day.isoformat()}.jsonl"
        try:
            rows = path.read_text(encoding="utf-8").splitlines()
        except FileNotFoundError:
            day += timedelta(days=1)
            continue
        except OSError:
            return None
        for row in rows:
            if not row.strip():
                continue
            try:
                event = json.loads(row)
                at = datetime.fromisoformat(event["at"].replace("Z", "+00:00"))
                number = event["number"]
            except (AttributeError, KeyError, TypeError, ValueError):
                return None
            if at.tzinfo is None or isinstance(number, bool) or not isinstance(number, int) or number < 1:
                return None
            at = at.astimezone(timezone.utc)
            count += cutoff <= at <= end
        day += timedelta(days=1)
    return count


def collect(runtime, agent_home, units, now):
    closed_open = ledger_history.closed_units_open_issues(runtime, agent_home, units)
    metrics = {
        "intake.closed_units_open_issues": None if closed_open is None else len(closed_open),
        METRIC_ID: incomplete_closure_reopens(agent_home, now),
    }
    return metrics, closed_open
