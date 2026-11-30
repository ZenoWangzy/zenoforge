# Target attributes for size admission
<!-- adr-header v1 -->
> **Status:** accepted
> **Decision:** Size admission excludes changed paths marked `linguist-generated` by the target branch and records their changed lines separately from counted lines.
> **Do not:** Read the candidate branch's `.gitattributes` to classify its own diff; a branch must not lower its own size by adding an attribute.
> **Rejected:** Count all changed lines, because generated files add review noise without adding source a reviewer must read; trust the candidate's attributes, because that lets the candidate define its own admission count.
> **Consequences:** Admission checks attributes from the target ref with `git check-attr --source`; without a target attribute the existing count stays unchanged, and size-recut evidence carries a separate generated-line count.
> **Terms:** size admission, generated path, target branch, `linguist-generated`
