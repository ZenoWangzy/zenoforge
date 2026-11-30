import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

const root = process.cwd();
const cacheReverts = ['d4183450a', 'aaa8a9eea'];

function sourceFor(path) {
  const probe = process.env.ZF_REVERT_PROBE_COMMIT ?? '';
  return cacheReverts.some((prefix) => probe.startsWith(prefix))
    ? execFileSync('git', ['show', `${probe}^:${path}`], { encoding: 'utf8' })
    : readFileSync(join(root, path), 'utf8');
}

function generatedCases() {
  let seed = 2096;
  const next = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  };
  const nextSha = () => {
    let sha = '';
    for (let part = 0; part < 5; part += 1) sha += next().toString(16).padStart(8, '0');
    return sha;
  };
  return Array.from({ length: 12 }, (_, group) => {
    const repo = `owner-${group}/repo-${group}`;
    const alternateRepo = `other-${group}/repo-${group}`;
    const pr = String(200 + group);
    const alternatePr = String(1200 + group);
    const sha = nextSha();
    const alternateSha = nextSha();
    return [
      [repo, pr, sha],
      [alternateRepo, pr, sha],
      [repo, alternatePr, sha],
      [repo, pr, alternateSha],
    ].map(([caseRepo, casePr, caseSha], variant) => ({
      repo: caseRepo,
      pr: casePr,
      sha: caseSha,
      expected: `src/${group}/variant-${variant}/head-${caseSha.slice(0, 12)}.ts`,
    }));
  }).flat();
}

function parseCalls(path) {
  const fields = readFileSync(path).toString('utf8').split('\0');
  const calls = [];
  let offset = 0;
  while (offset < fields.length - 1) {
    const count = Number(fields[offset++]);
    calls.push(fields.slice(offset, offset + count));
    offset += count;
  }
  return calls;
}

function runProperty(mode, fixture, cases) {
  const engine = join(fixture, 'engine');
  const source = join(engine, 'land-admit.sh');
  const cache = join(engine, 'lib.d', 'gh-key-cache.sh');
  const caseFile = join(fixture, `${mode}.cases`);
  const logFile = join(fixture, `${mode}.gh-log`);
  const countFile = join(fixture, `${mode}.gh-count`);
  const cacheDir = join(fixture, `${mode}.cache`);
  writeFileSync(logFile, '');
  writeFileSync(countFile, '0');
  const encoded = [];
  for (const [index, item] of cases.entries()) {
    const flat = join(fixture, `${mode}-${index}.flat`);
    const pages = join(fixture, `${mode}-${index}.pages`);
    writeFileSync(flat, `${item.expected}\n`);
    writeFileSync(pages, `${JSON.stringify([{ filename: item.expected }])}\n`);
    encoded.push(item.repo, item.pr, item.sha, item.expected, flat, pages);
  }
  writeFileSync(caseFile, `${encoded.join('\0')}\0`);
  const script = `
set -euo pipefail
source "$1"
if [[ "$2" == cache ]]; then source "$3"; fi
GH_KEY_CACHE_DIR="$7"
export GH_KEY_CACHE_DIR
GH_LOG="$5"
GH_COUNT="$6"
GH_CALLS=0
export GH_LOG GH_COUNT
land_candidate_eval_admission_check() { [[ "\${2:-}" == "$EXPECTED_PATH" ]]; }
gh() {
  local arg has_jq=0 has_file=0
  GH_CALLS=$((GH_CALLS + 1))
  printf '%s' "$GH_CALLS" > "$GH_COUNT"
  printf '%s\\0' "$#" >> "$GH_LOG"
  printf '%s\\0' "$@" >> "$GH_LOG"
  for arg in "$@"; do
    [[ "$arg" == --jq ]] && has_jq=1
    [[ "$arg" == *'/pulls/'*'/files?per_page=100' ]] && has_file=1
  done
  (( has_file == 1 )) || return 88
  if (( has_jq == 1 )); then cat "$GH_FLAT_RESPONSE"; else cat "$GH_PAGES_RESPONSE"; fi
}
exec 9< "$4"
while IFS= read -r -d '' repo <&9; do
  IFS= read -r -d '' pr <&9
  IFS= read -r -d '' sha <&9
  IFS= read -r -d '' EXPECTED_PATH <&9
  IFS= read -r -d '' GH_FLAT_RESPONSE <&9
  IFS= read -r -d '' GH_PAGES_RESPONSE <&9
  land_pr_prompt_byte_budget_check "$pr" "$sha" "$repo"
  land_pr_prompt_byte_budget_check "$pr" "$sha" "$repo"
done
`;
  const result = spawnSync('bash', ['-c', script, 'bash', source, mode, cache, caseFile, logFile, countFile, cacheDir], {
    cwd: fixture,
    encoding: 'utf8',
  });
  return { result, calls: parseCalls(logFile) };
}

test('property: PR file-list caching is optional and scoped by repository, PR, and head SHA', () => {
  const fixture = mkdtempSync(join(tmpdir(), 'land-admit-cache-property-'));
  try {
    mkdirSync(join(fixture, 'engine', 'lib.d'), { recursive: true });
    writeFileSync(join(fixture, 'engine', 'land-admit.sh'), sourceFor('engine/land-admit.sh'));
    writeFileSync(join(fixture, 'engine', 'lib.d', 'gh-key-cache.sh'), readFileSync(join(root, 'engine/lib.d/gh-key-cache.sh')));
    execFileSync('git', ['init', '-q', '-b', 'main', fixture]);

    const cases = generatedCases();
    const uncached = runProperty('direct', fixture, cases);
    assert.equal(uncached.result.status, 0, uncached.result.stderr || uncached.result.stdout);
    assert.equal(uncached.calls.length, cases.length * 2);
    for (const [index, item] of cases.entries()) {
      const pair = uncached.calls.slice(index * 2, index * 2 + 2);
      for (const args of pair) {
        assert.ok(args.includes('--repo'));
        assert.ok(args.includes(item.repo));
        assert.ok(args.includes(`repos/{owner}/{repo}/pulls/${item.pr}/files?per_page=100`));
      }
    }

    const cached = runProperty('cached', fixture, cases);
    assert.equal(cached.result.status, 0, cached.result.stderr || cached.result.stdout);
    assert.equal(cached.calls.length, cases.length);
    for (const [index, item] of cases.entries()) {
      const args = cached.calls[index];
      assert.ok(args.includes(`repos/${item.repo}/pulls/${item.pr}/files?per_page=100`));
    }
  } finally {
    rmSync(fixture, { recursive: true, force: true });
  }
});
