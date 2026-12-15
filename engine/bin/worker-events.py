#!/usr/bin/env python3
from datetime import datetime, timezone
import json
import subprocess
import sys


def write_events(lines):
    for line in lines:
        line = line.rstrip("\r\n")
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            print(f"worker-events: non-JSON line: {line}", file=sys.stderr)
            continue
        if not isinstance(event, dict):
            print(f"worker-events: non-JSON line: {line}", file=sys.stderr)
            continue
        event["ts"] = (
            datetime.now(timezone.utc)
            .isoformat(timespec="milliseconds")
            .replace("+00:00", "Z")
        )
        sys.stdout.write(json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n")
        sys.stdout.flush()


def run(command):
    try:
        process = subprocess.Popen(command, stdout=subprocess.PIPE, text=True)
    except OSError as error:
        print(f"worker-events: backend start failed ({type(error).__name__})", file=sys.stderr)
        return 127
    try:
        write_events(process.stdout)
    except BrokenPipeError:
        process.terminate()
        process.wait()
        raise
    status = process.wait()
    return status if status >= 0 else 128 - status


if len(sys.argv) == 1:
    write_events(sys.stdin)
elif sys.argv[1] == "--" and len(sys.argv) > 2:
    raise SystemExit(run(sys.argv[2:]))
else:
    print("worker-events: expected input or -- <backend command>", file=sys.stderr)
    raise SystemExit(2)
