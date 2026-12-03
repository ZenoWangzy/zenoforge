import fcntl
from datetime import datetime, timedelta, timezone
import os
from pathlib import Path
import stat
import sys
import tempfile


RETENTION_DAYS = 365


def append_credit_record(path, role, unit, balance, spent, now=None):
    path = Path(path)
    now = now or datetime.now(timezone.utc)
    if now.tzinfo is None:
        raise ValueError("now must include a timezone")
    now = now.astimezone(timezone.utc).replace(microsecond=0)
    cutoff_day = now.date() - timedelta(days=RETENTION_DAYS)
    row = "\t".join((
        now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        str(role),
        str(unit),
        f"balance={balance}",
        f"spent={spent}",
    ))
    lock_path = path.with_name(f"{path.name}.lock")

    with lock_path.open("a", encoding="utf-8") as lock_file:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        try:
            original_stat = path.stat()
            existing = path.read_text(encoding="utf-8")
            mode = stat.S_IMODE(original_stat.st_mode)
        except FileNotFoundError:
            existing = ""
            mask = os.umask(0)
            os.umask(mask)
            mode = 0o666 & ~mask

        retained = []
        for line in existing.splitlines():
            if not line:
                continue
            timestamp = line.split("\t", 1)[0]
            try:
                created = datetime.strptime(timestamp, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
            except ValueError:
                retained.append(line)
                continue
            if created.date() >= cutoff_day:
                retained.append(line)
        retained.append(row)

        temporary_path = None
        try:
            with tempfile.NamedTemporaryFile(
                mode="w",
                encoding="utf-8",
                dir=path.parent,
                prefix=f".{path.name}.",
                delete=False,
            ) as output:
                temporary_path = Path(output.name)
                os.fchmod(output.fileno(), mode)
                output.write("\n".join(retained) + "\n")
                output.flush()
                os.fsync(output.fileno())
            os.replace(temporary_path, path)
        finally:
            if temporary_path is not None:
                try:
                    temporary_path.unlink()
                except FileNotFoundError:
                    pass


def main(args):
    if len(args) != 5:
        print("usage: codex-credit-log.py <log> <role> <unit> <balance> <spent>", file=sys.stderr)
        return 2
    append_credit_record(*args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
