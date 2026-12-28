// Pure table test over the delete-path guard. No fixture filesystem needed —
// validateDeletablePath is a pure function of the path string plus HOME.
//
// This is the regression guard for the orphan-preferences bug: those items used
// to be scanned, sized, shown and selectable, then always fail here.

import test from "node:test";
import assert from "node:assert/strict";
import os from "node:os";
import path from "node:path";

const HOME = os.homedir();
const h = (...p) => path.join(HOME, ...p);

const { validateDeletablePath, canEverDelete } = await import("../lib/guard.js");

const ALLOWED = [
  h("Library/Caches/com.example.app"),
  h("Library/Developer/Xcode/DerivedData"),
  h(".gradle/caches"),
  h("Documents/project/node_modules"),
  "/Library/Caches/com.example",
  "/Library/Logs/DiagnosticReports",
];

const REJECTED = [
  // exact protected roots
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
  h("Desktop"),
  h("Documents"),
  h("Downloads"),
  h("Library"),
  h("Library/Application Support"),
  h("Library/Caches"),
  h("Library/Developer"),
  h("Library/Keychains"),
  h("Library/Preferences"),
  // keychains and preferences must be unreachable via subpaths too — this is
  // what makes the orphan-prefs items undeletable, and why the scanner must
  // not offer them at all rather than this guard being loosened
  h("Library/Keychains/login.keychain-db"),
  h("Library/Preferences/com.dead.app.plist"),
  h("Library/Preferences/ByHost/com.dead.app.plist"),
  // traversal and shape
  h("Library/Caches/../../../etc/passwd"),
  "relative/path",
  "",
  // outside the allowed roots
  "/tmp/whatever",
  "/System/Library/Caches/foo",
  // too shallow
  "/Library/Caches",
];

test("allowed paths validate", () => {
  for (const p of ALLOWED)
    assert.doesNotThrow(() => validateDeletablePath(p), `should allow ${p}`);
});

test("protected paths are rejected", () => {
  for (const p of REJECTED)
    assert.throws(() => validateDeletablePath(p), `should reject ${p}`);
});

test("no path under ~/Library/Preferences is ever deletable", () => {
  // The scanner must therefore not register orphaned .plists as items.
  for (const name of ["a.plist", "com.x.y.plist", "sub/deep.plist"])
    assert.throws(() => validateDeletablePath(h("Library/Preferences", name)));
});

test("items the guard would refuse are not offered", () => {
  const item = (p, real = p) => ({ kind: "dir", path: p, real });
  const ok = h("Library/Caches/com.example.app");
  const brew = "/opt/homebrew/share/flutter/bin/cache";
  assert.ok(canEverDelete(item(ok)));
  assert.ok(!canEverDelete(item(brew)));
  // a path at home that really leads somewhere else
  assert.ok(!canEverDelete(item(ok, brew)));
  // one bad file spoils the group
  assert.ok(!canEverDelete({ kind: "files", paths: [ok, brew] }));
});
