import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ADR_PATH = /^docs\/adr\/(\d{4})-[^/]+\.md$/;
const OPEN_PULL_REQUESTS_QUERY = `
  query($owner: String!, $name: String!, $after: String) {
    repository(owner: $owner, name: $name) {
      pullRequests(states: OPEN, first: 100, after: $after, orderBy: { field: CREATED_AT, direction: ASC }) {
        nodes {
          number
          files(first: 100) {
            nodes { path changeType }
            pageInfo { hasNextPage endCursor }
          }
        }
        pageInfo { hasNextPage endCursor }
      }
    }
  }
`;
const PULL_REQUEST_FILES_QUERY = `
  query($owner: String!, $name: String!, $number: Int!, $after: String!) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        files(first: 100, after: $after) {
          nodes { path changeType }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
  }
`;

const adrNumber = (filename) => ADR_PATH.exec(filename)?.[1] ?? null;

export function findAdrNumberCollisions({ addedFiles, mainFiles, openPullRequests, currentPullRequestNumber }) {
  const mainByNumber = new Map();
  for (const filename of [...mainFiles].sort()) {
    const number = adrNumber(filename);
    if (number && !mainByNumber.has(number)) mainByNumber.set(number, filename);
  }

  const earlierPullRequests = openPullRequests
    .filter(({ number }) => number < currentPullRequestNumber)
    .sort((left, right) => left.number - right.number);
  const collisions = [];

  for (const filename of addedFiles) {
    const number = adrNumber(filename);
    if (!number) continue;

    const mainFile = mainByNumber.get(number);
    if (mainFile) collisions.push(`ADR number ${number} is already used by ${mainFile} on origin/main`);

    const earlierPullRequest = earlierPullRequests.find(({ files }) => files.some((file) => (
      file.status === 'added' && adrNumber(file.filename) === number
    )));
    if (earlierPullRequest) {
      const earlierFile = earlierPullRequest.files.find((file) => (
        file.status === 'added' && adrNumber(file.filename) === number
      ));
      collisions.push(`ADR number ${number} is already added by open PR #${earlierPullRequest.number} (${earlierFile.filename})`);
    }
  }

  return collisions;
}

async function githubGraphql(token, query, variables) {
  const response = await fetch('https://api.github.com/graphql', {
    method: 'POST',
    headers: {
      accept: 'application/vnd.github+json',
      authorization: `Bearer ${token}`,
      'content-type': 'application/json',
    },
    body: JSON.stringify({ query, variables }),
    signal: AbortSignal.timeout(30000),
  });
  const payload = await response.json();
  if (!response.ok || payload.errors?.length) {
    const detail = payload.errors?.map(({ message }) => message).join('; ');
    throw new Error(`GitHub API request failed${detail ? `: ${detail}` : ` with HTTP ${response.status}`}`);
  }
  return payload.data;
}

const fileRows = (nodes) => nodes.map(({ path: filename, changeType }) => ({
  filename,
  status: changeType.toLowerCase(),
}));

async function openPullRequestsWithFiles(owner, name, token) {
  const pullRequests = [];
  let after = null;

  do {
    const data = await githubGraphql(token, OPEN_PULL_REQUESTS_QUERY, { owner, name, after });
    const connection = data.repository?.pullRequests;
    if (!connection) throw new Error('GitHub API did not return open pull requests');

    for (const pullRequest of connection.nodes) {
      const files = fileRows(pullRequest.files.nodes);
      let page = pullRequest.files.pageInfo;
      while (page.hasNextPage) {
        if (!page.endCursor) throw new Error(`GitHub API omitted the file cursor for PR #${pullRequest.number}`);
        const next = await githubGraphql(token, PULL_REQUEST_FILES_QUERY, {
          owner,
          name,
          number: pullRequest.number,
          after: page.endCursor,
        });
        const fileConnection = next.repository?.pullRequest?.files;
        if (!fileConnection) throw new Error(`GitHub API omitted files for PR #${pullRequest.number}`);
        files.push(...fileRows(fileConnection.nodes));
        page = fileConnection.pageInfo;
      }
      pullRequests.push({ number: pullRequest.number, files });
    }

    after = connection.pageInfo.hasNextPage ? connection.pageInfo.endCursor : null;
    if (connection.pageInfo.hasNextPage && !after) throw new Error('GitHub API omitted the open-PR cursor');
  } while (after);

  return pullRequests;
}

function gitLines(args) {
  const output = execFileSync('git', args, { encoding: 'utf8' });
  return output.split(/\r?\n/).filter(Boolean);
}

async function main() {
  const eventPath = process.env.GITHUB_EVENT_PATH;
  const token = process.env.GITHUB_TOKEN;
  const [owner, name, extra] = (process.env.GITHUB_REPOSITORY ?? '').split('/');
  if (!eventPath || !token || !owner || !name || extra) {
    throw new Error('GITHUB_EVENT_PATH, GITHUB_TOKEN, and GITHUB_REPOSITORY are required');
  }

  const event = JSON.parse(readFileSync(eventPath, 'utf8'));
  const currentPullRequestNumber = event.pull_request?.number;
  if (!Number.isInteger(currentPullRequestNumber)) throw new Error('The GitHub event has no pull request number');

  execFileSync('git', ['fetch', '--no-tags', 'origin', 'main:refs/remotes/origin/main'], { stdio: 'inherit' });
  const addedFiles = gitLines(['diff', '--diff-filter=A', '--name-only', 'origin/main...HEAD', '--', 'docs/adr/']);
  if (addedFiles.every((filename) => !adrNumber(filename))) {
    console.log('PASS: this PR adds no ADR files');
    return;
  }

  const mainFiles = gitLines(['ls-tree', '-r', '--name-only', 'origin/main', '--', 'docs/adr/']);
  const openPullRequests = await openPullRequestsWithFiles(owner, name, token);
  const collisions = findAdrNumberCollisions({
    addedFiles,
    mainFiles,
    openPullRequests,
    currentPullRequestNumber,
  });

  if (collisions.length) {
    for (const collision of collisions) console.error(`FAIL: ${collision}`);
    process.exitCode = 1;
    return;
  }

  console.log('PASS: added ADR numbers are free on origin/main and earlier open PRs');
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
