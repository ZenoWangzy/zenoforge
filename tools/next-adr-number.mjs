import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ADR_PATH = /^docs\/adr\/(\d{4})-[^/]+\.md$/;

export function adrNumber(filename) {
  return ADR_PATH.exec(filename)?.[1] ?? null;
}

function addedFilename(file) {
  if (typeof file === 'string') return file;
  const changeType = file.changeType ?? file.status;
  if (changeType && changeType.toLowerCase() !== 'added') return null;
  return file.path ?? file.filename ?? null;
}

export function nextAdrNumber({ mainFiles, openPullRequests }) {
  const mainNumbers = mainFiles.map(adrNumber).filter(Boolean);
  const openPrNumbers = openPullRequests.flatMap(({ files = [] }) => files.map(addedFilename).map(adrNumber));
  const highest = [...mainNumbers, ...openPrNumbers]
    .filter(Boolean)
    .reduce((current, number) => Math.max(current, Number(number)), 0);
  return String(highest + 1).padStart(4, '0');
}

function gitLines(args) {
  return execFileSync('git', args, { encoding: 'utf8' }).split(/\r?\n/).filter(Boolean);
}

function openPullRequests() {
  const output = execFileSync('gh', [
    'pr', 'list', '--state', 'open', '--limit', '1000', '--json', 'files',
  ], { encoding: 'utf8' });
  return JSON.parse(output);
}

function main() {
  const mainFiles = gitLines(['ls-tree', '-r', '--name-only', 'origin/main', '--', 'docs/adr/']);
  process.stdout.write(`${nextAdrNumber({ mainFiles, openPullRequests: openPullRequests() })}\n`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main();
