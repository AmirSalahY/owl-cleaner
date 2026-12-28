// Non-scanner "system tools": memory info, app uninstaller, login items /
// launch agents, and a couple of one-shot maintenance commands. Kept separate
// from lib/scanner.js since none of this is about disk-space accounting.

import { execFile } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export const HOME = os.homedir();
const LSREGISTER =
  "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister";

const shq = (s) => "'" + String(s).replace(/'/g, "'\\''") + "'";
const b64 = (s) => Buffer.from(s, "utf8").toString("base64");
const unb64 = (s) => {
  try {
    return Buffer.from(s, "base64").toString("utf8");
  } catch {
    return null;
  }
};

// -------------------------------------------------------------- memory ----

export function vmStat(cb) {
  execFile("/usr/bin/vm_stat", [], { timeout: 5000 }, (err, stdout) => {
    if (err) {
      cb(null);
      return;
    }
    const pageSizeMatch = stdout.match(/page size of (\d+) bytes/);
    const pageSize = pageSizeMatch ? Number(pageSizeMatch[1]) : 4096;
    const get = (label) => {
      const m = stdout.match(
        new RegExp(
          label.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + ":\\s+(\\d+)\\.",
        ),
      );
      return m ? Number(m[1]) * pageSize : 0;
    };
    cb({
      pageSize,
      free: get("Pages free"),
      active: get("Pages active"),
      inactive: get("Pages inactive"),
      speculative: get("Pages speculative"),
      wired: get("Pages wired down"),
      compressed: get("Pages occupied by compressor"),
      purgeable: get("Pages purgeable"),
      total: os.totalmem(),
    });
  });
}

export function topProcesses(cb) {
  execFile(
    "/bin/ps",
    ["-Ao", "pid,rss,comm", "-r"],
    { timeout: 5000, maxBuffer: 4 * 1024 * 1024 },
    (err, stdout) => {
      if (err) {
        cb([]);
        return;
      }
      const lines = stdout.trim().split("\n").slice(1, 16); // header + top 15
      const procs = lines
        .map((line) => {
          const m = line.trim().match(/^(\d+)\s+(\d+)\s+(.*)$/);
          if (!m) return null;
          const full = m[3];
          return {
            pid: Number(m[1]),
            rssBytes: Number(m[2]) * 1024,
            name: path.basename(full),
            command: full,
          };
        })
        .filter(Boolean);
      cb(procs);
    },
  );
}

// `purge` requires root even for the owning user — a background Node process
// can't just run it. Routing through osascript's "with administrator
// privileges" triggers the real macOS auth dialog (password/Touch ID),
// which is the standard, honest way a GUI tool asks for one-off elevation.
export function purgeMemory(cb) {
  // If the charge daemon is installed it's already root and can run purge for
  // us — no prompt. Falls through to the auth dialog when it isn't.
  // The acknowledgement only comes once purge has finished, hence the longer
  // timeout.
  daemonRequest(
    { purgeMemory: true },
    (reqErr) => (reqErr ? purgeMemoryElevated(cb) : cb(null)),
    { timeoutMs: 20000 },
  );
}

function purgeMemoryElevated(cb) {
  const script =
    'do shell script "/usr/sbin/purge" with administrator privileges ' +
    'with prompt "Owl Cleaner wants to free inactive memory (purge)."';
  execFile(
    "/usr/bin/osascript",
    ["-e", script],
    { timeout: 60000 },
    (err, _so, se) => {
      if (!err) {
        cb(null);
        return;
      }
      const msg = String(se || err.message || "").trim();
      cb(
        /User canceled|-128/.test(msg)
          ? "Cancelled — no password entered."
          : msg || "Failed to run purge.",
      );
    },
  );
}

// ------------------------------------------------------------- app list ---

// followSymlinks stays off for the uninstaller: deleting *through* a symlink
// would remove the target, not the link. The read-only picker wants them on —
// /Applications/Safari.app is a symlink into the system Cryptex, so Safari is
// invisible without it.
function listAppPaths(roots, { followSymlinks = false } = {}) {
  const apps = [];
  for (const root of roots) {
    let ents;
    try {
      ents = fs.readdirSync(root, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const ent of ents) {
      if (!ent.name.endsWith(".app")) continue;
      const full = path.join(root, ent.name);
      if (ent.isDirectory() && !ent.isSymbolicLink()) {
        apps.push(full);
        continue;
      }
      if (followSymlinks && ent.isSymbolicLink()) {
        try {
          if (fs.statSync(full).isDirectory()) apps.push(full);
        } catch {}
      }
    }
  }
  return apps;
}

// /System/Applications is deliberately excluded — this uninstaller must never
// be pointed at OS-shipped apps.
//
// One `plutil -convert json` per app (instead of two separate `-extract`
// calls) halves the number of subprocess spawns, which is what actually
// dominates load time once there are dozens of installed apps. Results are
// cached briefly since re-listing on every tab switch re-spawns everything.
let appsCache = null; // { at, list }
const APPS_CACHE_TTL = 15000;

export function invalidateAppsCache() {
  appsCache = null;
}

export function listInstalledApps(cb) {
  if (appsCache && Date.now() - appsCache.at < APPS_CACHE_TTL) {
    cb(appsCache.list);
    return;
  }
  readApps(listAppPaths(USER_APP_ROOTS), (list) => {
    appsCache = { at: Date.now(), list };
    cb(list);
  });
}

const USER_APP_ROOTS = ["/Applications", path.join(HOME, "Applications")];
// Apps that can be picked for "never record my clipboard". Unlike the
// uninstaller list this *must* include /System/Applications: Safari is the one
// browser whose private windows can't be detected, so excluding it by app is
// the only way to cover it — and it doesn't live in /Applications.
const ALL_APP_ROOTS = USER_APP_ROOTS.concat([
  "/System/Applications",
  "/System/Applications/Utilities",
  "/Applications/Utilities",
]);

let pickerCache = null;
export function listAllApps(cb) {
  if (pickerCache && Date.now() - pickerCache.at < APPS_CACHE_TTL) {
    cb(pickerCache.list);
    return;
  }
  readApps(listAppPaths(ALL_APP_ROOTS, { followSymlinks: true }), (list) => {
    pickerCache = { at: Date.now(), list };
    cb(list);
  });
}

// Shared plist read for both lists above. One `plutil -convert json` per app
// (rather than two `-extract` calls) halves the subprocess count, which is what
// actually dominates the time once there are dozens of apps.
function readApps(apps, cb) {
  if (!apps.length) {
    cb([]);
    return;
  }
  const script = apps
    .map((a) => {
      const info = path.join(a, "Contents/Info.plist");
      return `echo "${b64(a)}:::$(plutil -convert json -o - ${shq(info)} 2>/dev/null | base64 | tr -d '\\n')"`;
    })
    .join("\n");
  execFile(
    "/bin/zsh",
    ["-c", script],
    { timeout: 20000, maxBuffer: 16 * 1024 * 1024 },
    (err, stdout) => {
      const list = [];
      for (const line of String(stdout || "").split("\n")) {
        const sep = line.indexOf(":::");
        if (sep < 0) continue;
        const appPath = unb64(line.slice(0, sep));
        const b64Json = line.slice(sep + 3).trim();
        if (!appPath || !b64Json) continue;
        let plist;
        try {
          plist = JSON.parse(Buffer.from(b64Json, "base64").toString("utf8"));
        } catch {
          continue;
        }
        const bundleId = (plist.CFBundleIdentifier || "").trim();
        if (!bundleId) continue;
        list.push({
          path: appPath,
          name: path.basename(appPath, ".app"),
          bundleId,
          version: (plist.CFBundleShortVersionString || "").trim(),
          executable: (plist.CFBundleExecutable || "").trim(),
        });
      }
      list.sort((a, b) => a.name.localeCompare(b.name));
      cb(list);
    },
  );
}

// ------------------------------------------------------------ leftovers ---
// Known real locations app data/preferences/helper-agent leftovers live in,
// keyed off the app's own bundle id. Group Containers are intentionally not
// swept here — their naming ("group.<vendor>.<suite>") doesn't reliably map
// back to one app's bundle id, and a wrong match there risks shared data used
// by other still-installed apps in the same suite.
export function findAppLeftovers(bundleId, appName) {
  const L = path.join(HOME, "Library");
  const found = [];
  const tryAdd = (p) => {
    try {
      const st = fs.lstatSync(p);
      if (!st.isSymbolicLink()) found.push(p);
    } catch {}
  };

  tryAdd(path.join(L, "Application Support", bundleId));
  tryAdd(path.join(L, "Application Support", appName));
  tryAdd(path.join(L, "Caches", bundleId));
  tryAdd(path.join(L, "Saved Application State", bundleId + ".savedState"));
  tryAdd(path.join(L, "Containers", bundleId));
  tryAdd(path.join(L, "HTTPStorages", bundleId));
  tryAdd(path.join(L, "WebKit", bundleId));
  tryAdd(path.join(L, "Logs", appName));

  try {
    for (const ent of fs.readdirSync(path.join(L, "Preferences"), {
      withFileTypes: true,
    })) {
      if (!ent.isFile()) continue;
      if (
        ent.name === bundleId + ".plist" ||
        ent.name.startsWith(bundleId + ".")
      ) {
        found.push(path.join(L, "Preferences", ent.name));
      }
    }
  } catch {}

  try {
    for (const ent of fs.readdirSync(path.join(L, "LaunchAgents"), {
      withFileTypes: true,
    })) {
      if (ent.isFile() && ent.name.startsWith(bundleId))
        found.push(path.join(L, "LaunchAgents", ent.name));
    }
  } catch {}

  return [...new Set(found)];
}

export function sizeAll(paths, cb) {
  if (!paths.length) {
    cb(new Map());
    return;
  }
  const script = paths
    .map((p) => `du -sk ${shq(p)} 2>/dev/null | cut -f1`)
    .join("\n");
  execFile(
    "/bin/zsh",
    ["-c", script],
    { timeout: 30000, maxBuffer: 4 * 1024 * 1024 },
    (err, stdout) => {
      const lines = String(stdout || "")
        .trim()
        .split("\n");
      const map = new Map();
      paths.forEach((p, i) => {
        const kb = parseInt(lines[i], 10);
        map.set(p, Number.isNaN(kb) ? 0 : kb * 1024);
      });
      cb(map);
    },
  );
}

/**
 * Ask an app to quit. `force` escalates to pkill after a grace period, which is
 * right for the uninstaller (the app is going away regardless) and WRONG for
 * "quit Chrome before I clean its cache" — force-killing an editor there would
 * discard the user's unsaved work. Cleaning passes force: false and simply
 * reports back if the app is still running.
 */
export function quitApp(appPath, opts, cb) {
  if (typeof opts === "function") {
    cb = opts;
    opts = {};
  }
  const { force = true } = opts || {};
  const esc = appPath.replace(/\\/g, "\\\\").replace(/"/g, '\\"');
  execFile(
    "/usr/bin/osascript",
    ["-e", `tell application "${esc}" to quit`],
    { timeout: 8000 },
    () => {
      if (!force) return setTimeout(() => cb(), 1500);
      setTimeout(() => {
        execFile("/usr/bin/pkill", ["-f", appPath], { timeout: 5000 }, () =>
          cb(),
        );
      }, 1500);
    },
  );
}

// -------------------------------------------------------------- app icon --
// Small PNG thumbnail for the Uninstaller / Login Items / Launch Agents
// lists. Reads CFBundleIconFile from Info.plist (falling back to the first
// .icns in Resources) and lets `sips` do the .icns → .png conversion.
export function appIconPng(appPath, cb) {
  const infoPath = path.join(appPath, "Contents/Info.plist");
  const resources = path.join(appPath, "Contents/Resources");
  execFile(
    "/usr/bin/plutil",
    ["-extract", "CFBundleIconFile", "raw", "-o", "-", infoPath],
    { timeout: 5000 },
    (_err, stdout) => {
      let iconName = String(stdout || "").trim();
      let icnsPath = null;
      if (iconName) {
        if (!iconName.toLowerCase().endsWith(".icns")) iconName += ".icns";
        const p = path.join(resources, iconName);
        try {
          if (fs.statSync(p).isFile()) icnsPath = p;
        } catch {}
      }
      if (!icnsPath) {
        try {
          const found = fs
            .readdirSync(resources)
            .find((f) => f.toLowerCase().endsWith(".icns"));
          if (found) icnsPath = path.join(resources, found);
        } catch {}
      }
      if (!icnsPath) {
        cb(null);
        return;
      }
      const tmp = path.join(
        os.tmpdir(),
        `owl-icon-${crypto.randomBytes(6).toString("hex")}.png`,
      );
      execFile(
        "/usr/bin/sips",
        ["-s", "format", "png", "-Z", "64", icnsPath, "--out", tmp],
        { timeout: 8000 },
        (err2) => {
          if (err2) {
            cb(null);
            return;
          }
          fs.readFile(tmp, (err3, buf) => {
            fs.unlink(tmp, () => {});
            cb(err3 ? null : buf);
          });
        },
      );
    },
  );
}

// ------------------------------------------------------------ login items --

// osascript only gives back a name, not a path — guess the owning .app the
// same two places every other app lookup in this file checks, purely so the
// UI can show its real icon instead of a generic placeholder.
function guessAppPath(name) {
  for (const root of ["/Applications", path.join(HOME, "Applications")]) {
    const p = path.join(root, name + ".app");
    try {
      if (fs.lstatSync(p).isDirectory()) return p;
    } catch {}
  }
  return null;
}

export function listLoginItems(cb) {
  execFile(
    "/usr/bin/osascript",
    [
      "-e",
      'tell application "System Events" to get the name of every login item',
    ],
    { timeout: 8000 },
    (err, stdout) => {
      const names = err
        ? []
        : String(stdout || "")
            .split(", ")
            .map((s) => s.trim())
            .filter(Boolean);
      cb(names.map((name) => ({ name, path: guessAppPath(name) })));
    },
  );
}

export function removeLoginItem(name, cb) {
  const esc = name.replace(/\\/g, "\\\\").replace(/"/g, '\\"');
  execFile(
    "/usr/bin/osascript",
    ["-e", `tell application "System Events" to delete login item "${esc}"`],
    { timeout: 8000 },
    (err) => cb(!err),
  );
}

// --------------------------------------------------------- launch agents --
// Per-user (~/Library/LaunchAgents) only — never system/root-owned agents.
// "Disable" = bootout + rename with a .disabled suffix so it won't reload at
// next login; "enable" reverses both steps. Renaming (not deleting) keeps
// this fully reversible from the UI.

const AGENT_FILE_RE = /^[^/]+\.plist(\.disabled)?$/;

export function listLaunchAgents(cb) {
  const dir = path.join(HOME, "Library/LaunchAgents");
  let ents;
  try {
    ents = fs.readdirSync(dir, { withFileTypes: true });
  } catch {
    cb([]);
    return;
  }
  const files = ents
    .filter((e) => e.isFile() && AGENT_FILE_RE.test(e.name))
    .map((e) => e.name);
  if (!files.length) {
    cb([]);
    return;
  }
  const script = files
    .map((f) => {
      const p = path.join(dir, f);
      return `echo "${b64(f)}:::$(plutil -extract Label raw -o - ${shq(p)} 2>/dev/null):::$(plutil -extract Program raw -o - ${shq(p)} 2>/dev/null || plutil -extract ProgramArguments.0 raw -o - ${shq(p)} 2>/dev/null)"`;
    })
    .join("\n");
  execFile(
    "/bin/zsh",
    ["-c", script],
    { timeout: 15000, maxBuffer: 4 * 1024 * 1024 },
    (err, stdout) => {
      const items = [];
      for (const line of String(stdout || "").split("\n")) {
        const parts = line.split(":::");
        const file = unb64(parts[0] || "");
        if (!file) continue;
        const disabled = file.endsWith(".disabled");
        const label =
          (parts[1] || "").trim() || file.replace(/\.plist(\.disabled)?$/, "");
        const program = (parts[2] || "").trim();
        // Program often points at .../Foo.app/Contents/MacOS/Foo — walk back up
        // to the .app bundle so the UI can show that app's real icon.
        const appMatch = program.match(/^(.*\.app)\//);
        items.push({
          file,
          label,
          program,
          appPath: appMatch ? appMatch[1] : null,
          disabled,
        });
      }
      execFile("/bin/launchctl", ["list"], { timeout: 8000 }, (err2, out2) => {
        const running = new Set(
          String(out2 || "")
            .split("\n")
            .map((l) => l.trim().split(/\s+/).pop())
            .filter(Boolean),
        );
        for (const it of items)
          it.running = !it.disabled && running.has(it.label);
        items.sort((a, b) => a.label.localeCompare(b.label));
        cb(items);
      });
    },
  );
}

export function setLaunchAgentEnabled(file, enable, cb) {
  if (!AGENT_FILE_RE.test(file)) {
    cb(new Error("invalid agent file"));
    return;
  }
  const dir = path.join(HOME, "Library/LaunchAgents");
  const uid = process.getuid();
  if (enable) {
    if (!file.endsWith(".disabled")) {
      cb(new Error("already enabled"));
      return;
    }
    const from = path.join(dir, file);
    const to = path.join(dir, file.replace(/\.disabled$/, ""));
    fs.rename(from, to, (err) => {
      if (err) {
        cb(err);
        return;
      }
      execFile(
        "/bin/launchctl",
        ["bootstrap", `gui/${uid}`, to],
        { timeout: 8000 },
        () => cb(null),
      );
    });
  } else {
    if (file.endsWith(".disabled")) {
      cb(new Error("already disabled"));
      return;
    }
    const from = path.join(dir, file);
    const to = path.join(dir, file + ".disabled");
    execFile(
      "/bin/launchctl",
      ["bootout", `gui/${uid}`, from],
      { timeout: 8000 },
      () => {
        fs.rename(from, to, (err) => cb(err || null));
      },
    );
  }
}

// --------------------------------------------------------- maintenance ----

export function rebuildLaunchServices(cb) {
  execFile(
    LSREGISTER,
    ["-kill", "-r", "-domain", "local", "-domain", "system", "-domain", "user"],
    { timeout: 60000 },
    (err, _so, se) => cb(err ? String(se || err.message).trim() : null),
  );
}

export function rebuildFontCache(cb) {
  execFile(
    "/usr/bin/atsutil",
    ["databases", "-remove"],
    { timeout: 30000 },
    (err, _so, se) => {
      if (err) {
        cb(String(se || err.message).trim());
        return;
      }
      execFile(
        "/usr/bin/atsutil",
        ["server", "-shutdown"],
        { timeout: 10000 },
        () => {
          execFile(
            "/usr/bin/atsutil",
            ["server", "-ping"],
            { timeout: 10000 },
            () => cb(null),
          );
        },
      );
    },
  );
}

// User-owned processes — Finder/Dock relaunch instantly under launchd, no
// admin prompt needed.
export function refreshFinderDock(cb) {
  execFile("/usr/bin/killall", ["Finder"], { timeout: 8000 }, () => {
    execFile(
      "/usr/bin/killall",
      ["Dock"],
      { timeout: 8000 },
      (err, _so, se) => {
        cb(err ? String(se || err.message).trim() : null);
      },
    );
  });
}

// ~/Library/Logs/DiagnosticReports and CrashReporter are user-owned — no
// admin prompt, just a straight recursive clear of file contents (the dirs
// themselves are left in place since macOS re-creates them anyway).
export function cleanDiagnosticLogs(cb) {
  const dirs = [
    path.join(HOME, "Library/Logs/DiagnosticReports"),
    path.join(HOME, "Library/Logs/CrashReporter"),
  ];
  let freed = 0;
  for (const dir of dirs) {
    let ents;
    try {
      ents = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const ent of ents) {
      const p = path.join(dir, ent.name);
      try {
        const st = fs.lstatSync(p);
        if (st.isSymbolicLink()) continue;
        freed += st.isDirectory() ? dirSize(p) : st.size;
        fs.rmSync(p, { recursive: true, force: true });
      } catch {}
    }
  }
  cb(null, freed);
}

function dirSize(dir) {
  let total = 0;
  let ents;
  try {
    ents = fs.readdirSync(dir, { withFileTypes: true });
  } catch {
    return 0;
  }
  for (const ent of ents) {
    const p = path.join(dir, ent.name);
    try {
      if (ent.isSymbolicLink()) continue;
      if (ent.isDirectory()) total += dirSize(p);
      else total += fs.statSync(p).size;
    } catch {}
  }
  return total;
}

// Root-owned system operations route through the same "administrator
// privileges" osascript dialog as purgeMemory — the honest, standard way a
// GUI tool asks macOS for one-off elevation instead of silently running as
// a background daemon with stored credentials.
function runWithAdminPrivileges(shellScript, prompt, cb) {
  const script = `do shell script ${JSON.stringify(shellScript)} with administrator privileges with prompt ${JSON.stringify(prompt)}`;
  execFile(
    "/usr/bin/osascript",
    ["-e", script],
    { timeout: 120000 },
    (err, _so, se) => {
      if (!err) {
        cb(null);
        return;
      }
      const msg = String(se || err.message || "").trim();
      cb(
        /User canceled|-128/.test(msg)
          ? "Cancelled — no password entered."
          : msg || "Failed.",
      );
    },
  );
}

// Flushes the system DNS cache and restarts mDNSResponder — fixes stale DNS
// after switching networks or VPNs.
export function resetNetworkServices(cb) {
  runWithAdminPrivileges(
    "/usr/bin/dscacheutil -flushcache; /usr/bin/killall -HUP mDNSResponder",
    "Owl Cleaner wants to reset network services (flush DNS cache).",
    cb,
  );
}

// Local Time Machine snapshots are the largest thing macOS itself marks as
// removable. macOS decides what it gives back, so callers report free space
// before and after instead of promising an amount.
export function listSnapshots(cb) {
  execFile(
    "/usr/bin/tmutil",
    ["listlocalsnapshots", "/"],
    { timeout: 10000 },
    (err, stdout) =>
      cb(
        err
          ? null
          : String(stdout || "")
              .split("\n")
              .filter((l) => l.startsWith("com.apple.TimeMachine.")).length,
      ),
  );
}

export function thinSnapshots(cb) {
  runWithAdminPrivileges(
    "/usr/bin/tmutil thinlocalsnapshots / 999999999999 4",
    "Owl Cleaner wants to ask macOS to release local Time Machine snapshots.",
    cb,
  );
}

// Forces Spotlight to rebuild its index for the boot volume — fixes stale or
// missing search results after metadata corruption.
export function rebuildSpotlightIndex(cb) {
  runWithAdminPrivileges(
    "/usr/bin/mdutil -E /",
    "Owl Cleaner wants to rebuild the Spotlight index (this can take a while in the background).",
    cb,
  );
}

// ------------------------------------------------------------- live stats --

// Two os.cpus() samples ~150ms apart, diffed, give an instantaneous busy %
// without shelling out to `top`.
export function cpuUsage(cb) {
  const s1 = os.cpus();
  setTimeout(() => {
    const s2 = os.cpus();
    let idle = 0,
      total = 0;
    for (let i = 0; i < s2.length; i++) {
      const t1 = s1[i].times,
        t2 = s2[i].times;
      const idleDelta = t2.idle - t1.idle;
      const totalDelta =
        t2.user -
        t1.user +
        (t2.nice - t1.nice) +
        (t2.sys - t1.sys) +
        idleDelta +
        (t2.irq - t1.irq);
      idle += idleDelta;
      total += totalDelta;
    }
    cb(total > 0 ? Math.round((1 - idle / total) * 1000) / 10 : 0);
  }, 150);
}

// Battery + charge state from the AppleSmartBattery IOKit node. `ioreg`'s
// plain (non-plist) output is far cheaper to parse than the XML `-a` form:
// top-level keys are printed as `"Key" = value`, while keys nested inside the
// BatteryData blob use `"Key"=value` with no spaces — so anchoring on the
// spaced form is what keeps us from reading a nested MaxCapacity by mistake.
// Returns null on machines with no battery (desktops).
export function batteryStatus(cb) {
  execFile(
    "/usr/sbin/ioreg",
    ["-rn", "AppleSmartBattery"],
    { timeout: 5000, maxBuffer: 4 * 1024 * 1024 },
    (err, stdout) => {
      if (err) {
        cb(null);
        return;
      }
      const text = String(stdout || "");
      if (!text.trim()) {
        cb(null);
        return;
      }

      const num = (key) => {
        const m = text.match(new RegExp('"' + key + '" = (-?\\d+)'));
        return m ? Number(m[1]) : null;
      };
      const bool = (key) => {
        const m = text.match(new RegExp('"' + key + '" = (Yes|No)'));
        return m ? m[1] === "Yes" : null;
      };

      const percent = num("CurrentCapacity");
      if (percent === null) {
        cb(null);
        return;
      }

      // Design vs. present full-charge capacity in mAh is the usual health
      // proxy. MaxCapacity reads 100 on Apple Silicon (it's a percentage
      // there), so NominalChargeCapacity is the one that actually varies.
      const design = num("DesignCapacity");
      const nominal =
        num("NominalChargeCapacity") ?? num("AppleRawMaxCapacity");
      const health =
        design && nominal ? Math.round((nominal / design) * 1000) / 10 : null;

      // 65535 is the sentinel for "still estimating" / not applicable.
      const mins = (v) => (v === null || v === 65535 || v <= 0 ? null : v);
      const charging = bool("IsCharging");

      cb({
        percent,
        charging: charging === true,
        pluggedIn: bool("ExternalConnected") === true,
        fullyCharged: bool("FullyCharged") === true,
        cycleCount: num("CycleCount"),
        health,
        designCapacity: design,
        currentCapacity: nominal,
        // Temperature is reported in hundredths of a degree Celsius.
        temperature:
          num("Temperature") !== null
            ? Math.round(num("Temperature") / 10) / 10
            : null,
        voltage: num("Voltage"),
        // Positive while charging, negative while discharging.
        amperage: num("Amperage"),
        minutesRemaining: charging
          ? mins(num("AvgTimeToFull"))
          : mins(num("AvgTimeToEmpty")),
        failure: num("PermanentFailureStatus") ? true : false,
      });
    },
  );
}

// ---------------------------------------------------- charge control ------

// The owl-battery helper ships inside the app bundle next to the node binary.
// The bundled copy comes first so that installing the service upgrades it and
// so status comes from code that matches this server; the installed copy may
// be several versions old. In dev (`./run.sh`) there's no bundle, so fall back
// to the installed copy, then a locally built one. Not cached: removing the
// service deletes one of these while we're running.
const HELPER_CANDIDATES = [
  path.join(path.dirname(process.execPath), "owl-battery"),
  "/Library/Application Support/Owl Cleaner/owl-battery",
  "/tmp/owl-battery",
];
export function batteryHelper() {
  return (
    HELPER_CANDIDATES.find((p) => {
      try {
        fs.accessSync(p, fs.constants.X_OK);
        return true;
      } catch {
        return false;
      }
    }) || null
  );
}

// ---- native macOS charge limit (via Shortcuts) ----
//
// macOS 26.4+ owns a real charge limit inside powerd, behind the private
// entitlement com.apple.private.iokit.soc-limit — unobtainable by third
// parties. The one supported way in is the Shortcuts action Apple shipped
// alongside it. It's coarser than our SMC gate (80-100 in 5% steps) but it's
// kernel-level: it survives sleep, lid-close and the app not running, and the
// system UI reports it honestly. So we drive both and let each cover the
// other's weakness.
//
// One shortcut per level rather than one parameterised shortcut: `shortcuts
// run -i` takes a file, and the action may not accept a variable at all.
export const NATIVE_STEPS = [80, 85, 90, 95, 100];
const NATIVE_PREFIX = "Owl Charge Limit ";

export function listShortcuts(cb) {
  execFile("/usr/bin/shortcuts", ["list"], { timeout: 8000 }, (err, stdout) => {
    if (err) {
      cb([]);
      return;
    }
    cb(
      String(stdout)
        .split("\n")
        .map((s) => s.trim())
        .filter(Boolean),
    );
  });
}

export function nativeChargeSupport(cb) {
  listShortcuts((names) => {
    const available = NATIVE_STEPS.filter((p) =>
      names.includes(NATIVE_PREFIX + p),
    );
    cb({
      steps: NATIVE_STEPS,
      available,
      ready: available.length > 0,
      prefix: NATIVE_PREFIX,
    });
  });
}

export function setNativeChargeLimit(pct, cb) {
  if (!NATIVE_STEPS.includes(pct)) {
    cb(`macOS only supports ${NATIVE_STEPS.join("/")}%.`);
    return;
  }
  const name = NATIVE_PREFIX + pct;
  // NOT `shortcuts run`: from a background process that exits 0 and silently
  // does nothing — the charge-limit action needs Shortcuts.app's own context
  // and automation permissions, which a detached CLI invocation doesn't have.
  // The URL scheme hands the run to Shortcuts.app itself, which actually
  // performs it and shows the menu bar progress indicator as confirmation.
  const url = `shortcuts://run-shortcut?name=${encodeURIComponent(name)}`;
  execFile("/usr/bin/open", ["-g", url], { timeout: 20000 }, (err, _so, se) => {
    if (!err) {
      cb(null);
      return;
    }
    const msg = String(se || err.message || "").trim();
    cb(msg || `Couldn't ask Shortcuts to run "${name}".`);
  });
}

// ---- privileged requests without a password prompt ----
//
// Once the daemon is installed it already runs as root, so it can do the
// privileged work itself. The app drops a small JSON request in a directory
// the installer made admin-writable, and the daemon validates and applies it
// within ~2s. That turns "authenticate on every action" into "authenticate
// once, when installing the service".
//
// Writing the file proves nothing: it succeeds with the daemon dead. A request
// only counts once the daemon echoes its id back through battery-status.json.
// Every request falls back to the osascript prompt when that doesn't happen.
const SUPPORT_DIR = "/Library/Application Support/Owl Cleaner";

const readJson = (p) => {
  try {
    return JSON.parse(fs.readFileSync(p, "utf8"));
  } catch {
    return null;
  }
};

export function daemonRequest(
  payload,
  cb,
  {
    dir = SUPPORT_DIR,
    timeoutMs = 6000,
    pollMs = 200,
    health = chargeDaemonStatus,
  } = {},
) {
  const requestPath = path.join(dir, "request.json");
  const statusPath = path.join(dir, "battery-status.json");

  health((state) => {
    if (state !== "running") {
      cb("no-daemon");
      return;
    }
    const id = crypto.randomUUID();
    const sentAt = Date.now();
    const tmp = `${requestPath}.${id}`;
    try {
      // Renamed into place so the daemon can't read a half-written request.
      fs.writeFileSync(tmp, JSON.stringify({ ...payload, id }), {
        mode: 0o664,
      });
      fs.renameSync(tmp, requestPath);
    } catch (e) {
      fs.rmSync(tmp, { force: true });
      cb(e.code === "EACCES" || e.code === "ENOENT" ? "no-daemon" : e.message);
      return;
    }

    const acked = (st) => {
      if (!st) return false;
      if (st.lastRequestId === id) return true;
      // A daemon installed before acknowledgements existed reports no pid. For
      // those, the best evidence is our file consumed and a newer status.
      return (
        st.pid === undefined &&
        !fs.existsSync(requestPath) &&
        st.updatedAt * 1000 > sentAt
      );
    };

    const poll = () => {
      const st = readJson(statusPath);
      if (acked(st)) {
        cb(null, st);
        return;
      }
      if (Date.now() - sentAt < timeoutMs) {
        setTimeout(poll, pollMs);
        return;
      }
      // Withdraw it, so a daemon that starts later doesn't apply a stale
      // request — unless a newer request has already replaced ours.
      if (readJson(requestPath)?.id === id)
        fs.rmSync(requestPath, { force: true });
      cb("no-ack");
    };
    setTimeout(poll, pollMs);
  });
}

// Gate state + capability. Read-only, so no elevation needed.
export function chargeStatus(cb) {
  const bin = batteryHelper();
  if (!bin) {
    cb(null);
    return;
  }
  execFile(bin, ["status"], { timeout: 5000 }, (err, stdout) => {
    if (err) {
      cb(null);
      return;
    }
    try {
      cb(JSON.parse(stdout));
    } catch {
      cb(null);
    }
  });
}

// Changing the limit writes the SMC, which needs root. Same osascript
// elevation the purge action already uses — one auth dialog per change,
// rather than shipping a setuid binary.
export function setChargeLimit(pct, cb, sailBand) {
  const bin = batteryHelper();
  if (!bin) {
    cb("Charge helper not installed.");
    return;
  }
  const n = Math.round(Number(pct));
  if (!Number.isFinite(n) || n < 20 || n > 100) {
    cb("Limit must be between 20 and 100.");
    return;
  }
  const band = Math.round(Number(sailBand));
  const validBand =
    Number.isFinite(band) && band >= 1 && band <= 20 ? band : undefined;

  chargeStatus((st) => {
    if (st && st.capability === "none") {
      setUnsupportedLimit(n, cb);
      return;
    }
    // Preferred path: hand it to the already-root daemon, no prompt.
    const req = { limit: n, enabled: n < 100 };
    if (validBand !== undefined) req.hysteresis = validBand;
    daemonRequest(req, (reqErr, applied) => {
      if (reqErr) {
        setChargeLimitElevated(n, validBand, cb);
        return;
      }
      if (applied.lastError) {
        cb(`The charge service couldn't apply the limit: ${applied.lastError}`);
        return;
      }
      mirrorNativeLimit(n, { enforced: true }, cb);
    });
  });
}

const UNSUPPORTED = "Charge limiting isn't supported on this Mac.";

// No charge-gate key, so macOS's own limit is the only thing left to drive.
function setUnsupportedLimit(n, cb) {
  nativeChargeSupport(({ available }) => {
    if (!available.includes(n)) {
      cb(
        `${UNSUPPORTED} You can set macOS's own limit in System Settings > Battery.`,
      );
      return;
    }
    setNativeChargeLimit(n, (err) =>
      err
        ? cb(err)
        : cb(null, {
            native: "set",
            enforced: false,
            message: `Asked macOS to set its own limit to ${n}%.`,
          }),
    );
  });
}

// Mirror the target into the native limit when it lands on one of the steps
// macOS supports. Non-fatal: the SMC gate is the primary mechanism, and the
// shortcut may simply not be set up yet.
function mirrorNativeLimit(n, extra, cb) {
  if (!NATIVE_STEPS.includes(n)) {
    cb(null, { ...extra, native: "skipped" });
    return;
  }
  setNativeChargeLimit(n, (err) =>
    cb(null, { ...extra, native: err ? `failed: ${err}` : "set" }),
  );
}

// Fallback for when the daemon isn't installed: one authorisation prompt.
function setChargeLimitElevated(n, validBand, cb) {
  const bin = batteryHelper();
  if (!bin) {
    cb("Charge helper not installed.");
    return;
  }
  const bandArg = validBand !== undefined ? ` ${validBand}` : "";
  const inner =
    n >= 100 ? `${shq(bin)} disable` : `${shq(bin)} set-limit ${n}${bandArg}`;
  const script =
    `do shell script "${inner.replace(/"/g, '\\"')}" with administrator privileges ` +
    `with prompt "Owl Cleaner wants to set the battery charge limit to ${n}%."`;
  execFile(
    "/usr/bin/osascript",
    ["-e", script],
    { timeout: 60000 },
    (err, _so, se) => {
      if (err) {
        const msg = String(se || err.message || "").trim();
        cb(
          /User canceled|-128/.test(msg)
            ? "Cancelled — no password entered."
            : msg || "Failed to set charge limit.",
        );
        return;
      }
      // This only saved the preference. The daemon is what enforces it.
      chargeDaemonStatus((state) => {
        const enforced = n >= 100 || state === "running";
        mirrorNativeLimit(
          n,
          enforced
            ? { enforced }
            : {
                enforced,
                message: `Saved ${n}%, but the charge service isn't running, so Owl Cleaner can't enforce it yet.`,
              },
          cb,
        );
      });
    },
  );
}

// Escape hatch for a gate left shut by a killed daemon. Kept separate from
// `disable` so it stays usable even when the config says limiting is off.
export function chargeRestore(cb) {
  const bin = batteryHelper();
  if (!bin) {
    cb("Charge helper not installed.");
    return;
  }
  const script =
    `do shell script "${shq(bin).replace(/"/g, '\\"')} restore" ` +
    'with administrator privileges with prompt "Owl Cleaner wants to re-enable battery charging."';
  execFile(
    "/usr/bin/osascript",
    ["-e", script],
    { timeout: 60000 },
    (err, _so, se) => {
      if (!err) {
        cb(null);
        return;
      }
      const msg = String(se || err.message || "").trim();
      cb(
        /User canceled|-128/.test(msg)
          ? "Cancelled — no password entered."
          : msg || "Failed to re-enable charging.",
      );
    },
  );
}

// Drain toward the limit while on AC — the only way to come *down* to a limit
// set after already charging past it. The helper enforces the real rails
// (AC only, hard 20% floor, self-clearing); this just asks.
export function setForceDischarge(on, cb) {
  const bin = batteryHelper();
  if (!bin) {
    cb("Charge helper not installed.");
    return;
  }
  chargeStatus((st) => {
    if (on && st && st.capability === "none") {
      cb(UNSUPPORTED);
      return;
    }
    daemonRequest({ forceDischarge: !!on }, (reqErr, applied) => {
      if (reqErr) {
        setForceDischargeElevated(on, cb);
        return;
      }
      if (applied.lastError) {
        cb(`The charge service couldn't do that: ${applied.lastError}`);
        return;
      }
      cb(null, on ? "Discharging to the limit." : "Discharge stopped.");
    });
  });
}

function setForceDischargeElevated(on, cb) {
  const bin = batteryHelper();
  const script =
    `do shell script "${shq(bin).replace(/"/g, '\\"')} discharge ${on ? "on" : "off"}" ` +
    `with administrator privileges with prompt "Owl Cleaner wants to ${on ? "discharge the battery to the charge limit" : "stop discharging the battery"}."`;
  execFile(
    "/usr/bin/osascript",
    ["-e", script],
    { timeout: 60000 },
    (err, so, se) => {
      if (!err) {
        cb(null, String(so || "").trim());
        return;
      }
      const msg = String(se || err.message || "").trim();
      cb(
        /User canceled|-128/.test(msg)
          ? "Cancelled — no password entered."
          : msg || "Failed to change discharge mode.",
      );
    },
  );
}

// "running" | "failing" | "stopped" | "not installed" | "missing" | "unknown".
// The helper's second output line carries the pid and last exit code.
export function chargeDaemonStatus(cb) {
  const bin = batteryHelper();
  if (!bin) {
    cb("missing");
    return;
  }
  execFile(bin, ["daemon-status"], { timeout: 5000 }, (err, stdout) => {
    cb(err ? "unknown" : String(stdout).split("\n")[0].trim());
  });
}

// Installing a LaunchDaemon needs root. One auth prompt, then the daemon
// keeps enforcing the limit whether or not the app is running.
export function chargeDaemonInstall(install, cb) {
  const bin = batteryHelper();
  if (!bin) {
    cb("Charge helper not installed.");
    return;
  }
  // Checked here as well as in the helper so nobody types a password just to
  // be told no.
  if (install) {
    chargeStatus((st) => {
      if (st && st.capability === "none") cb(UNSUPPORTED);
      else runDaemonInstall(bin, "install", cb);
    });
    return;
  }
  runDaemonInstall(bin, "uninstall", cb);
}

function runDaemonInstall(bin, verb, cb) {
  const install = verb === "install";
  const prompt = install
    ? "Owl Cleaner wants to install the battery charge-limit service."
    : "Owl Cleaner wants to remove the battery charge-limit service.";
  const script =
    `do shell script "${shq(bin).replace(/"/g, '\\"')} ${verb}" ` +
    `with administrator privileges with prompt "${prompt}"`;
  execFile(
    "/usr/bin/osascript",
    ["-e", script],
    { timeout: 120000 },
    (err, _so, se) => {
      if (!err) {
        cb(null);
        return;
      }
      const msg = String(se || err.message || "").trim();
      cb(
        /User canceled|-128/.test(msg)
          ? "Cancelled — no password entered."
          : msg || `Failed to ${verb} service.`,
      );
    },
  );
}

// Byte counters for the busiest non-loopback interface, via `netstat -ib`.
// The server diffs successive polls itself to get a throughput rate.
export function netCounters(cb) {
  execFile("/usr/sbin/netstat", ["-ib"], { timeout: 5000 }, (err, stdout) => {
    if (err) {
      cb(null);
      return;
    }
    const lines = String(stdout || "")
      .trim()
      .split("\n")
      .slice(1);
    let best = null;
    for (const line of lines) {
      const cols = line.trim().split(/\s+/);
      if (cols.length < 10) continue;
      const name = cols[0];
      if (
        name === "lo0" ||
        name.startsWith("utun") ||
        name.startsWith("awdl") ||
        name.startsWith("llw")
      )
        continue;
      const ibytes = Number(cols[6]);
      const obytes = Number(cols[9]);
      if (!Number.isFinite(ibytes) || !Number.isFinite(obytes)) continue;
      if (!best || ibytes + obytes > best.ibytes + best.obytes)
        best = { name, ibytes, obytes };
    }
    cb(best);
  });
}
