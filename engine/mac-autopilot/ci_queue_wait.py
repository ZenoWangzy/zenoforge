import math
from datetime import datetime, timedelta, timezone

CRITERIA = {
    "ci.queue_wait_p50_min": ("ci+merge", "CI queue wait p50 min, last hour", 100000, 100001, False),
    "ci.queue_wait_p90_min": ("ci+merge", "CI queue wait p90 min, last hour", 100000, 100001, False),
    "ci.pr_suite_queue_wait_p90_min": ("ci+merge", "PR suite queue wait p90 min, last hour", 4.99, 5, False),
}
MEANING = {
    "ci.queue_wait_p50_min": "Engine CI jobs' median time from job creation to runner start, over the last hour; observed without a bound.",
    "ci.queue_wait_p90_min": "Engine CI jobs' p90 time from job creation to runner start, over the last hour; observed without a bound.",
    "ci.pr_suite_queue_wait_p90_min": "PR engine suite jobs' p90 time from job creation to runner start, over the last hour; target below five minutes.",
}
SOURCE = {key: "ci-spend.json: GitHub Actions engine-tests job created_at to started_at; sampled every 30 minutes, grouped by start hour UTC" for key in CRITERIA}


def timestamp(value):
    try:
        return datetime.strptime(str(value)[:20], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except ValueError:
        return None


def extract(jobs):
    return [{"name": job.get("name"), "created_at": job.get("created_at"), "started_at": job.get("started_at")}
            for job in jobs if job.get("runner_name")]


def percentiles(values):
    values = sorted(values)
    def at(q):
        return round(values[math.ceil(q * len(values)) - 1], 2) if values else None
    return {"n": len(values), "p50_min": at(.5), "p90_min": at(.9)}


def summarize(cache, now):
    samples = []
    since = now - timedelta(hours=24)
    for run in cache.values():
        if not run.get("queue_engine"):
            continue
        observed = timestamp(run.get("observed_at")) or now
        for job in run.get("queue_waits", []):
            created, started = timestamp(job.get("created_at")), timestamp(job.get("started_at"))
            if not created or not started or not since <= started <= now or started < created or started > observed:
                continue
            name = job.get("name") or ""
            suite = name.startswith("suites (") or name == "suites"
            samples.append((started, (started - created).total_seconds() / 60,
                            suite and run.get("queue_event") in ("pull_request", "pull_request_target"),
                            suite and run.get("queue_event") == "push" and run.get("queue_branch") == "main"))

    def group(rows):
        return {"all": percentiles([row[1] for row in rows]),
                "pr_suites": percentiles([row[1] for row in rows if row[2]]),
                "main_suites": percentiles([row[1] for row in rows if row[3]])}

    start = since.replace(minute=0, second=0, microsecond=0)
    end = now.replace(minute=0, second=0, microsecond=0)
    hours = []
    while start <= end:
        rows = [row for row in samples if start <= row[0] < start + timedelta(hours=1)]
        hours.append({"hour": start.strftime("%Y-%m-%dT%H:%M:%SZ"), **group(rows)})
        start += timedelta(hours=1)
    return {"last_hour": group([row for row in samples if now - timedelta(hours=1) <= row[0] <= now]),
            "hourly": hours}


def fresh(spend, now):
    sampled = timestamp(spend.get("sampled_at"))
    age = (now - sampled).total_seconds() if sampled else None
    return spend.get("queue_wait") if age is not None and 0 <= age < 7200 else None


def metrics(spend, now):
    last = (fresh(spend, now) or {}).get("last_hour") or {}
    return {"ci.queue_wait_p50_min": (last.get("all") or {}).get("p50_min"),
            "ci.queue_wait_p90_min": (last.get("all") or {}).get("p90_min"),
            "ci.pr_suite_queue_wait_p90_min": (last.get("pr_suites") or {}).get("p90_min")}


def sample_counts(spend, now):
    last = (fresh(spend, now) or {}).get("last_hour") or {}
    return {"ci.queue_wait_p50_min": (last.get("all") or {}).get("n"),
            "ci.queue_wait_p90_min": (last.get("all") or {}).get("n"),
            "ci.pr_suite_queue_wait_p90_min": (last.get("pr_suites") or {}).get("n")}


def windows(spend, now):
    return {key: {"value_1h": value, "trend_1h": None, "short_window": "1h" if value is not None else None}
            for key, value in metrics(spend, now).items()}


def print_hourly(spend, now):
    queue = fresh(spend, now)
    print("CI queue wait by UTC start hour (minutes p50/p90; jobs / PR suites):")
    shown = False
    for row in (queue or {}).get("hourly", []):
        if row["all"]["n"]:
            shown = True
            all_jobs, pr = row["all"], row["pr_suites"]
            print(f"  {row['hour']} {all_jobs['p50_min']}/{all_jobs['p90_min']} n={all_jobs['n']} / {pr['p50_min']}/{pr['p90_min']} n={pr['n']}")
    if not shown:
        print("  NO-DATA")
