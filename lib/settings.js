// Settings shared with the native side.
//
// node is the only writer of settings.json; Swift watches the directory and
// reloads. Swift is the only writer of clipboard.owl (encrypted) and
// clipboard-meta.json — node never sees clipboard text, only the counts, and
// asks for a clear by dropping a marker file the watcher picks up.
//
// Writes go through a temp file + rename: a plain writeFileSync would hand the
// watcher a truncated file mid-write.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const DIR = path.join(os.homedir(), "Library/Application Support/Owl Cleaner");
const FILE = path.join(DIR, "settings.json");
const META = path.join(DIR, "clipboard-meta.json");
const CLEAR_REQUEST = path.join(DIR, "clipboard-clear.request");

const DEFAULTS = {
  version: 1,
  clipboard: {
    enabled: true,
    historySize: 1000,
    pageSize: 8,
    ignoreConcealed: true,
    ignorePrivateBrowsing: true,
    excludedApps: [],
    autoPaste: true,
  },
  breaks: {
    enabled: false,
    intervalMinutes: 50,
    durationSeconds: 300,
    skippable: true,
    customMessage: "",
    pauseWhenIdle: true,
    allDisplays: true,
  },
  care: {
    // Off by default: it sends package names and versions to OSV.dev.
    onlineVulnCheck: false,
    reminderEnabled: false,
    reminderDays: 14,
    ignoredPaths: [],
    hiddenSuggestions: [],
  },
};
const SECTIONS = ["clipboard", "breaks", "care"];

// Same bounds the Swift decoders apply, so a value can't round-trip differently
// depending on which side last touched it.
const BOUNDS = {
  clipboard: { historySize: [10, 5000], pageSize: [3, 20] },
  breaks: { intervalMinutes: [1, 240], durationSeconds: [5, 3600] },
  care: { reminderDays: [1, 90] },
};

const clamp = (v, [lo, hi]) => Math.min(Math.max(Math.round(v), lo), hi);

function coerce(section, key, value, fallback) {
  // Bundle identifiers. Deduped and capped so a runaway client can't grow the
  // file without bound; the shape is validated because Swift's decoder would
  // reject the whole section on a malformed entry.
  if (Array.isArray(fallback)) {
    if (!Array.isArray(value)) return fallback.slice();
    const max = section === "care" ? 1024 : 200; // paths outgrow bundle ids
    return [
      ...new Set(
        value.filter((v) => typeof v === "string" && v && v.length <= max),
      ),
    ].slice(0, 200);
  }
  if (typeof fallback === "boolean")
    return typeof value === "boolean" ? value : fallback;
  if (typeof fallback === "number") {
    if (!Number.isFinite(value)) return fallback;
    const bounds = BOUNDS[section] && BOUNDS[section][key];
    return bounds ? clamp(value, bounds) : Math.round(value);
  }
  if (typeof fallback === "string")
    return typeof value === "string" ? value.slice(0, 200) : fallback;
  return fallback;
}

function normalize(raw) {
  const out = { version: 1 };
  for (const section of SECTIONS) {
    out[section] = {};
    const given = (raw && raw[section]) || {};
    for (const [key, fallback] of Object.entries(DEFAULTS[section])) {
      out[section][key] = coerce(section, key, given[key], fallback);
    }
  }
  return out;
}

export function read() {
  try {
    return normalize(JSON.parse(fs.readFileSync(FILE, "utf8")));
  } catch (e) {
    // Seed the file on first run so it always exists on disk. Without this
    // there is no settings.json until the user first changes something, and
    // anything that removes it later reverts every choice with nothing to
    // show for it. node stays the only writer, so no race with the app.
    if (e.code === "ENOENT") {
      try {
        return write({});
      } catch {}
    } else console.error("settings: unreadable, using defaults —", e.message);
    return normalize({});
  }
}

// Read-modify-write of the whole object: a stale page POSTing one section must
// not wipe the other.
export function write(partial) {
  const merged = read();
  for (const section of SECTIONS) {
    if (partial && typeof partial[section] === "object" && partial[section]) {
      Object.assign(merged[section], partial[section]);
    }
  }
  const next = normalize(merged);
  fs.mkdirSync(DIR, { recursive: true });
  const tmp = FILE + ".tmp";
  fs.writeFileSync(tmp, JSON.stringify(next, null, 2));
  fs.renameSync(tmp, FILE);
  return next;
}

// Counts only. The history itself is encrypted and Swift-owned by design.
// `accessibility` rides along because only the native side can answer
// AXIsProcessTrusted(), and the settings pane needs it to explain why
// auto-paste isn't working.
export function clipboardMeta() {
  try {
    const m = JSON.parse(fs.readFileSync(META, "utf8"));
    return {
      count: m.count || 0,
      pinned: m.pinned || 0,
      bytes: m.bytes || 0,
      updatedAt: m.updatedAt || 0,
      accessibility: m.accessibility === true,
      running: true,
    };
  } catch {
    // No meta file means the native side has never run (e.g. `./run.sh` in a
    // browser). Don't claim Accessibility is missing — say nothing.
    return {
      count: 0,
      pinned: 0,
      bytes: 0,
      updatedAt: 0,
      accessibility: false,
      running: false,
    };
  }
}

// The web UI can't open an NSSavePanel or write the encrypted store, so these
// actions are requested by dropping a marker file the native side is already
// watching for. Same mechanism as the clear request.
const REQUESTS = {
  clear: "clipboard-clear.request",
  export: "clipboard-export.request",
  import: "clipboard-import.request",
  copyclip: "clipboard-copyclip.request",
};

export function request(kind) {
  const name = REQUESTS[kind];
  if (!name) throw new Error("unknown request");
  fs.mkdirSync(DIR, { recursive: true });
  fs.writeFileSync(path.join(DIR, name), "");
}

export function requestClipboardClear() {
  request("clear");
}

// CopyClip 2 keeps its history in a Core Data store here. Reporting the row
// count would mean opening an 80MB SQLite file on every settings load, so the
// UI only gets "is it there" — the native side counts when it actually imports.
const COPYCLIP_DB = path.join(
  os.homedir(),
  "Library/Application Support/CopyClip/copyclip.sqlite",
);

export function copyclipStatus() {
  try {
    const st = fs.statSync(COPYCLIP_DB);
    return { present: true, bytes: st.size, updatedAt: st.mtimeMs / 1000 };
  } catch {
    return { present: false, bytes: 0, updatedAt: 0 };
  }
}
