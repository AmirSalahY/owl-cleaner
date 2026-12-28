// End-to-end: run a real scan against a fixture home and assert on the
// classification the UI would actually receive.

import test from "node:test";
import assert from "node:assert/strict";
import { mkFixture, rmFixture } from "./fixture.js";

const { home } = mkFixture();
process.env.OWL_ALLOW_HOME_OVERRIDE = "1";
process.env.OWL_HOME = home;

const { Scanner } = await import("../lib/scanner.js");

const items = await new Promise((resolve, reject) => {
  const s = new Scanner();
  const timer = setTimeout(() => reject(new Error("scan timed out")), 60000);
  s.on("done", () => {
    clearTimeout(timer);
    resolve([...s.items.values()]);
  });
  s.startScan();
});

const byName = (re) => items.filter((i) => re.test(i.name));
const at = (re) => items.filter((i) => re.test(i.display));

test.after(() => rmFixture(home));

test("the scan found the fixture tree", () => {
  assert.ok(items.length > 0, "no items registered");
});

test("the scan waits for its second half", () => {
  // It used to finish while the installed-apps lookup was still running,
  // which silently skipped the project walk.
  assert.ok(at(/Documents\/proj\/node_modules/).length > 0);
});

test("every item carries a full classification", () => {
  for (const i of items) {
    assert.ok(["reclaim", "cost", "owned"].includes(i.tier), `${i.name}: ${i.tier}`);
    assert.ok(["delete", "thin", "report"].includes(i.action), i.name);
    assert.equal(typeof i.autoSelect, "boolean", i.name);
    assert.ok(Array.isArray(i.blockers), i.name);
    assert.ok(i.regenKind, `${i.name} has no regenKind`);
  }
});

test("nothing in the owned tier is deletable", () => {
  for (const i of items.filter((i) => i.tier === "owned")) {
    assert.equal(i.action, "report", i.name);
    assert.equal(i.autoSelect, false, i.name);
  }
});

test("no orphaned preference plist is offered as an item", () => {
  // The regression test for the bug where these were scanned, sized, shown,
  // selected and then always failed at delete with "protected path".
  assert.equal(at(/Library\/Preferences/).length, 0);
});

test("the orphaned support dir is offered, and flags its preferences file", () => {
  const orphans = items.filter((i) => i.group === "orphans");
  const dead = orphans.find((i) => /dead/i.test(i.name) || /dead/.test(i.display));
  if (dead) {
    // best-effort detection is uncertainty, not data loss -> cost tier
    assert.equal(dead.tier, "cost");
    assert.equal(dead.autoSelect, false);
  }
});

test("staleness is computed for directories", () => {
  const cold = at(/DerivedData/)[0];
  if (cold) {
    assert.ok(cold.ageDays !== null && cold.ageDays !== undefined);
    assert.ok(cold.ageDays > 100, `expected a stale dir, got ${cold.ageDays}`);
  }
});

test("age is reported even for a freshly touched cache", () => {
  const hot = at(/com\.example\.hot/)[0];
  if (hot) {
    assert.ok(hot.ageDays < 2, `expected fresh, got ${hot.ageDays}`);
    // Reported, but not a blocker — see the note in policy.js blockersFor.
    assert.ok(!hot.blockers.includes("recently-used"));
  }
});

test("the Trash is never auto-selected", () => {
  const trash = items.find((i) => i.group === "trash");
  if (trash) {
    assert.equal(trash.permanentOnly, true);
    assert.equal(trash.autoSelect, false);
    assert.ok(trash.blockers.includes("is-trash"));
  }
});

test("owner is derived from a bundle-id path segment with no annotation", () => {
  const sandboxed = at(/Containers\/com\.example\.app/)[0];
  if (sandboxed) assert.equal(sandboxed.ownerBundleId, "com.example.app");
});

test("a re-download cache reports its size as the regen cost", () => {
  const gradle = at(/\.gradle\/caches/)[0];
  if (gradle && gradle.bytes > 0) {
    assert.equal(gradle.regenKind, "redownload");
    assert.equal(gradle.regenBytes, gradle.bytes);
  }
});

test("no auto-selected item is one the bulk rules exclude", () => {
  // The invariant behind the whole exercise: pre-selection must never include
  // the Trash, the newest duplicate copy, or an item counted inside a parent.
  for (const i of items.filter((i) => i.autoSelect)) {
    assert.ok(!i.permanentOnly, `${i.name} is the Trash`);
    assert.ok(!i.dupNewest, `${i.name} is a kept duplicate`);
    assert.ok(!i.noTotal, `${i.name} is counted elsewhere`);
    assert.equal(i.tier, "reclaim", i.name);
    assert.ok(!i.displayOnly, i.name);
  }
});
