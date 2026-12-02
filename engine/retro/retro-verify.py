#!/usr/bin/env python3
"""Verify merged retro changes and admitted lessons against recorded sessions."""
import datetime
import glob
import json
import os
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "mac-autopilot"))
import gh_caller
import retro

WINDOW = 10
MIN_SAMPLE = WINDOW
# A change whose merged PR cannot be found after this long is surfaced every run, not silently skipped.
STALE_BOUND = datetime.timedelta(days=14)
GUARD_RULES = {
    "review.first_pass_pct": (50, 30, True),
    "efficiency.first_pass_yield_pct_7d": (65, 50, True),
    "efficiency.repair_phase_pct_7d": (30, 45, False),
    "efficiency.unmerged_waste_pct_7d": (35, 50, False),
}
GUARD_GROUPS = {
    "first_pass": ("review.first_pass_pct", "efficiency.first_pass_yield_pct_7d"),
    "repair_phase": ("efficiency.repair_phase_pct_7d",),
    "unmerged_terminal": ("efficiency.unmerged_waste_pct_7d",),
}
GUARD_ALIASES = {
    "first_pass_review_rate": "review.first_pass_pct",
    "first_pass_rate": "review.first_pass_pct",
    "first_pass_pct": "review.first_pass_pct",
    "repair_phase_token_share": "efficiency.repair_phase_pct_7d",
    "repair_phase_pct": "efficiency.repair_phase_pct_7d",
    "unmerged_terminal_token_share": "efficiency.unmerged_waste_pct_7d",
    "unmerged_waste_pct": "efficiency.unmerged_waste_pct_7d",
}


def timestamp(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=datetime.timezone.utc)
    return parsed.timestamp()


def _version_roots(root):
    roots = []
    for value in (os.environ.get("ZF_ENGINE_VERSIONS_DIR"),
                  os.environ.get("AGENT_HOME"), os.environ.get("ZF_HOME")):
        if value:
            roots.append(value if os.path.basename(value) == "engine-versions"
                         else os.path.join(value, "engine-versions"))
    roots.extend((os.path.join(root, "engine-versions"),
                  os.path.join(os.path.dirname(root), "engine-versions")))
    return list(dict.fromkeys(os.path.abspath(path) for path in roots))


def _build_info(root, version):
    if not isinstance(version, str) or not re.fullmatch(r"[A-Za-z0-9._-]{1,128}", version):
        return None
    for versions in _version_roots(root):
        path = os.path.join(versions, version, "BUILD-INFO")
        try:
            with open(path, encoding="utf-8") as info:
                return info.read()
        except OSError:
            continue
    return None


def _build_sha(info):
    if not isinstance(info, str):
        return None
    for name in ("zenoforge_sha", "engine_sha", "commit", "sha", "product_sha", "pack_sha"):
        match = re.search(rf"^{name}=([0-9a-f]{{7,64}})(?::.*)?$", info, re.MULTILINE | re.IGNORECASE)
        if match:
            return match.group(1).lower()
    return None


def _version_contains(root, version, merge_commit):
    if not isinstance(merge_commit, str) or not re.fullmatch(r"[0-9a-f]{7,64}", merge_commit, re.IGNORECASE):
        return None
    merge_commit = merge_commit.lower()
    if version == merge_commit or (isinstance(version, str) and version.lower().startswith(merge_commit)):
        return True
    info = _build_info(root, version)
    build_sha = _build_sha(info)
    if not build_sha:
        return None
    if build_sha == merge_commit or build_sha.startswith(merge_commit) or merge_commit.startswith(build_sha):
        return True
    if len(build_sha) < 40 or len(merge_commit) < 40:
        return False
    repo = (os.environ.get("ZF_ENGINE_REPO") or os.environ.get("ZF_ENGINE_DIR") or
            os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))
    try:
        result = subprocess.run(
            ["git", "-C", repo, "merge-base", "--is-ancestor", merge_commit, build_sha],
            check=False, capture_output=True, text=True, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode == 0:
        return True
    if result.returncode == 1:
        return False
    return None


def _swap_history_paths(root, out_dir=None):
    paths = []
    for versions in _version_roots(root):
        paths.append(os.path.join(versions, ".swap-history.jsonl"))
    for directory in (root, out_dir):
        if directory:
            paths.extend(os.path.join(directory, name) for name in (
                "pin-live.jsonl", "pin-history.jsonl", "engine-pin-history.jsonl", ".swap-history.jsonl"))
    return list(dict.fromkeys(paths))


def pin_live_at(root, merged_at, merge_commit, out_dir=None):
    merged_timestamp = timestamp(merged_at)
    explicit = os.environ.get("ZF_ENGINE_PIN_LIVE_AT")
    if explicit and timestamp(explicit) is not None:
        return explicit
    rows = []
    for path in _swap_history_paths(root, out_dir):
        try:
            with open(path, encoding="utf-8") as history:
                for line in history:
                    try:
                        row = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if isinstance(row, dict):
                        rows.append(row)
        except OSError:
            continue
    candidates = []
    for row in rows:
        value = row.get("pin_live_at") or row.get("swapped_at") or row.get("at")
        at = timestamp(value)
        if at is None or (merged_timestamp is not None and at < merged_timestamp):
            continue
        new_id = row.get("new_id") or row.get("engine_version") or row.get("version")
        known = _version_contains(root, new_id, merge_commit) if merge_commit else None
        row_commit = row.get("merge_commit") or row.get("commit") or row.get("sha")
        if known is True or (merge_commit and isinstance(row_commit, str)
                             and row_commit.lower().startswith(merge_commit.lower())):
            candidates.append((at, value))
    if not candidates:
        return None
    return min(candidates, key=lambda item: item[0])[1]


def _session_phase(root, key, merged_at, merge_commit, pin_at):
    ended = os.path.getmtime(os.path.join(root, "luna", key, "rc"))
    merged_timestamp = timestamp(merged_at)
    pin_timestamp = timestamp(pin_at)
    if merge_commit:
        version = retro.session_engine_version(root, key)
        if version:
            known = _version_contains(root, version, merge_commit)
            if known is True:
                if merged_timestamp is None or ended > merged_timestamp:
                    if pin_timestamp is None or ended >= pin_timestamp:
                        return "after"
                    return None
                return None
            if known is False:
                return "before" if merged_timestamp is None or ended < merged_timestamp else None
        if pin_timestamp is None:
            return "before" if merged_timestamp is None or ended < merged_timestamp else None
    if pin_timestamp is not None:
        if ended >= pin_timestamp:
            return "after"
        return "before" if merged_timestamp is None or ended < merged_timestamp else None
    if merged_timestamp is None:
        return None
    return "after" if ended > merged_timestamp else "before"


def finished_sessions(root, engine_version=None):
    sessions = []
    for directory in glob.glob(os.path.join(root, "luna", "*")):
        key = os.path.basename(directory)
        rc = os.path.join(directory, "rc")
        if key.startswith("retro-") or not os.path.isfile(rc):
            continue
        if engine_version is not None and retro.session_engine_version(root, key) != engine_version:
            continue
        sessions.append((os.path.getmtime(rc), key))
    sessions.sort()
    return sessions


def session_windows(root, merged_at, engine_version=None, merge_commit=None, pin_at=None, out_dir=None):
    if merge_commit and pin_at is None:
        pin_at = pin_live_at(root, merged_at, merge_commit, out_dir)
    sessions = finished_sessions(root, engine_version) if merge_commit is None else finished_sessions(root)
    phases = {"before": [], "after": []}
    for ended, key in sessions:
        phase = _session_phase(root, key, merged_at, merge_commit, pin_at)
        if phase:
            phases[phase].append((ended, key))
    before = [key for _, key in phases["before"]][-WINDOW:]
    after = [key for _, key in phases["after"]][:WINDOW]
    if not before and not after:
        return None
    for key in before + after:
        if not os.path.isfile(os.path.join(root, "luna", key, "events.jsonl")):
            return None
    return before, after


def count_category(root, out_dir, category, session_keys, merged_at, before):
    timestamp = datetime.datetime.fromisoformat(merged_at.replace("Z", "+00:00")).timestamp()
    wanted = set(session_keys)
    covered = set()
    events = set()
    for keys_path in glob.glob(os.path.join(out_dir, "*.keys")):
        candidates_path = os.path.splitext(keys_path)[0] + ".candidates.json"
        if not os.path.isfile(candidates_path):
            continue
        run_at = os.path.getmtime(keys_path)
        if (before and run_at >= timestamp) or (not before and run_at <= timestamp):
            continue
        with open(keys_path, encoding="utf-8") as keys_file:
            keys = {line.strip() for line in keys_file if line.strip()}
        covered.update(keys & wanted)
        if not keys & wanted:
            continue
        with open(candidates_path, encoding="utf-8") as candidates_file:
            document = json.load(candidates_file)
        # Reuse retro.py's candidate validation and event-position rule.
        kept = retro.filter_candidates(root, keys, document)["candidates"]
        events.update(
            (candidate["session_key"], candidate["event_line"])
            for candidate in kept
            if candidate["category"] == category and candidate["session_key"] in wanted
        )
    return len(events) if covered == wanted else None


def count_lesson(root, out_dir, category, matcher, session_keys, admitted_at, before):
    timestamp = datetime.datetime.fromisoformat(admitted_at.replace("Z", "+00:00")).timestamp()
    wanted = set(session_keys)
    covered = set()
    events = set()
    for keys_path in glob.glob(os.path.join(out_dir, "*.keys")):
        candidates_path = os.path.splitext(keys_path)[0] + ".candidates.json"
        if not os.path.isfile(candidates_path):
            continue
        run_at = os.path.getmtime(keys_path)
        if (before and run_at >= timestamp) or (not before and run_at <= timestamp):
            continue
        with open(keys_path, encoding="utf-8") as keys_file:
            keys = {line.strip() for line in keys_file if line.strip()}
        covered.update(keys & wanted)
        if not keys & wanted:
            continue
        with open(candidates_path, encoding="utf-8") as candidates_file:
            document = json.load(candidates_file)
        kept = retro.filter_candidates(root, keys, document)["candidates"]
        for candidate in kept:
            if candidate.get("category") != category or candidate.get("check") != matcher:
                continue
            try:
                event = json.loads(retro.event_at(root, candidate))
            except (OSError, ValueError, json.JSONDecodeError):
                continue
            if retro.event_matches(event, matcher) and candidate["session_key"] in wanted:
                events.add((candidate["session_key"], candidate["event_line"]))
    return len(events) if covered == wanted else None


def _guard_values(value):
    if isinstance(value, dict):
        for nested in ("guard_metrics", "guards", "metrics"):
            if nested in value:
                return _guard_values(value[nested])
        values = {}
        for key, item in value.items():
            canonical = GUARD_ALIASES.get(key, key)
            if canonical not in GUARD_RULES:
                continue
            if isinstance(item, dict):
                item = item.get("value")
            if isinstance(item, (int, float)) and not isinstance(item, bool):
                if canonical not in values or key == canonical:
                    values[canonical] = float(item)
        return values
    if isinstance(value, list):
        values = {}
        for item in value:
            if not isinstance(item, dict):
                continue
            key = item.get("id") or item.get("name") or item.get("metric")
            canonical = GUARD_ALIASES.get(key, key)
            number = item.get("value")
            if canonical in GUARD_RULES and isinstance(number, (int, float)) and not isinstance(number, bool):
                if canonical not in values or key == canonical:
                    values[canonical] = float(number)
        return values
    return {}


def _read_guard_file(path, key=None):
    try:
        with open(path, encoding="utf-8") as source:
            value = json.load(source)
    except (OSError, json.JSONDecodeError):
        return {}
    if key and isinstance(value, dict) and key in value:
        value = value[key]
    return _guard_values(value)


def _selected_guards(values):
    return {
        metric: values[metric]
        for group in GUARD_GROUPS.values()
        for metric in group
        if metric in values and not any(candidate in values for candidate in group[:group.index(metric)])
    }


def guard_metrics(root, out_dir, session_keys, change, side):
    for field in (f"{side}_guard_metrics", f"{side}_metrics"):
        values = _guard_values(change.get(field))
        if values:
            return _selected_guards(values)
    declared = change.get("guard_metrics")
    if isinstance(declared, dict):
        values = _guard_values(declared.get(side))
        if values:
            return _selected_guards(values)
    declared = change.get("metrics")
    if isinstance(declared, dict):
        values = _guard_values(declared.get(side))
        if values:
            return _selected_guards(values)

    rows = []
    for key in session_keys:
        session_dir = os.path.join(root, "luna", key)
        values = {}
        for name in ("guard-metrics.json", "node-health.json", "metrics.json"):
            values = _read_guard_file(os.path.join(session_dir, name))
            if values:
                break
        if values:
            rows.append(_selected_guards(values))
    if not rows:
        shared = os.environ.get("ZF_RETRO_GUARD_METRICS")
        paths = [shared, os.path.join(root, "guard-metrics.json"),
                 os.path.join(out_dir, "guard-metrics.json")]
        for path in paths:
            if not path:
                continue
            values = _read_guard_file(path)
            if values:
                rows.append(_selected_guards(values))
                break
    if not rows:
        return {}
    result = {}
    for metric in GUARD_RULES:
        numbers = [row[metric] for row in rows if metric in row]
        if numbers:
            result[metric] = sum(numbers) / len(numbers)
    return result


def guard_warning_metrics(before, after):
    warnings = []
    for group in GUARD_GROUPS.values():
        metric = next((candidate for candidate in group if candidate in after), None)
        if metric is None:
            continue
        healthy, _, higher = GUARD_RULES[metric]
        value = after[metric]
        healthy_after = value >= healthy if higher else value <= healthy
        if not healthy_after:
            warnings.append(metric)
    return warnings


def _merge_commit_from_pr_search(repo, issue, merged_at=None):
    result = gh_caller.run_gh(
        ["gh", "pr", "list", "--repo", repo, "--state", "merged",
         "--search", f'"Refs #{issue}" in:body', "--json", "mergedAt,mergeCommit",
         "--limit", "100"],
        check=False, capture_output=True, text=True,
    )
    if result.returncode:
        return None
    try:
        pulls = json.loads(result.stdout)
    except json.JSONDecodeError:
        return None
    if not isinstance(pulls, list):
        return None
    candidates = [pull for pull in pulls if isinstance(pull, dict) and pull.get("mergedAt")]
    if merged_at:
        same_time = [pull for pull in candidates if pull.get("mergedAt") == merged_at]
        if same_time:
            candidates = same_time
    if not candidates:
        return None
    latest = max(candidates, key=lambda pull: pull["mergedAt"])
    merge = latest.get("mergeCommit")
    return merge.get("oid") if isinstance(merge, dict) else latest.get("mergeCommitOid")


def merged_change(repo, issue):
    result = gh_caller.run_gh(
        ["gh", "issue", "view", str(issue), "--repo", repo,
         "--json", "closedByPullRequestsReferences"],
        check=True, capture_output=True, text=True,
    )
    document = json.loads(result.stdout)
    references = document.get("closedByPullRequestsReferences", [])
    times = [reference["mergedAt"] for reference in references if reference.get("mergedAt")]
    if times:
        latest = max((reference for reference in references if reference.get("mergedAt")),
                     key=lambda reference: reference["mergedAt"])
        merge = latest.get("mergeCommit")
        merge_commit = merge.get("oid") if isinstance(merge, dict) else latest.get("mergeCommitOid")
        if not merge_commit:
            merge_commit = _merge_commit_from_pr_search(repo, issue, latest["mergedAt"])
        return {"merged_at": latest["mergedAt"], "merge_commit": merge_commit}
    # Retro implementation PRs say "Refs #N" and do not close the issue, so they never
    # appear in closedByPullRequestsReferences.
    result = gh_caller.run_gh(
        ["gh", "api", "search/issues", "-X", "GET", "-f",
         f'q=repo:{repo} is:pr is:merged "Refs #{issue}" in:body',
         "--jq", "[.items[] | {mergedAt:.closed_at}]"],
        check=True, capture_output=True, text=True,
    )
    pulls = json.loads(result.stdout)
    times = [pull["mergedAt"] for pull in pulls if pull.get("mergedAt")]
    if not times:
        return None
    latest = max((pull for pull in pulls if pull.get("mergedAt")), key=lambda pull: pull["mergedAt"])
    merge = latest.get("mergeCommit")
    merge_commit = merge.get("oid") if isinstance(merge, dict) else latest.get("mergeCommitOid")
    if not merge_commit:
        merge_commit = _merge_commit_from_pr_search(repo, issue, latest["mergedAt"])
    return {"merged_at": latest["mergedAt"], "merge_commit": merge_commit}


def merged_at(repo, issue):
    change = merged_change(repo, issue)
    return change["merged_at"] if change else None


def warn_stale_change(change):
    filed_at = change.get("filed_at")
    if not filed_at:
        return
    try:
        filed = datetime.datetime.fromisoformat(filed_at.replace("Z", "+00:00"))
    except ValueError:
        return
    if filed.tzinfo is None:
        filed = filed.replace(tzinfo=datetime.timezone.utc)
    if datetime.datetime.now(datetime.timezone.utc) - filed > STALE_BOUND:
        print(f"retro-verify: issue #{change.get('issue')} ({change.get('category')}, "
              f"class {change.get('class')}) filed {filed_at} still has no merged PR "
              f"after {STALE_BOUND.days} days")


def issue_comment(repo, issue, body):
    fd, body_path = tempfile.mkstemp(prefix="retro-verify-", suffix=".md")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as body_file:
            body_file.write(body)
        gh_caller.run_gh(
            ["gh", "issue", "comment", str(issue), "--repo", repo, "--body-file", body_path],
            check=True,
        )
    finally:
        os.unlink(body_path)


def change_lineage_ids(change):
    ids = {value for value in (change.get("lineage_id"), change.get("class"), change.get("lesson"))
           if isinstance(value, str) and value}
    issue = change.get("issue")
    if isinstance(issue, int) and not isinstance(issue, bool) and issue > 0:
        ids.add(f"issue:{issue}")
    return ids


def descendants(state, change):
    known = change_lineage_ids(change)
    found = []
    included = {id(change)}
    updated = True
    while updated:
        updated = False
        for candidate in state["changes"]:
            if id(candidate) in included or not (set(candidate.get("derived_from", [])) & known):
                continue
            found.append(candidate)
            included.add(id(candidate))
            known.update(change_lineage_ids(candidate))
            updated = True
    return found


def file_retract_issue(engine, change, children):
    descendant_ids = [
        f"#{child['issue']} ({child.get('lineage_id') or child.get('class') or child.get('lesson')})"
        if isinstance(child.get("issue"), int)
        else str(child.get("lineage_id") or child.get("class") or child.get("lesson"))
        for child in children
    ]
    body = (
        "## Retract or rewrite\n\n"
        f"Merged retro change #{change['issue']} targeted category {change['category']} "
        f"(class {change['class']}) at {change['merged_at']}.\n\n"
        f"Descendants: {', '.join(descendant_ids) if descendant_ids else 'none recorded'}.\n\n"
        f"The same candidate rule found {change['before_count']} events in {len(change['before_sessions'])} "
        f"sessions before the merge and {change['after_count']} events in {len(change['after_sessions'])} "
        "sessions after it. The event count did not drop; retract or rewrite the change.\n"
    )
    fd, body_path = tempfile.mkstemp(prefix="retro-verify-", suffix=".md")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as body_file:
            body_file.write(body)
        env = os.environ.copy()
        env["ZF_REPO_DIR"] = os.path.abspath(os.path.join(engine, ".."))
        env["ZF_ENGINE_DIR"] = engine
        env["ZF_REPO_DIR"] = os.path.abspath(os.path.join(engine, ".."))
        subprocess.run(
            ["bash", os.path.join(engine, "pipeline-issue-upsert.sh"),
             "--lane", "product", "--class", change["class"],
             "--title", f"Retro: retract or rewrite {change['category']} change",
             "--body-file", body_path],
            check=True, env=env,
        )
    finally:
        os.unlink(body_path)


def verify_change(root, out_dir, repo, engine, state, change):
    merge_info = None
    if not change.get("merged_at"):
        merge_info = merged_change(repo, change["issue"])
        if not merge_info:
            warn_stale_change(change)
            return
        change["merged_at"] = merge_info["merged_at"]
        if isinstance(merge_info.get("merge_commit"), str):
            change["merge_commit"] = merge_info["merge_commit"]
        retro.write_verify_state(out_dir, state)
    elif not change.get("merge_commit"):
        merge_info = merged_change(repo, change["issue"])
        if merge_info and isinstance(merge_info.get("merge_commit"), str):
            change["merge_commit"] = merge_info["merge_commit"]
            retro.write_verify_state(out_dir, state)

    merge_commit = change.get("merge_commit")
    pin_at = change.get("pin_live_at")
    if not pin_at and merge_commit:
        pin_at = pin_live_at(root, change["merged_at"], merge_commit, out_dir)
        if pin_at:
            change["pin_live_at"] = pin_at
    windows = session_windows(root, change["merged_at"], merge_commit=merge_commit,
                              pin_at=pin_at, out_dir=out_dir)
    if windows is None:
        print(f"retro-verify: waiting for {WINDOW} retained sessions around issue #{change['issue']}")
        return
    before_sessions, after_sessions = windows
    pending_counts = {}
    if len(before_sessions) < MIN_SAMPLE or len(after_sessions) < MIN_SAMPLE:
        if "before_count" not in change:
            pending_counts["before_count"] = count_category(
                root, out_dir, change["category"], before_sessions,
                change["merged_at"], before=True)
        if "after_count" not in change:
            pending_counts["after_count"] = count_category(
                root, out_dir, change["category"], after_sessions,
                change["merged_at"], before=False)
        counts = [
            change.get("before_count", pending_counts.get("before_count")),
            change.get("after_count", pending_counts.get("after_count")),
        ]
        if any(value is None for value in counts) or all(value == 0 for value in counts):
            print(f"retro-verify: waiting for {WINDOW} retained sessions around issue #{change['issue']}")
            return
    if "before_count" not in change:
        count = pending_counts.get("before_count")
        if count is None:
            count = count_category(root, out_dir, change["category"], before_sessions,
                                   change["merged_at"], before=True)
        if count is None:
            print(f"retro-verify: waiting for before-window candidates for issue #{change['issue']}")
            return
        change["before_sessions"] = before_sessions
        change["before_count"] = count
        retro.write_verify_state(out_dir, state)
    if "after_count" not in change:
        count = pending_counts.get("after_count")
        if count is None:
            count = count_category(root, out_dir, change["category"], after_sessions,
                                   change["merged_at"], before=False)
        if count is None:
            print(f"retro-verify: waiting for after-window candidates for issue #{change['issue']}")
            return
        change["after_sessions"] = after_sessions
        change["after_count"] = count
        retro.write_verify_state(out_dir, state)

    before_guards = guard_metrics(root, out_dir, change["before_sessions"], change, "before")
    after_guards = guard_metrics(root, out_dir, change["after_sessions"], change, "after")
    if before_guards or after_guards:
        change["guard_metrics"] = {"before": before_guards, "after": after_guards}
    change["metrics"] = {
        "target": {"name": "candidate_events", "before": change["before_count"],
                    "after": change["after_count"]},
        "guards": {"before": before_guards, "after": after_guards},
    }
    warnings = guard_warning_metrics(before_guards, after_guards)
    short_window = (len(change["before_sessions"]) < MIN_SAMPLE or
                    len(change["after_sessions"]) < MIN_SAMPLE)
    no_events = change["before_count"] == 0 and change["after_count"] == 0
    if short_window or warnings or no_events:
        verdict = "INCONCLUSIVE"
    elif change["after_count"] < change["before_count"]:
        verdict = "IMPROVED"
    else:
        verdict = "REGRESSED"
    change["verdict"] = verdict
    if warnings:
        change["guard_warnings"] = warnings
    retro.write_verify_state(out_dir, state)
    if not change.get("reported_at"):
        body = (
            "## Retro verification\n\n"
            f"Target category: {change['category']}\n\n"
            f"Merged at: {change['merged_at']}\n\n"
            f"Before: {change['before_count']} candidate events in {len(change['before_sessions'])} sessions.\n\n"
            f"After: {change['after_count']} candidate events in {len(change['after_sessions'])} sessions.\n"
        )
        if before_guards or after_guards:
            body += "\nGuard metrics:\n"
            for metric in GUARD_RULES:
                if metric in before_guards or metric in after_guards:
                    body += (f"- {metric}: before={before_guards.get(metric, 'NO-DATA')} "
                             f"after={after_guards.get(metric, 'NO-DATA')}\n")
        if no_events and not short_window and not warnings:
            body += "\nVerdict: inconclusive (no events in either window)\n"
        else:
            body += f"\nVerdict: {verdict}\n"
        issue_comment(repo, change["issue"], body)
        change["reported_at"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        retro.write_verify_state(out_dir, state)
    if verdict == "INCONCLUSIVE" and not change.get("inconclusive_at"):
        change["inconclusive_at"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        retro.write_verify_state(out_dir, state)
    if verdict == "REGRESSED" and not change.get("retraction_filed_at"):
        file_retract_issue(engine, change, descendants(state, change))
        change["retraction_filed_at"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        retro.write_verify_state(out_dir, state)


def verify_lesson(root, out_dir, repo_dir, state, change):
    lesson = change["lesson"]
    if change.get("verdict") == "withdrawn":
        retro.withdraw_lesson_fragment(repo_dir, lesson)
        return
    if change.get("verified_at"):
        return
    admitted_at = change.get("filed_at")
    engine_version = change.get("engine_version")
    matcher = change.get("check")
    if not isinstance(admitted_at, str) or not isinstance(engine_version, str) or not isinstance(matcher, dict):
        return
    windows = session_windows(root, admitted_at)
    if windows is None:
        print(f"retro-verify: waiting for {WINDOW} retained sessions around lesson {lesson}")
        return
    before_sessions, after_sessions = windows
    if "before_count" not in change:
        count = count_lesson(root, out_dir, change["category"], matcher, before_sessions,
                             admitted_at, before=True)
        if count is None:
            print(f"retro-verify: waiting for before-window candidates for lesson {lesson}")
            return
        change["before_sessions"] = before_sessions
        change["before_count"] = count
        retro.write_verify_state(out_dir, state)
    if "after_count" not in change:
        count = count_lesson(root, out_dir, change["category"], matcher, after_sessions,
                             admitted_at, before=False)
        if count is None:
            print(f"retro-verify: waiting for after-window candidates for lesson {lesson}")
            return
        change["after_sessions"] = after_sessions
        change["after_count"] = count
        retro.write_verify_state(out_dir, state)

    verified_at = datetime.datetime.now(datetime.timezone.utc).isoformat()
    if change["after_count"] >= change["before_count"] and change["after_count"] > 0:
        paths = retro.withdraw_lesson_fragment(repo_dir, lesson)
        event = {
            "type": "lesson-withdrawn",
            "lesson": lesson,
            "category": change["category"],
            "engine_version": engine_version,
            "check": matcher,
            "before_count": change["before_count"],
            "after_count": change["after_count"],
            "before_sessions": change["before_sessions"],
            "after_sessions": change["after_sessions"],
            "removed_paths": paths,
            "recorded_at": verified_at,
        }
        state.setdefault("events", []).append(event)
        change["verdict"] = "withdrawn"
        change["withdrawn_at"] = verified_at
    else:
        change["verdict"] = "retained"
    change["verified_at"] = verified_at
    retro.write_verify_state(out_dir, state)
    if change["verdict"] == "withdrawn":
        print(f"retro-verify: lesson {lesson} withdrawn before={change['before_count']} after={change['after_count']}")


def verify(root, out_dir, repo, repo_dir=None):
    engine = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
    repo_dir = os.path.abspath(repo_dir or os.environ.get("ZF_REPO_DIR") or os.path.join(engine, ".."))
    # A bad state file fails the run loudly (main returns 1); past this point a gh or
    # read error only ends this follow-up, so the run's other results stand.
    state = retro.read_verify_state(out_dir)
    for change in state["changes"]:
        admission = change.get("admission")
        if change.get("lesson") and isinstance(admission, dict) and admission.get("status") == "passed":
            try:
                verify_lesson(root, out_dir, repo_dir, state, change)
            except (OSError, ValueError, subprocess.CalledProcessError) as exc:
                print(f"retro-verify: lesson {change.get('lesson')}: {exc}; retrying next run")
            continue
        if change.get("verifiable") is False:
            continue
        try:
            verify_change(root, out_dir, repo, engine, state, change)
        except (OSError, ValueError, subprocess.CalledProcessError) as exc:
            print(f"retro-verify: issue #{change.get('issue')}: {exc}; retrying next run")
            continue


def main(argv):
    if len(argv) != 3:
        print("usage: retro-verify.py <scratch-root> <retro-output-dir>", file=sys.stderr)
        return 2
    repo = os.environ.get("ZF_GH_REPO") or os.environ.get("ZF_REPO")
    if not repo:
        print("retro-verify.py: ZF_GH_REPO or ZF_REPO is required", file=sys.stderr)
        return 2
    try:
        verify(argv[1], argv[2], repo, os.environ.get("ZF_REPO_DIR"))
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"retro-verify.py: verification failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
