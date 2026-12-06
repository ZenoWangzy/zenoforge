import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const SHA = /^[0-9a-f]{40}$/;

function isAncestor(baseSha, headSha, repoDir) {
  try {
    execFileSync('git', ['-C', repoDir, 'merge-base', '--is-ancestor', baseSha, headSha], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

export function mainCiSelectionBase(headSha, response, repoDir = process.cwd()) {
  if (!SHA.test(headSha) || !response || !Array.isArray(response.workflow_runs)) return null;
  const runs = response.workflow_runs
    .filter((run) => run?.event === 'push'
      && run.head_branch === 'main'
      && run.status === 'completed'
      && run.conclusion === 'success'
      && SHA.test(run.head_sha ?? ''))
    .sort((left, right) => String(right.created_at ?? '').localeCompare(String(left.created_at ?? ''))
      || Number(right.id ?? 0) - Number(left.id ?? 0)
      || Number(right.run_attempt ?? 0) - Number(left.run_attempt ?? 0));

  return runs.find((run) => isAncestor(run.head_sha, headSha, repoDir))?.head_sha ?? null;
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  let baseSha = null;
  try {
    baseSha = mainCiSelectionBase(process.argv[2] ?? '', JSON.parse(readFileSync(0, 'utf8')));
  } catch {}
  process.stdout.write(`${baseSha ?? 'full'}\n`);
}
