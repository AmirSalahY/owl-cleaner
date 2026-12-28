import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { mkFixture, rmFixture } from "./fixture.js";

const { home, h } = mkFixture();
process.env.OWL_ALLOW_HOME_OVERRIDE = "1";
process.env.OWL_HOME = home;
test.after(() => rmFixture(home));

const { buildSuggestions, MAX_SUGGESTIONS } = await import("../lib/suggestions.js");
const { classify } = await import("../lib/policy.js");
const trends = await import("../lib/trends.js");
const undo = await import("../lib/undo.js");

const GB = 1024 ** 3;
const item = (o) => {
  const i = { id: Math.random().toString(36), group: "xcode", display: "~/x", safety: "safe", status: "done", bytes: GB, sized: true, badges: [], ...o };
  classify(i, { fda: true });
  return i;
};

test("clean suggestions contain only pre-selected items", () => {
  const items = [item({}), item({ runningApp: true }), item({ noTotal: true }), item({ ignored: true })];
  const [s] = buildSuggestions(items);
  assert.equal(s.action, "clean");
  assert.deepEqual(s.itemIds, [items[0].id]);
  assert.equal(s.bytes, GB);
});

test("caution items are only ever offered for review", () => {
  const out = buildSuggestions([item({ group: "installers", safety: "caution" })]);
  assert.equal(out[0].action, "review");
  assert.deepEqual(out[0].itemIds, []);
});

test("owned items are never suggested", () => {
  assert.deepEqual(buildSuggestions([item({ group: "personal", safety: "risky" })]), []);
});

test("ranking, hiding, the size floor and the cap", () => {
  const items = ["a", "b", "c", "d", "e", "f", "g", "h"].map((group, n) => item({ group, bytes: (n + 1) * GB }));
  items.push(item({ group: "tiny", bytes: 1024 }));
  const out = buildSuggestions(items, { hidden: ["clean:h"] });
  assert.equal(out.length, MAX_SUGGESTIONS);
  assert.equal(out[0].group, "g");
  assert.ok(!out.some((s) => s.group === "tiny"));
});

test("an ignored item is never pre-selected", () => {
  const i = item({ ignored: true });
  assert.equal(i.autoSelect, false);
  assert.ok(i.blockers.includes("ignored"));
});

test("growth compares the last two scans", () => {
  const f = h("history.json");
  assert.equal(trends.growth(trends.read(f)), null);
  trends.record({ at: 1, groups: { xcode: GB, node: GB } }, f);
  trends.record({ at: 2, groups: { xcode: 3 * GB, node: GB, docker: 4 * GB } }, f);
  const g = trends.growth(trends.read(f));
  assert.equal(g.since, 1);
  assert.deepEqual(g.grew, [{ group: "docker", bytes: 4 * GB }, { group: "xcode", bytes: 2 * GB }]);
});

test("undo puts items back, never overwrites, and only trusts the same file", () => {
  const f = h("undo.json");
  const from = h("Library/Caches/thing/data");
  const to = h(".Trash/data");
  fs.mkdirSync(path.dirname(from), { recursive: true });
  const trash = (text) => {
    fs.writeFileSync(to, text);
    return undo.record("Thing", 5, [{ from, to, ino: fs.lstatSync(to).ino }], f);
  };

  let id = trash("one");
  assert.equal(undo.list(f).length, 1);
  undo.restore(id, f);
  assert.equal(fs.readFileSync(from, "utf8"), "one");
  assert.equal(undo.list(f).length, 0);

  id = trash("two");
  assert.throws(() => undo.restore(id, f), /newer copy/);
  assert.equal(fs.readFileSync(from, "utf8"), "one");
  assert.equal(undo.list(f).length, 1, "still offered after a blocked restore");

  fs.rmSync(from);
  fs.renameSync(to, to + ".moved"); // keep the inode in use
  fs.writeFileSync(to, "someone else's file");
  assert.equal(undo.list(f).length, 0);
  assert.throws(() => undo.restore(id, f), /no longer in the Trash/);
});

test("undo refuses protected destinations", () => {
  const f = h("undo2.json");
  const to = h(".Trash/p");
  fs.writeFileSync(to, "x");
  const id = undo.record("P", 1, [{ from: h("Library/Preferences/p"), to, ino: fs.lstatSync(to).ino }], f);
  assert.throws(() => undo.restore(id, f), /protected path/);
});
