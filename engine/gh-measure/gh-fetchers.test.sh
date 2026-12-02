#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
t="$(mktemp -d)"
cat > "$t/calls.tsv" <<'EOF'
2026-11-28T09:00:00Z	dispatch.scope	dispatch.sh	api	repos/o/r/issues/N	0	5	other	miss	100
2026-11-28T09:01:00Z	dispatch.scope	dispatch.sh	api	repos/o/r/issues/N	0	5	other	miss	200
2026-11-28T09:02:00Z	dispatch.scope	dispatch.sh	api	repos/o/r/pulls/N	0	5	other	miss	50
2026-11-28T09:03:00Z	dispatch.scope	dispatch.sh	api	repos/o/r/issues/N	0	5	other	hit	100
2026-11-28T09:04:00Z	worker.scope	worker.sh	git fetch	main	0	5	other	miss	300	fetch
2026-11-27T09:00:00Z	dispatch.scope	dispatch.sh	api	repos/o/r/issues/N	0	5	other	miss	999
EOF
actual="$(python3 "$dir/summary.py" "$t/calls.tsv" --fetchers --day 2026-11-28)"
expected=$'fetcher\tscope\tcaller\trequests\tdownload_bytes\tunique_paths\trepeated_paths\trepeated_requests\trepeated_bytes\ttop_repeated_path\ndispatch.scope/dispatch.sh\tdispatch.scope\tdispatch.sh\t4\t350\t2\t1\t2\t200\trepos/o/r/issues/N\nworker.scope/worker.sh\tworker.scope\tworker.sh\t1\t300\t1\t0\t0\t0\t-'
if [[ "$actual" != "$expected" ]]; then
  printf 'expected:\n%s\nactual:\n%s\n' "$expected" "$actual" >&2
  exit 1
fi
echo 'gh-fetchers.test.sh: PASS'
