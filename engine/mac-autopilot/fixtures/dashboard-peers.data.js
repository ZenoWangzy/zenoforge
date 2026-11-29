window.DASH = {
  coordination: {
    enabled: true,
    status_readable: true,
    claims_readable: true,
    claims: [{ key: "issue-2718", issue: 2718, stage: "implement", owner_kind: "scheduler-worker" }],
    peers: [
      { host: "peer-live", state: "live", age_s: 30, draining: false, claims: [] },
      { host: "peer-stale", state: "stale", age_s: 300, draining: false, claims: [] },
      { host: "peer-unreadable", state: "unreadable", claims: [] }
    ]
  }
};
