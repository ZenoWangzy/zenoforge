#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp="$test_env_root/canary"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT

fail() { echo "engine-canary.test.sh: $*" >&2; exit 1; }

make_swap() { # fixture name old id new id
  local name="$1" old_id="$2" new_id="$3"
  CF_OLD_ID="$old_id"
  CF_NEW_ID="$new_id"
  CF_ROOT="$tmp/$name"
  CF_TARGET="$CF_ROOT/target"
  CF_AGENT="$CF_ROOT/agent"
  CF_SUP="$CF_AGENT/supervisor"
  CF_RUNTIME="$CF_SUP/autopi"
  CF_LOADAVG="$CF_ROOT/proc/loadavg"
  CF_MEMORY_PRESSURE="$CF_ROOT/proc/pressure/memory"
  mkdir -p "$CF_TARGET" "$CF_RUNTIME" "$CF_ROOT/proc/pressure" \
    "$CF_AGENT/engine-versions/$old_id/engine/mac-autopilot" \
    "$CF_AGENT/engine-versions/$new_id/engine/mac-autopilot"
  cat > "$CF_AGENT/engine-versions/$old_id/engine/lib.sh" <<'LIB'
supervisor_inbox_append_once() { printf '%s\n' "$2" >> "$AGENT_HOME/supervisor-inbox"; }
LIB
  cat > "$CF_AGENT/engine-versions/$old_id/engine/engine-sync.sh" <<'CHECK'
#!/usr/bin/env bash
[[ "$#" == 2 && "$1" == --check && -d "$2" ]]
CHECK
  chmod +x "$CF_AGENT/engine-versions/$old_id/engine/engine-sync.sh"
  ln -s "$CF_AGENT/engine-versions/$new_id/engine" "$CF_AGENT/engine-live"
  ln -s "$CF_AGENT/engine-versions/$new_id/engine/mac-autopilot" "$CF_SUP/autopi-live"
  printf '{"engine":{"canary_ticks":2}}\n' > "$CF_RUNTIME/config.json"
  : > "$CF_RUNTIME/scheduler.log"
  : > "$CF_RUNTIME/loop.out"
  write_load 5.00 0.00
}

canary() {
  AGENT_HOME="$CF_AGENT" ZF_REPO_DIR="$CF_TARGET" MAC_AUTOPILOT_ROOT="$CF_TARGET" \
    MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" MAC_AUTOPILOT_RUNTIME_DIR="$CF_RUNTIME" \
    ZF_CANARY_PROC_LOADAVG="$CF_LOADAVG" ZF_CANARY_PROC_MEMORY_PRESSURE="$CF_MEMORY_PRESSURE" \
    ZF_CANARY_CPU_COUNT=12 ZF_CANARY_LOAD_HOLD=12 ZF_CANARY_CHRONIC_HOURS=6 \
    bash "$here/engine-canary.sh" "$@"
}

record_swap() {
  canary record-swap "$CF_OLD_ID" "$CF_NEW_ID" \
    "$CF_AGENT/engine-versions/$CF_OLD_ID/engine" "$CF_AGENT/engine-versions/$CF_NEW_ID/engine" \
    "$CF_AGENT/engine-versions/$CF_OLD_ID/engine/mac-autopilot" "$CF_AGENT/engine-versions/$CF_NEW_ID/engine/mac-autopilot"
}

seed_old_baseline() {
  local history="$CF_AGENT/engine-versions/.canary-ticks.jsonl" stamp
  stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '{"engine_id":"%s","completed_at":"%s","signatures":["OLD-BASELINE-A"]}\n' "$CF_OLD_ID" "$stamp" >> "$history"
  printf '{"engine_id":"%s","completed_at":"%s","signatures":["OLD-BASELINE-B"]}\n' "$CF_OLD_ID" "$stamp" >> "$history"
}

write_load() { # load5 psi-full-avg60
  printf '0.00 %s 0.00 1/100 12345\n' "$1" > "$CF_LOADAVG"
  printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=%s avg300=0.00 total=0\n' "$2" \
    > "$CF_MEMORY_PRESSURE"
}

tick() { # optional signature
  local now
  canary tick-begin
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [[ -n "${1:-}" ]]; then
    printf '[%s] %s\n' "$now" "$1" >> "$CF_RUNTIME/scheduler.log"
  fi
  printf '[%s] tick done units=0\n' "$now" >> "$CF_RUNTIME/scheduler.log"
  canary tick-complete
}

live_engine() { readlink -e "$CF_AGENT/engine-live"; }

make_swap missing-runtime old new
mv "$CF_RUNTIME/config.json" "$CF_RUNTIME/config.saved"
mkfifo "$CF_ROOT/stdin"
exec {canary_input}<>"$CF_ROOT/stdin"
printf '%s\n' 'caller input' >&"$canary_input"
timeout 10s env AGENT_HOME="$CF_AGENT" ZF_REPO_DIR="$CF_TARGET" MAC_AUTOPILOT_ROOT="$CF_TARGET" \
  MAC_AUTOPILOT_SUPERVISOR_DIR="$CF_SUP" MAC_AUTOPILOT_RUNTIME_DIR="$CF_RUNTIME" \
  bash "$here/engine-canary.sh" record-swap old new old-engine new-engine old-autopi new-autopi <&"$canary_input" \
  || fail 'missing runtime config blocked on caller stdin'
[[ "$(jq -r '.canary_ticks' "$CF_AGENT/engine-versions/.swap-record.json")" == 2 ]] || fail 'missing runtime config did not use default ticks'
IFS= read -r -t 1 retained_input <&"$canary_input" || fail 'canary consumed caller stdin'
[[ "$retained_input" == 'caller input' ]] || fail 'canary changed caller stdin'
exec {canary_input}>&-

make_swap high-load old new
seed_old_baseline
record_swap
write_load 30.00 0.00
tick 'REFILL-TIMEOUT refill tick killed after 300s'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/new/engine" ]] || fail 'high-load timeout rolled back the swap'
[[ "$(jq -r '.status' "$CF_AGENT/engine-versions/.swap-record.json")" == held-host-load ]] || fail 'high-load timeout was not held'
[[ "$(jq -r '.hold_evidence[-1].load5 == 30' "$CF_AGENT/engine-versions/.swap-record.json")" == true ]] || fail 'hold did not record load5'
[[ "$(jq -r '.hold_evidence[-1].cpus' "$CF_AGENT/engine-versions/.swap-record.json")" == 12 ]] || fail 'hold did not record CPU count'
grep -Fq 'CANARY-HOLD host load 30.00/12 on REFILL-TIMEOUT' "$CF_RUNTIME/scheduler.log" || fail 'host hold scheduler line missing'

# Full memory pressure at the threshold also holds a timeout when CPU load is low.
make_swap high-memory-pressure old new
seed_old_baseline
record_swap
write_load 5.00 10.00
tick 'REFILL-TIMEOUT refill tick killed after 300s'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/new/engine" ]] || fail 'memory pressure timeout rolled back the swap'
[[ "$(jq -r '.status' "$CF_AGENT/engine-versions/.swap-record.json")" == held-host-load ]] || fail 'memory pressure timeout was not held'

# The same novel timeout at load 5 remains an immediate rollback.
make_swap low-load old new
seed_old_baseline
record_swap
tick 'REFILL-TIMEOUT refill tick killed after 300s'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/old/engine" ]] || fail 'low-load timeout did not roll back'
[[ "$(jq -r '.status' "$CF_AGENT/engine-versions/.swap-record.json")" == rolled-back ]] || fail 'low-load rollback state missing'
[[ "$(jq -r '.rollback_evidence.host_load.load5 == 5' "$CF_AGENT/engine-versions/.swap-record.json")" == true ]] || fail 'rollback did not record load evidence'

# A pack-only swap with only rulings.json changed cannot attribute the timeout to executable behavior.
make_swap data-only 'samebase-oldpack' 'samebase-newpack'
git -C "$CF_TARGET" init -q -b main
git -C "$CF_TARGET" config user.name fixture
git -C "$CF_TARGET" config user.email fixture@example.invalid
mkdir -p "$CF_TARGET/.zenoforge/build/pack/state"
printf '{"rules":[]}\n' > "$CF_TARGET/.zenoforge/build/pack/state/rulings.json"
git -C "$CF_TARGET" add .
git -C "$CF_TARGET" commit -qm old-pack
old_pack_ref="$(git -C "$CF_TARGET" rev-parse HEAD)"
printf '{"rules":["new"]}\n' > "$CF_TARGET/.zenoforge/build/pack/state/rulings.json"
git -C "$CF_TARGET" add .
git -C "$CF_TARGET" commit -qm new-pack
new_pack_ref="$(git -C "$CF_TARGET" rev-parse HEAD)"
printf 'pack_sha=%s:.zenoforge/build/pack\n' "$old_pack_ref" > "$CF_AGENT/engine-versions/samebase-oldpack/BUILD-INFO"
printf 'pack_sha=%s:.zenoforge/build/pack\n' "$new_pack_ref" > "$CF_AGENT/engine-versions/samebase-newpack/BUILD-INFO"
seed_old_baseline
record_swap
tick 'REFILL-TIMEOUT refill tick killed after 300s'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/samebase-newpack/engine" ]] || fail 'data-only timeout rolled back the swap'
[[ "$(jq -r '.pack_change.classification' "$CF_AGENT/engine-versions/.swap-record.json")" == data-only ]] || fail 'pack source diff was not classified data-only'

# After a host hold, a repeat after load recovers is evidence against the swap and rolls it back.
make_swap hold-then-repeat old new
seed_old_baseline
record_swap
write_load 30.00 0.00
tick 'REFILL-TIMEOUT refill tick killed after 300s'
write_load 5.00 0.00
tick 'REFILL-TIMEOUT refill tick killed after 300s'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/old/engine" ]] || fail 'repeated timeout after load recovery did not roll back'
[[ "$(jq -r '.rollback_evidence.reason' "$CF_AGENT/engine-versions/.swap-record.json")" == repeated-after-host-hold ]] || fail 'rollback did not name the recovered-load repeat evidence'

# With no recent baseline signatures or tick rows, a scheduler signature from four hours ago is chronic.
make_swap chronic old new
old_stamp="$(date -u -d '4 hours ago' +%Y-%m-%dT%H:%M:%SZ)"
printf '[%s] REFILL-TIMEOUT refill tick killed after 300s\n' "$old_stamp" >> "$CF_RUNTIME/scheduler.log"
record_swap
[[ "$(jq -r 'any(.baseline_signatures[]; . == "REFILL-TIMEOUT")' "$CF_AGENT/engine-versions/.swap-record.json")" == true ]] \
  || fail 'four-hour-old timeout was not added to a thin baseline'
tick 'REFILL-TIMEOUT refill tick killed after 300s'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/new/engine" ]] || fail 'chronic four-hour-old timeout rolled back the swap'

make_swap insufficient-baseline old new
record_swap
tick 'jqf error (rc=2) in harvest_workers'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/new/engine" ]] || fail 'new signature rolled back without enough old-engine baseline ticks'
[[ "$(jq -r '.status' "$CF_AGENT/engine-versions/.swap-record.json")" == held-insufficient-baseline ]] \
  || fail 'insufficient old-engine baseline did not hold the canary'
[[ "$(jq -r '.hold_evidence[-1].baseline_ticks' "$CF_AGENT/engine-versions/.swap-record.json")" == 0 ]] \
  || fail 'insufficient-baseline hold did not record the old-engine tick count'
grep -Fq 'CANARY-HOLD insufficient baseline old-engine ticks 0/2' "$CF_RUNTIME/scheduler.log" \
  || fail 'insufficient-baseline hold did not alert in the scheduler log'

make_swap unreadable-rollback-target old new
seed_old_baseline
record_swap
cp "$here/../ci-target-config.mjs" "$CF_AGENT/engine-versions/old/engine/ci-target-config.mjs"
cp "$here/../pack-dir.mjs" "$CF_AGENT/engine-versions/old/engine/pack-dir.mjs"
printf 'ZF_CI_RUNNER_PREFIX=canary-ci\nZF_CI_RUNNER_USER=canary-runner\n' > "$CF_AGENT/engine.env"
cat > "$CF_AGENT/engine-versions/old/engine/engine-sync.sh" <<'CHECK'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$AGENT_HOME/old-engine-check.args"
printf '%s\n' "${ZF_REPO_DIR:-}" > "$AGENT_HOME/old-engine-check.repo"
printf '%s\n' "${ZF_ENGINE_DIR:-}" > "$AGENT_HOME/old-engine-check.engine"
env -u ZF_CI_SUITES_LANE node "$ZF_ENGINE_DIR/ci-target-config.mjs" --check-required "$AGENT_HOME/engine.env" "$ZF_ENGINE_DIR/deploy.env"
CHECK
chmod +x "$CF_AGENT/engine-versions/old/engine/engine-sync.sh"
tick 'jqf error (rc=2) in harvest_workers'
[[ -s "$CF_AGENT/old-engine-check.args" ]] || fail 'canary did not check the old engine before rollback'
[[ "$(cat "$CF_AGENT/old-engine-check.args")" == "--check $CF_AGENT/engine-versions/old" ]] \
  || fail 'old-engine check did not use the engine-sync check interface'
[[ "$(cat "$CF_AGENT/old-engine-check.repo")" == "$CF_TARGET" ]] || fail 'old-engine check did not read the current target config'
[[ "$(cat "$CF_AGENT/old-engine-check.engine")" == "$CF_AGENT/engine-versions/old/engine" ]] \
  || fail 'old-engine check did not run with the rollback engine'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/new/engine" ]] || fail 'unreadable rollback target replaced the live engine'
[[ ! -e "$CF_AGENT/engine-versions/.failed-new" ]] || fail 'unreadable rollback target marked the new engine failed'
[[ "$(jq -r '.status' "$CF_AGENT/engine-versions/.swap-record.json")" == held-old-engine-config ]] \
  || fail 'unreadable rollback target did not hold the canary'
grep -Fq 'CANARY-HOLD rollback target old failed engine-sync --check' "$CF_RUNTIME/scheduler.log" \
  || fail 'unreadable rollback target did not alert in the scheduler log'

make_swap bounded-history old new
history="$CF_AGENT/engine-versions/.canary-ticks.jsonl"
stale_stamp="$(date -u -d '2 days ago' +%Y-%m-%dT%H:%M:%SZ)"
baseline_stamp="$(date -u -d '12 hours ago' +%Y-%m-%dT%H:%M:%SZ)"
recent_stamp="$(date -u -d '8 hours ago' +%Y-%m-%dT%H:%M:%SZ)"
chronic_stamp="$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)"
{
  printf '{"engine_id":"old","completed_at":"%s","signatures":["STALE-CANARY-TICK"]}\n' "$stale_stamp"
  printf '{"engine_id":"old","completed_at":"%s","signatures":["REFILL-TIMEOUT"]}\n' "$baseline_stamp"
  printf '{"engine_id":"old","completed_at":"%s","signatures":["TICK-TIMEOUT"]}\n' "$recent_stamp"
  printf '{"engine_id":"other","completed_at":"%s","signatures":["RECENT-CHRONIC"]}\n' "$chronic_stamp"
} >> "$history"
record_swap
baseline_before="$(jq -cS '.baseline_signatures' "$CF_AGENT/engine-versions/.swap-record.json")"
[[ "$baseline_before" == '["RECENT-CHRONIC","REFILL-TIMEOUT","TICK-TIMEOUT"]' ]] \
  || fail 'full baseline fixture did not include the old engine and chronic-window evidence'
tick 'REFILL-TIMEOUT refill tick killed after 300s'
verdict_before="$(jq -r '[.status,.remaining_ticks] | join(" ")' "$CF_AGENT/engine-versions/.swap-record.json")"
[[ "$verdict_before" == 'pending 1' ]] || fail 'full baseline did not preserve the canary verdict'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/new/engine" ]] || fail 'full baseline rolled back the swap'
[[ "$(jq -sc 'length' "$history")" == 4 ]] || fail 'pruned history retained rows outside the baseline and chronic windows'
jq -es --arg old 'old' --arg other 'other' \
  'any(.[]; .engine_id == $old and any(.signatures[]?; . == "REFILL-TIMEOUT"))
   and any(.[]; .engine_id == $old and any(.signatures[]?; . == "TICK-TIMEOUT"))
   and any(.[]; .engine_id == $other and any(.signatures[]?; . == "RECENT-CHRONIC"))' \
  "$history" >/dev/null || fail 'pruned history dropped baseline or chronic-window evidence'
if jq -es 'any(.[]; any(.signatures[]?; . == "STALE-CANARY-TICK"))' "$history" >/dev/null; then
  fail 'pruned history retained an irrelevant old tick'
fi
record_swap
baseline_after="$(jq -cS '.baseline_signatures' "$CF_AGENT/engine-versions/.swap-record.json")"
[[ "$baseline_after" == "$baseline_before" ]] || fail 'pruning changed the canary baseline'
tick 'REFILL-TIMEOUT refill tick killed after 300s'
verdict_after="$(jq -r '[.status,.remaining_ticks] | join(" ")' "$CF_AGENT/engine-versions/.swap-record.json")"
[[ "$verdict_after" == "$verdict_before" ]] || fail 'pruned baseline changed the canary verdict'
[[ "$(live_engine)" == "$CF_AGENT/engine-versions/new/engine" ]] || fail 'second tick restored or rolled back the swap'
if jq -es 'any(.[]; any(.signatures[]?; . == "STALE-CANARY-TICK"))' "$history" >/dev/null; then
  fail 'second tick restored discarded canary history'
fi

echo 'engine-canary.test.sh: PASS'
