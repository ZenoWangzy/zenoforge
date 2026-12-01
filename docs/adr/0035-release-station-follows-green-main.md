# Release station follows green main
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** When a release workflow is configured, the delegated release slice dispatches the newest first-parent main commit after the current deployment with a successful exact-SHA Postsubmit verdict.
> **Do not:** Require an awaiting-release ticket to discover the next batch, or treat a skipped, pending, failed, or unreadable Postsubmit verdict as success.
> **Rejected:** Selecting batches only from factory-owned issues; session merges can then wait indefinitely despite a green main.
> **Terms:** release station, Postsubmit, deployment, first-parent history

The configured workflow and the existing release execution lock serialize deployment. The station also waits for any active release unit or workflow and records a dispatch before calling GitHub, so a later tick cannot blindly send it again. It uses the latest successful deployment record as its baseline and preserves release holds and quarantine admission.

The station keeps a bounded cache of terminal Postsubmit verdicts keyed by commit SHA. Completed green and red verdicts are reusable; pending, unknown, and unreadable results are not cached and stop the scan before an older green commit can be selected. Each scan removes entries outside the deployed-to-main range.

The workflow is `.release.infraReleaseWorkflow` when specified; otherwise its name is derived from `.release.deployHost`. Repositories without workflow settings retain the existing ticket-based selector. Partial or invalid settings stop the release slice.

Sources: [issue #1972](https://github.com/ZenoWangzy/zenoforge/issues/1972), [GitHub Actions workflow dispatch](https://docs.github.com/en/rest/actions/workflows#create-a-workflow-dispatch-event)
