#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$engine_dir/lib.d/spend-budget.sh"

fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "$3: expected [$1], got [$2]"; }

fixture="$TMPDIR/spend-log-retention"
SPEND_DIR="$fixture/spend"
DRY_RUN=0
export ISSUE_CALL_BUDGET_THRESHOLD=1000 ISSUE_TOKEN_BUDGET_THRESHOLD=10000000
clock_now="$(command date -u -d '2026-12-03 12:00:00' +%s)"
export TZ=Pacific/Honolulu
date() {
  case "$*" in
    '+%s'|'-u +%s') printf '%s\n' "$clock_now" ;;
    '-u +%Y-%m-%d') command date -u -d "@$clock_now" +%Y-%m-%d ;;
    *) command date "$@" ;;
  esac
}

mkdir -p "$SPEND_DIR" "$fixture/expected"
printf 'expired\n' > "$SPEND_DIR/2025-12-02.log"
printf 'cutoff\trole\tmodel\t2479\t0.25\t321\tnote\textra\n' > "$SPEND_DIR/2025-12-03.log"
printf '%s\timplement\tcodex:fixture\t2479\t\t123\tmeasured\n' "$((clock_now - 60))" > "$SPEND_DIR/2026-12-03.log"
printf '%s\tadvisor-batch\tfixture\tbatch:2479,2480\t0.25\t456\tfallback\n' "$((clock_now - 13 * 3600))" > "$SPEND_DIR/2026-12-02.log"
printf '%s\timplement\tfixture\t2479\t0.25\t999\n' "$((clock_now - 25 * 3600))" >> "$SPEND_DIR/2026-12-02.log"
printf 'future\tcolumns\tstay\n' > "$SPEND_DIR/2026-12-04.log"
for name in notes.txt 2024-01-01.log.bak 2024-02-30.log 2024-00-01.log; do
  printf 'foreign\t%s\n' "$name" > "$SPEND_DIR/$name"
done
mkdir "$SPEND_DIR/2024-01-03.log"
printf 'directory payload\n' > "$SPEND_DIR/2024-01-03.log/keep"
printf 'symlink target\n' > "$fixture/symlink-target"
ln -s "$fixture/symlink-target" "$SPEND_DIR/2024-01-04.log"
mkfifo "$SPEND_DIR/2024-01-05.log"
for name in 2025-12-03.log 2026-12-02.log 2026-12-03.log 2026-12-04.log notes.txt 2024-01-01.log.bak 2024-02-30.log 2024-00-01.log; do
  cp "$SPEND_DIR/$name" "$fixture/expected/$name"
done

before="$(issue_spend_budget_status 2479)"
assert_eq $'clear\t2\t579' "$before" 'rolling budget fixture'
record_premium_spend review codex:fixture 2481 '' '' 789 'retained call'
[[ ! -e "$SPEND_DIR/2025-12-02.log" ]] || fail 'expired dated regular shard remains'
printf '%s\treview\tcodex:fixture\t2481\t\t789\tretained call\n' "$clock_now" >> "$fixture/expected/2026-12-03.log"
for name in 2025-12-03.log 2026-12-02.log 2026-12-03.log 2026-12-04.log notes.txt 2024-01-01.log.bak 2024-02-30.log 2024-00-01.log; do
  cmp "$fixture/expected/$name" "$SPEND_DIR/$name" || fail "retained contents changed: $name"
done
assert_eq 'directory payload' "$(cat "$SPEND_DIR/2024-01-03.log/keep")" 'dated directory survives'
[[ -L "$SPEND_DIR/2024-01-04.log" ]] || fail 'dated symlink was removed'
assert_eq 'symlink target' "$(cat "$fixture/symlink-target")" 'symlink target survives'
[[ -p "$SPEND_DIR/2024-01-05.log" ]] || fail 'dated FIFO was removed'
assert_eq "$before" "$(issue_spend_budget_status 2479)" 'cleanup preserves rolling calls and tokens'

printf 'ok - spend shard cutoff, retained bytes and rolling budget\n'

printf 'late expired shard\n' > "$SPEND_DIR/2025-12-02.log"
export SPEND_DIR DRY_RUN clock_now
export -f date
bash -c 'source "$1"; record_premium_spend review codex:fixture 2482 "" "" 10' _ "$engine_dir/lib.d/spend-budget.sh"
[[ -f "$SPEND_DIR/2025-12-02.log" ]] || fail 'second process swept again on the same UTC day'
assert_eq 3 "$(wc -l < "$SPEND_DIR/2026-12-03.log" | tr -d ' ')" 'same-day appends survive'
clock_now="$(command date -u -d '2026-12-04 00:00:00' +%s)"
record_premium_spend review codex:fixture 2483 '' '' 11
[[ ! -e "$SPEND_DIR/2025-12-02.log" ]] || fail 'midnight did not permit a new sweep'
[[ ! -e "$SPEND_DIR/2025-12-03.log" ]] || fail 'UTC cutoff did not advance at midnight'
printf 'next-day late expired shard\n' > "$SPEND_DIR/2025-12-02.log"
record_premium_spend review codex:fixture 2484 '' '' 12
[[ -f "$SPEND_DIR/2025-12-02.log" ]] || fail 'second write after midnight swept again'
printf 'ok - one sweep per UTC day across processes and midnight\n'

SPEND_DIR="$fixture/retry"
mkdir -p "$SPEND_DIR"
blocked_expired="$SPEND_DIR/2025-01-01.log"
printf 'expired\n' > "$blocked_expired"
rm() {
  if [[ "${blocked_expired:-}" != '' && "$*" == "-- $blocked_expired" ]]; then
    printf 'attempt\n' >> "$fixture/failed-removals"
    return 73
  fi
  command rm "$@"
}
record_premium_spend implement codex:fixture 2485 '' '' 13 'cleanup failed'
[[ -f "$blocked_expired" ]] || fail 'failure fixture did not preserve the expired shard'
assert_eq attempt "$(cat "$fixture/failed-removals")" 'cleanup failure was exercised'
assert_eq "$clock_now"$'\timplement\tcodex:fixture\t2485\t\t13\tcleanup failed' \
  "$(cat "$SPEND_DIR/2026-12-04.log")" 'cleanup failure still records the call'
blocked_expired=''
record_premium_spend implement codex:fixture 2486 '' '' 14
[[ ! -e "$SPEND_DIR/2025-01-01.log" ]] || fail 'failed cleanup was not retried'
assert_eq 2 "$(wc -l < "$SPEND_DIR/2026-12-04.log" | tr -d ' ')" 'both retry calls survive'
printf 'expired after successful retry\n' > "$SPEND_DIR/2025-01-01.log"
record_premium_spend implement codex:fixture 2487 '' '' 15
[[ -f "$SPEND_DIR/2025-01-01.log" ]] || fail 'successful retry did not suppress further sweeps'
printf 'ok - cleanup failure preserves appends and permits retry\n'

SPEND_DIR="$fixture/backdated"
mkdir -p "$SPEND_DIR"
printf 'other expired shard\n' > "$SPEND_DIR/2020-01-02.log"
backdated="$(command date -u -d '2020-01-01 12:00:00' +%s)"
record_premium_spend implement fixture 2488 0.25 "$backdated" 16 'backdated call'
[[ ! -e "$SPEND_DIR/2020-01-02.log" ]] || fail 'backdated write did not use the current UTC retention window'
assert_eq "$backdated"$'\timplement\tfixture\t2488\t0.25\t16\tbackdated call' \
  "$(cat "$SPEND_DIR/2020-01-01.log")" 'shard being written is retained even before the cutoff'
printf 'ok - backdated active shard survives cleanup\n'

SPEND_DIR="$fixture/dry-run"
DRY_RUN=1
record_premium_spend implement codex:fixture 2489 '' '' 17
[[ ! -e "$SPEND_DIR" ]] || fail 'dry-run created spend or retention state'
mkdir -p "$SPEND_DIR"
printf 'dry-run expired shard\n' > "$SPEND_DIR/2020-01-01.log"
record_premium_spend implement codex:fixture 2489 '' '' 17
assert_eq 'dry-run expired shard' "$(cat "$SPEND_DIR/2020-01-01.log")" 'dry-run does not reclaim shards'
assert_eq 1 "$(find "$SPEND_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" 'dry-run adds no rows or retention state'
printf 'ok - dry-run has no spend or retention side effects\n'

SPEND_DIR="$fixture/concurrent"
DRY_RUN=0
mkdir -p "$SPEND_DIR"
printf 'expired\n' > "$SPEND_DIR/2025-01-01.log"
record_premium_spend implement codex:fixture 2490 '' '' 18 'first parallel call' &
first_pid=$!
record_premium_spend review codex:fixture 2491 '' '' 19 'second parallel call' &
second_pid=$!
wait "$first_pid"
wait "$second_pid"
printf '%s\timplement\tcodex:fixture\t2490\t\t18\tfirst parallel call\n' "$clock_now" > "$fixture/concurrent.expected"
printf '%s\treview\tcodex:fixture\t2491\t\t19\tsecond parallel call\n' "$clock_now" >> "$fixture/concurrent.expected"
LC_ALL=C sort "$fixture/concurrent.expected" > "$fixture/concurrent.expected.sorted"
LC_ALL=C sort "$SPEND_DIR/2026-12-04.log" > "$fixture/concurrent.actual.sorted"
cmp "$fixture/concurrent.expected.sorted" "$fixture/concurrent.actual.sorted" || fail 'simultaneous appends were lost or changed'
[[ ! -e "$SPEND_DIR/2025-01-01.log" ]] || fail 'concurrent writers did not reclaim the expired shard'
printf 'ok - simultaneous current-day appends survive\n'
