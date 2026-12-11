import assert from 'node:assert/strict';
import test from 'node:test';

import { formalWiringFailures, formalWiringLint, formalWiringPath } from './formal-wiring-lint.mjs';
import { formatLintRefusal, lessonLintRegistry } from './lesson-lints.mjs';

const tlcTest = 'engine/formal/fixture-model/verify-model.test.sh';
const files = ['engine/formal/fixture-model/Fixture.tla', tlcTest, 'engine/related-tests.d/other.json'];
const sources = {
  [tlcTest]: 'java -cp tla2tools.jar tlc2.TLC\n',
  'engine/related-tests.d/other.json': '{"engine/lib.sh": ["engine/other.test.sh"]}',
};
const read = (file) => {
  if (!(file in sources)) throw new Error(`no such file: ${file}`);
  return sources[file];
};

test('a model dir without a related-tests mapping is refused with its name and the repair', () => {
  const failures = formalWiringFailures(files, read);
  assert.equal(failures.length, 1);
  assert.match(failures[0], /engine\/formal\/fixture-model\/ has no engine\/related-tests\.d entry that selects its TLC test/);
  assert.match(failures[0], /add engine\/related-tests\.d\/fixture-model\.json/);
});

test('a mapping that names the directory but not its TLC test does not count', () => {
  const mapping = 'engine/related-tests.d/fixture-model.json';
  sources[mapping] = '{"engine/lib.sh": ["engine/formal/fixture-model/replay.test.sh"]}';
  try {
    assert.equal(formalWiringFailures([...files, mapping], read).length, 1);
  } finally {
    delete sources[mapping];
  }
});

test('a mapping that has the TLC test only as a key or the jar only in a comment does not count', () => {
  const mapping = 'engine/related-tests.d/fixture-model.json';
  sources[mapping] = `{"${tlcTest}": ["engine/formal/fixture-model/replay.test.sh"]}`;
  const original = sources[tlcTest];
  try {
    assert.equal(formalWiringFailures([...files, mapping], read).length, 1);
    sources[mapping] = `{"engine/lib.sh": ["${tlcTest}"]}`;
    sources[tlcTest] = '# tla2tools tlc2.TLC lives elsewhere\necho replay only\n';
    assert.match(formalWiringFailures([...files, mapping], read)[0], /has no \*\.test\.sh that runs TLC/);
  } finally {
    sources[tlcTest] = original;
    delete sources[mapping];
  }
});

test('the same model dir passes once a mapping names it', () => {
  const mapping = 'engine/related-tests.d/fixture-model.json';
  sources[mapping] = `{"engine/lib.sh": ["${tlcTest}"]}`;
  try {
    assert.deepEqual(formalWiringFailures([...files, mapping], read), []);
  } finally {
    delete sources[mapping];
  }
});

test('a model dir whose only test never runs TLC is refused', () => {
  const mapping = 'engine/related-tests.d/fixture-model.json';
  sources[mapping] = `{"engine/lib.sh": ["${tlcTest}"]}`;
  const original = sources[tlcTest];
  sources[tlcTest] = 'echo replay only\n';
  try {
    const failures = formalWiringFailures([...files, mapping], read);
    assert.equal(failures.length, 1);
    assert.match(failures[0], /engine\/formal\/fixture-model\/ has no \*\.test\.sh that runs TLC: add engine\/formal\/fixture-model\/verify-model\.test\.sh/);
  } finally {
    sources[tlcTest] = original;
    delete sources[mapping];
  }
});

test('the lint is registered, scoped to formal and related-tests paths, and refuses with the shared format', () => {
  assert(lessonLintRegistry.includes(formalWiringLint));
  assert(formalWiringPath('engine/formal/new-model/New.tla'));
  assert(formalWiringPath('engine/related-tests.d/new-model.json'));
  assert(!formalWiringPath('engine/lib.sh'));
  assert(formatLintRefusal(formalWiringLint.alternative, 'x').includes('documented_in=engine/lesson-lints.mjs'));
});
