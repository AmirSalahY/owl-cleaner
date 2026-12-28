// Which app a path belongs to, whether it's open, and which bundle to ask to
// quit. Getting the last one wrong closes the wrong app.

import test from "node:test";
import assert from "node:assert/strict";
import os from "node:os";
import path from "node:path";

process.env.OWL_FAKE_PROCS = [
  "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper",
  "/Applications/Visual Studio Code.app/Contents/MacOS/Code",
  "/opt/homebrew/bin/colima",
].join(",");

const { ownerFor, isSelf } = await import("../lib/owners.js");
const { refreshRunning, running, isRunning, runningAppPath } = await import(
  "../lib/procs.js"
);
const lib = (...p) => path.join(os.homedir(), "Library", ...p);
refreshRunning();

test("owner names never show a raw bundle id", () => {
  const o = ownerFor({ path: lib("Caches/com.colliderli.iina") });
  assert.equal(o.name, "Iina");
  assert.equal(o.bundleId, "com.colliderli.iina");
});

test("Owl Cleaner's own files are recognised however they're matched", () => {
  assert.ok(isSelf(ownerFor({ path: lib("Caches/com.owlcleaner.owl-cleaner") })));
  assert.ok(isSelf(ownerFor({ path: lib("Application Support/Owl Cleaner") })));
  assert.ok(!isSelf(ownerFor({ path: lib("Caches/com.colliderli.iina") })));
  assert.ok(!isSelf(null));
});

test("a running app resolves to its outermost bundle", () => {
  const app = "/Applications/Visual Studio Code.app";
  assert.equal(runningAppPath({ procName: "Code" }, running()), app);
  assert.equal(runningAppPath({ procName: "Code Helper" }, running()), app);
});

test("bundle ids resolve through the app map", () => {
  const snap = { ...running(), bundleIds: new Set(["x.y"]), pathByBundleId: new Map([["x.y", "/A.app"]]) };
  assert.equal(runningAppPath({ bundleId: "x.y" }, snap), "/A.app");
});

test("a running CLI has no app to quit", () => {
  assert.ok(isRunning({ procName: "colima" }));
  assert.equal(runningAppPath({ procName: "colima" }), null);
  assert.equal(runningAppPath({ procName: "absent" }), null);
  assert.equal(runningAppPath(null), null);
});
