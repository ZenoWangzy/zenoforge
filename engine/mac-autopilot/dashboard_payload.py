import hashlib
import json
import os
import re
import tempfile


PAGE_KEYS = frozenset((
    "alerts_tail", "ci_live", "ci_runs", "config", "coordination", "cost", "cost_ledger", "efficiency",
    "engine_live", "factory", "founder_reqs", "front", "generated", "issue_flow", "issue_flow_html",
    "knobs", "live_workers", "overview", "partial", "pipeline_pauses", "release", "release_train", "repo",
    "repo_sections", "source_freshness", "standards", "stations", "summary", "target_sections",
    "target_worker_report", "totals", "traffic", "units", "workers",
))
DETAIL_ARRAY_KEYS = frozenset(("units", "workers", "repo_sections", "target_sections"))
DETAIL_GROUPS = {
    "core": frozenset(PAGE_KEYS - DETAIL_ARRAY_KEYS - frozenset(("overview", "target_worker_report"))),
    "work": frozenset(("units", "workers")),
    "repositories": frozenset(("repo_sections", "target_sections", "target_worker_report")),
}
OVERVIEW_FIELDS = frozenset(("attention", "generated", "nav_status_counts", "partial", "paused", "signals", "status", "status_label"))
OVERVIEW_ROW_FIELDS = frozenset(("action", "detail", "label", "module", "severity", "wait_seconds"))
SIGNAL_FIELDS = frozenset(("display", "id", "label", "reference", "status", "supporting_reference", "trend", "unit", "value", "window"))
SIGNAL_TREND_FIELDS = frozenset(("state", "values", "window"))
CI_RUN_FIELDS = frozenset(("completed_at", "completedAt", "conclusion", "created_at", "createdAt", "databaseId", "displayTitle", "headSha", "html_url", "name", "run_id", "runNumber", "startedAt", "status", "updatedAt", "url", "workflow_id", "workflow_name", "workflowName"))
UNIT_FIELDS = frozenset(("critical", "id", "issue", "journey", "lane", "pr", "stage", "title", "tokens"))
JOURNEY_FIELDS = frozenset(("age_min", "rounds", "since_min", "split_min", "status"))
SPLIT_FIELDS = frozenset(("ready", "supervisor", "work"))
TARGET_FIELDS = frozenset(("delivery", "health", "name", "pause", "release", "release_train", "repo", "source_freshness", "units", "workers"))
TARGET_UNIT_FIELDS = frozenset(("id", "title"))
TARGET_WORKER_FIELDS = frozenset(("cwd_repo", "id", "key", "repo", "unit"))
WORKER_FIELDS = frozenset(("activity", "alive", "model", "started", "type", "unit"))
WORKER_ACTIVITY_FIELDS = frozenset(("cmd", "say"))
TARGET_FRESHNESS_FIELDS = frozenset(("at", "fetched_at", "freshness_window_s", "paused", "paused_since", "stale", "window_s"))
DELIVERY_FIELDS = frozenset(("engine_pin", "merge_lanes", "merged_today"))
LANE_FIELDS = frozenset(("at", "detail", "lane", "total"))
METRIC_FIELDS = frozenset((
    "data_at", "desc", "detail", "healthy", "higher_is_better", "id", "meaning", "node", "sample_n",
    "short_window", "source", "source_at", "source_name", "source_paused", "source_paused_since",
    "source_stale", "standard_basis", "status", "trend_1h", "unhealthy", "value", "value_1h",
))
TREND_FIELDS = frozenset(("delta", "direction"))
TIME_SINK_FIELDS = frozenset((
    "desc", "healthy", "id", "meaning", "n", "p50", "p90", "source", "stat", "status", "total_hours",
    "unhealthy", "value",
))
UNIT_STANDARD_FIELDS = frozenset(("bug", "healthy"))
MECHANISM_FIELDS = frozenset((
    "bound_hours", "desc", "expected_idle", "held", "id", "last_event_at", "not_operating", "silent",
    "silent_hours", "supervisor",
))
CI_STANDARD_FIELDS = frozenset(("desc", "healthy", "higher_is_better", "meaning", "source", "unhealthy"))
REWORK_FIELDS = frozenset(("band", "median_repairs", "share_4plus", "units"))
STANDARDS_FIELDS = frozenset((
    "ci_standards", "fetched_at", "freshness_window_s", "generated", "generated_at", "host_missing",
    "mechanisms", "metrics", "paused", "rework_by_size", "source_commit", "stale", "time_sink_hours", "time_sinks",
    "trend_metrics", "unit_standards", "work_orders", "window_s",
))
WORK_ORDER_FIELDS = frozenset(("id", "over", "stage"))
EFFICIENCY_FIELDS = frozenset(("delivered_reports", "review_first_pass", "wasted_workers"))
COST_FIELDS = frozenset(("dollars", "sessions", "unestimated_sessions", "unit"))
COST_ROW_FIELDS = frozenset((
    "cached", "cached_known", "failovers", "footer_tokens", "fresh", "in", "out", "phases", "raw", "runs",
    "ticket", "tokens", "uncached", "unit", "unknown_runs", "wall_min",
))
EVAL_FIELDS = frozenset(("labels", "last_24h"))
EVAL_LABEL_FIELDS = frozenset(("label", "model_wall_seconds", "runs", "tokens"))
ISSUE_FLOW_FIELDS = frozenset(("fetched_at", "source_error"))
TRAFFIC_FIELDS = frozenset((
    "budget", "category_gb_per_hour", "days", "fetched_at", "freshness_window_s", "gb_per_hour", "history",
    "paused", "paused_since", "stale", "status", "today_category_gb", "today_gb", "window_s",
))
TRAFFIC_HISTORY_FIELDS = frozenset(("gbh", "t"))
TRAFFIC_DAY_FIELDS = frozenset(("category_rx_gb", "coverage", "day", "partial", "rx_gb", "tx_gb"))
RELEASE_FIELDS = frozenset(("at", "fetched_at", "freshness_window_s", "paused", "paused_since", "stale", "steps", "window_s"))
RELEASE_STEP_FIELDS = frozenset(("note", "status", "step"))
RELEASE_TRAIN_FIELDS = frozenset((
    "candidate", "consecutive_failures", "fetched_at", "freshness_window_s", "images", "paused", "paused_since",
    "reason", "released_at", "released_sha", "stale", "status", "window_s",
))


def _keep_fields(row, fields):
    if isinstance(row, dict):
        for key in tuple(row):
            if key not in fields:
                del row[key]
    return row


def _keep_row_fields(rows, fields):
    if isinstance(rows, list):
        for row in rows:
            _keep_fields(row, fields)
    return rows


def _keep_mapping_value_fields(rows, fields):
    if isinstance(rows, dict):
        for row in rows.values():
            _keep_fields(row, fields)


def _metrics(rows):
    _keep_row_fields(rows, METRIC_FIELDS)
    if isinstance(rows, list):
        for row in rows:
            trend = row.get("trend_1h") if isinstance(row, dict) else None
            _keep_fields(trend, TREND_FIELDS)
    return rows


def _compact_target(target):
    _keep_fields(target, TARGET_FIELDS)
    _keep_row_fields(target.get("units"), TARGET_UNIT_FIELDS)
    _keep_row_fields(target.get("workers"), TARGET_WORKER_FIELDS)
    health = target.get("health")
    if isinstance(health, dict):
        had_health = bool(health)
        if "metrics" in health:
            health["metrics"] = _metrics(health.get("metrics"))
        _keep_fields(health, frozenset(("metrics",)))
        if had_health and not health:
            health["metrics"] = []
    freshness = target.get("source_freshness")
    if isinstance(freshness, dict):
        for key, value in tuple(freshness.items()):
            if key in ("units", "workers", "node_health"):
                _keep_fields(value, TARGET_FRESHNESS_FIELDS)
            else:
                del freshness[key]
    pause = target.get("pause")
    _keep_fields(pause, frozenset(("paused", "since")))
    delivery = target.get("delivery")
    if isinstance(delivery, dict):
        _keep_fields(delivery, DELIVERY_FIELDS)
        _keep_row_fields(delivery.get("merge_lanes"), LANE_FIELDS)
    for name in ("release", "release_train"):
        release = target.get(name)
        if isinstance(release, dict):
            for key in tuple(release)[8:]:
                del release[key]
    return target


def _compact_standards(standards):
    if not isinstance(standards, dict):
        return standards
    standards["metrics"] = _metrics(standards.get("metrics"))
    standards["trend_metrics"] = _metrics(standards.get("trend_metrics"))
    unit_standards = standards.get("unit_standards")
    keys = WORK_ORDER_FIELDS | frozenset(unit_standards if isinstance(unit_standards, dict) else ())
    _keep_row_fields(standards.get("work_orders"), keys)
    _keep_row_fields(standards.get("time_sinks"), TIME_SINK_FIELDS)
    _keep_row_fields(standards.get("mechanisms"), MECHANISM_FIELDS)
    _keep_row_fields(standards.get("rework_by_size"), REWORK_FIELDS)
    _keep_mapping_value_fields(standards.get("ci_standards"), CI_STANDARD_FIELDS)
    _keep_mapping_value_fields(unit_standards, UNIT_STANDARD_FIELDS)
    _keep_fields(standards.get("paused"), frozenset(("reason", "since")))
    _keep_fields(standards, STANDARDS_FIELDS)
    return standards


def _compact_release(release):
    if not isinstance(release, dict):
        return release
    _keep_row_fields(release.get("steps"), RELEASE_STEP_FIELDS)
    _keep_fields(release, RELEASE_FIELDS)
    return release


def _compact_overview(overview):
    if not isinstance(overview, dict):
        return overview
    _keep_fields(overview, OVERVIEW_FIELDS)
    if isinstance(overview.get("attention"), list):
        overview["attention"] = _keep_row_fields(overview["attention"][:3], OVERVIEW_ROW_FIELDS)
    if isinstance(overview.get("signals"), list):
        overview["signals"] = _keep_row_fields(overview["signals"][:6], SIGNAL_FIELDS)
    for signal in overview.get("signals") or []:
        if not isinstance(signal, dict):
            continue
        _keep_fields(signal.get("trend"), SIGNAL_TREND_FIELDS)
        trend = signal.get("trend")
        if isinstance(trend, dict) and isinstance(trend.get("values"), list):
            trend["values"] = trend["values"][-30:]
    counts = overview.get("nav_status_counts")
    if isinstance(counts, dict):
        for value in counts.values():
            _keep_fields(value, frozenset(("bad", "warn")))
    return overview


def _compact_ci_runs(ci_runs):
    if not isinstance(ci_runs, dict):
        return ci_runs
    for key, rows in tuple(ci_runs.items()):
        if isinstance(rows, list):
            ci_runs[key] = _keep_row_fields(rows[:10], CI_RUN_FIELDS)
        elif isinstance(rows, dict):
            for nested_key, nested_rows in tuple(rows.items()):
                if isinstance(nested_rows, list):
                    rows[nested_key] = _keep_row_fields(nested_rows[:10], CI_RUN_FIELDS)
    return ci_runs


def compact_dashboard(data):
    for key in tuple(data):
        if key not in PAGE_KEYS:
            del data[key]
    data.setdefault("partial", False)
    _compact_overview(data.get("overview"))
    _compact_ci_runs(data.get("ci_runs"))
    _keep_row_fields(data.get("units"), UNIT_FIELDS)
    for unit in data.get("units") or []:
        if isinstance(unit, dict):
            journey = unit.get("journey")
            _keep_fields(journey, JOURNEY_FIELDS)
            if isinstance(journey, dict):
                _keep_fields(journey.get("split_min"), SPLIT_FIELDS)
    workers = data.get("workers")
    _keep_row_fields(workers, WORKER_FIELDS)
    if isinstance(workers, list):
        for worker in workers:
            if isinstance(worker, dict):
                _keep_fields(worker.get("activity"), WORKER_ACTIVITY_FIELDS)
    sections = data.get("target_sections")
    if isinstance(sections, list):
        for section in sections:
            if isinstance(section, dict):
                _compact_target(section)
    efficiency = data.get("efficiency")
    _keep_fields(efficiency, EFFICIENCY_FIELDS)
    issue_flow = data.get("issue_flow")
    _keep_fields(issue_flow, ISSUE_FLOW_FIELDS)
    cost = data.get("cost")
    if isinstance(cost, dict):
        _keep_row_fields(cost.get("per_unit"), COST_FIELDS)
    ledger = data.get("cost_ledger")
    if isinstance(ledger, dict):
        for key in ("by_unit", "by_ticket"):
            rows = ledger.get(key)
            if isinstance(rows, list):
                ledger[key] = _keep_row_fields(rows[:12], COST_ROW_FIELDS)
        evaluation = ledger.get("eval")
        if isinstance(evaluation, dict):
            labels = evaluation.get("labels")
            if isinstance(labels, list):
                evaluation["labels"] = _keep_row_fields(labels[:8], EVAL_LABEL_FIELDS)
            _keep_fields(evaluation, EVAL_FIELDS)
        _keep_fields(ledger, frozenset(("by_backend", "by_phase", "by_ticket", "by_unit", "eval", "fetched_at",
                                 "freshness_window_s", "last_24h", "paused", "paused_since", "stale", "unknown_runs")))
    _compact_standards(data.get("standards"))
    _compact_release(data.get("release"))
    _keep_fields(data.get("release_train"), RELEASE_TRAIN_FIELDS)
    traffic = data.get("traffic")
    if isinstance(traffic, dict):
        _keep_row_fields(traffic.get("history"), TRAFFIC_HISTORY_FIELDS)
        _keep_row_fields(traffic.get("days"), TRAFFIC_DAY_FIELDS)
        _keep_fields(traffic, TRAFFIC_FIELDS)
    return data


def _json_bytes(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode("utf-8")


def _write_atomic(path, body, prefix):
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=prefix, dir=parent)
    try:
        with os.fdopen(fd, "wb") as target:
            target.write(body)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def _asset_base(output):
    return os.path.splitext(os.path.abspath(output))[0]


def _write_immutable(path, body):
    if os.path.isfile(path):
        try:
            with open(path, "rb") as source:
                if source.read() == body:
                    return
        except OSError:
            pass
    _write_atomic(path, body, ".dashboard-detail-")


def overview_projection(data, resources, revision):
    overview = data.get("overview")
    if not isinstance(overview, dict):
        overview = {"status": "none", "status_label": "无数据", "signals": [], "attention": []}
    return {
        "schema": 1,
        "generated": data.get("generated"),
        "details_generated_at": data.get("generated"),
        "repo": data.get("repo", ""),
        "partial": bool(data.get("partial")),
        "revision": revision,
        "resources": resources,
        "overview": _compact_overview(dict(overview)),
    }


def write_dashboard_manifest(output, manifest):
    projection = {
        "schema": 1,
        "generated": manifest.get("generated"),
        "details_generated_at": manifest.get("details_generated_at"),
        "repo": manifest.get("repo", ""),
        "partial": bool(manifest.get("partial")),
        "revision": manifest.get("revision"),
        "resources": manifest.get("resources") if isinstance(manifest.get("resources"), dict) else {},
        "overview": _compact_overview(dict(manifest.get("overview") or {})),
    }
    body = b"window.DASH=" + _json_bytes(projection) + b";"
    _write_atomic(output, body, ".dashboard-overview-")
    return projection


def read_dashboard_manifest(output):
    try:
        with open(output, encoding="utf-8") as source:
            text = source.read().strip()
        if not text.startswith("window.DASH=") or not text.endswith(";"):
            return None
        value = json.loads(text[len("window.DASH="):-1])
        return value if isinstance(value, dict) and value.get("schema") == 1 and isinstance(value.get("resources"), dict) else None
    except (OSError, ValueError, TypeError):
        return None


def _read_resource(output, manifest, name):
    path, digest = _resource_path(output, manifest, name)
    with open(path, "rb") as source:
        body = source.read()
    if hashlib.sha256(body).hexdigest() != digest:
        raise ValueError(f"dashboard resource checksum does not match: {name}")
    asset = json.loads(body)
    if asset.get("resource") != name or asset.get("revision") != manifest.get("revision") or not isinstance(asset.get("data"), dict):
        raise ValueError(f"dashboard resource revision does not match: {name}")
    return asset["data"]


def _resource_path(output, manifest, name):
    reference = (manifest.get("resources") or {}).get(name)
    if not isinstance(reference, dict):
        raise ValueError(f"dashboard resource is missing: {name}")
    filename, digest = reference.get("url"), reference.get("sha256")
    if not isinstance(filename, str) or os.path.basename(filename) != filename or not re.fullmatch(r"[0-9a-f]{64}", str(digest or "")):
        raise ValueError(f"dashboard resource reference is invalid: {name}")
    if reference.get("revision") != manifest.get("revision"):
        raise ValueError(f"dashboard resource revision is invalid: {name}")
    if not re.fullmatch(rf".+\.{re.escape(name)}\.{digest}\.json", filename):
        raise ValueError(f"dashboard resource path is invalid: {name}")
    return os.path.join(os.path.dirname(os.path.abspath(output)), filename), digest


def dashboard_assets_present(output):
    manifest = read_dashboard_manifest(output)
    if not manifest or not re.fullmatch(r"[0-9a-f]{64}", str(manifest.get("revision") or "")):
        return False
    try:
        for name in DETAIL_GROUPS:
            path, _ = _resource_path(output, manifest, name)
            if not os.path.isfile(path) or os.path.getsize(path) == 0:
                return False
        return True
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return False


def dashboard_assets_complete(output):
    manifest = read_dashboard_manifest(output)
    if not manifest or not re.fullmatch(r"[0-9a-f]{64}", str(manifest.get("revision") or "")):
        return False
    try:
        for name in DETAIL_GROUPS:
            _read_resource(output, manifest, name)
        return True
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return False


def read_dashboard_resource(output, name):
    manifest = read_dashboard_manifest(output)
    if not manifest:
        raise ValueError("dashboard overview manifest is missing")
    return _read_resource(output, manifest, name)


def read_dashboard_details(output):
    manifest = read_dashboard_manifest(output)
    if not manifest:
        raise ValueError("dashboard overview manifest is missing")
    data = {}
    for name in DETAIL_GROUPS:
        data.update(_read_resource(output, manifest, name))
    return data


def _prune_detail_assets(output, resources):
    base = _asset_base(output)
    parent = os.path.dirname(base)
    for name in DETAIL_GROUPS:
        keep = {os.path.join(parent, reference["url"]) for reference in [resources[name]]}
        candidates = sorted(
            (os.path.join(parent, filename) for filename in os.listdir(parent)
             if filename.startswith(os.path.basename(base) + f".{name}.") and filename.endswith(".json")),
            key=os.path.getmtime, reverse=True,
        )
        keep.update(candidates[:6])
        for path in candidates:
            if path not in keep:
                try:
                    os.unlink(path)
                except FileNotFoundError:
                    pass


def publish_dashboard(data, output):
    full = compact_dashboard(data)
    group_data = {
        name: {key: full[key] for key in keys if key in full}
        for name, keys in DETAIL_GROUPS.items()
    }
    group_bodies = {name: _json_bytes(value) for name, value in group_data.items()}
    group_digests = {name: hashlib.sha256(body).hexdigest() for name, body in group_bodies.items()}
    revision = hashlib.sha256(_json_bytes(group_digests)).hexdigest()
    resources = {}
    for name in group_data:
        body = b'{"data":' + group_bodies[name] + b',"resource":' + _json_bytes(name) \
            + b',"revision":' + _json_bytes(revision) + b'}'
        digest = hashlib.sha256(body).hexdigest()
        filename = os.path.basename(_asset_base(output)) + f".{name}.{digest}.json"
        _write_immutable(os.path.join(os.path.dirname(os.path.abspath(output)), filename), body)
        resources[name] = {"url": filename, "sha256": digest, "revision": revision}
    manifest = overview_projection(full, resources, revision)
    write_dashboard_manifest(output, manifest)
    _prune_detail_assets(output, resources)
    return manifest
