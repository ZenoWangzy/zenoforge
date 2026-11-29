# Practice fragments

Add one uniquely named Markdown file per practice, such as `issue-1234-feature.md`. The file contains a single three-column table row: practice, enforcement, and source. Use links relative to this directory; an ADR link is `../../adr/issue-1234-feature.md`.

Run `node tools/render-indexes.mjs practices` to read the complete table. `engine/practices-index.test.mjs` checks fragment links and enforcement together with the existing practices.
