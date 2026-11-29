#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine_dir="$MAC_AUTOPILOT_ENV_ROOT/engine/mac-autopilot"
source "$engine_dir/scheduler.d/supply-cut.sh"

fail() { echo "supply-cut.test.sh: $*" >&2; exit 1; }
fixture="$test_env_root/supply-cut"
runtime="$fixture/runtime"
repo="$fixture/repo"
engine_root="$fixture/engine"
worker_args="$fixture/worker-args"
mkdir -p "$runtime" "$repo" "$engine_root/engine/bin" "$engine_root/engine/mac-autopilot" "$fixture/scratch"
printf 'ticket cutter prompt\n' > "$engine_root/engine/mac-autopilot/supply-cut.prompt.md"
cat > "$engine_root/engine/bin/worker" <<'WORKER'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$WORKER_ARGS_FILE"
head -c 6291456 /dev/zero
WORKER
chmod +x "$engine_root/engine/bin/worker"

jqf() { jq "$@"; }
say() { printf '%s\n' "$*"; }
ROOT="$repo"
A="$runtime"
ENGINE_ROOT="$engine_root"
WORKER_SCRATCH_ROOT="$fixture/scratch"
WORKER_ARGS_FILE="$worker_args"
NOW_EPOCH=2000000000
export ROOT A ENGINE_ROOT WORKER_SCRATCH_ROOT WORKER_ARGS_FILE NOW_EPOCH

jq -cn '{schema:5,created_at:2000000000,rows:""}' > "$A/intake-candidates.json"
: > "$A/supply-cut.log"
started="$(supply_cut_schedule 0 1)"
[[ "$started" == *'supply-cut: started'* ]] || fail "empty queue did not start a worker: $started"
for _ in {1..40}; do [[ -s "$worker_args" ]] && break; sleep 0.05; done
[[ -s "$worker_args" ]] || fail 'stub worker did not record its arguments'
mapfile -t args < "$worker_args"
[[ "${args[0]}" == supply-cut && "${args[1]}" == "$repo" \
  && "${args[2]}" == "$engine_root/engine/mac-autopilot/supply-cut.prompt.md" ]] \
  || fail 'worker received unexpected arguments'
for _ in {1..100}; do [[ "$(wc -c < "$A/supply-cut.log")" -eq 5242880 ]] && break; sleep 0.05; done
[[ "$(wc -c < "$A/supply-cut.log")" -eq 5242880 ]] || fail 'worker log was not capped at 5 MiB'

interval="$(supply_cut_schedule 0 1)"
[[ "$interval" == *'supply-cut: skipped (interval)'* ]] || fail "second call did not respect interval: $interval"

NOW_EPOCH=$((NOW_EPOCH + 3600))
jq -cn --arg rows $'123\tdirect-main\tReady issue\t["ready-for-agent"]\t\t' \
  --argjson created_at "$NOW_EPOCH" '{schema:5,created_at:$created_at,rows:$rows}' \
  > "$A/intake-candidates.json"
ready="$(supply_cut_schedule 0 1)"
[[ "$ready" == *'supply-cut: skipped (eligible ready issue present)'* ]] \
  || fail "eligible ready issue did not suppress supply cut: $ready"

jq -cn --argjson created_at "$NOW_EPOCH" '{schema:5,created_at:$created_at,rows:""}' \
  > "$A/intake-candidates.json"
full="$(supply_cut_schedule 1 1)"
[[ "$full" == *'supply-cut: skipped (no free slot)'* ]] || fail "full capacity started a worker: $full"
