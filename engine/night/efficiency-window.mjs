import { existsSync, readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';

export function readJsonlRecords(file) {
  if (!existsSync(file)) return [];
  return readFileSync(file, 'utf8').split(/\r?\n/).flatMap((line) => {
    if (!line.trim()) return [];
    try {
      return [JSON.parse(line)];
    } catch {
      return [];
    }
  });
}

export function readHourlyHistoryWindow(home, before, windowMs) {
  const beforeMs = typeof before === 'number' ? before : Date.parse(before || '');
  if (!Number.isFinite(beforeMs) || !Number.isFinite(windowMs) || windowMs <= 0) return [];
  const afterMs = beforeMs - windowMs;
  const firstMonth = new Date(afterMs);
  const lastMonth = new Date(beforeMs - 1);
  if (Number.isNaN(firstMonth.getTime()) || Number.isNaN(lastMonth.getTime())) return [];
  let files;
  try {
    files = readdirSync(path.join(home, 'metrics'))
      .filter((name) => /^efficiency-[0-9]{4}-[0-9]{2}\.jsonl$/.test(name))
      .sort();
  } catch {
    return [];
  }
  const lowerMonth = firstMonth.toISOString().slice(0, 7);
  const upperMonth = lastMonth.toISOString().slice(0, 7);
  const seen = new Set();
  const rows = [];
  for (const name of files) {
    const month = name.slice(11, 18);
    if (month < lowerMonth || month > upperMonth) continue;
    for (const row of readJsonlRecords(path.join(home, 'metrics', name))) {
      const key = row.event_id || row.sampled_at;
      if (key && seen.has(key)) continue;
      if (key) seen.add(key);
      if (row.record_type !== 'hourly' && !row.sampled_at) continue;
      const sampledAt = Date.parse(row.sampled_at || '');
      if (!Number.isFinite(sampledAt) || sampledAt < afterMs || sampledAt >= beforeMs) continue;
      rows.push(row);
    }
  }
  return rows;
}
