// Append-only operation history log — mirrors mole's `mo history` /
// operations.log. One JSON object per line so a crash mid-write never
// corrupts prior entries and the file stays trivially greppable.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const DIR = path.join(os.homedir(), "Library/Logs/owl-cleaner");
const FILE = path.join(DIR, "operations.log");
const RECLAIMED_FILE = path.join(DIR, "reclaimed.json");
const MAX_READ_BYTES = 2 * 1024 * 1024; // cap tail-read cost on a long-lived log

let ready = false;
function ensureDir() {
  if (ready) return;
  try {
    fs.mkdirSync(DIR, { recursive: true });
  } catch {}
  ready = true;
}

// Fire-and-forget: a logging failure must never break the operation it's
// describing, so this only ever swallows errors.
export function append(action, detail) {
  if (process.env.MO_NO_OPLOG === "1") return;
  ensureDir();
  const line =
    JSON.stringify({ time: new Date().toISOString(), action, ...detail }) +
    "\n";
  try {
    fs.appendFileSync(FILE, line);
  } catch {}
}

export function recent(limit = 200) {
  let fd;
  try {
    const st = fs.statSync(FILE);
    fd = fs.openSync(FILE, "r");
    const size = st.size;
    const readSize = Math.min(size, MAX_READ_BYTES);
    const buf = Buffer.alloc(readSize);
    fs.readSync(fd, buf, 0, readSize, size - readSize);
    const lines = buf.toString("utf8").split("\n").filter(Boolean);
    const entries = [];
    for (let i = lines.length - 1; i >= 0 && entries.length < limit; i--) {
      try {
        entries.push(JSON.parse(lines[i]));
      } catch {}
    }
    return entries;
  } catch {
    return [];
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
  }
}

// "Space freed" is a lifetime counter, not a per-process one — without this
// it silently resets to 0 every time the app relaunches (a fresh server
// process each time), which reads as "it never counts anything".
export function getReclaimed() {
  try {
    return JSON.parse(fs.readFileSync(RECLAIMED_FILE, "utf8")).bytes || 0;
  } catch {
    return 0;
  }
}

export function setReclaimed(bytes) {
  ensureDir();
  try {
    fs.writeFileSync(RECLAIMED_FILE, JSON.stringify({ bytes }));
  } catch {}
}
