import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {spawn, spawnSync} from 'node:child_process';
import {once} from 'node:events';
import {existsSync, realpathSync} from 'node:fs';
import {mkdtemp, mkdir, readFile, rm, writeFile} from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {createHash} from 'node:crypto';
import {fileURLToPath} from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)));
const htmlPath = path.join(root, 'dashboard.html');
const screenshotDir = process.env.ZF_DASHBOARD_SCREENSHOT_DIR || path.join(process.env.RUNNER_TEMP || os.tmpdir(), 'zf-dashboard-screenshots');
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

function fixture() {
  const samples = Array.from({length: 14}, (_, index) => index + 1);
  const signals = [
    ['merged', '24 小时合并产出', 4, '14 天每日中位数 3', '最近 24 小时', samples, '过去 14 天 · 每日'],
    ['workorders', '超标准工作单', 15, '目标 0', '当前快照', samples, '过去 14 天 · 每小时'],
    ['ci', '最近 10 次 CI', '9/10', '目标 10/10', '最近 10 次', [1, 1, 1, 1, 0, 1, 1, 1, 1, 1], '最近 10 次'],
    ['release', '距上次生产发布', 85, '标准 ≤4 小时', '当前生产发布', samples, '过去 14 天 · 每小时'],
    ['psi', 'CPU PSI some avg60', 32.5, '标准 ≤60', '最近 1 小时平均', samples, '过去 14 天 · 每小时'],
    ['budget', '今日 token 预算', '69%', '上限 100%', '今天', samples, '昨天 / 今天 · 每日'],
  ].map(([id, label, value, reference, window, values, trendWindow]) => ({
    id, label, value, display: String(value), unit: id === 'release' ? '小时' : '', reference, window,
    status: id === 'workorders' ? 'bad' : 'ok',
    supporting_reference: id === 'release' ? 'DORA 1小时 2 次 / 14天 4 次' : undefined,
    trend: {state: 'ready', values, window: trendWindow},
  }));
  const overview = {
    status: 'bad', status_label: '异常', generated: '2026-12-13T15:00:00Z',
    attention: [{severity: 'bad', label: '主线 CI 最近失败', detail: '最近一次已完成运行失败', action: '查看 CI', module: 'ci', wait_seconds: 60}],
    signals,
    nav_status_counts: {},
  };
  const units = Array.from({length: 2057}, (_, index) => ({
    id: `issue-${index + 1}`, title: `Fixture unit ${String(index + 1).padStart(4, '0')}`,
    stage: 'implement-pending', journey: {status: 'develop', since_min: 5},
  }));
  const workers = Array.from({length: 78}, (_, index) => ({
    id: `worker-${index + 1}`, key: `worker-${index + 1}`, unit: `issue-${index + 1}`,
    alive: true, type: 'implement',
  }));
  const targetSections = Array.from({length: 4}, (_, index) => ({
    repo: `owner/repo-${index + 1}`, units: units.slice(index * 500, index * 500 + 500),
    workers: [...workers.slice(0, 20), {...workers[0], id: 'duplicate-issue-tag'}],
  }));
  const groups = {
    core: {repo: 'owner/repo-1', generated: overview.generated, partial: false},
    work: {units, workers, totals: {merged_today: [1, 2, 3, 4]}, summary: {max_workers: 8}},
    repositories: {repo_sections: [], target_sections: targetSections, target_worker_report: {unattributed_luna_workers: 0}},
  };
  const revision = createHash('sha256').update(JSON.stringify(groups)).digest('hex');
  const assets = Object.fromEntries(Object.entries(groups).map(([name, data]) => {
    const body = JSON.stringify({resource: name, revision, data});
    const digest = createHash('sha256').update(body).digest('hex');
    return [name, {body, url: `dashboard.data.${name}.${digest}.json`, sha256: digest}];
  }));
  const manifest = {schema: 1, generated: overview.generated, repo: 'owner/repo-1', partial: false, revision,
    resources: Object.fromEntries(Object.entries(assets).map(([name, asset]) => [name, {url: asset.url, sha256: asset.sha256}])),
    overview};
  const manifestScript = `window.DASH=${JSON.stringify(manifest)};`;
  return {assets, manifest, manifestScript, units, workers};
}

async function makeServer(files) {
  const requests = [];
  const server = createServer(async (req, res) => {
    const pathname = new URL(req.url, 'http://localhost').pathname.slice(1);
    requests.push(pathname);
    const body = files.get(pathname);
    if (body == null) {
      res.writeHead(404);
      res.end();
      return;
    }
    const contentType = pathname === 'dashboard.html' ? 'text/html' : pathname.endsWith('.json') ? 'application/json' : 'text/javascript';
    res.writeHead(200, {'content-type': contentType});
    res.end(body);
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  return {server, requests, url: `http://127.0.0.1:${server.address().port}/dashboard.html`};
}

function chromePath() {
  if (process.env.CHROME_BIN) return process.env.CHROME_BIN;
  for (const command of ['google-chrome', 'chromium', 'chromium-browser']) {
    const result = spawnSync('which', [command], {encoding: 'utf8'});
    if (result.status === 0) {
      const resolved = realpathSync(result.stdout.trim());
      const browser = path.join(path.dirname(resolved), 'chrome');
      return existsSync(browser) ? browser : resolved;
    }
  }
  throw new Error('headless Chrome executable was not found');
}

async function openPage(url, width, height) {
  const profile = await mkdtemp('/tmp/zfd-');
  const portServer = createServer();
  await new Promise(resolve => portServer.listen(0, '127.0.0.1', resolve));
  const port = portServer.address().port;
  await new Promise(resolve => portServer.close(resolve));
  const child = spawn(chromePath(), ['--headless=new', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
    '--remote-allow-origins=*', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`, 'about:blank'],
  {stdio: 'ignore', env: {...process.env, TMPDIR: '/tmp'}});
  let target;
  for (let attempt = 0; attempt < 100; attempt++) {
    try {
      const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
      target = targets.find(item => item.type === 'page');
      if (!target) throw new Error('page target not ready');
      break;
    } catch {
      if (child.exitCode != null) {
        await rm(profile, {recursive: true, force: true, maxRetries: 8, retryDelay: 100});
        throw new Error(`Chrome exited with ${child.exitCode}`);
      }
      await delay(100);
    }
  }
  if (!target) {
    child.kill('SIGTERM');
    await Promise.race([once(child, 'exit'), delay(2000)]);
    await rm(profile, {recursive: true, force: true, maxRetries: 8, retryDelay: 100});
    assert.ok(target, 'Chrome did not publish its debugging endpoint');
  }
  const socket = new WebSocket(target.webSocketDebuggerUrl);
  const pending = new Map();
  let nextId = 0;
  socket.addEventListener('message', event => {
    const message = JSON.parse(event.data);
    if (!message.id) return;
    const waiter = pending.get(message.id);
    if (!waiter) return;
    pending.delete(message.id);
    if (message.error) waiter.reject(new Error(message.error.message));
    else waiter.resolve(message.result);
  });
  await new Promise((resolve, reject) => {
    socket.addEventListener('open', resolve, {once: true});
    socket.addEventListener('error', reject, {once: true});
  });
  const send = (method, params = {}) => new Promise((resolve, reject) => {
    const id = ++nextId;
    pending.set(id, {resolve, reject});
    socket.send(JSON.stringify({id, method, params}));
  });
  const evaluate = async expression => {
    const result = await send('Runtime.evaluate', {expression, awaitPromise: true, returnByValue: true});
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.text);
    return result.result.value;
  };
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Network.enable');
  await send('Emulation.setDeviceMetricsOverride', {width, height, deviceScaleFactor: 1, mobile: width < 600});
  await send('Page.navigate', {url});
  for (let attempt = 0; attempt < 100; attempt++) {
    if (await evaluate('document.querySelectorAll(".signal-card").length === 6')) break;
    await delay(100);
  }
  await evaluate('document.fonts.ready.then(() => true)');
  return {child, profile, socket, send, evaluate, width, height};
}

async function capture(page, output) {
  const image = await page.send('Page.captureScreenshot', {format: 'png', fromSurface: true});
  await writeFile(output, Buffer.from(image.data, 'base64'));
}

async function closePage(page) {
  page.socket.close();
  if (page.child.exitCode == null) {
    page.child.kill('SIGTERM');
    await Promise.race([once(page.child, 'exit'), delay(2000)]);
    if (page.child.exitCode == null) page.child.kill('SIGKILL');
  }
  await rm(page.profile, {recursive: true, force: true, maxRetries: 8, retryDelay: 100});
}

test('dashboard overview fits laptop and phone and loads full details on selection', {skip: process.env.ZF_DASHBOARD_SKIP_VISUAL === '1'}, async () => {
  const data = fixture();
  await mkdir(screenshotDir, {recursive: true});
  const html = await readFile(htmlPath, 'utf8');
  const files = new Map([['dashboard.html', html], ['dashboard.data.js', data.manifestScript]]);
  for (const asset of Object.values(data.assets)) files.set(asset.url, asset.body);
  const server = await makeServer(files);
  let desktop;
  let mobile;
  try {
    desktop = await openPage(server.url, 1440, 900);
    const desktopState = await desktop.evaluate(`(() => {
      const text = document.body.innerText;
      const cards = [...document.querySelectorAll('.signal-card')];
      const attention = [...document.querySelectorAll('.attention-row')];
      return {height: document.documentElement.scrollHeight, width: document.documentElement.scrollWidth,
        status: document.querySelector('.overview-status')?.innerText,
        headerStatus: document.getElementById('fresh')?.innerText,
        cards: cards.length, cardsVisible: cards.every(card => card.getBoundingClientRect().bottom <= innerHeight),
        attention: attention.length, attentionVisible: attention.every(row => row.getBoundingClientRect().bottom <= innerHeight),
        clippedText: [...document.querySelectorAll('.signal-title,.signal-value,.signal-context span,.signal-trend-label,.signal-reference-extra')]
          .filter(element => element.scrollWidth > element.clientWidth + 1).map(element => element.innerText),
        text, detailRequests: performance.getEntriesByType('resource').map(entry => entry.name).filter(name => /dashboard\\.data\\.(core|work|repositories)\\./.test(name))};
    })()`);
    await capture(desktop, path.join(screenshotDir, 'dashboard-overview-1440x900.png'));
    assert.ok(desktopState.height <= 900, `desktop page is ${desktopState.height}px tall`);
    assert.ok(desktopState.width <= 1440, `desktop page is ${desktopState.width}px wide`);
    assert.equal(desktopState.cards, 6);
    assert.ok(desktopState.cardsVisible, 'all six signal cards fit in the first screen');
    assert.deepEqual(desktopState.clippedText, [], 'signal labels and context fit without clipped text');
    assert.ok(desktopState.attention <= 3);
    assert.ok(desktopState.attentionVisible, 'attention rows fit in the first screen');
    assert.match(desktopState.status, /异常/);
    assert.equal(desktopState.headerStatus, '', 'overview status and generated time appear once');
    assert.doesNotMatch(desktopState.text, /NaN|undefined|\{\{[^}]+\}\}|读取于/);
    assert.deepEqual(desktopState.detailRequests, []);
    await desktop.evaluate('document.querySelector("[data-m=orders]").click()');
    for (let attempt = 0; attempt < 100; attempt++) {
      if (await desktop.evaluate('document.body.innerText.includes("Fixture unit 0001")')) break;
      await delay(100);
    }
    const orderState = await desktop.evaluate(`({text: document.body.innerText,
      requested: performance.getEntriesByType('resource').map(entry => entry.name).some(name => name.includes('.work.'))})`);
    assert.match(orderState.text, /Fixture unit 0001/);
    assert.ok(orderState.requested, 'work details load after selecting the work orders module');

    await desktop.evaluate('document.querySelector("[data-m=repositories]").click()');
    for (let attempt = 0; attempt < 100; attempt++) {
      if (await desktop.evaluate('document.querySelectorAll("[data-worker-key]").length === 80')) break;
      await delay(100);
    }
    const repositoryState = await desktop.evaluate(`(() => {
      const sections = [...document.querySelectorAll('.target-runtime-section')];
      return {sections: sections.length, counts: sections.map(section => section.querySelectorAll('[data-worker-key]').length),
        unique: sections.every(section => new Set([...section.querySelectorAll('[data-worker-key]')].map(row => row.dataset.workerKey)).size === section.querySelectorAll('[data-worker-key]').length)};
    })()`);
    assert.equal(repositoryState.sections, 4);
    assert.deepEqual(repositoryState.counts, [20, 20, 20, 20]);
    assert.ok(repositoryState.unique, 'target worker tags deduplicate normalized keys');

    mobile = await openPage(server.url, 390, 844);
    const mobileState = await mobile.evaluate(`(() => {
      const status = document.querySelector('.overview-status')?.getBoundingClientRect();
      const first = document.querySelector('.attention-row')?.getBoundingClientRect();
      return {height: document.documentElement.scrollHeight, width: document.documentElement.scrollWidth,
        statusVisible: !!status && status.bottom <= innerHeight,
        firstAttentionVisible: !!first && first.bottom <= innerHeight,
        clippedText: [...document.querySelectorAll('.signal-title,.signal-value,.signal-context span,.signal-trend-label,.signal-reference-extra')]
          .filter(element => element.scrollWidth > element.clientWidth + 1).map(element => element.innerText)};
    })()`);
    await capture(mobile, path.join(screenshotDir, 'dashboard-overview-390x844.png'));
    assert.ok(mobileState.width <= 390, `mobile page is ${mobileState.width}px wide`);
    assert.ok(mobileState.statusVisible, 'the mobile first screen shows factory status');
    assert.ok(mobileState.firstAttentionVisible, 'the mobile first screen shows its highest priority issue');
    assert.deepEqual(mobileState.clippedText, [], 'mobile signal labels and window names remain readable');
    assert.ok(server.requests.includes('dashboard.data.js'));
    assert.ok(server.requests.some(name => name.includes('.work.')));
  } finally {
    if (desktop) await closePage(desktop);
    if (mobile) await closePage(mobile);
    await new Promise(resolve => server.server.close(resolve));
  }
  console.log(`screenshots: ${path.join(screenshotDir, 'dashboard-overview-1440x900.png')}, ${path.join(screenshotDir, 'dashboard-overview-390x844.png')}`);
});
