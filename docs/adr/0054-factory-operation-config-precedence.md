# Factory operation config follows host ownership
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Preserve the explicit `HAND_PRIORITY_STATE` override; otherwise resolve hand priority, scheduling policy, and ROI prices from the operator host file first, then the engine default. Do not read target copies for these values because #2024 classifies the three files as factory operations.
> **Do not:** Let a target `.zenoforge/` copy change hand priority, scheduling policy, or ROI prices.
> **Rejected:** Keep target-first resolution because a target repository does not own the factory operations that execute its work.
> **Consequences:** `zf_factory_config_file` is separate from the general target-first `zf_config_file`; each reader uses the operation-specific resolver, while product-owned settings keep their existing target path. Enqueue, resume, and admission continue to read one shared hand-priority state.
> **Terms:** factory-operation config, hand priority, scheduling policy, ROI prices, host file, engine default, target config
