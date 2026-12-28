// Running-process snapshot. Deleting a live app's cache is the number one
// cause of genuine breakage, and until now nothing in the clean path checked.
//
// One `ps` call, no elevation, ~20 ms. For GUI apps `comm` is the full
// executable path (/Applications/Docker.app/Contents/MacOS/Docker), so
// truncating at ".app/" yields the bundle path directly and basename yields the
// process name for CLI owners (claude, node, qemu-system-aarch64).
//
// `ps` cannot report bundle ids, so those come from inverting the app list
// tools.js already builds and caches.

import { execFile } from "node:child_process";
import path from "node:path";

const emptySnapshot = () => ({
  appPaths: new Set(),
  names: new Set(),
  bundleIds: new Set(),
  // Which app bundle a match came from, so it can be asked to quit.
  pathByName: new Map(),
  pathByBundleId: new Map(),
});
const EMPTY = emptySnapshot();

let cached = EMPTY;
let cachedAt = 0;

/** Comma-separated app paths / process names, for tests. */
function fakeProcs() {
  const raw = process.env.OWL_FAKE_PROCS;
  if (!raw) return null;
  const lines = raw
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  return buildSnapshot(lines);
}

function buildSnapshot(lines) {
  const snap = emptySnapshot();
  const { appPaths, names, pathByName } = snap;
  for (const line of lines) {
    const name = path.basename(line);
    names.add(name);
    const i = line.indexOf(".app/");
    if (i === -1) continue;
    const appPath = line.slice(0, i + 4);
    appPaths.add(appPath);
    if (!pathByName.has(name)) pathByName.set(name, appPath);
  }
  return snap;
}

/**
 * Refresh the snapshot. `bundleIdByAppPath` is optional; pass the map built
 * from tools.listInstalledApps() to get bundle ids populated.
 */
export function refreshRunning(bundleIdByAppPath, cb = () => {}) {
  const fake = fakeProcs();
  if (fake) {
    cached = fake;
    cachedAt = Date.now();
    return cb(cached);
  }
  execFile("/bin/ps", ["-axo", "comm="], { maxBuffer: 8 << 20 }, (err, out) => {
    if (err) {
      // A failed ps must never block a scan or a delete — treat it as "nothing
      // is running" and let the static safety labels carry the decision.
      cached = EMPTY;
      cachedAt = Date.now();
      return cb(cached);
    }
    const snap = buildSnapshot(out.split("\n").filter(Boolean));
    if (bundleIdByAppPath)
      for (const p of snap.appPaths) {
        const id = bundleIdByAppPath.get(p);
        if (!id) continue;
        snap.bundleIds.add(id);
        snap.pathByBundleId.set(id, p);
      }
    cached = snap;
    cachedAt = Date.now();
    cb(cached);
  });
}

export function running() {
  return cached;
}

/** Memoized for `ttl` ms so a 500-item delete batch does one ps, not 500. */
export function runningFresh(ttl, bundleIdByAppPath, cb) {
  if (Date.now() - cachedAt < ttl) return cb(cached);
  refreshRunning(bundleIdByAppPath, cb);
}

/** Is this owner ({bundleId, name, appPath}) currently running? */
export function isRunning(owner, snap = cached) {
  if (!owner) return false;
  if (owner.appPath && snap.appPaths.has(owner.appPath)) return true;
  if (owner.bundleId && snap.bundleIds.has(owner.bundleId)) return true;
  if (owner.procName && snap.names.has(owner.procName)) return true;
  return false;
}

/** Bundle path of the running app behind this owner, or null (e.g. a CLI). */
export function runningAppPath(owner, snap = cached) {
  if (!owner) return null;
  if (owner.appPath && snap.appPaths.has(owner.appPath)) return owner.appPath;
  return (
    snap.pathByBundleId.get(owner.bundleId) ||
    snap.pathByName.get(owner.procName) ||
    null
  );
}
