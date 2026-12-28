// One small line per finished scan, so the app can say what grew since last
// time. Sizes per category only; no file names.

import fs from "node:fs";
import path from "node:path";
import { HOME } from "./categories.js";

const FILE = path.join(HOME, "Library/Application Support/Owl Cleaner/scan-history.json");
const KEEP = 60;
export const MIN_GROWTH = 100 * 1024 * 1024;

export function read(file = FILE) {
  try {
    const v = JSON.parse(fs.readFileSync(file, "utf8"));
    return Array.isArray(v) ? v.filter((e) => e && e.at && e.groups) : [];
  } catch {
    return [];
  }
}

export function summarize(items, free, at = Date.now()) {
  const groups = {};
  for (const i of items) {
    if (i.noTotal || i.deleteMode === "thin") continue;
    if (["deleted", "gone", "missing"].includes(i.status)) continue;
    groups[i.group] = (groups[i.group] || 0) + (i.bytes || 0);
  }
  return { at, free: free ?? null, groups };
}

export function record(entry, file = FILE) {
  const next = [...read(file), entry].slice(-KEEP);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = file + ".tmp";
  fs.writeFileSync(tmp, JSON.stringify(next));
  fs.renameSync(tmp, file);
}

/** What grew between the last two scans, biggest first. */
export function growth(history) {
  if (history.length < 2) return null;
  const [prev, cur] = history.slice(-2);
  const grew = Object.entries(cur.groups)
    .map(([group, bytes]) => ({ group, bytes: bytes - (prev.groups[group] || 0) }))
    .filter((g) => g.bytes >= MIN_GROWTH)
    .sort((a, b) => b.bytes - a.bytes);
  return { since: prev.at, grew };
}
