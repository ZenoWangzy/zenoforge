#!/usr/bin/env python3
"""Append-only unit cost ledger and price table reader for the pipeline ROI reports."""
import fcntl
import gzip
import json
import os
import shutil
import tempfile
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path


EVENT_TYPES = frozenset(("unit-end", "ci-run-end", "gh-quota"))
MODEL_COUNTERS = ("input", "cached", "cache_write", "output", "reasoning", "tokens")


def _timestamp(value):
    if not isinstance(value, str):
        raise ValueError("event timestamp must be a string")
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("event timestamp must include a timezone")
    return parsed.astimezone(timezone.utc)


def _open_text(path):
    return gzip.open(path, "rt", encoding="utf-8") if str(path).endswith(".gz") \
        else open(path, encoding="utf-8")


def validate_event(event, audit=False):
    if not isinstance(event, dict) or event.get("schema_version") != 1 or event.get("record_type") != "event":
        raise ValueError("expected a schema_version 1 event")
    if event.get("event_type") not in EVENT_TYPES:
        raise ValueError(f"unknown event type: {event.get('event_type')!r}")
    if not isinstance(event.get("event_id"), str) or not event["event_id"]:
        raise ValueError("event_id is required")
    if not isinstance(event.get("host"), str) or not event["host"]:
        raise ValueError("host is required")
    _timestamp(event.get("ts"))
    if event["event_type"] == "unit-end":
        if not isinstance(event.get("repo"), str) or not event["repo"].strip():
            if not audit:
                raise ValueError(f"unit-end {event['event_id']} requires repo")
        if not isinstance(event.get("unit"), dict) or not isinstance(event.get("tickets"), list):
            raise ValueError("unit-end requires unit and tickets")
        if not isinstance(event.get("models"), list):
            raise ValueError("unit-end requires models")
        for model in event["models"]:
            if not isinstance(model, dict):
                raise ValueError("model counters must be objects")
            for name in MODEL_COUNTERS:
                value = model.get(name)
                if value is not None and (type(value) is not int or value < 0):
                    raise ValueError(f"invalid {name} token count")
    return event


def ledger_path(home, ts):
    month = _timestamp(ts).strftime("%Y-%m")
    return Path(home) / "metrics" / f"units-{month}.jsonl"


def _rows(path):
    if not path.exists():
        return
    with _open_text(path) as source:
        yield from _objects(source)


def _ledger_sort_key(path):
    name = Path(path).name
    return name.removesuffix(".gz"), not name.endswith(".gz")


def _ledger_paths(metrics):
    paths = [*metrics.glob("units-*.jsonl"), *metrics.glob("units-*.jsonl.gz")]
    return sorted(paths, key=_ledger_sort_key)


def _objects(lines):
    for line in lines:
        if not line.strip():
            continue
        try:
            value = json.loads(line)
        except ValueError:
            continue
        if isinstance(value, dict):
            yield value


def _event_batch(path, previous):
    stat = path.stat()
    size, modified = stat.st_size, stat.st_mtime_ns
    compressed = path.name.endswith(".gz")
    if previous and previous[0] == size and previous[1] == modified \
            and (compressed or previous[2] == size):
        return [], (size, modified, size)
    if compressed:
        with _open_text(path) as source:
            return list(_objects(source)), (size, modified, size)
    offset = previous[2] if previous and size >= previous[2] \
        and not (size == previous[0] and modified != previous[1]) else 0
    with path.open("rb") as source:
        source.seek(offset)
        data = source.read(size - offset)
    newline = data.rfind(b"\n")
    complete = data[:newline + 1] if newline >= 0 else b""
    rows = list(_objects(complete.decode("utf-8").splitlines()))
    return rows, (size, modified, offset + len(complete))


def read_jsonl_batches(paths, cursors=None):
    previous = cursors or {}
    batches = []
    for path in sorted(paths, key=_ledger_sort_key):
        name = str(path.resolve())
        rows, stamp = _event_batch(path, previous.get(name))
        batches.append((path, stamp, rows))
    return batches


def read_event_batches(home, cursors=None):
    metrics = Path(home) / "metrics"
    if not metrics.is_dir():
        return []
    return read_jsonl_batches(_ledger_paths(metrics), cursors)


def _archive_contains_source(path, archive):
    try:
        with path.open("rb") as source, gzip.open(archive, "rb") as compressed:
            while chunk := source.read(65536):
                if compressed.read(len(chunk)) != chunk:
                    return False
            while compressed.read(65536):
                pass
        return True
    except (OSError, EOFError):
        return False


def compact_finalized_shards(home, now=None):
    metrics = Path(home) / "metrics"
    if not metrics.is_dir():
        return 0
    now = _timestamp((now or datetime.now(timezone.utc)).isoformat())
    cutoff = now - timedelta(days=90)
    compacted = 0
    for path in sorted(metrics.glob("units-*.jsonl")):
        try:
            month_start = datetime.strptime(path.stem[6:], "%Y-%m").replace(tzinfo=timezone.utc)
        except ValueError:
            continue
        next_month = month_start.replace(year=month_start.year + (month_start.month == 12),
                                         month=month_start.month % 12 + 1)
        if next_month > cutoff:
            continue

        lock_fd = os.open(str(path) + ".lock", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            os.fchmod(lock_fd, 0o600)
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
            if not path.exists():
                continue
            archive = Path(str(path) + ".gz")
            if archive.exists():
                if _archive_contains_source(path, archive):
                    path.unlink()
                    compacted += 1
                continue

            fd, temporary = tempfile.mkstemp(dir=metrics, prefix=f".{path.name}.")
            try:
                with os.fdopen(fd, "wb") as target:
                    os.fchmod(target.fileno(), 0o600)
                    with gzip.GzipFile(fileobj=target, mode="wb", filename="") as compressed:
                        with path.open("rb") as source:
                            shutil.copyfileobj(source, compressed)
                    target.flush()
                    os.fsync(target.fileno())
                os.replace(temporary, archive)
                temporary = None
                directory_fd = os.open(metrics, os.O_RDONLY)
                try:
                    os.fsync(directory_fd)
                finally:
                    os.close(directory_fd)
                path.unlink()
                compacted += 1
            finally:
                if temporary is not None and os.path.exists(temporary):
                    os.unlink(temporary)
        finally:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
            os.close(lock_fd)
    return compacted


def append_rows(home, events):
    """Append changed event IDs under the efficiency-ledger flock protocol (last row wins)."""
    grouped = defaultdict(list)
    for event in events:
        validate_event(event)
        grouped[ledger_path(home, event["ts"])].append(event)

    appended = unchanged = 0
    written_paths = []
    for path, batch in sorted(grouped.items(), key=lambda item: str(item[0])):
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(path.parent, 0o700)
        lock_fd = os.open(str(path) + ".lock", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            os.fchmod(lock_fd, 0o600)
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
            archive = Path(str(path) + ".gz")
            if archive.exists() and path.exists() and _archive_contains_source(path, archive):
                path.unlink()
            sources = (archive, path) if archive.exists() else (path,)
            previous = {(row.get("repo"), row["event_id"]): row for source_path in sources for row in _rows(source_path)
                        if isinstance(row.get("event_id"), str)}
            changed = []
            for event in batch:
                key = (event.get("repo"), event["event_id"])
                if previous.get(key) == event:
                    unchanged += 1
                    continue
                changed.append(event)
                previous[key] = event
            if changed:
                file_fd = os.open(path, os.O_CREAT | os.O_WRONLY | os.O_APPEND, 0o600)
                try:
                    os.fchmod(file_fd, 0o600)
                    with os.fdopen(file_fd, "a", encoding="utf-8") as output:
                        file_fd = -1
                        for event in changed:
                            output.write(json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n")
                finally:
                    if file_fd >= 0:
                        os.close(file_fd)
                appended += len(changed)
                written_paths.append(str(path))
        finally:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
            os.close(lock_fd)
    compact_finalized_shards(home)
    written_paths = [path + ".gz" if path.endswith(".jsonl") and not os.path.exists(path)
                     and os.path.exists(path + ".gz") else path
                     for path in written_paths]
    return {"appended": appended, "unchanged": unchanged, "files": written_paths}


def read_events(home, audit=False, legacy_repo=None):
    """Read monthly JSONL files and resolve re-emitted rows by event_id, last row wins."""
    metrics = Path(home) / "metrics"
    if not metrics.is_dir():
        return []
    latest = {}
    paths = _ledger_paths(metrics)
    for path in paths:
        for event in _rows(path):
            if event.get("record_type") == "event" and event.get("schema_version") == 1:
                if legacy_repo and event.get("event_type") == "unit-end" and "repo" not in event:
                    event = {**event, "repo": legacy_repo}
                validate_event(event, audit=audit)
                if audit and event["event_type"] == "unit-end" and (not isinstance(event.get("repo"), str) or not event["repo"].strip()):
                    event = {**event, "repo": "unknown"}
                key = (event.get("repo"), event["event_id"])
                kept = latest.get(key)
                # 11-20: a re-emit whose unit key no longer resolves writes tickets [] (1,307 unit-ends kept 644 with tickets,
                # 1,291 had them in some row); a row's tickets survive a ticketless row of the same event_id.
                if kept and not event.get("tickets") and kept.get("tickets"):
                    event = {**event, "tickets": kept["tickets"]}
                # Old ledgers hold a harvest-time and a log-mtime record per unit-end; the mtime is the real end and never later.
                if kept and event["event_type"] == "unit-end" and _timestamp(event["ts"]) > _timestamp(kept["ts"]):
                    if event.get("tickets") and not kept.get("tickets"):
                        latest[key] = {**kept, "tickets": event["tickets"]}
                    continue
                latest[key] = event
    return list(latest.values())


def load_prices(default_path, local_path=None):
    with open(default_path, encoding="utf-8") as source:
        table = json.load(source)
    if local_path and os.path.isfile(local_path):
        with open(local_path, encoding="utf-8") as source:
            override = json.load(source)
        models = dict(table.get("models") or {})
        models.update(override.get("models") or {})
        table.update({key: value for key, value in override.items() if key != "models"})
        table["models"] = models
    if table.get("schema") != "zenoforge-roi-prices/v1" or not isinstance(table.get("models"), dict):
        raise ValueError("unsupported ROI price table")
    return table
