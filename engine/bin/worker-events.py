#!/usr/bin/env python3
from datetime import datetime, timezone
import json
import subprocess
import sys


def write_events(lines):
    for line_number, line in enumerate(lines, 1):
        try:
            event = json.loads(line)
        except json.JSONDecodeError as error:
            raise ValueError(f"worker-events: invalid JSON at line {line_number}") from error
        if not isinstance(event, dict):
            raise ValueError(f"worker-events: expected an event object at line {line_number}")
        event["ts"] = (
            datetime.now(timezone.utc)
            .isoformat(timespec="milliseconds")
            .replace("+00:00", "Z")
        )
        sys.stdout.write(json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n")
        sys.stdout.flush()


def run(command):
    try:
        process = subprocess.Popen(command, stdout=subprocess.PIPE)
    except OSError as error:
        print(f"worker-events: backend start failed ({type(error).__name__})", file=sys.stderr)
        return 127
    try:
        write_events(process.stdout)
    except (BrokenPipeError, ValueError):
        process.terminate()
        process.wait()
        raise
    status = process.wait()
    return status if status >= 0 else 128 - status


if len(sys.argv) == 1:
    try:
        write_events(sys.stdin)
    except ValueError as error:
        print(error, file=sys.stderr)
        raise SystemExit(1) from error
elif sys.argv[1] == "--" and len(sys.argv) > 2:
    try:
        raise SystemExit(run(sys.argv[2:]))
    except ValueError as error:
        print(error, file=sys.stderr)
        raise SystemExit(1) from error
else:
    print("worker-events: expected input or -- <backend command>", file=sys.stderr)
    raise SystemExit(2)
