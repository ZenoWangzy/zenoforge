let input = '';
for await (const chunk of process.stdin) input += chunk;
const suites = input.split(/\r?\n/).filter(Boolean);
const shardCount = Math.max(1, Math.min(2, Math.ceil(suites.length / 12)));
console.log(JSON.stringify(suites));
console.log(shardCount);
console.log(JSON.stringify(Array.from({ length: shardCount }, (_, index) => index)));
