METRIC_ID = "ci.pr_wall_p50_min"
CRITERIA = {METRIC_ID: ("ci+merge", "PR CI wall minutes p50", 15, 30, False)}
MEANING = {METRIC_ID: "Completed PR workflow wall time p50; the detail reports p90 from the same sample."}
SOURCE = {METRIC_ID: "ci-spend.json: completed pull_request and pull_request_target runs from run_started_at to updated_at; samples every 30 minutes, minimum 5 runs"}


def score_values(spend, now, parse_ts):
    sampled_at = parse_ts(spend.get("sampled_at"))
    if sampled_at is None or (now - sampled_at).total_seconds() >= 7200:
        return None, None
    return spend.get("pr_wall_p50_min"), spend.get("pr_wall_p90_min")


def detail_text(p90):
    return "p90=NO-DATA" if p90 is None else f"p90={p90:.1f} min"
