import hashlib
import os
import signal
import subprocess
import sys
import threading
import time

import dashboard_budget


def main():
    started = time.monotonic()
    run_id = os.getpid()
    log_lock = threading.Lock()

    def log(message):
        with log_lock:
            timestamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            print(f"[{timestamp}] views-run id={run_id} elapsed={time.monotonic() - started:.1f}s {message}", flush=True)

    def partial():
        try:
            dashboard_budget.write_partial({"A": os.environ["MAC_AUTOPILOT_RUNTIME_DIR"]})
            log("event=partial")
        except (OSError, ValueError, TypeError) as error:
            log(f"event=partial-failed error={error}")

    try:
        limit = min(360, max(1, int(os.environ.get("AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS", "360"))))
    except ValueError:
        limit = 360
    mode = sys.argv[1] if len(sys.argv) > 1 else "dashboard"
    scheduler = os.path.join(os.path.dirname(os.path.realpath(__file__)), "scheduler.sh")
    try:
        with open(scheduler, "rb") as source:
            fingerprint = hashlib.sha256(source.read()).hexdigest()
        log(f"event=start mode={mode} scheduler_sha256={fingerprint}")
        env = os.environ.copy()
        env["AUTOPI_DASHBOARD_DEADLINE_MONOTONIC"] = str(started + limit - min(30, limit / 2))
        process = subprocess.Popen(
            ["bash", scheduler, "--views", mode], env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True,
        )
    except OSError as error:
        log(f"event=start-failed error={error}")
        partial()
        log("event=end rc=1")
        return 1

    def relay():
        for line in process.stdout:
            log(f"output {line.rstrip()}")

    reader = threading.Thread(target=relay, daemon=True)
    reader.start()
    try:
        rc = process.wait(timeout=max(0, started + limit - time.monotonic()))
    except subprocess.TimeoutExpired:
        partial()
        log("event=killed reason=deadline")
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pass
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        rc = 124
    else:
        if rc != 0:
            partial()
    reader.join(timeout=1)
    rc = 128 - rc if rc < 0 else rc
    log(f"event=end rc={rc}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
