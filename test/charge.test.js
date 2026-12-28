// A request file being written is not evidence that anything was applied: it
// succeeds with the daemon dead. These cover what does count.

import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const { daemonRequest } = await import("../lib/tools.js");

const setup = () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "owl-charge-"));
  return {
    dir,
    request: path.join(dir, "request.json"),
    status: path.join(dir, "battery-status.json"),
  };
};
const send = (dir, health = "running") =>
  new Promise((resolve) =>
    daemonRequest({ limit: 90 }, (err, st) => resolve({ err, st }), {
      dir,
      timeoutMs: 400,
      pollMs: 20,
      health: (cb) => cb(health),
    }),
  );
// Stands in for the daemon: consume the request, then publish a status.
const daemon = (t, makeStatus) => {
  const timer = setInterval(() => {
    if (!fs.existsSync(t.request)) return;
    const req = JSON.parse(fs.readFileSync(t.request, "utf8"));
    fs.rmSync(t.request);
    fs.writeFileSync(t.status, JSON.stringify(makeStatus(req)));
  }, 10);
  return () => clearInterval(timer);
};

for (const state of ["failing", "stopped", "not installed", "unknown"]) {
  test(`daemon ${state}: fails at once and leaves no request behind`, async () => {
    const t = setup();
    assert.equal((await send(t.dir, state)).err, "no-daemon");
    assert.deepEqual(fs.readdirSync(t.dir), []);
  });
}

test("unacknowledged request times out and is withdrawn", async () => {
  const t = setup();
  fs.writeFileSync(t.status, JSON.stringify({ updatedAt: 1, pid: 1 }));
  assert.equal((await send(t.dir)).err, "no-ack");
  assert.equal(fs.existsSync(t.request), false);
});

test("timeout leaves a newer request alone", async () => {
  const t = setup();
  setTimeout(() => fs.writeFileSync(t.request, '{"id":"newer"}'), 100);
  assert.equal((await send(t.dir)).err, "no-ack");
  assert.equal(JSON.parse(fs.readFileSync(t.request, "utf8")).id, "newer");
});

test("succeeds once the daemon echoes the id, passing its status on", async () => {
  const t = setup();
  const stop = daemon(t, (r) => ({
    lastRequestId: r.id,
    pid: 1,
    lastError: "x",
  }));
  const { err, st } = await send(t.dir);
  stop();
  assert.equal(err, null);
  assert.equal(st.lastError, "x");
});

test("an acknowledgement of a different request doesn't count", async () => {
  const t = setup();
  const stop = daemon(t, () => ({
    lastRequestId: "other",
    pid: 1,
    updatedAt: Date.now() / 1000 + 5,
  }));
  assert.equal((await send(t.dir)).err, "no-ack");
  stop();
});

test("older daemon without ids: consumed request plus fresh status counts", async () => {
  const t = setup();
  const stop = daemon(t, () => ({ updatedAt: Date.now() / 1000 + 1 }));
  assert.equal((await send(t.dir)).err, null);
  stop();
});
