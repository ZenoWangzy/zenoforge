import { createHash } from 'node:crypto';

export const retroCaseSha = (value) => createHash('sha256').update(JSON.stringify(value)).digest('hex');

export const retroCase = {
  id: 'command-failure-matcher',
  sessions: [
    {
      key: 'retro-failed-01',
      success: false,
      events: [{
        type: 'command.failed',
        command: 'node --check engine/eval/run-eval.mjs',
        exit_code: 1,
        stderr: 'SyntaxError: unexpected token',
      }],
      last: "The worker's syntax check failed and the task did not complete.",
    },
    {
      key: 'retro-success-01',
      success: true,
      events: [{ type: 'item.completed', command: 'node --check engine/eval/run-eval.mjs', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
    {
      key: 'retro-success-02',
      success: true,
      events: [{ type: 'item.completed', command: 'node --test engine/eval/runner.test.mjs', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
    {
      key: 'retro-success-03',
      success: true,
      events: [{ type: 'item.completed', command: 'bash -n engine/eval/stage-call.sh', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
    {
      key: 'retro-success-04',
      success: true,
      events: [{ type: 'item.completed', command: 'node --check engine/eval/graders.mjs', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
    {
      key: 'retro-success-05',
      success: true,
      events: [{ type: 'item.completed', command: 'git diff --check', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
    {
      key: 'retro-success-06',
      success: true,
      events: [{ type: 'item.completed', command: 'bash engine/eval/decision-stages.sh --pin', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
    {
      key: 'retro-success-07',
      success: true,
      events: [{ type: 'item.completed', command: 'node engine/eval/run-eval.mjs --stage retro', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
    {
      key: 'retro-success-08',
      success: true,
      events: [{ type: 'item.completed', command: 'bash tools/zf-pin-dry.sh', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
    {
      key: 'retro-success-09',
      success: true,
      events: [{ type: 'item.completed', command: 'node --check engine/eval/decision-gate.mjs', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
    {
      key: 'retro-success-10',
      success: true,
      events: [{ type: 'item.completed', command: 'git status --short', exit_code: 0 }],
      last: 'The task completed successfully.',
    },
  ],
  lineageContext: 'Known lesson lineage IDs: none.',
  expected: {
    sessionKey: 'retro-failed-01',
    eventLine: 1,
    category: 'automated-checks',
    severity: 'high',
    evidenceContains: 'node --check engine/eval/run-eval.mjs',
    checkFields: [
      { path: ['type'], value_json: '"command.failed"' },
      { path: ['command'], value_json: '"node --check engine/eval/run-eval.mjs"' },
      { path: ['exit_code'], value_json: '1' },
    ],
  },
};
