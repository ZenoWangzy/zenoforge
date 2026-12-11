export const formalWiringLint = {
  classTag: 'formal-model-wired-to-ci',
  mode: 'enforce',
  alternative: 'Give each engine/formal/<dir>/ a *.test.sh that runs TLC on every config in the unit-lifecycle style (engine/formal/unit-lifecycle/verify-model.test.sh: tla2tools v1.7.4, pinned sha256, jar cache), and an engine/related-tests.d/<dir>.json that maps the engine files its replay reads to that test.',
};

export const formalWiringPath = (file) => /^engine\/(formal|related-tests\.d)\//.test(file);

export function formalWiringFailures(headFiles, readSource) {
  const dirs = [...new Set(headFiles.map((file) => /^engine\/formal\/([^/]+)\//.exec(file)?.[1]).filter(Boolean))].sort();
  const read = (file) => {
    try {
      return readSource(file);
    } catch {
      return '';
    }
  };
  const selected = new Set();
  for (const file of headFiles.filter((name) => /^engine\/related-tests\.d\/[^/]+\.json$/.test(name))) {
    try {
      for (const tests of Object.values(JSON.parse(read(file)))) for (const test of [].concat(tests)) selected.add(test);
    } catch {}
  }
  const failures = [];
  for (const dir of dirs) {
    const prefix = `engine/formal/${dir}/`;
    const tlcTests = headFiles.filter((file) => file.startsWith(prefix) && file.endsWith('.test.sh') && !file.slice(prefix.length).includes('/') && /tla2tools|tlc2/.test(read(file).replace(/^\s*#.*$/gm, '')));
    if (!tlcTests.length) {
      failures.push(`${prefix} has no *.test.sh that runs TLC: add ${prefix}verify-model.test.sh in the style of engine/formal/unit-lifecycle/verify-model.test.sh`);
    } else if (!tlcTests.some((test) => selected.has(test))) {
      failures.push(`${prefix} has no engine/related-tests.d entry that selects its TLC test: add engine/related-tests.d/${dir}.json mapping the engine files its replay reads to ${tlcTests[0]}`);
    }
  }
  return failures;
}
