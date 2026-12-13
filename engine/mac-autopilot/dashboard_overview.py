import math
import statistics
from datetime import datetime


STATUS_LABELS = {"ok": "正常", "warn": "需留意", "bad": "异常", "paused": "已暂停", "none": "无数据", "partial": "部分数据"}
SEVERITY_ORDER = {"bad": 0, "warn": 1, "none": 2}


def _numeric(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        return None
    return value


def _metric(data, metric_id):
    metrics = ((data.get("standards") or {}).get("metrics") or [])
    return next((row for row in metrics if row.get("id") == metric_id), {})


def _trend(values, window):
    values = list(values or [])
    numeric = [_numeric(value) for value in values]
    count = sum(value is not None for value in numeric)
    return {"state": "ready" if count >= 2 else "暂无", "values": numeric if count >= 2 else [], "window": window}


def _stored_trend(history, name):
    rows = ((history or {}).get("series") or {}).get(name) or []
    return [row.get("v") for row in rows if isinstance(row, dict)]


def _metric_trend(metric, history, name):
    short = _numeric(metric.get("value_1h"))
    current = _numeric(metric.get("value"))
    metric_trend = metric.get("trend_1h")
    direction = metric_trend.get("direction") if isinstance(metric_trend, dict) else None
    if short is not None and current is not None and direction in ("up", "down", "flat"):
        window = metric.get("short_window") or "1h"
        return _trend([short, current], f"{window} → 当前")
    return _trend(_stored_trend(history, name), "过去 14 天 · 每小时")


def _has_metric_history(metric):
    metric_trend = metric.get("trend_1h")
    direction = metric_trend.get("direction") if isinstance(metric_trend, dict) else None
    return (_numeric(metric.get("value_1h")) is not None and _numeric(metric.get("value")) is not None
            and direction in ("up", "down", "flat"))


def _dora_reference(data):
    targets = [row.get("dora") for row in data.get("repo_sections") or []
               if isinstance(row, dict) and isinstance(row.get("dora"), dict) and row["dora"].get("configured")]
    if not targets:
        return ""
    windows = []
    for window, label in (("1h", "1小时"), ("14d", "14天")):
        values = [_numeric(((target.get("windows") or {}).get(window) or {}).get("deployment_frequency"))
                  for target in targets]
        if any(value is None for value in values):
            continue
        total = sum(values)
        display = str(int(total)) if float(total).is_integer() else f"{total:g}"
        windows.append(f"{label} {display} 次")
    return f"DORA {' / '.join(windows)}" if windows else ""


def _signal(signal_id, label, value, display, reference, window, trend, status, unit=""):
    return {"id": signal_id, "label": label, "value": value, "display": display, "unit": unit,
            "reference": reference, "window": window, "trend": trend, "status": status}


def _status(metric_status):
    return {"OK": "ok", "HEALTHY": "ok", "WARN": "warn", "UNHEALTHY": "bad", "NO-DATA": "none",
            "STANDARD-INVALID": "none", "LOW-N": "warn"}.get(str(metric_status or "").upper(), "none")


def _main_runs(data):
    rows = ((data.get("ci_runs") or {}).get("main") or
            (((data.get("totals") or {}).get("ci_runs") or {}).get("main") or []))
    completed = [row for row in rows if isinstance(row, dict) and row.get("status") == "completed"
                 and row.get("conclusion") not in (None, "", "cancelled", "canceled")]
    completed.sort(key=lambda row: row.get("completed_at") or row.get("completedAt") or row.get("created_at")
                   or row.get("createdAt") or row.get("updatedAt") or "", reverse=True)
    return completed[:10]


def _ci_signal(data):
    runs = _main_runs(data)
    if not runs:
        return _signal("ci", "最近 10 次主线 CI", None, "—", "目标 10/10", "最近 10 次", _trend([], "最近 10 次"), "none")
    passed = sum(row.get("conclusion") == "success" for row in runs)
    values = [1 if row.get("conclusion") == "success" else 0 for row in reversed(runs)]
    status = "ok" if len(runs) == 10 and passed == 10 else "bad" if any(value == 0 for value in values) else "warn"
    return _signal("ci", "最近 10 次主线 CI", passed, f"{passed}/{len(runs)}", "目标 10/10",
                   f"最近 {len(runs)} 次", _trend(values, f"最近 {len(runs)} 次"), status)


def build_signals(data, history):
    totals = data.get("totals") or {}
    trend_data = ((data.get("factory") or {}).get("trend") or {})
    merged_series = next((row.get("values") for row in trend_data.get("series") or [] if row.get("id") == "merged"), None)
    merged_values = [value for value in (merged_series or [])[-15:-1] if _numeric(value) is not None]
    use_factory_trend = sum(_numeric(value) is not None for value in (merged_series or [])) >= 2
    merged_history = merged_series if use_factory_trend else _stored_trend(history, "merged")
    median = statistics.median(merged_values) if merged_values else None
    merged_today = totals.get("merged_today")
    merged_count = len(merged_today) if isinstance(merged_today, list) else _numeric(merged_today)
    merged_reference = f"14 天每日中位数 {median:g}" if median is not None else "14 天每日中位数 暂无"
    merged_display = str(int(merged_count)) if merged_count is not None and float(merged_count).is_integer() else str(merged_count) if merged_count is not None else "—"
    merged = _signal("merged", "24 小时合并产出", merged_count, merged_display, merged_reference, "最近 24 小时",
                     _trend(merged_history[-14:], "过去 14 天 · 每日" if use_factory_trend else "过去 14 天 · 每小时"),
                     "ok" if merged_count is not None else "none", "单")

    work_metric = _metric(data, "workorders.over_standard")
    work_value = _numeric(work_metric.get("value"))
    work_display = str(int(work_value)) if work_value is not None and float(work_value).is_integer() else str(work_value) if work_value is not None else "—"
    work_orders = _signal("workorders", "超标准工作单", work_value, work_display, "目标 0", "当前快照",
                          _metric_trend(work_metric, history, "workorders"), _status(work_metric.get("status")), "单")

    ci = _ci_signal(data)

    release_metric = _metric(data, "release.hours_since_release")
    release_value = _numeric(release_metric.get("value"))
    release_display = f"{release_value:g}" if release_value is not None else "—"
    release = _signal("release", "距上次生产发布", release_value, release_display,
                      "标准 ≤4 小时", "当前生产发布",
                      _metric_trend(release_metric, history, "release"), _status(release_metric.get("status")), "小时")
    release["supporting_reference"] = _dora_reference(data)

    live = data.get("live_workers") or {}
    psi_value = _numeric(live.get("cpu_psi_avg60"))
    psi_status = "none" if psi_value is None else "ok" if psi_value <= 60 else "bad"
    psi_display = f"{psi_value:g}" if psi_value is not None else "—"
    psi = _signal("psi", "CPU PSI some avg60", psi_value, psi_display, "标准 ≤60", "最近 1 小时平均",
                  _trend(_stored_trend(history, "psi"), "过去 14 天 · 每小时"), psi_status)

    summary, config, cost = data.get("summary") or {}, data.get("config") or {}, data.get("cost") or {}
    today_cost, yesterday_cost = cost.get("today") or {}, cost.get("yesterday") or {}
    spent = _numeric(today_cost.get("billable"))
    if spent is None:
        spent = _numeric(summary.get("billable_daily_tokens"))
    budget = _numeric(config.get("daily_token_budget"))
    budget_value = 100 * spent / budget if spent is not None and budget is not None and budget > 0 else None
    budget_status = "none" if budget_value is None else "bad" if budget_value >= 100 else "warn" if budget_value >= 80 else "ok"
    budget_display = f"{round(budget_value):.0f}%" if budget_value is not None else "—"
    previous_spent = _numeric(yesterday_cost.get("billable"))
    cost_trend = _trend([100 * previous_spent / budget, budget_value], "昨天 / 今天 · 每日") \
        if previous_spent is not None and budget is not None and budget > 0 and budget_value is not None \
        else _trend(_stored_trend(history, "budget"), "过去 14 天 · 每小时")
    budget_signal = _signal("budget", "今日 token 预算", budget_value, budget_display, "上限 100%", "今天",
                            cost_trend, budget_status, "%")
    return [merged, work_orders, ci, release, psi, budget_signal]


def prioritize_attention(candidates):
    def key(row):
        wait = _numeric(row.get("wait_seconds"))
        return (SEVERITY_ORDER.get(row.get("severity"), 3), -(wait if wait is not None else -1), row.get("label", ""))
    rows = sorted(candidates, key=key)
    return rows[:3]


def _age_seconds(data, order_ids):
    ages = {str(row.get("id")): _numeric((row.get("journey") or {}).get("since_min",
                                            (row.get("journey") or {}).get("age_min")))
            for row in data.get("units") or [] if isinstance(row, dict)}
    known = [ages.get(str(order_id)) for order_id in order_ids]
    known = [age for age in known if age is not None]
    return max(known) * 60 if known else None


def _timestamp_epoch(value):
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return parsed.timestamp()
    except (AttributeError, TypeError, ValueError, OverflowError):
        return None


def _attention_candidates(data, signals, now_epoch):
    by_id = {signal["id"]: signal for signal in signals}
    rows = []
    work = by_id["workorders"]
    if work["value"] is not None and work["value"] > 0:
        orders = ((data.get("standards") or {}).get("work_orders") or [])
        over_ids = [row.get("id") for row in orders if row.get("over")]
        wait = _age_seconds(data, over_ids)
        wait_text = f"超标等待 {wait / 60:.0f} 分钟" if wait is not None else "等待时长暂无"
        rows.append({"severity": work["status"] if work["status"] in ("bad", "warn") else "warn",
                     "label": "有工作单超过阶段标准", "detail": f"{work['display']} 项 · {wait_text}",
                     "action": "查看工作单", "module": "orders", "wait_seconds": wait})
    failed_runs = [row for row in _main_runs(data) if row.get("conclusion") != "success"]
    if failed_runs:
        finished_at = _timestamp_epoch(failed_runs[0].get("completed_at") or failed_runs[0].get("completedAt")
                                       or failed_runs[0].get("created_at") or failed_runs[0].get("createdAt")
                                       or failed_runs[0].get("updatedAt"))
        rows.append({"severity": "bad", "label": "主线 CI 最近失败", "detail": "最近一次已完成运行失败",
                     "action": "查看 CI", "module": "ci", "wait_seconds": max(0, now_epoch - finished_at) if finished_at else None})
    release = by_id["release"]
    if release["status"] in ("bad", "warn"):
        rows.append({"severity": release["status"], "label": "生产发布超过标准",
                     "detail": f"{release['display']} 小时 · 标准 ≤4 小时", "action": "查看发布",
                     "module": "release", "wait_seconds": (release["value"] or 0) * 3600})
    psi = by_id["psi"]
    if psi["status"] == "bad":
        rows.append({"severity": "bad", "label": "CPU 压力超过标准", "detail": f"PSI {psi['display']} · 标准 ≤60",
                     "action": "查看主机", "module": "host", "wait_seconds": 0})
    budget = by_id["budget"]
    if budget["status"] in ("bad", "warn"):
        rows.append({"severity": budget["status"], "label": "今日 token 预算接近上限",
                     "detail": f"{budget['display']} · 上限 100%", "action": "查看成本",
                     "module": "cost", "wait_seconds": 0})
    if data.get("partial"):
        rows.append({"severity": "warn", "label": "看板数据不完整", "detail": "详情数据保留自上一份完整快照",
                     "action": "查看健康", "module": "health", "wait_seconds": 0})
    return rows


def _nav_counts(data):
    nodes = {"intake": {"triage"}, "advisor": {"advisor"}, "workers": {"implement", "review", "repair", "review-loop", "workers", "supervisor", "pipeline"},
             "ci": {"ci+merge"}, "release": {"release", "delivery"}, "orders": {"work-orders"}, "host": {"host", "scheduler"}}
    modules = ("overview", "intake", "advisor", "workers", "orders", "ci", "release", "health", "cost", "roi", "host", "repositories")
    counts = {name: {"bad": 0, "warn": 0} for name in modules}
    for metric in ((data.get("standards") or {}).get("metrics") or []):
        status = _status(metric.get("status"))
        if status not in ("bad", "warn"):
            continue
        counts["overview"][status] += 1
        counts["health"][status] += 1
        for module, module_nodes in nodes.items():
            if metric.get("node") in module_nodes:
                counts[module][status] += 1
    return counts


def build_overview(data, history, now_epoch):
    signals = build_signals(data, history)
    candidates = _attention_candidates(data, signals, now_epoch)
    attention = prioritize_attention(candidates)
    pause = (data.get("standards") or {}).get("paused")
    real_bad = any(row["severity"] == "bad" for row in candidates)
    any_value = any(signal["value"] is not None for signal in signals)
    if data.get("partial"):
        status = "partial"
    elif pause:
        status = "paused"
    elif real_bad:
        status = "bad"
    elif any(row["severity"] == "warn" for row in candidates):
        status = "warn"
    elif any_value:
        status = "ok"
    else:
        status = "none"
    return {"generated": data.get("generated"), "status": status, "status_label": STATUS_LABELS[status],
            "paused": bool(pause), "partial": bool(data.get("partial")), "attention": attention,
            "signals": signals, "nav_status_counts": _nav_counts(data)}


def trend_samples(data):
    totals = data.get("totals") or {}
    merged_today = totals.get("merged_today")
    merged = len(merged_today) if isinstance(merged_today, list) else _numeric(merged_today)
    trend_data = ((data.get("factory") or {}).get("trend") or {})
    merged_series = next((row.get("values") for row in trend_data.get("series") or [] if row.get("id") == "merged"), None)
    samples = {}
    if sum(_numeric(value) is not None for value in (merged_series or [])) < 2:
        samples["merged"] = merged
    work_metric = _metric(data, "workorders.over_standard")
    if not _has_metric_history(work_metric):
        samples["workorders"] = _numeric(work_metric.get("value"))
    release_metric = _metric(data, "release.hours_since_release")
    if not _has_metric_history(release_metric):
        samples["release"] = _numeric(release_metric.get("value"))
    live = data.get("live_workers") or {}
    samples["psi"] = _numeric(live.get("cpu_psi_avg60"))
    config = data.get("config") or {}
    cost = data.get("cost") or {}
    today_spent = _numeric(((cost.get("today") or {}).get("billable")))
    yesterday_spent = _numeric(((cost.get("yesterday") or {}).get("billable")))
    budget = _numeric(config.get("daily_token_budget"))
    if today_spent is None:
        today_spent = _numeric((data.get("summary") or {}).get("billable_daily_tokens"))
    if not (yesterday_spent is not None and today_spent is not None and budget is not None and budget > 0):
        samples["budget"] = 100 * today_spent / budget if today_spent is not None and budget is not None and budget > 0 else None
    return samples
