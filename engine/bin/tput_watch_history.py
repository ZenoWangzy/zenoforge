from __future__ import annotations

import datetime
import json
import re
from collections import Counter
from pathlib import Path
from typing import Callable


MAX_HISTORY_BYTES = 64 * 1024


def number_tokens(value: str) -> list[str]:
    return re.findall(r"(?<![A-Za-z0-9])(\d{3,})(?!\d)", value)


class History:
    def __init__(self, scratch: Path):
        self.scratch = Path(scratch)
        self.bytes_read: dict[str, int] = {}
        self._cache: dict[str, list[str]] = {}
        self._paths = {
            "queue.log": self.scratch / "prs" / "queue.log",
            "merge-events.log": self.scratch / "prs" / "merge-events.log",
            "rounds.log": self.scratch / "luna" / "rounds.log",
        }

    def lines(self, name: str) -> list[str]:
        if name not in self._cache:
            path = self._paths[name]
            try:
                with path.open("rb") as stream:
                    stream.seek(0, 2)
                    size = stream.tell()
                    start = max(0, size - MAX_HISTORY_BYTES)
                    stream.seek(start)
                    raw = stream.read(MAX_HISTORY_BYTES)
            except OSError:
                raw = b""
                start = 0
            self.bytes_read[name] = len(raw)
            if start and b"\n" in raw:
                raw = raw.partition(b"\n")[2]
            elif start:
                raw = b""
            self._cache[name] = raw.decode(errors="replace").splitlines()
        return self._cache[name]

    def queue_state(self) -> tuple[str, set[str], set[str]]:
        try:
            raw = (self.scratch / "prs" / "queue.txt").read_text(errors="replace")
        except OSError:
            return "", set(), set()

        queued: set[str] = set()
        green: set[str] = set()
        for line in raw.splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith(("#", ";")):
                continue
            ids = number_tokens(stripped)
            if not ids:
                continue
            pr = ids[0]
            queued.add(pr)
            if re.search(r"\b(GREEN|READY)\b", stripped, re.IGNORECASE):
                green.add(pr)

        try:
            cache = json.loads((self.scratch / "prs" / "queue-runs.json").read_text())
        except (OSError, json.JSONDecodeError):
            cache = None
        if isinstance(cache, list):
            for run in cache:
                if not isinstance(run, dict):
                    continue
                if str(run.get("status", "")).lower() != "completed" or str(run.get("conclusion", "")).lower() != "success":
                    continue
                run_prs: set[str] = set()
                for key in ("pr", "pull_request_number"):
                    if run.get(key) is not None:
                        run_prs.update(number_tokens(str(run[key])))
                pulls = run.get("pull_requests")
                if isinstance(pulls, list):
                    for pull in pulls:
                        if isinstance(pull, dict) and pull.get("number") is not None:
                            run_prs.update(number_tokens(str(pull["number"])))
                green.update(run_prs & queued)

        if queued:
            for line in self.lines("queue.log"):
                if re.search(r"\b(GREEN|READY)\b", line, re.IGNORECASE):
                    green.update(set(number_tokens(line)) & queued)
        return raw, queued, green

    def train_outcomes(self, window_size: int) -> list[tuple[str, str]]:
        events: list[tuple[float, int, str, str]] = []
        sequence = 0
        files = ("merge-events.log", "queue.log")
        for file_index, name in enumerate(files):
            lines = self.lines(name)
            try:
                fallback_time = self._paths[name].stat().st_mtime
            except OSError:
                continue
            for line_index, line in enumerate(lines):
                match = re.search(r"\bTRAIN\s+(RED|GREEN|LANDED)\s+(b\d+(?:-[A-Za-z0-9-]+)?)\b", line, re.IGNORECASE)
                if not match and name == "queue.log":
                    match = re.search(r"\b(red|green)\s+(b\d+(?:-[A-Za-z0-9-]+)?)\b", line, re.IGNORECASE)
                if not match:
                    continue
                status, train = match.group(1).upper(), match.group(2)
                stamp = re.search(r"\[(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ?)\]", line)
                order = fallback_time
                if stamp:
                    try:
                        value = stamp.group(1).replace("Z", "+00:00")
                        order = datetime.datetime.fromisoformat(value).timestamp()
                    except ValueError:
                        pass
                sequence += 1
                events.append((order, sequence + file_index * (len(lines) + 1) + line_index, train, "RED" if status == "RED" else "GREEN"))
        latest: dict[str, tuple[float, int, str]] = {}
        for order, sequence, train, status in events:
            previous = latest.get(train)
            if previous is None or (order, sequence) >= (previous[0], previous[1]):
                latest[train] = (order, sequence, status)
        ordered = sorted(((stamp, sequence, train, status) for train, (stamp, sequence, status) in latest.items()), reverse=True)
        return [(train, status) for _, _, train, status in ordered[:window_size]]

    def worker_round_counts(self, tickets: set[str], ticket_of: Callable[[str], str | None]) -> Counter[str]:
        failed_rounds: Counter[str] = Counter()
        if not tickets:
            return failed_rounds
        for line in self.lines("rounds.log"):
            match = re.fullmatch(
                r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\s+(\S+)\s+\S+\s+rc=(-?\d+)",
                line.strip(),
            )
            if not match:
                continue
            ticket = ticket_of(match.group(1))
            if ticket in tickets and int(match.group(2)) != 0:
                failed_rounds[ticket] += 1
        return failed_rounds

    def landed_prs(self, tickets: set[str] | None = None) -> set[str]:
        landed: set[str] = set()
        for line in self.lines("merge-events.log"):
            match = re.search(r"\bTRAIN LANDED\b.*?\bprs=([^;]+)", line, re.IGNORECASE)
            if match:
                prs = set(number_tokens(match.group(1)))
                landed.update(prs if tickets is None else prs & tickets)
        return landed
