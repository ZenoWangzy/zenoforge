#!/usr/bin/env python3
"""Summarize gh-measure rows: where the pipeline's GitHub calls come from, how often they fail, how long they take.
Usage: summary.py <calls.tsv> [top]; combine <calls.tsv>.1 with <calls.tsv> first for a day that spans a rotation.
"""
import os
import sys
from collections import defaultdict
from datetime import datetime

MIN_RECENT_CALLS = 5  # Avoid treating a small sample as a call-site spike.


def p50(values):
    values = sorted(values)
    return values[len(values) // 2] if values else 0


def call_site(unit, command, argument):
    header, separator, _ = argument.partition(": ")
    return unit, command, header if separator else argument


def is_failure(row):
    # gh exits nonzero for conditional HTTP 304 responses; those are cache hits.
    site = call_site(row[2], row[3], row[4])
    return str(row[5]) != "0" and (len(row) < 8 or row[7] not in ("304", "capacity")) and site[2].lower() != "if-none-match"


def is_network_failure(row):
    if str(row[5]) == "143":
        return True
    if str(row[5]) == "0" or len(row) < 8:
        return False
    return row[7] in {"connection", "dns", "timeout", "tls"}


def service_rows(path, unit, offset, identity=None):
    try:
        with open(path, encoding="utf-8", errors="replace") as calls:
            current = os.fstat(calls.fileno())
            if identity and (identity != (current.st_dev, current.st_ino)):
                return None
            if offset < 0 or offset > current.st_size:
                offset = 0
            calls.seek(offset)
            rows = []
            for line in calls:
                row = line.rstrip("\n").split("\t")
                if len(row) < 7 or row[1] != unit or not row[5].lstrip("-").isdigit():
                    continue
                try:
                    at = datetime.fromisoformat(row[0].replace("Z", "+00:00")).timestamp()
                except ValueError:
                    continue
                rows.append((at, row))
            return rows
    except OSError:
        return None


def service_failures(path, unit, file_snapshot):
    if not unit or unit == "?":
        return ""
    try:
        device, inode, offset = (int(value) for value in file_snapshot.split(":"))
    except ValueError:
        return ""
    identity = (device, inode)
    recent = service_rows(path, unit, offset, identity)
    if recent is None:
        rotated = service_rows(path + ".1", unit, offset, identity)
        current = service_rows(path, unit, 0)
        recent = (rotated or []) + (current or [])
    recent.sort(key=lambda item: item[0])
    streak = []
    for _, row in recent:
        if is_network_failure(row):
            streak.append(row)
        else:
            streak.clear()
    if len(streak) < MIN_RECENT_CALLS:
        return ""
    first = streak[0][0]
    last = streak[-1]
    error_class = "timeout" if str(last[5]) == "143" else last[7] if len(last) > 7 and last[7] else "other"
    count = len(streak)
    return f"{count}/{count} gh calls failed since {first}, last error {error_class}"


def spikes(path, now=None):
    """Call sites with >=50% failures in the last hour whose prior 24 h failure rate was below 5%."""
    now = now or datetime.now().astimezone().timestamp()
    recent, prior = defaultdict(lambda: [0, 0]), defaultdict(lambda: [0, 0])
    for line in open(path, encoding="utf-8", errors="replace"):
        f = line.rstrip("\n").split("\t")
        if len(f) < 7 or not f[5].lstrip("-").isdigit():
            continue
        try:
            age = now - datetime.fromisoformat(f[0].replace("Z", "+00:00")).timestamp()
        except ValueError:
            continue
        if not 0 <= age < 25 * 3600:
            continue
        bucket = recent if age < 3600 else prior
        site = call_site(f[2], f[3], f[4])
        bucket[site][0] += 1
        # gh's exit code cannot distinguish a valid conditional 304 from an API failure.
        if is_failure(f):
            bucket[site][1] += 1
    for site, (calls, bad) in sorted(recent.items()):
        p_calls, p_bad = prior[site]
        if calls >= MIN_RECENT_CALLS and 2 * bad >= calls and (p_calls == 0 or 20 * p_bad < p_calls):
            print(" ".join(x for x in site if x), f"{100 * bad // calls}%", sep="\t")
    return 0


def main(path, top=25):
    rows = []
    for line in open(path, encoding="utf-8", errors="replace"):
        f = line.rstrip("\n").split("\t")
        if len(f) >= 7 and f[5].lstrip("-").isdigit() and f[6].lstrip("-").isdigit():
            rows.append((f[0], f[1], f[2], f[3], f[4], int(f[5]), int(f[6]), f[7] if len(f) > 7 else ""))
    if not rows:
        print("no rows")
        return 1
    first, last = (datetime.fromisoformat(r.replace("Z", "+00:00")) for r in (rows[0][0], rows[-1][0]))
    hours = max((last - first).total_seconds() / 3600, 1 / 60)
    fails = sum(1 for r in rows if is_failure(r))
    print(f"{len(rows)} gh calls over {hours:.1f} h = {len(rows) / hours:.0f}/h; "
          f"failed {fails} ({100 * fails / len(rows):.1f}%); gh wall time {sum(r[6] for r in rows) / 3600000:.2f} h")
    for title, key in (("by unit", lambda r: r[1]), ("by call site", lambda r: call_site(r[2], r[3], r[4]))):
        groups = defaultdict(list)
        for r in rows:
            groups[key(r)].append(r)
        print(f"\n{title}: calls/h  fail%  p50ms  total_min  key")
        for k, g in sorted(groups.items(), key=lambda kv: -len(kv[1]))[:top]:
            bad = sum(1 for r in g if is_failure(r))
            label = k if isinstance(k, str) else " ".join(x for x in k if x)
            print(f"  {len(g) / hours:8.1f}  {100 * bad / len(g):5.1f}  {p50([r[6] for r in g]):5d}  "
                  f"{sum(r[6] for r in g) / 60000:9.1f}  {label}")
    return 0


def fetchers(path, day, top=5):
    groups = defaultdict(lambda: {
        "requests": 0,
        "download_bytes": 0,
        "paths": defaultdict(lambda: [0, 0]),
        "repeated_requests": 0,
        "repeated_bytes": 0,
    })
    for line in open(path, encoding="utf-8", errors="replace"):
        f = line.rstrip("\n").split("\t")
        if len(f) < 10 or f[0][:10] != day or not f[9].isdigit():
            continue
        scope, caller = f[1] or "?", f[2] or "?"
        remote = f[11] if len(f) > 11 and f[10] == "fetch" and f[11] else "-"
        endpoint = f[4] or f[3] or "?"
        downloaded = 0 if f[8] == "hit" else int(f[9])
        group = groups[(scope, caller, remote)]
        group["requests"] += 1
        group["download_bytes"] += downloaded
        path_stats = group["paths"][endpoint]
        if path_stats[0]:
            group["repeated_requests"] += 1
            group["repeated_bytes"] += downloaded
        path_stats[0] += 1
        path_stats[1] += downloaded
    print("fetcher\tscope\tcaller\tremote\trequests\tdownload_bytes\tunique_paths\trepeated_paths\trepeated_requests\trepeated_bytes\ttop_repeated_path")
    for (scope, caller, remote), group in sorted(
        groups.items(), key=lambda item: (-item[1]["download_bytes"], item[0])
    )[:top]:
        repeated = [(path, stats) for path, stats in group["paths"].items() if stats[0] > 1]
        repeated.sort(key=lambda item: (-item[1][1], -item[1][0], item[0]))
        top_path = repeated[0][0] if repeated else "-"
        print("\t".join([
            f"{scope}/{caller}", scope, caller, remote, str(group["requests"]),
            str(group["download_bytes"]), str(len(group["paths"])), str(len(repeated)),
            str(group["repeated_requests"]), str(group["repeated_bytes"]), top_path,
        ]))
    return 0


def bytes_by_endpoint(path, day):
    endpoints = defaultdict(lambda: [0, 0, 0])
    for line in open(path, encoding="utf-8", errors="replace"):
        f = line.rstrip("\n").split("\t")
        if len(f) < 10 or f[0][:10] != day or not f[9].isdigit() or not f[4]:
            continue
        totals = endpoints[f[4]]
        totals[0] += 1
        totals[2 if f[8] == "hit" else 1] += int(f[9])
    print("endpoint\tcalls\tmiss_bytes\thit_bytes")
    for endpoint, (calls, miss_bytes, hit_bytes) in sorted(
        endpoints.items(), key=lambda item: (-item[1][1], item[0])
    ):
        print(f"{endpoint}\t{calls}\t{miss_bytes}\t{hit_bytes}")
    return 0


if __name__ == "__main__":
    if sys.argv[1] == "service-failures":
        if len(sys.argv) != 5:
            raise SystemExit("usage: summary.py service-failures <calls.tsv> <unit> <device:inode:size>")
        summary = service_failures(sys.argv[2], sys.argv[3], sys.argv[4])
        if summary:
            print(summary)
        sys.exit(0)
    if "--fetchers" in sys.argv:
        if len(sys.argv) != 5 or sys.argv[2:4] != ["--fetchers", "--day"]:
            raise SystemExit("usage: summary.py <calls.tsv> --fetchers --day YYYY-MM-DD")
        sys.exit(fetchers(sys.argv[1], sys.argv[4]))
    if "--bytes-by-endpoint" in sys.argv:
        if len(sys.argv) != 5 or sys.argv[2:4] != ["--bytes-by-endpoint", "--day"]:
            raise SystemExit("usage: summary.py <calls.tsv> --bytes-by-endpoint --day YYYY-MM-DD")
        sys.exit(bytes_by_endpoint(sys.argv[1], sys.argv[4]))
    if sys.argv[1] == "spikes":
        sys.exit(spikes(sys.argv[2], float(sys.argv[3]) if len(sys.argv) > 3 else None))
    sys.exit(main(sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 25))
