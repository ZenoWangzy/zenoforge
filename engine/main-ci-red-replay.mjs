#!/usr/bin/env node
// Run with `node engine/main-ci-red-replay.mjs` for rolling seven-day JSONL.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

const agentHome = process.env.AGENT_HOME || path.join(os.homedir(), '.zenoforge');
const requestedNow = process.env.ZF_TEST_MAIN_CI_RED_REPLAY_NOW;
const now = requestedNow === undefined ? Math.floor(Date.now() / 1000) : Number(requestedNow);
if (!Number.isSafeInteger(now) || now < 0 || now > 8_640_000_000_000) throw new Error('invalid replay time');
const windowStart = now - 7 * 24 * 60 * 60;
const episodeFile = path.join(agentHome, 'quarantine', 'main-ci-red-episodes.jsonl');
const activeFile = path.join(agentHome, 'quarantine', 'implement.json');
const faultFile = path.join(agentHome, 'env-faults', 'env:main-ci-red.log');
const prune = process.argv[2] === '--prune' || process.argv[2] === '--prune-locked';

if (process.argv[2] === '--prune') {
  const lockFile = path.join(agentHome, 'locks', 'main-ci-red.lock');
  fs.mkdirSync(path.dirname(lockFile), { recursive: true });
  const result = spawnSync('flock', ['-x', lockFile, process.execPath, process.argv[1], '--prune-locked'], { stdio: 'inherit' });
  if (result.error) throw result.error;
  process.exit(result.status ?? 1);
}

const readText = (file) => {
  try {
    return fs.readFileSync(file, 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return '';
    throw error;
  }
};
const epoch = (value) => Number.isSafeInteger(value) && value >= 0 ? value : null;
const iso = (value) => epoch(value) !== null ? new Date(value * 1000).toISOString() : 'UNKNOWN';
const validPath = (value) => typeof value === 'string' && value.length > 0 && !value.startsWith('/') && !value.split('/').includes('..');
const overlap = (left, right) => left.some((a) => right.some((b) => a === b || a.startsWith(`${b}/`) || b.startsWith(`${a}/`)));

const events = [];
const malformedEvents = [];
const episodeLines = [];
const episodeText = readText(episodeFile);
for (const [index, line] of episodeText.split(/\r?\n/).entries()) {
  if (!line.trim()) continue;
  try {
    const event = JSON.parse(line);
    if (typeof event.episode_id !== 'string' || !event.episode_id) throw new Error('missing episode_id');
    events.push(event);
    episodeLines.push({ line, event });
  } catch {
    malformedEvents.push(index + 1);
    episodeLines.push({ line, event: null });
  }
}

let activeEpisodeId = '';
try {
  const active = JSON.parse(readText(activeFile) || '{}');
  if (active.signature === 'env:main-ci-red') {
    const runId = (active.main_run_ids || []).find((value) => epoch(value) !== null);
    activeEpisodeId = active.episode_id || `main-ci-red-${active.since ?? 0}-${runId ?? 'unknown'}`;
  }
} catch {
  // A malformed active record cannot establish that an episode is still open.
}

const replayState = (episodeId, rows) => {
  const opened = rows.find((row) => row.event === 'open');
  const lifted = rows.find((row) => row.event === 'lift');
  const scope = [...rows].reverse().find((row) => row.event === 'extend' || row.event === 'fallback') || opened;
  const openedAt = epoch(opened?.opened_at);
  const liftedAt = epoch(lifted?.lifted_at);
  const isActive = !lifted && activeEpisodeId === episodeId;
  const endAt = liftedAt !== null ? liftedAt : isActive ? now : null;
  const intersectsWindow = openedAt !== null && openedAt <= now && (endAt === null || endAt >= windowStart);
  return { opened, lifted, scope, openedAt, liftedAt, isActive, endAt, intersectsWindow, retain: openedAt === null || intersectsWindow };
};

const allGroups = new Map();
for (const event of events) {
  if (!allGroups.has(event.episode_id)) allGroups.set(event.episode_id, []);
  allGroups.get(event.episode_id).push(event);
}

const retainedGroups = new Map();
const replayStates = new Map();
for (const [episodeId, rows] of allGroups) {
  const state = replayState(episodeId, rows);
  if (state.retain) {
    retainedGroups.set(episodeId, rows);
    replayStates.set(episodeId, state);
  }
}
const retainedEpisodeIds = new Set(retainedGroups.keys());
const retainedEvents = events.filter((event) => retainedEpisodeIds.has(event.episode_id));
if (prune) {
  if (fs.existsSync(episodeFile)) {
    const retainedLines = episodeLines.filter(({ event }) => !event || retainedEpisodeIds.has(event.episode_id));
    const retainedText = retainedLines.length ? `${retainedLines.map(({ line }) => line).join('\n')}\n` : '';
    if (retainedText !== episodeText) {
      const tempFile = `${episodeFile}.tmp-${process.pid}`;
      const mode = fs.statSync(episodeFile).mode & 0o777;
      fs.writeFileSync(tempFile, retainedText, { mode });
      fs.renameSync(tempFile, episodeFile);
    }
  }
  if (fs.existsSync(faultFile)) {
    const faultText = readText(faultFile);
    const chunks = faultText.match(/.*?(?:\r?\n|$)/gs)?.filter(Boolean) ?? [];
    const retainedChunks = chunks.filter((chunk) => {
      const line = chunk.replace(/\r?\n$/, '');
      const fields = line.split('\t');
      const [timestamp, scope, issue, signature] = fields;
      if (fields.length !== 5 || !/^\d+$/.test(timestamp || '') || !scope
        || !/^\d+$/.test(issue || '') || signature !== 'env:main-ci-red') return true;
      const at = Number(timestamp);
      return !Number.isSafeInteger(at) || at >= windowStart;
    });
    const retainedText = retainedChunks.join('');
    if (retainedText !== faultText) {
      const tempFile = `${faultFile}.tmp-${process.pid}`;
      const mode = fs.statSync(faultFile).mode & 0o777;
      fs.writeFileSync(tempFile, retainedText, { mode });
      fs.renameSync(tempFile, faultFile);
    }
  }
  process.exit(0);
}

const output = [];
for (const [episodeId] of retainedGroups) {
  const { opened, lifted, scope, openedAt, liftedAt, isActive, endAt } = replayStates.get(episodeId);
  const startAt = openedAt !== null ? Math.max(openedAt, windowStart) : null;
  const duration = startAt !== null && endAt !== null ? Math.max(0, endAt - startAt) : 'UNKNOWN';
  const snapshot = opened?.candidate_snapshot;
  const candidatesKnown = snapshot?.status === 'complete' && Array.isArray(snapshot.candidates);
  const counts = { allowed: 0, blocked: 0, unknown: 0 };
  if (candidatesKnown) {
    for (const candidate of snapshot.candidates) {
      let result = 'unknown';
      const surface = candidate.surface;
      const blockedPaths = scope?.blocked_paths;
      const blockedEpics = scope?.blocked_epics;
      if (scope?.full_block === true) {
        result = 'blocked';
      } else if (scope?.scope_known === true && Array.isArray(blockedPaths) && blockedPaths.length > 0
        && candidate.scope_known === true && Array.isArray(surface) && surface.length > 0
        && surface.every(validPath) && blockedPaths.every(validPath)) {
        const sameEpic = typeof candidate.roadmap_epic === 'number' && Array.isArray(blockedEpics)
          && blockedEpics.includes(String(candidate.roadmap_epic));
        result = sameEpic || overlap(blockedPaths, surface) ? 'blocked' : 'allowed';
      }
      counts[result] += 1;
    }
  }
  const countValue = (key) => candidatesKnown ? counts[key] : 'UNKNOWN';
  const exposure = candidatesKnown && duration !== 'UNKNOWN'
    ? Object.fromEntries(Object.entries(counts).map(([key, count]) => [key, count * duration]))
    : 'UNKNOWN';
  output.push({
    episode_id: episodeId,
    opened_at: Number.isFinite(openedAt) ? iso(openedAt) : 'UNKNOWN',
    lifted_at: lifted ? iso(liftedAt) : isActive ? 'ACTIVE' : 'UNKNOWN',
    quarantine_seconds_in_window: duration,
    candidate_count: candidatesKnown ? snapshot.candidates.length : 'UNKNOWN',
    allowed: countValue('allowed'),
    blocked: countValue('blocked'),
    unknown: countValue('unknown'),
    candidate_exposure_seconds: exposure,
    failed_run_ids: scope?.failed_run_ids || opened?.failed_run_ids || 'UNKNOWN',
    failed_signatures: scope?.failed_signatures || opened?.failed_signatures || 'UNKNOWN',
    blocked_paths: scope?.blocked_paths || opened?.blocked_paths || 'UNKNOWN',
    blocked_epics: scope?.blocked_epics || opened?.blocked_epics || 'UNKNOWN',
    actual_saved_ticket_hours: 'UNKNOWN',
    history_status: opened && lifted && candidatesKnown ? 'recorded' : 'UNKNOWN',
  });
}

const recordedRuns = new Set(retainedEvents.flatMap((event) => event.failed_run_ids || []).map(String));
const legacyFaults = new Map();
for (const line of readText(faultFile).split(/\r?\n/)) {
  const [timestamp, , issue, signature, detail = ''] = line.split('\t');
  if (signature !== 'env:main-ci-red' || !/^\d+$/.test(timestamp || '') || Number(timestamp) < windowStart || Number(timestamp) > now) continue;
  const runId = detail.match(/main ci\.yml push run ([1-9][0-9]*)/)?.[1] || '';
  if (runId && recordedRuns.has(runId)) continue;
  const key = runId ? `legacy-run-${runId}` : `legacy-fault-${timestamp}-${issue || 'unknown'}`;
  if (!legacyFaults.has(key)) legacyFaults.set(key, { runId, timestamp: Number(timestamp) });
  else legacyFaults.get(key).timestamp = Math.min(legacyFaults.get(key).timestamp, Number(timestamp));
}
for (const [episodeId, fault] of legacyFaults) {
  output.push({
    episode_id: episodeId,
    opened_at: 'UNKNOWN',
    first_fault_at: iso(fault.timestamp),
    lifted_at: 'UNKNOWN',
    quarantine_seconds_in_window: 'UNKNOWN',
    failed_run_ids: fault.runId ? [Number(fault.runId)] : 'UNKNOWN',
    candidate_count: 'UNKNOWN',
    allowed: 'UNKNOWN',
    blocked: 'UNKNOWN',
    unknown: 'UNKNOWN',
    candidate_exposure_seconds: 'UNKNOWN',
    actual_saved_ticket_hours: 'UNKNOWN',
    history_status: 'UNKNOWN',
  });
}

if (malformedEvents.length) {
  output.push({
    episode_id: 'UNKNOWN', opened_at: 'UNKNOWN', lifted_at: 'UNKNOWN',
    quarantine_seconds_in_window: 'UNKNOWN', candidate_count: 'UNKNOWN',
    allowed: 'UNKNOWN', blocked: 'UNKNOWN', unknown: 'UNKNOWN',
    candidate_exposure_seconds: 'UNKNOWN', actual_saved_ticket_hours: 'UNKNOWN',
    history_status: 'UNKNOWN', malformed_event_lines: malformedEvents,
  });
}
if (!output.length) {
  output.push({
    episode_id: 'UNKNOWN', opened_at: 'UNKNOWN', lifted_at: 'UNKNOWN',
    quarantine_seconds_in_window: 'UNKNOWN', candidate_count: 'UNKNOWN',
    allowed: 'UNKNOWN', blocked: 'UNKNOWN', unknown: 'UNKNOWN',
    candidate_exposure_seconds: 'UNKNOWN', actual_saved_ticket_hours: 'UNKNOWN',
    history_status: 'UNKNOWN', reason: 'No retained episode evidence covers the seven-day window',
  });
}

for (const row of output) process.stdout.write(`${JSON.stringify(row)}\n`);
