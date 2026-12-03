import fcntl
import json
import os
import stat
import sys
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

UTC_FORMAT = "%Y-%m-%dT%H:%M:%SZ"


def parse_timestamp(value):
    if not isinstance(value, str):
        return None
    try:
        return datetime.strptime(value, UTC_FORMAT).replace(tzinfo=timezone.utc)
    except ValueError:
        return None


def expired_row(line, cutoff):
    try:
        row = json.loads(line)
    except ValueError:
        return False
    if not isinstance(row, dict):
        return False
    at = parse_timestamp(row.get("when"))
    return at is not None and at < cutoff


def prune(audit_path, cutoff):
    with audit_path.open(encoding="utf-8", errors="replace") as audit:
        if not any(expired_row(line, cutoff) for line in audit):
            return
    removed = False
    temporary_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=audit_path.parent,
            prefix=f".{audit_path.name}.", delete=False,
        ) as temporary:
            temporary_path = temporary.name
            with audit_path.open(encoding="utf-8", errors="replace") as audit:
                for line in audit:
                    if expired_row(line, cutoff):
                        removed = True
                    else:
                        temporary.write(line)
            if removed:
                temporary.flush()
                os.fsync(temporary.fileno())
        if removed:
            os.chmod(temporary_path, stat.S_IMODE(audit_path.stat().st_mode))
            os.replace(temporary_path, audit_path)
        else:
            os.unlink(temporary_path)
    except BaseException:
        if temporary_path is not None:
            try:
                os.unlink(temporary_path)
            except FileNotFoundError:
                pass
        raise


def append_and_prune(audit_path, row, now):
    audit_path = Path(audit_path)
    now_at = parse_timestamp(now)
    if now_at is None or not isinstance(row, dict):
        raise ValueError("expected an object row and a UTC timestamp")
    audit_path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = audit_path.parent / "ci-flakes.log.lock"
    with lock_path.open("a", encoding="utf-8") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        try:
            with audit_path.open("a", encoding="utf-8") as audit:
                audit.write(json.dumps(row, separators=(",", ":"), ensure_ascii=False) + "\n")
                audit.flush()
            try:
                prune(audit_path, now_at - timedelta(days=90))
            except OSError as error:
                print(f"cancel-audit-append: retention failed: {error}", file=sys.stderr)
        finally:
            fcntl.flock(lock.fileno(), fcntl.LOCK_UN)


def main():
    if len(sys.argv) != 3:
        return 2
    try:
        append_and_prune(sys.argv[1], json.load(sys.stdin), sys.argv[2])
    except (OSError, ValueError) as error:
        print(f"cancel-audit-append: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
