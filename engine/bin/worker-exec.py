#!/usr/bin/env python3
import os
from pathlib import Path
import signal
import subprocess
import sys


def execute(command, env, cwd, started_file):
    process = None
    pending_signals = []

    def forward(signum, _frame):
        if process is None:
            pending_signals.append(signum)
            return
        try:
            process.send_signal(signum)
        except ProcessLookupError:
            pass

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, forward)
    try:
        process = subprocess.Popen(command, env=env, cwd=cwd)
    except (OSError, subprocess.SubprocessError) as error:
        print(f'worker: backend exec failed ({type(error).__name__})', file=sys.stderr)
        return 126
    for signum in pending_signals:
        forward(signum, None)
    if started_file:
        try:
            Path(started_file).touch()
        except OSError:
            print('worker: cannot record backend start', file=sys.stderr)
            try:
                process.terminate()
            except ProcessLookupError:
                pass
            process.wait()
            return 74
    status = process.wait()
    return status if status >= 0 else 128 - status


def main():
    command = sys.argv[1:]
    if not command:
        return 64
    return execute(command, os.environ.copy(), os.getcwd(), os.environ.get('ZF_WORKER_STARTED_FILE') or None)


if __name__ == '__main__':
    raise SystemExit(main())
