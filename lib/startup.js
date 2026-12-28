// Startup items: everything that launches itself on this Mac, with the reasons
// an entry deserves a look. Read-only. These are signals, not a malware
// verdict, and the wording has to stay that way.

import fs from "node:fs";
import path from "node:path";
import { HOME } from "./categories.js";
import { run, mapLimit } from "./exec.js";

const INTERPRETERS = new Set([
  "sh", "bash", "zsh", "dash", "ksh", "env", "python", "python3", "perl", "ruby", "osascript", "node",
]);
const SYSTEM_PREFIXES = ["/System/", "/usr/bin/", "/usr/sbin/", "/usr/libexec/", "/bin/", "/sbin/"];
const DOWNLOADS_CODE = /\b(curl|wget|nc|ncat)\b|base64\s+(-d|-D|--decode)|\beval\b|\/dev\/tcp\//;

export function startupDirs(home = HOME) {
  return [
    { dir: path.join(home, "Library/LaunchAgents"), scope: "user" },
    { dir: "/Library/LaunchAgents", scope: "all-users" },
    { dir: "/Library/LaunchDaemons", scope: "system" },
  ];
}

/** Pulls the interesting facts out of a launchd plist. */
export function describeJob(plist) {
  const args = Array.isArray(plist.ProgramArguments) ? plist.ProgramArguments.map(String) : [];
  const program = String(plist.Program || args[0] || "");
  const rest = args.slice(1);
  const interpreted = INTERPRETERS.has(path.basename(program));
  const inlineAt = interpreted ? rest.findIndex((a) => /^-[a-z]*[ce]$/.test(a)) : -1;
  const inline = inlineAt >= 0 ? rest.slice(inlineAt + 1).join(" ") : "";
  const script =
    interpreted && !inline ? rest.find((a) => a.startsWith("/")) || "" : "";
  return {
    label: String(plist.Label || ""),
    program,
    script,
    inline,
    target: script || program,
    injects: !!(plist.EnvironmentVariables && plist.EnvironmentVariables.DYLD_INSERT_LIBRARIES),
    asRoot: !plist.UserName || plist.UserName === "root",
  };
}

/** Reads `codesign -dvv` output. */
export function parseSignature(text) {
  if (/not signed at all/.test(text)) return { state: "unsigned", by: null };
  const authority = (text.match(/^Authority=(.+)$/m) || [])[1] || null;
  if (authority) {
    const by = authority.replace(/^[^:]+:\s*/, "").replace(/\s*\([A-Z0-9]{10}\)$/, "");
    // Anyone can make a certificate with any name on it. Only a chain that
    // ends at Apple's root says who the developer is.
    if (!/^Authority=Apple Root CA$/m.test(text)) return { state: "untrusted", by: null, claims: by };
    const apple = /^((macOS )?Software Signing|Apple Mac OS Application Signing)$/.test(authority);
    return { state: apple ? "apple" : "signed", by: apple ? "Apple" : by };
  }
  if (/Signature=adhoc/.test(text)) return { state: "adhoc", by: null };
  return { state: "unknown", by: null };
}

/**
 * Pure: facts in, reasons out. `facts` = { scope, disabled, job, exists,
 * signature, writableByUser }.
 */
export function assess({ scope, job, exists, signature, writableByUser }) {
  const reasons = [];
  const add = (level, text) => reasons.push({ level, text });
  const sig = (signature && signature.state) || "unknown";
  const systemPath = SYSTEM_PREFIXES.some((p) => job.program.startsWith(p));

  if (job.injects) add("bad", "Loads extra code into other programs.");
  if (job.inline && DOWNLOADS_CODE.test(job.inline))
    add("bad", "Runs a command that downloads or decodes code.");
  if (job.label.startsWith("com.apple.") && sig !== "apple" && !(systemPath && !job.script && !job.inline))
    add("bad", "Uses an Apple name but isn't signed by Apple.");
  if (/^(\/private)?\/(tmp|var\/tmp)\/|^\/Users\/Shared\//.test(job.target))
    add("bad", "Starts from a temporary or shared folder.");
  if (scope === "system" && job.asRoot && writableByUser)
    add("warn", "Runs with full system access, but can be changed without an admin password.");
  if (job.target.startsWith("/") && !exists)
    add("warn", "The program it starts no longer exists, so it is probably a leftover.");
  else if (!job.script && !job.inline && !systemPath) {
    if (sig === "unsigned") add("warn", "The program isn't signed, so its author can't be checked.");
    else if (sig === "untrusted")
      add("warn", `Signed with a certificate Apple doesn't recognize${signature.claims ? ` ("${signature.claims}")` : ""}, so its author can't be checked.`);
    else if (sig === "adhoc") add("info", "Signed without a developer identity. Common for Homebrew tools.");
  }
  if (job.script || job.inline) add("info", "Runs a script.");

  const level = reasons.some((r) => r.level === "bad")
    ? "bad"
    : reasons.some((r) => r.level === "warn")
      ? "warn"
      : "ok";
  return { level, reasons: reasons.map((r) => r.text) };
}

async function readPlist(file) {
  const r = await run("/usr/bin/plutil", ["-convert", "json", "-o", "-", file]);
  if (r.ok) {
    try {
      return JSON.parse(r.out);
    } catch {}
  }
  // JSON can't express dates or data. Take just the keys that matter.
  const get = async (key, fmt) => {
    const x = await run("/usr/bin/plutil", ["-extract", key, fmt, "-o", "-", file]);
    return x.ok ? x.out.trim() : null;
  };
  const [Label, Program, args, UserName] = await Promise.all([
    get("Label", "raw"), get("Program", "raw"), get("ProgramArguments", "json"), get("UserName", "raw"),
  ]);
  if (!Label && !Program && !args) return null;
  let ProgramArguments = [];
  try {
    ProgramArguments = JSON.parse(args || "[]");
  } catch {}
  return { Label, Program, ProgramArguments, UserName };
}

function looseFile(p) {
  try {
    const st = fs.statSync(p);
    return st.uid !== 0 || (st.mode & 0o002) !== 0;
  } catch {
    return false;
  }
}

export async function scanStartup({ dirs = startupDirs(), cron = true } = {}) {
  const files = [];
  const unreadable = [];
  for (const { dir, scope } of dirs) {
    try {
      for (const n of fs.readdirSync(dir))
        if (/\.plist(\.disabled)?$/.test(n)) files.push({ file: path.join(dir, n), scope });
    } catch (e) {
      if (e.code !== "ENOENT") unreadable.push(dir);
    }
  }
  const items = await mapLimit(files, 8, async ({ file, scope }) => {
    const name = path.basename(file);
    const disabled = name.endsWith(".disabled");
    const base = { file, name, scope, disabled, label: name.replace(/\.plist(\.disabled)?$/, "") };
    const plist = await readPlist(file);
    if (!plist)
      return { ...base, program: "", signedBy: null, level: "warn", reasons: ["Its settings file couldn't be read."] };
    const job = describeJob(plist);
    const exists = job.target.startsWith("/") ? fs.existsSync(job.target) : true;
    let signature = null;
    if (exists && job.program.startsWith("/") && !job.script && !job.inline) {
      const c = await run("/usr/bin/codesign", ["-dvv", job.program]);
      signature = parseSignature(c.err + c.out);
    }
    const verdict = assess({
      scope, job, exists, signature,
      writableByUser: scope === "system" && (looseFile(file) || (exists && looseFile(job.target))),
    });
    return {
      ...base,
      label: job.label || base.label,
      program: job.inline ? job.inline.slice(0, 200) : job.target,
      signedBy: signature && signature.by,
      ...verdict,
    };
  });

  if (cron) {
    const c = await run("/usr/bin/crontab", ["-l"], { timeout: 5000 });
    for (const line of c.ok ? c.out.split("\n") : []) {
      const t = line.trim();
      if (!t || t.startsWith("#") || /^\w+\s*=/.test(t)) continue;
      const cmd = t.startsWith("@") ? t.replace(/^\S+\s+/, "") : t.split(/\s+/).slice(5).join(" ");
      const bad = DOWNLOADS_CODE.test(cmd);
      items.push({
        file: null, name: "crontab", scope: "cron", disabled: false, label: "Scheduled command",
        program: cmd.slice(0, 200), signedBy: null, level: bad ? "warn" : "ok",
        reasons: [bad ? "Runs a command that downloads or decodes code." : "Runs on a schedule."],
      });
    }
  }
  const rank = { bad: 0, warn: 1, ok: 2 };
  items.sort((a, b) => a.disabled - b.disabled || rank[a.level] - rank[b.level] || a.label.localeCompare(b.label));
  return { items, unreadable };
}
