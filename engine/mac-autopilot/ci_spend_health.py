PR_FAILED_CANCELLED_ID = "ci.pr_failed_cancelled_runner_pct"

CRITERIA = {
    PR_FAILED_CANCELLED_ID: ("ci+merge", "PR CI runner minutes on failed + cancelled jobs %", 20, 100, False),
}
MEANING = {
    PR_FAILED_CANCELLED_ID: "失败或取消的 PR CI job runner 秒数 ÷ 所有 PR CI runner 秒数。",
}
SOURCE = {
    PR_FAILED_CANCELLED_ID: "ci-spend.json（ci_spend.py 按 pull_request / pull_request_target 统计失败或取消 job runner 秒数）",
}


def collect(spend, sampled_at, now):
    fresh = sampled_at and (now - sampled_at).total_seconds() < 7200
    return spend.get("waste_pct") if fresh else None, spend.get("pr_failed_cancelled_pct") if fresh else None


def display_percent(value, healthy_bound):
    rounded = f"{value:.2f}"
    return f"{value:.15g}" if value > healthy_bound and float(rounded) <= healthy_bound else rounded
