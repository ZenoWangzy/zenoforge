import json
import os
import re
import time

import dashboard_factory_live
import dashboard_source_freshness
import ledger_history


def _read_dict(path):
    try:
        with open(path, encoding="utf-8") as source:
            value = json.load(source)
    except (OSError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


def _workers(runtime_dir):
    rows = _read_dict(os.path.join(runtime_dir, "workers.json")).get("workers")
    return [row for row in rows if isinstance(row, dict)] if isinstance(rows, list) else []


def _pause(path):
    marker = dashboard_factory_live.read_pause_marker(path)
    if marker is None:
        return {"paused": False, "since": None, "reason": None}
    if marker.get("error"):
        return {"paused": None, "since": None, "reason": None}
    return {"paused": True, "since": marker.get("since"), "reason": marker.get("reason")}


def _target(name, repo, runtime_dir, pause_file, now):
    pause = _pause(pause_file)
    health_file = os.path.join(runtime_dir, "node-health.json")
    health = _read_dict(health_file)
    config = _read_dict(os.path.join(runtime_dir, "config.json"))
    freshness = dashboard_source_freshness.read_sources(
        runtime_dir, now, config.get("tick_seconds"), pause.get("since"), pause.get("paused")
    )
    health = dashboard_source_freshness.annotate_standards(health, freshness)
    node_freshness = freshness["node_health"]
    health.update(
        fetched_at=node_freshness["fetched_at"],
        freshness_window_s=node_freshness["window_s"],
        stale=node_freshness["stale"],
        paused=pause,
    )
    return {
        "name": name,
        "repo": repo,
        "units": ledger_history.load_units(runtime_dir),
        "workers": _workers(runtime_dir),
        "health": health,
        "pause": pause,
        "source_freshness": {
            "units": freshness["units"],
            "workers": freshness["workers"],
            "node_health": node_freshness,
        },
    }


def _configured_targets(config_path, host_id):
    registry = _read_dict(config_path)
    factories = registry.get("factories")
    if registry.get("schema_version") != 1 or not isinstance(factories, list):
        return []
    targets = []
    for factory in factories:
        if not isinstance(factory, dict):
            continue
        name = factory.get("name")
        repo = factory.get("target_repository")
        state_root = factory.get("state_root")
        pause_file = factory.get("control_record")
        if not all(isinstance(value, str) and value for value in (name, repo, state_root, pause_file)):
            continue
        if not os.path.isabs(state_root) or not os.path.isabs(pause_file):
            continue
        if not pause_file.startswith(state_root + os.sep):
            continue
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,31}", host_id or ""):
            continue
        runtime_dir = os.path.join(state_root, "hosts", host_id, ".scratch-supervisor", "autopi")
        targets.append((name, repo, runtime_dir, pause_file))
    return targets


def load_target_sections(config_path, host_id, primary_repo, current_name, current_repo,
                         current_runtime, current_pause_file, now=None):
    now = time.time() if now is None else float(now)
    targets = _configured_targets(config_path, host_id)
    known_repos = {repo.casefold() for _, repo, _, _ in targets}
    if current_repo and current_runtime and current_repo.casefold() not in known_repos:
        targets.append((current_name or "default", current_repo, current_runtime, current_pause_file))
    targets.sort(key=lambda target: target[1].casefold() != (primary_repo or "").casefold())
    return [_target(name, repo, runtime_dir, pause_file, now) for name, repo, runtime_dir, pause_file in targets]
