"""Dashboard card titles: cards whose task is only an id get the issue or PR title (gen_dashboard fill_titles)."""
import json, os, re


def read_cache(path):
    try:
        with open(path) as stream:
            return json.load(stream)
    except (OSError, ValueError):
        return None


def fill_titles(rows, known, cache_path, run):
    """Cards whose task is only an id (opt-i4727, 4631) get the issue / PR title: ledger and stage-tile titles first, then a
    persistent cache, then one batched GraphQL call per repo for the numbers still missing (titles never change, so cached forever)."""
    idish = lambda t: not t or re.fullmatch(r"[\w.-]+", t) is not None
    raw_cache = read_cache(cache_path)
    cache = {}
    if isinstance(raw_cache, dict):
        cache = {repo.casefold(): {str(number): title for number, title in issues.items() if title}
                 for repo, issues in raw_cache.items() if isinstance(repo, str) and isinstance(issues, dict)}
    titles = {(repo, number): title for repo, issues in cache.items() for number, title in issues.items()}
    titles.update({(repo.casefold(), str(number)): title for (repo, number), title in known.items() if repo and title})
    need = {}
    for row in rows:
        repo_name = str(row.get("repo") or "")
        repo = repo_name.casefold()
        number = str(row.get("issue") or "")
        if repo.count("/") == 1 and number.isdecimal() and idish(row.get("task")):
            need.setdefault(repo, (repo_name, set()))[1].add(number)
    cache_changed = False
    for repo in sorted(need):
        repo_name, numbers = need[repo]
        miss = sorted(number for number in numbers if (repo, number) not in titles)[:30]
        if not miss:
            continue
        owner, name = repo_name.split("/", 1)
        try:
            query = ("query($owner:String!,$name:String!){repository(owner:$owner,name:$name){" +
                     "".join(f"r{number}:issueOrPullRequest(number:{int(number)}){{... on Issue{{title}} ... on PullRequest{{title}}}} " for number in miss) + "}}")
            result = ((json.loads(run(["gh", "api", "graphql", "-F", f"owner={owner}", "-F", f"name={name}", "-f", "query=" + query], 30)) or {}).get("data") or {}).get("repository") or {}
            for number in miss:
                title = (result.get(f"r{number}") or {}).get("title")
                if title:
                    titles[(repo, number)] = title
                    cache.setdefault(repo, {})[number] = title
                    cache_changed = True
        except Exception:
            pass
    if cache_changed:
        try:
            with open(cache_path + ".tmp", "w", encoding="utf-8") as out: json.dump(cache, out, ensure_ascii=False)
            os.replace(cache_path + ".tmp", cache_path)
        except Exception:
            pass
    for r in rows:
        if not r.get("issue"): continue  # a card with no issue has no title to look up (str(None) would match "None")
        t = titles.get((str(r.get("repo") or "").casefold(), str(r.get("issue"))))
        if t and idish(r.get("task")): r["task"] = t[:60]
