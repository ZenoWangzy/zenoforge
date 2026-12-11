#!/usr/bin/env python3
import os
import signal
import subprocess
import sys
import time

os.dup2(3, 2)
os.close(3)

backend_pid = 0
pending_signals = []

def forward(signum, frame):
    if backend_pid == 0:
        pending_signals.append(signum)
        return
    try:
        os.killpg(backend_pid, signum)
    except ProcessLookupError:
        pass

for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(sig, forward)

ready_file = sys.argv[1]
backend_argv = sys.argv[2:]
if not backend_argv:
    sys.exit(2)
try:
    with open(ready_file, 'w'):
        pass
except OSError as error:
    print(f'worker-pid-namespace-init: could not publish namespace readiness: {error}', file=sys.stderr)
    sys.exit(125)

backend_env = os.environ.copy()
backend_env['ZF_WORKER_PID_NAMESPACE'] = '1'
try:
    backend = subprocess.Popen(backend_argv, env=backend_env, start_new_session=True)
except OSError as error:
    print(f'worker-pid-namespace-init: could not start backend: {error}', file=sys.stderr)
    sys.exit(127)

backend_pid = backend.pid
for pending_signal in pending_signals:
    forward(pending_signal, None)

backend_status = None
while backend_status is None:
    try:
        child_pid, status = os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        sys.exit(127)
    if child_pid == backend_pid:
        backend_status = os.waitstatus_to_exitcode(status)
        backend.returncode = backend_status
    elif child_pid == 0:
        time.sleep(0.01)

sys.exit(128 - backend_status if backend_status < 0 else backend_status)
