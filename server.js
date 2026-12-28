// Local-only HTTP API for the native app: SSE event stream, scan control and
// the delete pipeline. Every /api route requires the native token.
//
// Security model (this server can delete files, so it is deliberately strict):
//  - binds 127.0.0.1 only
//  - Host header must be localhost/127.0.0.1 (DNS-rebinding defense)
//  - Origin header, when present, must match this server (CSRF defense)
//  - all POSTs require a per-boot random token injected into the served HTML
//  - only items registered by the scanner can be deleted, after a validation
//    chain (realpath match, allowed roots, banned paths, minimum depth)

import http from "node:http";
import fs from "node:fs";
import fsp from "node:fs/promises";
import path from "node:path";
import crypto from "node:crypto";
import { execFile } from "node:child_process";
import { fileURLToPath } from "node:url";
import { Scanner, GROUPS, HOME } from "./lib/scanner.js";
import { SUGGESTED_COMMANDS } from "./lib/categories.js";
import * as tools from "./lib/tools.js";
import * as oplog from "./lib/oplog.js";
import * as procs from "./lib/procs.js";
import { validateDeletablePath } from "./lib/guard.js";
import * as settings from "./lib/settings.js";
import * as trends from "./lib/trends.js";
import * as undo from "./lib/undo.js";
import { buildSuggestions } from "./lib/suggestions.js";
import { slimApp } from "./lib/thin.js";
import { scanStartup } from "./lib/startup.js";
import { checkMac, checkApps, countIssues } from "./lib/security.js";
import { checkDependencies } from "./lib/deps.js";

// PORT=0 asks the OS for an ephemeral port (used by the .app wrapper, which
// reads the LISTENING line from stdout). boundPort is the real port once bound.
const PORT = Number(process.env.PORT ?? 4545);
let boundPort = PORT;
const ROOT = path.dirname(fileURLToPath(import.meta.url));
const NATIVE_TOKEN = process.env.NATIVE_TOKEN || "";
const BOOT_ID = crypto.randomBytes(8).toString("hex");
let APP_VERSION = "dev";
try {
  APP_VERSION = fs.readFileSync(path.join(ROOT, "VERSION"), "utf8").trim();
} catch {}

const scanner = new Scanner();
// Touch settings at boot so settings.json is seeded on first run rather than
// only once someone opens the Settings pane. The native side reads that file
// at launch, and a missing one silently reverts every choice to defaults.
scanner.setIgnored(settings.read().care.ignoredPaths);
let reclaimedBytes = oplog.getReclaimed();
function addReclaimed(n) {
  reclaimedBytes += n || 0;
  dirtyFlags.reclaimed = true;
  oplog.setReclaimed(reclaimedBytes);
}
let disk = null;

// ------------------------------------------------------------- SSE hub ----

const sseClients = new Set();
let dirtyItems = new Map();
let dirtyFlags = {
  progress: false,
  scan: false,
  disk: false,
  reclaimed: false,
};
let walkStatusDir = null;

function sseSend(res, event, data) {
  try {
    res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
  } catch {}
}

function broadcast(event, data) {
  const payload = `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
  for (const res of sseClients) {
    try {
      // write() returning false is Node's normal backpressure signal (the
      // socket buffer is full, not an error) — it queues the data
      // internally regardless and drains on its own. Treating it as a
      // disconnect reason silently killed the stream on any large burst
      // (a 200-item scan snapshot, a big delete batch's status updates),
      // and the client had no way to tell: no error, no close frame, just
      // silence forever after. Only a genuine write error is a real
      // disconnect.
      res.write(payload);
    } catch {
      sseClients.delete(res);
    }
  }
}

// Coalesce item/progress updates to ~10 Hz so the tab never floods.
setInterval(() => {
  if (dirtyItems.size) {
    broadcast("items", [...dirtyItems.values()].map(publicItem));
    dirtyItems = new Map();
  }
  if (dirtyFlags.progress) {
    broadcast("progress", scanner.state());
    dirtyFlags.progress = false;
  }
  if (dirtyFlags.scan) {
    broadcast("scan", scanner.state());
    dirtyFlags.scan = false;
  }
  if (walkStatusDir) {
    broadcast("walk", {
      dir: walkStatusDir.startsWith(HOME)
        ? "~" + walkStatusDir.slice(HOME.length)
        : walkStatusDir,
    });
    walkStatusDir = null;
  }
  if (dirtyFlags.reclaimed) {
    broadcast("reclaimed", { bytes: reclaimedBytes });
    dirtyFlags.reclaimed = false;
  }
  if (dirtyFlags.disk) {
    broadcast("disk", disk);
    dirtyFlags.disk = false;
  }
}, 100);

setInterval(() => broadcast("ping", {}), 15000);

// ---------------------------------------------------------- live status ---
// Powers the Status tab: CPU/mem/disk/net, polled only while a client is
// actually connected so idle windows don't keep sampling for nobody.

let lastNet = null;
let lastNetAt = 0;

// Battery state moves on the order of minutes, not seconds — re-reading it on
// every 2s status tick would spawn an `ioreg` per tick for nothing.
let battery = null;
let batteryAt = 0;
const BATTERY_TTL = 20000;
let charge = null;
let chargeDaemon = "unknown";
let nativeCharge = null;

function refreshBattery() {
  if (Date.now() - batteryAt < BATTERY_TTL) return;
  batteryAt = Date.now();
  tools.batteryStatus((b) => {
    battery = b;
  });
  tools.chargeStatus((c) => {
    charge = c;
  });
  tools.chargeDaemonStatus((d) => {
    chargeDaemon = d;
  });
  tools.nativeChargeSupport((n) => {
    nativeCharge = n;
  });
}

function pollStatus() {
  if (!sseClients.size) return;
  refreshBattery();
  tools.cpuUsage((cpu) => {
    tools.vmStat((vm) => {
      tools.netCounters((net) => {
        const now = Date.now();
        let netRate = null;
        if (net && lastNet && lastNet.name === net.name && now > lastNetAt) {
          const dt = (now - lastNetAt) / 1000;
          netRate = {
            iface: net.name,
            rxBps: Math.max(0, (net.ibytes - lastNet.ibytes) / dt),
            txBps: Math.max(0, (net.obytes - lastNet.obytes) / dt),
          };
        }
        if (net) {
          lastNet = net;
          lastNetAt = now;
        }
        broadcast("status", {
          cpu,
          vm,
          disk,
          net: netRate,
          battery,
          charge,
          chargeDaemon,
          native: nativeCharge,
        });
      });
    });
  });
}
setInterval(pollStatus, 2000);

// Running-app state decides whether an item is pre-selected and whether a
// quitRequired item can be deleted at all, so it has to keep up with the user
// quitting Chrome. Same client guard as pollStatus — no point polling ps for
// nobody. Only items whose classification actually moved are re-emitted.
// ps reports executable paths, never bundle ids, so the mapping comes from
// inverting the app list tools.js already builds and caches. Populated
// asynchronously; an empty map just means owners match by path/process name
// until the first listing lands.
let appsByPath = new Map();
let appsByPathAt = 0;
function refreshBundleIds(cb = () => {}) {
  if (Date.now() - appsByPathAt < 60000) return cb(appsByPath);
  tools.listInstalledApps((list) => {
    const next = new Map();
    for (const a of list || []) if (a.path && a.bundleId) next.set(a.path, a.bundleId);
    appsByPath = next;
    appsByPathAt = Date.now();
    cb(appsByPath);
  });
}
setInterval(() => {
  if (!sseClients.size) return;
  refreshBundleIds((map) => scanner.refreshRunningApps(map));
}, 10000);

scanner.on("item", (item) => {
  dirtyItems.set(item.id, item);
});
scanner.on("progress", () => {
  dirtyFlags.progress = true;
});
scanner.on("scan-status", () => {
  dirtyFlags.scan = true;
});
scanner.on("walk-status", (dir) => {
  walkStatusDir = dir;
});
scanner.on("done", async () => {
  dirtyFlags.scan = true;
  // Don't wait up to ten seconds for the poll to notice which apps are open.
  refreshBundleIds((map) => scanner.refreshRunningApps(map));
  await refreshDisk();
  if (scanner.status !== "done") return; // a cancelled scan would look like shrinkage
  try {
    trends.record(trends.summarize(scanner.items.values(), disk && disk.free));
  } catch (e) {
    console.error("scan history not saved:", e.message);
  }
});

// ------------------------------------------------------- security check ---
// Results live in memory only. One run at a time; a second request joins it.

const GROUP_TITLES = Object.fromEntries(GROUPS.map((g) => [g.id, g.title]));
const security = { at: null, mac: null, apps: null, startup: null, error: null };
let securityRun = null;
let deps = null;
let depsRun = null;

function runSecurity() {
  if (securityRun) return securityRun;
  securityRun = (async () => {
    try {
      const apps = await new Promise((r) => tools.listInstalledApps(r));
      // The app check takes far longer than the rest, so show those first.
      const slow = checkApps(apps);
      const [mac, startup] = await Promise.all([checkMac(), scanStartup()]);
      Object.assign(security, { mac, startup });
      broadcast("security", securitySummary());
      security.apps = await slow;
      security.at = Date.now();
      security.error = null;
    } catch (e) {
      security.error = e.message || String(e);
    } finally {
      securityRun = null;
      broadcast("security", securitySummary());
    }
  })();
  return securityRun;
}

function securitySummary() {
  return {
    checked: !!security.at,
    running: !!securityRun,
    issues: security.at ? countIssues(security) + (deps ? deps.findings.length : 0) : 0,
  };
}

function homeSummary() {
  const care = settings.read().care;
  return {
    suggestions:
      scanner.status === "scanning"
        ? []
        : buildSuggestions(scanner.items.values(), {
            titles: GROUP_TITLES,
            hidden: care.hiddenSuggestions,
          }),
    growth: trends.growth(trends.read()),
    security: securitySummary(),
    slimmable: [...scanner.items.values()].filter(
      (i) => i.deleteMode === "thin" && i.status !== "thinned",
    ).length,
  };
}

function publicItem(i) {
  return {
    id: i.id,
    group: i.group,
    name: i.name,
    display: i.display,
    safety: i.safety,
    why: i.why,
    regen: i.regen,
    kind: i.kind,
    deleteMode: i.deleteMode,
    permanentOnly: i.permanentOnly,
    displayOnly: i.displayOnly,
    needs: i.needs || null,
    badges: i.badges,
    status: i.status,
    bytes: i.bytes,
    files: i.files,
    denied: i.denied,
    error: i.error || null,
    mtime: i.mtime || null,
    project: i.project
      ? i.project.startsWith(HOME)
        ? "~" + i.project.slice(HOME.length)
        : i.project
      : null,
    projectName: i.projectName || null,
    dupNewest: !!i.dupNewest,
    noTotal: !!i.noTotal,
    appPath: i.appPath || null,
    // ---- classification (lib/policy.js) ----
    // tier is stable for the life of the item; everything below it can flip on
    // any update as sizes land and apps start/stop.
    // Whether the size is final. The client needs this to decide exactly once,
    // per item, whether to pre-tick it — inferring "is it measured yet" from
    // the global scan status is racy, because the 2s /api/state poll can
    // consume the scanning->done transition before the SSE event arrives.
    sized: !!i.sized,
    tier: i.tier,
    action: i.action,
    autoSelect: !!i.autoSelect,
    blockers: i.blockers || [],
    runningApp: !!i.runningApp,
    ownerName: i.ownerName || null,
    ownerBundleId: i.ownerBundleId || null,
    ownerRunningPath: i.ownerRunningPath || null,
    quitRequired: !!i.quitRequired,
    ageDays: i.ageDays === undefined ? null : i.ageDays,
    regenKind: i.regenKind || null,
    regenBytes: i.regenBytes === undefined ? null : i.regenBytes,
    commandKey: i.commandKey || null,
    ignored: !!i.ignored,
  };
}

// One definition of the headline numbers, computed here so no client can
// re-derive them wrongly. `totalCleanable()` in the native dashboard used to
// sum *every* item — risky and display-only included — and so advertised
// iPhone backups and Photos libraries as reclaimable.
function totals() {
  let reclaim = 0,
    cost = 0,
    owned = 0,
    autoSelect = 0,
    autoSelectCount = 0;
  for (const i of scanner.items.values()) {
    if (["deleted", "gone", "missing"].includes(i.status)) continue;
    if (i.deleteMode === "thin") continue; // has its own screen, not Cleanup
    if (i.tier === "owned") owned += i.bytes;
    else if (i.tier === "cost") cost += i.bytes;
    else reclaim += i.bytes;
    if (i.autoSelect) {
      autoSelect += i.bytes;
      autoSelectCount++;
    }
  }
  return { reclaim, cost, owned, autoSelect, autoSelectCount };
}

function snapshot() {
  return {
    groups: GROUPS,
    items: [...scanner.items.values()].map(publicItem),
    scan: scanner.state(),
    disk,
    reclaimed: reclaimedBytes,
    commands: SUGGESTED_COMMANDS,
    totals: totals(),
    home: HOME,
    bootId: BOOT_ID,
    fda: fdaGranted(),
    appMode: !!process.env.APP_MODE,
    version: APP_VERSION,
  };
}

// ------------------------------------------------------------- FDA --------

// macOS has no programmatic prompt for Full Disk Access — the best an app can
// do is detect it's missing and deep-link the user to the settings pane.
// Several probe paths reduce false negatives on machines without Safari data.
const FDA_PROBES = [
  path.join(HOME, "Library/Safari"),
  path.join(HOME, "Library/Mail"),
  path.join(HOME, "Library/Application Support/MobileSync/Backup"),
];

function fdaGranted() {
  let sawDenied = false;
  for (const p of FDA_PROBES) {
    try {
      fs.readdirSync(p);
      return true;
    } catch (e) {
      if (e.code !== "ENOENT") sawDenied = true;
    }
  }
  return !sawDenied; // every probe absent = can't tell, assume fine
}

// Live re-probe: the settings pane grant takes effect for this running
// process, so the UI pill can flip to "granted" without a restart.
let fdaLast = null;
setInterval(() => {
  const g = fdaGranted();
  if (g !== fdaLast) {
    fdaLast = g;
    broadcast("fda", { granted: g });
  }
}, 3000);

// ------------------------------------------------------------- disk -------

async function refreshDisk() {
  for (const vol of ["/System/Volumes/Data", "/"]) {
    try {
      const s = await fsp.statfs(vol);
      disk = { total: s.blocks * s.bsize, free: s.bavail * s.bsize, vol };
      dirtyFlags.disk = true;
      return;
    } catch {}
  }
}

// ------------------------------------------------------ delete pipeline ---

function validateItemForDelete(item) {
  if (!item) throw new Error("unknown item");
  if (item.displayOnly) throw new Error("item is display-only (root-owned)");
  // The space report is read-only by construction, not just in the UI: a stale
  // or buggy client must not be able to delete your VMs or iPhone backups by
  // holding on to an id.
  if (item.tier === "owned")
    throw new Error("item is report-only (your data — delete it yourself)");
  // Quitting first is advisory for most caches (macOS purges sandbox Caches
  // under pressure anyway), but a hard requirement where deleting live state
  // genuinely corrupts it.
  if (item.quitRequired && item.runningApp)
    throw new Error(
      `quit ${item.ownerName || "the owning app"} and try again`,
    );
  if (item.deleteMode === "thin")
    throw new Error("use /api/thin for this item");
  if (["deleting", "deleted", "gone", "missing"].includes(item.status))
    throw new Error("item already " + item.status);
  const targets = item.kind === "files" ? item.paths : [item.path];
  for (const t of targets) {
    validateDeletablePath(t);
    // symlink-swap defense applies to every target, incl. kind 'files'
    const st = fs.lstatSync(t); // throws if missing
    if (st.isSymbolicLink()) throw new Error("target is a symlink");
  }
  if (item.kind !== "files") {
    // TOCTOU defense: the path must still resolve to what we registered,
    // and the resolved path must itself sit inside the allowed roots
    // (a symlinked parent must not move the delete outside them).
    const real = fs.realpathSync(item.path);
    if (real !== item.real)
      throw new Error("path changed since scan — rescan first");
    validateDeletablePath(real);
  }
  if (item.extraDelete)
    for (const t of item.extraDelete) validateDeletablePath(t);
  return true;
}

const deleteQueue = [];
let deleting = 0;

function enqueueDelete(ids, mode) {
  const accepted = [];
  for (const id of ids) {
    const item = scanner.items.get(id);
    if (
      !item ||
      item.displayOnly ||
      item.tier === "owned" ||
      ["deleting", "deleted", "gone", "missing"].includes(item.status)
    )
      continue;
    item.status = "queued";
    dirtyItems.set(item.id, item);
    deleteQueue.push({ item, mode });
    accepted.push(id);
  }
  pumpDeletes();
  return accepted;
}

function pumpDeletes() {
  while (deleting < 2 && deleteQueue.length) {
    const job = deleteQueue.shift();
    deleting++;
    runDelete(job).finally(() => {
      deleting--;
      pumpDeletes();
    });
  }
}

async function runDelete({ item, mode }) {
  try {
    // The scan-time snapshot can be minutes stale by now, and quitRequired is
    // enforced against it. Memoized for 2s so a 500-item batch runs one ps.
    await new Promise((res) =>
      procs.runningFresh(2000, appsByPath, () => res()),
    );
    scanner.refreshOwnerState(item);
    validateItemForDelete(item);
  } catch (e) {
    if (e.code === "ENOENT") {
      // vanished between scan and delete (e.g. a build regenerated) — that's
      // not an error, the space is simply no longer there to reclaim
      scanner.markGone(item);
    } else {
      scanner.markDeleted(item, false, friendlyError(e));
    }
    return;
  }
  scanner.markDeleting(item);
  try {
    if (mode === "trash" && !item.permanentOnly) {
      await moveToTrash(item);
    } else {
      await permanentDelete(item);
    }
    addReclaimed(item.bytes);
    scanner.markDeleted(item, true);
    oplog.append("delete", {
      name: item.display || item.name,
      mode,
      bytes: item.bytes || 0,
    });
    refreshDisk();
  } catch (e) {
    scanner.markDeleted(item, false, friendlyError(e));
    oplog.append("delete", {
      name: item.display || item.name,
      mode,
      ok: false,
      error: friendlyError(e),
    });
  }
}

async function listDeleteTargets(item) {
  if (item.kind === "files")
    return [...item.paths, ...(item.extraDelete || [])];
  if (item.deleteMode === "contents") {
    // re-assert right before the readdir that the dir wasn't swapped for a
    // symlink after validation (TOCTOU on the contents enumeration)
    const st = fs.lstatSync(item.path);
    if (st.isSymbolicLink() || !st.isDirectory())
      throw new Error("target changed since validation");
    if (fs.realpathSync(item.path) !== item.real)
      throw new Error("path changed since scan — rescan first");
    let names = await fsp.readdir(item.path);
    // e.g. JetBrains LocalHistory — recovery data carved out of a cache sweep
    if (item.contentsExclude)
      names = names.filter((n) => !item.contentsExclude.includes(n));
    return names.map((n) => path.join(item.path, n));
  }
  return [item.path, ...(item.extraDelete || [])];
}

// One removal primitive for every caller — item delete, trash, and uninstall.
// Previously the uninstaller had its own copy (`removePath`) which fell back to
// a hard `fsp.rm` on EXDEV/ENOTEMPTY/EEXIST *even in trash mode*, silently
// turning "move to Trash" into a permanent delete, and which repeated the
// non-atomic reserve race that moveToTrash was explicitly hardened against.
//
// OWL_DRY_RUN=1 stubs ONLY the final syscall. Validation, queueing, the
// operation log and reclaim accounting all still run, which is the point: the
// bugs this guards against are validation bugs, so the tests must exercise the
// real validator.
const DRY_RUN = process.env.OWL_DRY_RUN === "1";

let trashSeq = 0;
const trashReserved = new Set(); // dest names claimed by in-flight jobs

async function rmOne(p) {
  if (DRY_RUN) return oplog.append("delete-dry", { path: p, mode: "rm" });
  try {
    await fsp.rm(p, { recursive: true, force: true, maxRetries: 2 });
  } catch (e) {
    if (e.code === "EACCES" || e.code === "EPERM") {
      // read-only trees (Go module cache): make writable, retry once
      await new Promise((res) =>
        execFile("/bin/chmod", ["-R", "u+w", p], { timeout: 120000 }, () =>
          res(),
        ),
      );
      await fsp.rm(p, { recursive: true, force: true, maxRetries: 2 });
    } else throw e;
  }
}

async function trashOne(p) {
  const trash = path.join(HOME, ".Trash");
  // Two concurrent jobs trashing files with the same basename must never
  // resolve the same dest — rename over an existing file is a silent
  // overwrite. Reservation is SYNCHRONOUS (no await between check and add)
  // so concurrent jobs can't both claim the base name; the per-boot seq
  // suffix is unique, so only the base name needs an on-disk check.
  const reserve = () => {
    let d = path.join(trash, path.basename(p));
    if (trashReserved.has(d))
      d = path.join(trash, `${path.basename(p)} ${Date.now()}-${++trashSeq}`);
    trashReserved.add(d);
    return d;
  };
  let dest = reserve();
  try {
    await fsp.access(dest);
    dest = reserve();
  } catch {
    /* free */
  }
  if (DRY_RUN)
    return oplog.append("delete-dry", { path: p, mode: "trash", dest });
  const { ino } = await fsp.lstat(p);
  try {
    await fsp.rename(p, dest);
    return { from: p, to: dest, ino };
  } catch (e) {
    if (e.code === "EXDEV")
      throw new Error("different volume — use permanent delete for this item");
    if (e.code === "ENOTEMPTY" || e.code === "EEXIST") {
      const retry = path.join(
        trash,
        `${path.basename(p)} ${Date.now()}-${++trashSeq}`,
      );
      trashReserved.add(retry);
      await fsp.rename(p, retry);
      return { from: p, to: retry, ino };
    } else throw e;
  }
}

/**
 * Remove every path in `paths`, honouring `mode` exactly — a trash request
 * never degrades to a permanent delete.
 * `ignoreMissing` is for the uninstaller, whose leftover list is speculative;
 * item deletes want ENOENT to surface (handled upstream as markGone).
 */
async function moveOrRemove(paths, mode, { ignoreMissing = false, moves = [] } = {}) {
  for (const p of paths) {
    validateDeletablePath(p);
    try {
      if (mode === "trash") {
        const move = await trashOne(p);
        if (move) moves.push(move);
      } else await rmOne(p);
    } catch (e) {
      if (ignoreMissing && e.code === "ENOENT") continue;
      throw e;
    }
  }
}

async function permanentDelete(item) {
  await moveOrRemove(await listDeleteTargets(item), "rm");
}

async function moveToTrash(item) {
  const moves = [];
  try {
    await moveOrRemove(await listDeleteTargets(item), "trash", { moves });
  } finally {
    // Also after a partial failure: what did move must stay recoverable.
    try {
      undo.record(item.projectName || item.name, item.bytes, moves);
    } catch (e) {
      console.error("undo entry not saved:", e.message);
    }
  }
}

// ------------------------------------------------------- thin pipeline ----
// lib/thin.js does the work on a clone and only swaps it in if the app's
// signature still verifies.

function validateItemForThin(item) {
  if (!item) throw new Error("unknown item");
  if (item.deleteMode !== "thin") throw new Error("not a thinnable item");
  if (["thinning", "thinned"].includes(item.status))
    throw new Error("already " + item.status);
  if (!Array.isArray(item.thinTargets) || !item.thinTargets.length)
    throw new Error("no targets");
  const real = fs.realpathSync(item.path); // throws if the app vanished
  if (real !== item.real)
    throw new Error("path changed since scan — rescan first");
  if (
    !real.startsWith("/Applications/") &&
    !real.startsWith(path.join(HOME, "Applications") + "/")
  ) {
    throw new Error("outside allowed roots");
  }
  return true;
}

let thinChain = Promise.resolve(); // one app at a time

async function runThin(item) {
  try {
    validateItemForThin(item);
  } catch (e) {
    scanner.markThinned(item, false, friendlyError(e));
    return;
  }
  scanner.markThinning(item);
  try {
    const savedBytes = DRY_RUN
      ? item.bytes
      : await slimApp(item.real, item.thinTargets.map((t) => t.path));
    addReclaimed(savedBytes);
    scanner.markThinned(item, true);
    oplog.append("thin", {
      name: item.display || item.name,
      bytes: savedBytes,
    });
    refreshDisk();
  } catch (e) {
    scanner.markThinned(item, false, friendlyError(e));
    oplog.append("thin", {
      name: item.display || item.name,
      ok: false,
      error: friendlyError(e),
    });
  }
}

// ---------------------------------------------------- uninstall pipeline --

function validateAppPath(p) {
  if (typeof p !== "string" || !path.isAbsolute(p))
    throw new Error("invalid app path");
  const norm = path.normalize(p);
  if (norm.includes("..") || !norm.endsWith(".app"))
    throw new Error("invalid app path");
  const allowed =
    norm.startsWith("/Applications/") ||
    norm.startsWith(path.join(HOME, "Applications") + "/");
  if (!allowed)
    throw new Error(
      "outside allowed roots — only /Applications and ~/Applications can be uninstalled from here",
    );
  return norm;
}

async function removePath(p, mode) {
  // Leftover paths are speculative, so a missing one is not an error here.
  // Everything else — including "trash means trash" — is shared with the
  // item-delete pipeline.
  await moveOrRemove([p], mode, { ignoreMissing: true });
}

async function runUninstall(appPath, bundleId, name, mode) {
  const leftovers = tools.findAppLeftovers(bundleId, name);
  await new Promise((resolve) => tools.quitApp(appPath, resolve));
  const removed = [];
  const errors = [];
  for (const p of [appPath, ...leftovers]) {
    try {
      validateDeletablePathOrApp(p, appPath);
      await removePath(p, mode);
      removed.push(p);
    } catch (e) {
      if (e.code !== "ENOENT")
        errors.push({ path: p, error: friendlyError(e) });
    }
  }
  refreshDisk();
  tools.invalidateAppsCache();
  oplog.append("uninstall", {
    name,
    removed: removed.length,
    errors: errors.length,
  });
  return { removed, errors };
}

// leftover paths must sit under HOME/Library/...; the app path itself is
// re-validated against the app-root allowlist (already checked by the route,
// re-checked here so this function has no implicit trust in its caller)
function validateDeletablePathOrApp(p, appPath) {
  if (p === appPath) {
    validateAppPath(p);
    return;
  }
  const norm = path.normalize(p);
  if (
    norm.includes("..") ||
    !norm.startsWith(path.join(HOME, "Library") + "/")
  ) {
    throw new Error("leftover path outside allowed roots");
  }
}

const VALIDATION_MESSAGES = {
  "protected path":
    "Protected system location — macOS does not allow deleting this path.",
  "outside allowed roots": "Outside the folders this app is allowed to clean.",
  "path too shallow":
    "Too close to the root of a protected folder to delete safely.",
  "target is a symlink":
    "Points somewhere else (a symlink) — skipped for safety.",
  "path changed since scan — rescan first":
    "Changed on disk since it was scanned — rescan and try again.",
};

function friendlyError(e) {
  if (VALIDATION_MESSAGES[e.message]) return VALIDATION_MESSAGES[e.message];
  if (e.code === "EACCES" || e.code === "EPERM")
    return "Permission denied — may need Full Disk Access or admin rights";
  if (e.code === "ENOENT") return "Already gone";
  if (e.code === "EBUSY") return "File is in use";
  return e.message || String(e);
}

// ------------------------------------------------------------- HTTP -------

function tokenOk(req) {
  return !!NATIVE_TOKEN && req.headers["x-native-token"] === NATIVE_TOKEN;
}

function hostOk(req) {
  const host = String(req.headers.host || "");
  return host === `127.0.0.1:${boundPort}` || host === `localhost:${boundPort}`;
}

function originOk(req) {
  const origin = req.headers.origin;
  if (!origin) return true;
  return (
    origin === `http://127.0.0.1:${boundPort}` ||
    origin === `http://localhost:${boundPort}`
  );
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on("data", (c) => {
      size += c.length;
      if (size > 1024 * 1024) {
        reject(new Error("body too large"));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on("end", () => {
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}"));
      } catch {
        reject(new Error("bad json"));
      }
    });
    req.on("error", reject);
  });
}

function json(res, code, obj) {
  res.writeHead(code, {
    "content-type": "application/json",
    "cache-control": "no-store",
  });
  res.end(JSON.stringify(obj));
}

// App icons don't change while the app is running — cache per server process
// so the Uninstaller/Login Items/Launch Agents lists don't re-run sips per row.
const iconCache = new Map();
function sendIcon(res, buf) {
  if (!buf) {
    res.writeHead(404).end();
    return;
  }
  res.writeHead(200, {
    "content-type": "image/png",
    "cache-control": "private, max-age=3600",
  });
  res.end(buf);
}

const server = http.createServer(async (req, res) => {
  if (!hostOk(req) || !originOk(req)) {
    json(res, 403, { error: "forbidden" });
    return;
  }
  const url = new URL(req.url, `http://127.0.0.1:${boundPort}`);

  // Reads are authenticated too, not just writes. While a browser dashboard
  // was served from here, GETs had to work without a header and leaned on the
  // host/origin checks above; the native app is the only client now, so the
  // token is required everywhere.
  if (url.pathname.startsWith("/api/") && !tokenOk(req)) {
    json(res, 403, { error: "bad token" });
    return;
  }

  // ---- SSE ----
  if (req.method === "GET" && url.pathname === "/api/events") {
    res.writeHead(200, {
      "content-type": "text/event-stream",
      "cache-control": "no-store",
      connection: "keep-alive",
      "x-accel-buffering": "no",
    });
    sseClients.add(res);
    sseSend(res, "hello", snapshot());
    req.on("close", () => sseClients.delete(res));
    return;
  }

  if (req.method === "GET" && url.pathname === "/api/state") {
    json(res, 200, snapshot());
    return;
  }

  if (req.method === "GET" && url.pathname === "/api/charge") {
    tools.chargeStatus((c) =>
      tools.chargeDaemonStatus((d) =>
        tools.nativeChargeSupport((native) =>
          json(res, 200, {
            charge: c,
            helper: !!tools.batteryHelper(),
            daemon: d,
            native,
          }),
        ),
      ),
    );
    return;
  }
  if (req.method === "POST" && url.pathname === "/api/charge-restore") {
    tools.chargeRestore((err) => {
      if (err) {
        json(res, 400, { error: err });
        return;
      }
      batteryAt = 0;
      tools.chargeStatus((c) => {
        charge = c;
        json(res, 200, { ok: true, charge: c });
      });
    });
    return;
  }
  if (req.method === "POST" && url.pathname === "/api/charge-discharge") {
    readBody(req)
      .then((body) => {
        tools.setForceDischarge(!!(body && body.on), (err, msg) => {
          if (err) {
            json(res, 400, { error: err });
            return;
          }
          batteryAt = 0;
          tools.chargeStatus((c) => {
            charge = c;
            json(res, 200, { ok: true, charge: c, message: msg });
          });
        });
      })
      .catch((e) => json(res, 400, { error: e.message }));
    return;
  }
  if (req.method === "POST" && url.pathname === "/api/charge-daemon") {
    readBody(req)
      .then((body) => {
        tools.chargeDaemonInstall(!!(body && body.install), (err) => {
          if (err) {
            json(res, 400, { error: err });
            return;
          }
          batteryAt = 0;
          tools.chargeDaemonStatus((d) =>
            tools.chargeStatus((c) => {
              charge = c;
              json(res, 200, { ok: true, daemon: d, charge: c });
            }),
          );
        });
      })
      .catch((e) => json(res, 400, { error: e.message }));
    return;
  }
  if (req.method === "POST" && url.pathname === "/api/charge-limit") {
    readBody(req)
      .then((body) => {
        tools.setChargeLimit(
          body && body.limit,
          (err, extra) => {
            if (err) {
              json(res, 400, { error: err });
              return;
            }
            // Re-read rather than echoing the request: the helper decides whether
            // 100% means "limit at 100" or "disabled".
            batteryAt = 0;
            tools.chargeStatus((c) => {
              charge = c;
              tools.nativeChargeSupport((native) =>
                json(res, 200, {
                  ok: true,
                  charge: c,
                  native,
                  nativeResult: extra && extra.native,
                  enforced: extra && extra.enforced,
                  message: extra && extra.message,
                }),
              );
            });
          },
          body && body.sailBand,
        );
      })
      .catch((e) => json(res, 400, { error: e.message }));
    return;
  }

  // ---- tools: memory / uninstaller / performance (read-only GETs) ----
  if (req.method === "GET" && url.pathname === "/api/memory") {
    tools.vmStat((vm) =>
      tools.topProcesses((top) => json(res, 200, { vm, top })),
    );
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/apps") {
    tools.listInstalledApps((apps) => json(res, 200, { apps }));
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/loginitems") {
    tools.listLoginItems((items) => json(res, 200, { items }));
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/launchagents") {
    tools.listLaunchAgents((items) => json(res, 200, { items }));
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/history") {
    json(res, 200, { items: oplog.recent(200) });
    return;
  }
  // Separate from /api/apps: that one feeds the uninstaller and deliberately
  // omits OS-shipped apps. This one is for the clipboard exclusion picker,
  // which needs Safari and friends.
  if (req.method === "GET" && url.pathname === "/api/apps/all") {
    tools.listAllApps((apps) => json(res, 200, { apps }));
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/settings") {
    json(res, 200, {
      settings: settings.read(),
      clipboard: settings.clipboardMeta(),
      copyclip: settings.copyclipStatus(),
    });
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/home") {
    if (!security.at && !security.error) runSecurity();
    json(res, 200, homeSummary());
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/universal") {
    json(res, 200, {
      scan: scanner.status,
      items: [...scanner.items.values()]
        .filter((i) => i.deleteMode === "thin")
        .map((i) => ({
          id: i.id,
          name: i.name,
          path: i.path,
          bytes: i.bytes,
          status: i.status,
          error: i.error || null,
        })),
      skipped: scanner.universalSkipped,
    });
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/security") {
    json(res, 200, {
      ...security,
      ...securitySummary(),
      deps,
      depsRunning: !!depsRun,
      online: settings.read().care.onlineVulnCheck,
    });
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/undo") {
    json(res, 200, { items: undo.list().slice(0, 50) });
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/snapshots") {
    tools.listSnapshots((count) => json(res, 200, { count }));
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/appicon") {
    const appPath = path.normalize(url.searchParams.get("path") || "");
    const underApps =
      appPath.startsWith("/Applications/") ||
      appPath.startsWith(path.join(HOME, "Applications") + "/");
    if (!underApps || !appPath.endsWith(".app") || appPath.includes("..")) {
      res.writeHead(404).end();
      return;
    }
    let cached = iconCache.get(appPath);
    if (cached === undefined) {
      tools.appIconPng(appPath, (buf) => {
        iconCache.set(appPath, buf);
        sendIcon(res, buf);
      });
      return;
    }
    sendIcon(res, cached);
    return;
  }

  // ---- POSTs (token-gated) ----
  if (req.method === "POST") {
    if (!tokenOk(req)) {
      json(res, 403, { error: "bad token" });
      return;
    }
    let body;
    try {
      body = await readBody(req);
    } catch (e) {
      json(res, 400, { error: e.message });
      return;
    }

    switch (url.pathname) {
      case "/api/scan/start":
        scanner.startScan();
        refreshDisk();
        broadcast("fda", { granted: fdaGranted() });
        json(res, 200, { ok: true });
        return;
      case "/api/settings": {
        // The native side is watching the directory; writing the file is the
        // whole notification mechanism.
        const saved = settings.write(body && body.settings);
        scanner.setIgnored(saved.care.ignoredPaths);
        // stderr, because that is the pipe the .app wrapper captures into
        // ~/Library/Logs/Owl Cleaner/app.log — stdout is reserved for the
        // LISTENING handshake.
        console.error(
          `settings saved: history=${saved.clipboard.historySize} ` +
            `excluded=${saved.clipboard.excludedApps.length} ` +
            `breaks=${saved.breaks.enabled}/${saved.breaks.intervalMinutes}m`,
        );
        json(res, 200, { ok: true, settings: saved });
        return;
      }
      case "/api/clipboard/clear":
        // node can't decrypt the store, so it asks: drop a marker file and let
        // the Swift watcher do the clearing (pinned items survive).
        settings.requestClipboardClear();
        oplog.append("clipboard-clear", {});
        json(res, 200, { ok: true });
        return;
      case "/api/clipboard/request": {
        // export / import / copyclip — all need a native file panel or the
        // encryption key, so they're handed off the same way.
        const kind = String((body && body.kind) || "");
        if (!["export", "import", "copyclip"].includes(kind)) {
          json(res, 400, { error: "unknown request" });
          return;
        }
        settings.request(kind);
        oplog.append("clipboard-" + kind, {});
        json(res, 200, { ok: true });
        return;
      }
      case "/api/settings/accessibility":
        execFile(
          "/usr/bin/open",
          [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
          ],
          { timeout: 5000 },
          () => {},
        );
        json(res, 200, { ok: true });
        return;
      case "/api/settings/fda":
        // deep-link to System Settings → Privacy & Security → Full Disk Access
        execFile(
          "/usr/bin/open",
          [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
          ],
          { timeout: 5000 },
          () => {},
        );
        json(res, 200, { ok: true });
        return;
      case "/api/scan/cancel":
        scanner.cancelScan();
        json(res, 200, { ok: true });
        return;
      case "/api/delete": {
        if (
          !Array.isArray(body.ids) ||
          body.ids.length === 0 ||
          body.ids.length > 5000
        ) {
          json(res, 400, { error: "ids required" });
          return;
        }
        const mode = body.mode === "trash" ? "trash" : "rm";
        const accepted = enqueueDelete(body.ids.map(String), mode);
        json(res, 200, { ok: true, accepted });
        return;
      }
      case "/api/running-check": {
        // Asked right before deleting what belonged to apps the user just
        // agreed to close: helpers can outlive the app's window, so this is a
        // fresh `ps`, not the polled state.
        const ids = Array.isArray(body.ids) ? body.ids.slice(0, 5000) : [];
        refreshBundleIds((map) =>
          scanner.refreshRunningApps(map, () =>
            json(res, 200, {
              ok: true,
              running: ids.filter(
                (id) => scanner.items.get(String(id))?.runningApp,
              ),
            }),
          ),
        );
        return;
      }
      case "/api/thin": {
        const item = scanner.items.get(String(body.id || ""));
        if (!item || item.deleteMode !== "thin") {
          json(res, 400, { error: "not a thinnable item" });
          return;
        }
        if (item.thinQueued || ["thinning", "thinned"].includes(item.status)) {
          json(res, 200, { ok: true });
          return;
        }
        item.thinQueued = true;
        thinChain = thinChain
          .then(() => runThin(item))
          .finally(() => (item.thinQueued = false));
        thinChain.then(() =>
          json(res, item.status === "thinned" ? 200 : 409, {
            ok: item.status === "thinned",
            error: item.error || undefined,
          }),
        );
        return;
      }
      case "/api/security/run":
        await runSecurity();
        json(res, security.error ? 500 : 200, {
          ok: !security.error,
          error: security.error || undefined,
        });
        return;
      case "/api/security/deps": {
        // The one check that leaves this Mac, so the switch is enforced here
        // and not just in the UI.
        if (!settings.read().care.onlineVulnCheck) {
          json(res, 403, { error: "Turn on the online check first." });
          return;
        }
        try {
          depsRun = depsRun || checkDependencies();
          deps = await depsRun;
          json(res, 200, { ok: true });
        } catch (e) {
          const offline = e.message === "fetch failed" || e.name === "TimeoutError";
          json(res, 502, {
            error: offline
              ? "Couldn't reach OSV.dev. Check your connection and try again."
              : e.message || String(e),
          });
        } finally {
          depsRun = null;
          broadcast("security", securitySummary());
        }
        return;
      }
      case "/api/undo": {
        try {
          const r = undo.restore(String(body.id || ""));
          addReclaimed(-Math.min(r.bytes, reclaimedBytes));
          refreshDisk();
          oplog.append("restore", { name: r.name, bytes: r.bytes });
          json(res, 200, { ok: true, blocked: r.blocked });
        } catch (e) {
          json(res, 409, { error: friendlyError(e) });
        }
        return;
      }
      case "/api/ignore": {
        const item = scanner.items.get(String(body.id || ""));
        if (!item) {
          json(res, 404, { error: "unknown item" });
          return;
        }
        const paths = new Set(settings.read().care.ignoredPaths);
        if (body.ignored === false) paths.delete(item.display);
        else paths.add(item.display);
        const saved = settings.write({ care: { ignoredPaths: [...paths] } });
        scanner.setIgnored(saved.care.ignoredPaths);
        json(res, 200, { ok: true });
        return;
      }
      case "/api/suggestions/hide": {
        const id = String(body.id || "");
        if (!/^[a-z]+:[a-z-]+$/.test(id)) {
          json(res, 400, { error: "unknown suggestion" });
          return;
        }
        const hidden = settings.read().care.hiddenSuggestions;
        settings.write({ care: { hiddenSuggestions: [...hidden, id] } });
        json(res, 200, { ok: true });
        return;
      }
      case "/api/suggestions/reset":
        settings.write({ care: { hiddenSuggestions: [], ignoredPaths: [] } });
        scanner.setIgnored([]);
        json(res, 200, { ok: true });
        return;
      case "/api/maintenance/snapshots": {
        await refreshDisk();
        const before = disk ? disk.free : 0;
        tools.thinSnapshots(async (err) => {
          await refreshDisk();
          const freed = Math.max(0, (disk ? disk.free : 0) - before);
          oplog.append("maintenance", { op: "snapshots", ok: !err, bytes: freed });
          if (err) json(res, 500, { error: err });
          else json(res, 200, { ok: true, bytes: freed });
        });
        return;
      }
      case "/api/memory/purge": {
        tools.purgeMemory((err) => {
          oplog.append("memory-purge", err ? { ok: false, error: err } : {});
          if (err) json(res, 500, { error: err });
          else json(res, 200, { ok: true });
        });
        return;
      }
      case "/api/loginitems/remove": {
        const name = String(body.name || "");
        if (!name) {
          json(res, 400, { error: "name required" });
          return;
        }
        tools.removeLoginItem(name, (ok) => {
          oplog.append("loginitem-remove", { name, ok });
          json(res, ok ? 200 : 500, { ok });
        });
        return;
      }
      case "/api/launchagents/toggle": {
        const file = String(body.file || "");
        const enable = !!body.enable;
        tools.setLaunchAgentEnabled(file, enable, (err) => {
          oplog.append("launchagent-toggle", { file, enable, ok: !err });
          if (err) json(res, 400, { error: err.message || String(err) });
          else json(res, 200, { ok: true });
        });
        return;
      }
      case "/api/maintenance/lsregister": {
        tools.rebuildLaunchServices((err) => {
          oplog.append("maintenance", {
            op: "lsregister",
            ok: !err,
            error: err || undefined,
          });
          if (err) json(res, 500, { error: err });
          else json(res, 200, { ok: true });
        });
        return;
      }
      case "/api/maintenance/fontcache": {
        tools.rebuildFontCache((err) => {
          oplog.append("maintenance", {
            op: "fontcache",
            ok: !err,
            error: err || undefined,
          });
          if (err) json(res, 500, { error: err });
          else json(res, 200, { ok: true });
        });
        return;
      }
      case "/api/maintenance/network": {
        tools.resetNetworkServices((err) => {
          oplog.append("maintenance", {
            op: "network",
            ok: !err,
            error: err || undefined,
          });
          if (err) json(res, 500, { error: err });
          else json(res, 200, { ok: true });
        });
        return;
      }
      case "/api/maintenance/dock": {
        tools.refreshFinderDock((err) => {
          oplog.append("maintenance", {
            op: "dock",
            ok: !err,
            error: err || undefined,
          });
          if (err) json(res, 500, { error: err });
          else json(res, 200, { ok: true });
        });
        return;
      }
      case "/api/maintenance/difflogs": {
        tools.cleanDiagnosticLogs((err, freed) => {
          oplog.append("maintenance", {
            op: "difflogs",
            ok: !err,
            bytes: freed || 0,
          });
          if (err) json(res, 500, { error: err });
          else {
            addReclaimed(freed);
            json(res, 200, { ok: true, bytes: freed || 0 });
          }
        });
        return;
      }
      case "/api/maintenance/spotlight": {
        tools.rebuildSpotlightIndex((err) => {
          oplog.append("maintenance", {
            op: "spotlight",
            ok: !err,
            error: err || undefined,
          });
          if (err) json(res, 500, { error: err });
          else json(res, 200, { ok: true });
        });
        return;
      }
      case "/api/apps/leftovers": {
        let appPath;
        try {
          appPath = validateAppPath(body.path);
        } catch (e) {
          json(res, 400, { error: e.message });
          return;
        }
        const bundleId = String(body.bundleId || "");
        const name = String(body.name || "");
        if (!bundleId || !name) {
          json(res, 400, { error: "bundleId and name required" });
          return;
        }
        const leftovers = tools.findAppLeftovers(bundleId, name);
        const targets = [appPath, ...leftovers];
        tools.sizeAll(targets, (sizes) => {
          const items = targets.map((p) => ({
            path: p,
            display: p.startsWith(HOME) ? "~" + p.slice(HOME.length) : p,
            bytes: sizes.get(p) || 0,
            isApp: p === appPath,
          }));
          json(res, 200, {
            items,
            total: items.reduce((s, i) => s + i.bytes, 0),
          });
        });
        return;
      }
      case "/api/apps/uninstall": {
        let appPath;
        try {
          appPath = validateAppPath(body.path);
        } catch (e) {
          json(res, 400, { error: e.message });
          return;
        }
        const bundleId = String(body.bundleId || "");
        const name = String(body.name || "");
        const mode = body.mode === "trash" ? "trash" : "rm";
        if (!bundleId || !name) {
          json(res, 400, { error: "bundleId and name required" });
          return;
        }
        runUninstall(appPath, bundleId, name, mode)
          .then((result) => json(res, 200, { ok: true, ...result }))
          .catch((e) => json(res, 500, { error: e.message || String(e) }));
        return;
      }
      case "/api/quit-owner": {
        // Makes "Quit Chrome first" actionable instead of a scold. force:false
        // on purpose — this must never kill an editor with unsaved work.
        const item = scanner.items.get(String(body.id || ""));
        if (!item || !item.ownerAppPath) {
          json(res, 400, { error: "no owning app known for this item" });
          return;
        }
        tools.quitApp(item.ownerAppPath, { force: false }, () => {
          refreshBundleIds((map) =>
            scanner.refreshRunningApps(map, () => {
              json(res, 200, { ok: true, running: !!item.runningApp });
            }),
          );
        });
        return;
      }
      case "/api/reveal": {
        const item = scanner.items.get(String(body.id || ""));
        if (!item) {
          json(res, 404, { error: "unknown item" });
          return;
        }
        const target =
          body.target === "app" && item.appPath
            ? item.appPath
            : item.kind === "files"
              ? item.paths[0]
              : item.path;
        execFile("/usr/bin/open", ["-R", target], { timeout: 5000 }, () => {});
        json(res, 200, { ok: true });
        return;
      }
      default:
        json(res, 404, { error: "not found" });
        return;
    }
  }

  json(res, 404, { error: "not found" });
});

refreshDisk();
server.listen(PORT, "127.0.0.1", () => {
  boundPort = server.address().port;
  console.log(`LISTENING ${boundPort}`);
  console.log(`Owl Cleaner API → http://127.0.0.1:${boundPort} (native app only)`);
  console.log(`Grant Full Disk Access to your terminal for complete results.`);
});
