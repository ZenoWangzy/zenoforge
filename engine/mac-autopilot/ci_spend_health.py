PR_FAILED_CANCELLED_ID = "ci.pr_failed_cancelled_runner_pct"

CRITERIA = {
    "ci.waste_runner_pct": ("ci+merge", "CI runner minutes that could not change a verdict %", 20, 35, False),
    PR_FAILED_CANCELLED_ID: ("ci+merge", "PR CI runner minutes on failed + cancelled jobs %", 20, 100, False),
}

MEANING = {
    PR_FAILED_CANCELLED_ID: "失败或取消的 PR CI job runner 分钟 ÷ 所有 PR CI runner 分钟。",
}

SOURCE = {
    "ci.waste_runner_pct": "ci-spend.json（ci_spend.py 每 30 分钟用 GitHub Actions jobs API 统计）",
    PR_FAILED_CANCELLED_ID: "ci-spend.json（ci_spend.py 按 pull_request / pull_request_target 统计失败或取消 job 的 runner 分钟）",
}


def collect(spend, sampled_at, now):
    fresh = sampled_at and (now - sampled_at).total_seconds() < 7200
    return {
        "ci.waste_runner_pct": spend.get("waste_pct") if fresh else None,
        PR_FAILED_CANCELLED_ID: spend.get("pr_failed_cancelled_pct") if fresh else None,
    }


def display_value(metric_id, value):
    return f"{value:.2f}" if metric_id == PR_FAILED_CANCELLED_ID else None
