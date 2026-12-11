import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { after, test } from 'node:test';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const dir = mkdtempSync(join(tmpdir(), 'policy-inject-test-'));
const policyPath = join(dir, 'policy.json');
const configPath = join(dir, 'config.json');
const stateDir = join(dir, 'state');
const hookPath = fileURLToPath(new URL('./policy-inject.mjs', import.meta.url));
after(() => rmSync(dir, { recursive: true, force: true }));

test('policy projection drops deployment relay metadata at every depth', () => {
  const policy = {
    retained: 'top-level',
    verbatim_relayed_by_legacy_deployment: 'old deployment marker',
    verbatim_relayed_by_future_target_2049: 'new deployment marker',
    verbatim_relayed_by: 'unrelated key',
    nested: {
      retained: 'nested object',
      verbatim_relayed_by_another_target: 'nested marker',
      entries: [
        { retained: 'array object', verbatim_relayed_by_next_target: 'array marker' },
        [{ retained: 'nested array object', verbatim_relayed_by_new_suffix: 'deep marker' }],
        'array value',
      ],
    },
  };
  const expected = {
    retained: 'top-level',
    verbatim_relayed_by: 'unrelated key',
    nested: {
      retained: 'nested object',
      entries: [
        { retained: 'array object' },
        [{ retained: 'nested array object' }],
        'array value',
      ],
    },
  };
  mkdirSync(stateDir);
  writeFileSync(policyPath, JSON.stringify(policy));
  writeFileSync(configPath, JSON.stringify({
    role_env: 'ZF_TEST_POLICY_ROLE',
    sources: { policy: policyPath, claude_quota: join(dir, 'quota-a'), zcode_quota: join(dir, 'quota-b'), role_dir: dir },
    state_dir: stateDir,
    seen_state_template: 'seen-{session}',
    coach: { enabled: false },
    labels: { policy: '' },
  }));
  const result = spawnSync(process.execPath, [hookPath], {
    input: JSON.stringify({ hook_event_name: 'UserPromptSubmit', session_id: 'policy-test' }),
    encoding: 'utf8',
    env: { ...process.env, HOME: dir, ZF_SUPERVISOR_CONFIG: configPath, ZF_TEST_POLICY_ROLE: '' },
  });

  assert.equal(result.status, 0, result.stderr);
  const { hookSpecificOutput } = JSON.parse(result.stdout);
  const note = 'Compact view: superseded and inactive rulings and bookkeeping keys are dropped. The full text with founder quotes is in the file and overrides this view.\n';
  assert.deepEqual(JSON.parse(hookSpecificOutput.additionalContext.slice(note.length)), expected);
});
