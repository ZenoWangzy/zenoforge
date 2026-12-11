export const openFindingLint = {
  classTag: 'open-formal-finding-without-issue',
  mode: 'enforce',
  alternative: 'open an issue and cite it here, or mark the finding fixed with its PR',
};

export const formalDocPath = (file) => /^engine\/formal\/[^/]+\/(?:README|SKILL)\.md$/.test(file);

const openHeading = /^(#{1,6})[ \t]+(.*\bfindings?\b.*\(open\b.*)$/i;
const fence = /^ {0,3}(?:```|~~~)/;
const anyHeading = /^(#{1,6})[ \t]+\S/;
const issueNumber = /(?:^|[^#\w])#[1-9][0-9]*\b/;

export function openFindingFailures(files, readSource) {
  const failures = [];
  for (const file of files.filter(formalDocPath)) {
    let source;
    try {
      source = readSource(file);
    } catch {
      continue;
    }
    const lines = source.split(/\r?\n/);
    // shortcut: a fence closes on any fence line, not a matching one; upgrade if docs nest fences
    let inFence = false;
    const heading = lines.map((line) => {
      if (fence.test(line)) inFence = !inFence;
      return inFence || fence.test(line) ? null : anyHeading.exec(line);
    });
    lines.forEach((line, index) => {
      const open = heading[index] && openHeading.exec(line);
      if (!open) return;
      let end = index + 1;
      while (end < lines.length) {
        const next = heading[end];
        if (next && next[1].length <= open[1].length) break;
        end += 1;
      }
      if (!lines.slice(index, end).some((row) => issueNumber.test(row))) {
        failures.push(`${file}:${index + 1} open finding "${open[2].trim()}" cites no issue number (#<n>)`);
      }
    });
  }
  return failures;
}
