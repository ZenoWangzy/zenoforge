let input = '';
for await (const chunk of process.stdin) input += chunk;
const suites = input.split(/\r?\n/).filter(Boolean);
const args = process.argv.slice(2);
if (args.length !== 0 && (args.length !== 2 || args[0] !== '--max-shards' || !/^[1-8]$/.test(args[1]))) {
  throw new Error('usage: pr-suite-selection.mjs [--max-shards 1-8]');
}
const maxShards = args.length === 0 ? 2 : Number(args[1]);
const shardCount = Math.max(1, Math.min(maxShards, Math.ceil(suites.length / 12)));
console.log(JSON.stringify(suites));
console.log(shardCount);
console.log(JSON.stringify(Array.from({ length: shardCount }, (_, index) => index)));
