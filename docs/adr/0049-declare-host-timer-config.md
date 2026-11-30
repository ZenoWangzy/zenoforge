# Declare host timer configuration
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** A host declares timer lists and unit files as configuration by listing their host-ops-relative paths in `config-files.list`; declared files take precedence over target, pack, and engine copies.
> **Do not:** infer that an engine executable is configuration from its host-ops location or declaration; stale engine code must continue to lose to its built copy.
> **Rejected:** Treating every host-ops file as an override, because stale executable copies would hide fixes in the built engine.
> **Consequences:** Hosts that want their timer definitions to override other layers maintain an explicit file list. Undeclared timer files use the existing target, pack, and engine order, with the host file as the last fallback when no other copy exists. An undeclared host-only unit installs only when its destination does not already exist.
> **Terms:** host-ops, timer configuration, engine code, stale-copy guard
