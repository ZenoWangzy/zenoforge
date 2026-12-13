#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPT="$SCRIPT_DIR/worktree-lifecycle.sh"
ROOT="$test_env_root/worktree-cleanup-manifest"
REPO="$ROOT/repo"
NIGHT="$ROOT/night"
MANIFEST="$NIGHT/worktree-cleanup-manifest.txt"
mkdir -p "$ROOT" "$NIGHT"
git init -q -b main "$REPO"

run_lifecycle() {
  AGENT_HOME="$ROOT/home/.zenoforge" \
  ZF_NIGHT_DIR="$NIGHT" \
  ZF_WORKTREE_ROOT="$ROOT/wt" \
  ZF_WORKTREE_CLEANUP_MANIFEST="$MANIFEST" \
  ZF_WORKTREE_CLEANUP_MANIFEST_MAX_LINES="${ZF_WORKTREE_CLEANUP_MANIFEST_MAX_LINES:-}" \
  ZF_GH_REPO=test/repo \
    bash "$SCRIPT" "$@"
}

fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }

local_i=0
printf 'time_utc\taction\tname\thead_sha\tdetail\n' > "$MANIFEST"
for local_i in 1 2 3 4; do
  printf '2026-12-12T00:00:00Z\tlegacy\trecord-%s\t%040d\t\n' "$local_i" "$local_i" >> "$MANIFEST"
done

ZF_WORKTREE_CLEANUP_MANIFEST_MAX_LINES=3 run_lifecycle record "$REPO" current record-5 "$(printf '%040d' 5)"
[ "$(wc -l < "$MANIFEST")" -eq 4 ] || fail "manifest did not retain header plus three records"
[ "$(head -n 1 "$MANIFEST")" = $'time_utc\taction\tname\thead_sha\tdetail' ] \
  || fail "manifest header changed during rotation"
printf 'record-3\nrecord-4\nrecord-5\n' | diff -u - <(tail -n 3 "$MANIFEST" | cut -f 3) \
  || fail "manifest did not retain the newest records in order"
[ "$(cat "$MANIFEST.count")" = 5 ] || fail "manifest counter did not include legacy rows and the new record"

ZF_WORKTREE_CLEANUP_MANIFEST_MAX_LINES=5 run_lifecycle record "$REPO" current record-6 "$(printf '%040d' 6)"
[ "$(grep -c '^time_utc' "$MANIFEST")" -eq 1 ] || fail "manifest duplicated its header after the cap increased"
[ "$(wc -l < "$MANIFEST")" -eq 5 ] || fail "manifest lost rows after the cap increased"
[ "$(cat "$MANIFEST.count")" = 6 ] || fail "manifest counter changed after the cap increased"

old_size="$(wc -c < "$MANIFEST")"
printf -v interrupted_record '2026-12-12T00:00:01Z\tcurrent\trecord-7\t%040d\t' 7
record_size="$(printf '%s\n' "$interrupted_record" | wc -c)"
record_size="${record_size//[[:space:]]/}"
printf '%s %s 7\n' "$old_size" "$record_size" > "$MANIFEST.pending"
printf '%s\n' "$interrupted_record" >> "$MANIFEST"
ZF_WORKTREE_CLEANUP_MANIFEST_MAX_LINES=3 run_lifecycle record "$REPO" current record-8 "$(printf '%040d' 8)"
[ "$(cat "$MANIFEST.count")" = 8 ] || fail "manifest counter missed a completed interrupted append"
printf 'record-6\nrecord-7\nrecord-8\n' | diff -u - <(tail -n 3 "$MANIFEST" | cut -f 3) \
  || fail "recovery did not retain the interrupted append"

pids=()
for local_i in 9 10 11 12 13 14 15 16; do
  ZF_WORKTREE_CLEANUP_MANIFEST_MAX_LINES=3 run_lifecycle record "$REPO" current "record-$local_i" "$(printf '%040d' "$local_i")" &
  pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid" || fail "concurrent manifest writer failed: $pid"; done
[ "$(wc -l < "$MANIFEST")" -eq 4 ] || fail "concurrent writes exceeded the manifest limit"
[ "$(cat "$MANIFEST.count")" = 16 ] || fail "concurrent manifest writes were lost from the cumulative count"
[ "$(tail -n 3 "$MANIFEST" | cut -f 3 | sort -u | wc -l)" -eq 3 ] \
  || fail "concurrent manifest writes lost a retained record"

printf 'ok - cleanup manifest keeps a bounded tail and cumulative count\n'
