# Scheduler fork census

On Linux, run one scheduler command under the census and append its record to the scheduler log:

```bash
python3 engine/mac-autopilot/scheduler-fork-census.py \
  --record "$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log" -- \
  bash engine/mac-autopilot/scheduler.sh
```

The command requires `strace` and permission to trace its child processes. It follows forks, vforks, and clones, excludes threads, and assigns each new process to the phase in which its parent was started. Nested scheduler phases take their own attribution. Processes outside a marked phase are counted as `unattributed`. Descendants of a worker launched through `worker_scope_launch` are excluded; other detached jobs can still appear.

Each completed phase also reports the scheduler's existing CPU measurement: the shell's CPU time and the CPU of children it has waited for. When a child crosses a phase boundary, the originating phase and any later phase that reaps it report unknown CPU because the wait can charge that child's time to the wrong phase. The raw value remains visible as `waited_cpu` and is not an exact phase total. A phase interrupted before its closing mark also reports unknown CPU. Tracing changes runtime, so compare process counts with an equivalent workload and use cgroup measurements without tracing for production CPU acceptance.

When the traced command exits, the tracer detaches any remaining descendants and records the work observed through that point. A detached phase still running then has unknown CPU.
