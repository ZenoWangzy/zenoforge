import hashlib
import json
import os
import re
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path

import roi_ledger


def _number(value):
    if type(value) is int and value > 0:
        return value
    if isinstance(value, str) and re.fullmatch(r"[1-9][0-9]*", value):
        return int(value)
    return None


def _row_objects(lines):
    for line in lines:
        if not line.strip():
            continue
        try:
            value = json.loads(line)
        except ValueError:
            continue
        if isinstance(value, dict):
            yield value


def _file_rows(path, previous):
    stat = path.stat()
    size, modified = stat.st_size, stat.st_mtime_ns
    compressed = path.name.endswith(".gz")
    if previous and previous[0] == size and previous[1] == modified \
            and (compressed or previous[2] == size):
        return [], (size, modified, size)
    if compressed:
        with roi_ledger._open_text(path) as source:
            rows = list(_row_objects(source))
        return rows, (size, modified, size)
    offset = previous[2] if previous and size >= previous[2] \
        and not (size == previous[0] and modified != previous[1]) else 0
    with path.open("rb") as source:
        source.seek(offset)
        data = source.read(size - offset)
    newline = data.rfind(b"\n")
    complete = data[:newline + 1] if newline >= 0 else b""
    rows = list(_row_objects(complete.decode("utf-8").splitlines()))
    return rows, (size, modified, offset + len(complete))


def _replace_tickets(db, repo, event_id, tickets):
    db.execute("DELETE FROM worker_tickets WHERE repo=? AND event_id=?", (repo, event_id))
    db.executemany("INSERT OR IGNORE INTO worker_tickets(repo,event_id,issue) VALUES(?,?,?)",
                   ((repo, event_id, number) for number in tickets))


def _store_worker(db, repo, row):
    event_id = row["event_id"]
    previous_row = db.execute(
        "SELECT row_json FROM worker_events WHERE repo=? AND event_id=?", (repo, event_id)).fetchone()
    tickets = [_number(value) for value in row.get("tickets") or []]
    tickets = [number for number in tickets if number is not None]
    if previous_row:
        previous = json.loads(previous_row[0])
        previous_tickets = [_number(value) for value in previous.get("tickets") or []]
        previous_tickets = [number for number in previous_tickets if number is not None]
        if not tickets and previous_tickets:
            row = {**row, "tickets": previous["tickets"]}
            tickets = previous_tickets
        if roi_ledger._timestamp(row["ts"]) > roi_ledger._timestamp(previous["ts"]):
            if tickets and not previous_tickets:
                previous = {**previous, "tickets": row["tickets"]}
                db.execute("UPDATE worker_events SET row_json=? WHERE repo=? AND event_id=?",
                           (json.dumps(previous, ensure_ascii=False, separators=(",", ":")), repo, event_id))
                _replace_tickets(db, repo, event_id, tickets)
            return
    db.execute("INSERT OR REPLACE INTO worker_events(repo,event_id,row_json) VALUES(?,?,?)",
               (repo, event_id, json.dumps(row, ensure_ascii=False, separators=(",", ":"))))
    _replace_tickets(db, repo, event_id, tickets)


def _process_unit_row(db, repo, row, legacy_repo):
    if row.get("record_type") != "event" or row.get("schema_version") != 1:
        return
    if legacy_repo and "repo" not in row:
        row = {**row, "repo": legacy_repo}
    roi_ledger.validate_event(row)
    if row.get("event_type") == "unit-end" and row.get("repo") == repo:
        _store_worker(db, repo, row)


def _process_efficiency_row(db, repo, row, legacy_repo):
    if legacy_repo and "repo" not in row:
        row = {**row, "repo": legacy_repo}
    kind = row.get("event_type")
    if not isinstance(row.get("repo"), str) or not row["repo"].strip():
        if kind in ("merged", "source-landed", "ticket-closed"):
            raise ValueError("efficiency event requires repo")
        return
    if row["repo"] != repo or kind not in ("merged", "ticket-closed", "github-closed"):
        return
    issue = _number(row.get("issue"))
    at = row.get("ts")
    if issue is None or not isinstance(at, str):
        return
    event_id = row.get("event_id")
    if not isinstance(event_id, str) or not event_id:
        payload = json.dumps(row, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
        event_id = hashlib.sha256(payload.encode("utf-8")).hexdigest()
    event_key = f"{kind}:{event_id}"
    db.execute("INSERT OR REPLACE INTO efficiency_events(repo,event_key,issue,event_type,ts,row_json) VALUES(?,?,?,?,?,?)",
               (repo, event_key, issue, kind, at, json.dumps(row, ensure_ascii=False, separators=(",", ":"))))


def _index_path(home, repo):
    key = hashlib.sha256(repo.encode("utf-8")).hexdigest()
    return Path(home) / "metrics" / f"issue-flow-index-{key}.sqlite3"


def _chunks(values, size=500):
    for offset in range(0, len(values), size):
        yield values[offset:offset + size]


def _query_rows(db, repo, issues, table):
    if not issues:
        return []
    values = []
    if table == "worker_events":
        sql = ("SELECT DISTINCT e.row_json FROM worker_events e JOIN worker_tickets t "
               "ON t.repo=e.repo AND t.event_id=e.event_id WHERE e.repo=? AND t.issue IN ({})")
    else:
        sql = "SELECT row_json FROM efficiency_events WHERE repo=? AND issue IN ({})"
    for group in _chunks(issues):
        query = sql.format(",".join("?" for _ in group))
        values.extend(json.loads(row[0]) for row in db.execute(query, (repo, *group)))
    return values


def read_events(home, repo, issues, now, legacy_repo=None):
    now = now.astimezone(timezone.utc) if isinstance(now, datetime) and now.tzinfo else None
    if now is None or not isinstance(repo, str) or not re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
        raise ValueError("repo and aware now are required")
    metrics = Path(home) / "metrics"
    if not metrics.is_dir():
        raise FileNotFoundError("ROI metrics directory is unavailable")
    metrics.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(metrics, 0o700)
    path = _index_path(home, repo)
    with sqlite3.connect(path, timeout=30) as db:
        os.chmod(path, 0o600)
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("PRAGMA busy_timeout=30000")
        db.executescript("""
            CREATE TABLE IF NOT EXISTS ledger_files(path TEXT PRIMARY KEY, size INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL, offset INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS worker_events(repo TEXT NOT NULL, event_id TEXT NOT NULL,
                row_json TEXT NOT NULL, PRIMARY KEY(repo,event_id));
            CREATE TABLE IF NOT EXISTS worker_tickets(repo TEXT NOT NULL, event_id TEXT NOT NULL,
                issue INTEGER NOT NULL, PRIMARY KEY(repo,event_id,issue));
            CREATE INDEX IF NOT EXISTS worker_issue_lookup ON worker_tickets(repo,issue);
            CREATE TABLE IF NOT EXISTS efficiency_events(repo TEXT NOT NULL, event_key TEXT NOT NULL,
                issue INTEGER NOT NULL, event_type TEXT NOT NULL, ts TEXT NOT NULL, row_json TEXT NOT NULL,
                PRIMARY KEY(repo,event_key));
            CREATE INDEX IF NOT EXISTS efficiency_issue_lookup ON efficiency_events(repo,issue);
            CREATE INDEX IF NOT EXISTS efficiency_closure_lookup ON efficiency_events(repo,event_type,ts,issue);
        """)
        with db:
            unit_sources = roi_ledger.read_event_batches(home, {
                row[0]: (row[1], row[2], row[3])
                for row in db.execute("SELECT path,size,mtime_ns,offset FROM ledger_files")
            })
            if not any(source.name.startswith("units-") for source, _stamp, _rows in unit_sources):
                raise FileNotFoundError("unit ROI ledger is unavailable")
            for source, stamp, rows in unit_sources:
                name = str(source.resolve())
                for row in rows:
                    _process_unit_row(db, repo, row, legacy_repo)
                db.execute("INSERT OR REPLACE INTO ledger_files(path,size,mtime_ns,offset) VALUES(?,?,?,?)",
                           (name, *stamp))
            efficiency_sources = sorted(metrics.glob("efficiency-*.jsonl")) + sorted(metrics.glob("efficiency-*.jsonl.gz"))
            for source in efficiency_sources:
                name = str(source.resolve())
                prior_row = db.execute("SELECT size,mtime_ns,offset FROM ledger_files WHERE path=?", (name,)).fetchone()
                rows, stamp = _file_rows(source, prior_row)
                for row in rows:
                    _process_efficiency_row(db, repo, row, legacy_repo)
                db.execute("INSERT OR REPLACE INTO ledger_files(path,size,mtime_ns,offset) VALUES(?,?,?,?)",
                           (name, *stamp))
            wanted = set()
            if isinstance(issues, (list, tuple, set)):
                for value in issues:
                    number = _number(value)
                    if number is not None:
                        wanted.add(number)
            cutoff = (now - timedelta(days=14)).strftime("%Y-%m-%dT%H:%M:%SZ")
            through = now.strftime("%Y-%m-%dT%H:%M:%SZ")
            wanted.update(row[0] for row in db.execute(
                "SELECT DISTINCT issue FROM efficiency_events WHERE repo=? AND event_type IN (?,?) "
                "AND ts>=? AND ts<=?", (repo, "ticket-closed", "github-closed", cutoff, through)))
            ordered = sorted(wanted)
            workers = _query_rows(db, repo, ordered, "worker_events")
            efficiency = _query_rows(db, repo, ordered, "efficiency_events")
    os.chmod(path, 0o600)
    return workers, efficiency
