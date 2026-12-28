// Path-level delete guard, extracted so it can be unit-tested directly
// (server.js starts listening on import, which a test cannot do). This is the
// strongest safety invariant in the codebase: nothing outside the allowed
// roots, no protected exact path, no traversal, nothing shallow, and Keychains
// and Preferences unreachable even via a subpath.

import fs from "node:fs";
import path from "node:path";
import { HOME } from "./categories.js";

export const BANNED_EXACT = new Set([
  "/",
  "/System",
  "/Library",
  "/Users",
  "/Applications",
  "/private",
  "/var",
  "/etc",
  "/usr",
  "/bin",
  "/opt",
  HOME,
  path.join(HOME, "Desktop"),
  path.join(HOME, "Documents"),
  path.join(HOME, "Downloads"),
  path.join(HOME, "Pictures"),
  path.join(HOME, "Movies"),
  path.join(HOME, "Music"),
  path.join(HOME, "Library"),
  path.join(HOME, "Library/Application Support"),
  path.join(HOME, "Library/Caches"),
  path.join(HOME, "Library/Developer"),
  path.join(HOME, "Library/Keychains"),
  path.join(HOME, "Library/Preferences"),
]);
export const ALLOWED_ROOTS = [HOME + "/", "/Library/Caches/", "/Library/Logs/"];

export function validateDeletablePath(p) {
  // Throws with a reason when the path must not be deleted.
  if (typeof p !== "string" || !path.isAbsolute(p))
    throw new Error("invalid path");
  const norm = path.normalize(p);
  if (norm.includes("..")) throw new Error("invalid path");
  if (BANNED_EXACT.has(norm)) throw new Error("protected path");
  if (!ALLOWED_ROOTS.some((r) => norm.startsWith(r)))
    throw new Error("outside allowed roots");
  if (norm.split("/").filter(Boolean).length < 3)
    throw new Error("path too shallow");
  // Keychains / Preferences must never be reachable even via subpaths
  for (const banned of ["/Library/Keychains/", "/Library/Preferences/"]) {
    if (norm.startsWith(HOME + banned)) throw new Error("protected path");
  }
  return norm;
}


/**
 * Would the delete pipeline refuse this item wherever it's run? The scanner
 * asks when registering, so nothing is ever offered that can only fail:
 * Homebrew's Flutter cache lives in /opt/homebrew, for instance.
 */
export function canEverDelete({ kind, path: p, paths, real }) {
  try {
    const targets = kind === "files" ? paths : [p];
    // Rules first: a missing file must not cut these checks short.
    for (const t of targets) validateDeletablePath(t);
    if (kind !== "files") validateDeletablePath(real);
    for (const t of targets)
      if (fs.lstatSync(t).isSymbolicLink()) return false;
    return true;
  } catch (e) {
    // Vanished mid-scan: the delete path already reports that properly.
    return e.code === "ENOENT";
  }
}
