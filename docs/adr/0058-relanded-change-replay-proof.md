# Re-landed changes require replayed escape-test proof
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** A change restored after a main revert must name a changed, registered `escape-test` that passes on current main and reports `caught` when the original change is replayed after the revert.
> **Do not:** Admit a re-land based only on a green suite or a replay that lacks a registered escape-test.
> **Rejected:** Accept a test that stays green through replay, because it does not show that the test detects the original failure.
> **Consequences:** The PR self-check reads source-PR and revert metadata before running the selected escape-test through the replay harness; unavailable metadata defers this rule.
> **Terms:** re-land, main revert, escape-test, replay proof
