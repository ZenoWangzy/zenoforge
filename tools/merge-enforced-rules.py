#!/usr/bin/env python3
import re
import subprocess
import sys


def row_anchor(line):
    if line.endswith(b"\r\n"):
        content = line[:-2]
    elif line.endswith(b"\n"):
        content = line[:-1]
    else:
        content = line
    match = re.match(rb'^\|\s*<a name="(rule-[a-z0-9-]+)"></a>', content)
    return match.group(1) if match else None


def main():
    if len(sys.argv) != 4:
        print("usage: merge-enforced-rules.py BASE OURS THEIRS", file=sys.stderr)
        return 2

    base_path, ours_path, theirs_path = sys.argv[1:]
    merged = subprocess.run(
        ["git", "merge-file", "--union", ours_path, base_path, theirs_path],
        check=False,
    )
    if merged.returncode > 1:
        return merged.returncode

    with open(base_path, "rb") as stream:
        base_lines = stream.readlines()
    with open(ours_path, "rb") as stream:
        merged_lines = stream.readlines()

    base_rows = {}
    for line in base_lines:
        anchor = row_anchor(line)
        if anchor is not None:
            if anchor in base_rows:
                print(f"merge-enforced-rules: duplicate base anchor {anchor.decode()}", file=sys.stderr)
                return 1
            base_rows[anchor] = line

    merged_rows = {}
    for line in merged_lines:
        anchor = row_anchor(line)
        if anchor is not None:
            merged_rows.setdefault(anchor, []).append(line)

    replaced_anchors = {
        anchor
        for anchor, rows in merged_rows.items()
        if len(rows) > 1
        and anchor in base_rows
        and any(row != base_rows[anchor] for row in rows)
    }

    result = []
    for line in merged_lines:
        anchor = row_anchor(line)
        if anchor in replaced_anchors and base_rows[anchor] == line:
            continue
        result.append(line)
    with open(ours_path, "wb") as stream:
        stream.writelines(result)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
