#!/usr/bin/env python3
from datetime import datetime, timezone
import json
import subprocess
import sys


def write_events(lines):
    for line in lines:
        try:
            event = json.loads(line)
            if isinstance(event, dict) and "ts" not in event:
                closing = line.rfind(b"}")
                if closing < 0:
                    raise ValueError("JSON object has no closing brace")
                timestamp = (
                    datetime.now(timezone.utc)
                    .isoformat(timespec="milliseconds")
                    .replace("+00:00", "Z")
                    .encode("ascii")
                )
                separator = b"," if event else b""
                line = line[:closing] + separator + b'"ts":"' + timestamp + b'"' + line[closing:]
        except Exception:
            pass
        sys.stdout.buffer.write(line)
        sys.stdout.buffer.flush()


def run(command):
    try:
        process = subprocess.Popen(command, stdout=subprocess.PIPE)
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
    write_events(sys.stdin.buffer)
elif sys.argv[1] == "--" and len(sys.argv) > 2:
    raise SystemExit(run(sys.argv[2:]))
else:
    print("worker-events: expected input or -- <backend command>", file=sys.stderr)
    raise SystemExit(2)
