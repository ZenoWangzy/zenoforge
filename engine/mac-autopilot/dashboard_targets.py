import glob
import json
import os
import re
import time
from functools import lru_cache

import dashboard_factory_live
import dashboard_source_freshness
import ledger_history
import repo_identity


def target_repositories(root, factory_checkout, current_fallback, factory_fallback):
    current_repo = repo_identity.origin_repo(root) or current_fallback
    factory_repo = repo_identity.origin_repo(factory_checkout) or factory_fallback
    return current_repo, factory_repo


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


@lru_cache(maxsize=512)
def _workdir_repo(workdir):
    if not isinstance(workdir, str) or not os.path.isabs(workdir):
        return None
    return repo_identity.origin_repo(os.path.realpath(workdir))


def _worker(row, repo):
    workdir = row.get("workdir") or row.get("cwd")
    cwd_repo = _workdir_repo(workdir) or row.get("cwd_repo")
    worker = dict(row, repo=row.get("repo") or repo)
    if cwd_repo:
        worker["cwd_repo"] = cwd_repo
    return worker


def _pause(path):
    marker = dashboard_factory_live.read_pause_marker(path)
    if marker is None:
        return {"paused": None, "since": None, "reason": None}
    if marker.get("error"):
        return {"paused": None, "since": None, "reason": None}
    return {"paused": True, "since": marker.get("since"), "reason": marker.get("reason")}


def _target(name, repo, runtime_dir, pause_file, now, luna_workers, current_units):
    pause = _pause(pause_file)
    units_path = os.path.join(runtime_dir, "units.json")
    workers_path = os.path.join(runtime_dir, "workers.json")
    health_path = os.path.join(runtime_dir, "node-health.json")
    release_path = os.path.join(runtime_dir, "release.json")
    release_train_path = os.path.join(runtime_dir, "release-train.json")
    config = _read_dict(os.path.join(runtime_dir, "config.json"))
    freshness = dashboard_source_freshness.read_sources(
        runtime_dir, now, config.get("tick_seconds"), pause.get("since"), pause.get("paused")
    )
    units = (
        ledger_history.unit_summaries(current_units)
        if current_units is not None
        else ledger_history.load_unit_summaries(runtime_dir) if os.path.isfile(units_path) else None
    )
    if units is not None:
        units = [dict(row, repo=row.get("repo") or repo) for row in units if isinstance(row, dict)]
    workers = _rows(workers_path, "workers")
    if workers is not None:
        workers = [_worker(row, repo) for row in workers]
    if luna_workers is not None:
        workers = workers or []
        positions = {
            row.get("key") or row.get("unit") or row.get("id"): index
            for index, row in enumerate(workers)
            if row.get("key") or row.get("unit") or row.get("id")
        }
        for row in luna_workers:
            worker = _worker(row, repo)
            identity = worker.get("key") or worker.get("unit") or worker.get("id")
            if identity in positions:
                index = positions[identity]
                workers[index] = {**workers[index], **worker}
            else:
                if identity:
                    positions[identity] = len(workers)
                workers.append(worker)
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
        "release": _read_dict(release_path) if os.path.isfile(release_path) else None,
        "release_train": _read_dict(release_train_path) if os.path.isfile(release_train_path) else None,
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


def _section_targets(config_path, host_id, current_name, current_repo, current_runtime,
                     current_pause_file, factory_home, factory_repo):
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
    return targets


def luna_input_paths(luna_root):
    paths = [luna_root]
    run_files = (
        "rc", "wrapper.pid", "codex.pid", "cwd", "gate-wait", "backend",
        "events.jsonl", "stderr.log", "stdout.log",
    )
    for run_dir in glob.glob(os.path.join(luna_root, "*")):
        key = os.path.basename(run_dir)
        paths.extend(os.path.join(run_dir, name) for name in run_files)
        paths.extend((
            os.path.join(run_dir, "brief.md"),
            os.path.join(luna_root, "briefs", f"{key}.md"),
            os.path.join(luna_root, key, key, "brief.md"),
        ))
        try:
            with open(os.path.join(run_dir, "cwd"), encoding="utf-8") as source:
                workdir = source.readline(4096).strip()
        except OSError:
            workdir = ""
        paths.extend(repo_identity.origin_config_paths(workdir))
    return paths


def _input_signature(path):
    try:
        stat = os.stat(path)
    except OSError:
        return None
    signature = [stat.st_mtime_ns, stat.st_ctime_ns, stat.st_size, stat.st_ino]
    if os.path.basename(path) in ("wrapper.pid", "codex.pid"):
        try:
            with open(path, encoding="utf-8") as source:
                pid = source.readline(32).strip()
        except OSError:
            pid = ""
        signature.append(dashboard_factory_live._pid_alive(pid))
    return signature


def _workdir_config_entry(workdir, cached):
    if isinstance(cached, dict):
        config_paths = cached.get("config_paths")
        signatures = cached.get("signatures")
        if (isinstance(config_paths, list) and all(isinstance(path, str) for path in config_paths)
                and isinstance(signatures, dict)
                and {path: _input_signature(path) for path in config_paths} == signatures):
            return {"config_paths": config_paths, "signatures": signatures}
    config_paths = sorted(repo_identity.origin_config_paths(workdir))
    return {
        "config_paths": config_paths,
        "signatures": {path: _input_signature(path) for path in config_paths},
    }


def _archive_workdir_inputs(archive_path, signature, cached):
    if (isinstance(cached, dict) and cached.get("signature") == signature
            and isinstance(cached.get("workdirs"), dict)):
        workdirs = {
            workdir: _workdir_config_entry(workdir, entry)
            for workdir, entry in cached["workdirs"].items()
            if isinstance(workdir, str) and os.path.isabs(workdir)
        }
    else:
        workdirs = {}
        for row in _rows(archive_path, "units") or []:
            workdir = row.get("workdir") or row.get("cwd")
            if isinstance(workdir, str) and os.path.isabs(workdir):
                workdirs.setdefault(workdir, _workdir_config_entry(workdir, None))
    config_paths = sorted({path for entry in workdirs.values() for path in entry["config_paths"]})
    return {"signature": signature, "workdirs": workdirs}, config_paths


def dashboard_target_input_paths(config_path, host_id, current_name, current_repo,
                                 current_runtime, current_pause_file, factory_home, factory_repo,
                                 archive_inputs):
    targets = _section_targets(
        config_path, host_id, current_name, current_repo, current_runtime,
        current_pause_file, factory_home, factory_repo,
    )
    paths = []
    luna_roots = set()
    archive_inputs = archive_inputs if isinstance(archive_inputs, dict) else {}
    current_archive_inputs = {}
    runtime_files = (
        "units.json", "units-archive.json", "workers.json", "node-health.json", "release.json",
        "release-train.json", "config.json", "pr-run-snapshot.json", "station-health.json",
        "merge-wait-last-good.json", "delivery-rows-last-good.json",
    )
    for target in targets:
        runtime_dir = target["runtime_dir"]
        state_root = target["state_root"]
        paths.extend(os.path.join(runtime_dir, name) for name in runtime_files)
        paths.extend((target["pause_file"], state_root))
        for filename, source_type in (("units.json", "units"), ("workers.json", "workers")):
            for row in _rows(os.path.join(runtime_dir, filename), source_type) or []:
                workdir = row.get("workdir") or row.get("cwd")
                if isinstance(workdir, str) and workdir:
                    paths.extend(repo_identity.origin_config_paths(workdir))
        archive_path = os.path.join(runtime_dir, "units-archive.json")
        signature = _input_signature(archive_path)
        archive_entry, config_paths = _archive_workdir_inputs(
            archive_path, signature, archive_inputs.get(archive_path),
        )
        current_archive_inputs[archive_path] = archive_entry
        paths.extend(config_paths)
        luna_root = os.path.join(state_root, "scratch", "luna")
        if state_root not in luna_roots:
            paths.extend(luna_input_paths(luna_root))
            luna_roots.add(state_root)
    return paths, current_archive_inputs


def load_target_sections(config_path, host_id, primary_repo, current_name, current_repo,
                         current_runtime, current_pause_file, now=None, factory_home=None,
                         factory_repo=None, *, current_units):
    now = time.time() if now is None else float(now)
    targets = _section_targets(
        config_path, host_id, current_name, current_repo, current_runtime,
        current_pause_file, factory_home, factory_repo,
    )
    first_repo = factory_repo or primary_repo or ""
    targets.sort(key=lambda target: target["repo"].casefold() != first_repo.casefold())
    luna_by_repo = {}
    luna_roots = set()
    luna_workers_seen = 0
    unattributed_luna_workers = 0
    targets_by_repo = {_normal_repo(target["repo"]): target for target in targets}
    for target in targets:
        state_root = os.path.realpath(target["state_root"])
        if state_root in luna_roots:
            continue
        luna_roots.add(state_root)
        luna_dir = os.path.join(state_root, "scratch", "luna")
        if not os.path.isdir(luna_dir):
            continue
        for repo in targets_by_repo:
            luna_by_repo.setdefault(repo, [])
        for row in dashboard_factory_live.read_luna_workers(state_root, now, limit=None):
            luna_workers_seen += 1
            workdir = row.get("workdir")
            cwd_repo = _workdir_repo(workdir)
            target = targets_by_repo.get(_normal_repo(cwd_repo)) if cwd_repo else None
            if target is None:
                unattributed_luna_workers += 1
                continue
            worker = dict(row, repo=target["repo"], cwd_repo=cwd_repo)
            luna_by_repo[_normal_repo(target["repo"])].append(worker)
    sections = []
    current_runtime_path = os.path.realpath(current_runtime) if current_runtime else None
    for target in targets:
        luna_workers = luna_by_repo.get(_normal_repo(target["repo"]))
        shared_units = current_units if current_units is not None and _normal_repo(target["repo"]) == _normal_repo(current_repo) \
            and os.path.realpath(target["runtime_dir"]) == current_runtime_path else None
        sections.append(_target(
            target["name"], target["repo"], target["runtime_dir"],
            target["pause_file"], now, luna_workers, shared_units,
        ))
    sources = [{"name": target["name"], "repo": target["repo"], "state_root": target["state_root"]}
               for target in targets]
    return sections, sources, {
        "luna_workers_seen": luna_workers_seen,
        "unattributed_luna_workers": unattributed_luna_workers,
    }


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
                    workdir_repo = _workdir_repo(workdir)
                    if stage == "workers":
                        cwd_repo = workdir_repo or row.get("cwd_repo")
                        if cwd_repo and expected and _normal_repo(cwd_repo) != expected:
                            errors.append(f"{section.get('name')} ({section.get('repo')}) worker {identity} cwd repo {cwd_repo}, expected {section.get('repo')}")
                    elif workdir_repo and expected and _normal_repo(workdir_repo) != expected:
                        errors.append(f"{section.get('name')} ({section.get('repo')}) unit {identity} workdir repo {workdir_repo}, expected {section.get('repo')}")
                    if stage == "units" or not workdir_repo:
                        foreign = next((source for source in roots
                                        if _normal_repo(source.get("repo")) != expected
                                        and _contains(source["state_root"], workdir)), None)
                    else:
                        foreign = None
                    if foreign:
                        errors.append(f"{section.get('name')} ({section.get('repo')}) {stage} {identity} workdir {workdir} is under {foreign.get('repo')} runtime")
    if errors:
        raise ValueError("; ".join(errors[:8]))
