# Per-file size baselines

Each fragment contains one line: the maximum line count, a tab, and the repository-relative source path. Name the fragment after that path, with `.txt` appended. For example, the baseline for `engine/example.sh` belongs in `tools/size-baseline.d/engine/example.sh.txt`.

A fragment takes precedence over an entry for the same source in `tools/size-baseline.txt`. Use a separate fragment when deliberately changing a baseline so unrelated changes do not edit the same file.
