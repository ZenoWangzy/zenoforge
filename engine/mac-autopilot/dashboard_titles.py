"""Dashboard card titles: cards whose task is only an id get the issue or PR title (gen_dashboard fill_titles)."""
import json, os, re


def read_cache(path):
    try:
        with open(path) as stream:
            return json.load(stream)
    except (OSError, ValueError):
        return None


def known_titles(units, stages, repo):
    known = {(repo, u.get("issue")): u.get("title") for u in units if u.get("issue")}
    for stage in stages:
        known.update({(repo, i.get("number")): i.get("title") for i in stage.get("items") or [] if i.get("number")})
    return known


def fill_titles(rows, known, cache_path, run, default_repo):
    idish = lambda t: not t or re.fullmatch(r"[\w.-]+", t) is not None
    cache = read_cache(cache_path)
    cache = cache if isinstance(cache, dict) else {}
    titles = {**cache, **{f"{repo.casefold()}#{number}": title for (repo, number), title in known.items() if repo and number and title}}
    need = {(r.get("repo") or default_repo, r["issue"]) for r in rows if r.get("issue") and idish(r.get("task")) and (r.get("repo") or default_repo)}
    changed = False
    for repo_name in sorted({repo for repo, _ in need}):
        owner, sep, name = repo_name.partition("/")
        if not sep or not owner or not name: continue
        miss = sorted(n for repo, n in need if repo == repo_name and f"{repo.casefold()}#{n}" not in titles)[:30]
        if not miss: continue
        raw = None
        try:
            query = ("query($owner:String!,$name:String!){repository(owner:$owner,name:$name){" +
                     "".join(f"r{n}:issueOrPullRequest(number:{int(n)}){{... on Issue{{title}} ... on PullRequest{{title}}}} " for n in miss) + "}}")
            raw = run(["gh", "api", "graphql", "-F", f"owner={owner}", "-F", f"name={name}", "-f", "query=" + query], 30)
        except Exception as error:
            raw = getattr(error, "stdout", None)
        try:
            response = json.loads(raw) if raw is not None else {}
        except (TypeError, ValueError):
            response = {}
        result = ((response.get("data") or {}).get("repository") or {}) if isinstance(response, dict) else {}
        if isinstance(result, dict):
            for n in miss:
                alias = f"r{n}"
                if alias not in result: continue
                item = result.get(alias)
                title = item.get("title") if isinstance(item, dict) else None
                key = f"{repo_name.casefold()}#{n}"
                titles[key] = cache[key] = title
                changed = True
    if changed:
        try:
            with open(cache_path + ".tmp", "w", encoding="utf-8") as out: json.dump(cache, out, ensure_ascii=False)
            os.replace(cache_path + ".tmp", cache_path)
        except OSError:
            pass
    for r in rows:
        repo = r.get("repo") or default_repo
        if not r.get("issue") or not repo: continue
        t = titles.get(f"{repo.casefold()}#{r['issue']}")
        if t and idish(r.get("task")): r["task"] = t[:60]
