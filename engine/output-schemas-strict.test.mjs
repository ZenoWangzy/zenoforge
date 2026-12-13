import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { dirname, join, relative, sep } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const engineDir = dirname(fileURLToPath(import.meta.url));
const repoDir = dirname(engineDir);

function schemaFiles(directory) {
  return readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const file = join(directory, entry.name);
    if (entry.isDirectory()) return schemaFiles(file);
    return entry.isFile() && entry.name.endsWith('.schema.json') ? [file] : [];
  });
}

function pointerPart(part) {
  return String(part).replaceAll('~', '~0').replaceAll('/', '~1');
}

function nestedSchemas(schema, pointer) {
  const children = [];
  for (const [name, child] of Object.entries(schema.properties ?? {})) {
    if (child && typeof child === 'object' && !Array.isArray(child)) {
      children.push([child, `${pointer}/properties/${pointerPart(name)}`]);
    }
  }
  for (const keyword of ['items', 'contains', 'not', 'if', 'then', 'else', 'propertyNames']) {
    const child = schema[keyword];
    if (child && typeof child === 'object' && !Array.isArray(child)) {
      children.push([child, `${pointer}/${keyword}`]);
    }
  }
  for (const keyword of ['additionalProperties']) {
    const child = schema[keyword];
    if (child && typeof child === 'object' && !Array.isArray(child)) {
      children.push([child, `${pointer}/${keyword}`]);
    }
  }
  for (const keyword of ['patternProperties', 'dependentSchemas', 'dependencies']) {
    for (const [name, child] of Object.entries(schema[keyword] ?? {})) {
      if (child && typeof child === 'object' && !Array.isArray(child)) {
        children.push([child, `${pointer}/${keyword}/${pointerPart(name)}`]);
      }
    }
  }
  for (const keyword of ['prefixItems', 'allOf', 'anyOf', 'oneOf']) {
    for (const [index, child] of (schema[keyword] ?? []).entries()) {
      if (child && typeof child === 'object' && !Array.isArray(child)) {
        children.push([child, `${pointer}/${keyword}/${index}`]);
      }
    }
  }
  for (const keyword of ['$defs', 'definitions']) {
    for (const [name, child] of Object.entries(schema[keyword] ?? {})) {
      if (child && typeof child === 'object' && !Array.isArray(child)) {
        children.push([child, `${pointer}/${keyword}/${pointerPart(name)}`]);
      }
    }
  }
  return children;
}

function strictSchemaErrors(schema, file) {
  const errors = [];
  const visit = (node, pointer) => {
    const types = Array.isArray(node.type) ? node.type : [node.type];
    if (types.includes('object') || ['properties', 'required', 'additionalProperties'].some((key) => Object.hasOwn(node, key))) {
      const properties = node.properties ?? {};
      const required = Array.isArray(node.required) ? node.required : [];
      const missing = Object.keys(properties).filter((name) => !required.includes(name));
      if (!Array.isArray(node.required) || missing.length > 0) {
        errors.push(`${file} ${pointer}: required must include every property${missing.length ? ` (missing ${missing.join(', ')})` : ''}`);
      }
      if (node.additionalProperties !== false) {
        errors.push(`${file} ${pointer}: additionalProperties must be false`);
      }
    }
    if (Object.hasOwn(node, 'uniqueItems')) {
      errors.push(`${file} ${pointer}: uniqueItems is not permitted when strict is true; check uniqueness in the consumer`);
    }
    for (const [child, childPointer] of nestedSchemas(node, pointer)) visit(child, childPointer);
  };
  visit(schema, '#');
  return errors;
}

test('every engine schema passed to structured output has strict object rules', () => {
  const errors = schemaFiles(engineDir).flatMap((absolutePath) => {
    const file = relative(repoDir, absolutePath).split(sep).join('/');
    return strictSchemaErrors(JSON.parse(readFileSync(absolutePath, 'utf8')), file);
  });
  assert.deepEqual(errors, [], errors.join('\n'));
});
