#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
python3 -I - "$script_dir" <<'PY'
import json, os, sys, tempfile
from datetime import datetime, timezone
sys.path.insert(0, sys.argv[1])
import dashboard_repos as D

primary = "synthetic-owner/primary-repo"
other = "example-maintainer/other-repo"
factory = "example/factory-repo"
workers = [
    {"key": "zen-worker", "repo": primary},
    {"key": "other-worker", "repo": other},
    {"key": "zen-waiter", "repo": primary, "waiting": True, "waiter_ahead": "other-waiter"},
]
front = {
    "search_counts": {"issues_open": 21, "stages": {"ready-for-agent": 8}, "prs_open": 4, "prs_merged_24h": 3},
    "github": {"stale": False, "fetched_at": "2026-11-27T17:59:00Z"},
}
factory_live = {"fetched_at": "2026-11-27T17:59:30Z", "luna_workers": [{"key": "luna-2718", "started_at": "2026-11-27T17:58:00Z"}], "dispatch_decisions": [], "merge_lane_today": []}
loaded = []

def load_counts(repo):
    loaded.append(repo)
    return {}, {"issues_open": 55, "stages": {"ready-for-agent": 12}, "prs_open": 7, "prs_merged_24h": 1}, {"stale": False, "fetched_at": "2026-11-27T17:40:00Z", "freshness_window_s": 300}

now = datetime(2026, 11, 27, 18, 0, tzinfo=timezone.utc).timestamp()
sections = D.sections(f"{primary},{other},{factory}", primary, other, workers, front, load_counts, factory_live, now, factory_repo=factory)
assert [section["repo"] for section in sections] == [other, primary, factory], sections
assert sections[0]["counts"] == {"issues_open": 55, "ready_for_agent": 12, "prs_open": 7, "prs_merged_24h": 1}, sections
assert sections[1]["counts"] == {"issues_open": 21, "ready_for_agent": 8, "prs_open": 4, "prs_merged_24h": 3}, sections
assert sections[1]["fetched_at"] == "2026-11-27T17:59:00Z", sections
assert sections[1]["stale"] is False, sections
assert sections[1]["factory_live"] is None, sections
assert sections[2]["factory_live"] == factory_live, sections
assert all(section["dora"]["configured"] is False for section in sections), sections
assert sections[0]["fetched_at"] == "2026-11-27T17:40:00Z", sections
assert sections[0]["stale"] is True, sections
assert sections[0]["factory_live"] is None, sections
assert [worker["key"] for worker in sections[1]["workers"]] == ["zen-worker"], sections
assert [worker["key"] for worker in sections[1]["waiters"]] == ["zen-waiter"], sections
assert [worker["key"] for worker in sections[0]["workers"]] == ["other-worker"], sections
assert loaded == [other, factory], loaded

cache_now = 1_800_000_000
fresh_repo = "example/fresh-repo"
expired_repo = "example/expired-repo"
updated_repo = "example/updated-repo"
fresh_entry = {"fetched_epoch": cache_now - 60, "stages": ["fresh"]}
expired_entry = {"fetched_epoch": cache_now - 86_401, "stages": ["expired"]}
primary_entry = {"fetched_epoch": cache_now - 60, "stages": ["primary"]}
updated_entry = {"fetched_epoch": cache_now, "stages": ["updated"], "search_counts": {"issues_open": 1}}

def read_json(path):
    try:
        with open(path, encoding="utf-8") as stream:
            return json.load(stream)
    except (OSError, ValueError):
        return {}

with tempfile.TemporaryDirectory() as directory:
    cache_path = os.path.join(directory, "dashboard-cache.json")
    with open(cache_path, "w", encoding="utf-8") as stream:
        json.dump({"github": primary_entry}, stream)
    with open(cache_path + ".repos", "w", encoding="utf-8") as stream:
        json.dump({"github_by_repo": {fresh_repo: fresh_entry, expired_repo: expired_entry}}, stream)

    D.cache_store(cache_path, updated_repo, primary, cache_now, updated_entry["stages"],
                 updated_entry["search_counts"], read_json)

    stored_repos = read_json(cache_path + ".repos")["github_by_repo"]
    assert stored_repos[fresh_repo] == fresh_entry, stored_repos
    assert expired_repo not in stored_repos, stored_repos
    assert D.cache_get(cache_path, fresh_repo, primary, cache_now, 300, read_json) == (fresh_entry, 60), stored_repos
    assert D.cache_get(cache_path, updated_repo, primary, cache_now, 300, read_json) == (updated_entry, 0), stored_repos
    assert D.cache_get(cache_path, expired_repo, primary, cache_now, 2 * 86_400, read_json) == (None, None), stored_repos
    assert read_json(cache_path) == {"github": primary_entry}
    assert D.cache_get(cache_path, primary, primary, cache_now, 300, read_json) == (primary_entry, 60)

print("dashboard_repos.test.sh: PASS")
PY
node --input-type=module - "$script_dir/../focused-test-paths.mjs" <<'JS'
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';

const { RELATED_TESTS, focusedTestPaths } = await import(pathToFileURL(process.argv[2]));
const repos = ['engine/mac-autopilot/dashboard-front.test.sh', 'engine/mac-autopilot/dashboard_repos.test.sh'];
assert.deepEqual(RELATED_TESTS.get('engine/mac-autopilot/dashboard_repos.py'), repos);
assert.deepEqual(focusedTestPaths(['engine/mac-autopilot/dashboard_repos.py'], new Set(repos)), repos);
assert.deepEqual(RELATED_TESTS.get('engine/mac-autopilot/repo_identity.py'), ['engine/mac-autopilot/live_workers.test.sh']);
console.log('dashboard_repos.test.sh: focused-test map PASS');
JS
