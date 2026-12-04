# Practice fragments

Add one uniquely named Markdown file per practice, such as `issue-1234-feature.md`. The file contains a single three-column table row: practice, enforcement, and source. Use links relative to this directory; an ADR link is `../../adr/issue-1234-feature.md`.

Read these fragments directly from the default branch; readers do not need to run the renderer. The CI test renders the combined table in memory and checks every fragment. Do not copy rendered rows into `docs/agents/practices.md`, so fragment changes stay independent.
