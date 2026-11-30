# 0060 Keep the desired engine pin in host state
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** `zf-auto-pin` writes the desired Zenoforge commit SHA to `$AGENT_HOME/engine-pin`. Convergence reads that host-owned value while `engine-live` remains the active version and rollback pointer. Candidate land preflight reads the candidate config's SHA directly so host state cannot mask the commit under review. A per-SHA config snapshot keeps candidate build inputs available after the repository checkout advances. The `build.json` fallback remains supported for engine identifiers that are safe single path components, while host pin writes require a commit SHA. A legacy direct-main `--land` call writes the same host state, and a restarted daemon converges any desired pin that differs from the active version.
> **Do not:** add a pin commit to VectA main, treat the desired SHA as the active SHA before evaluation, or remove the `build.json` fallback for hosts without an external pin file.
> **Rejected:** keeping each pin as a VectA commit, because those commits block work in the shared checkout; switching `engine-live` before the existing evaluation and canary gates, because that skips their safety checks.
> **Consequences:** pin preparation and engine evaluation remain in the existing flow. Operators can read the active SHA from the `engine-versions` entry selected by `engine-live` and roll it back by moving that link as before.
> **Terms:** engine pin, desired pin, active pin, `engine-live`, `engine-pin`

See [issue #2136](https://github.com/ZenoWangzy/zenoforge/issues/2136). Argo CD's [cluster bootstrapping pattern](https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-bootstrapping/) is prior art for keeping deployment selection in declarative host state.
