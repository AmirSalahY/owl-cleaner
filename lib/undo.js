// Remembers where items went when they were moved to the Trash, so they can be
// put back from the app.

import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { HOME } from "./categories.js";
import { validateDeletablePath } from "./guard.js";

const FILE = path.join(HOME, "Library/Application Support/Owl Cleaner/trash-undo.json");
const TRASH = path.join(HOME, ".Trash") + "/";
const KEEP = 200;

function load(file) {
  try {
    const v = JSON.parse(fs.readFileSync(file, "utf8"));
    return Array.isArray(v) ? v : [];
  } catch {
    return [];
  }
}

function save(list, file) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = file + ".tmp";
  fs.writeFileSync(tmp, JSON.stringify(list), { mode: 0o600 });
  fs.renameSync(tmp, file);
}

const inTrash = (m) => {
  try {
    // The inode proves it is still the same thing, not a later namesake.
    return fs.lstatSync(m.to).ino === m.ino;
  } catch {
    return false;
  }
};

export function record(name, bytes, moves, file = FILE) {
  if (!moves.length) return null;
  const entry = { id: crypto.randomUUID(), at: Date.now(), name, bytes: bytes || 0, moves };
  save([...load(file), entry].slice(-KEEP), file);
  return entry.id;
}

/** Entries that can still be put back, newest first. */
export function list(file = FILE) {
  return load(file)
    .filter((e) => e.moves.some(inTrash))
    .map(({ id, at, name, bytes }) => ({ id, at, name, bytes }))
    .reverse();
}

/**
 * Put an entry back. Never overwrites: if something new sits at the original
 * location (a cache that has already regrown), that part stays in the Trash.
 */
export function restore(id, file = FILE) {
  const all = load(file);
  const entry = all.find((e) => e.id === id);
  if (!entry) throw new Error("That item is no longer in the undo list.");
  let restored = 0;
  const left = [];
  let blocked = 0;
  for (const m of entry.moves) {
    if (!inTrash(m)) continue;
    if (!path.normalize(m.to).startsWith(TRASH)) continue;
    validateDeletablePath(m.from);
    if (fs.existsSync(m.from)) {
      blocked++;
      left.push(m);
      continue;
    }
    fs.mkdirSync(path.dirname(m.from), { recursive: true });
    fs.renameSync(m.to, m.from);
    restored++;
  }
  save(
    left.length
      ? all.map((e) => (e.id === id ? { ...e, moves: left } : e))
      : all.filter((e) => e.id !== id),
    file,
  );
  if (!restored)
    throw new Error(
      blocked
        ? "A newer copy already exists at the original location, so nothing was replaced."
        : "It is no longer in the Trash.",
    );
  return { name: entry.name, bytes: left.length ? 0 : entry.bytes, restored, blocked };
}
