"""Share of release-exploration feature rows left unconfirmed (state/explore/<sha>/progress.jsonl)."""
import glob
import json
import os
from datetime import timedelta

ID = "delivery.explore_unconfirmed_pct_7d"
WINDOW = timedelta(days=7)
UNCONFIRMED = frozenset({"driver-error", "unconfirmed-budget-time", "unconfirmed-budget-tokens", "invalid-evidence"})
CRITERIA = {ID: ("delivery", "release-exploration features left unconfirmed, 7 d (measured, no bound)", 0, -1, True)}
MEANING = {ID: "探索跑过的功能里，驱动出错、预算用尽或证据无效而没有被确认的比例：越高，探索越像没在干活。"}
SOURCE = {ID: "state/explore/<sha>/progress.jsonl 的 feature 行（state.json started_epoch 在近 7 天内的运行）"}


def collect(agent_home, now, sample_counts=None):
    total = unconfirmed = 0
    cutoff = (now - WINDOW).timestamp()
    for state in glob.glob(os.path.join(agent_home, "state", "explore", "*", "state.json")):
        run = os.path.dirname(state)
        try:
            with open(state, encoding="utf-8") as source:
                started = float(json.load(source).get("started_epoch") or 0)
            if not cutoff <= started <= now.timestamp():
                continue
            with open(os.path.join(run, "progress.jsonl"), encoding="utf-8") as source:
                lines = source.read().splitlines()
        except (OSError, ValueError, TypeError, AttributeError):
            continue
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if not isinstance(row, dict) or not isinstance(row.get("outcome"), str):
                continue
            total += 1
            unconfirmed += row["outcome"] in UNCONFIRMED
    if sample_counts is not None:
        sample_counts[ID] = total
    return {ID: 100 * unconfirmed / total if total else None}
