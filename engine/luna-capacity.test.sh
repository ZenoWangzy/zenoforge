#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
trap 'rm -rf -- "$test_env_root"' EXIT

engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
root="$test_env_root/luna-capacity"
worker_slice="$root/cgroup/zf.slice/zf-workers.slice"
mkdir -p "$worker_slice" "$root/proc/pressure"
printf '200000 100000\n' > "$root/cgroup/zf.slice/cpu.max"
printf '10737418240\n' > "$worker_slice/memory.high"
printf '0\n' > "$worker_slice/memory.current"
printf 'MemAvailable: 8192000 kB\n' > "$root/proc/meminfo"
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$root/proc/pressure/memory"

export LUNA_WORKER_SLICE_DIR="$worker_slice"
export LUNA_SLOTS="$root/slots"
export LUNA_PROC_MEMINFO="$root/proc/meminfo"
export LUNA_PROC_PSI_MEMORY="$root/proc/pressure/memory"
export LUNA_PROC_UPTIME="$root/proc/uptime"
export LUNA_RUNS_HARD_CAP=10 LUNA_MIN=1 LUNA_MAX=10
export LUNA_ADMIT_AVAIL_MB=3328 LUNA_WORKER_PEAK_MB=1200 LUNA_ADMIT_PACE_S=0
export LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=0 LUNA_CPU_SAMPLE_TTL=999
unset LUNA_PRIORITY LUNA_MEM_HIGH LUNA_ADMIT_AVAIL_UNTIL AGENT_WORKER_MEM_HIGH WORKER_CPU_PER_RUN WORKER_CPU_PER_RUN_EST WORKER_CPU_FLOOR
mkdir -p "$LUNA_SLOTS"
source "$engine/bin/luna-capacity.sh"

failures=0
make_scopes() {
  rm -rf -- "$worker_slice"/luna-*.scope "$worker_slice"/zc-*.scope
  mkdir -p "$worker_slice/luna-session.scope" "$worker_slice/luna-pipeline.scope" \
    "$worker_slice/zc-agent.scope" "$worker_slice/luna-extra.scope"
}
make_n_scopes() {
  local n
  rm -rf -- "$worker_slice"/luna-*.scope "$worker_slice"/zc-*.scope
  for ((n=0; n<$1; n++)); do mkdir -p "$worker_slice/luna-test-$n.scope"; done
}
prime_cpu_sample() {
  local current=$1 previous=$2
  printf '7000 %s -\n' "$previous" > "$LUNA_SLOTS/zf-slice-cpu.sample"
  printf 'usage_usec %s\n' "$current" > "$worker_slice/cpu.stat"
  printf '100.00 0.00\n' > "$LUNA_PROC_UPTIME"
}

make_n_scopes 0
LUNA_MIN=0 LUNA_WORKER_PEAK_MB=1200
LUNA_CPU_TARGET=90 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=60
printf '10737418240\n' > "$worker_slice/memory.high"
printf '%s\n' "$(( (10240 - 300) * 1048576 ))" > "$worker_slice/memory.current"
printf 'MemAvailable: 3145728 kB\n' > "$root/proc/meminfo"
mkdir -p "${LUNA_MEMORY_SHED_FILE%/*}"
printf '%s\n' "$(date +%s)" > "$LUNA_MEMORY_SHED_FILE"
LUNA_MEMORY_SHED_COOLDOWN_SECONDS=600
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=12.00 avg60=0.00 avg300=0.00 total=0\n' > "$root/proc/pressure/memory"
if box_has_room 0 luna; then
  printf 'PASS CPU 60%%, 3 GiB available, and insufficient slice room admits a run\n'
else
  printf 'FAIL CPU 60%%, 3 GiB available, and insufficient slice room refused: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

printf 'MemAvailable: 819200 kB\n' > "$root/proc/meminfo"
if LUNA_CPU_TARGET=90 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=60 box_has_room 0 luna; then
  printf 'FAIL CPU 60%% and MemAvailable 800 MB passed the OOM floor\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'CPU 60%'* && "$BOX_ROOM_WHY" == *'MemAvailable 800MB'* ]]; then
  LUNA_WAIT_LOG_OWNER=""
  if luna_waiter_log_room_reason "$LUNA_SLOTS/wait-oom-floor" "$BOX_ROOM_WHY" "" 2>"$root/oom-floor.log" \
    && grep -Fq 'CPU 60%' "$root/oom-floor.log" \
    && grep -Fq 'MemAvailable 800MB' "$root/oom-floor.log"; then
    printf 'PASS CPU 60%% and MemAvailable 800 MB are logged at the OOM floor\n'
  else
    printf 'FAIL OOM floor waiter log omitted CPU or MemAvailable: %s\n' "$(cat "$root/oom-floor.log")"
    failures=$((failures + 1))
  fi
else
  printf 'FAIL OOM floor refusal omitted CPU or MemAvailable: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

printf 'MemAvailable: 3145728 kB\n' > "$root/proc/meminfo"
if LUNA_CPU_TARGET=90 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=95 box_has_room 0 luna; then
  printf 'FAIL CPU 95%% and insufficient slice room passed the memory gate\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'worker slice 300MB left under memory.high < 1200MB'* ]]; then
  printf 'PASS CPU 95%% and insufficient slice room keep the existing memory gate\n'
else
  printf 'FAIL CPU 95%% refusal did not name the slice gate: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

LUNA_CPU_TARGET=101 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=95
printf '10737418240\n' > "$worker_slice/memory.high"
printf '0\n' > "$worker_slice/memory.current"
printf 'MemAvailable: 8192000 kB\n' > "$root/proc/meminfo"
rm -- "$LUNA_MEMORY_SHED_FILE"
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$root/proc/pressure/memory"
LUNA_CPU_TARGET=90 LUNA_ADMIT_PACE_S=0 LUNA_WORKER_PEAK_MB=512
LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=95
if [[ -e "$LUNA_CPU_BUSY_FILE" ]]; then rm -- "$LUNA_CPU_BUSY_FILE"; fi
if box_has_room 0 luna; then
  printf 'FAIL a missing shared sample erased the local CPU reading and admitted at 95%%\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'cpu 95/90%'* ]]; then
  printf 'PASS a missing shared sample preserves the local 95%% CPU reading\n'
else
  printf 'FAIL a missing shared sample changed the local CPU reason: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
mkdir -p "${LUNA_CPU_BUSY_FILE%/*}"
printf '%s 30\n' "$(date +%s)" > "$LUNA_CPU_BUSY_FILE"
LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=95
if box_has_room 0 luna; then
  printf 'FAIL a fresh shared sample replaced the local CPU reading and admitted at 95%%\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'cpu 95/90%'* ]]; then
  printf 'PASS a fresh shared sample preserves the local 95%% CPU reading\n'
else
  printf 'FAIL a fresh shared sample changed the local CPU reason: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
LUNA_CPU_TARGET=101 LUNA_ADMIT_PACE_S=0

make_n_scopes 0
printf 'max 100000\n' > "$root/cgroup/zf.slice/cpu.max"
LUNA_MIN=0 LUNA_WORKER_PEAK_MB=1500
printf 'MemAvailable: 3424256 kB\n' > "$root/proc/meminfo"
if box_has_room 0 luna; then
  printf 'FAIL 3344MB available with a 1500MB worker peak refuses an ordinary run: admitted\n'
  failures=$((failures + 1))
else
  printf 'PASS 3344MB available with a 1500MB worker peak refuses an ordinary run\n'
fi

unset LUNA_WORKER_PEAK_MB
LUNA_MEM_HIGH=1536M
printf 'MemAvailable: 4915200 kB\n' > "$root/proc/meminfo"
if box_has_room 0 luna; then
  printf 'FAIL a cold start reserves its 1536MB MemoryHigh: admitted at 4800MB\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'reserve 1536MB effective 3264MB'* ]]; then
  printf 'PASS a cold start reserves its 1536MB MemoryHigh\n'
else
  printf 'FAIL a cold start did not reserve MemoryHigh: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

shed_file="$AGENT_HOME/state/memory-shed.timestamp"
LUNA_MIN=1
mkdir -p "${shed_file%/*}"
now=$(date +%s)
printf '%s\n' "$((now - 60))" > "$shed_file"
printf 'MemAvailable: 8192000 kB\n' > "$root/proc/meminfo"
LUNA_MEMORY_SHED_COOLDOWN_SECONDS=600
if LUNA_PRIORITY=normal box_has_room 0 luna; then
  printf 'FAIL a recent memory shed refuses an ordinary run: admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'memory shed cooldown'* ]]; then
  printf 'PASS a recent memory shed refuses an ordinary run\n'
else
  printf 'FAIL a recent memory shed refusal names its cooldown: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
if LUNA_PRIORITY=hotfix box_has_room 0 luna; then
  printf 'PASS a recent memory shed still admits a hotfix run\n'
else
  printf 'FAIL a recent memory shed still admits a hotfix run: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
printf '%s\n' "$((now - 601))" > "$shed_file"
LUNA_MIN=1 LUNA_WORKER_PEAK_MB=1200
printf 'MemAvailable: 4403200 kB\n' > "$root/proc/meminfo"
if box_has_room 0 luna; then
  printf 'FAIL the minimum-worker shortcut respects the reserved admission floor: admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'effective 3100MB'* ]]; then
  printf 'PASS the minimum-worker shortcut respects the reserved admission floor\n'
else
  printf 'FAIL the minimum-worker shortcut refusal names reserved availability: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

printf '200000 100000\n' > "$root/cgroup/zf.slice/cpu.max"
printf 'MemAvailable: 8192000 kB\n' > "$root/proc/meminfo"
make_scopes
if box_has_room; then
  printf 'FAIL cpu.max 200000 100000 rejects 4 of 4 worker scopes: admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" != *'CPU quota'* || "$BOX_ROOM_WHY" != *'200000/100000'* ]]; then
  printf 'FAIL cpu quota defer names the quota: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
else
  printf 'PASS cpu.max 200000 100000 rejects 4 worker scopes: %s\n' "$BOX_ROOM_WHY"
fi

rm -rf -- "$worker_slice/luna-extra.scope"
if box_has_room; then
  printf 'PASS cpu.max 200000 100000 admits 3 of 4 worker scopes\n'
else
  printf 'FAIL cpu.max 200000 100000 admits 3 of 4 worker scopes: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

make_scopes
# 11-20: a production hotfix waited at "worker scopes 4/4" with 6.4 GB free; hotfix crosses the scope cap, not the memory floor.
if LUNA_PRIORITY=hotfix box_has_room; then
  printf 'PASS hotfix crosses the 4 of 4 worker scope cap\n'
else
  printf 'FAIL hotfix crosses the 4 of 4 worker scope cap: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=12.00 avg60=0.00 avg300=0.00 total=0\n' > "$root/proc/pressure/memory"
if LUNA_PRIORITY=hotfix box_has_room; then
  printf 'FAIL hotfix under full memory pressure is refused: admitted\n'
  failures=$((failures + 1))
else
  printf 'PASS hotfix under full memory pressure is refused\n'
fi
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$root/proc/pressure/memory"
printf '10737418240\n' > "$worker_slice/memory.current"
if LUNA_PRIORITY=hotfix box_has_room; then
  printf 'FAIL hotfix without worker slice room is refused: admitted\n'
  failures=$((failures + 1))
else
  printf 'PASS hotfix without worker slice room is refused: %s\n' "$BOX_ROOM_WHY"
fi
printf '0\n' > "$worker_slice/memory.current"

make_scopes
printf 'max 100000\n' > "$root/cgroup/zf.slice/cpu.max"
if box_has_room; then
  printf 'PASS cpu.max max 100000 skips the CPU bound\n'
else
  printf 'FAIL cpu.max max 100000 skips the CPU bound: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

printf '200000 100000\n' > "$root/cgroup/zf.slice/cpu.max"
make_scopes
prime_cpu_sample 15000000 0
if box_has_room; then
  printf 'PASS four scopes using 0.5 CPU under a 2 CPU quota admit a fifth\n'
else
  printf 'FAIL four scopes using 0.5 CPU under a 2 CPU quota admit a fifth: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

make_n_scopes 1
prime_cpu_sample 57000000 0
if box_has_room; then
  printf 'FAIL measured 1.9 of 2 CPUs refuses another run: admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == 'zf-workers.slice cpu used 1.90/2 CPUs, est +0.25 per run' ]]; then
  printf 'PASS measured 1.9 of 2 CPUs refuses another run: %s\n' "$BOX_ROOM_WHY"
else
  printf 'FAIL measured CPU refusal names measured usage: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

make_scopes
rm -f -- "$LUNA_SLOTS/zf-slice-cpu.sample"
printf 'usage_usec 0\n' > "$worker_slice/cpu.stat"
if box_has_room; then
  printf 'FAIL no previous CPU sample falls back to the flat four-scope rule: admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'worker scopes 4/4'* ]]; then
  printf 'PASS no previous CPU sample falls back to the flat rule: %s\n' "$BOX_ROOM_WHY"
else
  printf 'FAIL no previous CPU sample did not use the flat rule: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

make_n_scopes 13
prime_cpu_sample 0 0
if box_has_room; then
  printf 'FAIL the 0.15 CPU floor caps scopes at 13 under a 2 CPU quota: admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == 'zf-workers.slice cpu used 0.00/2 CPUs, est +0.25 per run' ]]; then
  printf 'PASS the 0.15 CPU floor caps scopes at 13 under a 2 CPU quota\n'
else
  printf 'FAIL CPU floor refusal names measured usage: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

# Callers poll more often than every 30 s: a poll before the first measurement must keep the baseline.
make_scopes
prime_cpu_sample 0 0
printf '80.00 0.00\n' > "$LUNA_PROC_UPTIME"
printf 'usage_usec 5000000\n' > "$worker_slice/cpu.stat"
box_has_room || true
printf '100.00 0.00\n' > "$LUNA_PROC_UPTIME"
printf 'usage_usec 15000000\n' > "$worker_slice/cpu.stat"
if box_has_room; then
  printf 'PASS a poll before the first measurement keeps the 30 s baseline\n'
else
  printf 'FAIL a poll before the first measurement reset the baseline: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

# The scheduler, batch, release and bell load in zf.slice (1.30 of 1.5 CPUs) must not close the gate: only worker use counts.
make_n_scopes 0
printf '150000 100000\n' > "$root/cgroup/zf.slice/cpu.max"
prime_cpu_sample 0 0
printf 'usage_usec 39000000\n' > "$root/cgroup/zf.slice/cpu.stat"
if box_has_room; then
  printf 'PASS zf.slice 1.30 of 1.5 CPUs of non-worker load with no worker admits a run\n'
else
  printf 'FAIL zf.slice 1.30 of 1.5 CPUs of non-worker load with no worker admits a run: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

# Workers using the whole 1.5 CPU budget are refused.
make_n_scopes 3
prime_cpu_sample 45000000 0
if box_has_room; then
  printf 'FAIL workers using 1.50 of 1.5 CPUs refuse another run: admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == 'zf-workers.slice cpu used 1.50/1.5 CPUs, est +0.25 per run' ]]; then
  printf 'PASS workers using 1.50 of 1.5 CPUs refuse another run: %s\n' "$BOX_ROOM_WHY"
else
  printf 'FAIL workers using 1.50 of 1.5 CPUs refusal names worker usage: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

# Per-backend worker peak (queue row 881): no samples keep the interim 800 (row 987, was a flat 1200); a backend's own recorded p90 replaces it
# for that backend only; an explicit LUNA_WORKER_PEAK_MB wins; a missing memory.peak at scope end records nothing.
store="$AGENT_HOME/locks/execution-memory-peaks-backend.jsonl"
unset LUNA_WORKER_PEAK_MB
record_peak() { # <backend> <scope> <mb>: one ended worker scope fixture with that cgroup peak
  mkdir -p "$worker_slice/$2.scope"
  printf '%s\n' "$(( $3 * 1048576 ))" > "$worker_slice/$2.scope/memory.peak"
  luna_record_scope_peak "$1" "$2"
}
slice_room_set() { # <mb>: leave <mb> under the 10 GiB memory.high, no scopes running
  make_n_scopes 0
  printf '10737418240\n' > "$worker_slice/memory.high"
  printf '%s\n' "$(( (10240 - $1) * 1048576 ))" > "$worker_slice/memory.current"
}

# (a) no samples: a known backend falls to the interim 800 default (row 987); a backend-less ask holds at the interim 800.
rm -f -- "$store"
printf 'max 100000\n' > "$root/cgroup/zf.slice/cpu.max"
slice_room_set 300
read -r estimate estimate_source <<< "$(worker_peak_mb)"
if [[ "$estimate" == 800 && "$estimate_source" == interim ]]; then
  printf 'PASS no samples keeps the interim 800MB peak for a backend-less ask\n'
else
  printf 'FAIL backend-less estimate without samples: got %s %s\n' "$estimate" "$estimate_source"
  failures=$((failures + 1))
fi
if box_has_room 0 zc; then
  printf 'FAIL no samples admits with only 300MB left under memory.high\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == 'worker slice 300MB left under memory.high < 800MB worker peak backend=zc source=default' ]]; then
  printf 'PASS no samples falls to the interim 800MB peak as the default\n'
else
  printf 'FAIL no-sample refusal did not name the default: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

# (b) each backend uses its own recorded p90; luna's 340MB p90 rises to the 512MB floor.
rm -f -- "$store"
for mb in 600 620 640 660 680 700 720 740 760 780; do record_peak zc "luna-zc-peak-$mb" "$mb"; done
for mb in 300 320 340; do record_peak luna "luna-peak-$mb" "$mb"; done
read -r estimate estimate_source <<< "$(worker_peak_mb zc)"
if [[ "$estimate" == 760 && "$estimate_source" == measured ]]; then
  printf 'PASS zc p90 of ten samples is the ninth: 760\n'
else
  printf 'FAIL zc estimate: got %s %s\n' "$estimate" "$estimate_source"
  failures=$((failures + 1))
fi
read -r estimate estimate_source <<< "$(worker_peak_mb luna)"
if [[ "$estimate" == 512 && "$estimate_source" == measured ]]; then
  printf 'PASS luna keeps its own 340MB p90 raised to the 512MB floor\n'
else
  printf 'FAIL luna estimate: got %s %s\n' "$estimate" "$estimate_source"
  failures=$((failures + 1))
fi
read -r estimate estimate_source <<< "$(worker_peak_mb)"
if [[ "$estimate" == 800 && "$estimate_source" == interim ]]; then
  printf 'PASS a backend-less ask holds at the interim 800, not the higher measured p90\n'
else
  printf 'FAIL backend-less estimate with samples: got %s %s\n' "$estimate" "$estimate_source"
  failures=$((failures + 1))
fi
slice_room_set 700
if box_has_room 0 zc; then
  printf 'FAIL 700MB left under a zc p90 of 760 was admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == 'worker slice 700MB left under memory.high < 760MB worker peak backend=zc source=measured' ]]; then
  printf 'PASS zc refusal names its own measured p90\n'
else
  printf 'FAIL zc measured refusal: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
if box_has_room 0 luna; then
  printf 'PASS luna admits at 700MB left with its own floored 512MB estimate\n'
else
  printf 'FAIL luna admits at 700MB left with its own estimate: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

# (c) an explicit LUNA_WORKER_PEAK_MB wins over recorded samples.
if LUNA_WORKER_PEAK_MB=800 box_has_room 0 zc; then
  printf 'FAIL explicit LUNA_WORKER_PEAK_MB=800 admits at 700MB left\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == 'worker slice 700MB left under memory.high < 800MB worker peak backend=zc source=set' ]]; then
  printf 'PASS explicit LUNA_WORKER_PEAK_MB=800 wins over the zc samples\n'
else
  printf 'FAIL explicit-override refusal: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

# (d) the head acceptance for this row: 971MB left, zc p90 of 400 (512 after the floor), the gate admits; the
# scheduler dispatch hold (no backend) starts run-p workers whose peaks are not recorded (701/1216/2049MB on 11-21),
# so it holds at the interim 800 instead of a measured p90.
rm -f -- "$store"
record_peak zc luna-zc-peak-400 400
read -r estimate estimate_source <<< "$(worker_peak_mb)"
if [[ "$estimate" == 800 && "$estimate_source" == interim ]]; then
  printf 'PASS a backend-less ask with zc samples of 400 keeps the interim 800MB peak\n'
else
  printf 'FAIL backend-less estimate with zc samples: got %s %s\n' "$estimate" "$estimate_source"
  failures=$((failures + 1))
fi
slice_room_set 971
if box_has_room 0 zc; then
  printf 'PASS 971MB left with a zc p90 of 400 admits an implement worker\n'
else
  printf 'FAIL 971MB left with a zc p90 of 400 refused: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
if box_has_room 0; then
  printf 'PASS the dispatch hold admits at 971MB left under the interim 800MB peak\n'
else
  printf 'FAIL the dispatch hold refused at 971MB left: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
slice_room_set 700
if box_has_room 0; then
  printf 'FAIL the dispatch hold admits with only 700MB left under the interim 800MB peak\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == 'worker slice 700MB left under memory.high < 800MB worker peak backend=- source=interim' ]]; then
  printf 'PASS the dispatch hold refusal at 700MB left names the interim peak\n'
else
  printf 'FAIL dispatch hold refusal did not name the interim peak: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

# Row 894: the scheduler's run-p worker scopes record their peaks as backend sched; the dispatch hold (no backend)
# keeps the interim 800 until 5 sched samples exist, then uses their p90 with the 512MB floor; luna/zc rows do not
# move it and an explicit LUNA_WORKER_PEAK_MB still wins.
rm -f -- "$store"
for mb in 600 700 800 900; do record_peak sched "sched-peak-$mb" "$mb"; done
read -r estimate estimate_source <<< "$(worker_peak_mb)"
if [[ "$estimate" == 800 && "$estimate_source" == interim ]]; then
  printf 'PASS four sched samples still hold the dispatch hold at the interim 800MB peak\n'
else
  printf 'FAIL dispatch hold with four sched samples: got %s %s\n' "$estimate" "$estimate_source"
  failures=$((failures + 1))
fi
record_peak sched sched-peak-1000 1000
read -r estimate estimate_source <<< "$(worker_peak_mb)"
if [[ "$estimate" == 1000 && "$estimate_source" == measured ]]; then
  printf 'PASS five sched samples give their own p90: the fifth of five sorted is the largest, 1000\n'
else
  printf 'FAIL dispatch hold with five sched samples: got %s %s\n' "$estimate" "$estimate_source"
  failures=$((failures + 1))
fi
for mb in 1100 1200 1300 1400 1500; do record_peak sched "sched-peak-$mb" "$mb"; done
record_peak zc zc-noise-peak 100
read -r estimate estimate_source <<< "$(worker_peak_mb)"
if [[ "$estimate" == 1400 && "$estimate_source" == measured ]]; then
  printf 'PASS the sched p90 of ten samples is the ninth: 1400, and a zc row does not move it\n'
else
  printf 'FAIL dispatch hold with ten sched samples plus a zc row: got %s %s\n' "$estimate" "$estimate_source"
  failures=$((failures + 1))
fi
slice_room_set 1000
if box_has_room 0; then
  printf 'FAIL the dispatch hold admitted at 1000MB left under a measured sched p90 of 1400\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == 'worker slice 1000MB left under memory.high < 1400MB worker peak backend=- source=measured' ]]; then
  printf 'PASS the dispatch hold refusal names the measured sched p90\n'
else
  printf 'FAIL dispatch hold measured refusal: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
if LUNA_WORKER_PEAK_MB=700 box_has_room 0; then
  printf 'PASS an explicit LUNA_WORKER_PEAK_MB=700 admits at 1000MB left over ten sched samples\n'
else
  printf 'FAIL explicit override over sched samples: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
rm -f -- "$store"
for mb in 300 310 320 330 340; do record_peak sched "sched-peak-$mb" "$mb"; done
read -r estimate estimate_source <<< "$(worker_peak_mb)"
if [[ "$estimate" == 512 && "$estimate_source" == measured ]]; then
  printf 'PASS the 340MB sched p90 of five small samples rises to the 512MB floor\n'
else
  printf 'FAIL floored sched estimate: got %s %s\n' "$estimate" "$estimate_source"
  failures=$((failures + 1))
fi

# (e) a missing memory.peak at scope end records nothing and changes no exit status.
rm -f -- "$store"
mkdir -p "$worker_slice/luna-ended.scope" # the cgroup dir may be reaped already, or lack memory.peak
luna_record_scope_peak luna luna-ended
record_rc=$?
luna_record_scope_peak zc luna-gone
if [[ "$record_rc" == 0 && ! -e "$store" ]]; then
  printf 'PASS a missing memory.peak records nothing and keeps exit status 0\n'
else
  printf 'FAIL missing memory.peak: rc=%s store=%s\n' "$record_rc" "$([[ -e "$store" ]] && echo present || echo absent)"
  failures=$((failures + 1))
fi

# (f) row 894: systemd reaps the cgroup the moment the run ends, so the wrapper samples anon+shmem while the scoped
# pid lives (page cache and memory.peak are ignored); the sample still records after the cgroup directory is gone.
# No readable memory.stat at any time records nothing and changes no exit status.
rm -f -- "$store" "$root/peak-sample" "$root/peak-none"
mkdir -p "$worker_slice/luna-live.scope"
printf '2147483648\n' > "$worker_slice/luna-live.scope/memory.peak"; printf 'anon 524288000\nfile 1073741824\nshmem 209715200\n' > "$worker_slice/luna-live.scope/memory.stat" # 500+200 MB
sleep 60 & live_pid=$!
luna_watch_scope_peak luna-live "$live_pid" "$root/peak-sample" &
sampler_pid=$!
sampled=''
for _ in {1..50}; do
  if [[ -s "$root/peak-sample" ]]; then read -r sampled < "$root/peak-sample"; break; fi
  sleep 0.1
done
if [[ "$sampled" == 734003200 ]]; then
  printf 'PASS the sampler keeps anon+shmem, not page cache or memory.peak, while the scope lives\n'
else
  printf 'FAIL the sampler read no peak while the scope lived: %s\n' "${sampled:-none}"
  failures=$((failures + 1))
fi
live_rc=0
kill "$live_pid" 2>/dev/null || :
wait "$live_pid" 2>/dev/null || live_rc=$?
rm -rf -- "$worker_slice/luna-live.scope" # the cgroup dies with the run
read -r sampled < "$root/peak-sample"
luna_record_scope_peak luna luna-live "$sampled"
if [[ "$live_rc" == 143 && "$(jq -s 'length == 1 and .[0].backend == "luna" and .[0].memory_peak_mb == 700' "$store" 2>/dev/null)" == true ]]; then
  printf 'PASS a sample read while the scope lived records after the cgroup went away, run rc %s untouched\n' "$live_rc"
else
  printf 'FAIL the alive-read sample did not survive the cgroup: rc=%s rows=%s\n' "$live_rc" "$(jq -s length "$store" 2>/dev/null || echo none)"
  failures=$((failures + 1))
fi
kill "$sampler_pid" 2>/dev/null || :
wait "$sampler_pid" 2>/dev/null || :
mkdir -p "$worker_slice/luna-empty.scope" # never has a readable memory.peak
sleep 1 & live_pid=$!
luna_watch_scope_peak luna-empty "$live_pid" "$root/peak-none" &
sampler_pid=$!
wait "$live_pid" # rc 0: nothing below may disturb it
read -r unsampled < "$root/peak-none" 2>/dev/null || unsampled=''
luna_record_scope_peak luna luna-empty "$unsampled"
record_rc=$?
if [[ "$record_rc" == 0 && "$(jq -s length "$store" 2>/dev/null || echo 0)" == 1 ]]; then
  printf 'PASS no readable memory.peak at any time appends nothing and keeps exit status 0\n'
else
  printf 'FAIL no-peak scope: recorder rc=%s store rows=%s\n' "$record_rc" "$(jq -s length "$store" 2>/dev/null || echo '?')"
  failures=$((failures + 1))
fi
kill "$sampler_pid" 2>/dev/null || :
wait "$sampler_pid" 2>/dev/null || :

rm -f -- "$store"
for n in 1 2 3 4 5 6 7 8 9 10; do record_peak luna "luna-p90-$n" 1000; done
make_n_scopes 0
unset LUNA_PRIORITY
LUNA_WORKER_PEAK_MB=1200 LUNA_ADMIT_AVAIL_MB=4000 LUNA_MIN=1 LUNA_MAX=10 LUNA_RUNS_HARD_CAP=10
LUNA_ADMIT_AVAIL_UNTIL="$(date -u -d '1 hour' +%Y-%m-%dT%H:%M:%SZ)"
LUNA_CPU_TARGET=101 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=95
printf 'max 100000\n' > "$root/cgroup/zf.slice/cpu.max"
printf '10737418240\n' > "$worker_slice/memory.high"
printf '0\n' > "$worker_slice/memory.current"
printf 'MemAvailable: 5427200 kB\n' > "$root/proc/meminfo"
for n in 1 2 3 4; do
  mkdir -p "$worker_slice/luna-young-$n.scope"
  printf '%s\n' "$(( 200 * 1048576 ))" > "$worker_slice/luna-young-$n.scope/memory.current"
done
if box_has_room 0 luna; then
  printf 'FAIL four young luna workers at 200MB of a 1000MB p90 peak let a 4000MB floor admit\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *"effective 3300MB"* ]]; then
  printf 'PASS four young luna workers at 200MB of a 1000MB p90 peak hold a 4000MB floor on the largest single gap (5300-1200-800)\n'
else
  printf 'FAIL young worker hold refused for the wrong reason: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
for n in 1 2 3 4; do printf '%s\n' "$(( 1000 * 1048576 ))" > "$worker_slice/luna-young-$n.scope/memory.current"; done
if box_has_room 0 luna; then
  printf 'PASS the same four luna workers at their 1000MB p90 peak admit per today rule\n'
else
  printf 'FAIL four luna workers at peak: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
make_n_scopes 0
unset LUNA_ADMIT_AVAIL_UNTIL

rm -f -- "$store"
for mb in 300 400 500 500 500 600 700 900 1353 1400; do record_peak luna "luna-oc-$mb" "$mb"; done
make_n_scopes 0
printf 'MemAvailable: %s kB\n' "$(( 6139 * 1024 ))" > "$root/proc/meminfo"
for n in 1 2 3; do
  mkdir -p "$worker_slice/luna-oc-run-$n.scope"
  printf '%s\n' "$(( 140 * 1048576 ))" > "$worker_slice/luna-oc-run-$n.scope/memory.current"
done
gap=$(growth_gap_mb)
if [[ "$gap" == 1213 ]] && (( gap < 3 * (1353 - 140) )); then
  printf 'PASS three workers at 140MB of a 1353MB p90 reserve the largest single gap 1213MB, not the sum 3639MB\n'
else
  printf 'FAIL overcommit gap: got %s, want 1213\n' "$gap"
  failures=$((failures + 1))
fi
LUNA_PRIORITY=hotfix
if box_has_room 0 luna; then
  printf 'PASS with 6139MB available the same three workers admit a hotfix\n'
else
  printf 'FAIL hotfix refused with 6139MB available: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
unset LUNA_PRIORITY
for mb in 500 510 520 530 540 550 560 570 760 900; do record_peak zc "zc-oc-$mb" "$mb"; done
make_n_scopes 0
mkdir -p "$worker_slice/luna-zc-demo-4242.scope"
printf '%s\n' "$(( 100 * 1048576 ))" > "$worker_slice/luna-zc-demo-4242.scope/memory.current"
gap=$(growth_gap_mb)
if [[ "$gap" == 660 ]]; then
  printf 'PASS a luna-zc-* scope at 100MB is charged at the zc p90 760, not the luna 1353\n'
else
  printf 'FAIL luna-zc scope gap: got %s, want 660\n' "$gap"
  failures=$((failures + 1))
fi
make_n_scopes 0
for mb in 600 700 800 900 1000 1100 1200 1300 1400 1500; do record_peak sched "sched-oc-$mb" "$mb"; done
make_n_scopes 0
rm -rf -- "$worker_slice"/sched-oc-*.scope
mkdir -p "$worker_slice/run-p4242-i99.scope"
printf '%s\n' "$(( 100 * 1048576 ))" > "$worker_slice/run-p4242-i99.scope/memory.current"
gap=$(growth_gap_mb)
if [[ "$gap" == 1300 ]]; then
  printf 'PASS a scheduler run-p scope at 100MB counts against the sched p90 1400\n'
else
  printf 'FAIL run-p scope gap: got %s, want 1300\n' "$gap"
  failures=$((failures + 1))
fi
rm -rf -- "$worker_slice"/run-p*.scope

printf 'max 100000\n' > "$root/cgroup/zf.slice/cpu.max"
make_n_scopes 0
export LUNA_GATE_HOME="$root/admission-gate"
mkdir -p "$LUNA_GATE_HOME"
LUNA_MIN=0 LUNA_MAX=10 LUNA_RUNS_HARD_CAP=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_WORKER_PEAK_MB=512
LUNA_CPU_TARGET=101 LUNA_CPU_SAMPLE_TTL=999 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=95
LUNA_ADMIT_PACE_S=3
printf 'MemAvailable: 8192000 kB\n' > "$root/proc/meminfo"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$root/proc/pressure/memory"
LUNA_ADMIT_PACE_S=90
mkdir -p "$LUNA_GATE_HOME/state"
printf '%s\n' "$(date +%s)" > "$LUNA_GATE_HOME/state/luna-admission.timestamp"
if box_has_room 0 luna; then
  printf 'PASS calm memory with ample headroom bypasses the admission pace\n'
else
  printf 'FAIL calm memory with ample headroom was paced: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=5 avg60=1 avg300=0 total=0\n' > "$root/proc/pressure/memory"
if box_has_room 0 luna || [[ "$BOX_ROOM_WHY" != *'admission pace'* ]]; then
  printf 'FAIL rising memory PSI with ample headroom did not apply the admission pace: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
else
  printf 'PASS rising memory PSI with ample headroom applies the admission pace\n'
fi
LUNA_ADMIT_PACE_S=3
printf 'MemAvailable: 4100000 kB\n' > "$root/proc/meminfo"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$root/proc/pressure/memory"
rm -f -- "$LUNA_GATE_HOME/state/luna-admission.timestamp"
if box_has_room 0 luna "" probe && [[ ! -e "$LUNA_GATE_HOME/state/luna-admission.timestamp" ]]; then
  printf 'PASS a scheduler capacity probe does not consume the admission window\n'
else
  printf 'FAIL a scheduler capacity probe consumed the admission window: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
if box_has_room 0 luna; then
  printf 'PASS the worker admission succeeds after the scheduler reservation\n'
else
  printf 'FAIL the worker admission was blocked after the scheduler reservation: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
if box_has_room 0 zc; then
  printf 'FAIL a different worker was admitted in the same pace window\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'admission pace'* ]]; then
  printf 'PASS a different worker is paced after the first worker admission\n'
else
  printf 'FAIL a different worker was refused for the wrong reason: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
rm -f -- "$LUNA_GATE_HOME/state/luna-admission.timestamp"
mkdir -p "$root/admission-results"
admission_pids=()
for n in 1 2; do
  (
    : > "$root/admission-ready-$n"
    while [[ ! -e "$root/admission-start" ]]; do sleep 0.01; done
    if box_has_room 0 luna; then printf 'admitted\n' > "$root/admission-results/$n"; else printf 'refused|%s\n' "$BOX_ROOM_WHY" > "$root/admission-results/$n"; fi
  ) &
  admission_pids+=("$!")
done
for n in 1 2; do
  for _ in {1..200}; do [[ -e "$root/admission-ready-$n" ]] && break; sleep 0.01; done
  [[ -e "$root/admission-ready-$n" ]] || { printf 'FAIL concurrent admission worker %s did not reach the start barrier\n' "$n"; failures=$((failures + 1)); }
done
: > "$root/admission-start"
for pid in "${admission_pids[@]}"; do wait "$pid"; done
admitted_count=0
for n in 1 2; do [[ "$(cat "$root/admission-results/$n")" == admitted ]] && admitted_count=$((admitted_count + 1)); done
if (( admitted_count == 1 )); then
  printf 'PASS two concurrent waiters admit one worker\n'
else
  printf 'FAIL two concurrent waiters admitted %s workers\n' "$admitted_count"
  failures=$((failures + 1))
fi
admission_stamp_before_hotfix="$(cat "$LUNA_GATE_HOME/state/luna-admission.timestamp")"
if LUNA_PRIORITY=hotfix box_has_room 0 luna && [[ "$(cat "$LUNA_GATE_HOME/state/luna-admission.timestamp")" == "$admission_stamp_before_hotfix" ]]; then
  printf 'PASS a hotfix after a normal admission skips pacing without changing the stamp\n'
else
  printf 'FAIL a hotfix after a normal admission was paced or changed the stamp: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
if box_has_room 0 luna; then
  printf 'FAIL the next worker was admitted inside the pace window\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'admission pace'* ]]; then
  printf 'PASS the next worker waits for the admission pace window\n'
else
  printf 'FAIL the next worker was refused for the wrong reason: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
sleep "$LUNA_ADMIT_PACE_S"
if box_has_room 0 luna; then
  printf 'PASS a worker is admitted after the pace window\n'
else
  printf 'FAIL a worker remained blocked after the pace window: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

LUNA_ADMIT_PACE_S=0
future_until="$(date -u -d '1 hour' +%Y-%m-%dT%H:%M:%SZ)"
printf 'LUNA_ADMIT_AVAIL_MB=4000\nLUNA_ADMIT_AVAIL_UNTIL=%s\nLUNA_ADMIT_PACE_S=0\n' "$future_until" > "$LUNA_GATE_HOME/engine.env"
unset LUNA_ADMIT_AVAIL_UNTIL
printf 'MemAvailable: 4096000 kB\n' > "$root/proc/meminfo"
if box_has_room 0 luna 2>"$root/future-floor.log"; then
  printf 'FAIL a raised admission floor with a future UNTIL was not applied\n'
  failures=$((failures + 1))
else
  printf 'PASS a raised admission floor with a future UNTIL is applied\n'
fi
rm -f -- "$LUNA_GATE_HOME/engine.env"
luna_reload_gate_env
LUNA_ADMIT_AVAIL_MB=4000 LUNA_ADMIT_PACE_S=0

LUNA_ADMIT_AVAIL_UNTIL="$(date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%SZ)"
if box_has_room 0 luna 2>"$root/expired-floor.log"; then
  if [[ "$(wc -l < "$root/expired-floor.log")" == 1 && "$(cat "$root/expired-floor.log")" == *'4000MB'* ]]; then
    printf 'PASS an expired raised admission floor falls back and logs its value\n'
  else
    printf 'FAIL an expired raised admission floor did not log one line naming its value\n'
    failures=$((failures + 1))
  fi
else
  printf 'FAIL an expired raised admission floor did not fall back to the default: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

unset LUNA_ADMIT_AVAIL_UNTIL
if box_has_room 0 luna 2>"$root/missing-floor-until.log"; then
  if [[ "$(wc -l < "$root/missing-floor-until.log")" == 1 && "$(cat "$root/missing-floor-until.log")" == *'4000MB'* ]]; then
    printf 'PASS a raised admission floor without UNTIL falls back and logs its value\n'
  else
    printf 'FAIL a raised admission floor without UNTIL did not log one line naming its value\n'
    failures=$((failures + 1))
  fi
else
  printf 'FAIL a raised admission floor without UNTIL did not fall back to the default: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

LUNA_ADMIT_AVAIL_MB=3000
if box_has_room 0 luna 2>"$root/default-floor.log"; then
  if [[ ! -s "$root/default-floor.log" ]]; then
    printf 'PASS an at-or-below-default admission floor needs no UNTIL\n'
  else
    printf 'FAIL an at-or-below-default admission floor logged an expiry\n'
    failures=$((failures + 1))
  fi
else
  printf 'FAIL an at-or-below-default admission floor without UNTIL was refused: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
LUNA_ADMIT_AVAIL_MB=3328

printf 'LUNA_ADMIT_AVAIL_MB=4000\nLUNA_ADMIT_AVAIL_UNTIL=%s\nLUNA_ADMIT_PACE_S=15\n' "$future_until" > "$LUNA_GATE_HOME/engine.env"
sleep 0.01
luna_reload_gate_env
if [[ "${LUNA_ADMIT_AVAIL_MB:-}" == 4000 && "${LUNA_ADMIT_AVAIL_UNTIL:-}" == "$future_until" && "${LUNA_ADMIT_PACE_S:-}" == 15 ]]; then
  printf 'PASS gate env reload applies configured floor and pace keys\n'
else
  printf 'FAIL gate env reload did not apply floor and pace keys\n'
  failures=$((failures + 1))
fi
rm -f -- "$LUNA_GATE_HOME/engine.env"
luna_reload_gate_env
luna_admission_floor_mb
if [[ ! -v LUNA_ADMIT_AVAIL_MB && ! -v LUNA_ADMIT_AVAIL_UNTIL && ! -v LUNA_ADMIT_PACE_S && "$LUNA_ADMISSION_FLOOR_MB" == 3328 ]]; then
  printf 'PASS deleting engine.env clears its floor, expiry and pace keys\n'
else
  printf 'FAIL deleting engine.env kept gate settings: floor=%s pace=%s\n' "$LUNA_ADMISSION_FLOOR_MB" "${LUNA_ADMIT_PACE_S:-unset}"
  failures=$((failures + 1))
fi
printf '\n' > "$LUNA_GATE_HOME/engine.env"
sleep 0.01
luna_reload_gate_env
luna_admission_floor_mb
if [[ ! -v LUNA_ADMIT_AVAIL_MB && ! -v LUNA_ADMIT_AVAIL_UNTIL && ! -v LUNA_ADMIT_PACE_S && "$LUNA_ADMISSION_FLOOR_MB" == 3328 ]]; then
  printf 'PASS removed floor and expiry keys restore the 3328MB default\n'
else
  printf 'FAIL removed gate env keys remained active: floor=%s pace=%s\n' "$LUNA_ADMISSION_FLOOR_MB" "${LUNA_ADMIT_PACE_S:-unset}"
  failures=$((failures + 1))
fi
printf 'MemAvailable: 4100000 kB\n' > "$root/proc/meminfo"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$root/proc/pressure/memory"
if box_has_room 0 luna || [[ "$BOX_ROOM_WHY" != *'needs 90s'* ]]; then
  printf 'FAIL removing the pace key did not restore the 90 second default: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
else
  printf 'PASS removing the pace key restores its 90 second default\n'
fi
rm -f -- "$LUNA_GATE_HOME/engine.env"
LUNA_ADMIT_AVAIL_MB=3328 LUNA_ADMIT_PACE_S=0

LUNA_ADMIT_PACE_S=90
admission_stamp="$LUNA_GATE_HOME/state/luna-admission.timestamp"
printf 'not-an-epoch\n' > "$admission_stamp"
if box_has_room 0 luna 2>"$root/unreadable-admission-stamp.log"; then
  if [[ "$(wc -l < "$root/unreadable-admission-stamp.log")" == 1 && "$(cat "$root/unreadable-admission-stamp.log")" == *'timestamp unreadable'* && "$(cat "$admission_stamp")" =~ ^[0-9]+$ ]]; then
    printf 'PASS an unreadable admission timestamp is replaced and logged once\n'
  else
    printf 'FAIL an unreadable admission timestamp did not produce one log line and a fresh stamp\n'
    failures=$((failures + 1))
  fi
else
  printf 'FAIL an unreadable admission timestamp blocked admission: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
printf '%s\n' "$(( $(date +%s) + 1000 ))" > "$admission_stamp"
if box_has_room 0 luna 2>"$root/future-admission-stamp.log"; then
  if [[ "$(wc -l < "$root/future-admission-stamp.log")" == 1 && "$(cat "$root/future-admission-stamp.log")" == *'timestamp is in the future'* && "$(cat "$admission_stamp")" =~ ^[0-9]+$ && "$(cat "$admission_stamp")" -le "$(date +%s)" ]]; then
    printf 'PASS a future admission timestamp is replaced and logged once\n'
  else
    printf 'FAIL a future admission timestamp did not produce one log line and a current stamp\n'
    failures=$((failures + 1))
  fi
else
  printf 'FAIL a future admission timestamp blocked admission: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

admission_finish_real="$(declare -f luna_admission_finish | sed '1s/^luna_admission_finish ()/luna_admission_finish_without_fixture ()/')"
eval "$admission_finish_real"
fixture_change_memory_before_locked_admission() {
  case "${LUNA_TEST_LOCKED_MEMORY_STATE:-}" in
    high-avg10) printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=12 avg60=0 avg300=0 total=0\n' > "$LUNA_PROC_PSI_MEMORY" ;;
    low-memavailable) printf 'MemAvailable: 3000000 kB\n' > "$LUNA_PROC_MEMINFO" ;;
  esac
}
luna_admission_finish() {
  fixture_change_memory_before_locked_admission
  luna_admission_finish_without_fixture "$@"
}
LUNA_ADMIT_PACE_S=0
printf 'MemAvailable: 8192000 kB\n' > "$root/proc/meminfo"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$root/proc/pressure/memory"
LUNA_TEST_LOCKED_MEMORY_STATE=high-avg10
if box_has_room 0 luna; then
  printf 'FAIL in-lock memory PSI full avg10=12 with avg60=0 was admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'memory PSI full avg10'* && "$BOX_ROOM_WHY" == *'>= 10'* ]]; then
  printf 'PASS in-lock memory PSI full avg10=12 with avg60=0 refuses\n'
else
  printf 'FAIL in-lock avg10 refusal did not name its rule: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
unset LUNA_TEST_LOCKED_MEMORY_STATE

printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$root/proc/pressure/memory"
LUNA_TEST_LOCKED_MEMORY_STATE=low-memavailable
if box_has_room 0 luna; then
  printf 'FAIL in-lock MemAvailable=3000 MB below the admission floor was admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'admission floor'* ]]; then
  printf 'PASS in-lock MemAvailable=3000 MB is checked against the admission floor\n'
else
  printf 'FAIL in-lock MemAvailable refusal did not name the floor: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi
unset LUNA_TEST_LOCKED_MEMORY_STATE
eval "$(declare -f luna_admission_finish_without_fixture | sed '1s/^luna_admission_finish_without_fixture ()/luna_admission_finish ()/')"
unset -f luna_admission_finish_without_fixture fixture_change_memory_before_locked_admission

make_n_scopes 6
printf 'max 100000\n' > "$root/cgroup/zf.slice/cpu.max"
printf 'LUNA_RUNS_HARD_CAP=6\nLUNA_ADMIT_AVAIL_MB=3328\nLUNA_ADMIT_PACE_S=0\n' > "$root/scheduler.engine.env"
_luna_gate_env_mtime=""
rm -f -- "$LUNA_GATE_HOME/state/luna-admission.timestamp"
if LUNA_RUNS_HARD_CAP=99 LUNA_MAX=99 LUNA_ENV_FILE="$root/scheduler.engine.env" box_has_room 0 luna; then
  printf 'FAIL engine.env hard run cap rejects six running workers: admitted\n'
  failures=$((failures + 1))
elif [[ "$BOX_ROOM_WHY" == *'runs 6/6'* ]]; then
  printf 'PASS engine.env hard run cap rejects six running workers: %s\n' "$BOX_ROOM_WHY"
else
  printf 'FAIL engine.env hard run cap refusal names the configured cap: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

make_n_scopes 0
rm -f -- "$root/cgroup/zf.slice/cpu.max"
lock_file="$LUNA_GATE_HOME/state/luna-admission.lock" stamp="$LUNA_GATE_HOME/state/luna-admission.timestamp"
for priority in normal hotfix; do
  if (
    export LUNA_PRIORITY=$priority LUNA_ENV_FILE="$root/no.env" LUNA_CPU_TARGET=90 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=60
    : > "$root/reads"
    host_mem_avail_mb() {
      if [[ ! -s "$root/reads" ]]; then echo 8192; else
        flock -n "$lock_file" true && echo unlocked >> "$root/reads"
        echo 500
      fi
      echo read >> "$root/reads"
    }
    ! box_has_room 0 luna && [[ "$BOX_ROOM_WHY" == 'host CPU 60% MemAvailable 500MB below OOM floor 1024MB' ]] && ! grep -q unlocked "$root/reads"
  ); then
    printf 'PASS %s start below 90%% CPU re-reads the OOM floor inside the admission lock\n' "$priority"
  else
    printf 'FAIL %s start below 90%% CPU admitted on the pre-lock memory reading\n' "$priority"
    failures=$((failures + 1))
  fi
done
printf 'MemAvailable: 3145728 kB\n' > "$root/proc/meminfo"
printf 'some avg10=20 avg60=0 avg300=0 total=0\nfull avg10=20 avg60=0 avg300=0 total=0\n' > "$root/proc/pressure/memory"
date +%s > "$stamp"
before=$(<"$stamp")
if LUNA_ENV_FILE="$root/no.env" LUNA_ADMIT_PACE_S=90 LUNA_CPU_TARGET=90 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=60 box_has_room 0 luna && [[ $(<"$stamp") == "$before" ]]; then
  printf 'PASS the OOM re-check adds no PSI or pace hold and writes no pace stamp\n'
else
  printf 'FAIL the OOM re-check held or paced a start below 90%% CPU: %s\n' "$BOX_ROOM_WHY"
  failures=$((failures + 1))
fi

(( failures == 0 )) || exit 1
