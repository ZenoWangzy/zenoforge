def collect(spend, sampled_at, now):
    fresh = sampled_at and (now - sampled_at).total_seconds() < 7200
    return spend.get("waste_pct") if fresh else None, spend.get("pr_failed_cancelled_pct") if fresh else None


def display_percent(value, healthy_bound):
    rounded = f"{value:.2f}"
    return f"{value:.15g}" if value > healthy_bound and float(rounded) <= healthy_bound else rounded
