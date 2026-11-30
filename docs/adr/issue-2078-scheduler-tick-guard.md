# Keep one full scheduler tick in flight
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Loop-launched and direct full scheduler ticks take the same nonblocking process-owned record lock for the whole tick. A competing full tick returns 75; the loop follows its existing retry cadence. The lock survives exec but is not inherited on fork, so it ends with the full tick even when detached children remain.
> **Do not:** use the ledger lock for this purpose or pass the full-tick lock into detached workers and stations.
> **Rejected:** Rely on the ledger lock or the bounded startup wait alone. A full tick yields the ledger lock between phases, and the startup wait eventually expires while an older tick can still be running.
> **Consequences:** Independent refill, dispatch, harvest, and other stations continue on their own locks. On Linux, a best-effort process check for old full ticks runs once per engine version. It recognizes the live scheduler path and scheduler scripts in the same checkout or engine-versions tree; other legacy invocation forms and non-Linux systems require the previous tick to finish before restart.
> **Terms:** unit loop, full tick, scheduler lock, timeout, detached worker, station

See [issue #2078](https://github.com/ZenoWangzy/zenoforge/issues/2078).

[POSIX record locks](https://man7.org/linux/man-pages/man2/fcntl_locking.2.html) remain with the process across exec and are released when it exits; a forked child does not inherit them.

The intake index keeps a hard link to the view in the existing per-tick cache directory. It reuses the index only while the live view has the same file identity and is newer than the ledger. Atomic replacement of either file therefore invalidates the index without starting `stat` for every issue. If the link cannot be made, the existing metadata check remains the fallback.
