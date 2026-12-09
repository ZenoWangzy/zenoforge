import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const engineRoot = path.dirname(fileURLToPath(import.meta.url));
const moduleReference = /\b(?:import|export)\b(?:(?:(?!;)[\s\S])*?\bfrom\s*)?\s*(['"])([^'"]+)\1|\bimport\s*\(\s*(['"])([^'"]+)\3\s*\)/g;
const templateModuleReference = /\bimport\s*\(\s*`([^`]*)`\s*\)/g;
const requiredModule = /\brequire\s*\(\s*(['"])([^'"]+)\1\s*\)/g;
const shellSource = /(?:^|[;&|]\s*)(?:source|\.)\s+([^\n;]+)/g;
const relativePath = /(?:\.\.?\/)+(?:[A-Za-z0-9_./$-]*)/g;

function sourceFiles(directory) {
  return readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const file = path.join(directory, entry.name);
    if (entry.isDirectory()) return sourceFiles(file);
    if (!entry.isFile() || entry.name.includes('.test.')) return [];
    return /\.(?:mjs|js|sh)$/.test(entry.name) ? [file] : [];
  });
}

function insideEngine(file, specifier, baseDirectory = path.dirname(file)) {
  const target = path.resolve(baseDirectory, specifier);
  const relativeTarget = path.relative(engineRoot, target);
  return relativeTarget === '' || (relativeTarget !== '..'
    && !relativeTarget.startsWith(`..${path.sep}`)
    && !path.isAbsolute(relativeTarget));
}

function violations(file, source) {
  const result = [];
  for (const pattern of [moduleReference, templateModuleReference, requiredModule]) {
    pattern.lastIndex = 0;
    for (const match of source.matchAll(pattern)) {
      const template = pattern === templateModuleReference ? match[1] : undefined;
      if (template?.includes('${')) {
        const engineRootUrl = /^file:\/\/\$\{repo\}\/engine\/[A-Za-z0-9._/-]+$/.test(template)
          && !template.split('/').includes('..');
        if (!engineRootUrl) result.push(`${path.relative(engineRoot, file)}: ${template}`);
        continue;
      }
      const specifier = match[2] ?? match[4] ?? match[1]?.split('${', 1)[0];
      if (specifier?.startsWith('.') && !insideEngine(file, specifier)) {
        result.push(`${path.relative(engineRoot, file)}: ${specifier}`);
      }
    }
  }
  if (file.endsWith('.sh')) {
    for (const [lineIndex, line] of source.split(/\r?\n/).entries()) {
      if (/^\s*#/.test(line)) continue;
      shellSource.lastIndex = 0;
      for (const match of line.matchAll(shellSource)) {
        const baseDirectory = /\$(?:\{(?:ZF_)?ENGINE_DIR\b|(?:ZF_)?ENGINE_DIR\b)/.test(match[1])
          ? engineRoot
          : path.dirname(file);
        for (const pathMatch of match[1].matchAll(relativePath)) {
          const specifier = pathMatch[0].replace(/["'\s]+$/, '');
          if (!insideEngine(file, specifier, baseDirectory)) {
            result.push(`${path.relative(engineRoot, file)}:${lineIndex + 1}: ${specifier}`);
          }
        }
      }
    }
  }
  return result;
}

test('engine runtime imports and sources stay inside engine', () => {
  assert.deepEqual(
    violations(path.join(engineRoot, 'fixture.mjs'), 'import(`../../outside.mjs`)'),
    ['fixture.mjs: ../../outside.mjs'],
  );
  assert.deepEqual(
    violations(path.join(engineRoot, 'fixture.mjs'), 'import(`${base}/../../outside.mjs`)'),
    ['fixture.mjs: ${base}/../../outside.mjs'],
  );
  assert.deepEqual(
    violations(path.join(engineRoot, 'fixture.mjs'), 'import(`${base}/outside.mjs`)'),
    ['fixture.mjs: ${base}/outside.mjs'],
  );
  assert.deepEqual(
    violations(path.join(engineRoot, 'fixture.mjs'), 'import(`file://${repo}/engine/inside.mjs`)'),
    [],
  );
  assert.deepEqual(
    violations(path.join(engineRoot, 'subdir', 'fixture.sh'), 'source "$ENGINE_DIR/../outside.sh"'),
    ['subdir/fixture.sh:1: ../outside.sh'],
  );
  const found = sourceFiles(engineRoot).flatMap((file) => violations(file, readFileSync(file, 'utf8')));
  assert.deepEqual(found, [], `relative paths leave engine/:\n${found.join('\n')}`);
});
