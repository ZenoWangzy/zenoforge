#!/usr/bin/env python3
import argparse
from datetime import datetime, timedelta, timezone
import json
import subprocess
import sys


class DiagnosticError(RuntimeError):
    pass


def journal_rows(unit, pid, since, until):
    command = ["journalctl", "--user", "--since", f"@{since}", "--until", f"@{until}"]
    if unit:
        command += ["-u", unit]
    command += [f"_PID={pid}", "--no-pager", "-o", "json"]
    try:
        result = subprocess.run(command, capture_output=True, text=True, check=False, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise DiagnosticError("journal query timed out or could not start") from error
    if result.returncode != 0:
        raise DiagnosticError("journal query failed")
    rows = []
    for line in result.stdout.splitlines():
        try:
            row = json.loads(line)
        except json.JSONDecodeError as error:
            raise DiagnosticError("journal returned invalid JSON") from error
        if not isinstance(row, dict):
            raise DiagnosticError("journal returned a non-object row")
        rows.append(row)
    return rows


def integer_field(row, field):
    value = row.get(field)
    if isinstance(value, bool):
        return None
    try:
        number = int(value)
    except (TypeError, ValueError):
        return None
    return number if str(number) == str(value) else None


def event_identity(row):
    cursor = row.get("__CURSOR")
    if isinstance(cursor, str) and cursor:
        return "cursor", cursor
    return ("fields", integer_field(row, "__REALTIME_TIMESTAMP"), integer_field(row, "_PID"),
            row.get("MESSAGE"))


def event_time(timestamp_us):
    instant = datetime(1970, 1, 1, tzinfo=timezone.utc) + timedelta(microseconds=timestamp_us)
    return instant.isoformat(timespec="microseconds").replace("+00:00", "Z")


def correlated_rows(rows, pid, since, until):
    matches = []
    for row in rows:
        row_pid = integer_field(row, "_PID")
        timestamp_us = integer_field(row, "__REALTIME_TIMESTAMP")
        message = row.get("MESSAGE")
        if row_pid != pid or timestamp_us is None or not isinstance(message, str):
            continue
        if since * 1_000_000 <= timestamp_us <= until * 1_000_000:
            matches.append((timestamp_us, row_pid, message, row))
    return sorted(matches, key=lambda item: item[0])


def diagnose(unit, pid, since, until):
    filtered = journal_rows(unit, pid, since, until)
    full = journal_rows(None, pid, since, until)
    filtered_events = {event_identity(row) for _, _, _, row in correlated_rows(filtered, pid, since, until)}
    evidence = []
    for timestamp_us, row_pid, message, row in correlated_rows(full, pid, since, until):
        event = event_identity(row)
        unit_name = row.get("_SYSTEMD_USER_UNIT") or row.get("_SYSTEMD_UNIT")
        evidence.append({
            "timestamp": event_time(timestamp_us),
            "timestamp_us": timestamp_us,
            "pid": row_pid,
            "systemd_unit": unit_name if isinstance(unit_name, str) else None,
            "message": message,
            "missing_from_unit_filter": event not in filtered_events,
        })
    return {"unit": unit, "pid": pid, "window": {"since": since, "until": until}, "evidence": evidence}


def main():
    parser = argparse.ArgumentParser(description="Compare a unit-filtered journal with full journal rows for one PID and time window.")
    parser.add_argument("--unit", required=True)
    parser.add_argument("--pid", required=True, type=int)
    parser.add_argument("--since", required=True, type=int, help="inclusive Unix epoch seconds")
    parser.add_argument("--until", required=True, type=int, help="inclusive Unix epoch seconds")
    args = parser.parse_args()
    if not args.unit.strip() or any(ord(char) < 32 for char in args.unit):
        parser.error("unit is invalid")
    if args.pid < 1 or args.since < 0 or args.until < args.since:
        parser.error("PID and time window are invalid")
    try:
        print(json.dumps(diagnose(args.unit, args.pid, args.since, args.until), separators=(",", ":"), sort_keys=True))
    except DiagnosticError as error:
        print(f"journal-diagnostic: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
