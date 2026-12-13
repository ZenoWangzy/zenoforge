import hashlib
import glob
import json
import os
import re
import resource
import signal
import subprocess
import sys
import threading
import time

import dashboard_budget
import dashboard_targets
import repo_identity


class FingerprintDeadlineExceeded(Exception):
    pass


def dashboard_input_snapshot(scheduler, scheduler_fingerprint, marker):
    runtime = os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR")
    if not runtime:
        return None, {}, {}
    previous_state = {}
    if marker:
        try:
            with open(marker, encoding="utf-8") as source:
                previous_state = json.load(source)
        except (OSError, ValueError):
            pass
    previous_archive_inputs = previous_state.get("archive_inputs") if isinstance(previous_state, dict) else {}
    if not isinstance(previous_archive_inputs, dict):
        previous_archive_inputs = {}
    supervisor = os.environ.get("MAC_AUTOPILOT_SUPERVISOR_DIR", os.path.dirname(runtime))
    agent_home = os.environ.get("AGENT_HOME") or os.environ.get("ZF_HOME") or os.path.expanduser("~/.zenoforge")
    paths = [scheduler]
    paths.extend(os.path.join(runtime, name) for name in (
        "units.json", "units-archive.json", "workers.json", "config.json", "release.json", "budget.json",
        "node-health.json", "release-train.json", "pr-run-snapshot.json", "ci-spend.json",
        "station-health.json", "scheduler.log", "scheduler.log.1",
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
    config_path = os.environ.get("ZF_FACTORY_CONFIG_FILE") or os.path.join(agent_home, "factories.json")
    host_id = os.environ.get("ZF_HOST_ID")
    factory_name = os.environ.get("ZF_FACTORY_NAME") or "default"
    paths.extend((
        os.environ.get("AUTOPILOT_PAUSE_FILE") or os.path.join(agent_home, "PAUSE"),
        os.path.join(factory_home, "PAUSE"),
        os.path.join(factory_home, "scratch", "rl-merge-lane.log"),
        os.environ.get("ZF_FACTORY_CONFIG_FILE") or os.path.join(agent_home, "factories.json"),
        os.environ.get("MAC_AUTOPILOT_WT_ROOT") or os.path.join(agent_home, "autopilot-wt"),
        os.path.join(agent_home, "engine-versions"),
    ))
    current_repo = os.environ.get("ZF_FACTORY_TARGET_REPOSITORY") or os.environ.get("ZF_FACTORY_REPO") or ""
    factory_repo = os.environ.get("ZF_FACTORY_REPO") or os.environ.get("ZF_REPO") or ""
    root = os.environ.get("MAC_AUTOPILOT_ROOT")
    current_target_repo, factory_target_repo = dashboard_targets.target_repositories(
        root, os.path.join(factory_home, "checkout"), current_repo, factory_repo,
    )
    current_pause_file = os.environ.get("AUTOPILOT_PAUSE_FILE") or os.path.join(agent_home, "PAUSE")
    target_context = {
        "config_path": config_path,
        "host_id": host_id,
        "factory_name": factory_name,
        "current_repo": current_repo,
        "runtime": runtime,
        "current_pause_file": current_pause_file,
        "factory_home": factory_home,
        "factory_repo": factory_repo,
        "current_target_repo": current_target_repo,
        "factory_target_repo": factory_target_repo,
        "git_config_env": {
            key: value for key, value in os.environ.items()
            if key in ("GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT")
            or re.fullmatch(r"GIT_CONFIG_(?:KEY|VALUE)_\d+", key)
        },
    }
    target_paths, archive_inputs = dashboard_targets.dashboard_target_input_paths(
        config_path, host_id, factory_name, current_target_repo, runtime, current_pause_file,
        factory_home, factory_target_repo, previous_archive_inputs,
    )
    paths.extend(target_paths)
    paths.extend(repo_identity.global_config_paths())
    luna_roots = {
        os.path.join(agent_home, "scratch", "luna"),
        os.path.expanduser("~/.zenoforge/scratch/luna"),
        os.environ.get("ZF_LUNA_DIR", os.path.join(
            os.environ.get("WORKER_SCRATCH_ROOT", os.path.expanduser("~/.zenoforge/scratch")), "luna",
        )),
    }
    for luna_root in luna_roots:
        paths.extend(dashboard_targets.luna_input_paths(luna_root))
    if root:
        paths.extend(os.path.join(root, name) for name in (".git/HEAD", ".git/refs/heads/main", ".git/packed-refs"))
    facts = [scheduler_fingerprint, json.dumps(target_context, sort_keys=True, separators=(",", ":"))]
    for path in sorted(set(paths)):
        try:
            stat = os.stat(path)
            facts.append(f"{path}\t{stat.st_mtime_ns}\t{stat.st_ctime_ns}\t{stat.st_size}\t{stat.st_ino}")
        except OSError:
            facts.append(f"{path}\tmissing")
    return hashlib.sha256("\n".join(facts).encode()).hexdigest(), archive_inputs, previous_state


def dashboard_input_fingerprint(scheduler, scheduler_fingerprint):
    return dashboard_input_snapshot(scheduler, scheduler_fingerprint, None)[0]


def cached_dashboard_inputs(state, fingerprint, output, now):
    if not fingerprint or not os.path.isfile(output):
        return False
    try:
        if not isinstance(state, dict):
            return False
        age = now - float(state["rendered_at"])
        return state["fingerprint"] == fingerprint and 0 <= age < 300
    except (ValueError, TypeError, KeyError):
        return False


def remember_dashboard_inputs(marker, fingerprint, archive_inputs):
    temporary = f"{marker}.{os.getpid()}.tmp"
    try:
        with open(temporary, "w", encoding="utf-8") as target:
            json.dump({
                "fingerprint": fingerprint,
                "rendered_at": time.time(),
                "archive_inputs": archive_inputs,
            }, target, separators=(",", ":"))
            target.write("\n")
        os.replace(temporary, marker)
    finally:
        try:
            if os.path.exists(temporary):
                os.unlink(temporary)
        except OSError:
            pass


def cpu_seconds():
    own = resource.getrusage(resource.RUSAGE_SELF)
    children = resource.getrusage(resource.RUSAGE_CHILDREN)
    return own.ru_utime + own.ru_stime + children.ru_utime + children.ru_stime


def run_limit(name):
    try:
        return min(360, max(1, int(os.environ.get(name, "360"))))
    except ValueError:
        return 360


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "dashboard"
    if mode not in ("dashboard", "health", "full"):
        return 64
    overall_started = time.monotonic()
    overall_cpu = cpu_seconds()
    run_id = os.getpid()
    log_lock = threading.Lock()
    dashboard_limit = run_limit("AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS")
    health_limit = run_limit("AUTOPI_HEALTH_RUN_LIMIT_SECONDS")
    overall_limit = dashboard_limit + health_limit if mode == "full" else None
    overall_deadline = overall_started + overall_limit if overall_limit else None
    scheduler = os.path.join(os.path.dirname(os.path.realpath(__file__)), "scheduler.sh")

    def log(message):
        with log_lock:
            timestamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            print(f"[{timestamp}] views-run id={run_id} elapsed={time.monotonic() - overall_started:.1f}s {message}", flush=True)

    def run_mode(step, step_limit):
        started = time.monotonic()
        started_cpu = cpu_seconds()
        effective_limit = step_limit
        if overall_deadline is not None:
            effective_limit = min(effective_limit, max(0, overall_deadline - started))
        deadline = started + max(0, effective_limit - min(0.1, effective_limit / 10))
        shutdown_reserve = min(10, effective_limit / 6)
        work_deadline = deadline - shutdown_reserve
        log(f"event=step-start step={step}")
        if effective_limit <= 0:
            log(f"step={step} status=deadline rc=124 wall_s=0.000 cpu_s=0.000")
            log(f"event=end rc=124 wall_s=0.000 cpu_s=0.000 mode={step}")
            return 124
        inputs = None
        output = ""
        marker = ""
        output_before = None
        dashboard_done = False
        step_status = ["complete"]

        def partial():
            if step != "dashboard" or dashboard_done:
                return
            timeout = min(5, deadline - time.monotonic() - min(1, shutdown_reserve / 4))
            if timeout <= 0:
                log("event=partial-failed error=deadline")
                return

            def interrupt_partial(_signum, _frame):
                raise TimeoutError("partial write exceeded its remaining budget")

            previous_handler = signal.signal(signal.SIGALRM, interrupt_partial)
            signal.setitimer(signal.ITIMER_REAL, timeout)
            try:
                dashboard_budget.write_partial({"A": os.environ["MAC_AUTOPILOT_RUNTIME_DIR"]})
                log("event=partial")
            except (OSError, ValueError, TypeError, KeyError) as error:
                log(f"event=partial-failed error={error}")
            finally:
                signal.setitimer(signal.ITIMER_REAL, 0)
                signal.signal(signal.SIGALRM, previous_handler)

        try:
            with open(scheduler, "rb") as source:
                fingerprint = hashlib.sha256(source.read()).hexdigest()
            log(f"event=start mode={step} scheduler_sha256={fingerprint}")
            runtime = os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR", "")
            output = os.environ.get("MAC_AUTOPILOT_DASHBOARD_OUTPUT", os.path.join(runtime, "dashboard.data.js"))
            marker = os.path.join(runtime, ".dashboard-views-inputs.json")
            if step == "dashboard":
                archive_inputs = {}
                cache_state = {}
                snapshot_timeout = min(5, max(0, work_deadline - time.monotonic()))
                if snapshot_timeout:
                    def interrupt_snapshot(_signum, _frame):
                        raise FingerprintDeadlineExceeded()

                    previous_handler = signal.signal(signal.SIGALRM, interrupt_snapshot)
                    signal.setitimer(signal.ITIMER_REAL, snapshot_timeout)
                    try:
                        inputs, archive_inputs, cache_state = dashboard_input_snapshot(scheduler, fingerprint, marker)
                    except FingerprintDeadlineExceeded:
                        inputs = None
                        log("event=input-fingerprint-deadline action=render")
                    finally:
                        signal.setitimer(signal.ITIMER_REAL, 0)
                        signal.signal(signal.SIGALRM, previous_handler)
                else:
                    inputs = None
                    log("event=input-fingerprint-deadline action=render")
                output_before = os.stat(output) if os.path.isfile(output) else None
                if cached_dashboard_inputs(cache_state, inputs, output, time.time()):
                    log(f"step=dashboard status=skipped reason=inputs-unchanged wall_s={time.monotonic() - started:.3f} cpu_s={cpu_seconds() - started_cpu:.3f}")
                    log("event=skip reason=inputs-unchanged")
                    wall = time.monotonic() - started
                    cpu = cpu_seconds() - started_cpu
                    log(f"event=step-end step=dashboard rc=0 wall_s={wall:.3f} cpu_s={cpu:.3f}")
                    log(f"event=end rc=0 wall_s={wall:.3f} cpu_s={cpu:.3f} mode=dashboard")
                    return 0
            env = os.environ.copy()
            env["AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS"] = str(dashboard_limit)
            env["AUTOPI_HEALTH_RUN_LIMIT_SECONDS"] = str(health_limit)
            if step == "dashboard":
                env["AUTOPI_DASHBOARD_DEADLINE_MONOTONIC"] = str(started + effective_limit - min(30, effective_limit / 2))
            else:
                env["AUTOPI_DASHBOARD_DEADLINE_MONOTONIC"] = str(deadline)
            process = subprocess.Popen(
                ["bash", scheduler, "--views", step], env=env, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True,
            )
        except OSError as error:
            log(f"event=start-failed step={step} error={error}")
            partial()
            wall = time.monotonic() - started
            cpu = cpu_seconds() - started_cpu
            log(f"step={step} status=failed rc=1 wall_s={wall:.3f} cpu_s={cpu:.3f}")
            log(f"event=end rc=1 wall_s={wall:.3f} cpu_s={cpu:.3f} mode={step}")
            return 1

        def relay():
            for line in process.stdout:
                value = line.rstrip()
                result_match = re.search(r"views-step step=([a-z-]+) status=([a-z-]+) rc=(\d+)", value)
                if result_match and result_match.group(1) == step:
                    step_status[0] = result_match.group(2)
                log(f"output {value}")

        reader = threading.Thread(target=relay, daemon=True)
        reader.start()
        kill_reason = None
        while True:
            remaining = work_deadline - time.monotonic()
            if remaining <= 0:
                kill_reason = "deadline"
                break
            try:
                rc = process.wait(timeout=min(0.25, remaining))
                break
            except subprocess.TimeoutExpired:
                continue
        if kill_reason:
            log(f"event=killed reason=deadline step={step}")
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            remaining = max(0, deadline - time.monotonic())
            if remaining:
                try:
                    process.wait(timeout=min(5, remaining))
                except subprocess.TimeoutExpired:
                    pass
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            remaining = max(0, deadline - time.monotonic())
            if remaining and process.poll() is None:
                try:
                    process.wait(timeout=min(1, remaining))
                except subprocess.TimeoutExpired:
                    pass
            waited_rc = process.poll()
            if waited_rc == 0:
                rc = 0
                kill_reason = None
            else:
                rc = 124
        reader.join(timeout=max(0, min(1, deadline - time.monotonic())))
        dashboard_done = step == "dashboard" and rc == 0
        if rc != 0 and step == "dashboard":
            partial()
        rc = 128 - rc if rc < 0 else rc
        if step == "dashboard" and rc == 0 and inputs:
            try:
                output_after = os.stat(output)
                if output_before is None or (output_before.st_mtime_ns, output_before.st_ino) != (output_after.st_mtime_ns, output_after.st_ino):
                    write_timeout = max(0, deadline - time.monotonic())
                    if write_timeout:
                        previous_handler = signal.signal(signal.SIGALRM, interrupt_snapshot)
                        signal.setitimer(signal.ITIMER_REAL, write_timeout)
                        try:
                            remember_dashboard_inputs(marker, inputs, archive_inputs)
                        except FingerprintDeadlineExceeded:
                            log("event=input-cache-write-deadline")
                        finally:
                            signal.setitimer(signal.ITIMER_REAL, 0)
                            signal.signal(signal.SIGALRM, previous_handler)
                    else:
                        log("event=input-cache-write-deadline")
            except OSError as error:
                log(f"event=input-cache-failed error={error}")
        if kill_reason:
            step_status[0] = "deadline"
        wall = time.monotonic() - started
        cpu = cpu_seconds() - started_cpu
        log(f"step={step} status={step_status[0]} rc={rc} wall_s={wall:.3f} cpu_s={cpu:.3f}")
        log(f"event=step-end step={step} rc={rc} wall_s={wall:.3f} cpu_s={cpu:.3f}")
        log(f"event=end rc={rc} wall_s={wall:.3f} cpu_s={cpu:.3f} mode={step}")
        return rc

    log(f"event=start mode={mode}")
    if mode == "full":
        dashboard_rc = run_mode("dashboard", dashboard_limit)
        health_rc = run_mode("health", health_limit)
        rc = dashboard_rc or health_rc
    else:
        rc = run_mode(mode, dashboard_limit if mode == "dashboard" else health_limit)
    log(f"event=end rc={rc} wall_s={time.monotonic() - overall_started:.3f} cpu_s={cpu_seconds() - overall_cpu:.3f} mode={mode}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
