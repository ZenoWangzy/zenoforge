import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';

const [bodyFile, repoDir] = process.argv.slice(2);
const body = readFileSync(bodyFile, 'utf8');

const hostOwner = body.match(/^[ \t]*Host-only:[ \t]*(\S+)[ \t]*\r?$/mi)?.[1];
if (hostOwner) {
  console.log(hostOwner);
  process.exit(0);
}

const pathPattern = /(?:^|[\s`"'([{<,;:])((?:~\/|\/|\.{1,2}\/)?[A-Za-z0-9_.+-]+(?:\/[A-Za-z0-9_.+-]+)*\/[A-Za-z0-9_.+-]+\.[A-Za-z0-9_-]+)(?=$|[\s`"')\]}>.,;:!? #])/gm;
const paths = [...new Set([...body.matchAll(pathPattern)].map((match) => match[1]))];
if (paths.length === 0) process.exit(0);

let tracked;
try {
  tracked = new Set(execFileSync('git', ['-C', repoDir, 'ls-tree', '-r', '--name-only', '-z', 'origin/main'], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  }).split('\0'));
} catch {
  console.error('roadmap: refusing to create issue; could not read origin/main');
  process.exit(1);
}

if (paths.some((path) => tracked.has(path.replace(/^\.\//, '')))) process.exit(0);
console.error(`roadmap: refusing to create issue; no named paths exist on origin/main: ${paths.join(', ')}; split the host half to its owner`);
process.exit(64);
