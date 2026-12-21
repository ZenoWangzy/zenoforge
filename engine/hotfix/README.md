# Hotfix lane

The lane ships hotfixes as images: PR → merge → `hf-release.sh` rebuilds only the affected service image under its immutable merge-SHA tag → deploy that one service → real-user acceptance (验收用户 WebUI or 维护者 WeChat). The image lane is the default for hotfixes. `hf-apply-runtime-dist.sh` provides a guarded dist install for fleet-gateway, channel-gateway and employee-runtime when the source diff stays within runtime artifacts.

- `hf-start.sh <issue> <slug> <brief-file>` creates a locked worktree and starts a priority worker with the delivery footer.
- `prepush-gates.sh [commit]` runs the PR gates against the candidate commit; the pre-push hook blocks hotfix pushes on failure.
- `hf-pr.sh [gh pr create options]` requires a hotfix branch and creates a labeled PR.
- `hf-merge.sh <pr-number>` and `hf-merge.sh --image-lane <pr-number> <anchor-issue>` (PR first, then the anchor issue) require the label and every check in `required-pr-checks.json` before using the hotfix squash subject. Plain `hf-merge.sh` (the container-patch fallback) also requires 验收用户 acceptance evidence for the current PR head and the `Hotfix acceptance evidence` check. `--image-lane` moves that gate to after the deploy: no pre-merge acceptance record, and the merged SHA is handed to `hf-release.sh` immediately in a detached `zf-hf-release-<pr>` unit, so an image-lane PR cannot sit merged but undeployed.
- `hf-install-gate.sh <pr-number>` requires green main CI containing the merge. It applies to the image lane (`hf-release.sh`) only: `hf-apply-dist.sh` and `hf-apply-hook.sh` installs go live from the reviewed fix head and never wait for merge or CI. Refusal exits 3.
- `hf-apply-runtime-dist.sh <service> <sha> <tag>` builds the service release Dockerfile stage, saves a tagged backup of the target container files and release-drift registry snapshot, installs its runtime artifacts, then waits for `scripts/ops/restart-when-idle.sh` before restarting each target; that helper runs the service readiness check. `hf-apply-runtime-dist.sh --restore <tag>` restores the saved container files and registry snapshot.
- `hf-accept.sh` runs the configured acceptance command or the legacy pack fallback. For `HF_ACCEPT_SET=demo`, set `HF_HARNESS_SHA` to the harness repository's full HEAD SHA. Neither the selected repository nor an explicitly set `VECTA_REPO_DIR` may resolve to the live `$AGENT_HOME/checkout`, including through symlinks. For any other acceptance set, a supplied `HF_HARNESS_SHA` must also match HEAD. Refusals exit 3 and are recorded as `<set>-refused`, so they do not count as demo runs in `hf-demo-gate.sh`.
- `hf-stale.sh` exits 1 and lists open hotfix PRs with no push for `HF_STALE_MINUTES` (default 30); the supervisor alert tick runs it so stalled hotfix work cannot sit unowned.
- `hf-source-check.sh <file>...` refuses any file that is not a blob in origin/main or an open hotfix PR head (no anonymous live code).

`hf-live-age.sh` combines apply acceptance events from `$AGENT_HOME/hotfix-live.jsonl` with engine patch rows from `$ZF_HOTFIX_STATE/ledger.tsv`. It groups both ledgers by PR, uses the earliest timestamp as the live time, and reports the matching row count. The default warning limit is the nearest-rank p90 of merged PR live-to-merge durations; the escalation limit defaults to twice that value. `HF_LIVE_WARN_MIN` and `HF_LIVE_ESCALATE_MIN` can override those limits. After the warning limit it prints an alert; after escalation it prints a queue-first suggestion for an open PR or a retire suggestion for a closed PR. It prints suggestions without editing the merge queue. Run it with `bash engine/hotfix/hf-live-age.sh`.

Every hotfix PR body must carry exactly one structured acceptance record:

```html
<!-- vecta-hotfix-acceptance:start -->
{
  "schema": "example.hotfix-acceptance/v1",
  "status": "pending",
  "accepted_by": "",
  "accepted_head_sha": "",
  "evidence": ""
}
<!-- vecta-hotfix-acceptance:end -->
```

After 验收用户 accepts the production hotfix, set `status` to `passed`, `accepted_by` to `验收用户`, `accepted_head_sha` to the exact current PR head SHA, and `evidence` to the acceptance evidence. The check runs again when the PR body is edited and rejects a record for an older head. `hf-merge.sh` revalidates the record and check results at merge time (plain mode, the container-patch fallback); in `--image-lane` mode 验收用户 accepts after the deploy and the record is completed then, while an acceptance that could not run for environment reasons leaves the hotfix 未验收 (see `hf-release.sh`). Before an install, `hf-install-gate.sh` requires the merged SHA (or a later main SHA containing it) to have a successful `Postsubmit validate` job.
- `hf-release.sh <pr-number> <anchor-issue>` is that image lane: it refuses to start while any `zf-release-*` unit is active (head is the sole release scheduler; the shared `vecta-release-batch` unit and run-release's own lock also refuse a race), waits for `hf-install-gate.sh` (green main CI containing the merge; `HF_RELEASE_GATE_WAIT_SECONDS`, default 2 h), then starts `run-release.sh` at the PR's merge SHA in the `vecta-release-batch` unit. The existing path rebuilds only the images `changed-images.mjs` maps from the diff, deploys them by SHA, captures drift, and runs acceptance. The head gets one supervisor-inbox line on start and one on end; if post-deploy acceptance could not run for environment reasons (ledger signature `env:production-e2e:runner`), the hotfix stays 未验收 and the hotfix owner (zf-57) is told on the first occurrence, without waiting for a repeat.

- `hf-brief-lint.sh <brief>` runs inside `hf-start.sh`: a worker brief needs 12+ lines, a Done-when line, file paths and a test command.
- `hf-worker-stuck.sh` lists live workers past `HF_WORKER_BUDGET_MIN` (45) with no commit and no change; `hf-stale.sh` runs it and, when the pack provides it, `hf-infra-probe.sh` (every 30 min) on the alert tick.

`hf-supersede.sh [--dry-run] <remote-registry> <pr> <main-sha>` reads `apply_dist` from the target repository's `hotfix.json`; `hf-apply-dist.sh` uses the same target block. Both commands refuse with `missing target configuration: apply_dist` when that block is absent. `engine/hotfix.json` contains blank placeholders and no target repository paths or product defaults. The commands check ancestry, check out the main SHA and run `apply_dist`'s install and build in its configured repository on this host, then ship only the built dist tarball to its configured host (`host`/`host_env`) and compare every matching live file there over `ssh` and `docker exec`. The registry argument is a shell-safe absolute path on that host. Identical file rows become `container<TAB>path<TAB>carried_by=<full-sha><TAB>copy`; different or missing build files remain PR rows and cause exit 3. An unreadable live file aborts without editing. A non-dry run that changes rows makes one timestamped backup beside the registry; dry run makes no registry or backup changes. The product release-drift resolver must support `carried_by` before using this command. Stop other registry writers and release operations during the run: the change check detects many concurrent edits, but is not a shared lock. The existing copy field is retained and the release capture still verifies it against live content.
