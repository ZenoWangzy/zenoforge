"""Failure reasons for delivery census inputs used by node_health."""

import json
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor, wait
from datetime import datetime, timedelta, timezone
import gh_caller

LAST_GOOD = "delivery-rows-last-good.json"  # next to node-health.json; the last complete issue and PR census
MAX_AGE = timedelta(hours=24)


def _error_text(stderr):
    return " ".join(str(stderr or "").split())[:160]


def gh_json(command, timeout, on_unavailable=None):
    """Run one gh JSON read, reporting why its result could not be used."""
    def unavailable(reason):
        if on_unavailable:
            on_unavailable(reason)

    try:
        result = gh_caller.run_gh(["gh", *command], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        unavailable(f"timeout {timeout:g}s")
        return None
    except OSError as exc:
        unavailable(f"os error: {_error_text(exc)}")
        return None
    if result.returncode != 0:
        unavailable(f"rc {result.returncode}: {_error_text(result.stderr)}")
        return None
    try:
        value = json.loads(result.stdout or "null")
    except ValueError:
        unavailable("invalid json")
        return None
    if value is None:
        unavailable("invalid json")
    return value


def parallel_gh_json(commands, timeout, fanout, batch_timeout, run_json, on_unavailable=None):
    """Run independent gh reads with bounded concurrency and retain each failure reason."""
    if not commands:
        return []
    pool = ThreadPoolExecutor(max_workers=min(fanout, len(commands)))
    futures = {}
    for index, command in enumerate(commands):
        if on_unavailable:
            report = lambda reason, index=index: on_unavailable(index, reason)
            future = pool.submit(run_json, command, timeout, report)
        else:
            future = pool.submit(run_json, command, timeout)
        futures[future] = index
    done, pending = wait(futures, timeout=batch_timeout)
    results = [None] * len(commands)
    for future in done:
        results[futures[future]] = future.result()
    for future in pending:
        future.cancel()
    pool.shutdown(wait=False, cancel_futures=True)
    return results


def git_revert_times(root, tip="HEAD", on_unavailable=None, revert_shas=None):
    """Map reverted merge SHAs to their newest revert commit time on a Git tip."""
    timeout = 20
    def unavailable(reason):
        if on_unavailable:
            on_unavailable(reason)

    try:
        result = subprocess.run(
            ["git", "-C", root, "log", "--format=%ct%x00%H%x00%B%x1e", "--grep=This reverts commit", tip],
            capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        unavailable(f"timeout {timeout}s")
        return None
    except OSError as exc:
        unavailable(f"os error: {_error_text(exc)}")
        return None
    if result.returncode != 0:
        unavailable(f"rc {result.returncode}: {_error_text(result.stderr)}")
        return None
    revert_records = []
    abbreviated_shas = set()
    for record in result.stdout.split("\x1e"):
        epoch, separator, rest = record.partition("\x00")
        commit, separator_sha, message = rest.partition("\x00")
        if not separator or not separator_sha:
            continue
        try:
            at = datetime.fromtimestamp(int(epoch.strip()), timezone.utc)
        except (ValueError, OverflowError, OSError):
            continue
        for marker_sha in re.findall(r"This reverts commit ([0-9a-f]{4,40})\.", message):
            revert_records.append((marker_sha, at, commit))
            if len(marker_sha) < 40:
                abbreviated_shas.add(marker_sha)
    resolved_shas = {}
    if abbreviated_shas:
        markers = sorted(abbreviated_shas)
        try:
            resolved = subprocess.run(
                ["git", "-C", root, "cat-file", "--batch-check=%(objectname) %(objecttype)"],
                input="".join(f"{marker}\n" for marker in markers), capture_output=True,
                text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            unavailable(f"timeout {timeout}s")
            return None
        except OSError as exc:
            unavailable(f"os error: {_error_text(exc)}")
            return None
        if resolved.returncode != 0:
            unavailable(f"rc {resolved.returncode}: {_error_text(resolved.stderr)}")
            return None
        resolved_lines = resolved.stdout.splitlines()
        if len(resolved_lines) != len(markers):
            unavailable("invalid output")
            return None
        for marker, line in zip(markers, resolved_lines):
            object_sha, separator, object_type = line.partition(" ")
            if separator and object_type == "commit" and re.fullmatch(r"[0-9a-f]{40}", object_sha):
                resolved_shas[marker] = object_sha
    reverted = {}
    for marker_sha, at, commit in revert_records:
        merge_sha = marker_sha if len(marker_sha) == 40 else resolved_shas.get(marker_sha)
        if merge_sha and (merge_sha not in reverted or at > reverted[merge_sha]):
            reverted[merge_sha] = at
            if revert_shas is not None:
                revert_shas[merge_sha] = commit
    return reverted


def merge_revert_rate(merged_units, reverted_merge_times, reverted_revert_shas, now):
    """Percent of units merged in the window whose merge SHA main reverted (None when none merged), and the reverted units."""
    if reverted_merge_times is None:
        return None, None
    reverted = []
    for unit, merged_at in merged_units:
        merge_sha = unit.get("merge_sha") or unit.get("land_sha")
        reverted_at = reverted_merge_times.get(merge_sha)
        if reverted_at and merged_at <= reverted_at <= now:
            reverted.append({"unit": unit.get("id"), "merge_sha": merge_sha, "revert_sha": (reverted_revert_shas or {}).get(merge_sha)})
    return (100 * len(reverted) / len(merged_units) if merged_units else None), reverted


def _save_rows(path, now, rows):
    tmp = f"{path}.tmp"
    try:
        with open(tmp, "w") as out:
            json.dump({"at": f"{now.astimezone(timezone.utc):%Y-%m-%dT%H:%M:%SZ}", "issues": rows["issues"],
                       "prs": rows["prs"]}, out)
        os.replace(tmp, path)
    except OSError:
        pass


def _load_rows(path, now):
    """(fetch time, rows) of the last complete census when it is under 24 h old and well formed, else None."""
    try:
        with open(path) as src:
            saved = json.load(src)
        at = datetime.strptime(saved["at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        rows = {"issues": saved["issues"], "prs": saved["prs"]}
        if (all(isinstance(rows[name], list) and all(isinstance(row, dict) for row in rows[name]) for name in rows)
                and timedelta(0) <= now - at < MAX_AGE):
            return at, rows
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def last_good_rows(rows, now, path, unavailable, served):
    """Store a complete census; a refused list falls back to the stored one and is labelled with its fetch time."""
    if not path:
        return rows["issues"], rows["prs"]
    if rows["issues"] is not None and rows["prs"] is not None:
        _save_rows(path, now, rows)
        return rows["issues"], rows["prs"]
    loaded = _load_rows(path, now)
    if loaded is None:
        return rows["issues"], rows["prs"]
    at, stored = loaded
    label = f"{at:%Y-%m-%dT%H:%MZ}"
    for name in ("issues", "prs"):
        if rows[name] is None:
            rows[name] = stored[name]
            print(f"node_health: delivery input {name} unavailable: {unavailable.get(name, 'unknown')}; "
                  f"using rows from {label}", file=sys.stderr)
    if served is not None:
        served["rows_from"] = label
    return rows["issues"], rows["prs"]


def data_at(metric_id, rows_from):
    """Scorecard field dating a delivery row computed from stored GitHub rows."""
    return {"data_at": rows_from} if metric_id.startswith("delivery.") and rows_from else {}
