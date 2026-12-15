import glob
import json
import os
from datetime import datetime, timezone
from pathlib import Path

import live_delivery

CENSUS = "awaiting-release-census.json"
CENSUS_MAX_AGE_SECONDS = 1800


def unavailable():
    return {
        "available": False,
        "waiting": None,
        "oldest_wait_hours": None,
        "merged_not_deployed": {"count": None, "oldest_wait_hours": None},
        "deployed_not_closed": {"count": None, "oldest_wait_hours": None},
    }


def read_open_issues(runtime, now):
    try:
        with open(os.path.join(runtime, CENSUS), encoding="utf-8") as source:
            census = json.load(source)
    except (OSError, ValueError):
        return None
    created_at = census.get("created_at") if isinstance(census, dict) else None
    if (not isinstance(created_at, (int, float)) or isinstance(created_at, bool)
            or census.get("schema") != 1 or census.get("complete") is not True
            or now.timestamp() < created_at or now.timestamp() - created_at > CENSUS_MAX_AGE_SECONDS):
        return None
    issues = census.get("issues")
    if not isinstance(issues, list) or any(
            not isinstance(issue, dict) or type(issue.get("number")) is not int
            or issue["number"] < 1 or issue.get("state") != "OPEN" for issue in issues):
        return None
    return {issue["number"] for issue in issues}


def read_states(agent_home):
    state_dir = os.environ.get("ZF_ISSUE_STATE_DIR") or os.path.join(agent_home, "state")
    for path in glob.glob(os.path.join(state_dir, "*.json")):
        try:
            with open(path, encoding="utf-8") as source:
                state = json.load(source)
        except (OSError, ValueError):
            continue
        number = os.path.basename(path)[:-5]
        if number.isdigit() and isinstance(state, dict):
            yield int(number), state


def _time(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed.replace(tzinfo=timezone.utc) if parsed.tzinfo is None else parsed.astimezone(timezone.utc)


def summarize(states, open_issues, agent_home, repo_root, now):
    if open_issues is None:
        return unavailable()
    waiting = []
    for number, state in states:
        if number not in open_issues or state.get("state") != "awaiting-release":
            continue
        entered = _time(state.get("state_changed_at"))
        age = max(0.0, (now - entered).total_seconds() / 3600) if entered else None
        waiting.append((state, age))
    all_ages = [age for _, age in waiting if age is not None]
    result = unavailable()
    result.update({
        "available": True,
        "waiting": len(waiting),
        "oldest_wait_hours": round(max(all_ages), 1) if all_ages else None,
    })
    live = live_delivery.read_live_sha(agent_home)
    if live is None:
        return result
    ancestors = live_delivery.ancestor_shas(repo_root, live["sha"])
    if ancestors is None:
        return result
    ages = {"merged_not_deployed": [], "deployed_not_closed": []}
    counts = {"merged_not_deployed": 0, "deployed_not_closed": 0}
    for state, age in waiting:
        run = state.get("run")
        evidence = run.get("evidence") if isinstance(run, dict) else None
        merge = evidence.get("merged_pr") if isinstance(evidence, dict) else None
        merge_sha = merge.get("merge_sha") if isinstance(merge, dict) else None
        deployed = state.get("deploy_state") == "deployed" or (
            live_delivery.valid_sha(merge_sha) and merge_sha in ancestors)
        queue = "deployed_not_closed" if deployed else "merged_not_deployed"
        counts[queue] += 1
        if age is not None:
            ages[queue].append(age)
    result.update({
        name: {"count": counts[name],
               "oldest_wait_hours": round(max(ages[name]), 1) if ages[name] else None}
        for name in counts
    })
    return result


def repository_root():
    return (os.environ.get("MAC_AUTOPILOT_ROOT") or os.environ.get("ZF_REPO_DIR")
            or str(Path(__file__).resolve().parents[2]))


def read_summary(runtime, agent_home, now):
    return summarize(read_states(agent_home), read_open_issues(runtime, now), agent_home, repository_root(), now)


def report_line(summary):
    if not isinstance(summary, dict) or summary.get("available") is not True:
        return "release queue: unavailable"

    def show_age(value):
        return "none" if value is None else f"{value:g}h"

    def show_split(queue):
        if queue["count"] is None:
            return "NO-DATA"
        return f"{queue['count']}/{show_age(queue['oldest_wait_hours'])}"

    merged = summary["merged_not_deployed"]
    deployed = summary["deployed_not_closed"]
    return (f"release queue: waiting={summary['waiting']} oldest={show_age(summary['oldest_wait_hours'])} "
            f"merged-not-deployed={show_split(merged)} deployed-not-closed={show_split(deployed)}")
