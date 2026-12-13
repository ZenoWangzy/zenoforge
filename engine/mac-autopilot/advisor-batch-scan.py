#!/usr/bin/env python3
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import tempfile


ERROR_CODES = (
    "ADVISOR_MODEL_UNVERIFIED",
    "ADVISOR_ANSWER_TIMEOUT",
    "ADVISOR_SEND_NOT_CONFIRMED",
    "ADVISOR_SESSION_SIGNED_OUT",
    "ADVISOR_SESSION_UNREADABLE",
    "ADVISOR_WRONG_ACCOUNT",
)
JOB_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,128}$")
RECORDED_AT_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
DAY_SECONDS = 24 * 60 * 60
CACHE_FILE_FIELDS = ("ctime_ns", "inode", "mode", "mtime_ns", "size")
CACHE_DIRECTORY_FIELDS = ("ctime_ns", "inode", "mtime_ns")
CACHE_ANSWER_FIELDS = ("ctime_ns", "inode", "mtime_ns", "size")


def jq_string(value, default):
    if value is None or value is False:
        return default
    if value is True:
        return "true"
    if isinstance(value, (dict, list)):
        return json.dumps(value, separators=(",", ":"))
    return str(value)


def result_summary(value):
    if not isinstance(value, dict):
        return None
    raw_exit_code = value.get("exit_code")
    if type(raw_exit_code) is float and raw_exit_code.is_integer():
        raw_exit_code = int(raw_exit_code)
    exit_code = jq_string(raw_exit_code, "0")
    if not re.fullmatch(r"-?[0-9]+", exit_code):
        exit_code = "1"
    return {
        "recorded_at": value.get("recorded_at") if isinstance(value.get("recorded_at"), str) else "",
        "job_id": jq_string(value.get("job_id"), ""),
        "advisor_error_codes": value.get("advisor_error_codes"),
        "model_fallback_signature": jq_string(value.get("model_fallback_signature"), ""),
        "advisor_signal": jq_string(value.get("advisor_signal"), ""),
        "outcome": jq_string(value.get("outcome"), ""),
        "exit_code": exit_code,
    }


def read_result(path):
    with path.open("rb") as stream:
        stat = os.fstat(stream.fileno())
        raw = stream.read()
    try:
        value = json.loads(raw)
    except (UnicodeDecodeError, json.JSONDecodeError):
        value = None
    return result_summary(value), stat, len(raw)


def metadata_is_valid(value, fields):
    return isinstance(value, dict) and all(type(value.get(field)) is int for field in fields)


def cache_is_valid(value):
    if not isinstance(value, dict) or value.get("schema") != 1 \
            or not metadata_is_valid(value.get("directory"), CACHE_DIRECTORY_FIELDS) \
            or not isinstance(value.get("files"), dict):
        return False
    for name, entry in value["files"].items():
        if not isinstance(name, str) or not name.startswith("advisor-batch-") \
                or not name.endswith(".result.json") or not isinstance(entry, dict) \
                or not metadata_is_valid(entry, CACHE_FILE_FIELDS) \
                or "result" not in entry or "answer" not in entry:
            return False
        result = entry["result"]
        if result is not None and (not isinstance(result, dict)
                or any(not isinstance(result.get(field), str) for field in (
                    "recorded_at", "job_id", "model_fallback_signature", "advisor_signal", "outcome", "exit_code"
                ))):
            return False
        answer = entry["answer"]
        if answer is not None and (not isinstance(answer, dict)
                or "metadata" not in answer
                or not isinstance(answer.get("codes"), list)
                or any(code not in ERROR_CODES for code in answer["codes"])
                or (answer["metadata"] is not None
                    and not metadata_is_valid(answer["metadata"], CACHE_ANSWER_FIELDS))):
            return False
    return True


def read_cache(path):
    try:
        with path.open(encoding="utf-8") as stream:
            value = json.load(stream)
    except (OSError, ValueError):
        return {"schema": 1, "directory": None, "files": {}}, False
    if not cache_is_valid(value):
        return {"schema": 1, "directory": None, "files": {}}, False
    return value, True


def read_last_now(path):
    try:
        with path.open(encoding="utf-8") as stream:
            value = json.load(stream)
    except (OSError, ValueError):
        return None
    if isinstance(value, dict) and type(value.get("last_now")) is int:
        return value["last_now"]
    return None


def write_cache(path, value):
    temporary = None
    try:
        descriptor, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent, text=True)
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            json.dump(value, stream, separators=(",", ":"), sort_keys=True)
            stream.write("\n")
        os.replace(temporary, path)
    except OSError:
        if temporary is not None:
            try:
                os.unlink(temporary)
            except OSError:
                pass


def open_expired_cache(path):
    if not path.exists():
        return None
    try:
        return sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True)
    except (OSError, sqlite3.Error):
        return None


def expired_file_metadata(connection, name):
    if connection is None:
        return None
    try:
        row = connection.execute(
            "SELECT ctime_ns, inode, mode, mtime_ns, size FROM expired_files WHERE name = ?",
            (name,),
        ).fetchone()
    except sqlite3.Error:
        return None
    if row is None:
        return None
    return dict(zip(CACHE_FILE_FIELDS, row))


def persist_expired_metadata(path, upserts, deletes):
    if not upserts and (not deletes or not path.exists()):
        return
    connection = None
    try:
        connection = sqlite3.connect(path)
        connection.execute(
            "CREATE TABLE IF NOT EXISTS expired_files ("
            "name TEXT PRIMARY KEY, ctime_ns INTEGER NOT NULL, inode INTEGER NOT NULL, "
            "mode INTEGER NOT NULL, mtime_ns INTEGER NOT NULL, size INTEGER NOT NULL)"
        )
        connection.executemany(
            "INSERT INTO expired_files (name, ctime_ns, inode, mode, mtime_ns, size) "
            "VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(name) DO UPDATE SET "
            "ctime_ns = excluded.ctime_ns, inode = excluded.inode, mode = excluded.mode, "
            "mtime_ns = excluded.mtime_ns, size = excluded.size",
            [(name, *(metadata[field] for field in CACHE_FILE_FIELDS))
             for name, metadata in upserts.items()],
        )
        connection.executemany(
            "DELETE FROM expired_files WHERE name = ?",
            [(name,) for name in deletes],
        )
        connection.commit()
    except sqlite3.Error:
        if connection is not None:
            connection.rollback()
    finally:
        if connection is not None:
            connection.close()


def error_code_present(value, code):
    codes = value.get("advisor_error_codes")
    if isinstance(codes, list):
        return code in codes
    if isinstance(codes, str):
        return code in codes
    return False


def answer_error_codes(entry, job_dir, metrics):
    result = entry.get("result")
    if not isinstance(result, dict):
        return set()
    result_codes = {code for code in ERROR_CODES if error_code_present(result, code)}
    job_id = result["job_id"]
    if not job_id or not JOB_ID_RE.fullmatch(job_id):
        return result_codes
    if len(result_codes) == len(ERROR_CODES):
        return result_codes
    path = job_dir / job_id / "answer.err"
    try:
        stat = path.stat()
        metadata = {
            "ctime_ns": stat.st_ctime_ns,
            "inode": stat.st_ino,
            "mtime_ns": stat.st_mtime_ns,
            "size": stat.st_size,
        }
    except OSError:
        metadata = None
    cached = entry.get("answer")
    cached_codes = cached.get("codes") if isinstance(cached, dict) else None
    if isinstance(cached_codes, list) and all(code in ERROR_CODES for code in cached_codes) \
            and cached.get("metadata") == metadata:
        return result_codes | set(cached_codes)
    codes = set()
    if metadata is not None:
        try:
            raw = path.read_bytes()
            metrics["diagnostic_files_read"] += 1
            metrics["diagnostic_bytes_read"] += len(raw)
            text = raw.decode("utf-8", errors="replace")
            codes = {code for code in ERROR_CODES if code not in result_codes and code in text}
        except OSError:
            metadata = None
    entry["answer"] = {"metadata": metadata, "codes": sorted(codes)}
    return result_codes | codes


def within_scan_window(recorded_at, cutoff, now_text):
    return (
        isinstance(recorded_at, str)
        and RECORDED_AT_RE.fullmatch(recorded_at) is not None
        and recorded_at > cutoff
        and recorded_at <= now_text
    )


def file_metadata(stat):
    return {
        "ctime_ns": stat.st_ctime_ns,
        "inode": stat.st_ino,
        "mode": stat.st_mode,
        "mtime_ns": stat.st_mtime_ns,
        "size": stat.st_size,
    }


def directory_metadata(log_dir):
    stat = log_dir.stat()
    return {"ctime_ns": stat.st_ctime_ns, "inode": stat.st_ino, "mtime_ns": stat.st_mtime_ns}


def cache_entry_is_recent(entry, cutoff):
    result = entry.get("result")
    recorded_at = result["recorded_at"] if isinstance(result, dict) else ""
    return (
        isinstance(recorded_at, str)
        and RECORDED_AT_RE.fullmatch(recorded_at) is not None
        and recorded_at > cutoff
    )


def scan(log_dir, job_dir, now, now_text, persist_cache):
    now = int(now)
    cutoff = datetime.fromtimestamp(now - DAY_SECONDS, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    cache_path = log_dir.parent / ".advisor-batch-scan-cache.json"
    last_now_path = log_dir.parent / ".advisor-batch-scan-last-now.json"
    expired_cache_path = log_dir.parent / ".advisor-batch-scan-expired.sqlite"
    cache, _ = read_cache(cache_path)
    last_now = read_last_now(last_now_path)
    previous = cache["files"]
    entries = {}
    metrics = {
        "directory_scans": 0,
        "result_files_read": 0,
        "result_files_statted": 0,
        "result_bytes_read": 0,
        "result_read_failures": 0,
        "diagnostic_files_read": 0,
        "diagnostic_bytes_read": 0,
    }
    try:
        directory_before = directory_metadata(log_dir)
    except OSError:
        return [], metrics
    clock_went_back = last_now is None or now < last_now
    directory_changed = clock_went_back or cache.get("directory") != directory_before
    if directory_changed:
        metrics["directory_scans"] += 1
        try:
            names = sorted(path.name for path in log_dir.iterdir()
                           if path.name.startswith("advisor-batch-") and path.name.endswith(".result.json"))
        except OSError:
            return [], metrics
    else:
        names = sorted(name for name in previous if isinstance(name, str)
                       and name.startswith("advisor-batch-") and name.endswith(".result.json"))
    retry_directory_scan = False
    expired_connection = open_expired_cache(expired_cache_path) if directory_changed and not clock_went_back else None
    expired_upserts = {}
    expired_deletes = set()

    for name in names:
        path = log_dir / name
        metrics["result_files_statted"] += 1
        try:
            stat = path.stat()
        except OSError:
            continue
        metadata = file_metadata(stat)
        old = previous.get(name)
        unchanged = (
            isinstance(old, dict)
            and all(old.get(key) == value for key, value in metadata.items())
        )
        if old is None and not clock_went_back:
            expired_metadata = expired_file_metadata(expired_connection, name)
            if expired_metadata == metadata:
                continue
        if unchanged:
            entry = dict(old)
            if isinstance(old.get("result"), dict):
                entry["result"] = dict(old["result"])
            if isinstance(old.get("answer"), dict):
                entry["answer"] = dict(old["answer"])
        else:
            try:
                result, read_stat, bytes_read = read_result(path)
            except OSError:
                metrics["result_read_failures"] += 1
                if isinstance(old, dict):
                    entry = dict(old)
                    if isinstance(old.get("result"), dict):
                        entry["result"] = dict(old["result"])
                    if isinstance(old.get("answer"), dict):
                        entry["answer"] = dict(old["answer"])
                    if cache_entry_is_recent(entry, cutoff):
                        entries[name] = entry
                else:
                    retry_directory_scan = True
                continue
            metrics["result_files_read"] += 1
            metrics["result_bytes_read"] += bytes_read
            answer = None
            old_result = old.get("result") if isinstance(old, dict) else None
            if isinstance(old_result, dict) and isinstance(result, dict) \
                    and old_result["job_id"] == result["job_id"]:
                answer = old.get("answer")
            entry = {
                **file_metadata(read_stat),
                "result": result,
                "answer": answer,
            }
        if cache_entry_is_recent(entry, cutoff):
            entries[name] = entry
            expired_deletes.add(name)
        else:
            expired_upserts[name] = metadata

    if expired_connection is not None:
        expired_connection.close()

    events = []
    failure_streak = 0
    saw_consecutive_failure = False
    for entry in entries.values():
        result = entry.get("result")
        if not isinstance(result, dict) or not within_scan_window(result["recorded_at"], cutoff, now_text):
            continue
        job_id = result["job_id"]
        if not JOB_ID_RE.fullmatch(job_id):
            job_id = ""
        result["job_id"] = job_id
        present_codes = answer_error_codes(entry, job_dir, metrics)
        for code in ERROR_CODES:
            if code in present_codes:
                events.append(f"ADVISOR_ERROR\t{code}")
        if result.get("model_fallback_signature") == "picker-not-found" or result.get("advisor_signal") == "ADVISOR_MODEL_FALLBACK picker-not-found":
            events.append("ADVISOR_FALLBACK\tpicker-not-found")
        outcome = result["outcome"]
        exit_code = result["exit_code"]
        if job_id and (outcome in ("job-failed", "job-timeout") or (exit_code != "0" and outcome not in ("pending", "dispatched"))):
            if failure_streak > 0:
                saw_consecutive_failure = True
            failure_streak += 1
        elif job_id and outcome == "completed" and exit_code == "0":
            failure_streak = 0
    if saw_consecutive_failure:
        events.append("ADVISOR_CONSECUTIVE_FAILURES")

    try:
        directory_after = directory_metadata(log_dir)
    except OSError:
        directory_after = directory_before
    cached_directory = cache["directory"] if retry_directory_scan else (
        directory_before if directory_after != directory_before else directory_after
    )
    updated = {"schema": 1, "directory": cached_directory, "files": entries}
    if persist_cache:
        persist_expired_metadata(expired_cache_path, expired_upserts, expired_deletes)
    if persist_cache and updated != cache:
        write_cache(cache_path, updated)
    if persist_cache and not retry_directory_scan:
        write_cache(last_now_path, {"last_now": now})
    return events, metrics


def main(argv):
    if len(argv) != 6 or argv[5] not in ("0", "1"):
        print("usage: advisor-batch-scan.py LOG_DIR JOB_DIR NOW_EPOCH NOW_STAMP PERSIST_CACHE", file=sys.stderr)
        return 2
    try:
        events, _ = scan(Path(argv[1]), Path(argv[2]), int(argv[3]), argv[4], argv[5] == "1")
    except (OSError, ValueError, TypeError):
        return 1
    for event in events:
        print(event)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
