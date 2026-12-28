import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import {
  readFat, nativeSlice, slimApp, signatureValid, leaveAloneReason,
  NATIVE_CPU, CPU_ARM64, CPU_X86_64,
} from "../lib/thin.js";

const OTHER = NATIVE_CPU === CPU_ARM64 ? CPU_X86_64 : CPU_ARM64;

function macho(cpu, size) {
  const b = Buffer.alloc(size, 0x5a);
  b.writeUInt32BE(0xcffaedfe, 0);
  b.writeUInt32LE(cpu, 4);
  return b;
}
function fat(cpus, size = 20000) {
  const head = Buffer.alloc(4096);
  head.writeUInt32BE(0xcafebabe, 0);
  head.writeUInt32BE(cpus.length, 4);
  const bodies = cpus.map((cpu, i) => {
    head.writeUInt32BE(cpu, 8 + i * 20);
    head.writeUInt32BE(4096 + i * size, 16 + i * 20);
    head.writeUInt32BE(size, 20 + i * 20);
    return macho(cpu, size);
  });
  return Buffer.concat([head, ...bodies]);
}
function mkApp(t, cpus = [OTHER, NATIVE_CPU]) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "owl-thin-")));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const app = path.join(root, "Demo.app");
  const exe = path.join(app, "Contents/MacOS/Demo");
  fs.mkdirSync(path.dirname(exe), { recursive: true });
  fs.writeFileSync(exe, fat(cpus), { mode: 0o755 });
  return { root, app, exe };
}

test("reads slices and picks exactly one native slice", (t) => {
  const { exe } = mkApp(t);
  const slices = readFat(exe);
  assert.equal(slices.length, 2);
  assert.equal(nativeSlice(slices).cputype, NATIVE_CPU);
  // arm64 + arm64e share a cputype: ambiguous, so never touched
  assert.equal(nativeSlice([slices[1], slices[1], slices[0]]), null);
  assert.equal(nativeSlice([slices[1]]), null);
});

test("slims in place, keeps mode, leaves no staging folder", async (t) => {
  const { root, app, exe } = mkApp(t);
  const saved = await slimApp(app, [exe], { verify: async () => true });
  assert.equal(saved, 4096 + 20000);
  assert.deepEqual(fs.readFileSync(exe), macho(NATIVE_CPU, 20000));
  assert.equal(fs.statSync(exe).mode & 0o777, 0o755);
  assert.deepEqual(fs.readdirSync(root), ["Demo.app"]);
});

test("a signature that would not survive leaves the original alone", async (t) => {
  const { root, app, exe } = mkApp(t);
  const before = fs.readFileSync(exe);
  let calls = 0;
  await assert.rejects(slimApp(app, [exe], { verify: async () => ++calls === 1 }), /signature would not survive/);
  assert.deepEqual(fs.readFileSync(exe), before);
  assert.deepEqual(fs.readdirSync(root), ["Demo.app"]);
});

test("an app that is already damaged is refused", async (t) => {
  const { app, exe } = mkApp(t);
  await assert.rejects(slimApp(app, [exe], { verify: async () => false }), /already damaged/);
});

test("targets outside the bundle are refused", async (t) => {
  const { app, root } = mkApp(t);
  await assert.rejects(slimApp(app, [path.join(root, "x")], { verify: async () => true }), /outside app bundle/);
});

test("App Store apps are left alone", (t) => {
  const { app } = mkApp(t);
  assert.equal(leaveAloneReason(app), null);
  fs.mkdirSync(path.join(app, "Contents/_MASReceipt"));
  assert.match(leaveAloneReason(app), /App Store/);
});

test("a really signed universal binary still verifies and runs", async (t) => {
  // /bin/echo ships universal on every supported macOS.
  const { app, exe } = mkApp(t);
  try {
    execFileSync("/usr/bin/lipo", ["/bin/echo", "-verify_arch", "x86_64", "arm64"], { stdio: "ignore" });
  } catch {
    // Apple's own copy is arm64e, so compile one when a toolchain is there.
    const c = path.join(path.dirname(app), "m.c");
    fs.writeFileSync(c, '#include <stdio.h>\nint main(){puts("ok");return 0;}');
    try {
      execFileSync("/usr/bin/clang", ["-arch", "arm64", "-arch", "x86_64", c, "-o", exe], { stdio: "ignore" });
    } catch {
      return t.skip("no compiler available");
    }
  }
  fs.writeFileSync(path.join(app, "Contents/Info.plist"),
    '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>Demo</string><key>CFBundleIdentifier</key><string>test.demo</string></dict></plist>');
  execFileSync("/usr/bin/codesign", ["--force", "--sign", "-", app], { stdio: "ignore" });
  const saved = await slimApp(app, [exe]);
  assert.ok(saved > 0);
  assert.equal(readFat(exe), null);
  assert.ok(await signatureValid(app));
  execFileSync(exe);
});
