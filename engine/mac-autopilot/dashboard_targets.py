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


def _rows(path, key):
    rows = _read_dict(path).get(key)
    return [row for row in rows if isinstance(row, dict)] if isinstance(rows, list) else None


def _pause(path):
    marker = dashboard_factory_live.read_pause_marker(path)
    if marker is None:
        return {"paused": None, "since": None, "reason": None}
    if marker.get("error"):
        return {"paused": None, "since": None, "reason": None}
    return {"paused": True, "since": marker.get("since"), "reason": marker.get("reason")}


def _target(name, repo, runtime_dir, pause_file, now, luna_workers):
    pause = _pause(pause_file)
    units_path = os.path.join(runtime_dir, "units.json")
    workers_path = os.path.join(runtime_dir, "workers.json")
    health_path = os.path.join(runtime_dir, "node-health.json")
    config = _read_dict(os.path.join(runtime_dir, "config.json"))
    freshness = dashboard_source_freshness.read_sources(
        runtime_dir, now, config.get("tick_seconds"), pause.get("since"), pause.get("paused")
    )
    units = ledger_history.load_units(runtime_dir) if os.path.isfile(units_path) else None
    if units is not None:
        units = [dict(row, repo=row.get("repo") or repo) for row in units if isinstance(row, dict)]
    workers = _rows(workers_path, "workers")
    if workers is not None:
        workers = [dict(row, repo=row.get("repo") or repo) for row in workers]
    if workers is None and luna_workers is not None:
        workers = [dict(row, repo=repo) for row in luna_workers if isinstance(row, dict)]
        sampled_at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
        freshness["workers"].update(at=sampled_at, fetched_at=sampled_at, age_s=0, stale=False)
    health = _read_dict(health_path) if os.path.isfile(health_path) else None
    if health is not None:
        health = dashboard_source_freshness.annotate_standards(health, freshness)
        node_freshness = freshness["node_health"]
        health.update(
            fetched_at=node_freshness["fetched_at"],
            freshness_window_s=node_freshness["window_s"],
            stale=node_freshness["stale"],
            paused=pause,
        )
    else:
        freshness["node_health"] = None
    if units is None:
        freshness["units"] = None
    if workers is None:
        freshness["workers"] = None
    return {
        "name": name,
        "repo": repo,
        "units": units,
        "workers": workers,
        "health": health,
        "pause": pause,
        "source_freshness": {
            "units": freshness["units"],
            "workers": freshness["workers"],
            "node_health": freshness["node_health"],
        },
    }


def _runtime_dir(state_root, host_id):
    if re.fullmatch(r"[a-z0-9][a-z0-9-]{0,31}", host_id or ""):
        host_runtime = os.path.join(state_root, "hosts", host_id, ".scratch-supervisor", "autopi")
        if os.path.isdir(host_runtime):
            return host_runtime
    checkout_runtime = os.path.join(state_root, "checkout", ".scratch-supervisor", "autopi")
    if os.path.isdir(checkout_runtime):
        return checkout_runtime
    return os.path.join(state_root, "hosts", host_id or "", ".scratch-supervisor", "autopi")


def _name(repo, fallback="target"):
    slug = repo.rsplit("/", 1)[-1] if isinstance(repo, str) else ""
    value = re.sub(r"[^a-z0-9-]+", "-", slug.lower()).strip("-")
    return value or fallback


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
        targets.append({
            "name": name,
            "repo": repo,
            "state_root": os.path.realpath(state_root),
            "runtime_dir": _runtime_dir(state_root, host_id),
            "pause_file": pause_file,
        })
    return targets


def _add_source(targets, name, repo, state_root, runtime_dir, pause_file):
    if not repo or not state_root or any(target["repo"].casefold() == repo.casefold() for target in targets):
        return
    targets.append({
        "name": name or _name(repo),
        "repo": repo,
        "state_root": os.path.realpath(state_root),
        "runtime_dir": runtime_dir,
        "pause_file": pause_file,
    })


def load_target_sections(config_path, host_id, primary_repo, current_name, current_repo,
                         current_runtime, current_pause_file, now=None, factory_home=None,
                         factory_repo=None, luna_workers_by_root=None):
    now = time.time() if now is None else float(now)
    targets = _configured_targets(config_path, host_id)
    current_root = os.path.dirname(os.path.dirname(os.path.realpath(current_runtime))) if current_runtime else ""
    if current_pause_file:
        current_root = os.path.realpath(os.path.dirname(current_pause_file))
    current_name = current_name if current_name and current_name != "default" else _name(current_repo)
    _add_source(targets, current_name, current_repo, current_root, current_runtime, current_pause_file)
    if factory_home and factory_repo:
        factory_home = os.path.realpath(factory_home)
        _add_source(
            targets,
            _name(factory_repo),
            factory_repo,
            factory_home,
            _runtime_dir(factory_home, host_id),
            os.path.join(factory_home, "PAUSE"),
        )
    targets.sort(key=lambda target: target["repo"].casefold() != (primary_repo or "").casefold())
    sections = []
    for target in targets:
        luna_workers = None
        if luna_workers_by_root:
            luna_workers = luna_workers_by_root.get(os.path.realpath(target["state_root"]))
        if luna_workers is None:
            luna_dir = os.path.join(target["state_root"], "scratch", "luna")
            if os.path.isdir(luna_dir):
                luna_workers = dashboard_factory_live.read_luna_workers(target["state_root"], now)
        sections.append(_target(
            target["name"], target["repo"], target["runtime_dir"],
            target["pause_file"], now, luna_workers,
        ))
    sources = [{"name": target["name"], "repo": target["repo"], "state_root": target["state_root"]}
               for target in targets]
    return sections, sources


def _normal_repo(value):
    if not isinstance(value, str) or not value.strip():
        return None
    value = value.strip().removesuffix(".git").rstrip("/")
    if "://" in value:
        value = value.split("://", 1)[1].split("/", 1)[-1]
    elif value.startswith("git@") and ":" in value:
        value = value.split(":", 1)[-1]
    return value.casefold()


def _contains(root, path):
    try:
        return os.path.commonpath((os.path.realpath(root), os.path.realpath(path))) == os.path.realpath(root)
    except (OSError, ValueError):
        return False


def assert_target_provenance(sections, sources):
    errors = []
    roots = sorted(sources, key=lambda source: len(os.path.realpath(source["state_root"])), reverse=True)
    for section in sections:
        expected = _normal_repo(section.get("repo"))
        for stage in ("units", "workers"):
            rows = section.get(stage)
            for row in rows if isinstance(rows, list) else []:
                if not isinstance(row, dict):
                    continue
                identity = row.get("key") or row.get("unit") or row.get("id") or stage
                for field in ("repo", "repository", "target_repository"):
                    actual = _normal_repo(row.get(field))
                    if actual and expected and actual != expected:
                        errors.append(f"{section.get('name')} ({section.get('repo')}) {stage} {identity} has {field} {row.get(field)}, expected {section.get('repo')}")
                workdir = row.get("workdir") or row.get("cwd")
                if isinstance(workdir, str) and workdir:
                    foreign = next((source for source in roots
                                    if _normal_repo(source.get("repo")) != expected
                                    and _contains(source["state_root"], workdir)), None)
                    if foreign:
                        errors.append(f"{section.get('name')} ({section.get('repo')}) {stage} {identity} workdir {workdir} is under {foreign.get('repo')} runtime")
    if errors:
        raise ValueError("; ".join(errors[:8]))
