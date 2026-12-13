import hashlib
import glob
import json
import os
import signal
import subprocess
import sys
import threading
import time

import dashboard_budget
import dashboard_payload


def dashboard_input_fingerprint(scheduler, scheduler_fingerprint):
    runtime = os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR")
    if not runtime:
        return None
    supervisor = os.environ.get("MAC_AUTOPILOT_SUPERVISOR_DIR", os.path.dirname(runtime))
    agent_home = os.environ.get("AGENT_HOME") or os.environ.get("ZF_HOME") or os.path.expanduser("~/.zenoforge")
    paths = [scheduler]
    paths.extend(os.path.join(runtime, name) for name in (
        "units.json", "units-archive.json", "workers.json", "config.json", "release.json", "budget.json",
        "node-health.json", "release-train.json", "pr-run-snapshot.json", "ci-spend.json",
        "station-health.json", "dashboard-trends.json",
    ))
    paths.extend(glob.glob(os.path.join(runtime, "alerts", "*.md")))
    paths.extend(glob.glob(os.path.join(supervisor, "*.worker.log")))
    paths.extend(glob.glob(os.path.join(supervisor, "alerts", "*.md")))
    paths.extend(glob.glob(os.path.join(agent_home, "logs", "triage-triage-batch-*.log")))
    paths.extend(glob.glob(os.path.join(agent_home, "metrics", "efficiency-*.jsonl")))
    paths.extend(glob.glob(os.path.join(agent_home, "metrics", "issue-flow-*.json")))
    paths.extend(glob.glob(os.path.join(agent_home, "eval", "*", "results.json")))
    paths.extend(os.path.join(agent_home, name) for name in (
        "PAUSE", "state/rulings.json", "state/traffic-budget.json", "state/traffic-workers.json",
        "night/network-traffic-last-result.json", "factories.json", "zenoforge-dispatch.log",
        "roi-prices.local.json", "engine-live",
    ))
    factory_home = os.environ.get("ZF_FACTORY_HOME") or os.environ.get("ZF_HOME") or agent_home
    paths.extend((
        os.environ.get("AUTOPILOT_PAUSE_FILE") or os.path.join(agent_home, "PAUSE"),
        os.path.join(factory_home, "PAUSE"),
        os.path.join(factory_home, "scratch", "rl-merge-lane.log"),
        os.environ.get("ZF_FACTORY_CONFIG_FILE") or os.path.join(agent_home, "factories.json"),
        os.environ.get("MAC_AUTOPILOT_WT_ROOT") or os.path.join(agent_home, "autopilot-wt"),
        os.path.join(agent_home, "engine-versions"),
    ))
    luna_root = os.path.join(agent_home, "scratch", "luna")
    for run_dir in glob.glob(os.path.join(luna_root, "*")):
        paths.extend(os.path.join(run_dir, name) for name in ("rc", "wrapper.pid", "codex.pid", "cwd", "gate-wait"))
    root = os.environ.get("MAC_AUTOPILOT_ROOT")
    if root:
        paths.extend(os.path.join(root, name) for name in (".git/HEAD", ".git/refs/heads/main", ".git/packed-refs"))
    facts = [scheduler_fingerprint]
    for path in sorted(set(paths)):
        try:
            stat = os.stat(path)
            facts.append(f"{path}\t{stat.st_mtime_ns}\t{stat.st_ctime_ns}\t{stat.st_size}\t{stat.st_ino}")
        except OSError:
            facts.append(f"{path}\tmissing")
    return hashlib.sha256("\n".join(facts).encode()).hexdigest()


def cached_dashboard_inputs(marker, fingerprint, output, now):
    if not fingerprint or not os.path.isfile(output):
        return False
    try:
        with open(marker, encoding="utf-8") as source:
            state = json.load(source)
        age = now - float(state["rendered_at"])
        return state["fingerprint"] == fingerprint and 0 <= age < 300 and dashboard_payload.dashboard_assets_present(output)
    except (OSError, ValueError, TypeError, KeyError):
        return False


def remember_dashboard_inputs(marker, fingerprint):
    temporary = f"{marker}.{os.getpid()}.tmp"
    try:
        with open(temporary, "w", encoding="utf-8") as target:
            json.dump({"fingerprint": fingerprint, "rendered_at": time.time()}, target, separators=(",", ":"))
            target.write("\n")
        os.replace(temporary, marker)
    except OSError:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def run_mode(mode, limit, scheduler):
    started = time.monotonic()
    run_id = os.getpid()
    log_lock = threading.Lock()

    def log(message):
        with log_lock:
            timestamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            print(f"[{timestamp}] views-run id={run_id} elapsed={time.monotonic() - started:.1f}s {message}", flush=True)

    def partial():
        if mode != "dashboard":
            return
        try:
            dashboard_budget.write_partial({"A": os.environ["MAC_AUTOPILOT_RUNTIME_DIR"]})
            log("event=partial")
        except (OSError, ValueError, TypeError) as error:
            log(f"event=partial-failed error={error}")

    try:
        with open(scheduler, "rb") as source:
            fingerprint = hashlib.sha256(source.read()).hexdigest()
        runtime = os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR", "")
        output = os.environ.get("MAC_AUTOPILOT_DASHBOARD_OUTPUT", os.path.join(runtime, "dashboard.data.js"))
        marker = os.path.join(runtime, ".dashboard-views-inputs.json")
        inputs = dashboard_input_fingerprint(scheduler, fingerprint) if mode == "dashboard" else None
        if mode == "dashboard" and cached_dashboard_inputs(marker, inputs, output, time.time()):
            log("event=skip reason=inputs-unchanged")
            log(f"event=end rc=0 mode={mode}")
            return 0
        output_before = os.stat(output) if mode == "dashboard" and os.path.isfile(output) else None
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
    if rc == 0 and mode == "dashboard" and inputs:
        try:
            output_after = os.stat(output)
            changed = output_before is None or (output_before.st_mtime_ns, output_before.st_ino) != (output_after.st_mtime_ns, output_after.st_ino)
            if changed and dashboard_payload.dashboard_assets_present(output):
                latest_inputs = dashboard_input_fingerprint(scheduler, fingerprint)
                remember_dashboard_inputs(marker, latest_inputs or inputs)
        except OSError as error:
            log(f"event=input-cache-failed error={error}")
    log(f"event=end rc={rc} mode={mode}")
    return rc


def main():
    try:
        limit = min(360, max(1, int(os.environ.get("AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS", "360"))))
    except ValueError:
        limit = 360
    mode = sys.argv[1] if len(sys.argv) > 1 else "dashboard"
    scheduler = os.path.join(os.path.dirname(os.path.realpath(__file__)), "scheduler.sh")
    if mode == "full":
        dashboard_rc = run_mode("dashboard", limit, scheduler)
        health_rc = run_mode("health", limit, scheduler)
        return dashboard_rc or health_rc
    return run_mode(mode, limit, scheduler)


if __name__ == "__main__":
    sys.exit(main())
