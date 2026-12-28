// Slimming universal apps: drop the CPU slice this Mac never runs.
//
// Nothing is ever re-signed. Every slice of a universal binary carries its own
// code signature, so removing the other slice normally leaves the developer's
// signature valid. The work happens on an APFS clone next to the app; the clone
// only replaces the app if its signature still verifies. Any failure leaves the
// original exactly where it was.
//
// Slices are copied out directly rather than with /usr/bin/lipo, which is a
// developer-tools shim and fails on a Mac without Xcode's command line tools.

import fs from "node:fs";
import fsp from "node:fs/promises";
import path from "node:path";
import { execFile } from "node:child_process";

export const CPU_ARM64 = 0x0100000c;
export const CPU_X86_64 = 0x01000007;
export const NATIVE_CPU = process.arch === "arm64" ? CPU_ARM64 : CPU_X86_64;
const CPU_NAMES = { [CPU_X86_64]: "x86_64", [CPU_ARM64]: "arm64" };
const FAT_MAGIC = 0xcafebabe;
const FAT_MAGIC_64 = 0xcafebabf;
const MH_MAGIC_64_LE = 0xcffaedfe; // 64-bit Mach-O as read big-endian

export const cpuName = (t) => CPU_NAMES[t] || "other";

/** Slices of a universal Mach-O, or null when the file isn't one. */
export function readFat(file) {
  let fd;
  try {
    fd = fs.openSync(file, "r");
    const size = fs.fstatSync(fd).size;
    const head = Buffer.alloc(8);
    if (fs.readSync(fd, head, 0, 8, 0) < 8) return null;
    const magic = head.readUInt32BE(0);
    if (magic !== FAT_MAGIC && magic !== FAT_MAGIC_64) return null;
    const is64 = magic === FAT_MAGIC_64;
    const count = head.readUInt32BE(4);
    // Java class files share 0xcafebabe; their "count" is a version >= 45.
    if (count === 0 || count > 20) return null;
    const entry = is64 ? 32 : 20;
    const table = Buffer.alloc(count * entry);
    if (fs.readSync(fd, table, 0, table.length, 8) < table.length) return null;
    const slices = [];
    for (let i = 0; i < count; i++) {
      const o = i * entry;
      const s = {
        cputype: table.readUInt32BE(o),
        offset: is64 ? Number(table.readBigUInt64BE(o + 8)) : table.readUInt32BE(o + 8),
        size: is64 ? Number(table.readBigUInt64BE(o + 16)) : table.readUInt32BE(o + 12),
      };
      if (s.offset + s.size > size) return null;
      slices.push(s);
    }
    return slices;
  } catch {
    return null;
  } finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
}

/** CPU types a Mach-O contains, thin or universal. Empty for anything else. */
export function machoCpus(file) {
  const fat = readFat(file);
  if (fat) return fat.map((s) => s.cputype);
  let fd;
  try {
    fd = fs.openSync(file, "r");
    const b = Buffer.alloc(8);
    if (fs.readSync(fd, b, 0, 8, 0) < 8) return [];
    return b.readUInt32BE(0) === MH_MAGIC_64_LE ? [b.readUInt32LE(4)] : [];
  } catch {
    return [];
  } finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
}

/**
 * The slice to keep, or null when the file must be left alone. Two native
 * slices (arm64 + arm64e) are ambiguous, so those files are skipped.
 */
export function nativeSlice(slices, cpu = NATIVE_CPU) {
  if (!slices || slices.length < 2) return null;
  const match = slices.filter((s) => s.cputype === cpu);
  return match.length === 1 ? match[0] : null;
}

/** Why an app must not be slimmed, or null. Cheap enough to run per scan. */
export function leaveAloneReason(appPath, uid = process.getuid()) {
  let st;
  try {
    st = fs.lstatSync(appPath);
  } catch {
    return "The app is no longer there.";
  }
  if (st.isSymbolicLink()) return "Part of macOS.";
  if (fs.existsSync(path.join(appPath, "Contents/_MASReceipt")))
    return "Installed from the App Store, which manages its files.";
  if (fs.existsSync(path.join(appPath, "Contents/Library/SystemExtensions")))
    return "Installs a system extension that macOS checks closely.";
  if (st.uid !== uid) return "Owned by another account or an installer.";
  try {
    fs.accessSync(path.dirname(appPath), fs.constants.W_OK);
    fs.accessSync(path.join(appPath, "Contents"), fs.constants.W_OK);
  } catch {
    return "Your account can't modify this app.";
  }
  return null;
}

function run(cmd, args, timeout = 180000) {
  return new Promise((resolve) =>
    execFile(cmd, args, { timeout, maxBuffer: 8 * 1024 * 1024 }, (err, so, se) =>
      resolve({ ok: !err, out: String(so || ""), err: String(se || "") }),
    ),
  );
}

export async function signatureValid(appPath) {
  return (
    await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", appPath])
  ).ok;
}

export async function appIsRunning(appPath) {
  const r = await run("/bin/ps", ["-axo", "comm="], 10000);
  // Can't tell means don't touch it.
  if (!r.ok) return true;
  return r.out.split("\n").some((l) => l.startsWith(appPath + "/"));
}

async function extract(file, slice, mode) {
  const tmp = file + ".owlslim";
  try {
    await new Promise((resolve, reject) => {
      const rs = fs.createReadStream(file, {
        start: slice.offset,
        end: slice.offset + slice.size - 1,
      });
      const ws = fs.createWriteStream(tmp, { flags: "wx", mode: 0o600 });
      rs.on("error", reject);
      ws.on("error", reject);
      ws.on("finish", resolve);
      rs.pipe(ws);
    });
    const cpus = machoCpus(tmp);
    if (fs.statSync(tmp).size !== slice.size || cpus[0] !== slice.cputype)
      throw new Error(`unexpected contents in ${path.basename(file)}`);
    await fsp.chmod(tmp, mode & 0o7777);
    await fsp.rename(tmp, file);
  } catch (e) {
    await fsp.rm(tmp, { force: true }).catch(() => {});
    throw e;
  }
}

/**
 * Slim `appPath`. `targets` are absolute paths inside the bundle. Resolves to
 * the bytes saved. Throws with a readable message, original untouched.
 */
export async function slimApp(appPath, targets, { verify = signatureValid } = {}) {
  const refuse = leaveAloneReason(appPath);
  if (refuse) throw new Error(refuse);
  const name = path.basename(appPath);
  if (await appIsRunning(appPath))
    throw new Error(`Quit ${name.replace(/\.app$/, "")} first, then try again.`);
  if (!(await verify(appPath)))
    throw new Error(
      "This app's signature is already damaged, so it was left alone. Reinstalling it is the fix.",
    );

  // Same folder as the app, so the final swap is a rename and not a copy.
  const stage = await fsp.mkdtemp(path.join(path.dirname(appPath), ".owl-slim-"));
  const clone = path.join(stage, name);
  const original = path.join(stage, "original.app");
  let keepStage = false;
  try {
    const cp = await run("/bin/cp", ["-cRp", appPath, clone]);
    if (!cp.ok) throw new Error("Couldn't make a working copy: " + cp.err.trim().slice(0, 200));

    let saved = 0;
    for (const t of targets) {
      const rel = path.relative(appPath, t);
      if (!rel.startsWith("Contents/") || rel.includes(".."))
        throw new Error("target outside app bundle");
      const file = path.join(clone, rel);
      const st = await fsp.lstat(file);
      if (!st.isFile()) throw new Error("target is not a regular file");
      const slice = nativeSlice(readFat(file));
      if (!slice) continue;
      await extract(file, slice, st.mode);
      saved += st.size - slice.size;
    }
    if (!saved) throw new Error("Nothing left to slim. Rescan to refresh the list.");
    if (!(await verify(clone)))
      throw new Error("Its signature would not survive slimming, so the app was left as it was.");
    if (await appIsRunning(appPath))
      throw new Error("The app was opened while slimming, so it was left as it was.");

    await fsp.rename(appPath, original);
    try {
      await fsp.rename(clone, appPath);
    } catch (e) {
      try {
        await fsp.rename(original, appPath);
      } catch {
        keepStage = true; // never delete the only copy
        throw new Error(`Couldn't put the app back. It is safe at ${original}`);
      }
      throw e;
    }
    return saved;
  } finally {
    if (!keepStage) await fsp.rm(stage, { recursive: true, force: true }).catch(() => {});
  }
}
