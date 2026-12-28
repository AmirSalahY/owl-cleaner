// Scan orchestrator: worker pool, item registry, claims dedup, cross-refs.

import { Worker } from "node:worker_threads";
import { EventEmitter } from "node:events";
import { execFile } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  HOME,
  GROUPS,
  buildStaticTargets,
  ELECTRON_SWEEP,
  CHROMIUM_PROFILE_SWEEP,
  SANDBOX_SWEEPS,
  ARTIFACT_RULES,
  WALK,
  APP_SCAN,
  ORPHAN_SCAN,
  FRIENDLY,
  prettyName,
} from "./categories.js";
import {
  classify,
  ageInDays,
  ACTIVE_PROJECT_DAYS,
  STALE_DOWNLOAD_DAYS,
} from "./policy.js";
import { ownerFor, isSelf } from "./owners.js";
import { canEverDelete } from "./guard.js";
import { leaveAloneReason } from "./thin.js";
import { refreshRunning, running, isRunning, runningAppPath } from "./procs.js";

const WORKER_PATH = path.join(
  path.dirname(fileURLToPath(import.meta.url)),
  "worker.js",
);
const THREADS = Math.max(2, Math.min(8, os.cpus().length - 2));
const DUP_CANDIDATE_LIMIT = 120000;

const display = (p) => (p.startsWith(HOME) ? "~" + p.slice(HOME.length) : p);

function fmtSize(n) {
  if (n < 1024 * 1024) return Math.round(n / 1024) + " KB";
  if (n < 1024 * 1024 * 1024)
    return (n / 1024 / 1024).toFixed(n < 10 * 1024 * 1024 ? 1 : 0) + " MB";
  return (n / 1024 / 1024 / 1024).toFixed(2) + " GB";
}

export class Scanner extends EventEmitter {
  constructor() {
    super();
    this.items = new Map(); // id -> item
    this.claims = new Set(); // canonical paths claimed by items
    this.session = 0;
    this.status = "idle"; // idle | scanning | done | cancelled
    this.tasksTotal = 0;
    this.tasksDone = 0;
    this.workers = [];
    this.idle = [];
    this.queue = [];
    this.running = new Map(); // taskId -> {worker, task}
    this.nextId = 1;
    this.nextTask = 1;
    this.cancelSAB = null;
    this.gradlePins = new Map(); // version -> Set(project names)
    this.ndkPins = new Map();
    this.walkDenied = 0;
    this.dupCandidatesDropped = 0;
    this.universalSkipped = []; // universal apps that must be left alone
    this.ignoredPaths = new Set();
  }

  state() {
    return {
      status: this.status,
      tasksDone: this.tasksDone,
      tasksTotal: this.tasksTotal,
      session: this.session,
      threads: THREADS,
      dupCandidatesDropped: this.dupCandidatesDropped,
    };
  }

  // ------------------------------------------------------------ lifecycle --

  startScan() {
    if (this.status === "scanning") return;
    this.session++;
    this.items.clear();
    this.claims.clear();
    this.queue = [];
    this.running.clear();
    this.tasksTotal = 0;
    this.tasksDone = 0;
    this.nextId = 1;
    this.nextTask = 1;
    this.gradlePins.clear();
    this.ndkPins.clear();
    this.walkDenied = 0;
    this.pendingAsync = 0;
    this.dupCandidates = [];
    this.dupCandidatesDropped = 0;
    this.universalSkipped = [];
    this.hashResults = new Map(); // `${size}:${hash}` -> [{path,size,mtime}]
    this.dupPhase = 0; // 0 = collecting, 1 = hashing, 2 = registered
    this.status = "scanning";
    this.cancelSAB = new SharedArrayBuffer(4);
    this.emit("scan-status");

    for (let i = 0; i < THREADS; i++) {
      const w = new Worker(WORKER_PATH, {
        workerData: { cancelSAB: this.cancelSAB },
      });
      w.on("message", (m) => this.onWorkerMessage(w, m));
      w.on("error", () => this.handleWorkerDeath(w, session));
      w.on("exit", (code) => {
        if (code !== 0) this.handleWorkerDeath(w, session);
      });
      this.workers.push(w);
      this.idle.push(w);
    }

    // simctl result decides orphan badges on simulator devices — fetch it
    // first (fast), then register everything and kick off the walk.
    const session = this.session;
    // Runs in parallel with simctl (both are fast) so registerItem can decide
    // runningApp synchronously without adding latency to the scan.
    refreshRunning(this.bundleIdByAppPath);
    this.fetchSimDevices((simDevices, simctlOk) => {
      if (this.session !== session || this.status !== "scanning") return;
      this.simDevices = simDevices;
      this.simctlOk = simctlOk;
      // orphan resolution must land before anything else claims paths, so it
      // can claim a leftover app's WHOLE Application Support / Preferences
      // entry before the generic sweeps below start picking off subfolders of
      // it piecemeal.
      //
      // The hold keeps maybeFinish() from ending the scan while that lookup
      // is out. Without it, a home whose static targets sized faster than
      // Spotlight answered was "done" before the walk had even started.
      this.pendingAsync++;
      this.registerStaticTargets();
      this.resolveOrphans(() => {
        if (this.session !== session || this.status !== "scanning") return;
        this.pendingAsync--;
        this.registerElectronSweep();
        this.registerChromiumProfileSweep();
        this.registerSandboxSweep();
        this.registerPersonal();
        this.resolveFlutterCache();
        this.registerUniversalBinaries();
        this.resolveAppNames();
        this.registerUpdaterLeftovers();
        this.startWalk();
        this.maybeFinish();
      });
    });
  }

  startWalk() {
    // Home walk (worker fans out depth<=2 into parallel subtasks)
    const claimedSnapshot = [
      ...this.claims,
      ...WALK.topExcludes.map((n) => path.join(HOME, n)),
    ];
    this.walkConfig = {
      maxDepth: WALK.maxDepth,
      fanoutDepth: WALK.fanoutDepth,
      claimed: claimedSnapshot,
      rules: ARTIFACT_RULES.filter((r) => r.dir),
      prefixRules: ARTIFACT_RULES.filter((r) => r.prefix),
      largeFileMin: WALK.largeFileMin,
      binaryExts: WALK.binaryExts,
      binaryMin: WALK.binaryMin,
      installerExts: WALK.installerExts,
      installerMin: WALK.installerMin,
      downloadsDir: path.join(HOME, "Downloads"),
      home: HOME,
      dupMin: WALK.dupMin,
      packageSkips: WALK.packageSkips,
    };
    this.submit({
      type: "walk",
      root: HOME,
      depth: 0,
      config: this.walkConfig,
    });
    // media dirs are excluded from the main walk — dedicated tasks find the
    // biggest files and duplicate candidates a normal user actually has
    for (const d of WALK.mediaDirs) {
      const root = path.join(HOME, d);
      try {
        if (fs.statSync(root).isDirectory())
          this.submit({ type: "media-walk", root, config: this.walkConfig });
      } catch {}
    }
    this.emit("progress");
  }

  fetchSimDevices(cb) {
    execFile(
      "/usr/bin/xcrun",
      ["simctl", "list", "devices", "-j"],
      { timeout: 10000, maxBuffer: 16 * 1024 * 1024 },
      (err, stdout) => {
        const map = new Map();
        let ok = false;
        if (!err) {
          try {
            const json = JSON.parse(stdout);
            for (const [runtimeId, devices] of Object.entries(
              json.devices || {},
            )) {
              const runtime = runtimeId
                .replace("com.apple.CoreSimulator.SimRuntime.", "")
                .replace(/-/g, " ")
                .replace(/ (\d+) (\d+)/, " $1.$2");
              for (const d of devices)
                map.set(d.udid, { name: d.name, runtime });
            }
            ok = true; // parsed successfully — an empty map now really means "no devices"
          } catch {}
        }
        cb(map, ok);
      },
    );
  }

  handleWorkerDeath(w, session) {
    // A dead worker must not strand its in-flight task or the whole scan.
    if (session !== this.session || this.status !== "scanning") return;
    this.workers = this.workers.filter((x) => x !== w);
    this.idle = this.idle.filter((x) => x !== w);
    for (const [taskId, r] of [...this.running]) {
      if (r.worker !== w) continue;
      this.running.delete(taskId);
      this.tasksDone++;
      if (r.task.itemId) {
        const item = this.items.get(r.task.itemId);
        if (item && item.status === "scanning") {
          item.status = "error";
          item.error = "scan worker died";
          this.emit("item", item);
        }
      }
    }
    this.emit("progress");
    this.dispatch();
    this.maybeFinish();
  }

  cancelScan() {
    if (this.status !== "scanning") return;
    if (this.cancelSAB) Atomics.store(new Int32Array(this.cancelSAB), 0, 1);
    this.queue = [];
    this.finishScan("cancelled");
  }

  finishScan(status) {
    if (status === "done") this.promoteUnpinnedWrappers();
    this.status = status;
    for (const w of this.workers) w.terminate();
    this.workers = [];
    this.idle = [];
    this.running.clear();
    this.emit("scan-status");
    this.emit("done");
  }

  maybeFinish() {
    if (!(
      this.status === "scanning" &&
      this.queue.length === 0 &&
      this.running.size === 0 &&
      this.pendingAsync === 0
    ))
      return;
    // Duplicate detection runs as a tail phase: the walks collected size
    // candidates; only size-collisions get hashed, then clusters register.
    if (this.dupPhase === 0) {
      this.dupPhase = 1;
      if (this.submitDupHashTasks() > 0) return; // hash tasks now queued
    }
    if (this.dupPhase === 1) {
      this.dupPhase = 2;
      this.registerDuplicates();
    }
    this.finishScan("done");
  }

  // ---------------------------------------------------- duplicates --------

  submitDupHashTasks() {
    const bySize = new Map();
    for (const f of this.dupCandidates) {
      if (!bySize.has(f.size)) bySize.set(f.size, []);
      bySize.get(f.size).push(f);
    }
    this.dupCandidates = [];
    // only size-collisions are worth hashing; biggest potential savings first,
    // hard cap keeps the tail phase bounded on huge disks
    const groups = [...bySize.values()].filter((g) => g.length >= 2);
    groups.sort(
      (a, b) => b[0].size * (b.length - 1) - a[0].size * (a.length - 1),
    );
    const files = groups.slice(0, 400).flat();
    let submitted = 0;
    for (let i = 0; i < files.length; i += 40) {
      this.submit({ type: "hash", files: files.slice(i, i + 40) });
      submitted++;
    }
    return submitted;
  }

  registerDuplicates() {
    let cluster = 0;
    const clusters = [...this.hashResults.values()]
      .filter((c) => c.length >= 2)
      .sort((a, b) => b[0].size * (b.length - 1) - a[0].size * (a.length - 1));
    for (const copies of clusters.slice(0, 120)) {
      cluster++;
      copies.sort((a, b) => b.mtime - a.mtime); // newest first
      const label = `${path.basename(copies[0].path)} — ${copies.length} copies × ${fmtSize(copies[0].size)}`;
      copies.forEach((c, idx) => {
        const newest = idx === 0;
        const item = this.registerItem(
          {
            group: "duplicates",
            name: path.basename(c.path),
            path: c.path,
            kind: "file",
            safety: "caution",
            why: `Identical content to ${copies.length - 1} other file${copies.length > 2 ? "s" : ""} (same size and checksum). Keep at least one copy.`,
            regen: "The other copies remain untouched.",
            bytes: c.size,
            files: 1,
            mtime: c.mtime,
            sized: true,
            badges: newest ? ["newest — suggest keep"] : ["duplicate copy"],
          },
          { allowOverlap: true, claim: false },
        );
        if (item) {
          item.project = label; // cluster key + header label in the UI
          item.projectName = label;
          item.dupNewest = newest;
          this.emit("item", item);
        }
      });
    }
    this.hashResults.clear();
  }

  // ------------------------------------------------------------ pool ------

  submit(task) {
    task.taskId = this.nextTask++;
    task.session = this.session;
    this.tasksTotal++;
    this.queue.push(task);
    this.dispatch();
  }

  dispatch() {
    while (this.idle.length && this.queue.length) {
      const w = this.idle.pop();
      const task = this.queue.shift();
      this.running.set(task.taskId, { worker: w, task });
      w.postMessage(task);
    }
  }

  onWorkerMessage(w, m) {
    // drop messages from a previous session (queued before cancel/rescan)
    if (m.session !== undefined && m.session !== this.session) return;
    switch (m.type) {
      case "task-complete": {
        const r = this.running.get(m.taskId);
        if (r) {
          this.running.delete(m.taskId);
          this.idle.push(r.worker);
        }
        this.tasksDone++;
        this.emit("progress");
        this.dispatch();
        this.maybeFinish();
        break;
      }
      case "size-progress":
      case "size-done": {
        const item = this.items.get(m.itemId);
        if (
          !item ||
          ["deleted", "gone", "deleting", "queued"].includes(item.status)
        )
          break;
        item.bytes = m.bytes;
        item.files = m.files;
        item.denied = m.denied;
        if (m.maxMtime) {
          item.mtime = m.maxMtime;
          item.ageDays = ageInDays(m.maxMtime);
        }
        if (m.type === "size-done") {
          item.status = this.finalStatus(item, m);
          item.sized = true;
        }
        // Size and age only land here, and autoSelect depends on both.
        classify(item, this.classifyCtx());
        this.emit("item", item);
        break;
      }
      case "task-error": {
        if (m.itemId) {
          const item = this.items.get(m.itemId);
          if (item && item.status === "scanning") {
            item.status = "error";
            item.error = m.error;
            this.emit("item", item);
          }
        }
        break;
      }
      case "found-artifact":
        if (this.status === "scanning") this.onArtifact(m);
        break;
      case "found-file":
        if (this.status === "scanning") this.onFoundFile(m);
        break;
      case "found-package":
        if (this.status === "scanning") this.onFoundPackage(m);
        break;
      case "dup-candidates":
        if (this.status === "scanning") this.addDupCandidates(m.files);
        break;
      case "hash-result": {
        const key = m.size + ":" + m.hash;
        if (!this.hashResults.has(key)) this.hashResults.set(key, []);
        this.hashResults
          .get(key)
          .push({ path: m.path, size: m.size, mtime: m.mtime });
        break;
      }
      case "walk-subtask":
        if (this.status === "scanning")
          this.submit({
            type: "walk",
            root: m.dir,
            depth: m.depth,
            config: this.walkConfig,
          });
        break;
      case "walk-status":
        this.emit("walk-status", m.dir);
        break;
      case "walk-done":
        this.walkDenied += m.denied || 0;
        break;
      case "gradle-pin":
        this.onGradlePin(m);
        break;
      case "ndk-pin":
        this.onNdkPin(m);
        break;
      case "found-universal":
        if (this.status === "scanning") this.onFoundUniversal(m);
        break;
    }
  }

  finalStatus(item, m) {
    if (m.missing) return "missing";
    if (m.cancelled) return "done";
    if (item.bytes === 0 && item.denied > 0 && item.files === 0)
      return "denied";
    return "done";
  }

  addDupCandidates(files) {
    if (!Array.isArray(files) || !files.length) return;
    const remaining = DUP_CANDIDATE_LIMIT - this.dupCandidates.length;
    if (remaining <= 0) {
      this.dupCandidatesDropped += files.length;
      return;
    }
    if (files.length <= remaining) {
      this.dupCandidates.push(...files);
    } else {
      this.dupCandidates.push(...files.slice(0, remaining));
      this.dupCandidatesDropped += files.length - remaining;
    }
  }

  // ------------------------------------------------------------ registry --

  registerItem(spec, { allowOverlap = false, claim = true } = {}) {
    let real;
    try {
      real = fs.realpathSync(spec.path);
    } catch {
      return null;
    }
    if (!allowOverlap && this.overlapsClaim(real)) return null;
    const id = `s${this.session}:${this.nextId++}`;
    const item = {
      id,
      group: spec.group,
      name: spec.name,
      path: spec.path,
      real,
      display: display(spec.path),
      safety: spec.safety,
      why: spec.why || "",
      regen: spec.regen || "",
      kind: spec.kind || "dir",
      paths: spec.paths,
      deleteMode: spec.deleteMode || "self",
      contentsExclude: spec.contentsExclude,
      permanentOnly: !!spec.permanentOnly,
      displayOnly: !!spec.displayOnly,
      needs: spec.needs || null,
      badges: spec.badges || [],
      status: "scanning",
      bytes: spec.bytes || 0,
      files: spec.files || 0,
      denied: 0,
      mtime: spec.mtime,
      // classification inputs (see lib/policy.js)
      owner: spec.owner,
      activeProject: !!spec.activeProject,
      alwaysCold: !!spec.alwaysCold,
      regenKind: spec.regenKind,
      commandKey: spec.commandKey || null,
      quitRequired: !!spec.quitRequired,
      dupNewest: !!spec.dupNewest,
      noTotal: !!spec.noTotal,
      appPath: spec.appPath || null,
      sized: !!spec.sized,
      ageDays: spec.mtime ? ageInDays(spec.mtime) : null,
    };
    if (isSelf(this.resolveOwner(item))) return null;
    // Report-only: the size still shows, without a checkbox that can't work.
    // Thinning rewrites app binaries in place and has its own validation.
    if (item.deleteMode !== "thin" && !canEverDelete(item))
      item.displayOnly = true;
    item.ignored = this.ignoredPaths.has(item.display);
    classify(item, this.classifyCtx());
    this.items.set(id, item);
    if (claim) this.claims.add(real);
    if (spec.sized) {
      item.status = "done";
    } else if (item.kind === "files") {
      this.sizeFileList(item);
    } else {
      this.submit({
        type: "size",
        itemId: id,
        target: item.path,
        reportBinaries: !!spec.reportBinaries,
      });
    }
    this.emit("item", item);
    return item;
  }

  overlapsClaim(p) {
    if (this.claims.has(p)) return true;
    let cur = p;
    while (cur.length > 1 && cur !== "/") {
      cur = path.dirname(cur);
      if (this.claims.has(cur)) return true;
    }
    const pref = p + "/";
    for (const c of this.claims) if (c.startsWith(pref)) return true;
    return false;
  }

  sizeFileList(item) {
    let bytes = 0,
      files = 0,
      maxMtime = 0;
    const now = Date.now();
    for (const p of item.paths) {
      try {
        const st = fs.lstatSync(p);
        bytes += st.blocks * 512;
        files++;
        if (st.mtimeMs > maxMtime && st.mtimeMs <= now) maxMtime = st.mtimeMs;
      } catch {}
    }
    item.bytes = bytes;
    item.files = files;
    item.status = "done";
    item.sized = true;
    if (maxMtime) {
      item.mtime = maxMtime;
      item.ageDays = ageInDays(maxMtime);
    }
    classify(item, this.classifyCtx());
  }

  // ------------------------------------------------- classification ------

  /** Applies the user's "never suggest" list to items already on screen. */
  setIgnored(paths) {
    this.ignoredPaths = new Set(paths);
    for (const item of this.items.values()) {
      const was = !!item.ignored;
      item.ignored = this.ignoredPaths.has(item.display);
      if (item.ignored === was) continue;
      classify(item, this.classifyCtx());
      this.emit("item", item);
    }
  }

  classifyCtx() {
    return { fda: this.fda !== false };
  }

  resolveOwner(item) {
    const owner = ownerFor(item);
    if (!owner) return null;
    item.ownerBundleId = owner.bundleId || null;
    item.ownerName = owner.name || null;
    item.ownerAppPath = owner.appPath || null;
    item.ownerProcName = owner.procName || null;
    this.applyRunning(item, owner, running());
    return owner;
  }

  applyRunning(item, owner, snap) {
    item.runningApp = isRunning(owner, snap);
    item.ownerRunningPath = item.runningApp
      ? runningAppPath(owner, snap)
      : null;
  }

  /** Re-check one item's owner against the current snapshot (delete time). */
  refreshOwnerState(item) {
    if (!item) return;
    const owner = {
      bundleId: item.ownerBundleId,
      appPath: item.ownerAppPath,
      procName: item.ownerProcName,
    };
    this.applyRunning(item, owner, running());
    classify(item, this.classifyCtx());
  }

  /// Re-check every item against a fresh process snapshot. Emits only the
  /// items whose classification actually moved, so the 10 Hz coalescer in
  /// server.js is not churned on every tick.
  refreshRunningApps(bundleIdByAppPath, cb = () => {}) {
    refreshRunning(bundleIdByAppPath, () => {
      const snap = running();
      const ctx = this.classifyCtx();
      for (const item of this.items.values()) {
        const owner = {
          bundleId: item.ownerBundleId,
          appPath: item.ownerAppPath,
          procName: item.ownerProcName,
        };
        const was = !!item.runningApp;
        const wasPath = item.ownerRunningPath || null;
        this.applyRunning(item, owner, snap);
        if (item.runningApp === was && item.ownerRunningPath === wasPath)
          continue;
        const moved = classify(item, ctx);
        if (moved || item.ownerRunningPath !== wasPath) this.emit("item", item);
      }
      cb();
    });
  }

  // ---------------------------------------------------- static targets ----

  registerStaticTargets() {
    for (const t of buildStaticTargets()) {
      let st;
      try {
        st = fs.lstatSync(t.path);
      } catch {
        continue;
      }
      if (t.kind === "children" && st.isDirectory()) {
        this.registerChildren(t);
      } else {
        this.registerItem(t);
      }
    }
  }

  registerChildren(t) {
    let ents;
    try {
      ents = fs.readdirSync(t.path, { withFileTypes: true });
    } catch {
      this.registerItem({ ...t, kind: "dir", name: t.name + " (no access)" });
      return;
    }
    // only trust the simctl cross-ref if simctl actually answered — a failed
    // call must NOT make every healthy simulator look like an orphan
    const simInfo =
      t.crossRef === "simctl" && this.simctlOk ? this.simDevices : null;
    // Newest AndroidStudio version dir = current install (heuristic)
    let asCurrent = null;
    if (t.crossRef === "as-version") {
      // numeric version compare — lexical sort would rank legacy "4.2" above "2024.3"
      const verKey = (name) =>
        name
          .replace(/^AndroidStudio/, "")
          .split(".")
          .map((n) => parseInt(n, 10) || 0);
      const cmp = (a, b) => {
        const va = verKey(a),
          vb = verKey(b);
        for (let i = 0; i < Math.max(va.length, vb.length); i++) {
          const d = (va[i] || 0) - (vb[i] || 0);
          if (d) return d;
        }
        return 0;
      };
      const versions = ents
        .filter((e) => e.isDirectory() && e.name.startsWith("AndroidStudio"))
        .map((e) => e.name)
        .sort(cmp);
      asCurrent = versions[versions.length - 1] || null;
    }

    for (const ent of ents) {
      if (!ent.isDirectory() || ent.isSymbolicLink()) continue;
      if (t.childFilter && !t.childFilter(ent.name)) continue;
      if (t.childExclude && t.childExclude.includes(ent.name)) continue;
      const p = path.join(t.path, ent.name);
      if (t.generic && this.overlapsClaim(p)) continue;

      const spec = {
        group: t.group,
        name: prettyName(ent.name),
        path: p,
        safety: t.safety,
        why: t.why,
        regen: t.regen,
        displayOnly: t.displayOnly,
        needs: t.needs,
        badges: [],
      };

      if (t.contentsExclude) {
        spec.deleteMode = t.childDeleteMode || "contents";
        spec.contentsExclude = t.contentsExclude;
        if (t.contentsExclude.some((n) => fs.existsSync(path.join(p, n)))) {
          spec.badges.push("keeps " + t.contentsExclude.join(", "));
        }
      }

      if (t.crossRef === "gradle-pin") {
        if (/^\d+(\.\d+)+$/.test(ent.name)) {
          spec.name = "Gradle " + ent.name;
          spec.gradleVersion = ent.name;
        } else if (ent.name === "modules-2") {
          spec.name = "modules-2 (downloaded dependencies)";
          spec.safety = "caution";
          spec.why =
            "All downloaded dependency JARs shared across Gradle versions.";
        }
      }
      if (t.crossRef === "ndk-pin" && /^\d+(\.\d+)+$/.test(ent.name)) {
        spec.name = "NDK " + ent.name;
        spec.ndkVersion = ent.name;
      }
      if (t.crossRef === "as-version" && ent.name.startsWith("AndroidStudio")) {
        if (ent.name === asCurrent) {
          spec.badges.push("current — keep");
          spec.safety = "caution";
        } else spec.badges.push("old version");
      }
      if (simInfo) {
        const dev = simInfo.get(ent.name);
        if (dev) {
          spec.name = `${dev.name} (${dev.runtime})`;
          spec.safety = "caution";
        } else {
          spec.name = ent.name.slice(0, 8) + "… — orphaned";
          spec.safety = "safe";
          spec.badges.push("orphaned runtime");
          spec.why = "Simulator whose runtime was removed — cannot boot.";
          spec.regen = "Nothing to restore; it is already unusable.";
        }
      }
      if (t.crossRef === "avd") {
        this.registerAvd(p, ent.name, t);
        continue;
      }

      const item = this.registerItem(spec);
      if (item && spec.gradleVersion) item.gradleVersion = spec.gradleVersion;
      if (item && spec.ndkVersion) item.ndkVersion = spec.ndkVersion;
    }
  }

  registerAvd(avdPath, name, t) {
    const avdName = name.replace(/\.avd$/, "");
    const snapshots = path.join(avdPath, "snapshots");
    if (fs.existsSync(snapshots)) {
      this.registerItem({
        group: t.group,
        name: `${avdName} — snapshots`,
        path: snapshots,
        safety: "safe",
        why: "Emulator quick-boot snapshots. The device itself stays intact.",
        regen: "Emulator cold-boots once, then saves new snapshots.",
      });
    }
    const wipeFiles = [
      "userdata-qemu.img",
      "userdata-qemu.img.qcow2",
      "cache.img",
      "cache.img.qcow2",
      "sdcard.img",
      "sdcard.img.qcow2",
    ]
      .map((f) => path.join(avdPath, f))
      .filter((f) => fs.existsSync(f));
    if (wipeFiles.length) {
      this.registerItem(
        {
          group: t.group,
          name: `${avdName} — user data (wipe, keep device)`,
          kind: "files",
          paths: wipeFiles,
          path: avdPath,
          safety: "caution",
          why: "Emulator user data (installed apps, settings). The AVD itself survives.",
          regen: "Emulator boots fresh, like a factory-reset phone.",
          deleteMode: "files",
        },
        { allowOverlap: true, claim: false },
      );
    }
    const whole = this.registerItem(
      {
        group: t.group,
        name: `${avdName} (entire emulator)`,
        path: avdPath,
        safety: "risky",
        why: t.why,
        regen: t.regen,
      },
      { allowOverlap: true },
    );
    // the companion <name>.ini must go with the AVD dir or Device Manager
    // shows a phantom device
    const ini = avdPath.replace(/\.avd$/, ".ini");
    if (whole && fs.existsSync(ini)) whole.extraDelete = [ini];
  }

  // Wrapper dists a completed walk found no project pin for are auto
  // re-downloaded by ./gradlew — same cost profile as the (safe) version
  // caches. Only runs on a full 'done' scan, never after cancel.
  promoteUnpinnedWrappers() {
    for (const item of this.items.values()) {
      if (
        item.path.includes("/.gradle/wrapper/dists/") &&
        item.safety === "caution" &&
        !item.badges.some((b) => b.startsWith("pinned")) &&
        !["deleted", "gone", "deleting", "queued"].includes(item.status)
      ) {
        item.safety = "safe";
        item.badges.push("no project pins this version");
        this.emit("item", item);
      }
    }
  }

  // ---------------------------------------------------- electron sweep ----

  registerElectronSweep() {
    const { base, subdirs, safety, why, regen, skipApps } = ELECTRON_SWEEP;
    let apps;
    try {
      apps = fs.readdirSync(base, { withFileTypes: true });
    } catch {
      return;
    }
    for (const app of apps) {
      if (
        !app.isDirectory() ||
        app.isSymbolicLink() ||
        skipApps.includes(app.name)
      )
        continue;
      for (const sub of subdirs) {
        const p = path.join(base, app.name, sub);
        if (this.overlapsClaim(p)) continue;
        let st;
        try {
          st = fs.lstatSync(p);
        } catch {
          continue;
        }
        if (!st.isDirectory()) continue;
        this.registerItem({
          group: "apps",
          name: `${app.name} — ${sub}`,
          path: p,
          safety,
          why,
          regen,
        });
      }
    }
  }

  // ------------------------------------------- chromium profile sweep -----

  registerChromiumProfileSweep() {
    const { browsers, rootSubdirs, profileSubdirs, safety, why, regen } =
      CHROMIUM_PROFILE_SWEEP;
    for (const b of browsers) {
      let ents;
      try {
        ents = fs.readdirSync(b.dir, { withFileTypes: true });
      } catch {
        continue;
      }
      for (const sub of rootSubdirs) {
        const p = path.join(b.dir, sub);
        let st;
        try {
          st = fs.lstatSync(p);
        } catch {
          continue;
        }
        if (!st.isDirectory() || st.isSymbolicLink()) continue;
        this.registerItem({
          group: "browsers",
          name: `${b.name} — ${sub}`,
          path: p,
          safety,
          why,
          regen,
          owner: { bundleId: b.bundleId, name: b.name },
        });
      }
      for (const ent of ents) {
        if (!ent.isDirectory() || ent.isSymbolicLink()) continue;
        for (const sub of profileSubdirs) {
          const p = path.join(b.dir, ent.name, sub);
          let st;
          try {
            st = fs.lstatSync(p);
          } catch {
            continue;
          }
          if (!st.isDirectory() || st.isSymbolicLink()) continue;
          this.registerItem({
            group: "browsers",
            name: `${b.name} ${ent.name} — ${sub}`,
            path: p,
            safety,
            why,
            regen,
            owner: { bundleId: b.bundleId, name: b.name },
            // A profile subdirectory is live state while the browser is open —
            // this is one of the few cases where deleting it really does
            // corrupt something, so it is a hard block, not advice.
            quitRequired: true,
          });
        }
      }
    }
  }

  // ------------------------------------------------ sandbox cache sweep ---

  registerSandboxSweep() {
    for (const sw of SANDBOX_SWEEPS) {
      let ents;
      try {
        ents = fs.readdirSync(sw.base, { withFileTypes: true });
      } catch {
        continue;
      }
      for (const ent of ents) {
        if (!ent.isDirectory() || ent.isSymbolicLink()) continue;
        const p = path.join(sw.base, ent.name, sw.sub);
        let st;
        try {
          st = fs.lstatSync(p);
        } catch {
          continue;
        }
        if (!st.isDirectory()) continue;
        this.registerItem({
          group: "caches-user",
          name: `${prettyName(ent.name)} — ${sw.label}`,
          path: p,
          safety: "safe",
          why: "Cache folder inside the app sandbox — macOS may purge these under storage pressure, so apps already tolerate losing them.",
          regen: "Rebuilt automatically by the app.",
        });
      }
    }
  }

  // ---------------------------------------------------- cross-refs --------

  resolveFlutterCache() {
    // counts as outstanding work so the scan can't finish (and discard the
    // result) before the login shell answers
    const session = this.session;
    this.pendingAsync++;
    execFile(
      "/bin/zsh",
      ["-lc", "which flutter"],
      { timeout: 8000 },
      (err, stdout) => {
        if (this.session !== session || this.status !== "scanning") return;
        this.pendingAsync--;
        const candidates = [];
        if (!err && stdout.trim()) {
          try {
            const real = fs.realpathSync(stdout.trim());
            candidates.push(
              path.join(path.dirname(path.dirname(real)), "bin", "cache"),
            );
          } catch {}
        }
        candidates.push(
          path.join(HOME, "flutter/bin/cache"),
          path.join(HOME, "development/flutter/bin/cache"),
        );
        for (const c of candidates) {
          try {
            if (fs.statSync(c).isDirectory()) {
              this.registerItem({
                group: "flutter",
                name: "Flutter SDK cache (bin/cache)",
                path: c,
                safety: "safe",
                why: "Engine artifacts downloaded by the flutter tool.",
                regen: "flutter precache / next flutter run re-downloads.",
              });
              break;
            }
          } catch {}
        }
        this.maybeFinish();
      },
    );
  }

  // Enumerates .app bundles at the top level of each root, plus one nested
  // level (e.g. /Applications/Utilities) — shared by universal-binary
  // scanning and the installed-bundle-id lookup for orphan detection.
  listAppBundles(roots) {
    const apps = [];
    for (const root of roots) {
      let ents;
      try {
        ents = fs.readdirSync(root, { withFileTypes: true });
      } catch {
        continue;
      }
      for (const ent of ents) {
        if (!ent.isDirectory() || ent.isSymbolicLink()) continue;
        if (ent.name.endsWith(".app")) {
          apps.push(path.join(root, ent.name));
          continue;
        }
        const sub = path.join(root, ent.name);
        let subEnts;
        try {
          subEnts = fs.readdirSync(sub, { withFileTypes: true });
        } catch {
          continue;
        }
        for (const s of subEnts) {
          if (s.isDirectory() && !s.isSymbolicLink() && s.name.endsWith(".app"))
            apps.push(path.join(sub, s.name));
        }
      }
    }
    return apps;
  }

  // -------------------------------------------------- universal binaries --

  registerUniversalBinaries() {
    const apps = this.listAppBundles(APP_SCAN.roots);
    for (let i = 0; i < apps.length; i += 8) {
      this.submit({ type: "appscan", apps: apps.slice(i, i + 8) });
    }
  }

  onFoundUniversal(m) {
    if (m.savings < APP_SCAN.minSavingsBytes) return;
    let real;
    try {
      real = fs.realpathSync(m.appPath);
    } catch {
      return;
    }
    const name = path.basename(m.appPath, ".app");
    const reason = leaveAloneReason(m.appPath);
    if (reason) {
      // Listed with the reason, but never registered as something to act on.
      this.universalSkipped.push({ name, path: m.appPath, bytes: m.savings, reason });
      return;
    }
    if (this.overlapsClaim(real)) return;
    const item = this.registerItem(
      {
        group: "universal",
        name,
        path: m.appPath,
        safety: "caution",
        why: `Contains ${m.archs.join(" and ")} code, and this Mac only uses ${
          process.arch === "arm64" ? "arm64" : "x86_64"
        }.`,
        regen: "Updating or reinstalling the app brings the full version back.",
        bytes: m.savings,
        files: m.targets.length,
        sized: true,
        deleteMode: "thin",
        badges: [m.archs.join(" + ")],
      },
      { allowOverlap: true, claim: false },
    );
    if (item) {
      item.thinTargets = m.targets;
      this.emit("item", item);
    }
  }

  // ------------------------------------------------- orphaned app leftovers --
  // "Installed?" is checked with mdfind (Spotlight's index of every bundle on
  // the system, any depth) rather than a shallow /Applications directory walk
  // — plenty of legitimate bundle-id-named folders (system components, deeply
  // nested helper apps) live outside a simple 2-level scan and would
  // otherwise be misflagged as orphaned. com.apple.* ids are excluded outright:
  // they're OS-managed private frameworks/services, not "installed apps" in
  // any sense a directory or Spotlight query can confirm reliably, and not
  // something a third-party cleaner should ever suggest removing.

  resolveOrphans(cb) {
    const REV_DNS = /^(com|org|net|io|dev|app|us|ru|co|ai)\.[a-zA-Z0-9.-]+$/;
    const isCandidate = (id) =>
      REV_DNS.test(id) && !id.startsWith("com.apple.");

    const candidates = []; // { kind: 'support'|'pref', id, name }
    let supportEnts;
    try {
      supportEnts = fs.readdirSync(ORPHAN_SCAN.supportDir, {
        withFileTypes: true,
      });
    } catch {
      supportEnts = [];
    }
    for (const ent of supportEnts) {
      if (!ent.isDirectory() || ent.isSymbolicLink() || !isCandidate(ent.name))
        continue;
      candidates.push({ kind: "support", id: ent.name });
    }
    let prefEnts;
    try {
      prefEnts = fs.readdirSync(ORPHAN_SCAN.prefsDir, { withFileTypes: true });
    } catch {
      prefEnts = [];
    }
    for (const ent of prefEnts) {
      if (!ent.isFile() || !ent.name.endsWith(".plist")) continue;
      const base = ent.name.slice(0, -".plist".length);
      if (!isCandidate(base)) continue;
      candidates.push({ kind: "pref", id: base, file: ent.name });
    }

    if (!candidates.length) {
      cb();
      return;
    }
    const ids = [...new Set(candidates.map((c) => c.id))];
    const script = ids
      .map(
        (id) =>
          `echo "${id}:::$(mdfind "kMDItemCFBundleIdentifier == '${id}'" 2>/dev/null | head -1)"`,
      )
      .join("\n");
    execFile(
      "/bin/zsh",
      ["-c", script],
      { timeout: 20000, maxBuffer: 4 * 1024 * 1024 },
      (err, stdout) => {
        const found = new Set();
        for (const line of String(stdout || "").split("\n")) {
          const idx = line.indexOf(":::");
          if (idx === -1) continue;
          if (line.slice(idx + 3).trim()) found.add(line.slice(0, idx));
        }
        // Orphaned preference plists are deliberately NOT registered as
        // deletable items. validateDeletablePath() rejects everything under
        // ~/Library/Preferences/ unconditionally, so every such row used to be
        // scanned, sized, shown, selected and then always fail with "protected
        // path". A .plist is 1-8 KB, mdfind orphan detection is best-effort by
        // its own admission above, and a false positive silently resets a live
        // app's settings — so punching a hole in the strongest guard in the
        // codebase buys nothing. They stay useful as a *badge* on the matching
        // support item, and the vehicle that can actually remove them already
        // works: the uninstaller's findAppLeftovers/validateDeletablePathOrApp
        // path, where removing preferences is what the user actually asked for.
        const orphanPrefs = new Set();
        for (const c of candidates)
          if (c.kind === "pref" && !found.has(c.id)) orphanPrefs.add(c.id);

        for (const c of candidates) {
          if (found.has(c.id)) continue; // Spotlight found a live owner — not orphaned
          if (c.kind !== "support") continue;
          const badges = ["no matching app found"];
          if (orphanPrefs.has(c.id)) badges.push("+ preferences file");
          this.registerItem({
            group: "orphans",
            name: prettyName(c.id),
            path: path.join(ORPHAN_SCAN.supportDir, c.id),
            // Best-effort detection is *uncertainty*, not data loss: this is a
            // "verify before deleting" case, so it belongs in the cost tier
            // (visible, never pre-selected), not banished to the space report.
            safety: "caution",
            why: `App data left behind by "${c.id}" — Spotlight can't find any app on this Mac with that bundle identifier anymore. This is a best-effort check: helper components embedded inside another app (updaters, background agents) can dodge Spotlight's index and show up here even though they're still in use — verify before deleting.`,
            regen:
              "Nothing restores this — it only comes back if the app is reinstalled.",
            badges,
          });
        }
        cb();
      },
    );
  }

  // ------------------------------------------------ updater (Sparkle) sweep --
  // Sparkle — the auto-update framework used by many non-App-Store Mac apps —
  // stages downloaded/extracted update packages in a "Sparkle" subfolder of
  // the app's own Application Support directory. Safe to clear for apps that
  // are still installed (unlike orphan detection above, this targets live
  // apps): the next update check just re-downloads what it needs.
  registerUpdaterLeftovers() {
    let ents;
    try {
      ents = fs.readdirSync(ORPHAN_SCAN.supportDir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const ent of ents) {
      if (!ent.isDirectory() || ent.isSymbolicLink()) continue;
      const sparklePath = path.join(
        ORPHAN_SCAN.supportDir,
        ent.name,
        "Sparkle",
      );
      let st;
      try {
        st = fs.lstatSync(sparklePath);
      } catch {
        continue;
      }
      if (!st.isDirectory()) continue;
      this.registerItem({
        group: "updater",
        name: `${prettyName(ent.name)} — Sparkle update cache`,
        path: sparklePath,
        safety: "safe",
        why: "Downloaded/extracted update packages cached by the Sparkle auto-update framework this app uses.",
        regen:
          "Re-downloaded automatically the next time the app checks for updates.",
      });
    }
  }

  // Cache folders are named by reverse-DNS bundle identifier (or already-known
  // FRIENDLY names). For the rest, ask Spotlight's index (mdfind, already
  // built by macOS — no walk needed) which installed app owns that bundle id,
  // so the UI can show the real app name instead of a raw folder name.
  resolveAppNames() {
    const REV_DNS = /^(com|org|net|io|dev|app|us|ru|co|ai)\.[a-zA-Z0-9.-]+$/;
    const candidates = [];
    const seenIds = new Set();
    for (const item of this.items.values()) {
      if (item.group !== "caches-user" && item.group !== "caches-system")
        continue;
      const base = path.basename(item.path);
      if (!REV_DNS.test(base) || FRIENDLY[base]) continue;
      candidates.push({ item, id: base });
      seenIds.add(base);
    }
    if (!candidates.length) return;
    const ids = [...seenIds].slice(0, 200); // bound worst-case script size/time
    const session = this.session;
    this.pendingAsync++;
    const script = ids
      .map(
        (id) =>
          `echo "${id}:::$(mdfind "kMDItemCFBundleIdentifier == '${id}'" 2>/dev/null | grep '\\.app$' | head -1)"`,
      )
      .join("\n");
    execFile(
      "/bin/zsh",
      ["-c", script],
      { timeout: 20000, maxBuffer: 4 * 1024 * 1024 },
      (err, stdout) => {
        if (this.session !== session || this.status !== "scanning") return;
        this.pendingAsync--;
        const map = new Map();
        for (const line of String(stdout || "").split("\n")) {
          const idx = line.indexOf(":::");
          if (idx === -1) continue;
          const p = line.slice(idx + 3).trim();
          if (p) map.set(line.slice(0, idx), p);
        }
        for (const c of candidates) {
          const appPath = map.get(c.id);
          if (!appPath) continue;
          c.item.name = path.basename(appPath, ".app");
          c.item.appPath = appPath;
          if (!c.item.badges.includes("app identified"))
            c.item.badges.push("app identified");
          this.emit("item", c.item);
        }
        this.maybeFinish();
      },
    );
  }

  onGradlePin({ version, project }) {
    const proj = path.basename(project);
    if (!this.gradlePins.has(version)) this.gradlePins.set(version, new Set());
    this.gradlePins.get(version).add(proj);
    for (const item of this.items.values()) {
      if (
        item.gradleVersion === version &&
        !item.badges.some((b) => b.startsWith("pinned"))
      ) {
        item.badges.push(`pinned by ${proj}`);
        item.safety = "caution";
        this.emit("item", item);
      }
      // wrapper dists (children like "gradle-9.6.0-bin") too
      if (
        item.path.includes("/.gradle/wrapper") &&
        item.name.includes(version) &&
        !item.badges.some((b) => b.startsWith("pinned"))
      ) {
        item.badges.push(`pinned by ${proj}`);
        this.emit("item", item);
      }
    }
  }

  onNdkPin({ version, project }) {
    const proj = path.basename(project);
    if (!this.ndkPins.has(version)) this.ndkPins.set(version, new Set());
    this.ndkPins.get(version).add(proj);
    for (const item of this.items.values()) {
      if (
        item.ndkVersion === version &&
        !item.badges.some((b) => b.startsWith("pinned"))
      ) {
        item.badges.push(`pinned by ${proj}`);
        this.emit("item", item);
      }
    }
  }

  // ---------------------------------------------------- walker results ----

  onArtifact(m) {
    let real;
    try {
      real = fs.realpathSync(m.path);
    } catch {
      return;
    }
    if (this.overlapsClaim(real)) return;
    const projName = path.basename(m.project);
    const badges = [];
    // parentMtime is a better signal than the artifact's own age: a 60-day-old
    // node_modules in a project you edited yesterday is still needed. Recorded
    // as activeProject so policy.js can suppress auto-selection rather than
    // merely decorate the row.
    const parentAge = ageInDays(m.parentMtime);
    const activeProject = parentAge !== null && parentAge < ACTIVE_PROJECT_DAYS;
    if (activeProject) badges.push("active project");
    const item = this.registerItem({
      group: "projects",
      activeProject,
      name: `${projName} / ${path.basename(m.path)}`,
      path: m.path,
      safety: m.safety,
      why: m.why,
      regen: m.regen,
      badges,
      reportBinaries: true,
    });
    if (item) {
      item.project = m.project;
      item.projectName = projName;
    }
  }

  onFoundFile(m) {
    let real;
    try {
      real = fs.realpathSync(m.path);
    } catch {
      return;
    }
    const insideArtifact = !!m.inArtifact;
    if (!insideArtifact && this.overlapsClaim(real)) return;
    const group =
      m.kind === "large"
        ? "large"
        : m.kind === "binary"
          ? "binaries"
          : "installers";
    // a binary sitting OUTSIDE a build dir may be a deliberately archived
    // release (signing + exact source needed to reproduce) — never 'safe'
    // Big files: Downloads leftovers are usually re-downloadable (caution);
    // anything in personal folders is treated as real data (risky).
    const safety =
      m.kind === "large"
        ? m.inDownloads
          ? "caution"
          : "risky"
        : m.kind === "binary"
          ? insideArtifact
            ? "safe"
            : "caution"
          : "caution";
    const why =
      m.kind === "large"
        ? m.media
          ? "Big media file — review it yourself; deleting loses it unless you have a backup."
          : m.inDownloads
            ? "Big file sitting in Downloads — often a leftover you can re-download."
            : "Big file — judge for yourself whether it is still needed."
        : m.kind === "binary"
          ? insideArtifact
            ? "Built app binary inside build output — rebuilt by your next build."
            : "App binary outside any build folder — may be an archived release you want to keep."
          : "Installer/archive in Downloads — usually no longer needed after installing.";
    const regen =
      m.kind === "binary"
        ? "Next build regenerates it."
        : m.kind === "large" && !m.inDownloads
          ? "Gone for good unless backed up elsewhere."
          : "Re-download if ever needed again.";
    const badges = insideArtifact ? ["inside build output"] : [];
    if (m.media) badges.push("media");
    const item = this.registerItem(
      {
        group,
        name: path.basename(m.path),
        path: m.path,
        kind: "file",
        safety,
        why,
        regen,
        bytes: m.bytes,
        files: 1,
        mtime: m.mtime,
        sized: true,
        badges,
      },
      { allowOverlap: insideArtifact, claim: !insideArtifact },
    );
    // binaries inside a listed build dir are already counted in the parent
    // item's size — exclude from totals so nothing double-counts
    if (item && insideArtifact) {
      item.noTotal = true;
      this.emit("item", item);
    }
  }

  onFoundPackage(m) {
    let real;
    try {
      real = fs.realpathSync(m.path);
    } catch {
      return;
    }
    if (this.overlapsClaim(real)) return;
    // Photos/Music libraries: sized so the user sees where the space went,
    // never deletable from here — one wrong click would erase a photo library
    this.registerItem({
      group: "large",
      name: path.basename(m.path),
      path: m.path,
      safety: "risky",
      why: "A macOS media library (all your photos/music live inside this single package). Manage it from within the app that owns it — never delete it from a cleaner.",
      regen: "Cannot be regenerated — this is your actual library.",
      displayOnly: true,
      badges: ["media library"],
    });
  }

  // -------------------------------------------------- personal & media ----
  // Items every Mac user has, no developer tools required.

  registerPersonal() {
    // Screenshots sitting on the Desktop
    const desktop = path.join(HOME, "Desktop");
    const shotRe = /^(screen ?shot|screenshot|cleanshot|screen ?recording)/i;
    const shotExts = [".png", ".jpg", ".jpeg", ".mov", ".mp4", ".gif"];
    try {
      const shots = fs
        .readdirSync(desktop, { withFileTypes: true })
        .filter(
          (e) =>
            e.isFile() &&
            shotRe.test(e.name) &&
            shotExts.includes(path.extname(e.name).toLowerCase()),
        )
        .map((e) => path.join(desktop, e.name));
      if (shots.length) {
        this.registerItem(
          {
            group: "personal",
            name: `Screenshots on Desktop (${shots.length})`,
            kind: "files",
            paths: shots,
            path: desktop,
            safety: "caution",
            why: "Screen shots and recordings piling up on the Desktop.",
            regen: "Gone once deleted — keep any you still need.",
            deleteMode: "files",
          },
          { allowOverlap: true, claim: false },
        );
      }
    } catch {}

    // Old files in Downloads (top level, untouched for 90+ days)
    const downloads = path.join(HOME, "Downloads");
    const NINETY_DAYS = STALE_DOWNLOAD_DAYS * 24 * 3600 * 1000;
    try {
      const old = [];
      let bytes = 0;
      for (const e of fs.readdirSync(downloads, { withFileTypes: true })) {
        if (!e.isFile() || e.name.startsWith(".")) continue;
        const p = path.join(downloads, e.name);
        try {
          const st = fs.lstatSync(p);
          if (Date.now() - st.mtimeMs > NINETY_DAYS && st.size >= 1024 * 1024) {
            old.push(p);
            bytes += st.blocks * 512;
          }
        } catch {}
      }
      if (old.length) {
        this.registerItem(
          {
            group: "personal",
            name: `Downloads untouched for 90+ days (${old.length})`,
            kind: "files",
            paths: old,
            path: downloads,
            safety: "caution",
            why: "Files in Downloads you have not opened in three months — usually already installed, read, or forgotten.",
            regen: "Most can be re-downloaded; check the list before deleting.",
            deleteMode: "files",
          },
          { allowOverlap: true, claim: false },
        );
      }
    } catch {}
  }

  // ---------------------------------------------------- deletion hooks ----
  //
  // These take the ITEM OBJECT, not an id to look up in `this.items`. A
  // delete/thin job can outlive the scan session it was queued from — the
  // user rescans while a big batch is still draining — and `startScan()`
  // calls `this.items.clear()`. A lookup-by-id here would then silently
  // find nothing and skip the `emit`, so the file genuinely gets removed on
  // disk but the client never hears about it: the row stays "hidden" behind
  // the confirm-time optimism forever and the UI has no idea the job even
  // finished. The caller already holds the item (it queued the job with it),
  // so operating on the reference directly makes this immune to that race.

  markDeleting(item) {
    if (!item) return;
    item.status = "deleting";
    this.emit("item", item);
  }

  markThinning(item) {
    if (!item) return;
    item.status = "thinning";
    this.emit("item", item);
  }

  markThinned(item, ok, errMsg) {
    if (!item) return;
    if (ok) {
      item.status = "thinned";
      item.bytes = 0;
      item.files = 0;
    } else {
      item.status = "error";
      item.error = errMsg;
    }
    this.emit("item", item);
  }

  markGone(item) {
    if (!item) return;
    item.status = "gone";
    this.emit("item", item);
  }

  markDeleted(item, ok, errMsg) {
    if (!item) return;
    if (ok) {
      item.status = "deleted";
      // Descendants of a deleted ancestor are gone too (e.g. AVD snapshots
      // when the whole AVD was deleted) — but don't count them as reclaimed.
      // Only when the item's WHOLE tree was actually removed: kind 'files'
      // deletes a few files and 'contents' keeps the dir, so no cascade.
      if (item.kind !== "files" && item.deleteMode !== "contents") {
        const pref = item.real + "/";
        for (const other of this.items.values()) {
          if (
            other !== item &&
            other.status !== "deleted" &&
            (other.real.startsWith(pref) || other.real === item.real)
          ) {
            other.status = "gone";
            this.emit("item", other);
          }
        }
      }
    } else {
      item.status = "error";
      item.error = errMsg;
    }
    this.emit("item", item);
  }
}

export { GROUPS, HOME };
