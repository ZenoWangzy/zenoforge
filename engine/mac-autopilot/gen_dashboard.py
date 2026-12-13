#!/usr/bin/env python3
"""the product Mac autopilot dashboard 数据生成；低频对账会登记观测到的生产状态。"""
import json, os, glob, time, subprocess, calendar, re, sys
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo
import worker_cost, live_workers, factory_trend, founder_reqs, dashboard_titles, dashboard_ready_queue, dashboard_repos, triage_split, intake_laneless_health, traffic_trend, dashboard_rollouts, gh_caller, gh_key_cache, dashboard_source_freshness, dashboard_factory_live, dashboard_ci_runs, issue_flow, dashboard_targets, dashboard_payload, dashboard_overview, dashboard_trends
import coordination_observer, dashboard_budget
import ledger_history
import repo_identity
from config_paths import zf_config_file, zf_scheduler_config

_HERE = os.path.dirname(os.path.realpath(__file__))
_DEFAULT_ROOT = (_HERE.split("/.scratch-supervisor/autopi-versions/", 1)[0] if "/.scratch-supervisor/autopi-versions/" in _HERE else
                 _HERE[: -len("/.scratch-supervisor/autopi")] if _HERE.endswith("/.scratch-supervisor/autopi")
                 else os.path.dirname(os.path.dirname(_HERE)))
ROOT = os.environ.get("MAC_AUTOPILOT_ROOT", _DEFAULT_ROOT)
SUP = os.environ.get("MAC_AUTOPILOT_SUPERVISOR_DIR", os.path.join(ROOT, ".scratch-supervisor"))
A = os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR", os.path.join(SUP, "autopi"))
dashboard_budget.install(globals())
units = ledger_history.load_units(A, drop_fields={
    "ci_dagger_log_out", "footprint", "note", "repair_hint", "review_findings", "self_check_output",
    "session_ids", "sessions", "spend_runs", "task", "token_park", "verification",
})
workers = json.load(open(f"{A}/workers.json"))["workers"]
cfg = zf_scheduler_config(A)
release = json.load(open(f"{A}/release.json")) if os.path.exists(f"{A}/release.json") else {}
SESSION_TZ = os.environ.get("SESSION_TZ", "America/Los_Angeles")
SESSION_TIMEZONE = ZoneInfo(SESSION_TZ)
today = datetime.now(SESSION_TIMEZONE).date()
today_text = today.isoformat()
yesterday_text = (today - timedelta(days=1)).isoformat()

def session_date_of(timestamp):
    if not isinstance(timestamp, str):
        return None
    try:
        parsed = datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            return None
        return parsed.astimezone(SESSION_TIMEZONE).date().isoformat()
    except (OverflowError, ValueError):
        return None

# ---- 昨日与今日的 session 成本（估算） ----
SESSION_ROOT = os.path.expanduser(os.environ.get("CODEX_SESSIONS_DIR", "~/.codex/sessions"))
MODEL_PRICING = {
    # OpenAI API standard text-token list prices, USD per million tokens.
    "gpt-6-luna": {"in": 0.10, "cached": 0.01, "out": 0.50},
    "gpt-5.6-terra": {"in": 2.00, "cached": 0.20, "out": 12.00},
}
DEFAULT_PRICING = MODEL_PRICING["gpt-6-luna"]
DEFAULT_PRICING_NOTE = (
    "默认参考 OpenAI API 标准文本 token 公价作等值估算（美元/百万 token；"
    "GPT-6 Luna 输入/缓存/输出 $0.10/$0.01/$0.50，"
    "GPT-5.6 Terra $2/$0.20/$12）；不是 Codex/ChatGPT 订阅账单。"
    "config.pricing 可覆盖单价。输入价按扣除缓存后的 token 计算；"
    "未计大上下文加价、处理档位、缓存写入或工具调用费用。"
)
pricing = cfg.get("pricing") if isinstance(cfg.get("pricing"), dict) else {}

def as_int(value):
    try: return max(0, int(value or 0))
    except (TypeError, ValueError): return 0

def read_session(path):
    models = []
    input_total = cached = output = 0
    with open(path, encoding="utf-8", errors="ignore") as source:
        for line in source:
            try: event = json.loads(line)
            except ValueError: continue
            payload = event.get("payload") or {}
            if event.get("type") == "turn_context":
                model = str(payload.get("model") or "")
                if model and model not in models:
                    models.append(model)
            if event.get("type") != "event_msg" or payload.get("type") != "token_count":
                continue
            usage = (payload.get("info") or {}).get("total_token_usage") or {}
            input_total = as_int(usage.get("input_tokens"))
            cached = min(input_total, as_int(usage.get("cached_input_tokens")))
            output = as_int(usage.get("output_tokens"))
    # Codex reports cached input as a subset of input_tokens. Price it in its
    # own category while counting total tokens as input+output, matching budget.
    mixed_model = len(models) > 1
    return {"model": "mixed" if mixed_model else (models[0] if models else "unknown"),
            "models": models, "mixed_model": mixed_model,
            "in": input_total - cached, "cached": cached,
            "out": output, "tokens_total": input_total + output}

def load_cost_cache(path):
    try:
        with open(path, encoding="utf-8") as source:
            value = json.load(source)
        if value.get("version") == 3 and isinstance(value.get("files"), dict):
            return value["files"]
    except (OSError, ValueError, AttributeError):
        pass
    return {}

def write_cost_cache(path, cache):
    if os.environ.get("MAC_AUTOPILOT_READ_ONLY") == "1":
        return
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as output:
        json.dump({"version": 3, "files": cache}, output, ensure_ascii=False, separators=(",", ":"))
        output.write("\n")
    os.replace(temporary, path)

cost_cache_path = os.environ.get("MAC_AUTOPILOT_COST_CACHE", os.path.join(SUP, ".cost_cache.json"))
previous_cost_cache = load_cost_cache(cost_cache_path)
current_cost_cache = {}
session_rows = []
def codex_day_of(path, dir_text):
    # Codex names both the dir and the rollout stamp in the host's local time; a session belongs to the SESSION_TZ day it started on.
    stamp = re.match(r"rollout-(\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2})", os.path.basename(path))
    if not stamp: return dir_text
    started = datetime.strptime(stamp.group(1), "%Y-%m-%dT%H-%M-%S").astimezone()
    return started.astimezone(SESSION_TIMEZONE).date().isoformat()

rollout_days = set(dashboard_rollouts.directory_days(today - timedelta(days=1), today, SESSION_TIMEZONE))
rollout_days.update((yesterday_text, today_text))
for dir_text in sorted(rollout_days):
    day_dir = os.path.join(SESSION_ROOT, *dir_text.split("-"))
    for path in sorted(glob.glob(os.path.join(day_dir, "rollout-*.jsonl"))):
        day_text = codex_day_of(path, dir_text)
        if day_text not in (yesterday_text, today_text): continue
        try: stat = os.stat(path)
        except OSError: continue
        cached_entry = previous_cost_cache.get(path) or {}
        stamp = {"mtime_ns": stat.st_mtime_ns, "size": stat.st_size}
        if cached_entry.get("mtime_ns") == stamp["mtime_ns"] and cached_entry.get("size") == stamp["size"]:
            usage = cached_entry.get("usage") or {}
        else:
            try: usage = read_session(path)
            except OSError: continue
        current_cost_cache[path] = {**stamp, "usage": usage}
        model = usage.get("model", "unknown")
        configured_prices = pricing.get(model)
        fallback_prices = pricing.get("default")
        unpriced_model = not isinstance(configured_prices, dict) and model not in MODEL_PRICING
        if usage.get("mixed_model"):
            # Session totals are cumulative, so a mixed-model session cannot be
            # priced accurately by assigning the whole total to one model.
            dollars = None
            unpriced_model = True
        else:
            prices = configured_prices if isinstance(configured_prices, dict) else MODEL_PRICING.get(model)
            if not isinstance(prices, dict):
                prices = fallback_prices if isinstance(fallback_prices, dict) else DEFAULT_PRICING
            rates = {key: float(prices.get(key, DEFAULT_PRICING[key]) or 0) for key in DEFAULT_PRICING}
            dollars = sum(usage[key] / 1_000_000 * rates[key] for key in DEFAULT_PRICING)
        session_id_match = re.search(r"([0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})\.jsonl$", path)
        session_rows.append({"date": day_text, "session_id": session_id_match.group(1) if session_id_match else os.path.basename(path),
                             **usage, "dollars": dollars, "unpriced_model": unpriced_model})
write_cost_cache(cost_cache_path, current_cost_cache)
try:
    budget = json.load(open(f"{A}/budget.json"))
except (OSError, ValueError):
    budget = {"date": today_text, "total": 0}
real_daily_tokens = int(budget.get("total", 0) or 0)

unit_ids = {str(u.get("id")) for u in units if u.get("id")}
unit_by_log = {str(w.get("log")): str(w.get("unit")) for w in workers if w.get("log") and w.get("unit")}
sid_units = {}
for log_path in glob.glob(os.path.join(SUP, "*.worker.log")):
    log_name = os.path.basename(log_path)
    unit = unit_by_log.get(log_name)
    stem = log_name[:-len(".worker.log")] if log_name.endswith(".worker.log") else log_name
    if unit is None and stem.startswith("review-"):
        suffix = stem[len("review-"):]
        match = re.match(r"(\d+)(?:-r\d*)?$", suffix)
        candidate = f"pr-{match.group(1)}" if match else suffix
        if candidate in unit_ids: unit = candidate
    if unit is None and stem.startswith("impl-"):
        suffix = stem[len("impl-"):]
        match = re.match(r"(\d+)-fix(?:-.*)?$", suffix)
        candidates = [suffix, f"pr-{match.group(1)}" if match else ""]
        if suffix.isdigit(): candidates.append(f"pr-{suffix}")
        unit = next((candidate for candidate in candidates if candidate in unit_ids), None)
    if not unit: continue
    for session_id in worker_cost.session_ids_in_log(log_path):
        sid_units.setdefault(session_id, set()).add(unit)

by_model = {}
by_unit = {}
for session in session_rows:
    model = session["model"]
    model_row = by_model.setdefault(model, {"model": model, "sessions": 0, "tokens": 0, "dollars": 0.0,
                                            "unestimated_sessions": 0, "unpriced_model": session["unpriced_model"]})
    model_row["sessions"] += 1
    model_row["tokens"] += session["tokens_total"]
    if session["dollars"] is None:
        model_row["unestimated_sessions"] += 1
    else:
        model_row["dollars"] += session["dollars"]
    unit_candidates = sid_units.get(session["session_id"], set())
    unit = next(iter(unit_candidates)) if len(unit_candidates) == 1 else "unattributed"
    unit_row = by_unit.setdefault(unit, {"unit": unit, "sessions": 0, "dollars": 0.0, "unestimated_sessions": 0})
    unit_row["sessions"] += 1
    if session["dollars"] is None:
        unit_row["unestimated_sessions"] += 1
    else:
        unit_row["dollars"] += session["dollars"]

for row in by_model.values():
    if row["sessions"] == row["unestimated_sessions"]:
        row["dollars"] = None
for row in by_unit.values():
    if row["sessions"] == row["unestimated_sessions"]:
        row["dollars"] = None

def day_cost(day_text):
    selected = [row for row in session_rows if row["date"] == day_text]
    return {"sessions": len(selected), "tokens": sum(row["tokens_total"] for row in selected),
            # 计费口径：未命中缓存的输入 + 输出；缓存读几乎免费，不该把预算条撑到 2966%
            "billable": sum(row.get("in", 0) + row.get("out", 0) for row in selected),
            "dollars": sum(row["dollars"] for row in selected if row["dollars"] is not None),
            "unestimated_sessions": sum(row["dollars"] is None for row in selected)}

unpriced_models = sorted(model for model, row in by_model.items() if row["unpriced_model"] and model != "mixed")
pricing_note = str(cfg.get("pricing_note") or DEFAULT_PRICING_NOTE)
if unpriced_models:
    pricing_note += " 未配置单价模型：" + "、".join(unpriced_models) + "（使用 pricing.default 或内置默认单价）。"
unestimated_sessions = sum(row["dollars"] is None for row in session_rows)
if unestimated_sessions:
    pricing_note += f" {unestimated_sessions} 个混合模型 session 因累计 token 无法按模型拆分，未计入金额汇总。"
cost_data = {
    "yesterday": day_cost(yesterday_text), "today": day_cost(today_text),
    "by_model": sorted(by_model.values(), key=lambda row: row["dollars"] if row["dollars"] is not None else -1, reverse=True),
    "top_sessions": [
        {"session_id": row["session_id"], "unit": (next(iter(sid_units.get(row["session_id"], set()))) if len(sid_units.get(row["session_id"], set())) == 1 else "unattributed"),
         "model": row["model"], "models": row.get("models", []), "mixed_model": row.get("mixed_model", False),
         "tokens": row["tokens_total"], "dollars": row["dollars"], "unpriced_model": row["unpriced_model"]}
        for row in sorted(session_rows, key=lambda item: item["dollars"] if item["dollars"] is not None else -1, reverse=True)[:10]
    ],
    "per_unit": sorted(by_unit.values(), key=lambda row: row["dollars"] if row["dollars"] is not None else -1, reverse=True),
    "pricing_note": pricing_note, "unpriced_models": unpriced_models,
    "unestimated_sessions": unestimated_sessions,
    "budget_tokens": real_daily_tokens, "budget_date": budget.get("date"),
    "budget_status": budget.get("status", "unavailable"),
    "budget_incomplete_sessions": budget.get("incomplete_sessions", [])
    if isinstance(budget.get("incomplete_sessions", []), list) else [],
    "budget_tokens_match": day_cost(today_text)["tokens"] == real_daily_tokens if budget.get("date") == today_text else False,
}

def alive(pid):
    try:
        pid = int(pid)
        if pid <= 0: return False
        os.kill(pid, 0); return True
    except Exception: return False

def tokens_of(log):
    try:
        lines = open(f"{SUP}/{log}", errors="ignore").read().splitlines()
        for i, l in enumerate(lines):
            if "tokens used" in l and i + 1 < len(lines):
                return int(lines[i+1].replace(",", "").strip() or 0)
        # --json 日志：末次累计 turn.completed 的新鲜 token（与旧页脚 blended 口径一致）
        fresh = None
        for l in lines:
            try: event = json.loads(l)
            except ValueError: continue
            if isinstance(event, dict) and event.get("type") == "turn.completed":
                usage = event.get("usage") or {}
                if isinstance(usage.get("input_tokens"), int) and isinstance(usage.get("output_tokens"), int):
                    cached = usage.get("cached_input_tokens")
                    fresh = usage["input_tokens"] - cached + usage["output_tokens"] if isinstance(cached, int) else None
        return fresh or 0
    except Exception: pass
    return 0

def gh(args):
    try:
        return json.loads(gh_caller.run_gh(["gh", *args], capture_output=True, text=True, timeout=60).stdout or "[]")
    except Exception:
        return []

def gh_lines(args):
    try:
        out = gh_caller.run_gh(["gh", *args], capture_output=True, text=True, timeout=60).stdout or ""
        values = [json.loads(line) for line in out.splitlines() if line.strip()]
        return [value for value in values if isinstance(value, dict)]
    except Exception:
        return None

# 在岗员工此刻在做什么：codex 日志里最后一段 "codex" 自述 + 最后一条 exec 命令。
def activity_of(log):
    try:
        path = f"{SUP}/{log}"
        with open(path, "rb") as stream:
            stream.seek(max(0, os.path.getsize(path) - 60000))
            lines = stream.read().decode(errors="ignore").splitlines()
    except OSError:
        return {}
    say = cmd = ""
    # --json 日志：最后的 agent_message / command_execution 事件就是自述与命令
    for line in lines:
        try: event = json.loads(line)
        except ValueError: continue
        item = event.get("item") if isinstance(event, dict) else None
        if not (isinstance(item, dict) and event.get("type") == "item.completed"):
            continue
        if item.get("type") == "command_execution" and item.get("command"):
            cmd = re.sub(r"^/bin/(ba)?sh -lc ", "", str(item["command"]))
        if item.get("type") == "agent_message" and item.get("text"):
            say = str(item["text"])
    if say or cmd:
        return {"say": say[:240], "cmd": cmd[:200]}
    markers = ("exec", "codex", "thinking", "tokens used")
    for i in range(len(lines) - 1, -1, -1):
        line = lines[i].strip()
        if not cmd and line == "exec" and i + 1 < len(lines):
            cmd = re.sub(r"^/bin/(ba)?sh -lc ", "", lines[i + 1].strip())
            cmd = re.sub(r"\s+in /\S+$", "", cmd).strip("\"'")
        if not say and line == "codex":
            chunk = []
            for nxt in lines[i + 1:i + 8]:
                if nxt.strip() in markers or nxt.startswith("hook:") or re.match(r"\s*(succeeded|exited|failed) in \d", nxt):
                    break
                chunk.append(nxt.strip())
            say = " ".join(x for x in chunk if x)
        if say and cmd:
            break
    return {"say": say[:240], "cmd": cmd[:200]}

# ---- worker 台账（agent 维度：模型/产出/耗时/token） ----
wl = []
for w in workers:
    t = tokens_of(w.get("log", ""))
    el = None
    if w.get("started"):
        try: el = int((time.time() - calendar.timegm(time.strptime(w["started"][:19], "%Y-%m-%dT%H:%M:%S"))) // 60)
        except Exception: pass
    wl.append({**w, "alive": alive(w["pid"]), "tokens": t, "elapsed_min": el,
               "model": w.get("model") or "-",
               "output": w.get("report", "-") if (os.path.exists(f"{SUP}/{w.get('report','')}") and os.path.getsize(f"{SUP}/{w.get('report','')}") > 0) else ""})
    if wl[-1]["alive"]:
        wl[-1]["activity"] = activity_of(w.get("log", ""))

# ---- 网络流量（engine/network-traffic.py monitor 每 60 秒写一次结果） ----
AGENT_HOME = os.environ.get("AGENT_HOME") or os.environ.get("ZF_HOME") or os.path.expanduser("~/.zenoforge")
# Same setting lib.sh resolves.
UNIT_PREFIX_TRANSIENT = os.environ.get("ZF_UNIT_PREFIX") or "zf"
def read_json(path):
    try:
        with open(path) as stream:
            return json.load(stream)
    except (OSError, ValueError):
        return None

def utc_at(epoch):
    try: return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(float(epoch)))
    except (OverflowError, TypeError, ValueError): return None
def file_fetched_at(path, fallback=None):
    try: return utc_at(os.path.getmtime(path))
    except OSError: return utc_at(fallback)
def add_fetch_meta(panel, fetched_at, freshness_window_s=300): panel.update(fetched_at=fetched_at, freshness_window_s=freshness_window_s, stale=dashboard_repos.fetched_stale(fetched_at, freshness_window_s, time.time()))

traffic_last = read_json(os.path.join(AGENT_HOME, "night/network-traffic-last-result.json")) or {}
traffic_budget = read_json(os.path.join(AGENT_HOME, "state/traffic-budget.json")) or {}
traffic_daily = traffic_last.get("daily") or {}
traffic = {
    "installed": bool(traffic_budget),
    "status": traffic_last.get("status") or ("STARTING" if traffic_budget else "NOT-INSTALLED"),
    "sampled_epoch": traffic_last.get("sampled_epoch"),
    "gb_per_hour": traffic_last.get("gb_per_hour"),
    "category_gb_per_hour": traffic_last.get("category_gb_per_hour") or {},
    "today_gb": (traffic_daily.get("wire_bytes") or 0) / 1e9 if traffic_daily.get("wire_bytes") is not None else None,
    "today_category_gb": {k: v / 1e9 for k, v in (traffic_daily.get("categories") or {}).items() if isinstance(v, (int, float))},
    "budget": {k: traffic_budget.get(k) for k in ("gb_per_hour", "gb_per_day", "category_gb_per_hour", "category_gb_per_day")},
    "detail": (traffic_last.get("detail") or "")[:300],
    "history": traffic_trend.history(AGENT_HOME),
    "days": traffic_trend.days(AGENT_HOME),
}; add_fetch_meta(traffic, utc_at(traffic_last.get("sampled_epoch")) or file_fetched_at(os.path.join(AGENT_HOME, "night/network-traffic-last-result.json")), 300)

# ---- worker 成本账（worker_cost.py：单元 / ticket / 阶段 / 后端 + 最近 24h + eval 栏） ----
# 无状态：每拍从 worker 事件流重读一遍，同一文件重读不重复计数；eval 用 runner 自己的 results.json。
cost_rows = worker_cost.run_rows(SUP); cost_now = time.time(); worker_cost.attach_provider_usage(cost_rows, units); worker_cost.trim_rows_for_aggregation(cost_rows)
cost_ledger = worker_cost.aggregate(cost_rows, units, cost_now); token_efficiency = worker_cost.token_efficiency_kpis(cost_rows, units, cost_now, cost_ledger); del cost_rows
cost_ledger["eval"] = worker_cost.eval_costs(os.path.join(AGENT_HOME, "eval"), time.time()); add_fetch_meta(cost_data, utc_at(cost_now), 900); add_fetch_meta(cost_ledger, utc_at(cost_now), 900)

# ---- GitHub 总量 ----
# PR 与 run 事实来自 scheduler 每拍发布的快照（pr-run-snapshot.json）：缺失、格式错或分区为 null 都是"不可用"，不当成零。
DEPLOYMENT_REPO = os.environ.get("RELEASE_TRAIN_REPO") or os.environ.get("ZF_REPO", "")
_pr_run_snapshot = read_json(f"{A}/pr-run-snapshot.json")
def snapshot_section(*path):
    node = _pr_run_snapshot if isinstance(_pr_run_snapshot, dict) and _pr_run_snapshot.get("schema") == 1 else None
    for key in path:
        node = node.get(key) if isinstance(node, dict) else None
    return node if isinstance(node, list) else None
issues_open = gh(["issue", "list", "--state", "open", "--limit", "300", "--json", "number,labels"])
prs_open = snapshot_section("prs") or []
la_midnight_utc = datetime.combine(today, datetime.min.time(), tzinfo=SESSION_TIMEZONE).astimezone(ZoneInfo("UTC"))
prs_merged_today = gh_lines(["api", "search/issues", "-X", "GET", "-f",
                             f"q=repo:{DEPLOYMENT_REPO} is:pr is:merged merged:>={la_midnight_utc:%Y-%m-%dT%H:%M:%SZ}",
                             "-f", "per_page=100", "--paginate",
                             "--jq", ".items[] | {number, mergedAt:.closed_at}"])
merged_today = [p["number"] for p in prs_merged_today
                if session_date_of(p.get("mergedAt")) == today_text] if prs_merged_today is not None else None
needs_triage = sum(1 for i in issues_open if any(l.get("name") == "needs-triage" for l in i.get("labels", [])))

# ---- suites / CI 门禁 ----
# 与合并门禁同口径：最新一个已完成且非取消的 run 是裁决；更新的 run 在跑时另标"进行中"。
def main_verdict(workflow):
    runs = (snapshot_section("main_runs", workflow) or [])[:10]
    if not runs:
        return "unknown"
    verdict = next((r.get("conclusion") for r in runs
                    if r.get("status") == "completed" and r.get("conclusion") not in (None, "", "cancelled")), None) or "unknown"
    return verdict + ("（新一轮进行中）" if runs[0].get("status") != "completed" else "")
# 套件只认已配置的 Pipeline suites 工作流；配成别的（如 CI）时它不存在，不能把 CI 的 run 当成第二个结果
suites = main_verdict("Pipeline suites") if (cfg.get("merge_gate") or {}).get("main_workflow") == "Pipeline suites" else "unknown"
ci = main_verdict("CI"); CI_SUITES_LANE = subprocess.check_output(["node", os.path.join(os.path.dirname(_HERE), "ci-target-config.mjs"), "--get", "suitesLane"], text=True).rstrip("\n")

# ---- CI 现状（每拍）：runner、排队、WIP 等待、热修挡板。健康线在 node-health.json 的 ci_standards（node_health.py）----
CI_RUNNER_PREFIX = os.environ.get("ZF_CI_RUNNER_PREFIX", "cihost-ci")  # default mirrors config.sh
def runner_pool(r):
    labels = set(r.get("labels") or [])
    if f"{CI_RUNNER_PREFIX}-postsubmit" in labels:
        return "Postsubmit"
    if labels & {CI_RUNNER_PREFIX, f"{CI_RUNNER_PREFIX}-light", f"{CI_RUNNER_PREFIX}-priority", CI_SUITES_LANE}:
        return "PR"
    if f"{CI_RUNNER_PREFIX}-main" in labels:
        return "main 专用"
    if r.get("name", "").startswith("zf-mac"):
        return "Mac"
    return "其他"
runners = gh_key_cache.read_or_empty("runners", os.environ.get("ZF_REPO", ""))
runners = [{"name": r.get("name"), "status": r.get("status"), "busy": r.get("busy"), "labels": [label.get("name") for label in r.get("labels", []) if isinstance(label, dict)]} for r in runners if isinstance(r, dict)] if isinstance(runners, list) else []
pools = {}
for r in runners:
    pool = pools.setdefault(runner_pool(r), {"total": 0, "online": 0, "busy": 0})
    pool["total"] += 1
    pool["online"] += r.get("status") == "online"
    pool["busy"] += bool(r.get("busy")) and r.get("status") == "online"
queued_runs, running_runs = dashboard_ci_runs.run_counts(snapshot_section("unfinished_runs"), cfg.get("tick_seconds"), os.environ.get("ZF_REPO"))
pr_pools = [pools["PR"]] if "PR" in pools else []
pr_online = sum(p["online"] for p in pr_pools)
ready_units = [u for u in units if u.get("stage") == "ready-to-merge"]
ci_live = {
    "pools": pools,
    "values": {
        "runners_online": sum(p["online"] for p in pools.values()) if runners else None,
        "pr_runner_busy_pct": round(100 * sum(p["busy"] for p in pr_pools) / pr_online) if pr_online and queued_runs else None,
        "queued_runs": queued_runs,
        "wip_waiting": sum(1 for u in ready_units if u.get("ci_wip_wait")),
    },
    "running_runs": running_runs,
    "ready": len(ready_units),
    "hotpatch_ready": sum(1 for u in ready_units if u.get("hotpatch")),
    "spend": read_json(f"{A}/ci-spend.json") or {},
}

# 控制旋钮：每个旋钮管什么、现在的值。改法：让 CTO 通过 PR 修改 config.template.json。
KNOBS = [
    ("max_workers", "同时在岗的 AI 员工数（开发、返工、评审共用）。", None),
    ("issue_intake.max_ready", "等待合并的单元超过它就暂停接新 issue，先把在制品清掉。", 30),
    ("issue_intake.ready_buffer", "慢拍保持的可启动 pending 缓冲量；null 时等于 max_workers。", None),
    ("issue_intake.refill_max", "每次 refill 最多新收的 issue 数。", 2),
    ("batch_max", "合并车道每拍最多合并几个。", 4),
    ("loop_breaker_rounds", "连续打回几轮触发一次仲裁评审，再不收敛交 supervisor。", 5),
    ("auto_merge", "自动合并开关。", None),
    ("focus_mode", "all = 全部推进；release = 只推发布路径。", "all"),
    ("tick_seconds", "调度一拍的间隔（秒）。", 120),
    ("models.implement", "开发 / 返工用的模型。", None),
    ("models.review", "质检用的模型。", None),
]
def knob_value(path, default):
    value = cfg
    for part in path.split("."):
        value = value.get(part) if isinstance(value, dict) else None
    if value is None and path == "issue_intake.ready_buffer":
        return cfg.get("max_workers", default)
    return default if value is None else value
knobs = [{"key": k, "value": knob_value(k, d), "meaning": m} for k, m, d in KNOBS]

# ---- CI/CD 尾部：infra 构建与生产部署 ----
infra_runs = (snapshot_section("infra_runs") or [])[:3]
def ssh_out(cmd):
    try:
        return subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", os.environ.get("ZF_CIHOST_HOST", "cihost"), cmd],
                              capture_output=True, text=True, timeout=20).stdout
    except Exception:
        return ""
# 部署事实来自 GitHub Deployment。低频主机对账看容器的运行镜像 digest 和镜像 revision label；发现与最近记录不符时，把观测写成新的 production Deployment。
def sha_epoch(sha):
    try:
        out = subprocess.run(["git", "-C", ROOT, "show", "-s", "--format=%ct", sha],
                             capture_output=True, text=True, timeout=10).stdout.strip()
        return int(out) if out else None
    except Exception:
        return None
def sha_date(sha):
    e = sha_epoch(sha)
    return time.strftime("%Y-%m-%d", time.gmtime(e)) if e else None
DEPLOYMENT_READER = os.path.join(_HERE, "..", "production-deployment-read.sh")
deployment_records = []
deployment_readable = False
try:
    result = subprocess.run(["bash", DEPLOYMENT_READER, DEPLOYMENT_REPO], capture_output=True, text=True,
                            timeout=660, env={**os.environ, "ZF_PRODUCTION_DEPLOYMENT_STATUS_TTL_SECONDS": "300"})
    if result.returncode == 0:
        deployment_records = json.loads(result.stdout or "[]")
        deployment_readable = isinstance(deployment_records, list)
        if not deployment_readable:
            deployment_records = []
except (OSError, ValueError, subprocess.TimeoutExpired):
    pass

def full_sha(sha):
    try:
        out = subprocess.run(["git", "-C", ROOT, "rev-parse", "--verify", f"{sha}^{{commit}}"],
                             capture_output=True, text=True, timeout=10).stdout.strip()
        return out if re.fullmatch(r"[0-9a-f]{40}", out) else None
    except Exception:
        return None

def deployment_images(records):
    digests, sources = {}, {}
    for record in records:
        payload = record.get("payload") or {}
        images = payload.get("images") or {}
        image_shas = payload.get("image_shas") or {}
        fallback = payload.get("sha") or record.get("sha")
        if not isinstance(images, dict):
            continue
        for name, digest in images.items():
            if name in digests or not isinstance(digest, str):
                continue
            source = full_sha(image_shas.get(name) or fallback or "")
            if source:
                digests[name] = digest
                sources[name] = source
    return digests, sources

recorded_digests, recorded_sources = deployment_images(deployment_records)
observed_pairs = {}
dashboard_read_only = os.environ.get("MAC_AUTOPILOT_READ_ONLY") == "1"
RECONCILIATION_MARKER = os.path.join(A, "production-reconciliation-checked")
RECONCILIATION_INTERVAL_SECONDS = 1800  # How often the host is compared with the newest production Deployment record.
try:
    reconciliation_due = time.time() - os.path.getmtime(RECONCILIATION_MARKER) >= RECONCILIATION_INTERVAL_SECONDS
except OSError:
    reconciliation_due = True
if not dashboard_read_only and reconciliation_due and deployment_readable and deployment_records:
    # Source SHA = the running image's revision label, never an overlay dir name: rollback-6361-<sha> names what it rolled back (11-19).
    inspect_output = ssh_out("docker ps -q | xargs -r docker inspect --format '{{.Image}} "
                              "{{.Config.Image}} {{index .Config.Labels \"org.opencontainers.image.revision\"}}'")
    for line in inspect_output.splitlines():
        digest, image, revision = (line.split() + ["", "", ""])[:3]
        source = full_sha(revision) if re.fullmatch(r"[0-9a-f]{7,40}", revision) else ""
        if not source or not sha_epoch(source):
            continue
        name = re.sub(r"[:@].*$", "", image.split("/", 1)[-1])
        observed_pairs.setdefault(name, []).append((source, digest))
    try:
        with open(RECONCILIATION_MARKER, "w", encoding="utf-8") as marker:
            marker.write(str(int(time.time())))
    except OSError:
        pass
observed_sources, observed_digests = {}, {}
for name, pairs in observed_pairs.items():
    source, digest = min(pairs, key=lambda pair: sha_epoch(pair[0]))
    observed_sources[name] = source
    observed_digests[name] = digest

def record_reconciliation():
    if not deployment_readable or not deployment_records or not observed_sources:
        return None
    changed = any(recorded_sources.get(name) != source or recorded_digests.get(name) != observed_digests.get(name)
                  for name, source in observed_sources.items())
    if not changed:
        return None
    sha = max(observed_sources.values(), key=sha_epoch)
    body = {
        "ref": sha, "environment": "production", "auto_merge": False, "required_contexts": [],
        "payload": {"sha": sha, "images": observed_digests, "image_shas": observed_sources,
                    "reconciled": True},
    }
    try:
        created = gh_caller.run_gh(["gh", "api", f"repos/{DEPLOYMENT_REPO}/deployments", "--input", "-"],
                                input=json.dumps(body), capture_output=True, text=True, timeout=35)
        if created.returncode != 0:
            raise RuntimeError((created.stderr or "create failed").strip()[:200])
        deployment_id = json.loads(created.stdout or "{}").get("id")
        if not isinstance(deployment_id, int):
            raise RuntimeError("create returned no deployment id")
        status = gh_caller.run_gh(["gh", "api", f"repos/{DEPLOYMENT_REPO}/deployments/{deployment_id}/statuses",
                                 "-f", "state=success", "-f", "environment=production",
                                 "-f", "description=reconciled production state"],
                                capture_output=True, text=True, timeout=35)
        if status.returncode != 0:
            raise RuntimeError((status.stderr or "success status failed").strip()[:200])
    except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as exc:
        print(f"gen_dashboard: production reconciliation record write failed: {exc}", file=sys.stderr)
        return None
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    return {"sha": sha, "success_at": now, "payload": body["payload"]}

reconciled = None if dashboard_read_only else record_reconciliation()
if reconciled:
    deployment_records.insert(0, reconciled)
_, image_deployed = deployment_images(deployment_records)
dep = sorted(((sha_epoch(x), x) for x in set(image_deployed.values())), reverse=True)
if dep:
    deployed_through = (sha_date(dep[0][1]), dep[0][1])
elif deployment_records:
    latest_sha = full_sha(deployment_records[0].get("sha") or "")
    deployed_through = (sha_date(latest_sha), latest_sha) if latest_sha else (None, None)
else:
    deployed_through = (None, None)

# ---- worktree / branch ----
wt_root = cfg.get("worktree_root") or os.path.join(os.path.expanduser("~"), ".zenoforge", "autopilot-wt")
tmp_wts = sorted(d for d in glob.glob(os.path.join(wt_root, "wt-*")) + glob.glob("/tmp/wt-pr*") if os.path.isdir(d) and ".preserved-" not in d)
try:
    branches = subprocess.run(["git", "-C", ROOT, "branch", "--format", "%(refname:short)"],
                              capture_output=True, text=True, timeout=15).stdout.split()
except Exception:
    branches = []

# ---- 环节漏斗 + 效率 ----
funnel = {}
for u in units:
    funnel[u["stage"]] = funnel.get(u["stage"], 0) + 1
first_pass = next((m.get("value") for m in ((read_json(f"{A}/node-health.json") or {}).get("metrics") or []) if m.get("id") == "review.first_pass_pct"), None)  # node_health's value: one computation
rc = sum(1 for u in units for h in u.get("history", []) if h.get("result") == "REQUEST-CHANGES")
def stage_minutes(u):
    h = u.get("history") or []
    if not h: return None
    try:
        t0 = calendar.timegm(time.strptime(h[0]["at"][:19], "%Y-%m-%dT%H:%M:%S"))
        return int((time.time() - t0) // 60)
    except Exception: return None
def stage_times(u):
    h = u.get("history") or []
    ts = []
    try:
        import calendar as _c
        pts = [_c.timegm(time.strptime(x["at"][:19], "%Y-%m-%dT%H:%M:%S")) for x in h]
        for i, x in enumerate(h):
            end = pts[i+1] if i+1 < len(pts) else time.time()
            ts.append({"stage": x["stage"], "min": int((end - pts[i]) // 60)})
    except Exception:
        pass
    return ts
for u in units:
    u["stage_times"] = stage_times(u)

# ---- 工作单旅程：在哪一步、时间花在干活还是等待、是否已上线 ----
WAIT_READY = ("approve", "ci-red", "carried", "land-retry", "merge-issued", "land-issued", "unblock", "unfreeze")
END_MARKS = ("merged", "landed", "closed", "obsolete", "supervisor-close", "pr-closed")
def is_ancestor(sha, tip):
    return bool(sha and tip) and subprocess.run(["git", "-C", ROOT, "merge-base", "--is-ancestor", sha, tip],
                                                capture_output=True, timeout=10).returncode == 0
# 改动只有在它碰到的每个镜像都发布到含它的版本后才算上线。按最新镜像判会把旧镜像里的改动当成已上线：2026-10-21
# 一个镜像一发布，看板就显示"0 项已合并待发布"，实际另一镜像停在 10-18，27 个改动没上线。
# packages/<名> 对应同名镜像；没有可见镜像的包（共享库、运行时包）按最旧的已部署镜像判。
_touched = {}
def touched_packages(sha):
    if sha not in _touched:
        try:
            out = subprocess.run(["git", "-C", ROOT, "show", "--name-only", "--format=", sha],
                                 capture_output=True, text=True, timeout=10).stdout
        except Exception:
            out = ""
        _touched[sha] = {f.split("/")[1] for f in out.split() if f.startswith("packages/") and f.count("/") >= 2}
    return _touched[sha]
def is_released(sha):
    if not sha or not dep:
        return False
    pkgs = touched_packages(sha)
    targets = {image_deployed[p] for p in pkgs if p in image_deployed}
    if pkgs - set(image_deployed):
        targets.add(dep[-1][1])
    return all(is_ancestor(sha, t) for t in (targets or {deployed_through[1]}))
def journey(u, now):
    marks = [(epoch_of(h.get("at", "")), h.get("stage") or h.get("ev") or "") for h in u.get("history") or []]
    marks = [m for m in marks if m[0]]
    split = {"work": 0, "ready": 0, "supervisor": 0}
    end = now
    for i, (t, st) in enumerate(marks):
        if st in END_MARKS:
            end = t
            break
        nxt = marks[i + 1][0] if i + 1 < len(marks) else now
        bucket = ("supervisor" if st == "supervisor-escalated"
                  else "ready" if any(k in st for k in WAIT_READY) else "work")
        split[bucket] += max(0, nxt - t) // 60
    stage = u.get("stage", "")
    last = marks[-1][1] if marks else ""
    sha = u.get("merge_sha") or u.get("land_sha")
    if stage == "landed":
        status = "live"          # 流水线脚本：main 就是它的发布
    elif stage == "merged":
        status = "reverted" if last == "merge-reverted" else "release-unknown" if not deployment_records else "released" if is_released(sha) else "awaiting-release"
    elif stage in ("closed", "done"):
        status = "closed"
    elif stage == "blocked-external":
        status = "blocked"       # 等前置 issue 交付后自动恢复，不是等主管
    elif stage == "parked":
        status = "parked"       # supervisor 裁决搁置（#4369）：不等人，也不派工
    elif stage == "supervisor-review" or stage == "needs-human":
        status = "waiting"
    elif stage in ("ready-to-merge", "landing"):
        status = "merge"
    elif stage.startswith(("review", "rereview", "repair")):
        status = "check"
    else:
        status = "develop"
    return {"status": status, "age_min": int(max(0, end - marks[0][0]) // 60) if marks else 0,
            "since_min": int(max(0, now - marks[-1][0]) // 60) if marks else 0,
            "split_min": {k: int(v) for k, v in split.items()},
            "rounds": sum(1 for _, st in marks if st in ("review-request-changes", "review-block"))}
eff_units = [{"id": u["id"], "age_min": stage_minutes(u), "tokens": u.get("tokens", 0)} for u in units]

alerts = []
for f in sorted(glob.glob(f"{A}/alerts/*.md"), key=os.path.getmtime)[-12:]:
    alerts += [l for l in open(f, errors="ignore").read().splitlines() if l.strip()][-3:]

def epoch_of(value):
    try:
        parsed = time.strptime(value[:19], "%Y-%m-%dT%H:%M:%S")
        return calendar.timegm(parsed)
    except Exception:
        return None

if cfg.get("focus_mode", "all") == "release":
    merge_epochs = [epoch_of(h.get("at", "")) for u in units for h in u.get("history", [])
                    if h.get("stage") in ("merged", "landed")]
    merge_epochs = [value for value in merge_epochs if value is not None]
    if merge_epochs:
        last_merge_epoch = max(merge_epochs)
    else:
        unit_starts = [epoch_of((u.get("history") or [{}])[0].get("at", "")) for u in units]
        unit_starts = [value for value in unit_starts if value is not None]
        last_merge_epoch = min(unit_starts) if unit_starts else time.time()
    if time.time() - last_merge_epoch > 7200:
        alerts.append("[focus] bottleneck: release mode has had no merged unit for over 2 hours; inspect the release gate and critical queue")

for u in units:
    u["journey"] = journey(u, time.time())
merged_count = sum(1 for u in units if u.get("stage") in ("merged", "landed"))

# ---- 前段：收单 → triage → advisor → 实现队列 → 发布等待 ----
# 只读。每一块各自 try：GitHub 或 lib.sh 出错只让那一块显示"数据不可用"，其余照常。每个数字的健康线 / 不健康线
# 写在 front.standards（结构同 ci_standards），状态在 front.status，看板只负责画。
# GitHub 计数缓存 5 分钟（缓存文件在 dashboard.data.js 旁边）；失败时最多沿用 30 分钟前的缓存并标注。
dashboard_output = os.environ.get("MAC_AUTOPILOT_DASHBOARD_OUTPUT", f"{A}/dashboard.data.js")
FRONT_CACHE_PATH = os.environ.get("MAC_AUTOPILOT_FRONT_CACHE",
                                  os.path.join(os.path.dirname(os.path.abspath(dashboard_output)), "front-cache.json"))
FRONT_CACHE_SECONDS, FRONT_STALE_SECONDS = 300, 1800
# (label, 名称, 数量健康, 数量不健康, 滞留小时健康, 滞留小时不健康, 含义)；顺序即流水线顺序（docs/agents/issue-pipeline.md "Chain"）。
# 初值：triage / advisor 每 5 分钟一拍，积压应在几小时内清空；ready-for-agent 按约 2 天 / 5 天产能；
# 等人回复和等 PR 落地的阶段允许以天计。数字不对就改这里和 NODE-HEALTH.md，不要放宽判断。
FRONT_STAGES = [
    ("needs-triage", "待分诊", 10, 30, 6, 24, "新 issue 等 triage 批处理。积压久 = triage 没在跑或每批处理太少。"),
    ("finish-first", "先等已有 PR", 20, 50, 48, 120, "已有 PR 覆盖同一范围，等它落地后回到待分诊。久 = 那个 PR 卡住了。"),
    ("needs-info", "等提单人回复", 10, 30, 72, 168, "等提单人回答问题（人的时间，允许以天计）。久 = 该催或关。"),
    ("needs-advisor", "待顾问裁决", 10, 30, 12, 48, "分诊 / 实现判断不了的票等 advisor 批处理裁决。久 = 顾问批处理没产出。"),
    ("needs-recut", "待拆票", 5, 15, 24, 72, "顾问判定过大，等拆成子票。"),
    ("ready-for-agent", "待实现总量", 60, 150, 168, 336, "开放且带 ready 标签的总票数，包含已有单元、阻塞和停放；可派发数见队列拆分。"),
    ("awaiting-release", "已合并等发布", 40, 80, 24, 72, "代码已合并、还没有生产验收证据的票。久 = 发布列车挡住了或验收没跑。"),
    ("awaiting-pipeline-sync", "直落等入库", 3, 10, 2, 12, "非产品票的提交已推送，等流水线检出看到它。久 = 同步停了。"),
]
FRONT_ADVISOR_FAIL = ("job-failed", "job-timeout", "prompt-quarantined", "model-config-blocked",
                      "browser-unavailable", "persistence-retry", "selection-incomplete")
front_standards, front_values, front_na = {}, {}, set()

def front_std(key, desc, healthy, unhealthy, higher, unit, meaning, source):
    front_standards[key] = {"desc": desc, "healthy": healthy, "unhealthy": unhealthy, "higher_is_better": higher,
                            "unit": unit, "meaning": meaning, "source": source}

def front_judge(value, sd):
    if value is None or not sd:
        return "NO-DATA"
    if (value >= sd["healthy"]) if sd["higher_is_better"] else (value <= sd["healthy"]):
        return "OK"
    if (value <= sd["unhealthy"]) if sd["higher_is_better"] else (value >= sd["unhealthy"]):
        return "UNHEALTHY"
    return "WARN"

def front_error(ex):
    text = (str(ex).strip().splitlines() or [type(ex).__name__])[-1]
    return (type(ex).__name__ + ": " + text)[:240]

def front_hours_since(epoch, now):
    return None if epoch is None else round(max(0, now - epoch) / 3600, 1)

def front_run(argv, timeout, **kw):
    proc = gh_caller.run_gh(argv, caller_frame=sys._getframe(1), capture_output=True, text=True, timeout=timeout, **kw) if argv and argv[0] == "gh" else subprocess.run(argv, capture_output=True, text=True, timeout=timeout, **kw)
    if proc.returncode != 0:
        error = RuntimeError(f"{argv[0]} exit {proc.returncode}: " + ((proc.stderr or "").strip().splitlines() or [""])[-1][:200])
        error.stdout = proc.stdout
        raise error
    return proc.stdout

# 每个 worker 的累计字节：network-traffic.py monitor 每 60 秒写 state/traffic-workers.json（键 wt:<unit> / unit:<scope>）
worker_traffic = read_json(os.path.join(AGENT_HOME, "state", "traffic-workers.json")) or {}; engine_repo = os.environ.get("ZF_ENGINE_REPO") or repo_identity.origin_repo(os.environ.get("ZF_ENGINE_REPO_DIR") or os.environ.get("ZF_ENGINE_DIR") or _HERE)
try: live_workers_data = live_workers.collect(wl, units, UNIT_PREFIX_TRANSIENT, os.environ.get("ZF_LUNA_DIR", os.path.join(os.environ.get("WORKER_SCRATCH_ROOT", os.path.expanduser("~/.zenoforge/scratch")), "luna")), os.path.join(AGENT_HOME, "web-advisor-provider-jobs"), SUP, worker_traffic, SESSION_ROOT, engine_repo=engine_repo)
except Exception as e: live_workers_data = {"error": live_workers.error_with_traceback(e)}
add_fetch_meta(live_workers_data, utc_at(live_workers_data.get("generated_epoch")), 300)

try: factory_data = factory_trend.collect(AGENT_HOME, units, {w["unit"] for w in wl if w["alive"]}, os.path.join(AGENT_HOME, "engine-versions"), os.path.join(A, "factory-trend.cache.json"), traffic=worker_traffic, max_workers=cfg["max_workers"], runtime=A, worktree_root=wt_root, repo_root=ROOT)
except Exception as e: factory_data = {"error": str(e)[:200]}
add_fetch_meta(factory_data, file_fetched_at(os.path.join(A, "factory-trend.cache.json")), 900)

try:
    rulings_file = zf_config_file("state/rulings.json") or os.path.join(_HERE, "..", "state", "rulings.json")
    founder_data = founder_reqs.collect(units, os.environ.get("ZF_REPO", ""), str(rulings_file), A, AGENT_HOME, os.path.join(_HERE, "..", "lib.sh"))
except Exception as e:
    founder_data = {"error": str(e)[:200]}
add_fetch_meta(founder_data, file_fetched_at(os.path.join(A, "founder-reqs.cache.json")), 900)

ISSUE_TITLES_PATH = os.environ.get("MAC_AUTOPILOT_ISSUE_TITLES_CACHE", os.path.join(A, "issue-titles.json"))
try:
    title_repo = os.environ.get("ZF_REPO", "")
    known = dashboard_titles.known_titles(units, (read_json(FRONT_CACHE_PATH) or {}).get("github", {}).get("stages", []), title_repo)
    dashboard_titles.fill_titles((live_workers_data.get("items") or []) + (factory_data.get("archive") or []), known,
                                 ISSUE_TITLES_PATH, front_run, title_repo)
except Exception:
    pass

def front_unit_active(pattern):
    """正在运行的 systemd 用户单元名（按通配符）；systemctl 不可用返回 None。"""
    try:
        out = subprocess.run(["systemctl", "--user", "list-units", pattern, "--state=active", "--no-legend", "--plain"],
                             capture_output=True, text=True, timeout=5).stdout
    except Exception:
        return None
    return [line.split()[0] for line in out.splitlines() if line.strip()]

def front_cache_has_triage_split(cached):
    return triage_split.cache_has_filter(cached)

def front_github_stages(now, repo_slug=None):
    repo_slug = repo_slug or os.environ.get("ZF_REPO", "")
    cached, age = dashboard_repos.cache_get(FRONT_CACHE_PATH, repo_slug, os.environ.get("ZF_REPO", ""), now, FRONT_CACHE_SECONDS, read_json)
    if cached and isinstance(cached.get("search_counts"), dict) and front_cache_has_triage_split(cached):
        return cached["stages"], cached["search_counts"], {"cached": True, "stale": False, "age_s": int(age), "error": None, "fetched_at": utc_at(cached["fetched_epoch"]), "freshness_window_s": FRONT_CACHE_SECONDS}
    try:
        if not re.fullmatch(r"[\w.-]+/[\w.-]+", repo_slug): raise RuntimeError("ZF_REPO 必须是 owner/repo")
        owner, name = repo_slug.split("/", 1)
        repo_queries = [("issues_open", "is:issue is:open"), ("issues_closed", "is:issue is:closed"), ("prs_open", "is:pr is:open"), ("prs_merged", "is:pr is:merged"), ("prs_closed_unmerged", "is:pr is:closed is:unmerged"), ("prs_merged_24h", f"is:pr is:merged merged:>={time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now - 86400))}")]; stage_queries = [(row[0], f"is:issue is:open label:{row[0]}") for row in FRONT_STAGES]; terms = [term for _, term in repo_queries + stage_queries]; vars = "$owner:String!,$name:String!," + ",".join(f"$q{i}:String!" for i in range(len(terms)))
        stage_fields = triage_split.graphql_stage_fields(FRONT_STAGES)
        query = ("query(" + vars + "){repository(owner:$owner,name:$name){" + stage_fields + "}" +
                 "".join(f"c{i}:search(query:$q{i},type:ISSUE,first:1){{issueCount}}" for i in range(len(terms))) + "}")
        args = ["gh", "api", "graphql", "-F", f"owner={owner}", "-F", f"name={name}", *[arg for i, term in enumerate(terms) for arg in ("-F", f"q{i}=repo:{repo_slug} {term}")]]
        payload = json.loads(front_run(args + ["-f", "query=" + query], 30))
        repo = ((payload or {}).get("data") or {}).get("repository") if isinstance(payload, dict) else None
        if not isinstance(repo, dict):
            first = ((payload.get("errors") or [{}])[0].get("message") if isinstance(payload, dict) else None) or "GitHub 返回无数据"
            raise RuntimeError(str(first)[:200])
        repo["a0"] = triage_split.complete_needs_triage_pages(repo.get("a0") or {}, owner, name, front_run)
        stages = [triage_split.stage(row[0], repo.get(f"a{i}") or {}) for i, row in enumerate(FRONT_STAGES)]
        if all(s["count"] is None for s in stages): raise RuntimeError("GitHub 返回的阶段计数为空")
        data = (payload or {}).get("data") or {}
        search_counts = {key: (data.get(f"c{i}") or {}).get("issueCount") for i, (key, _) in enumerate(repo_queries)}
        search_counts["stages"] = {label: (data.get(f"c{i + len(repo_queries)}") or {}).get("issueCount") for i, (label, _) in enumerate(stage_queries)}
        search_count_error = "; ".join(str(e.get("message") or "") for e in (payload.get("errors") or []) if isinstance(e, dict))[:200] or "GitHub 搜索未返回计数"
        search_counts["errors"] = {**{key: search_count_error for key, value in search_counts.items() if key != "stages" and not isinstance(value, int)}, **{f"stages.{key}": search_count_error for key, value in search_counts["stages"].items() if not isinstance(value, int)}}
        dashboard_repos.cache_store(FRONT_CACHE_PATH, repo_slug, os.environ.get("ZF_REPO", ""), now, stages, search_counts, read_json)
        return stages, search_counts, {"cached": False, "stale": False, "age_s": 0, "error": None, "fetched_at": utc_at(now), "freshness_window_s": FRONT_CACHE_SECONDS}
    except Exception as ex:
        stale, age = dashboard_repos.cache_get(FRONT_CACHE_PATH, repo_slug, os.environ.get("ZF_REPO", ""), now, FRONT_STALE_SECONDS, read_json)
        if stale and front_cache_has_triage_split(stale):
            return stale["stages"], stale.get("search_counts"), {"cached": True, "stale": True, "age_s": int(age), "error": front_error(ex), "fetched_at": utc_at(stale["fetched_epoch"]), "freshness_window_s": FRONT_CACHE_SECONDS}
        raise

def front_stage_rows(now, front):
    raw, counts, meta = front_github_stages(now); by_label = {s["label"]: s for s in raw}; rows = []
    for label, name, c_ok, c_bad, i_ok, i_bad, meaning in FRONT_STAGES:
        s = by_label.get(label) or {}
        oldest, count = s.get("oldest"), s.get("count")
        idle = 0 if count == 0 else front_hours_since(epoch_of(oldest.get("updated_at") or "") if oldest else None, now)
        rows.append({"label": label, "name": name, "count": count, "oldest": oldest, "idle_hours": idle, "items": s.get("items") or [], "excluded": s.get("excluded")})
        front_std(f"stage.{label}.count", f"{name}（{label}）数量", c_ok, c_bad, False, "个", meaning, triage_split.count_source(label))
        front_std(f"stage.{label}.idle_hours", f"{name}最久滞留", i_ok, i_bad, False, "小时", "该阶段里最久没动的那张票，距上次更新多久（label 变化或评论都会刷新，是时间下限）。" + meaning, triage_split.idle_source(label))
        front_values[f"stage.{label}.count"] = count; front_values[f"stage.{label}.idle_hours"] = idle
    dashboard_ready_queue.add_front_data(front, now, by_label.get("ready-for-agent", {}).get("count"), FRONT_STAGES, FRONT_CACHE_PATH, ROOT, front_run, front_error, FRONT_CACHE_SECONDS, FRONT_STALE_SECONDS, units, read_json, AGENT_HOME, front_std, front_values)
    return rows, counts, meta

def front_advisor_snapshot():
    script = ('source "$1/lib.sh" >/dev/null 2>&1 || { echo "cannot source engine/lib.sh" >&2; exit 3; }\n'
              "set -o pipefail\n"
              "advisor_batch_job_json | jq -c '{job_id, started_at, input_bytes, members: [.members[]? | .issue]}' || exit 4\n"
              "echo ---\n"
              "advisor_batch_state_read | jq -c '[.deferred_issue_ids[]?]' || exit 4\n"
              'echo "${LOG_DIR:-}"\n')
    job_text, _, rest = front_run(["bash", "-c", script, "bash", os.environ.get("ZF_ENGINE_DIR") or os.path.join(ROOT, "engine")], 30, cwd=ROOT).partition("---\n")
    deferred_text, _, log_dir = rest.partition("\n")
    job = json.loads(job_text) if job_text.strip() else None
    return job, json.loads(deferred_text or "[]"), log_dir.strip()

def front_advisor_results(log_dir):
    """批处理每拍写一个 advisor-batch-<时间>.result.json（outcome / applied_count）；今日失败数、最后一次裁决都从它来。"""
    names = sorted(glob.glob(os.path.join(log_dir, "advisor-batch-*.result.json")), reverse=True)[:800]
    out = {"ticks_today": 0, "failures_today": 0, "applied_today": 0, "outcomes_today": {}, "last_tick_at": None,
           "last_outcome": None, "last_ruling_at": None, "last_ruling_applied": None, "log_since": None, "files": len(names)}
    for path in names:
        result = read_json(path)
        if not isinstance(result, dict):
            continue
        at = result.get("recorded_at")
        out["log_since"] = at or out["log_since"]
        if out["last_tick_at"] is None:
            out["last_tick_at"], out["last_outcome"] = at, result.get("outcome")
        applied = as_int(result.get("applied_count"))
        if applied and out["last_ruling_at"] is None:
            out["last_ruling_at"], out["last_ruling_applied"] = at, applied
        if session_date_of(at) == today_text:
            outcome = str(result.get("outcome") or "unknown")
            out["ticks_today"] += 1
            out["applied_today"] += applied
            out["outcomes_today"][outcome] = out["outcomes_today"].get(outcome, 0) + 1
            if outcome in FRONT_ADVISOR_FAIL or as_int(result.get("exit_code")):
                out["failures_today"] += 1
    return out

def front_advisor_panel(now, waiting):
    job, deferred, log_dir = front_advisor_snapshot()
    log_dir = log_dir or os.path.join(AGENT_HOME, "logs")
    results = front_advisor_results(log_dir)
    units_active = front_unit_active(f"{UNIT_PREFIX_TRANSIENT}-web-advisor-provider-*")
    job_age_min = round((now - job["started_at"]) / 60, 1) if job and isinstance(job.get("started_at"), (int, float)) else None
    last_ruling = epoch_of(results["last_ruling_at"] or "")
    since_epoch = epoch_of(results["log_since"] or "")
    # 积压为 0 时没有"久未裁决"这回事（不判）；没有任何裁决记录时，以日志起点为下限。
    lag_known = last_ruling is not None
    lag = front_hours_since(last_ruling if lag_known else since_epoch, now)
    if waiting == 0:
        front_na.add("advisor.ruling_lag_hours")
    panel = {
        "job": ({"job_id": job.get("job_id"), "started_epoch": job.get("started_at"), "age_min": job_age_min,
                 "input_bytes": job.get("input_bytes"), "members": job.get("members") or [],
                 "worker_active": (any(str(job.get("job_id")) in name for name in units_active) if units_active is not None else None)}
                if job else None),
        "deferred": deferred, "waiting": waiting, **results,
        "ruling_lag_is_lower_bound": (not lag_known) and waiting != 0,
    }
    front_std("advisor.job_age_min", "顾问批处理本轮已运行", 20, 60, False, "分钟",
              "批处理任务从启动到现在多久。过去的批次 3–15 分钟内出结果或失败；一小时还没动静 = 卡住，等超时或人工处理。",
              "lib.sh advisor_batch_job_json 的 started_at")
    front_std("advisor.failures_today", "顾问批处理今日失败次数", 2, 6, False, "次",
              "今日（会话日）批处理拍里 outcome 为失败类（job-failed / 超时 / 隔离 / provider 不可用等）的次数。偶发 1–2 次是网络，成批 = 顾问通道坏了。",
              "日志 advisor-batch-*.result.json")
    front_std("advisor.ruling_lag_hours", "距上次顾问裁决（有积压时）", 6, 24, False, "小时",
              "上一次批处理真正落下裁决（applied_count > 0）到现在多久；没有待裁决的票时不判。日志里一次裁决都没有时，按日志起点算下限。积压在等而它一直变大 = 顾问环节没产出。",
              "日志 advisor-batch-*.result.json 的 applied_count")
    front_values["advisor.job_age_min"] = job_age_min if job else 0
    front_values["advisor.failures_today"] = results["failures_today"]
    front_values["advisor.ruling_lag_hours"] = lag
    return panel

def front_advisor_loop_panel(now):
    """autopilot 评审循环里的顾问（第 2 次打回后问顾问）：裁决进 units 的 .cto_rulings，事件记在 history。"""
    counts, last = {"advisor-ruling": 0, "advisor-unavailable": 0}, {"advisor-ruling": None, "advisor-unavailable": None}
    for u in units:
        for h in u.get("history") or []:
            kind = h.get("stage") or h.get("ev")
            if kind not in counts:
                continue
            when = epoch_of(h.get("at", ""))
            if when and session_date_of(h.get("at")) == today_text:
                counts[kind] += 1
            if when and (last[kind] is None or when > last[kind]):
                last[kind] = when
    asked = counts["advisor-ruling"] + counts["advisor-unavailable"]
    pct = round(100 * counts["advisor-unavailable"] / asked) if asked else None
    front_std("advisor_loop.fail_pct_today", "评审循环顾问：今日没拿到裁决的比例", 10, 50, False, "%",
              "与体检指标 loop.advisor_fail_pct 同一条线，只算今日。高 = 顾问 provider 不可用，返工照常继续但没有顾问意见。",
              "units.json 历史：advisor-unavailable ÷（advisor-ruling + advisor-unavailable）")
    front_values["advisor_loop.fail_pct_today"] = pct
    iso = lambda e: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(e)) if e else None
    return {"rulings_today": counts["advisor-ruling"], "unavailable_today": counts["advisor-unavailable"],
            "last_ruling_at": iso(last["advisor-ruling"]), "last_unavailable_at": iso(last["advisor-unavailable"]),
            "asking_now": sum(1 for u in units if u.get("advisor_pid") is not None and alive(u.get("advisor_pid")))}

def front_triage_panel(now, backlog):
    """triage 的记录在流水线效率账 metrics/efficiency-YYYY-MM.jsonl：run-triage*.sh 每分诊完一张票写一条 stage-exited needs-triage。"""
    months = {datetime.fromtimestamp(t, ZoneInfo("UTC")).strftime("%Y-%m") for t in (now, now - 86400 * 2)}
    done, entered, last = set(), {}, None
    for month in sorted(months):
        path = os.path.join(AGENT_HOME, "metrics", f"efficiency-{month}.jsonl")
        try:
            size = os.path.getsize(path)
            with open(path, "rb") as stream:
                stream.seek(max(0, size - 6_000_000))
                lines = stream.read().decode(errors="ignore").splitlines()[1 if size > 6_000_000 else 0:]
        except OSError:
            continue
        for line in lines:
            if '"run-triage' not in line:
                continue
            try: ev = json.loads(line)
            except ValueError: continue
            if not str(ev.get("writer", "")).startswith("run-triage"):
                continue
            when = epoch_of(ev.get("ts", ""))
            if not when:
                continue
            if ev.get("event_type") == "stage-exited" and ev.get("stage") == "needs-triage":
                last = max(last or 0, when)
                if session_date_of(ev.get("ts")) == today_text:
                    done.add(ev.get("issue"))
            elif ev.get("event_type") == "stage-entered" and session_date_of(ev.get("ts")) == today_text:
                entered[ev.get("stage")] = entered.get(ev.get("stage"), 0) + 1
    batches = sorted(glob.glob(os.path.join(AGENT_HOME, "logs", "triage-triage-batch-*.log")))
    batch_stamp = re.search(r"-(\d{8}T\d{6}Z)-", os.path.basename(batches[-1])) if batches else None
    batch_at = (datetime.strptime(batch_stamp.group(1), "%Y%m%dT%H%M%SZ").strftime("%Y-%m-%dT%H:%M:%SZ")) if batch_stamp else None
    running = front_unit_active(f"{UNIT_PREFIX_TRANSIENT}-triage-batch*.service")
    idle_min = None if last is None else round((now - last) / 60)
    if backlog == 0:  # 没有积压就没有"该出活而没出活"，两条都不判
        front_na.update(("triage.last_done_age_min", "triage.done_today"))
    front_std("triage.last_done_age_min", "距上次分诊完成一张票（有积压时）", 30, 120, False, "分钟",
              "triage 每 5 分钟一拍；待分诊有积压时，上一张票分诊完成到现在超过 2 小时 = triage 没在出活。没有积压时不判。",
              "流水线效率账 efficiency-*.jsonl：run-triage*.sh 的 stage-exited needs-triage")
    front_std("triage.done_today", "今日已分诊的票", 20, 5, True, "张",
              "今日（会话日）分诊完成的不同 issue 数。待分诊有积压时它应当接近每日来单量；没有积压时不判。",
              "流水线效率账 efficiency-*.jsonl")
    front_values["triage.last_done_age_min"] = idle_min
    front_values["triage.done_today"] = len(done)
    return {"done_today": len(done), "last_done_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(last)) if last else None,
            "last_batch_at": batch_at, "running": (bool(running) if running is not None else None),
            "routed_today": entered, "backlog": backlog}

def front_release_panel(now, awaiting):
    train = release_train_state
    alerts_path = f"{A}/alerts/release.md"
    held_lines = []
    try:
        with open(alerts_path, encoding="utf-8", errors="ignore") as stream:
            held_lines = [l for l in stream.read().splitlines()[-400:] if "RELEASE-HELD" in l]
    except OSError:
        pass
    last_line = held_lines[-1] if held_lines else ""
    cand = re.search(r"candidate=([0-9a-f]+)", last_line)
    held_epochs = [epoch_of(l.lstrip("[")) for l in held_lines if cand and f"candidate={cand.group(1)} " in l]
    held_epochs = [e for e in held_epochs if e]
    held_images = []
    if "supervised release needed:" in last_line:
        for part in last_line.split("supervised release needed:", 1)[1].split(";"):
            image, _, why = part.strip().partition("\t")
            if image:
                held_images.append({"image": image, "reason": why.strip()})
    holding = train.get("status") == "held"
    hold_hours = front_hours_since(min(held_epochs), now) if (holding and held_epochs) else (0 if not holding else None)
    deployed_sha = deployed_through[1]
    main_sha = subprocess.run(["git", "-C", ROOT, "rev-parse", "HEAD"], capture_output=True, text=True, timeout=10).stdout.strip()
    deployed_epoch, main_epoch = (sha_epoch(deployed_sha) if deployed_sha else None), sha_epoch(main_sha)
    lag = round(max(0, main_epoch - deployed_epoch) / 3600, 1) if deployed_epoch and main_epoch else None
    behind = None
    if deployed_sha and main_sha:
        out = subprocess.run(["git", "-C", ROOT, "rev-list", "--count", f"{deployed_sha}..{main_sha}"],
                             capture_output=True, text=True, timeout=10).stdout.strip()
        behind = int(out) if out.isdigit() else None
    front_std("release.hold_hours", "发布列车被挡住了多久", 2, 8, False, "小时",
              "列车状态为 held（待主管发布：新 migration / fleet 滚动）时，同一候选被挡的时长；没被挡记 0。自动发布已授权，挡住超过 8 小时就是流程缺口。",
              "release-train.json 的 status + alerts/release.md 的 RELEASE-HELD")
    front_std("release.main_ahead_hours", "生产落后 main 的小时数", 6, 24, False, "小时",
              "生产最新已部署提交与 main 头提交的时间差。发布列车每 15 分钟一拍，落后超过 24 小时 = 发布环节卡住。",
              "production Deployment / 容器 compose 目录里的提交 × git 提交时间")
    front_values["release.hold_hours"] = hold_hours
    front_values["release.main_ahead_hours"] = lag
    return {"train_status": train.get("status"), "candidate": train.get("candidate"), "held": holding,
            "held_since": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(min(held_epochs))) if held_epochs else None,
            "last_held_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(max(held_epochs))) if held_epochs else None,
            "held_images": held_images, "last_held_line": last_line[:600],
            "prod_sha": (deployed_sha or "")[:12] or None, "main_sha": main_sha[:12] or None,
            "main_ahead_commits": behind, "awaiting_release": awaiting}

release_train_path = f"{A}/release-train.json"; release_train_state = read_json(release_train_path) or {}; add_fetch_meta(release_train_state, file_fetched_at(release_train_path), 900); add_fetch_meta(release, file_fetched_at(f"{A}/release.json"), 900)
front = {"errors": {}}
front_now = front_started = time.time(); intake_laneless_health.add_front_priority_data(front, front_now, A, os.environ.get("ZF_REPO", ""), front_run, ROOT, AGENT_HOME, front_std, front_values)
try:
    front["stages"], front["search_counts"], front["github"] = front_stage_rows(front_now, front)
except Exception as ex:
    front["stages"], front["search_counts"], front["github"], front["ready_queue"] = [], None, None, None
    front["errors"]["stages"] = front_error(ex)
def front_count(label):
    return next((s["count"] for s in front["stages"] if s["label"] == label), None)
for section, build in (
    ("advisor", lambda: front_advisor_panel(front_now, front_count("needs-advisor"))),
    ("advisor_loop", lambda: front_advisor_loop_panel(front_now)),
    ("triage", lambda: front_triage_panel(front_now, front_count("needs-triage"))),
    ("release", lambda: front_release_panel(front_now, front_count("awaiting-release"))),
):
    try:
        front[section] = build()
    except Exception as ex:
        front[section] = None
        front["errors"][section] = front_error(ex)
for panel_name in ("advisor", "triage", "release"): add_fetch_meta(front[panel_name], utc_at(front_now), 900) if isinstance(front.get(panel_name), dict) else None
front["standards"] = front_standards; front["values"] = front_values
front["status"] = {k: ("N/A" if k in front_na else front_judge(front_values.get(k), sd)) for k, sd in front_standards.items()}
front["elapsed_s"] = round(time.time() - front_started, 2); dashboard_now = time.time(); line_pause_file = os.environ.get("AUTOPILOT_PAUSE_FILE") or os.path.join(AGENT_HOME, "PAUSE"); factory_home = os.environ.get("ZF_FACTORY_HOME") or os.environ.get("ZF_HOME") or AGENT_HOME
pause_states = dashboard_factory_live.read_pause_states(line_pause_file, os.path.join(factory_home, "PAUSE"), dashboard_now); factory_pause_state = pause_states["zenoforge_factory"]; dashboard_pause = {"since": factory_pause_state["since"], "reason": factory_pause_state["reason"]} if factory_pause_state["paused"] is True else None
source_freshness = dashboard_source_freshness.read_sources(A, dashboard_now, cfg.get("tick_seconds"), (dashboard_pause or {}).get("since"), factory_pause_state["paused"] is True); advisor_loop = front.get("advisor_loop"); add_fetch_meta(advisor_loop, source_freshness["units"]["fetched_at"], source_freshness["units"]["window_s"]) if isinstance(advisor_loop, dict) else None
factory_live = dashboard_factory_live.read_live(factory_home, dashboard_now, today_text, session_date_of); engine_live = {"pin": dashboard_factory_live.engine_live_pin(AGENT_HOME), "fetched_at": utc_at(dashboard_now)}; front.update(fetched_at=(front.get("github") or {}).get("fetched_at"), stale=bool((front.get("github") or {}).get("stale")), freshness_window_s=(front.get("github") or {}).get("freshness_window_s", FRONT_CACHE_SECONDS))
target_factory_repo = repo_identity.origin_repo(os.path.join(factory_home, "checkout")) or os.environ.get("ZF_FACTORY_REPO") or os.environ.get("ZF_REPO") or ""
current_target_repo = repo_identity.origin_repo(ROOT) or os.environ.get("ZF_FACTORY_TARGET_REPOSITORY") or os.environ.get("ZF_FACTORY_REPO") or ""
target_sections, target_sources, target_worker_report = dashboard_targets.load_target_sections(
    os.environ.get("ZF_FACTORY_CONFIG_FILE") or os.path.join(AGENT_HOME, "factories.json"),
    os.environ.get("ZF_HOST_ID"), engine_repo, os.environ.get("ZF_FACTORY_NAME") or "default",
    current_target_repo, A, line_pause_file, dashboard_now, factory_home, target_factory_repo,
)
for section in target_sections:
    if dashboard_targets._normal_repo(section.get("repo")) == dashboard_targets._normal_repo(target_factory_repo):
        section["delivery"] = {
            "engine_pin": engine_live.get("pin"),
            "merge_lanes": factory_live.get("merge_lane_stations", []),
            "merged_today": len(factory_live.get("merge_lane_today", [])),
        }
try:
    dashboard_targets.assert_target_provenance(target_sections, target_sources)
except ValueError as error:
    raise SystemExit("dashboard target provenance mismatch: " + str(error))
ci_live.update(fetched_at=source_freshness["ci_live"]["fetched_at"], freshness_window_s=source_freshness["ci_live"]["window_s"], stale=source_freshness["ci_live"]["stale"]); station_data = read_json(f"{A}/station-health.json") or {}; station_data.update(fetched_at=source_freshness["stations"]["fetched_at"], freshness_window_s=source_freshness["stations"]["window_s"], stale=source_freshness["stations"]["stale"])
factory_repo = os.environ.get("ZF_FACTORY_REPO") or os.environ.get("ZF_REPO") or engine_repo; repo_sections = dashboard_repos.sections(os.environ.get("ZF_DASHBOARD_REPOS"), os.environ.get("ZF_REPO", ""), engine_repo, live_workers_data.get("items") or [], front, lambda repo: front_github_stages(front_now, repo), factory_live=factory_live, factory_repo=factory_repo, now=dashboard_now, dora_config=cfg.get("dora_metrics"), dora_cache_path=os.environ.get("MAC_AUTOPILOT_DORA_CACHE", os.path.join(A, "dora-metrics.json"))); issue_flow_view = issue_flow.load_dashboard_view(AGENT_HOME, issue_flow.ZENOFORGE_REPO, dashboard_now, units) if factory_repo == issue_flow.ZENOFORGE_REPO else None; issue_flow_data = issue_flow_view["report"] if issue_flow_view else None; issue_flow_html = issue_flow_view["html"] if issue_flow_view else ""

data = {
    "generated": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "repo": os.environ.get("ZF_REPO", ""),
    "coordination": coordination_observer.snapshot(),
    "repo_sections": repo_sections,
    "target_sections": target_sections,
    "target_worker_report": target_worker_report,
    "engine_live": engine_live,
    "pipeline_pauses": pause_states,
    "live_workers": live_workers_data,
    "factory": factory_data, "founder_reqs": founder_data,
    "units": units, "workers": wl, "release": release, "cost": cost_data, "cost_ledger": cost_ledger,
    "traffic": traffic, "front": front, "stations": station_data, "issue_flow": issue_flow_data, "issue_flow_html": issue_flow_html,
    "release_train": release_train_state,
    "config": {
        "models": cfg["models"], "max_workers": cfg["max_workers"],
        "daily_token_budget": cfg["daily_token_budget"],
        "pricing": pricing, "pricing_note": cfg.get("pricing_note", ""),
        "focus_mode": cfg.get("focus_mode", "all"),
        "auto_merge": cfg.get("auto_merge"), "tick_seconds": cfg.get("tick_seconds"),
        "waste": cfg.get("waste", {}),
    },
    "totals": {
        "issues_open": len(issues_open), "needs_triage": needs_triage,
        "prs_open": len(prs_open), "merged_today": merged_today,
        "worktrees": tmp_wts, "branches": branches,
        "suites": suites, "ci": ci,
        "infra_latest": (infra_runs[0] if infra_runs else {}),
        "deployed_through": {"sha": (deployed_through[1] or "")[:12], "date": deployed_through[0]},
        "main_head": subprocess.run(["git", "-C", ROOT, "rev-parse", "--short", "HEAD"],
                      capture_output=True, text=True, timeout=10).stdout.strip(),
    },
    "ci_runs": {"main": snapshot_section("main_runs", "CI")},
    "funnel": funnel,
    "efficiency": {
        "review_first_pass": first_pass, "review_sent_back": rc,
        "delivered_reports": sum(1 for w in wl if w["output"]),
        "wasted_workers": sum(1 for w in wl if not w["alive"] and not w.get("harvested") and not w["output"]),
        "total_tokens": sum(w["tokens"] for w in wl),
        "eff_units": eff_units,
    },
    "summary": {
        "live_workers": sum(1 for w in wl if w["alive"]), "max_workers": cfg["max_workers"],
        "total_tokens": sum(w["tokens"] for w in wl),
        "ready_to_merge": funnel.get("ready-to-merge", 0), "merged": merged_count,
        "real_daily_tokens": real_daily_tokens,
        "billable_daily_tokens": cost_data["today"]["billable"],
        "real_daily_cost": cost_data["today"]["dollars"],
        "sessions_today": cost_data["today"]["sessions"],
        "token_efficiency": token_efficiency, "tokens_per_merged": token_efficiency["fresh_tokens_per_merged"],
        "dollars_per_merged": cost_data["today"]["dollars"] / len(merged_today) if merged_today else 0,
        "focus_mode": cfg.get("focus_mode", "all"),
        "alert_count": len(alerts),
    },
    "alerts_tail": alerts[-8:],
    "ci_live": ci_live, "source_freshness": source_freshness,
    "knobs": knobs,
    # One source of standards: node_health.py writes the scorecard, meanings and work-order bounds each tick.
    "standards": {**dashboard_source_freshness.annotate_standards(read_json(f"{A}/node-health.json") or {}, source_freshness), "paused": dashboard_pause, "fetched_at": source_freshness["node_health"]["fetched_at"], "freshness_window_s": source_freshness["node_health"]["window_s"], "stale": source_freshness["node_health"]["stale"]},
}
dashboard_now_epoch = time.time()
dashboard_history = dashboard_trends.record(os.path.join(A, "dashboard-trends.json"),
    dashboard_overview.trend_samples(data), dashboard_now_epoch, 3600, 14)
data["overview"] = dashboard_overview.build_overview(data, dashboard_history, dashboard_now_epoch)
dashboard_payload.publish_dashboard(data, dashboard_output)
