import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';

const args = process.argv.slice(2);
const details = args[0] === '--details';
const [bodyFile, repoDir] = args.slice(details ? 1 : 0);
const body = bodyFile === '-' ? readFileSync(0, 'utf8') : readFileSync(bodyFile, 'utf8');

const hostOwner = body.match(/^[ \t]*Host-only:[ \t]*(\S+)[ \t]*\r?$/mi)?.[1];
if (hostOwner && !details) {
  console.log(hostOwner);
  process.exit(0);
}

const pathPattern = /(?:^|[\s`"'([{<,;:])((?:~\/|\/|\.{1,2}\/)?\.?[A-Za-z0-9_+-]+(?:\.[A-Za-z0-9_+-]+)*(?:\/\.?[A-Za-z0-9_+-]+(?:\.[A-Za-z0-9_+-]+)*)+)(?=$|[\s`"')\]}>.,;:!? #])/gm;
const paths = [...new Set([...body.matchAll(pathPattern)].map((match) => match[1]))];
if (details && hostOwner) {
  console.log(JSON.stringify({ hostOwner, paths, existing: [] }));
  process.exit(0);
}
if (paths.length === 0) {
  if (details) console.log(JSON.stringify({ hostOwner: '', paths, existing: [] }));
  process.exit(0);
}

let existing;
try {
  execFileSync('git', ['-C', repoDir, 'rev-parse', '--verify', 'origin/main^{commit}'], { stdio: 'ignore' });
  existing = paths.filter((path) => {
    try {
      execFileSync('git', ['-C', repoDir, 'cat-file', '-e', `origin/main:${path.replace(/^\.\//, '')}`], { stdio: 'ignore' });
      return true;
    } catch {
      return false;
    }
  });
} catch {
  console.error('roadmap: could not read origin/main');
  process.exit(1);
}

if (details) {
  console.log(JSON.stringify({ hostOwner: hostOwner ?? '', paths, existing }));
  process.exit(0);
}

if (paths.length === 0 || existing.length > 0) process.exit(0);
console.error(`roadmap: refusing to create issue; no named paths exist on origin/main: ${paths.join(', ')}; split the host half to its owner`);
process.exit(64);
