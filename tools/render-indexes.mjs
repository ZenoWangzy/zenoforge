import { existsSync, readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = (file) => readFileSync(file, 'utf8');
const fragments = (directory) => existsSync(directory)
  ? readdirSync(directory).filter((file) => file.endsWith('.md') && file !== 'README.md').sort()
  : [];

function relocateLinks(source, from, to) {
  return source.replace(/\]\(([^)]+)\)/g, (link, href) => {
    if (/^(?:[a-z][a-z0-9+.-]*:|\/|#)/i.test(href)) return link;
    const [file, ...anchors] = href.split('#');
    const relative = path.relative(to, path.resolve(from, file)).split(path.sep).join('/');
    return `](${relative}${anchors.length ? `#${anchors.join('#')}` : ''})`;
  });
}

function renderFragments(repo, target, directory, heading, baseSource) {
  const baseFile = path.join(repo, target);
  const fragmentDir = path.join(repo, directory);
  const entries = fragments(fragmentDir).map((file) => (
    relocateLinks(read(path.join(fragmentDir, file)).trim(), fragmentDir, path.dirname(baseFile))
  ));
  const source = baseSource ?? read(baseFile);
  const renderedSection = source.lastIndexOf(`\n\n${heading}\n`);
  const base = renderedSection === -1 ? source : source.slice(0, renderedSection);
  return base.trimEnd() + (entries.length ? `\n\n${heading}\n${entries.join('\n')}` : '') + '\n';
}

export function renderPractices(repo = repoRoot) {
  const index = read(path.join(repo, 'docs/agents/practices.md'));
  const base = index.replace(/\n\n## Additional practices\n[\s\S]*$/, '');
  return renderFragments(repo, 'docs/agents/practices.md', 'docs/agents/practices.d',
    '## Additional practices\n\n| Practice | Enforcement | Source |\n|---|---|---|', base);
}

export function renderAdrIndex(repo = repoRoot) {
  const directory = path.join(repo, 'docs/adr');
  const index = read(path.join(directory, 'index.md')).trimEnd();
  const linked = new Set([...index.matchAll(/\]\(([^)#]+)(?:#[^)]*)?\)/g)].map(([, file]) => file));
  const rows = readdirSync(directory).filter((file) => /^issue-\d+-[a-z0-9-]+\.md$/.test(file)).sort()
    .filter((file) => !linked.has(file))
    .map((file) => {
      const source = read(path.join(directory, file));
      const field = (name) => {
        const value = source.match(new RegExp(`^> \\*\\*${name}:\\*\\*\\s*(.+)$`, 'm'))?.[1];
        if (!value) throw new Error(`${file} is missing ${name}`);
        return value.replaceAll('|', '\\|');
      };
      const decision = field('Decision');
      const status = field('Status');
      const terms = field('Terms');
      return `| [${file.slice(0, -3)}](${file}) | ${decision} | ${status} | ${terms} |`;
    });
  return index + (rows.length ? `\n\n## Added decisions\n\n| ADR | Decision | Status | Terms |\n|---|---|---|---|\n${rows.join('\n')}` : '') + '\n';
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const render = { adr: renderAdrIndex, practices: renderPractices }[process.argv[2]];
  if (!render || process.argv.length !== 3) {
    console.error('Usage: node tools/render-indexes.mjs adr|practices');
    process.exitCode = 1;
  } else {
    process.stdout.write(render());
  }
}
