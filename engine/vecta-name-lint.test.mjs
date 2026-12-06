import assert from 'node:assert/strict';
import test from 'node:test';

import { findForbiddenVectaNames } from './vecta-name-lint.mjs';

test('finds added Vecta names in production engine files including target config defaults', () => {
  const diff = [
    'diff --git a/engine/new-runner.mjs b/engine/new-runner.mjs',
    '--- a/engine/new-runner.mjs',
    '+++ b/engine/new-runner.mjs',
    '@@ -0,0 +1 @@',
    "+const user = 'vecta-new-runner';",
    '+++const extra = "vecta-prefixed";',
    'diff --git a/engine/new-runner.test.mjs b/engine/new-runner.test.mjs',
    '--- a/engine/new-runner.test.mjs',
    '+++ b/engine/new-runner.test.mjs',
    '@@ -0,0 +1 @@',
    "+assert.equal(user, 'vecta-test-runner');",
    'diff --git a/engine/ci-target-config.mjs b/engine/ci-target-config.mjs',
    '--- a/engine/ci-target-config.mjs',
    '+++ b/engine/ci-target-config.mjs',
    '@@ -0,0 +1 @@',
    "+const CI_RUNNER_USER_DEFAULT = 'vecta-ci';",
    'diff --git a/engine/config.sh b/engine/config.sh',
    '--- a/engine/config.sh',
    '+++ b/engine/config.sh',
    '@@ -0,0 +1 @@',
    "+SUPERVISOR_HEAL_ADVISOR_RULED_AT_LEGACY_MARKER_DEFAULT='vecta-supervisor-heal-advisor-ruled-at'",
  ].join('\n');

  assert.deepEqual(findForbiddenVectaNames(diff), [
    'engine/new-runner.mjs: vecta-new-runner',
    'engine/new-runner.mjs: vecta-prefixed',
    'engine/ci-target-config.mjs: vecta-ci',
  ]);
});

test('accepts legacy marker config defaults but rejects other Vecta literals in config.sh', () => {
  const diff = [
    'diff --git a/engine/config.sh b/engine/config.sh',
    '--- a/engine/config.sh',
    '+++ b/engine/config.sh',
    '@@ -0,0 +2 @@',
    "+SUPERVISOR_HEAL_ADVISOR_RULED_AT_LEGACY_MARKER_DEFAULT='vecta-supervisor-heal-advisor-ruled-at'",
    "+OTHER_MARKER='<!-- vecta-unconfigured-marker -->'",
  ].join('\n');

  assert.deepEqual(findForbiddenVectaNames(diff), ['engine/config.sh: vecta-unconfigured-marker']);
});

test('accepts the Python release-unit default but rejects other literals in tput-watch', () => {
  const diff = [
    'diff --git a/engine/bin/tput-watch b/engine/bin/tput-watch',
    '--- a/engine/bin/tput-watch',
    '+++ b/engine/bin/tput-watch',
    '@@ -0,0 +2 @@',
    "+RELEASE_UNIT_DEFAULT = 'vecta-release-batch'",
    "+OTHER_UNIT = 'vecta-unsupported'",
  ].join('\n');

  assert.deepEqual(findForbiddenVectaNames(diff), ['engine/bin/tput-watch: vecta-unsupported']);
});

test('accepts the browser wrapper default but rejects other literals in the night dispatcher', () => {
  const diff = [
    'diff --git a/engine/night/dispatch.sh b/engine/night/dispatch.sh',
    '--- a/engine/night/dispatch.sh',
    '+++ b/engine/night/dispatch.sh',
    '@@ -0,0 +2 @@',
    '+BROWSER_WRAPPER_DEFAULT="vecta-browser"',
    '+OTHER_WRAPPER="vecta-unsupported"',
  ].join('\n');

  assert.deepEqual(findForbiddenVectaNames(diff), ['engine/night/dispatch.sh: vecta-unsupported']);
});
