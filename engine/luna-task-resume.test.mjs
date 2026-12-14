import assert from 'node:assert/strict';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { writeTaskRecord, writeTransitionRecords } from './task-state.mjs';

const engine = fileURLToPath(new URL('.', import.meta.url));
const root = mkdtempSync(join(tmpdir(), 'luna-task-resume-'));
const home = join(root, 'home');
const agentHome = join(root, 'agent');
const bin = join(root, 'bin');
const capture = join(root, 'capture');
const scratch = join(root, 'scratch');
const worktree = join(root, 'worktree');
const prompt = join(root, 'prompt.md');
const meminfo = join(root, 'meminfo');
const pressure = join(root, 'pressure');
mkdirSync(home, { recursive: true });
mkdirSync(agentHome, { recursive: true });
mkdirSync(bin, { recursive: true });
mkdirSync(capture, { recursive: true });
mkdirSync(worktree, { recursive: true });
writeFileSync(meminfo, 'MemAvailable: 6144000 kB\n');
writeFileSync(pressure, 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n');
writeFileSync(prompt, 'Issue: #596\nContinue the stored task.\n');

const stub = (name, source) => {
  const path = join(bin, name);
  writeFileSync(path, `#!/usr/bin/env bash\n${source}\n`);
  chmodSync(path, 0o755);
};

stub('systemd-run', '[[ -z "${SYSTEMD_RUN_MARKER:-}" ]] || : > "$SYSTEMD_RUN_MARKER"\nwhile (($#)); do [[ "$1" == -- ]] && { shift; exec "$@"; }; shift; done; exit 90');
stub('systemctl', 'exit 0');
stub('pgrep', 'exit 1');
stub('sleep', 'exit 0');
stub('codex', 'set -euo pipefail\ncat > "$TASK_RESUME_CAPTURE_DIR/$LUNA_INVOCATION"\n[[ "$LUNA_INVOCATION" != killed ]] || kill -KILL "$$"');

const env = {
  ...process.env,
  HOME: home,
  AGENT_HOME: agentHome,
  ZF_HOME: agentHome,
  ZF_ENGINE_DIR: engine,
  ZF_WORKER_HOST: 'local',
  WORKER_SCRATCH_ROOT: scratch,
  LUNA_SLOTS: join(root, 'slots'),
  LUNA_WORKER_SLICE_DIR: join(root, 'no-slice'),
  LUNA_PROC_MEMINFO: meminfo,
  LUNA_PROC_PSI_MEMORY: pressure,
  LUNA_MIN: '1',
  LUNA_MAX: '10',
  LUNA_AGE_ADMIT_SECONDS: '0',
  LUNA_ADMIT_AVAIL_MB: '1',
  LUNA_ADMIT_PACE_S: '0',
  LUNA_CPU_TARGET: '101',
  CODEX_HOME: join(home, '.codex'),
  TASK_RESUME_CAPTURE_DIR: capture,
  TMPDIR: root,
  ZF_AGENT_TEST_MODE: '1',
  ZF_AGENT_TEST_ROOT: root,
  PATH: `${bin}:${process.env.PATH}`,
};

test.after(() => rmSync(root, { recursive: true, force: true }));

test('a fresh luna session recovers task state after the previous session is killed', () => {
  const nextStep = 'run parser acceptance from the saved worktree';
  writeTransitionRecords(join(agentHome, 'task-state'), {
    task: {
      record_type: 'task', id: 'issue-596', goal: 'recover parser', done_when: 'parser acceptance passes',
      owner: 'worker-2', stage: 'implement', blocker: 'none', next_step: nextStep,
    },
    events: [
      { record_type: 'handoff', id: 'issue-596', from: 'worker-1', to: 'worker-2', reason: 'session restart', next_step: nextStep },
      { record_type: 'decision', id: 'issue-596', decision: 'continue', by: 'supervisor', why: 'session died during implementation' },
    ],
  });
  writeTransitionRecords(join(agentHome, 'task-state'), {
    task: {
      record_type: 'task', id: 'issue-597', goal: 'unrelated task', done_when: 'unrelated work is done',
      owner: 'other-worker', stage: 'implement', blocker: 'none', next_step: 'continue unrelated work',
    },
  });
  const startingPrompt = readFileSync(prompt, 'utf8');
  for (const value of ['issue-596', 'recover parser', 'implement', 'worker-2', 'none', nextStep, 'session restart', 'continue']) {
    assert.equal(startingPrompt.includes(value), false, `initial prompt contains stored value ${value}`);
  }

  const first = spawnSync('bash', [join(engine, 'bin/luna'), 'zf-issue-n596-r1', worktree, prompt], {
    encoding: 'utf8', env: { ...env, LUNA_INVOCATION: 'killed' }, timeout: 10000,
  });
  assert.equal(first.status, 137, first.stderr);
  assert.ok(existsSync(join(capture, 'killed')));
  const issueMatched = readFileSync(join(capture, 'killed'), 'utf8');
  assert.match(issueMatched, /Active task: issue-596/);
  assert.doesNotMatch(issueMatched, /issue-597|unrelated task|continue unrelated work/);
  assert.equal(readFileSync(prompt, 'utf8').includes(nextStep), false);

  writeFileSync(prompt, 'Issue: #596\nContinue the stored task.\n');
  const second = spawnSync('bash', [join(engine, 'bin/luna'), 'fresh-session', worktree, prompt], {
    encoding: 'utf8', env: { ...env, LUNA_INVOCATION: 'fresh' }, timeout: 10000,
  });
  assert.equal(second.status, 0, second.stderr);
  const output = readFileSync(join(capture, 'fresh'), 'utf8');
  assert.match(output, /Active task: issue-596/);
  assert.doesNotMatch(output, /issue-597|unrelated task|continue unrelated work/);
  assert.match(output, /  goal: recover parser/);
  assert.match(output, /  done-when: parser acceptance passes/);
  assert.match(output, /  owner: worker-2/);
  assert.match(output, /  stage: implement/);
  assert.match(output, /  blocker: none/);
  assert.match(output, new RegExp(`  next step: ${nextStep}`));
  assert.match(output, /latest handoff: from=worker-1; to=worker-2; reason=session restart/);
  assert.match(output, /latest decision: decision=continue; by=supervisor; why=session died during implementation/);

  writeFileSync(prompt, 'Issue: #598\nWork on the current brief.\n');
  const unmatched = spawnSync('bash', [join(engine, 'bin/luna'), 'zf-issue-n596-r1', worktree, prompt], {
    encoding: 'utf8', env: { ...env, LUNA_INVOCATION: 'unmatched' }, timeout: 10000,
  });
  assert.equal(unmatched.status, 0, unmatched.stderr);
  const unmatchedPrompt = readFileSync(join(capture, 'unmatched'), 'utf8');
  assert.doesNotMatch(unmatchedPrompt, /## Task state at session start/);
  assert.doesNotMatch(unmatchedPrompt, /Active task:/);
  assert.match(unmatchedPrompt, /^Issue: #598\nWork on the current brief\.\n/);
});

test('luna resume stays bounded when many unrelated tasks are active', () => {
  const largeAgentHome = join(root, 'large-agent');
  const stateRoot = join(largeAgentHome, 'task-state');
  for (let i = 0; i < 250; i += 1) {
    const id = `other-${i}`;
    const directory = join(stateRoot, id);
    mkdirSync(directory, { recursive: true });
    writeFileSync(join(directory, 'task.json'), JSON.stringify({
      schema_version: 1, record_type: 'task', id, goal: `unrelated-${i}-${'x'.repeat(160)}`, done_when: 'complete',
      owner: 'other-worker', stage: 'implement', blocker: 'none', next_step: 'continue unrelated work',
    }) + '\n');
  }
  writeTaskRecord(stateRoot, {
    record_type: 'task', id: 'issue-9999', goal: 'resume this issue', done_when: 'issue complete',
    owner: 'worker-9999', stage: 'implement', blocker: 'none', next_step: 'continue current issue',
  });
  writeFileSync(prompt, 'Issue: #9999\nResume the current task.\n');
  const result = spawnSync('bash', [join(engine, 'bin/luna'), 'zf-issue-n9999-r1', worktree, prompt], {
    encoding: 'utf8', env: { ...env, AGENT_HOME: largeAgentHome, ZF_HOME: largeAgentHome, LUNA_INVOCATION: 'many-tasks' }, timeout: 10000,
  });
  assert.equal(result.status, 0, result.stderr);
  const output = readFileSync(join(capture, 'many-tasks'), 'utf8');
  assert.match(output, /Active task: issue-9999/);
  assert.match(output, /Other active tasks: 250\./);
  assert.doesNotMatch(output, /Active task: other-0|unrelated-0/);
  assert.ok(output.length < 10000, `resume prompt was ${output.length} characters`);
});

test('remote luna uses the task resume transferred with the job', () => {
  const remotePrompt = join(root, 'remote-prompt.md');
  const remoteResume = join(root, 'remote-task-resume.md');
  writeFileSync(remotePrompt, 'Continue the remote task.\n');
  writeFileSync(remoteResume, 'Active task: issue-596\n  goal: resume transferred state\n');
  const result = spawnSync('bash', [join(engine, 'bin/luna'), 'remote-key', worktree, remotePrompt], {
    encoding: 'utf8', env: {
      ...env,
      ZF_WORKER_REMOTE_INNER: '1',
      ZF_WORKER_REMOTE_SCOPE_NAME: 'zf-remote-test-12345678',
      ZF_LUNA_TASK_RESUME_FILE: remoteResume,
      LUNA_INVOCATION: 'remote-resume',
    }, timeout: 10000,
  });
  assert.equal(result.status, 0, result.stderr);
  const output = readFileSync(join(capture, 'remote-resume'), 'utf8');
  assert.match(output, /Active task: issue-596\n  goal: resume transferred state/);
  assert.equal([...output.matchAll(/Active task: issue-596/g)].length, 1);
  assert.doesNotMatch(output, /Other active tasks:|issue-597|unrelated task/);
});

test('luna refuses oversized input before starting systemd or codex and reports each part size', () => {
  const largePrompt = join(root, 'large-prompt.md');
  const schema = join(root, 'large-schema.json');
  const marker = join(root, 'systemd-started');
  const inputAgentHome = join(root, 'input-agent');
  mkdirSync(inputAgentHome, { recursive: true });
  mkdirSync(join(home, '.codex'), { recursive: true });
  writeFileSync(join(home, '.codex', 'AGENTS.md'), 'i'.repeat(20000));
  writeFileSync(largePrompt, 'p'.repeat(600000));
  writeFileSync(schema, 's'.repeat(380000));
  const result = spawnSync('bash', [join(engine, 'bin/luna'), 'too-large', worktree, largePrompt, schema], {
    encoding: 'utf8', env: {
      ...env, AGENT_HOME: inputAgentHome, ZF_HOME: inputAgentHome,
      ZF_EVAL_CANDIDATE_ROOT: '', SYSTEMD_RUN_MARKER: marker, LUNA_INVOCATION: 'too-large',
    }, timeout: 10000,
  });
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /task_resume_chars=\d+/);
  assert.match(result.stderr, /requested_prompt_chars=600000/);
  assert.match(result.stderr, /schema_chars=380000/);
  const otherChars = Number(result.stderr.match(/other_chars=(\d+)/)?.[1]);
  assert.ok(otherChars >= 100, result.stderr);
  const total = Number(result.stderr.match(/total_chars=(\d+)/)?.[1]);
  assert.ok(total > 1000000, result.stderr);
  assert.equal(existsSync(marker), false);
  assert.equal(existsSync(join(capture, 'too-large')), false);
});
