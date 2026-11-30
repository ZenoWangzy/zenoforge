#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/intake-index"
mkdir -p "$fixture/cache"
export ZF_PRODUCTION_DEPLOYMENT_CACHE_DIR="$fixture/cache"
UNITS="$fixture/units.json"
LOG="$fixture/log"
STAMP=index-test
printf '%s\n' '{"units":[{"id":"first","issue":1,"stage":"implement-pending","history":[]}]}' > "$UNITS"
units_history_doc() { cat "$UNITS"; }
jqf() { command jq "$@"; }
stat() { printf 'call\n' >> "$fixture/stat-calls"; command stat "$@"; }
source "$here/intake.sh"
source "$here/intake-index.sh"
ix_sig='' ix_ok=0
declare -A ix_issue=() ix_branch=() ix_pr=() ix_ref=()
declare -a ix_id=() ix_stage=() ix_prn=() ix_ep=() ix_prnum=() ix_iany=()
: > "$fixture/stat-calls"
for ((i=0; i<30; i++)); do
  intake_unit_for_row 1 ''
  [[ "$existing_id" == first ]] || { echo 'FAIL: initial lookup changed' >&2; exit 1; }
done
(( $(wc -l < "$fixture/stat-calls") <= 1 )) || { echo 'FAIL: unchanged intake view started stat per row' >&2; exit 1; }
printf '%s\n' '{"units":[{"id":"second","issue":1,"stage":"implement-pending","history":[]}]}' > "$fixture/new"
mv "$fixture/new" "$UNITS"
intake_unit_for_row 1 ''
[[ "$existing_id" == second ]] || { echo 'FAIL: ledger change did not invalidate the index' >&2; exit 1; }
jq '.units[0].id="third"' "$UNITS.view" > "$fixture/new"
mv "$fixture/new" "$UNITS.view"
intake_unit_for_row 1 ''
[[ "$existing_id" == third ]] || { echo 'FAIL: replaced view did not invalidate the index' >&2; exit 1; }
[[ -z "${INTAKE_INDEX_FD:-}" ]] || exec {INTAKE_INDEX_FD}<&-
printf 'PASS: intake index reuses a stable view and reloads changed data\n'
