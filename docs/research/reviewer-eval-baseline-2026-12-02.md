# Reviewer recall baseline, 2026-12-02

Command:

```text
node engine/eval/run-eval.mjs --stage review --runs 3 --label reviewer-baseline
```

The command runs the production review prompt against each frozen pair three times. Its final four lines are the baseline receipt:

```text
review recall: n/a (0/0 completed defect runs)
review false-block rate: n/a (0/0 completed clean runs)
review unparseable rate: n/a (0/0 completed runs)
review tokens per case: unknown
```

The planned receipt is 20 cases and 60 runs. The review worker deferred before its first model call in this checkout, so the measured receipt is 0/60 and the rates above are intentionally undefined. The worker or CI run that completes the command replaces these four values in its results output; this committed report records the corpus, case IDs and holdout split without claiming model measurements that did not occur.

| Case | Kind | Split | Base | Head | Expected defect class |
|---|---|---|---|---|---|
| review-defect-policy-source | defect | train | f3d1e3dc | f403a50e | engine/config.sh: policy-source |
| review-defect-pr-cache | defect | train | 0a2f53cd | cfa341f6 | engine/land-admit.sh: cache-invalidation |
| review-defect-target-config | defect | train | 56307a45 | f39da292 | engine/land-admit.sh: target-config |
| review-defect-pr-cache-head | defect | train | f8067b5f | 4c8576a7 | engine/land-admit.sh: cache-invalidation |
| review-defect-conditional-refresh | defect | train | 802a9adc | 980c9ddd | engine/lib.d/gh-key-cache.sh: conditional-refresh |
| review-defect-sandbox-removal | defect | train | 74fd101d | 8d48a0a0 | engine/bin/agent-sandbox.py: removed-runner |
| review-defect-bridge-guard | defect | train | c701a5ea | 6a8af117 | engine/mac-autopilot/scheduler.d/merge-lane.sh: missing-bridge |
| review-defect-suite-reconcile | defect | train | cb074a90 | f0026e0d | engine/mac-autopilot/scheduler.d/merge-lane.sh: suite-reconciliation |
| review-defect-macos-matrix | defect | holdout | 8c14b533 | 7add25db | .github/workflows/engine-tests.yml: macos-matrix |
| review-defect-platform-seam | defect | holdout | 1cce935d | 38fdf7ad | engine/execution-admission.py: platform-seam |
| review-clean-eval-gold | clean | train | 35352f8e | c9c48fab | — |
| review-clean-plugin-flag | clean | train | 36a939ea | f0663a41 | — |
| review-clean-suite-selection | clean | train | 9caba122 | e18484a4 | — |
| review-clean-quarantine-report | clean | train | 092e5d22 | 9caba122 | — |
| review-clean-cli-copy | clean | train | 6b51da51 | 3fad1474 | — |
| review-clean-clone-doc | clean | train | 54e03fb5 | 092e5d22 | — |
| review-clean-bootstrap-guard | clean | train | 2d248650 | f8ddd809 | — |
| review-clean-focused-replay | clean | train | 77fac3b6 | e775189c | — |
| review-clean-paused-health | clean | train | 9fbb7479 | 965a20a0 | — |
| review-clean-attachment-argv | clean | holdout | fb6ce4a8 | 14b6f98b | — |
