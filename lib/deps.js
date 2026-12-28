// Known vulnerabilities in project dependencies.
//
// Reads lockfiles locally, then asks OSV.dev about name + version pairs. That
// second step leaves the machine, so server.js only calls it after the user
// turned it on. Project names and paths are never sent, and packages that a
// lockfile says came from somewhere other than the public registry are skipped
// so private package names stay private.

import fs from "node:fs";
import path from "node:path";
import { HOME } from "./categories.js";
import { mapLimit } from "./exec.js";

const API = "https://api.osv.dev/v1";
const SKIP_DIRS = new Set([
  "node_modules", "Library", "Applications", "Movies", "Music", "Pictures", "Public",
  "vendor", "Pods", "build", "dist", "target", "venv", "__pycache__", "site-packages",
]);
const MAX_LOCKFILES = 300;
const MAX_LOCK_BYTES = 30 * 1024 * 1024;

const unquote = (s) => s.replace(/^["']|["']$/g, "");
const PUBLIC_NPM = /^https?:\/\/registry\.(npmjs\.org|yarnpkg\.com)\//;

function npmLock(text) {
  const j = JSON.parse(text);
  const out = [];
  const take = (name, v) => {
    if (!v || !v.version || v.link) return;
    if (v.resolved && !PUBLIC_NPM.test(v.resolved)) return;
    out.push([v.name || name, v.version]);
  };
  if (j.packages) {
    for (const [key, v] of Object.entries(j.packages)) {
      const at = key.lastIndexOf("node_modules/");
      if (at >= 0) take(key.slice(at + 13), v);
    }
  } else {
    const walk = (deps) => {
      for (const [name, v] of Object.entries(deps || {})) {
        take(name, v);
        walk(v.dependencies);
      }
    };
    walk(j.dependencies);
  }
  return out;
}

function yarnLock(text) {
  const out = [];
  for (const block of text.split(/\n(?=\S)/)) {
    const head = block.split("\n", 1)[0];
    if (!head || head.startsWith("#") || head.startsWith("__metadata")) continue;
    const version = (block.match(/^ {2}"?version"?:?\s+"?([^"\s]+)"?/m) || [])[1];
    if (!version) continue;
    const resolution = (block.match(/^ {2}resolution:\s+"([^"]+)"/m) || [])[1];
    if (resolution) {
      const m = resolution.match(/^(@?[^@]+)@npm:([^:]+)$/); // berry, registry only
      if (m) out.push([m[1], version]);
      continue;
    }
    const resolved = (block.match(/^ {2}resolved\s+"([^"]+)"/m) || [])[1];
    if (!resolved || !PUBLIC_NPM.test(resolved)) continue;
    // Aliases ("a@npm:b@1") install b, so take the name from the URL.
    const m = resolved.match(/^https?:\/\/[^/]+\/((?:@[^/]+\/|@[^/]+%2f)?[^/]+)\/-\//i);
    if (m) out.push([decodeURIComponent(m[1]), version]);
  }
  return out;
}

function pnpmLock(text) {
  const out = [];
  const body = text.split(/^packages:\s*$/m)[1];
  if (!body) return out;
  for (const line of body.split(/\n(?=\S)/)[0].split("\n")) {
    const m = line.match(/^ {2}(\S.*):\s*$/);
    if (!m) continue;
    const key = unquote(m[1]).replace(/^\//, "").replace(/\(.*$/, "");
    const p = key.match(/^(@[^/]+\/[^@/]+|[^@/]+)[@/](\d[^_/]*)/);
    if (p) out.push([p[1], p[2]]);
  }
  return out;
}

function tomlPackages(text, publicSource) {
  const out = [];
  for (const block of text.split(/^\[\[package\]\]\s*$/m).slice(1)) {
    const name = (block.match(/^name = "([^"]+)"/m) || [])[1];
    const version = (block.match(/^version = "([^"]+)"/m) || [])[1];
    if (name && version && publicSource(block)) out.push([name, version]);
  }
  return out;
}

const PARSERS = {
  "package-lock.json": ["npm", npmLock],
  "yarn.lock": ["npm", yarnLock],
  "pnpm-lock.yaml": ["npm", pnpmLock],
  "requirements.txt": ["PyPI", (t) =>
    /^\s*(--(extra-)?index-url|-i)\b/m.test(t)
      ? []
      : [...t.matchAll(/^\s*([A-Za-z0-9][\w.-]*)(?:\[[^\]]*\])?\s*==\s*([\w.!+-]+)/gm)].map((m) => [m[1], m[2]])],
  "poetry.lock": ["PyPI", (t) => tomlPackages(t, (b) => !/^\[package\.source\]/m.test(b))],
  "uv.lock": ["PyPI", (t) => tomlPackages(t, (b) => /source = \{ registry = "https:\/\/pypi\.org/.test(b))],
  "Cargo.lock": ["crates.io", (t) => tomlPackages(t, (b) => /source = "[^"]*(github\.com\/rust-lang\/crates\.io-index|index\.crates\.io)/.test(b))],
  "Gemfile.lock": ["RubyGems", (t) => {
    const gem = t.split(/^GEM$/m)[1];
    if (!gem) return [];
    const section = gem.split(/\n(?=\S)/)[0];
    const remotes = [...section.matchAll(/remote:\s*(\S+)/g)].map((m) => m[1]);
    if (remotes.some((r) => !/^https:\/\/rubygems\.org\/?$/.test(r))) return [];
    return [...section.matchAll(/^ {4}([\w.-]+) \(([\w.]+)[^)]*\)$/gm)].map((m) => [m[1], m[2]]);
  }],
  "composer.lock": ["Packagist", (t) => {
    const j = JSON.parse(t);
    return [...(j.packages || []), ...(j["packages-dev"] || [])]
      .filter((p) => /packagist\.org/.test(p["notification-url"] || ""))
      .map((p) => [p.name, String(p.version).replace(/^v/, "")]);
  }],
  "pubspec.lock": ["Pub", (t) => {
    const out = [];
    for (const b of t.split(/\n(?= {2}[\w]+:\s*$)/m)) {
      const name = (b.match(/^ {2}(\w+):\s*$/m) || [])[1];
      const version = (b.match(/^ {4}version:\s*"([^"]+)"/m) || [])[1];
      if (name && version && /source: hosted/.test(b) && /url: "?https:\/\/pub\.(dev|dartlang\.org)/.test(b))
        out.push([name, version]);
    }
    return out;
  }],
};

export function parseLockfile(name, text) {
  const p = PARSERS[name];
  if (!p) return [];
  const seen = new Set();
  const out = [];
  for (const [pkg, version] of p[1](text)) {
    const key = `${p[0]}|${pkg}|${version}`;
    if (seen.has(key)) continue;
    seen.add(key);
    out.push({ ecosystem: p[0], name: pkg, version, key });
  }
  return out;
}

export async function findLockfiles(root = HOME, maxDepth = 6) {
  const found = [];
  let level = [root];
  for (let depth = 0; depth <= maxDepth && level.length; depth++) {
    const next = [];
    await mapLimit(level, 32, async (dir) => {
      let ents;
      try {
        ents = await fs.promises.readdir(dir, { withFileTypes: true });
      } catch {
        return;
      }
      for (const e of ents) {
        const p = path.join(dir, e.name);
        if (e.isFile() && PARSERS[e.name]) found.push(p);
        else if (e.isDirectory() && !e.name.startsWith(".") && !SKIP_DIRS.has(e.name)) next.push(p);
      }
    });
    level = next;
  }
  return { files: found.sort().slice(0, MAX_LOCKFILES), skipped: Math.max(0, found.length - MAX_LOCKFILES) };
}

/** -1, 0, 1. Good enough to pick the nearest fixed version. */
export function compareVersions(a, b) {
  const parts = (v) => String(v).replace(/^v/, "").split(/[+]/)[0].split(/[.-]/);
  const x = parts(a), y = parts(b);
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const l = x[i], r = y[i];
    if (l === r) continue;
    // 1.0.0 is newer than 1.0.0-beta, but older than 1.0.0.1.
    if (l === undefined) return /^\d+$/.test(r) ? -1 : 1;
    if (r === undefined) return /^\d+$/.test(l) ? 1 : -1;
    const nl = /^\d+$/.test(l), nr = /^\d+$/.test(r);
    if (nl && nr) return Number(l) < Number(r) ? -1 : 1;
    if (nl !== nr) return nl ? 1 : -1;
    return l < r ? -1 : 1;
  }
  return 0;
}

export function describeVuln(v, pkg) {
  const malicious = v.id.startsWith("MAL-");
  const raw = String((v.database_specific && v.database_specific.severity) || "").toUpperCase();
  const severity = malicious
    ? "critical"
    : { CRITICAL: "critical", HIGH: "high", MODERATE: "medium", MEDIUM: "medium", LOW: "low" }[raw] || "unknown";
  const fixed = (v.affected || [])
    .filter((a) => a.package && a.package.ecosystem === pkg.ecosystem && a.package.name.toLowerCase() === pkg.name.toLowerCase())
    .flatMap((a) => (a.ranges || []).filter((r) => r.type !== "GIT").flatMap((r) => r.events || []))
    .map((e) => e.fixed)
    .filter((f) => f && compareVersions(f, pkg.version) > 0)
    .sort(compareVersions);
  return {
    id: (v.aliases || []).find((a) => a.startsWith("CVE-")) || v.id,
    url: `https://osv.dev/vulnerability/${encodeURIComponent(v.id)}`,
    severity,
    summary: malicious ? "Known malicious package. Remove it." : v.summary || "No summary available.",
    fixed: fixed[0] || null,
  };
}

async function request(url, body) {
  const res = await fetch(url, {
    method: body ? "POST" : "GET",
    headers: body ? { "content-type": "application/json" } : {},
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(30000),
  });
  if (!res.ok) throw new Error(`OSV.dev answered with an error (${res.status}). Try again later.`);
  return res.json();
}

/** package key -> set of advisory ids */
async function lookup(packages, req) {
  const hits = new Map();
  const batches = [];
  for (let i = 0; i < packages.length; i += 500) batches.push(packages.slice(i, i + 500));
  await mapLimit(batches, 3, async (batch) => {
    let pending = batch.map((p) => ({ p, token: null }));
    for (let page = 0; pending.length; page++) {
      if (page === 20) throw new Error("OSV.dev returned too many pages. Try again later.");
      const { results = [] } = await req(`${API}/querybatch`, {
        queries: pending.map(({ p, token }) => ({
          package: { ecosystem: p.ecosystem, name: p.name },
          version: p.version,
          ...(token ? { page_token: token } : {}),
        })),
      });
      if (results.length !== pending.length) throw new Error("OSV.dev sent an incomplete answer. Try again later.");
      const again = [];
      results.forEach((r, i) => {
        const { p } = pending[i];
        for (const v of (r && r.vulns) || []) {
          if (!hits.has(p.key)) hits.set(p.key, new Set());
          hits.get(p.key).add(v.id);
        }
        if (r && r.next_page_token) again.push({ p, token: r.next_page_token });
      });
      pending = again;
    }
  });
  return hits;
}

const RANK = { critical: 0, high: 1, medium: 2, unknown: 3, low: 4 };

export async function checkDependencies({ root = HOME, req = request } = {}) {
  const { files, skipped } = await findLockfiles(root);
  const packages = new Map(); // key -> { ...pkg, projects:Set }
  let unreadable = 0;
  for (const f of files) {
    try {
      if (fs.statSync(f).size > MAX_LOCK_BYTES) throw new Error("too large");
      const dir = path.dirname(f);
      const project = dir.startsWith(HOME) ? "~" + dir.slice(HOME.length) : dir;
      for (const p of parseLockfile(path.basename(f), fs.readFileSync(f, "utf8"))) {
        if (!packages.has(p.key)) packages.set(p.key, { ...p, projects: new Set() });
        packages.get(p.key).projects.add(project);
      }
    } catch {
      unreadable++;
    }
  }
  const hits = await lookup([...packages.values()], req);
  const ids = [...new Set([...hits.values()].flatMap((s) => [...s]))];
  const details = new Map();
  let missing = 0;
  await mapLimit(ids, 10, async (id) => {
    try {
      details.set(id, await req(`${API}/vulns/${encodeURIComponent(id)}`));
    } catch {
      missing++;
    }
  });

  const findings = [];
  for (const [key, set] of hits) {
    const p = packages.get(key);
    const byId = new Map();
    for (const id of set) {
      const v = details.get(id);
      if (v && v.withdrawn) continue;
      const d = describeVuln(v || { id }, p);
      // The same CVE often has a GHSA and a PYSEC entry. Keep the clearer one.
      const old = byId.get(d.id);
      if (!old || RANK[d.severity] < RANK[old.severity]) byId.set(d.id, d);
    }
    const vulns = [...byId.values()].sort((a, b) => RANK[a.severity] - RANK[b.severity]);
    if (!vulns.length) continue;
    const fixes = vulns.map((v) => v.fixed);
    findings.push({
      name: p.name,
      version: p.version,
      ecosystem: p.ecosystem,
      severity: vulns[0].severity,
      summary: vulns[0].summary,
      url: vulns[0].url,
      count: vulns.length,
      // Only claim an upgrade fixes everything when every advisory has one.
      fixed: fixes.every(Boolean) ? fixes.sort(compareVersions).at(-1) : null,
      projects: [...p.projects].sort(),
    });
  }
  findings.sort((a, b) => RANK[a.severity] - RANK[b.severity] || a.name.localeCompare(b.name));
  return {
    at: Date.now(),
    lockfiles: files.length,
    packages: packages.size,
    skipped,
    unreadable,
    missingDetails: missing,
    findings,
  };
}
