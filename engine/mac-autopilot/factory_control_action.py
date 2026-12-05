import argparse, fcntl, hashlib, json, os, tempfile
from datetime import datetime
from pathlib import Path


def alert_state_path(runtime):
    return os.path.join(runtime, "factory-control-alerts.json")


def _timestamp(value):
    if not isinstance(value, str) or not value:
        raise ValueError("timestamp is required")
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("timestamp must include a timezone")
    return value


def _event(repo, alert, observed_at, action, started_at, ended_at, result, attempt, resulting_state):
    if not isinstance(repo, str) or not repo:
        raise ValueError("repo is required")
    if not isinstance(alert, str) or not alert or not isinstance(action, str) or not action:
        raise ValueError("alert and action are required")
    if not isinstance(result, str) or not result or not isinstance(resulting_state, str) or not resulting_state:
        raise ValueError("result and resulting_state are required")
    if type(attempt) is not int or attempt < 0:
        raise ValueError("attempt must be a nonnegative integer")
    observed_at = _timestamp(observed_at)
    started_at = _timestamp(started_at) if started_at else None
    ended_at = _timestamp(ended_at) if ended_at else None
    row = {
        "schema_version": 1,
        "record_type": "event",
        "event_type": "factory.control.action",
        "ts": ended_at or observed_at,
        "repo": repo,
        "alert": alert,
        "observed_at": observed_at,
        "action": action,
        "started_at": started_at,
        "ended_at": ended_at,
        "result": result,
        "attempt": attempt,
        "resulting_state": resulting_state,
    }
    identity = json.dumps(row, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    row["event_id"] = hashlib.sha256(identity.encode()).hexdigest()
    return row


def _append_event(agent_home, row):
    stamp = row["ts"]
    month = stamp[:7]
    if len(month) != 7 or month[4] != "-" or not month[:4].isdigit() or not month[5:].isdigit():
        raise ValueError("event timestamp has no valid month")
    metrics = Path(agent_home) / "metrics"
    metrics.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(metrics, 0o700)
    path = metrics / f"efficiency-{month}.jsonl"
    with open(f"{path}.lock", "a", encoding="utf-8") as lock:
        os.chmod(f"{path}.lock", 0o600)
        fcntl.flock(lock, fcntl.LOCK_EX)
        with open(path, "a", encoding="utf-8") as output:
            os.chmod(path, 0o600)
            output.write(json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n")


def _load_state(path):
    try:
        state = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {"alerts": {}}
    if not isinstance(state, dict) or not isinstance(state.get("alerts"), dict):
        raise ValueError("control alert state is invalid")
    return state


def _save_state(path, state):
    parent = Path(path).parent
    parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temporary = tempfile.mkstemp(prefix=".factory-control-alerts.", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            os.fchmod(output.fileno(), 0o600)
            json.dump(state, output, ensure_ascii=False, separators=(",", ":"))
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def _state_lock(runtime):
    path = alert_state_path(runtime)
    Path(runtime).mkdir(parents=True, exist_ok=True, mode=0o700)
    lock = open(f"{path}.lock", "a", encoding="utf-8")
    os.chmod(f"{path}.lock", 0o600)
    fcntl.flock(lock, fcntl.LOCK_EX)
    return path, lock


def _remember(entry, row):
    entry["last_action"] = row["action"]
    entry["last_result"] = row["result"]
    entry["last_event_attempt"] = row["attempt"]
    entry["last_attempt"] = max(entry.get("last_attempt", 0), row["attempt"])
    entry["last_resulting_state"] = row["resulting_state"]


def record_control_action(runtime, agent_home, repo, alert, observed_at, action, started_at, ended_at,
                          result, attempt, resulting_state, subject=None):
    row = _event(repo, alert, observed_at, action, started_at, ended_at, result, attempt, resulting_state)
    subject = subject or alert
    path, lock = _state_lock(runtime)
    try:
        state = _load_state(path)
        entry = state["alerts"].get(alert, {"observed_at": row["observed_at"], "last_attempt": 0})
        if action in ("no actuator", "stuck-worker-observation") and all(
            entry.get(key) == row[field] for key, field in (
                ("last_action", "action"), ("last_result", "result"),
                ("last_event_attempt", "attempt"), ("last_resulting_state", "resulting_state"))
        ):
            return False
        _append_event(agent_home, row)
        _remember(entry, row)
        attempts = entry.setdefault("attempts", {})
        attempts[subject] = max(attempts.get(subject, 0), attempt)
        state["alerts"][alert] = entry
        _save_state(path, state)
        return True
    finally:
        fcntl.flock(lock, fcntl.LOCK_UN)
        lock.close()


def observe_alert(runtime, agent_home, repo, alert, state_name, observed_at, active, no_actuator=False):
    observe_alerts(runtime, agent_home, repo,
                   {alert: {"state": state_name, "active": active, "no_actuator": no_actuator}}, observed_at)


def observe_alerts(runtime, agent_home, repo, observations, observed_at):
    observed_at = _timestamp(observed_at)
    path, lock = _state_lock(runtime)
    try:
        state = _load_state(path)
        alerts = state["alerts"]
        changed = False
        for alert, observation in observations.items():
            state_name = observation["state"]
            if not isinstance(state_name, str) or not state_name:
                raise ValueError("state is required")
            entry = alerts.get(alert)
            if observation["active"]:
                if entry is None:
                    entry = {"observed_at": observed_at, "last_attempt": 0}
                    alerts[alert] = entry
                    changed = True
                if observation.get("no_actuator") and entry.get("last_action") != "no actuator":
                    row = _event(repo, alert, observed_at, "no actuator", "", "", "no actuator", 0, state_name)
                    _append_event(agent_home, row)
                    _remember(entry, row)
                    changed = True
                continue
            if entry is None:
                continue
            row = _event(repo, alert, observed_at, "alert-recovery", "", observed_at, "observed",
                         entry.get("last_attempt", 0), state_name)
            _append_event(agent_home, row)
            del alerts[alert]
            changed = True
        if changed:
            _save_state(path, state)
    finally:
        fcntl.flock(lock, fcntl.LOCK_UN)
        lock.close()


def next_control_action_attempt(runtime, alert, subject=None):
    path, lock = _state_lock(runtime)
    try:
        state = _load_state(path)
        entry = state["alerts"].get(alert, {})
        return entry.get("attempts", {}).get(subject or alert, 0) + 1
    finally:
        fcntl.flock(lock, fcntl.LOCK_UN)
        lock.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("operation", choices=("record", "observe", "next-attempt"))
    parser.add_argument("--runtime", default=os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR", ""), required=False)
    parser.add_argument("--agent-home", default=os.environ.get("AGENT_HOME", ""), required=False)
    parser.add_argument("--repo", default=os.environ.get("ZF_REPO", ""), required=False)
    parser.add_argument("--alert", required=True)
    parser.add_argument("--subject", default="")
    parser.add_argument("--observed-at")
    parser.add_argument("--action")
    parser.add_argument("--started-at", default="")
    parser.add_argument("--ended-at", default="")
    parser.add_argument("--result")
    parser.add_argument("--attempt", type=int, default=0)
    parser.add_argument("--resulting-state")
    parser.add_argument("--active", action="store_true")
    parser.add_argument("--no-actuator", action="store_true")
    args = parser.parse_args()
    if args.operation == "next-attempt":
        if not args.runtime:
            parser.error("runtime is required")
        print(next_control_action_attempt(args.runtime, args.alert, args.subject))
    elif not args.runtime or not args.agent_home or not args.repo or not args.observed_at or not args.resulting_state:
        parser.error("runtime, agent-home, repo, observed-at, and resulting-state are required")
    elif args.operation == "record":
        if not args.action or not args.result:
            parser.error("record requires action and result")
        record_control_action(args.runtime, args.agent_home, args.repo, args.alert, args.observed_at,
                              args.action, args.started_at, args.ended_at, args.result, args.attempt,
                              args.resulting_state, args.subject)
    else:
        observe_alert(args.runtime, args.agent_home, args.repo, args.alert, args.resulting_state,
                      args.observed_at, args.active, args.no_actuator)


if __name__ == "__main__":
    main()
