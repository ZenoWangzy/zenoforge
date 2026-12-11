import glob, json, os, re, time

STAMP = re.compile(r"^\[?(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)\]?\s+(.*)$")
MERGED_LANE_LINE = re.compile(r"^#?(\d+)\s+MERGED\b")
LANE_PASS_LINE = re.compile(r"^pass lane=(\d+)(?:/(\d+))?\s+(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z):\s*(.*)$")
ISSUE = re.compile(r"\bissue\s*#?(\d+)\b|(?<![\w])#(\d+)\b", re.I)
ACTIONS = (
    ("skipped", re.compile(r"\bskip(?:ped)?\b", re.I)),
    ("dispatched", re.compile(r"\bdispatch(?:ed|ing)?\b", re.I)),
    ("claimed", re.compile(r"\bclaim(?:ed)?\b", re.I)),
    ("deferred", re.compile(r"\bdefer(?:red)?\b", re.I)),
    ("held", re.compile(r"\bheld\b", re.I)),
    ("rejected", re.compile(r"\breject(?:ed)?\b", re.I)),
)


def _issue(key, run_dir, luna_root):
    match = re.search(r"(?:^|[-_])(?:issue[-_])?(\d{3,6})(?=$|[-_])", key, re.I)
    if match:
        return int(match.group(1))
    for path in (os.path.join(run_dir, "brief.md"), os.path.join(luna_root, "briefs", f"{key}.md"), os.path.join(luna_root, key, key, "brief.md")):
        try:
            with open(path, encoding="utf-8", errors="replace") as source:
                match = ISSUE.search(source.read(8192))
            if match:
                return int(match.group(1) or match.group(2))
        except OSError:
            pass
    return None


def _pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except PermissionError:
        return True
    except (OSError, ValueError):
        return False


def _rc(path):
    try:
        with open(path, encoding="utf-8") as source:
            value = source.readline().strip()
        return int(value) if re.fullmatch(r"-?\d+", value) else None
    except OSError:
        return None


def read_pause_marker(path):
    try:
        with open(path, encoding="utf-8") as source:
            raw = source.read(8192).strip()
    except FileNotFoundError:
        return None
    except OSError:
        return {"error": "unreadable"}
    try:
        value = json.loads(raw) if raw else {}
    except ValueError:
        value = {}
    if not isinstance(value, dict):
        value = {}
    return {"since": value.get("timestamp"), "reason": value.get("reason") or (raw[:240] if raw else None)}


def read_pause_states(target_pause_file, factory_pause_file, now=None):
    now = time.time() if now is None else float(now)
    fetched_at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
    target_pause = read_pause_marker(target_pause_file)
    factory_pause = read_pause_marker(factory_pause_file)
    def status(value):
        return {"paused": None if value and value.get("error") else value is not None,
                "since": (value or {}).get("since"), "reason": (value or {}).get("reason"), "fetched_at": fetched_at}
    return {
        "fetched_at": fetched_at,
        "target_line": status(target_pause),
        "zenoforge_factory": status(factory_pause),
    }


def engine_live_pin(agent_home):
    target = os.path.realpath(os.path.join(agent_home, "engine-live"))
    match = re.search(r"(?:^|/)engine-versions/([0-9a-f]{7,40})(?:-[0-9a-f]{7,40}(?:-[0-9a-f]{7,40}){2})?/engine/?$", target)
    if match:
        return match.group(1)
    version = os.path.basename(os.path.dirname(target))
    return version if re.fullmatch(r"[0-9a-f]{7,40}", version) else None


def read_luna_workers(agent_home, now=None, pid_alive=None, limit=40):
    now = time.time() if now is None else float(now)
    alive = pid_alive or _pid_alive
    root = os.path.join(agent_home, "scratch", "luna")
    rows = []
    for run_dir in sorted(glob.glob(os.path.join(root, "*"))):
        key = os.path.basename(run_dir)
        if not os.path.isdir(run_dir) or not re.fullmatch(r"[\w.-]{1,160}", key):
            continue
        rc_path = os.path.join(run_dir, "rc")
        try:
            if os.path.getsize(rc_path) > 0:
                continue
        except OSError:
            pass
        pid_path = None
        for filename in ("wrapper.pid", "codex.pid"):
            candidate = os.path.join(run_dir, filename)
            try:
                with open(candidate, encoding="utf-8") as source:
                    pid = source.readline().strip()
                if pid.isdigit() and alive(pid):
                    pid_path = candidate
                    break
            except OSError:
                pass
        if pid_path is None:
            continue
        try:
            started = os.path.getmtime(pid_path)
        except OSError:
            continue
        try:
            with open(os.path.join(run_dir, "cwd"), encoding="utf-8") as source:
                workdir = source.readline().strip()
        except OSError:
            workdir = ""
        rows.append({
            "key": key,
            "workdir": workdir or None,
            "issue": _issue(key, run_dir, root),
            "age_s": max(0, int(now - started)),
            "started_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(started)),
            "state": "gate-wait" if os.path.exists(os.path.join(run_dir, "gate-wait")) else "running",
            "rc": _rc(rc_path),
        })
    rows = sorted(rows, key=lambda row: (row["age_s"], row["key"]), reverse=True)
    return rows if limit is None else rows[:max(0, int(limit))]


def read_dispatch_decisions(agent_home, limit=8):
    path = os.path.join(agent_home, "zenoforge-dispatch.log")
    try:
        with open(path, "rb") as source:
            source.seek(0, 2)
            size = source.tell()
            source.seek(max(0, size - 131072))
            lines = source.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return []
    rows = []
    for line in lines:
        match = STAMP.match(line.strip())
        if not match:
            continue
        at, detail = match.groups()
        issue_match = ISSUE.search(detail)
        issue = int(issue_match.group(1) or issue_match.group(2)) if issue_match else None
        decision = next((name for name, pattern in ACTIONS if pattern.search(detail)), "recorded")
        if issue is None and decision == "recorded":
            continue
        rows.append({"at": at, "issue": issue, "decision": decision})
    return rows[-max(0, int(limit)):]


def _reverse_lines(source):
    source.seek(0, os.SEEK_END)
    remaining = source.tell()
    pending = b""
    while remaining:
        width = min(65536, remaining)
        remaining -= width
        source.seek(remaining)
        rows = (source.read(width) + pending).split(b"\n")
        pending = rows.pop(0) if remaining else b""
        for row in reversed(rows):
            if row:
                yield row.decode("utf-8", "replace")
    if pending:
        yield pending.decode("utf-8", "replace")


def merge_lane_merges_today(factory_home, today, date_of):
    return merge_lane_state(factory_home, today, date_of)["merged_today"]


def merge_lane_state(factory_home, today, date_of):
    merged = set()
    lanes = {}
    path = os.path.join(factory_home, "scratch", "rl-merge-lane.log")
    try:
        with open(path, "rb") as source:
            for line in _reverse_lines(source):
                line = line.strip()
                pass_match = LANE_PASS_LINE.match(line)
                if pass_match and pass_match.group(1) not in lanes:
                    lanes[pass_match.group(1)] = {
                        "lane": int(pass_match.group(1)),
                        "total": int(pass_match.group(2)) if pass_match.group(2) else None,
                        "at": pass_match.group(3),
                        "detail": pass_match.group(4)[:320],
                    }
                stamp = STAMP.match(line)
                if stamp and date_of(stamp.group(1)) == today:
                    match = MERGED_LANE_LINE.match(stamp.group(2))
                    if match and int(match.group(1)) > 0:
                        merged.add(int(match.group(1)))
    except OSError:
        return {"lanes": [], "merged_today": []}
    return {
        "lanes": [lanes[key] for key in sorted(lanes, key=int)],
        "merged_today": sorted(merged),
    }


def read_live(factory_home, now, today, date_of, pid_alive=None):
    merge_lane = merge_lane_state(factory_home, today, date_of)
    return {
        "fetched_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
        "luna_workers": read_luna_workers(factory_home, now, pid_alive),
        "dispatch_decisions": read_dispatch_decisions(factory_home),
        "merge_lane_today": merge_lane["merged_today"],
        "merge_lane_stations": merge_lane["lanes"],
    }
