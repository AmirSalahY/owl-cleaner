// Security check: Mac settings and installed apps. Read-only and offline. The
// app reports and links to the right settings pane; it never changes a
// protection itself.

import fs from "node:fs";
import path from "node:path";
import { run, mapLimit } from "./exec.js";
import { machoCpus, CPU_X86_64, CPU_ARM64 } from "./thin.js";
import { parseSignature } from "./startup.js";

const PRIVACY = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension";

/** Raw probe output in, checklist out. Unrecognised output is "unknown". */
export function posture(raw) {
  const check = (id, title, on, off, text, { bad = "warn", okText, fix, url } = {}) => {
    const status = on.test(text) ? "ok" : off.test(text) ? bad : "unknown";
    return {
      id, title, status,
      detail: status === "ok" ? okText : status === "unknown" ? "Couldn't be checked." : fix,
      url: status === "ok" ? null : url || null,
    };
  };
  const out = [
    check("sip", "System Integrity Protection", /status: enabled\b(?!.*custom)/i, /disabled|custom/i, raw.sip, {
      bad: "bad",
      okText: "macOS system files are protected.",
      fix: "Off, so any app with admin rights can change macOS. To turn it on, start in Recovery, open Terminal and run: csrutil enable",
    }),
    check("filevault", "FileVault", /FileVault is On/i, /FileVault is Off/i, raw.filevault, {
      bad: "bad",
      okText: "Your disk is encrypted.",
      fix: "Off, so anyone with this Mac could read your files.",
      url: PRIVACY + "?FileVault",
    }),
    check("gatekeeper", "Gatekeeper", /assessments enabled/i, /assessments disabled/i, raw.gatekeeper, {
      bad: "bad",
      okText: "Downloaded apps are checked before they open.",
      fix: "Off, so downloaded apps open without being checked.",
      url: PRIVACY,
    }),
    check("firewall", "Firewall", /enabled|State = [12]/i, /disabled|State = 0/i, raw.firewall, {
      okText: "Incoming connections are filtered.",
      fix: "Off. It matters most on public Wi-Fi.",
      url: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall",
    }),
  ];
  const n = raw.updates;
  out.push({
    id: "updates",
    title: "macOS updates",
    status: n === null ? "unknown" : n.length ? "warn" : "ok",
    detail:
      n === null
        ? "Couldn't be checked."
        : n.length
          ? `Waiting to install: ${n.join(", ")}`
          : "No updates waiting, as of the last time macOS checked.",
    url: n && n.length ? "x-apple.systempreferences:com.apple.Software-Update-Settings.extension" : null,
  });
  return out;
}

async function pendingUpdates() {
  // What macOS already knows. `softwareupdate -l` would go to the network.
  const file = "/Library/Preferences/com.apple.SoftwareUpdate.plist";
  if (!fs.existsSync(file)) return null;
  const r = await run("/usr/bin/plutil", ["-extract", "RecommendedUpdates", "json", "-o", "-", file]);
  if (!r.ok) return [];
  try {
    return JSON.parse(r.out).map((u) =>
      [u["Display Name"] || u.Identifier || "Update", u["Display Version"]].filter(Boolean).join(" "),
    );
  } catch {
    return null;
  }
}

export async function checkMac() {
  const text = async (...a) => {
    const r = await run(...a);
    return r.out + r.err;
  };
  const [sip, filevault, gatekeeper, firewall, updates] = await Promise.all([
    text("/usr/bin/csrutil", ["status"]),
    text("/usr/bin/fdesetup", ["status"]),
    text("/usr/sbin/spctl", ["--status"]),
    text("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"]),
    pendingUpdates(),
  ]);
  return posture({ sip, filevault, gatekeeper, firewall, updates });
}

/** Pure: what is worth saying about one app. */
export function assessApp({ signature, valid, cpus }) {
  const reasons = [];
  let level = "ok";
  if (signature.state === "unsigned") {
    level = "warn";
    reasons.push("Not signed, so its author can't be checked.");
  } else if (!valid) {
    level = "warn";
    reasons.push("Its files changed after it was signed. Reinstall it from the developer.");
  } else if (signature.state === "untrusted") {
    level = "warn";
    reasons.push("Signed with a certificate Apple doesn't recognize, so its author can't be checked.");
  } else if (signature.state === "adhoc") {
    level = "warn";
    reasons.push("Signed without a developer identity, so its author can't be checked.");
  }
  if (cpus.includes(CPU_X86_64) && !cpus.includes(CPU_ARM64)) {
    if (level === "ok") level = "info";
    reasons.push("Built only for Intel Macs. It needs Rosetta, which Apple is phasing out.");
  }
  return { level, reasons };
}

async function brewOutdated() {
  const brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].find((p) => fs.existsSync(p));
  if (!brew) return { available: false, items: [] };
  const r = await run(brew, ["outdated", "--json=v2"], {
    timeout: 45000,
    env: { ...process.env, HOMEBREW_NO_AUTO_UPDATE: "1", HOMEBREW_NO_ANALYTICS: "1" },
  });
  try {
    const j = JSON.parse(r.out);
    const map = (l) =>
      (l || []).map((x) => ({
        name: x.name,
        installed: [].concat(x.installed_versions || []).join(", "),
        latest: x.current_version,
      }));
    return { available: true, items: [...map(j.casks), ...map(j.formulae)] };
  } catch {
    return { available: false, items: [] };
  }
}

export async function checkApps(apps) {
  const [checked, brew] = await Promise.all([
    mapLimit(apps, 6, async (app) => {
      const exe = app.executable
        ? path.join(app.path, "Contents/MacOS", path.basename(app.executable))
        : null;
      const [info, verify] = await Promise.all([
        run("/usr/bin/codesign", ["-dvv", app.path]),
        // Not --deep: this is a quick look at every app, not an audit of one.
        run("/usr/bin/codesign", ["--verify", app.path], { timeout: 60000 }),
      ]);
      const signature = parseSignature(info.err + info.out);
      return {
        name: app.name,
        path: app.path,
        version: app.version,
        signedBy: signature.by,
        ...assessApp({ signature, valid: verify.ok, cpus: exe ? machoCpus(exe) : [] }),
      };
    }),
    brewOutdated(),
  ]);
  return {
    total: checked.length,
    flagged: checked.filter((a) => a.level !== "ok").sort((a, b) => (a.level === "warn" ? 0 : 1) - (b.level === "warn" ? 0 : 1) || a.name.localeCompare(b.name)),
    outdated: brew.items,
    brewAvailable: brew.available,
  };
}

export function countIssues({ mac = [], apps, startup }) {
  return (
    mac.filter((c) => c.status === "bad" || c.status === "warn").length +
    (startup ? startup.items.filter((i) => !i.disabled && i.level !== "ok").length : 0) +
    (apps ? apps.flagged.filter((a) => a.level === "warn").length : 0)
  );
}
