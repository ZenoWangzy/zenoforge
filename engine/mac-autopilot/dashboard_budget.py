import json
import os
import signal
import sys
import tempfile
import time

VIEW_LIMIT_SECONDS = 900
PUBLISH_HEADROOM_SECONDS = 180
DEFAULT_BUDGET_SECONDS = VIEW_LIMIT_SECONDS - PUBLISH_HEADROOM_SECONDS


def install(state):
    try:
        seconds = min(int(os.environ.get("AUTOPI_DASHBOARD_BUDGET_SECONDS", str(DEFAULT_BUDGET_SECONDS))), DEFAULT_BUDGET_SECONDS)
        if seconds <= 0:
            seconds = DEFAULT_BUDGET_SECONDS
    except ValueError:
        seconds = DEFAULT_BUDGET_SECONDS
    try:
        deadline = float(os.environ["AUTOPI_DASHBOARD_DEADLINE_MONOTONIC"])
        seconds = min(seconds, max(0.001, deadline - time.monotonic()))
    except (KeyError, ValueError):
        pass

    def expired(_signum, _frame):
        signal.setitimer(signal.ITIMER_REAL, 0)
        try:
            write_partial(state)
            print("dashboard partial write complete", flush=True)
        except (OSError, ValueError, TypeError) as error:
            print(f"dashboard partial write failed: {error}", file=sys.stderr)
        raise SystemExit(124)

    signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, seconds)


def write_partial(state):
    output = os.environ.get("MAC_AUTOPILOT_DASHBOARD_OUTPUT", os.path.join(state["A"], "dashboard.data.js"))
    data = state.get("data")
    if not isinstance(data, dict):
        try:
            with open(output, encoding="utf-8") as source:
                text = source.read().strip()
            data = json.loads(text[len("window.DASH="):-1]) if text.startswith("window.DASH=") and text.endswith(";") else {}
            if not isinstance(data, dict):
                data = {}
        except (OSError, ValueError):
            data = {}
    else:
        data = dict(data)

    sections = {
        "units": "units", "workers": "wl", "release": "release", "cost": "cost_data",
        "cost_ledger": "cost_ledger", "traffic": "traffic", "ci_live": "ci_live",
        "live_workers": "live_workers_data", "factory": "factory_data", "founder_reqs": "founder_data",
        "repo_sections": "repo_sections", "source_freshness": "source_freshness", "engine_live": "engine_live",
        "pipeline_pauses": "pause_states", "stations": "station_data", "release_train": "release_train_state",
        "knobs": "knobs", "funnel": "funnel",
    }
    for section, name in sections.items():
        if name in state:
            data[section] = state[name]
    if isinstance(state.get("front"), dict) and "stages" in state["front"]:
        data["front"] = state["front"]
    cfg = state.get("cfg")
    if isinstance(cfg, dict):
        keys = ("models", "max_workers", "daily_token_budget", "pricing", "pricing_note", "focus_mode",
                "auto_merge", "tick_seconds", "waste")
        data["config"] = {key: cfg[key] for key in keys if key in cfg}
    data.update(generated=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                repo=os.environ.get("ZF_REPO", ""), partial=True)

    parent = os.path.dirname(os.path.abspath(output))
    fd, temporary = tempfile.mkstemp(prefix=".dashboard-partial-", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as target:
            target.write("window.DASH=")
            json.dump(data, target, ensure_ascii=False)
            target.write(";")
        os.replace(temporary, output)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
