// Boots the real server against a throwaway home.
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { mkFixture, rmFixture } from "./fixture.js";

const { home, h } = mkFixture();
const child = spawn(process.execPath, [path.join(path.dirname(fileURLToPath(import.meta.url)), "../server.js")], {
  env: { ...process.env, HOME: home, OWL_HOME: home, OWL_ALLOW_HOME_OVERRIDE: "1", PORT: "0", NATIVE_TOKEN: "t" },
  stdio: ["ignore", "pipe", "ignore"],
});
const port = await new Promise((resolve, reject) => {
  child.once("exit", () => reject(new Error("server exited")));
  child.stdout.on("data", (d) => {
    const m = String(d).match(/LISTENING (\d+)/);
    if (m) resolve(m[1]);
  });
});
test.after(() => {
  child.kill();
  rmFixture(home);
});
const call = async (p, body, headers = { "x-native-token": "t" }) => {
  const r = await fetch(`http://127.0.0.1:${port}/api/${p}`, { method: body ? "POST" : "GET", headers, body: body && JSON.stringify(body) });
  return { status: r.status, body: await r.json() };
};
const until = async (fn) => {
  for (let i = 0; i < 300; i++) {
    const v = await fn();
    if (v) return v;
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error("timed out");
};
const scan = async () => {
  await call("scan/start", {});
  return until(async () => {
    const s = (await call("state")).body;
    return s.scan.status === "done" && s;
  });
};

test("new routes need the token", async () => {
  for (const p of ["home", "security", "universal", "undo"]) assert.equal((await call(p, null, {})).status, 403, p);
});

test("the online check is refused until it is switched on", async () => {
  assert.equal((await call("security/deps", {})).status, 403);
});

test("scan, suggest, trash, undo, ignore", async () => {
  const state = await scan();
  const home1 = (await call("home")).body;
  assert.ok(Array.isArray(home1.suggestions));
  const auto = new Set(state.items.filter((i) => i.autoSelect).map((i) => i.id));
  for (const s of home1.suggestions.filter((s) => s.action === "clean")) for (const id of s.itemIds) assert.ok(auto.has(id));

  const target = state.items.find((i) => /DerivedData/.test(i.display) && i.autoSelect);
  assert.ok(target, "fixture DerivedData is pre-selected");
  const file = h("Library/Developer/Xcode/DerivedData/App-abc/Build/out.o");
  await call("delete", { ids: [target.id], mode: "trash" });
  await until(() => !fs.existsSync(file));
  const [entry] = await until(async () => { const l = (await call("undo")).body.items; return l.length && l; });
  assert.equal((await call("undo", { id: entry.id })).status, 200);
  assert.ok(fs.existsSync(file));

  const other = state.items.find((i) => i.autoSelect && i.id !== target.id);
  await call("ignore", { id: other.id });
  const again = (await call("state")).body.items.find((i) => i.id === other.id);
  assert.equal(again.autoSelect, false);
  await call("suggestions/reset", {});
  assert.equal((await call("state")).body.items.find((i) => i.id === other.id).autoSelect, true);
});
