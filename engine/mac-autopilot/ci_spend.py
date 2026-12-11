#!/usr/bin/env python3
"""CI runner minutes, and the share that could not change a verdict (writes ci-spend.json for node_health).

Usage: ci_spend.py [--runtime DIR] [--hours N] [--fixture FILE] [--repo OWNER/NAME] [--engine-repo OWNER/NAME]

Waste is runner time on work whose result nobody can use:
  cancelled            a job that held a runner and was then cancelled (L64: mostly our own cancellations)
  superseded_unapproved a PR run on a head that was replaced before approval and not failed
  nonproduct_postsubmit the product Postsubmit on a [skip ci] main commit: no product code changed (L65)
Completed runs never change, so their job minutes are cached (ci-spend-cache.json). Queue wait samples
reuse completed job data and refresh unfinished engine runs. --fixture reads {"runs": [...], "jobs": {id: [...]}}
instead of calling gh (tests); its optional "prs" list stands in for the PR sizes (pr-sizes.json).
"""
import argparse, importlib.util, json, os, re, subprocess
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone, timedelta
import ledger_history
import gh_caller
import ci_queue_wait
from node_health import LARGE_PR_WINDOW_DAYS, is_test_path, pct, size_window_units

PR_EVENTS = ("pull_request", "pull_request_target")
MAIN_WORKFLOW = "engine-tests"
JOB_WORKERS = 8  # bounded: a serial job fetch per run took longer than the 300 s sampler limit on a cold cache
BREAKDOWN_ROWS = 15


def ts(value):
    try:
        return datetime.strptime(str(value)[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
    except ValueError:
        return None


def gh_json(path):
    done = gh_caller.run_gh(["gh", "api", "--paginate", "--slurp", path], capture_output=True, text=True, timeout=300)
    if done.returncode != 0:
        raise RuntimeError(done.stderr.strip()[:200])
    return json.loads(done.stdout)


def _nontest_added(total_additions, total_count, nodes):
    if (type(total_additions) is not int or total_additions < 0 or type(total_count) is not int
            or total_count < 0 or not isinstance(nodes, list) or len(nodes) != total_count):
        return None
    test_additions, product_additions = 0, 0
    paths = set()
    for file in nodes:
        if (not isinstance(file, dict) or not isinstance(file.get("path"), str) or not file["path"]
                or file["path"] in paths or type(file.get("additions")) is not int or file["additions"] < 0):
            return None
        paths.add(file["path"])
        if is_test_path(file["path"]):
            test_additions += file["additions"]
        else:
            product_additions += file["additions"]
    return product_additions if test_additions + product_additions == total_additions else None


def _file_page(files, total_count=None):
    if not isinstance(files, dict):
        return None
    count, nodes = files.get("totalCount"), files.get("nodes")
    page = files.get("pageInfo")
    if (type(count) is not int or count < 0 or (total_count is not None and count != total_count)
            or not isinstance(nodes, list) or len(nodes) > 100 or not isinstance(page, dict)
            or type(page.get("hasNextPage")) is not bool):
        return None
    if page["hasNextPage"] and (not isinstance(page.get("endCursor"), str) or not page["endCursor"] or not nodes):
        return None
    return count, nodes, page


def _paged_pr_file_nodes(client, initial_pages):
    states, pending = {}, {}
    for number, files in initial_pages.items():
        page = _file_page(files)
        if page is None:
            states[number] = None
            continue
        count, nodes, page_info = page
        states[number] = {"count": count, "nodes": nodes, "cursors": set()}
        if page_info["hasNextPage"]:
            cursor = page_info["endCursor"]
            states[number]["cursors"].add(cursor)
            pending[number] = cursor
        elif len(nodes) != count:
            states[number] = None
    while pending:
        fields = " ".join(
            f'p{number}:pullRequest(number:{number}) {{ files(first:100,after:{json.dumps(cursor)})'
            "{ totalCount nodes { path additions } pageInfo { hasNextPage endCursor } } }"
            for number, cursor in pending.items())
        try:
            response = client.github(fields)
        except (OSError, ValueError, subprocess.TimeoutExpired):
            for number in pending:
                states[number] = None
            break
        next_pending = {}
        for number in pending:
            state = states[number]
            pr = response.get(f"p{number}")
            page = _file_page(pr.get("files") if isinstance(pr, dict) else None, state["count"])
            if page is None:
                states[number] = None
                continue
            count, nodes, page_info = page
            state["nodes"].extend(nodes)
            if len(state["nodes"]) > count:
                states[number] = None
            elif page_info["hasNextPage"]:
                cursor = page_info["endCursor"]
                if cursor in state["cursors"]:
                    states[number] = None
                else:
                    state["cursors"].add(cursor)
                    next_pending[number] = cursor
            elif len(state["nodes"]) != count:
                states[number] = None
        pending = next_pending
    return {number: state["nodes"] if state is not None else None for number, state in states.items()}


def fetch_job_minutes(runs, base):
    """Fetch each run's job minutes and queue timestamps with bounded concurrency."""
    def one(r):
        key = str(r["id"])
        jobs = [j for page in gh_json(f"{base}/actions/runs/{key}/jobs?filter=all&per_page=100") for j in page.get("jobs", [])]
        return key, {"created": r["created"], "jobs": job_minutes(jobs), "queue_waits": ci_queue_wait.extract(jobs)}
    with ThreadPoolExecutor(max_workers=JOB_WORKERS) as pool:
        futures = [pool.submit(one, r) for r in runs]
        try:
            return [f.result() for f in futures]
        except Exception:
            for f in futures:
                f.cancel()
            raise


def breakdown(runs, minutes):
    """(conclusion, branch, workflow) -> job minutes, largest first."""
    by = {}
    for r in runs:
        for conclusion, m in minutes.get(str(r["id"]), []):
            key = (conclusion or "none", r["branch"], r["name"])
            by[key] = by.get(key, 0.0) + m
    return sorted(by.items(), key=lambda kv: -kv[1])


def gh_pr_sizes(units, now, previous, repo):
    """Fetch the window's ledger PRs in batches; completed PR sizes are reusable."""
    selected = list(size_window_units(units, now - timedelta(days=LARGE_PR_WINDOW_DAYS), now))
    ids = {str(u["pr"]) for u in selected if str(u.get("pr", "")).isdigit()}
    lines = {k: v for k, v in (previous.get("lines") or {}).items() if k in ids}
    states = {k: v for k, v in (previous.get("states") or {}).items() if k in ids}
    nontest_added = ({k: v for k, v in (previous.get("nontest_added") or {}).items()
                      if k in ids and type(v) is int}
                     if previous.get("nontest_added_version") == 2 else {})
    # Open PRs can grow; unknown states include the old 500-entry cache. Closed
    # PRs are refreshed if active, and old cache entries need one non-test count.
    active = {str(u["pr"]) for u in selected if u.get("stage") not in ("closed", "merged", "landed", "done")}
    needed = sorted((n for n in ids if n not in lines or states.get(n) not in ("MERGED", "CLOSED")
                     or n in active or n not in nontest_added), key=int)
    spec = importlib.util.spec_from_file_location("open_pr_snapshot", os.path.join(os.path.dirname(__file__), "..", "open-pr-snapshot.py"))
    snapshot = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(snapshot)
    client = snapshot.Snapshot(repo or os.environ.get("ZF_REPO", ""))
    for start in range(0, len(needed), 25):
        batch = needed[start:start + 25]
        fields = " ".join(
            f"p{n}:pullRequest(number:{n}) {{ additions deletions state files(first:100)"
            "{ totalCount nodes { path additions } pageInfo { hasNextPage endCursor } } }" for n in batch)
        try:
            response = client.github(fields)
        except (OSError, ValueError, subprocess.TimeoutExpired):
            response = {}
        prs = {}
        for n in batch:
            pr = response.get(f"p{n}") or {}
            if type(pr.get("additions")) is int and type(pr.get("deletions")) is int and pr.get("state") in ("OPEN", "CLOSED", "MERGED"):
                lines[n] = pr["additions"] + pr["deletions"]
                states[n] = pr["state"]
                prs[n] = pr
            else:
                # Missing or failed data must not masquerade as a complete sample.
                if n in active or states.get(n) not in ("MERGED", "CLOSED") or n not in lines:
                    lines.pop(n, None)
                    states.pop(n, None)
                    nontest_added.pop(n, None)
        file_nodes = _paged_pr_file_nodes(client, {n: pr.get("files") for n, pr in prs.items()})
        for n, pr in prs.items():
            files = pr.get("files")
            count = files.get("totalCount") if isinstance(files, dict) else None
            value = _nontest_added(pr["additions"], count, file_nodes.get(n))
            if value is None:
                nontest_added.pop(n, None)
            else:
                nontest_added[n] = value
    return {"lines": lines, "states": states, "nontest_added": nontest_added,
            "nontest_added_version": 2}


def job_minutes(jobs):
    """[[conclusion, minutes]] for jobs that actually held a runner."""
    out = []
    for j in jobs:
        start, end = ts(j.get("started_at")), ts(j.get("completed_at"))
        if start and end and j.get("runner_name"):
            out.append([j.get("conclusion") or "", max(0.0, (end - start).total_seconds() / 60)])
    return out


def pr_wall_stats(runs):
    values = []
    for run in runs:
        if run["status"] != "completed" or run["event"] not in PR_EVENTS:
            continue
        start, end = ts(run.get("started")), ts(run.get("updated"))
        if start and end:
            values.append(max(0.0, (end - start).total_seconds() / 60))
    return len(values), round(pct(values, .5), 1) if values else None, round(pct(values, .9), 1) if values else None


def approved_heads(units):
    # why 2026-11-18: 36.6% waste was 682 of 719 min superseded_unapproved; those heads were approval-carried merge shas, never 40-char results.
    heads = set()
    for u in units:
        if u.get("approved_sha"):
            heads.add(u["approved_sha"])
        for h in u.get("history") or []:
            result = str(h.get("result", ""))
            if h.get("stage") in ("review-approve", "supervisor-approve", "merged") and len(result) == 40:
                heads.add(result)
            elif h.get("stage") == "approval-carried":
                carried = re.match(r"clean main merge ([0-9a-f]{40})", result)
                if carried:
                    heads.add(carried.group(1))
    return heads


def classify(runs, minutes, approved):
    """runs: newest first. minutes: run id -> [[conclusion, min]] for completed runs only."""
    newest = {}
    for r in runs:
        newest.setdefault(r["branch"], r["head"])
    total = 0.0
    pr_total_seconds, pr_failed_cancelled_seconds = 0, 0
    by = {"cancelled": 0.0, "superseded_unapproved": 0.0, "nonproduct_postsubmit": 0.0}
    for r in runs:
        rows = minutes.get(str(r["id"]))
        if rows is None:
            continue
        run_min = sum(m for _, m in rows)
        total += run_min
        cancelled = sum(m for c, m in rows if c == "cancelled")
        if r["event"] in PR_EVENTS:
            for conclusion, job_min in rows:
                seconds = round(job_min * 60)
                pr_total_seconds += seconds
                if conclusion in ("failure", "cancelled"):
                    pr_failed_cancelled_seconds += seconds
        if r["event"] == "workflow_dispatch" and r["branch"] == "main" and r["name"] == "CI" and r["skip_ci"]:
            by["nonproduct_postsubmit"] += run_min
        elif (r["event"] in PR_EVENTS and r["head"] != newest.get(r["branch"]) and r["head"] not in approved
              and not any(c == "failure" for c, _ in rows)):
            by["superseded_unapproved"] += run_min
        else:
            by["cancelled"] += cancelled
    waste = sum(by.values())
    return {"total_min": round(total), "waste_min": round(waste),
            "waste_pct": round(100 * waste / total, 1) if total else None,
            "pr_failed_cancelled_pct": 100 * pr_failed_cancelled_seconds / pr_total_seconds if pr_total_seconds else None,
            "by_reason": {k: round(v) for k, v in by.items()}}


def main_verdicts(runs, minutes, now):
    pushes = sorted((r for r in runs if r["name"] == MAIN_WORKFLOW and r["event"] == "push" and r["branch"] == "main"),
                    key=lambda r: r["created"])
    replaced = cancelled = 0
    for r in pushes:
        if r["conclusion"] == "cancelled":
            if minutes.get(str(r["id"])) == []:
                replaced += 1
            else:
                cancelled += 1
    finished = [(ts(r["created"]), ts(r["updated"]), r["conclusion"]) for r in pushes
                if r["conclusion"] in ("success", "failure") and ts(r["created"]) and ts(r["updated"])]
    cover = []
    for r in pushes:
        created = ts(r["created"])
        end = next((e for c, e, _ in finished if created and c >= created), None)
        if end:
            cover.append(max(0.0, (end - created).total_seconds() / 60))
    red, start = [], None
    for _, end, conclusion in sorted(finished, key=lambda f: f[1]):
        if conclusion == "failure" and start is None:
            start = end
        elif conclusion == "success" and start is not None:
            red.append((end - start).total_seconds() / 60)
            start = None
    cover.sort()
    return {"replaced_while_queued": replaced, "cancelled": cancelled, "covered_merges": len(cover),
            "merge_to_cover_median_min": round(cover[len(cover) // 2]) if cover else None,
            "merge_to_cover_max_min": round(cover[-1]) if cover else None,
            "red_episodes": len(red), "red_longest_min": round(max(red)) if red else None,
            "red_open_min": round((now - start).total_seconds() / 60) if start else None}


def run_rows(raw):
    return sorted(({"id": r["id"], "name": r.get("name") or "", "event": r.get("event") or "",
                    "branch": r.get("head_branch") or "", "head": r.get("head_sha") or "",
                    "created": r.get("created_at") or "", "started": r.get("run_started_at") or "", "updated": r.get("updated_at") or "",
                    "status": r.get("status"), "conclusion": r.get("conclusion"),
                    "attempt": r.get("run_attempt") if type(r.get("run_attempt")) is int and r["run_attempt"] > 0 else 1,
                    "prs": sorted({p["number"] for p in r.get("pull_requests", [])
                                   if isinstance(p, dict) and type(p.get("number")) is int and p["number"] > 0})
                    if isinstance(r.get("pull_requests"), list) else [],
                    "skip_ci": ((r.get("head_commit") or {}).get("message") or "").startswith("[skip ci]")}
                   for r in raw), key=lambda r: r["created"], reverse=True)


def write_pr_startup_failure_alerts(runtime, runs, now):
    failures = [r for r in runs if r["event"] in PR_EVENTS and r["conclusion"] == "startup_failure"]
    if not failures:
        return
    path = os.path.join(runtime, "alerts", "node-health.md")
    try:
        seen = open(path, errors="ignore").read()
    except OSError:
        seen = ""
    lines = []
    for run in failures:
        key = f"run={run['id']} attempt={run['attempt']}"
        if f"PR-WORKFLOW-STARTUP-FAILURE reader=ci_spend.py {key} " in seen:
            continue
        prs = ",".join(str(number) for number in run["prs"]) or "unknown"
        workflow = run["name"].replace("\n", " ") or "unknown"
        head = run["head"] if re.fullmatch(r"[0-9a-f]{40}", run["head"]) else "unknown"
        lines.append(f"[{now:%Y-%m-%dT%H:%M:%SZ}] PR-WORKFLOW-STARTUP-FAILURE reader=ci_spend.py {key} "
                     f"event={run['event']} workflow={workflow} PRs={prs} head={head}\n")
    if lines:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a") as stream:
            stream.writelines(lines)


def main():
    here = os.path.dirname(os.path.realpath(__file__))
    ap = argparse.ArgumentParser()
    ap.add_argument("--runtime", default=os.environ.get("MAC_AUTOPILOT_RUNTIME_DIR") or (
        os.path.join(here.split("/autopi-versions/", 1)[0], "autopi") if "/autopi-versions/" in here else here))
    ap.add_argument("--hours", type=float, default=5)
    ap.add_argument("--fixture")
    ap.add_argument("--now")
    ap.add_argument("--repo", help="OWNER/NAME; default: the repo of the current directory")
    ap.add_argument("--engine-repo", help="OWNER/NAME whose engine-tests push runs on main are measured; default: not measured")
    args = ap.parse_args()
    for repo in (args.repo, args.engine_repo):
        if repo and not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
            ap.error("--repo and --engine-repo must be OWNER/NAME")
    # gh api has no -R, so the repo goes into the path; the default keeps gh's {owner}/{repo} from cwd.
    base = f"repos/{args.repo}" if args.repo else "repos/{owner}/{repo}"
    a = args.runtime
    now = ts(args.now) if args.now else datetime.now(timezone.utc)
    since = now - timedelta(hours=args.hours)
    fixture = json.load(open(args.fixture)) if args.fixture else None
    cache_path = os.path.join(a, "ci-spend-cache.json")
    try:
        cache = json.load(open(cache_path))
    except (OSError, ValueError):
        cache = {}

    if fixture:
        raw, engine_raw = fixture["runs"], fixture.get("engine_runs")
    else:
        pages = gh_json(f"{base}/actions/runs?per_page=100&created=>={since:%Y-%m-%dT%H:%M:%SZ}")
        raw = [r for page in pages for r in page.get("workflow_runs", [])]
        engine_raw = None
        if args.engine_repo:
            pages = gh_json(f"repos/{args.engine_repo}/actions/workflows/engine-tests.yml/runs"
                            f"?per_page=100&created=>={since:%Y-%m-%dT%H:%M:%SZ}")
            engine_raw = [r for page in pages for r in page.get("workflow_runs", [])]
    runs = run_rows(raw)
    engine_runs = run_rows(engine_raw or [])
    write_pr_startup_failure_alerts(a, runs, now)
    queue_path = os.path.join(a, "ci-queue-wait-cache.json")
    try:
        queue_cache = json.load(open(queue_path))
    except (OSError, ValueError):
        queue_cache = {}
    observed = {}
    for repo_runs, repo_base, engine in ((runs, base, False), (engine_runs, f"repos/{args.engine_repo}", True)):
        todo = [r for r in repo_runs if (engine and r["status"] != "completed") or
                (r["status"] == "completed" and (str(r["id"]) not in cache or
                 (engine and str(r["id"]) not in queue_cache)))]
        needed = [r for r in todo if str(r["id"]) not in observed]
        if fixture:
            fetched = {}
            for r in needed:
                key = str(r["id"])
                jobs = fixture["jobs"].get(key, [])
                fetched[key] = {"created": r["created"], "jobs": job_minutes(jobs), "queue_waits": ci_queue_wait.extract(jobs)}
        else:
            fetched = dict(fetch_job_minutes(needed, repo_base))
        observed.update(fetched)
        observed_at = now if args.now else datetime.now(timezone.utc)
        for r in todo:
            key, entry = str(r["id"]), observed[str(r["id"])]
            if r["status"] == "completed":
                cache[key] = {"created": entry["created"], "jobs": entry["jobs"]}
            if engine:
                queue_cache[key] = {"created": entry["created"], "queue_waits": entry["queue_waits"],
                                    "observed_at": f"{observed_at:%Y-%m-%dT%H:%M:%SZ}",
                                    "queue_engine": True, "queue_event": r["event"], "queue_branch": r["branch"]}
    keep = now - timedelta(hours=max(24, args.hours))
    cache = {k: v for k, v in cache.items() if (ts(v.get("created")) or now) >= keep}
    queue_cache = {k: v for k, v in queue_cache.items() if (ts(v.get("created")) or now) >= keep or
                   any((start := ts(j.get("started_at"))) and start >= keep for j in v.get("queue_waits", []))}

    units = ledger_history.load_units(a)
    minutes = {k: v["jobs"] for k, v in cache.items()}
    doc = classify(runs, minutes, approved_heads(units))
    wall_count, wall_p50, wall_p90 = pr_wall_stats(runs)
    doc.update({"pr_wall_p50_min": wall_p50 if wall_count >= 5 else None,
                "pr_wall_p90_min": wall_p90 if wall_count >= 5 else None})
    if engine_raw is not None:
        doc["main_push"] = main_verdicts(engine_runs, minutes, now)
        doc["queue_wait"] = ci_queue_wait.summarize(queue_cache, now)
    doc.update({"sampled_at": f"{now:%Y-%m-%dT%H:%M:%SZ}", "window_hours": args.hours, "runs": len(runs)})
    outputs = [(cache_path, cache), (queue_path, queue_cache), (os.path.join(a, "ci-spend.json"), doc)]
    # PR sizes for node_health's rework-by-size table (bigger PRs need more repair rounds).
    size_path = os.path.join(a, "pr-sizes.json")
    if fixture:
        prs = fixture.get("prs")
        if prs is not None:
            sizes = {"lines": {}, "nontest_added": {}, "nontest_added_version": 2}
            for p in prs:
                number = str(p["number"])
                additions, deletions = p.get("additions"), p.get("deletions")
                if type(additions) is int and type(deletions) is int:
                    sizes["lines"][number] = additions + deletions
                files = p.get("files")
                if isinstance(files, list):
                    value = _nontest_added(additions, len(files), files)
                    if value is not None:
                        sizes["nontest_added"][number] = value
        else:
            sizes = None
    else:
        try:
            previous = json.load(open(size_path))
        except (OSError, ValueError):
            previous = {}
        sizes = gh_pr_sizes(units, now, previous, args.repo)
    if sizes is not None:
        outputs.append((size_path, {"sampled_at": doc["sampled_at"], **sizes}))
    for path, value in outputs:
        with open(path + ".tmp", "w") as out:
            json.dump(value, out)
        os.replace(path + ".tmp", path)
    print(f"ci spend {doc['sampled_at']} window={args.hours:g}h total={doc['total_min']}min "
          f"waste={doc['waste_min']}min ({doc['waste_pct']}%) {doc['by_reason']}")
    print(f"  pr_wall_p50_min={wall_p50} pr_wall_p90_min={wall_p90} samples={wall_count}")
    if "main_push" in doc:
        print(f"  main push {doc['main_push']}")
    rows = breakdown(runs, minutes)
    for (conclusion, branch, name), m in rows[:BREAKDOWN_ROWS]:
        print(f"  {conclusion} {branch} {name} {round(m)}min")
    if len(rows) > BREAKDOWN_ROWS:
        print(f"  ... {len(rows) - BREAKDOWN_ROWS} more rows")


if __name__ == "__main__":
    main()
