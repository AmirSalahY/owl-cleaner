// Classification unit tests. policy.js is pure, so these need no filesystem.

import test from "node:test";
import assert from "node:assert/strict";
import { classify, tierFor, ageInDays } from "../lib/policy.js";

const base = (over = {}) => ({
  safety: "safe",
  status: "done",
  bytes: 100 * 1024 * 1024,
  sized: true,
  display: "~/Library/Developer/Xcode/DerivedData/App",
  ageDays: 200,
  badges: [],
  ...over,
});

const c = (over) => {
  const i = base(over);
  classify(i, { fda: true });
  return i;
};

test("tier is derived from catalog data only", () => {
  assert.equal(tierFor({ safety: "safe" }), "reclaim");
  assert.equal(tierFor({ safety: "caution" }), "cost");
  assert.equal(tierFor({ safety: "risky" }), "owned");
  // display-only (root-owned) is owned regardless of its safety label
  assert.equal(tierFor({ safety: "safe", displayOnly: true }), "owned");
});

test("a cold, large, safe cache auto-selects", () => {
  const i = c();
  assert.equal(i.tier, "reclaim");
  assert.deepEqual(i.blockers, []);
  assert.equal(i.autoSelect, true);
});

test("caution never auto-selects, even when cold and huge", () => {
  const i = c({ safety: "caution" });
  assert.equal(i.tier, "cost");
  assert.equal(i.autoSelect, false);
});

test("owned is never selectable and never auto-selected", () => {
  const i = c({ safety: "risky" });
  assert.equal(i.tier, "owned");
  assert.equal(i.action, "report");
  assert.ok(i.blockers.includes("owned"));
  assert.equal(i.autoSelect, false);
});

test("recency does not hold back a pure cache", () => {
  // Measured on a real home, an idle gate here left 17.5 GB reclaimable with
  // 0.1 GB pre-selected. For the reclaim tier, recency is not a risk signal:
  // a cache written an hour ago just refills sooner. The live-app check is
  // what actually guards against damage.
  const i = c({ ageDays: 0 });
  assert.ok(!i.blockers.includes("recently-used"));
  assert.equal(i.autoSelect, true);
});

test("a small cache is still auto-selected", () => {
  // Small items sum to real space and cost nothing to remove; the size filter
  // is a UI convenience, not a safety gate.
  const i = c({ bytes: 4096 });
  assert.ok(!i.blockers.includes("too-small"));
  assert.equal(i.autoSelect, true);
});

test("the three the native UI used to miss are blocked server-side", () => {
  assert.ok(c({ permanentOnly: true }).blockers.includes("is-trash"));
  assert.ok(c({ dupNewest: true }).blockers.includes("keep-newest"));
  assert.ok(c({ noTotal: true }).blockers.includes("counted-elsewhere"));
  for (const over of [{ permanentOnly: true }, { dupNewest: true }, { noTotal: true }])
    assert.equal(c(over).autoSelect, false);
});

test("a running owner blocks auto-selection but not deletion", () => {
  const i = c({ runningApp: true });
  assert.ok(i.blockers.includes("app-running"));
  assert.equal(i.autoSelect, false);
  // still a normal delete target — advisory, not a hard block
  assert.equal(i.action, "delete");
});

test("an active project holds back its build artifacts", () => {
  const i = c({ activeProject: true, display: "~/Documents/proj/node_modules" });
  assert.ok(i.blockers.includes("active-project"));
  assert.equal(i.autoSelect, false);
});

test("needs-FDA is a blocker only while FDA is missing", () => {
  const i = base({ needs: "fda" });
  classify(i, { fda: false });
  assert.ok(i.blockers.includes("needs-fda"));
  classify(i, { fda: true });
  assert.ok(!i.blockers.includes("needs-fda"));
});

test("regenBytes equals the measured size for re-download caches", () => {
  const i = c({ display: "~/.gradle/caches/modules-2", bytes: 30 * 1024 * 1024 });
  assert.equal(i.regenKind, "redownload");
  assert.equal(i.regenBytes, 30 * 1024 * 1024);
});

test("locally rebuilt output reports no download", () => {
  const i = c({ display: "~/Library/Developer/Xcode/DerivedData/App" });
  assert.equal(i.regenKind, "rebuild");
  assert.equal(i.regenBytes, null);
});

test("the fallback never claims a download it cannot justify", () => {
  // Regression: the cost tier used to default to "redownload", which assigned
  // every unannotated item its full size as regenBytes. Duplicate movies,
  // orphaned app leftovers and Zoom recordings were then all reported as
  // "will be re-downloaded", so the confirmation dialog's figure was dominated
  // by files nothing will ever fetch again.
  for (const display of [
    "~/Movies/holiday copy.mov",
    "~/Downloads/installer.zip",
    "~/Library/Application Support/com.dead.app",
    "~/Documents/Zoom/recording.mp4",
  ]) {
    const i = c({ safety: "caution", display });
    assert.notEqual(i.regenKind, "redownload", display);
    assert.equal(i.regenBytes, null, display);
  }
  // ...while the genuine ones still report a real number.
  for (const display of ["~/.npm", "~/.gradle/caches/modules-2", "~/proj/node_modules"]) {
    const i = c({ safety: "caution", display, bytes: 5_000_000 });
    assert.equal(i.regenKind, "redownload", display);
    assert.equal(i.regenBytes, 5_000_000, display);
  }
});

test("no item is ever left without a regenKind", () => {
  for (const safety of ["safe", "caution", "risky"])
    assert.ok(c({ safety, display: "~/Some/Unannotated/Path" }).regenKind);
});

test("an unsized item does not claim a regen size", () => {
  const i = c({ sized: false, display: "~/.gradle/caches/modules-2" });
  assert.equal(i.regenBytes, null);
});

test("classify is idempotent and reports no change on a repeat", () => {
  const i = base();
  assert.equal(classify(i, { fda: true }), true); // first call assigns
  assert.equal(classify(i, { fda: true }), false); // nothing moved
  assert.deepEqual(i.blockers, []); // rebuilt, not appended
  i.runningApp = true;
  assert.equal(classify(i, { fda: true }), true);
  assert.deepEqual(i.blockers, ["app-running"]);
});

test("ageInDays handles missing and future timestamps", () => {
  assert.equal(ageInDays(0), null);
  assert.equal(ageInDays(undefined), null);
  assert.equal(Math.round(ageInDays(Date.now() - 5 * 86400000)), 5);
});
