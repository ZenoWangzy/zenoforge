import { createHash } from 'node:crypto';

export function retroContractSha(prompt, schema) {
  return createHash('sha256').update(prompt).update('\0').update(schema).digest('hex');
}
