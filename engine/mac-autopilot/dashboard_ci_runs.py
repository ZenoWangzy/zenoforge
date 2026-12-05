from datetime import datetime, timezone

QUEUE_WINDOW_SECONDS = 900


def run_counts(runs, tick_seconds, gh, repo):
    if runs is None: return None, None
    queued = queued_run_count(runs, tick_seconds, gh, repo)
    running = sum(1 for run in runs if isinstance(run, dict) and run.get("status") == "in_progress")
    return queued, running


def queued_run_count(runs, tick_seconds, gh, repo):
    cadence = tick_seconds if isinstance(tick_seconds, (int, float)) and tick_seconds >= 30 else 120
    queue_window = max(QUEUE_WINDOW_SECONDS, 2 * cadence)
    now = datetime.now(timezone.utc)
    count = 0
    for run in runs:
        if not isinstance(run, dict) or run.get("status") != "queued": continue
        try:
            created = datetime.fromisoformat(run["createdAt"].replace("Z", "+00:00"))
            if created.tzinfo is None or not 0 <= (now - created).total_seconds() < queue_window: continue
            updated_at = run.get("updatedAt")
            updated = datetime.fromisoformat(updated_at.replace("Z", "+00:00")) if isinstance(updated_at, str) else created
            if updated.tzinfo is None: continue
        except (KeyError, OverflowError, TypeError, ValueError):
            continue
        if updated > created:
            run_id = run.get("databaseId")
            if not isinstance(run_id, int) or isinstance(run_id, bool) or run_id < 1: continue
            args = ["run", "view", str(run_id)]
            if repo: args.extend(["--repo", repo])
            args.extend(["--json", "status"])
            detail = gh(args)
            if not isinstance(detail, dict) or not isinstance(detail.get("status"), str) or not detail["status"]: return None
            if detail["status"] != "queued": continue
        count += 1
    return count
