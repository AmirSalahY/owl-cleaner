"use strict";

const TOKEN = document.querySelector('meta[name="token"]').content;

// This runs inside a WKWebView with no console anyone will ever look at, so an
// uncaught error just makes the UI quietly stop responding. Surface it instead.
window.addEventListener("error", (e) => {
  try {
    toast("UI error: " + (e.message || "unknown"), true);
  } catch {}
});
window.addEventListener("unhandledrejection", (e) => {
  const m = (e.reason && e.reason.message) || String(e.reason || "");
  try {
    toast("Request failed: " + m, true);
  } catch {}
});

// ------------------------------------------------------------- state ------

// Tool panes are peers of the cleaner now, each with its own route, instead of
// living behind one "Tools" button with a second tab bar inside it.
const TOOL_VIEWS = [
  "memory",
  "uninstall",
  "perf",
  "status",
  "battery",
  "history",
  "settings",
];

function viewFromHash() {
  const h = location.hash.replace(/^#/, "");
  if (TOOL_VIEWS.includes(h)) return { name: "tool", tab: h };
  const m = location.hash.match(/^#g\/(.+)$/);
  return m
    ? { name: "group", id: decodeURIComponent(m[1]) }
    : { name: "overview" };
}

// group id -> icon symbol. Emoji can't inherit currentColor or align optically;
// these recolour with the theme and with each category's accent.
const GROUP_ICONS = {
  trash: "i-trash",
  large: "i-whale",
  duplicates: "i-copy",
  personal: "i-home",
  universal: "i-dna",
  orphans: "i-ghost",
  updater: "i-box",
  xcode: "i-hammer",
  android: "i-bot",
  flutter: "i-feather",
  node: "i-hex",
  python: "i-code",
  langs: "i-cog",
  games: "i-game",
  docker: "i-ship",
  ide: "i-laptop",
  browsers: "i-globe",
  apps: "i-msg",
  ai: "i-brain",
};
const icon = (id, cls) =>
  `<svg class="i ${cls || ""}"><use href="#${GROUP_ICONS[id] || "i-folder"}"/></svg>`;

const state = {
  view: viewFromHash(),
  groups: [],
  items: new Map(), // id -> item
  selection: new Set(),
  scan: { status: "idle", tasksDone: 0, tasksTotal: 0 },
  disk: null,
  reclaimed: 0,
  commands: [],
  filters: {
    q: "",
    safety: null, // null | 'safe' | 'caution' | 'risky'
    minBytes: 10 * 1024 * 1024,
  },
  mode: localStorage.getItem("cleaner-mode") || "rm",
  fdaDismissed: sessionStorage.getItem("cleaner-fda-dismissed") === "1",
  fdaJustGranted: 0,
  sort: "size",
  scanEndedAt: null,
  lastScanSession: null,
};

let dirty = false;
const markDirty = () => {
  dirty = true;
};

// categorical palette, fixed slot per group id (color follows entity)
const SLOT_COLORS = [
  "var(--c1)",
  "var(--c2)",
  "var(--c3)",
  "var(--c4)",
  "var(--c5)",
  "var(--c6)",
  "var(--c7)",
  "var(--c8)",
];
const groupColor = new Map();

// ------------------------------------------------------------- utils ------

const $ = (sel) => document.querySelector(sel);

function fmtBytes(n) {
  if (n == null) return "—";
  if (n < 1024) return n + " B";
  const units = ["KB", "MB", "GB", "TB"];
  let v = n / 1024,
    i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return (
    (v >= 100 ? v.toFixed(0) : v >= 10 ? v.toFixed(1) : v.toFixed(2)) +
    " " +
    units[i]
  );
}

// Always whole numbers — used for live rates (e.g. network throughput) where
// a decimal reads as false precision on a number that jitters every second.
function fmtRate(n) {
  if (n == null) return "—";
  if (n < 1024) return Math.round(n) + " B";
  const units = ["KB", "MB", "GB", "TB"];
  let v = n / 1024,
    i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return Math.round(v) + " " + units[i];
}

function fmtCount(n) {
  return n.toLocaleString("en-US");
}

function fmtAge(mtime) {
  const days = (Date.now() - mtime) / 86400000;
  if (days < 1) return "today";
  if (days < 30) return Math.round(days) + " d old";
  if (days < 365) return Math.round(days / 30) + " mo old";
  return (days / 365).toFixed(1) + " y old";
}

function sortItems(arr) {
  const s = state.sort;
  return arr.sort((a, b) =>
    s === "name"
      ? a.name.localeCompare(b.name)
      : s === "files"
        ? (b.files || 0) - (a.files || 0)
        : s === "age"
          ? (a.mtime || Infinity) - (b.mtime || Infinity)
          : b.bytes - a.bytes,
  );
}

async function post(pathname, body) {
  const res = await fetch(pathname, {
    method: "POST",
    headers: { "content-type": "application/json", "x-token": TOKEN },
    body: JSON.stringify(body || {}),
  });
  if (!res.ok)
    throw new Error(
      (await res.json().catch(() => ({}))).error || res.statusText,
    );
  return res.json();
}

// "Space freed this session" is the one number worth counting up: it only moves
// when a cleanup lands, which is the rare, earned moment. Every other figure in
// the UI is data the user is actively reading, so it updates instantly.
const REDUCED = matchMedia("(prefers-reduced-motion: reduce)");

// Counts a byte figure up to its target. Re-aims from the value currently on
// screen when interrupted, so a moving number never jumps.
const tickers = new WeakMap();
function tickBytes(el, target, dur = 700) {
  if (!el) return;
  const st = tickers.get(el) || { shown: 0, target: null, raf: null };
  tickers.set(el, st);
  if (target === st.target) return; // already heading there
  st.target = target;
  if (REDUCED.matches || st.shown === target) {
    st.shown = target;
    el.textContent = fmtBytes(target);
    return;
  }
  cancelAnimationFrame(st.raf);
  const from = st.shown,
    start = performance.now();
  const step = (now) => {
    const t = Math.min((now - start) / dur, 1);
    const eased = 1 - Math.pow(1 - t, 3); // ease-out: fast first, settles slow
    st.shown = from + (target - from) * eased;
    // round: fmtBytes prints raw bytes under 1KB, and "512.37 B" looks broken
    el.textContent = fmtBytes(t === 1 ? target : Math.round(st.shown));
    if (t < 1) st.raf = requestAnimationFrame(step);
    else st.shown = target;
  };
  st.raf = requestAnimationFrame(step);
}

// "Space freed this session" only moves when a cleanup lands — the rare, earned
// moment. Every other figure is data being actively read, so it updates plainly.
function renderReclaimed() {
  tickBytes($("#reclaimed"), state.reclaimed, 700);
}

// Shared loading placeholder — same spinner used for scan progress elsewhere,
// so every list in the app "loads" the same way instead of a bare text blink.
const loadingRow = (label = "Loading…") =>
  `<div class="muted loading-row" style="padding:12px"><span class="spinner"></span>${label}</div>`;

// Real app icon when we know the app's path (Uninstaller / Login Items /
// Launch Agents rows), falling back to a generic glyph when we don't, or if
// the icon fetch itself fails (e.g. the app has no .icns to extract).
function iconCell(appPath, fallbackSymbol) {
  const span = document.createElement("span");
  span.className = "row-spacer app-icon-wrap";
  span.innerHTML = `<img class="app-icon" alt=""><svg class="i i-lg app-icon-fallback"><use href="#${fallbackSymbol}"/></svg>`;
  if (appPath) {
    const img = span.querySelector("img");
    img.addEventListener("error", () => span.classList.add("icon-fallback"));
    img.src = "/api/appicon?path=" + encodeURIComponent(appPath);
  } else {
    span.classList.add("icon-fallback");
  }
  return span;
}

function toast(msg, isErr) {
  const el = document.createElement("div");
  el.className = "toast" + (isErr ? " err" : "");
  el.textContent = msg;
  $("#toasts").appendChild(el);
  // exit along the same path it entered, then unmount once the transition lands
  setTimeout(() => {
    el.classList.add("leaving");
    setTimeout(() => el.remove(), 200);
  }, 5000);
}

function applyScanState(s) {
  const sessionChanged =
    state.lastScanSession !== null && s.session !== state.lastScanSession;
  if (sessionChanged && s.status === "scanning") {
    state.items.clear();
    state.selection.clear();
    rowEls.clear();
    state.scanEndedAt = null;
  }
  if (state.scan.status === "scanning" && s.status === "done")
    state.scanEndedAt = Date.now();
  state.lastScanSession = s.session;
  state.scan = s;
}

// ------------------------------------------------------------- SSE --------

function connect() {
  const es = new EventSource("/api/events");
  es.addEventListener("hello", (e) => {
    const snap = JSON.parse(e.data);
    // server restarted → our token is dead; reload to fetch the new one
    if (state.bootId && snap.bootId !== state.bootId) {
      location.reload();
      return;
    }
    state.bootId = snap.bootId;
    state.groups = snap.groups;
    applyScanState(snap.scan);
    state.disk = snap.disk;
    state.reclaimed = snap.reclaimed;
    state.commands = snap.commands;
    state.fda = snap.fda;
    state.appMode = snap.appMode;
    $("#app-version").textContent =
      snap.version && snap.version !== "dev" ? "v" + snap.version : "";
    state.items = new Map(snap.items.map((i) => [i.id, i]));
    for (const id of [...state.selection])
      if (!state.items.has(id)) state.selection.delete(id);
    snap.groups.forEach((g, idx) =>
      groupColor.set(g.id, SLOT_COLORS[idx % SLOT_COLORS.length]),
    );
    // stale deep-link (group id no longer exists) → back to overview
    if (
      state.view.name === "group" &&
      !snap.groups.some((g) => g.id === state.view.id)
    ) {
      history.replaceState(null, "", "#");
      state.view = { name: "overview" };
    }
    buildGroupSections();
    buildCards();
    buildCommands();
    markDirty();
  });
  es.addEventListener("items", (e) => {
    for (const item of JSON.parse(e.data)) {
      state.items.set(item.id, item);
      if (["deleted", "gone", "missing"].includes(item.status))
        state.selection.delete(item.id);
      if (item.status === "error" && item.error)
        toast(`${item.name}: ${item.error}`, true);
    }
    markDirty();
  });
  es.addEventListener("progress", (e) => {
    applyScanState(JSON.parse(e.data));
    markDirty();
  });
  es.addEventListener("scan", (e) => {
    applyScanState(JSON.parse(e.data));
    markDirty();
  });
  es.addEventListener("walk", (e) => {
    $("#walk-dir").textContent = "scanning " + JSON.parse(e.data).dir;
  });
  es.addEventListener("disk", (e) => {
    state.disk = JSON.parse(e.data);
    markDirty();
  });
  es.addEventListener("reclaimed", (e) => {
    state.reclaimed = JSON.parse(e.data).bytes;
    markDirty();
  });
  es.addEventListener("fda", (e) => {
    const granted = JSON.parse(e.data).granted;
    const was = state.fda;
    state.fda = granted;
    // keep the card up briefly so the user sees the pill flip green
    if (granted && was === false) {
      state.fdaJustGranted = Date.now();
      setTimeout(markDirty, 4500);
    }
    markDirty();
  });
  es.addEventListener("status", (e) => {
    const data = JSON.parse(e.data);
    renderStatus(data);
    renderMenuStats(data);
  });
  es.onerror = () => {
    /* EventSource auto-reconnects; hello resyncs */
  };
}

// ------------------------------------------------------------- DOM build --

const groupEls = new Map(); // groupId -> {section, body, size, count, hidden, check}
const rowEls = new Map(); // itemId -> row element

function buildGroupSections() {
  const container = $("#groups");
  container.innerHTML = "";
  groupEls.clear();
  rowEls.clear();
  for (const g of state.groups) {
    const section = document.createElement("div");
    section.className = "group";
    section.hidden = true;
    section.innerHTML = `
      <div class="group-header">
        <input type="checkbox" title="Select group" aria-label="Select all in ${g.title}">
        <span class="g-icon">${icon(g.id, "i-lg")}</span>
        <span class="g-title">${g.title}</span>
        ${g.isNew ? '<span class="tag-new">NEW</span>' : ""}
        <span class="g-count"></span>
        <span class="g-hidden"></span>
        <span class="g-safety"></span>
        <span class="g-size"></span>
      </div>
      <div class="group-body"></div>`;
    const header = section.querySelector(".group-header");
    header.tabIndex = 0;
    const check = section.querySelector("input");
    const applyChecked = (checked) => {
      // operate on ALL selectable items of the group (not just filtered-visible
      // ones) so the checkbox always reflects what would actually be deleted
      const items = [...state.items.values()].filter(
        (i) => i.group === g.id && selectable(i),
      );
      for (const i of items)
        checked ? state.selection.add(i.id) : state.selection.delete(i.id);
      markDirty();
    };
    check.addEventListener("change", () => {
      applyChecked(check.checked);
    });
    header.addEventListener("keydown", (e) => {
      if (e.key !== " " || e.target !== header) return;
      e.preventDefault();
      check.checked = !(check.checked && !check.indeterminate);
      check.indeterminate = false;
      applyChecked(check.checked);
    });
    container.appendChild(section);
    groupEls.set(g.id, {
      section,
      body: section.querySelector(".group-body"),
      count: section.querySelector(".g-count"),
      hidden: section.querySelector(".g-hidden"),
      safety: section.querySelector(".g-safety"),
      size: section.querySelector(".g-size"),
      check,
    });
  }
}

function buildCommands() {
  const grid = $("#cmd-grid");
  grid.innerHTML = "";
  for (const c of state.commands) {
    const card = document.createElement("div");
    card.className = "cmd-card";
    card.innerHTML = `
      <div class="c-title"></div>
      <div class="c-desc"></div>
      <div class="c-row"><code></code><button class="btn" style="padding:4px 10px;font-size:12px">Copy</button></div>`;
    card.querySelector(".c-title").textContent = c.title;
    card.querySelector(".c-desc").textContent = c.desc;
    card.querySelector("code").textContent = c.cmd;
    card.querySelector("button").addEventListener("click", async (e) => {
      await navigator.clipboard.writeText(c.cmd);
      e.target.textContent = "Copied ✓";
      setTimeout(() => {
        e.target.textContent = "Copy";
      }, 1500);
    });
    grid.appendChild(card);
  }
}

// ------------------------------------------------------------- filters ----

function selectable(i) {
  return (
    !i.displayOnly &&
    ![
      "deleted",
      "gone",
      "missing",
      "deleting",
      "queued",
      "thinning",
      "thinned",
    ].includes(i.status)
  );
}

function passesFilters(i) {
  if (["missing"].includes(i.status)) return false;
  if (state.filters.safety && i.safety !== state.filters.safety) return false;
  if (
    i.bytes < state.filters.minBytes &&
    i.status !== "scanning" &&
    i.status !== "denied"
  )
    return false;
  if (state.filters.q) {
    const q = state.filters.q.toLowerCase();
    if (
      !i.name.toLowerCase().includes(q) &&
      !i.display.toLowerCase().includes(q)
    )
      return false;
  }
  return true;
}

function visibleItems() {
  return [...state.items.values()].filter(passesFilters);
}

// ------------------------------------------------------------- render -----

setInterval(() => {
  if (dirty) {
    dirty = false;
    render();
  }
}, 250);

function render() {
  renderHeader();
  renderSummary();
  if (state.view.name === "group") renderDetail();
  else renderCards();
  renderSelectionBar();
}

function renderHeader() {
  const { status, tasksDone, tasksTotal } = state.scan;
  const btn = $("#scan-btn");
  const label =
    status === "scanning"
      ? "Stop scan"
      : status === "idle"
        ? "Start Scan"
        : "Rescan";
  btn.querySelector(".btn-label").textContent = label;
  btn.classList.toggle("btn-primary", status !== "scanning");

  $("#progress-row").hidden = status !== "scanning";
  $("#dial").classList.toggle("scanning", status === "scanning");
  document.documentElement.classList.toggle("is-scanning", status === "scanning");
  if (status === "scanning") {
    const pct = tasksTotal ? Math.round((tasksDone / tasksTotal) * 100) : 0;
    $("#progress-fill").style.transform = `scaleX(${pct / 100})`;
    $("#progress-count").textContent =
      `${fmtCount(tasksDone)} / ${fmtCount(tasksTotal)} tasks`;
  } else {
    $("#walk-dir").textContent = "";
  }

  renderReclaimed();

  const hasItems = state.items.size > 0;
  const view = state.view.name;
  const overview = view === "overview";
  const tool = view === "tool";
  $("#hero").hidden = hasItems || status === "scanning" || !overview;
  $("#overview").hidden = (!hasItems && status !== "scanning") || !overview;
  $("#controls").hidden = !hasItems;
  $("#commands").hidden = !hasItems;
  $("#detail").hidden = view !== "group";
  for (const t of TOOL_VIEWS)
    $("#pane-" + t).hidden = !(tool && state.view.tab === t);

  if (state.scanEndedAt && status === "done") {
    const min = Math.round((Date.now() - state.scanEndedAt) / 60000);
    $("#scan-meta").textContent =
      `${fmtCount(state.items.size)} items · scanned ${min < 1 ? "just now" : min + " min ago"}`;
  } else if (status === "done") {
    $("#scan-meta").textContent = `${fmtCount(state.items.size)} items`;
  } else if (status === "scanning") {
    $("#scan-meta").textContent = "scanning…";
  } else {
    $("#scan-meta").textContent = "";
  }

  renderNav();
  renderFda();
}

// ------------------------------------------------------------- dial -------
// Segments and legend rows are pooled: built once, then only their attributes
// change. Rebuilding them per update meant the CSS transition had no previous
// value to animate from (so arcs snapped), and restarted every entry animation.

const DIAL_R = 80,
  DIAL_C = 2 * Math.PI * DIAL_R,
  DIAL_SLOTS = 10;
const SEG_ELS = [],
  LEG_ELS = [];

(function buildDial() {
  const NS = "http://www.w3.org/2000/svg";
  const segs = $("#segs"),
    legend = $("#legend");
  for (let i = 0; i < DIAL_SLOTS; i++) {
    const c = document.createElementNS(NS, "circle");
    c.setAttribute("class", "seg");
    c.setAttribute("cx", 100);
    c.setAttribute("cy", 100);
    c.setAttribute("r", DIAL_R);
    c.setAttribute("stroke-dasharray", `0 ${DIAL_C}`);
    c.setAttribute("stroke-dashoffset", 0);
    segs.appendChild(c);
    SEG_ELS.push(c);

    const row = document.createElement("span");
    row.className = "lg";
    row.innerHTML =
      '<span class="sw"></span><span class="nm"></span><span class="vl num"></span>';
    legend.appendChild(row);
    LEG_ELS.push(row);
  }
})();

function renderDial() {
  const byGroup = new Map();
  let cleanable = 0;
  for (const i of state.items.values()) {
    if (["deleted", "gone", "missing"].includes(i.status) || i.noTotal)
      continue;
    byGroup.set(i.group, (byGroup.get(i.group) || 0) + i.bytes);
    cleanable += i.bytes;
  }

  if (state.scan.status === "scanning") {
    const v = $("#dial-value");
    if (v) v.textContent = fmtBytes(cleanable);
  } else {
    tickBytes($("#dial-value"), cleanable, 700);
  }
  $("#dial-label").textContent =
    state.scan.status === "scanning"
      ? "scanning…"
      : cleanable > 0
        ? "cleanable found"
        : "ready to scan";
  $("#nav-total").textContent = cleanable > 0 ? fmtBytes(cleanable) : "";

  const disk = state.disk;
  const total = disk ? disk.total : Math.max(cleanable, 1);
  const used = disk ? disk.total - disk.free : cleanable;

  // top 8 categories keep their fixed colour slot; the rest fold into "Other"
  const sorted = [...byGroup.entries()]
    .filter(([, b]) => b > 0)
    .sort((a, b) => b[1] - a[1]);
  const top = sorted.slice(0, 7);
  const restBytes = sorted.slice(7).reduce((s, [, b]) => s + b, 0);

  const parts = top.map(([gid, b]) => ({
    b,
    col: groupColor.get(gid) || "var(--c-other)",
    nm: (state.groups.find((g) => g.id === gid) || {}).title || gid,
  }));
  if (restBytes > 0)
    parts.push({ b: restBytes, col: "var(--c-other)", nm: "Other categories" });
  const otherUsed = Math.max(used - cleanable, 0);
  if (otherUsed > 0)
    parts.push({ b: otherUsed, col: "var(--c-other-used)", nm: "Other used" });

  let off = 0;
  SEG_ELS.forEach((el, i) => {
    const p = parts[i];
    if (!p) {
      el.setAttribute("stroke-dasharray", `0 ${DIAL_C}`);
      return;
    }
    const len = Math.max((p.b / total) * DIAL_C, 0);
    el.setAttribute("stroke", p.col);
    el.setAttribute("stroke-dasharray", `${len} ${DIAL_C - len}`);
    el.setAttribute("stroke-dashoffset", -off);
    off += len;
  });

  const rows = disk
    ? [...parts, { b: disk.free, col: "var(--g1)", nm: "Free" }]
    : parts;
  LEG_ELS.forEach((row, i) => {
    const p = rows[i];
    if (!p) {
      row.classList.remove("on");
      return;
    }
    row.style.transitionDelay = i * 30 + "ms";
    row.classList.add("on");
    row.children[0].style.background = p.col;
    row.children[1].textContent = p.nm;
    row.children[2].textContent = fmtBytes(p.b);
  });

  $("#disk-label").textContent = disk
    ? `${fmtBytes(used)} used of ${fmtBytes(disk.total)} · ${fmtBytes(disk.free)} free`
    : "";
}

// ------------------------------------------------------------- nav --------

function renderNav() {
  const active = state.view.name === "tool" ? state.view.tab : "overview";
  let current = null;
  for (const b of document.querySelectorAll(".nav-item")) {
    const on = b.dataset.nav === active;
    if (on) {
      b.setAttribute("aria-current", "page");
      current = b;
    } else b.removeAttribute("aria-current");
  }
  if (current) {
    const pill = $("#nav-pill");
    const r = current.getBoundingClientRect(),
      n = $("#nav").getBoundingClientRect();
    pill.classList.add("on");
    pill.style.transform = `translateY(${r.top - n.top + (r.height - 20) / 2}px)`;
  }
}

function renderFda() {
  let deniedCount = 0;
  for (const i of state.items.values())
    if (i.status === "denied" || i.denied > 0) deniedCount++;
  const missing = state.fda === false;
  const justGranted =
    state.fdaJustGranted && Date.now() - state.fdaJustGranted < 4500;
  const showCard = (missing || justGranted) && !state.fdaDismissed;
  $("#fda-card").hidden = !showCard;
  $("#fda-lock").hidden = !(missing || deniedCount >= 3);
  if (!showCard) return;

  $("#fda-target").textContent = state.appMode
    ? "Owl Cleaner"
    : "your terminal app (Terminal, iTerm, …)";
  const pill = $("#fda-pill");
  const hint = $("#fda-hint");
  if (missing) {
    pill.className = "fda-pill waiting";
    pill.innerHTML = '<span class="spinner"></span> waiting for permission…';
    hint.textContent = state.appMode
      ? "If it stays orange after enabling, quit and reopen Owl Cleaner, then rescan."
      : "If it stays orange after enabling, restart ./run.sh in your terminal, then rescan.";
  } else {
    pill.className = "fda-pill granted";
    pill.textContent = "✓ Full Disk Access granted";
    hint.textContent = "Rescan to pick up newly accessible locations.";
  }
}

function renderSummary() {
  const totals = { safe: 0, caution: 0, risky: 0 };
  for (const i of state.items.values()) {
    if (["deleted", "gone", "missing"].includes(i.status) || i.noTotal)
      continue;
    totals[i.safety] += i.bytes;
  }

  // live label: what "Select all safe" would actually grab (same exclusions)
  let bulkSafe = 0;
  for (const i of state.items.values()) {
    if (
      i.safety === "safe" &&
      selectable(i) &&
      !i.permanentOnly &&
      !i.noTotal &&
      !(i.badges || []).includes("active project")
    )
      bulkSafe += i.bytes;
  }
  const safeLabel =
    bulkSafe > 0
      ? `Select all safe (${fmtBytes(bulkSafe)})`
      : "Select all safe";
  for (const id of ["#select-safe", "#detail-safe"]) {
    const b = $(id);
    if (b) b.querySelector(".btn-label").textContent = safeLabel;
  }

  // safety chips double as filters — and now look like filters
  for (const s of ["safe", "caution", "risky"]) {
    const chip = document.querySelector(`.chip[data-safety="${s}"]`);
    chip.querySelector("b").textContent = fmtBytes(totals[s]);
    chip.classList.toggle("active", state.filters.safety === s);
  }

  renderDial();
}

function renderGroups() {
  const visByGroup = new Map();
  const allByGroup = new Map();
  for (const i of state.items.values()) {
    if (["missing"].includes(i.status)) continue;
    if (!allByGroup.has(i.group)) allByGroup.set(i.group, []);
    allByGroup.get(i.group).push(i);
    if (passesFilters(i)) {
      if (!visByGroup.has(i.group)) visByGroup.set(i.group, []);
      visByGroup.get(i.group).push(i);
    }
  }

  for (const g of state.groups) {
    const els = groupEls.get(g.id);
    if (!els) continue;
    // detail view shows exactly one group; the rest stay hidden and unrendered
    if (g.id !== state.view.id) {
      els.section.hidden = true;
      continue;
    }
    const all = allByGroup.get(g.id) || [];
    const vis = sortItems(visByGroup.get(g.id) || []);
    els.section.hidden = false;

    const totalBytes = all.reduce(
      (s, i) => (["deleted", "gone"].includes(i.status) ? s : s + i.bytes),
      0,
    );
    els.size.textContent = fmtBytes(totalBytes);

    const bySafety = { safe: 0, caution: 0, risky: 0 };
    for (const i of all)
      if (!["deleted", "gone"].includes(i.status))
        bySafety[i.safety] += i.bytes;
    els.safety.innerHTML = ["safe", "caution", "risky"]
      .filter((s) => bySafety[s] > 0)
      .map(
        (s) =>
          `<span class="gs gs-${s}"><span class="dot dot-${s}"></span>${fmtBytes(bySafety[s])}</span>`,
      )
      .join("");
    els.count.textContent = `${fmtCount(vis.length)} item${vis.length === 1 ? "" : "s"}`;
    const hiddenCount = all.length - vis.length;
    els.hidden.textContent =
      hiddenCount > 0 ? `(${fmtCount(hiddenCount)} filtered out)` : "";

    const selectableAll = all.filter(selectable);
    const selCount = selectableAll.filter((i) =>
      state.selection.has(i.id),
    ).length;
    els.check.checked = selCount > 0 && selCount === selectableAll.length;
    els.check.indeterminate = selCount > 0 && selCount < selectableAll.length;

    // keyed reconcile: update/insert rows in sorted order
    const seen = new Set();
    let cursor = null;
    const place = (row) => {
      if (cursor ? cursor.nextSibling !== row : els.body.firstChild !== row) {
        els.body.insertBefore(
          row,
          cursor ? cursor.nextSibling : els.body.firstChild,
        );
      }
      cursor = row;
    };

    if (CLUSTERED.has(g.id)) {
      // cluster by key (project dir / duplicate set), subheader per cluster
      const byProject = new Map();
      for (const item of vis) {
        const key = item.project || "(other)";
        if (!byProject.has(key)) byProject.set(key, []);
        byProject.get(key).push(item);
      }
      const clusters = [...byProject.entries()]
        .map(([proj, items]) => ({
          proj,
          items,
          gid: g.id,
          total: items.reduce(
            (s, i) =>
              ["deleted", "gone"].includes(i.status) ? s : s + i.bytes,
            0,
          ),
        }))
        .sort((a, b) => b.total - a.total);
      for (const c of clusters) {
        const phId = "ph:" + g.id + ":" + c.proj;
        seen.add(phId);
        let ph = rowEls.get(phId);
        if (!ph) {
          ph = buildProjectHeader(phId, c.proj, g.id);
          rowEls.set(phId, ph);
        }
        updateProjectHeader(ph, c);
        place(ph);
        for (const item of sortItems(c.items)) {
          seen.add(item.id);
          let row = rowEls.get(item.id);
          if (!row) {
            row = buildRow(item);
            rowEls.set(item.id, row);
          }
          updateRow(row, item);
          row.classList.add("row-indent");
          place(row);
        }
      }
    } else {
      for (const item of vis) {
        seen.add(item.id);
        let row = rowEls.get(item.id);
        if (!row) {
          row = buildRow(item);
          rowEls.set(item.id, row);
        }
        updateRow(row, item);
        place(row);
      }
    }
    // remove rows no longer visible in this group
    for (const row of [...els.body.children]) {
      if (!seen.has(row.dataset.id)) {
        row.remove();
        rowEls.delete(row.dataset.id);
      }
    }
  }
}

// groups whose rows are clustered under sub-headers, keyed by item.project
const CLUSTERED = new Set(["projects", "duplicates"]);

// duplicates: the cluster checkbox intentionally skips the newest copy, so
// "tick the set" reclaims space while always keeping one file
const clusterSelectable = (i) =>
  selectable(i) && !(i.group === "duplicates" && i.dupNewest);

function projectItems(gid, proj) {
  return [...state.items.values()].filter(
    (i) =>
      i.group === gid && (i.project || "(other)") === proj && passesFilters(i),
  );
}

function buildProjectHeader(phId, proj, gid) {
  const el = document.createElement("div");
  el.className = "prow-header";
  el.dataset.id = phId;
  el.tabIndex = 0;
  const dup = gid === "duplicates";
  el.innerHTML = `
    <input type="checkbox" aria-label="${dup ? "Select all copies except the newest" : "Select all artifacts of this project"}"
           title="${dup ? "Selects every copy except the newest" : "Select group"}">
    <span class="ph-icon"><svg class="i"><use href="#${dup ? "i-copy" : "i-folder"}"/></svg></span>
    <span class="ph-name"></span>
    <span class="ph-count"></span>
    <span class="ph-size"></span>`;
  el.querySelector(".ph-name").textContent = proj;
  const check = el.querySelector("input");
  const applyChecked = (checked) => {
    for (const i of projectItems(gid, proj)) {
      if (!clusterSelectable(i)) continue;
      checked
        ? state.selection.add(i.id)
        : state.selection.delete(i.id);
    }
    markDirty();
  };
  check.addEventListener("change", (e) => {
    applyChecked(e.target.checked);
  });
  el.addEventListener("keydown", (e) => {
    if (e.key !== " " || e.target !== el) return;
    e.preventDefault();
    check.checked = !(check.checked && !check.indeterminate);
    check.indeterminate = false;
    applyChecked(check.checked);
  });
  return el;
}

function updateProjectHeader(ph, c) {
  ph.querySelector(".ph-size").textContent = fmtBytes(c.total);
  ph.querySelector(".ph-count").textContent =
    c.gid === "duplicates"
      ? `${fmtCount(c.items.length)} ${c.items.length === 1 ? "copy" : "copies"}`
      : `${fmtCount(c.items.length)} artifact${c.items.length === 1 ? "" : "s"}`;
  const selectableItems = c.items.filter(clusterSelectable);
  const sel = selectableItems.filter((i) => state.selection.has(i.id)).length;
  const check = ph.querySelector("input");
  check.checked = sel > 0 && sel === selectableItems.length;
  check.indeterminate = sel > 0 && sel < selectableItems.length;
  check.disabled = selectableItems.length === 0;
}

function buildRow(item) {
  const row = document.createElement("div");
  row.className = "row";
  row.dataset.id = item.id;
  row.tabIndex = 0;
  const isThin = item.deleteMode === "thin";
  row.innerHTML = `
    <input type="checkbox" aria-label="Select item">
    <div class="r-main">
      <div class="r-name"><span class="nm"></span></div>
      <div class="r-path"></div>
    </div>
    <div class="r-status"></div>
    <div class="r-size"></div>
    <div class="r-actions">
      <button class="icon-btn act-reveal" title="Reveal in Finder"><svg class="i"><use href="#i-eye"/></svg></button>
      ${
        isThin
          ? '<button class="icon-btn act-thin" title="Strip the unused architecture"><svg class="i"><use href="#i-dna"/></svg></button>'
          : '<button class="icon-btn act-delete" title="Delete this item"><svg class="i"><use href="#i-trash"/></svg></button>'
      }
    </div>`;
  const check = row.querySelector("input");
  const setSelected = (selected) => {
    const current = state.items.get(item.id);
    if (!current || !selectable(current)) return;
    selected ? state.selection.add(item.id) : state.selection.delete(item.id);
    markDirty();
  };
  check.addEventListener("change", (e) => {
    setSelected(e.target.checked);
  });
  row.addEventListener("keydown", (e) => {
    if (e.key !== " " || e.target !== row) return;
    e.preventDefault();
    setSelected(!state.selection.has(item.id));
  });
  row
    .querySelector(".act-reveal")
    .addEventListener("click", () =>
      post("/api/reveal", { id: item.id }).catch((e) => toast(e.message, true)),
    );
  if (isThin) {
    row.querySelector(".act-thin").addEventListener("click", () => {
      const current = state.items.get(item.id);
      if (current && !["thinning", "thinned"].includes(current.status))
        openThinModal(current.id);
    });
  } else {
    row.querySelector(".act-delete").addEventListener("click", () => {
      const current = state.items.get(item.id);
      if (current && selectable(current)) openModal([current.id]);
    });
  }
  return row;
}

function updateRow(row, item) {
  row.className =
    "row status-" + item.status + (item.displayOnly ? " display-only" : "");
  const check = row.querySelector("input");
  check.checked = state.selection.has(item.id);
  check.disabled = !selectable(item);

  const nameEl = row.querySelector(".r-name");
  const badgeSig = [item.safety, item.needs || "", ...(item.badges || [])].join(
    "|",
  );
  if (
    row.dataset.badgeSig !== badgeSig ||
    nameEl.querySelector(".nm").textContent !== item.name
  ) {
    row.dataset.badgeSig = badgeSig;
    nameEl.innerHTML = '<span class="nm"></span>';
    nameEl.querySelector(".nm").textContent = item.name;
    const sb = document.createElement("span");
    sb.className = "badge badge-safety-" + item.safety;
    sb.textContent = item.safety;
    nameEl.appendChild(sb);
    if (item.needs) {
      const nb = document.createElement("span");
      nb.className = "badge badge-needs";
      nb.textContent =
        item.needs === "fda" ? "needs Full Disk Access" : "root-managed";
      nameEl.appendChild(nb);
    }
    for (const b of item.badges || []) {
      const el = document.createElement("span");
      el.className = "badge badge-info";
      el.textContent = b;
      nameEl.appendChild(el);
    }
    row.title =
      (item.why ? item.why : "") + (item.regen ? "\n↩ " + item.regen : "");
  }
  row.querySelector(".r-path").textContent =
    item.display + (item.mtime ? "  ·  " + fmtAge(item.mtime) : "");

  const actions = row.querySelector(".r-actions");
  if (item.appPath && !actions.querySelector(".act-open-app")) {
    const b = document.createElement("button");
    b.className = "icon-btn act-open-app";
    b.title = "Reveal the actual app in Finder";
    b.innerHTML = '<svg class="i"><use href="#i-box"/></svg>';
    b.addEventListener("click", () =>
      post("/api/reveal", { id: item.id, target: "app" }).catch((e) =>
        toast(e.message, true),
      ),
    );
    actions.insertBefore(b, actions.querySelector(".act-reveal").nextSibling);
  }

  const statusEl = row.querySelector(".r-status");
  if (item.status === "scanning")
    statusEl.innerHTML = '<span class="spinner"></span>';
  else if (item.status === "queued") statusEl.textContent = "queued…";
  else if (item.status === "deleting")
    statusEl.innerHTML = '<span class="spinner"></span> deleting';
  else if (item.status === "deleted") statusEl.textContent = "deleted ✓";
  else if (item.status === "gone") statusEl.textContent = "removed";
  else if (item.status === "denied") statusEl.textContent = "no access";
  else if (item.status === "thinning")
    statusEl.innerHTML = '<span class="spinner"></span> stripping…';
  else if (item.status === "thinned") statusEl.textContent = "stripped ✓";
  else if (item.status === "error")
    statusEl.textContent = item.error || "failed";
  else if (item.displayOnly) statusEl.textContent = "read-only";
  else
    statusEl.textContent = item.files
      ? fmtCount(item.files) + (item.files === 1 ? " file" : " files")
      : "";

  row.querySelector(".r-size").textContent = fmtBytes(item.bytes);
}

function renderSelectionBar() {
  const ids = [...state.selection].filter((id) => {
    const i = state.items.get(id);
    return i && selectable(i);
  });
  const cleanButtons = ["#clean-selected-top", "#detail-clean-selected"]
    .map((id) => $(id))
    .filter(Boolean);
  for (const b of cleanButtons) {
    b.disabled = ids.length === 0;
    const label = b.querySelector(".btn-label");
    if (label)
      label.textContent = ids.length
        ? `Clean selected (${fmtCount(ids.length)})`
        : "Clean selected";
  }
  const bar = $("#selection-bar");
  bar.hidden = ids.length === 0 || state.view.name === "tool";
  if (bar.hidden) return;
  if (ids.length) {
    let bytes = 0;
    const by = { safe: 0, caution: 0, risky: 0 };
    for (const id of ids) {
      const i = state.items.get(id);
      bytes += i.bytes;
      by[i.safety] += i.bytes;
    }
    $("#sel-count").textContent = fmtCount(ids.length);
    $("#sel-size").textContent = fmtBytes(bytes);
    $("#sel-breakdown").innerHTML = ["safe", "caution", "risky"]
      .filter((s) => by[s] > 0)
      .map(
        (s) =>
          `<span class="gs gs-${s}"><span class="dot dot-${s}"></span>${fmtBytes(by[s])}</span>`,
      )
      .join("");
    // pure-safe selection = quiet; anything caution/risky = visible warning tint
    bar.classList.toggle("has-caution", by.caution > 0 && by.risky === 0);
    bar.classList.toggle("has-risky", by.risky > 0);
  }
}

// ------------------------------------------------------------- cards ------

const cardEls = new Map(); // groupId -> {el, size, meta, bar: {safe, caution, risky}}

function buildCards() {
  const wrap = $("#cards");
  wrap.innerHTML = "";
  cardEls.clear();
  let idx = 0;
  for (const g of state.groups) {
    const el = document.createElement("button");
    el.className = "cat";
    el.setAttribute("aria-label", "Open " + g.title);
    el.style.setProperty("--ac", groupColor.get(g.id) || "var(--c-other)");
    // cascade capped at 320ms so the last row never feels like it's lagging
    el.style.setProperty("--d", Math.min(idx++ * 35, 320) + "ms");
    el.innerHTML = `
      <span class="ic">${icon(g.id, "i-lg")}</span>
      <span>
        <span class="cn"><span class="nm">${g.title}</span>${g.isNew ? '<span class="tag-new">NEW</span>' : ""}</span>
        <span class="mt card-meta"></span>
      </span>
      <span class="prop"><i class="pb-safe"></i><i class="pb-caution"></i><i class="pb-risky"></i></span>
      <span class="szw"><span class="sz num card-size">—</span><span class="sf"></span></span>
      <svg class="i cchev"><use href="#i-chev"/></svg>`;
    el.addEventListener("click", () => {
      if (!el.classList.contains("card-empty")) openGroup(g.id);
    });
    wrap.appendChild(el);
    cardEls.set(g.id, {
      el,
      size: el.querySelector(".card-size"),
      meta: el.querySelector(".card-meta"),
      share: el.querySelector(".sf"),
      bar: {
        safe: el.querySelector(".pb-safe"),
        caution: el.querySelector(".pb-caution"),
        risky: el.querySelector(".pb-risky"),
      },
    });
  }
}

function renderCards() {
  const stats = new Map();
  for (const i of state.items.values()) {
    if (["deleted", "gone", "missing"].includes(i.status)) continue;
    const s = stats.get(i.group) || {
      n: 0,
      b: 0,
      safe: 0,
      caution: 0,
      risky: 0,
      ro: 0,
      denied: 0,
      scanning: 0,
      match: false,
    };
    s.n++;
    if (!i.noTotal) {
      s.b += i.bytes;
      s[i.safety] += i.bytes;
    }
    if (i.displayOnly) s.ro++;
    if (i.status === "denied") s.denied++;
    if (i.status === "scanning") s.scanning++;
    if (i.group === "duplicates") (s.sets ??= new Set()).add(i.project || "");
    if (state.filters.q) {
      const q = state.filters.q.toLowerCase();
      if (
        i.name.toLowerCase().includes(q) ||
        i.display.toLowerCase().includes(q)
      )
        s.match = true;
    }
    stats.set(i.group, s);
  }
  // every row's bar is measured against the biggest category, not its own total
  const max = Math.max(1, ...[...stats.values()].map((s) => s.b));
  const q = state.filters.q.toLowerCase();
  for (const g of state.groups) {
    const c = cardEls.get(g.id);
    if (!c) continue;
    const s = stats.get(g.id);
    const empty = !s;
    const scanning = state.scan.status === "scanning";
    c.el.classList.toggle("card-empty", empty);
    // Hide truly-empty categories once a scan has actually concluded — while
    // one is running, keep them visible (dimmed) so the screen doesn't look
    // dead while items are still being found.
    c.el.classList.toggle("card-hide", empty && !scanning);
    c.el.disabled = empty;
    if (empty) {
      c.size.textContent = "—";
      c.meta.textContent = scanning ? "scanning…" : "nothing found";
      c.share.textContent = "";
      for (const k of ["safe", "caution", "risky"]) c.bar[k].style.width = "0%";
    } else {
      c.size.textContent = fmtBytes(s.b);
      const bits = [`${fmtCount(s.n)} item${s.n === 1 ? "" : "s"}`];
      if (s.sets)
        bits.push(
          `${fmtCount(s.sets.size)} set${s.sets.size === 1 ? "" : "s"}`,
        );
      if (s.scanning) bits.push("scanning…");
      if (s.ro) bits.push(`${fmtCount(s.ro)} read-only`);
      if (s.denied) bits.push(`${fmtCount(s.denied)} locked`);
      c.meta.textContent = bits.join(" · ");
      c.share.textContent =
        s.b > 0 ? `${Math.round((s.safe / s.b) * 100)}% safe` : "";
      for (const k of ["safe", "caution", "risky"])
        c.bar[k].style.width = (s[k] / max) * 100 + "%";
    }
    // overview search: spotlight cards whose title or contents match
    const titleMatch = q && g.title.toLowerCase().includes(q);
    const match = q ? titleMatch || (s && s.match) : false;
    c.el.classList.toggle("card-match", !!match);
    c.el.classList.toggle("card-dim", !!q && !match);
  }
  // biggest category first; categories with nothing found are hidden entirely
  // rather than left as a disabled placeholder
  const wrap = $("#cards");
  const order = [...state.groups]
    .map((g) => ({ g, s: stats.get(g.id) }))
    .sort((a, b) => (b.s ? b.s.b : -1) - (a.s ? a.s.b : -1));
  let firstVisible = true;
  for (const { g } of order) {
    const c = cardEls.get(g.id);
    if (!c) continue;
    wrap.appendChild(c.el);
    if (!c.el.classList.contains("card-hide")) {
      c.el.classList.toggle("cat-first", firstVisible);
      firstVisible = false;
    } else {
      c.el.classList.remove("cat-first");
    }
  }
}

// ------------------------------------------------------------- detail -----

function renderDetail() {
  const g = state.groups.find((x) => x.id === state.view.id);
  if (!g) return;
  renderGroups();
}

function openGroup(id) {
  location.hash = "#g/" + encodeURIComponent(id);
}
function closeGroup() {
  location.hash = "";
}

function applyViewSwap(next) {
  // state.view must land SYNCHRONOUSLY. startViewTransition() defers its
  // callback by a frame, and callers — loadToolsTab() right below in the
  // hashchange handler — read state.view immediately afterwards. Assigning it
  // inside the callback meant every pane opened from the sidebar fetched the
  // *previous* view's data, or none at all when coming from the overview.
  state.view = next;
  const swap = () => {
    window.scrollTo({ top: 0 });
    render();
  };
  if (!REDUCED.matches && document.startViewTransition)
    document.startViewTransition(swap);
  else swap();
}

window.addEventListener("hashchange", () => {
  const next = viewFromHash();
  applyViewSwap(next);
  if (next.name === "tool") loadToolsTab();
});

// ------------------------------------------------------------- modal ------

let modalIds = [];

function openModal(ids) {
  modalIds = ids.filter((id) => {
    const i = state.items.get(id);
    return i && selectable(i);
  });
  if (!modalIds.length) {
    toast("Nothing selected yet — pick some items first.");
    return;
  }
  // pre-select the mode the user chose last time, but they confirm it here
  for (const r of document.querySelectorAll('input[name="cleanmode"]'))
    r.checked = r.value === state.mode;
  renderModal();
  $("#modal").hidden = false;
}

function renderModal() {
  const items = modalIds
    .map((id) => state.items.get(id))
    .filter(Boolean)
    .sort((a, b) => b.bytes - a.bytes);
  const risky = items.filter((i) => i.safety === "risky");
  const normal = items.filter((i) => i.safety !== "risky");
  const total = items.reduce((s, i) => s + i.bytes, 0);

  $("#modal-size").textContent = fmtBytes(total);
  $("#modal-size2").textContent = fmtBytes(total);

  const permanentOnly = items.filter((i) => i.permanentOnly);
  $("#modal-mode").textContent = permanentOnly.length
    ? `${fmtCount(items.length)} items · ${permanentOnly.map((i) => i.name).join(", ")} is always deleted permanently and cannot be restored.`
    : `${fmtCount(items.length)} items`;

  // rows can be dropped from the selection right here — this is what the
  // separate "preview" modal used to exist for
  const fill = (el, list) => {
    el.innerHTML = "";
    for (const i of list) {
      const r = document.createElement("div");
      r.className = "m-row";
      r.innerHTML =
        `<span class="dot dot-${i.safety}"></span><span class="m-name"></span>` +
        `<span class="m-size num"></span>` +
        `<button class="m-remove" title="Remove from selection"><svg class="i"><use href="#i-x"/></svg></button>`;
      r.querySelector(".m-name").textContent = i.name + "  ·  " + i.display;
      r.querySelector(".m-size").textContent = fmtBytes(i.bytes);
      r.querySelector(".m-remove").addEventListener("click", () => {
        state.selection.delete(i.id);
        modalIds = modalIds.filter((id) => id !== i.id);
        markDirty();
        if (!modalIds.length) {
          $("#modal").hidden = true;
          toast("Selection is empty.");
          return;
        }
        renderModal();
      });
      el.appendChild(r);
    }
  };
  fill($("#modal-list"), normal);
  $("#modal-list").style.display = normal.length ? "" : "none";
  $("#modal-risky").hidden = risky.length === 0;
  if (risky.length) {
    fill($("#modal-risky-list"), risky);
    $("#risky-ack").checked = false;
  }
  $("#modal-total").textContent =
    `${fmtCount(items.length)} items — ${fmtBytes(total)}`;
  updateModalConfirm();
}

// The delete mode is a decision made here, next to its consequence — not a
// global toolbar switch the user set days ago and can no longer see.
function chosenMode() {
  const r = document.querySelector('input[name="cleanmode"]:checked');
  return r ? r.value : "rm";
}

function updateModalConfirm() {
  const risky = modalIds.some((id) => state.items.get(id)?.safety === "risky");
  const allThin =
    modalIds.length > 0 &&
    modalIds.every((id) => state.items.get(id)?.deleteMode === "thin");
  const btn = $("#modal-confirm");
  const trash = chosenMode() === "trash";
  btn.disabled = risky && !$("#risky-ack").checked;
  btn.querySelector(".hold-label").textContent = allThin
    ? "Strip unused architecture"
    : trash
      ? "Move to Trash"
      : "Hold to delete permanently";
  // the button's weight tracks reversibility: red hold for permanent, plain for Trash
  btn.classList.toggle("btn-danger", !trash && !allThin);
  btn.classList.toggle("btn-primary", trash || allThin);
}

for (const r of document.querySelectorAll('input[name="cleanmode"]')) {
  r.addEventListener("change", () => {
    state.mode = chosenMode();
    localStorage.setItem("cleaner-mode", state.mode);
    updateModalConfirm();
  });
}

// Permanent deletion asks for a 2s hold; moving to Trash is recoverable, so a
// plain click is the right weight for it.
function holdRequired() {
  return chosenMode() !== "trash";
}

let holdTimer = null;
function endHold() {
  clearTimeout(holdTimer);
  holdTimer = null;
  $("#modal-confirm").classList.remove("holding");
}
$("#modal-confirm").addEventListener("pointerdown", (e) => {
  const btn = $("#modal-confirm");
  if (btn.disabled || !holdRequired() || e.button !== 0) return;
  btn.classList.add("holding");
  holdTimer = setTimeout(() => {
    endHold();
    runDelete();
  }, 2000);
});
// dragging off the button aborts — the standard escape hatch for a hold
for (const ev of ["pointerup", "pointercancel", "pointerleave"]) {
  $("#modal-confirm").addEventListener(ev, endHold);
}

$("#risky-ack").addEventListener("change", updateModalConfirm);
$("#modal-cancel").addEventListener("click", () => {
  $("#modal").hidden = true;
});
$("#modal").addEventListener("click", (e) => {
  if (e.target === $("#modal")) $("#modal").hidden = true;
});
$("#modal-confirm").addEventListener("click", (e) => {
  // e.detail === 0 means Enter/Space: keyboard is deliberate enough on its own,
  // and never gate an action behind a gesture keyboard users can't perform.
  if (holdRequired() && e.detail !== 0) return;
  runDelete();
});

async function runDelete() {
  $("#modal").hidden = true;
  // items may have changed state while the modal was open — re-filter
  modalIds = modalIds.filter((id) => {
    const i = state.items.get(id);
    return i && selectable(i);
  });
  if (!modalIds.length) {
    toast("Nothing left to clean — items changed while confirming.");
    return;
  }
  // Universal Binaries are "strip the unused slice", not "delete the app" —
  // route those through /api/thin instead of the trash/permanent delete path.
  const thinIds = modalIds.filter(
    (id) => state.items.get(id)?.deleteMode === "thin",
  );
  const deleteIds = modalIds.filter(
    (id) => state.items.get(id)?.deleteMode !== "thin",
  );
  try {
    let count = 0;
    if (deleteIds.length) {
      const r = await post("/api/delete", { ids: deleteIds, mode: state.mode });
      count += r.accepted.length;
    }
    if (thinIds.length) {
      await Promise.all(
        thinIds.map((id) =>
          post("/api/thin", { id }).catch((e) => toast(e.message, true)),
        ),
      );
      count += thinIds.length;
    }
    toast(`Cleaning ${count} item${count === 1 ? "" : "s"}…`);
    for (const id of modalIds) state.selection.delete(id);
    markDirty();
  } catch (e) {
    toast("Delete failed: " + e.message, true);
  }
}

// -------------------------------------------------------- thin modal ------

function openThinModal(id) {
  const item = state.items.get(id);
  if (!item) return;
  $("#thin-name").textContent = item.name;
  $("#thin-archs").textContent =
    (item.badges && item.badges[0]) || "multiple architectures";
  $("#thin-savings").textContent = fmtBytes(item.bytes);
  $("#thin-files").textContent = item.files || 0;
  $("#thin-ack").checked = false;
  $("#thin-confirm").disabled = true;
  $("#thin-modal").dataset.id = id;
  $("#thin-modal").hidden = false;
}

$("#thin-ack").addEventListener("change", (e) => {
  $("#thin-confirm").disabled = !e.target.checked;
});
$("#thin-cancel").addEventListener("click", () => {
  $("#thin-modal").hidden = true;
});
$("#thin-modal").addEventListener("click", (e) => {
  if (e.target === $("#thin-modal")) $("#thin-modal").hidden = true;
});
$("#thin-confirm").addEventListener("click", async () => {
  const id = $("#thin-modal").dataset.id;
  $("#thin-modal").hidden = true;
  try {
    await post("/api/thin", { id });
    toast("Stripping unused architecture…");
  } catch (e) {
    toast("Strip failed: " + e.message, true);
  }
});

// ------------------------------------------------------------- tools ------

function loadToolsTab() {
  const tab = state.view.name === "tool" ? state.view.tab : null;
  if (tab === "memory") loadMemory();
  else if (tab === "uninstall") loadApps();
  else if (tab === "perf") {
    loadLoginItems();
    loadLaunchAgents();
  } else if (tab === "history") loadHistory();
  else if (tab === "settings") loadSettings();
}

// Sidebar nav routes straight to a view — no separate "Tools" mode to enter
// and back out of, and every section is reachable from every other one.
$("#nav").addEventListener("click", (e) => {
  const b = e.target.closest(".nav-item");
  if (!b) return;
  location.hash = b.dataset.nav === "overview" ? "" : "#" + b.dataset.nav;
});
window.addEventListener("resize", renderNav);

// ---- memory ----

async function loadMemory() {
  $("#mem-list").innerHTML = loadingRow();
  let data;
  try {
    data = await (await fetch("/api/memory")).json();
  } catch (e) {
    $("#mem-list").innerHTML = "";
    toast("Failed to load memory info: " + e.message, true);
    return;
  }
  renderMemory(data);
}

function renderMemory({ vm, top }) {
  if (!vm) return;
  const { total, free, active, inactive, speculative, wired, compressed } = vm;
  const segs = [
    { label: "Wired", bytes: wired, color: "var(--c1)" },
    { label: "Active", bytes: active, color: "var(--c2)" },
    { label: "Compressed", bytes: compressed, color: "var(--c3)" },
    { label: "Inactive", bytes: inactive, color: "var(--c4)" },
    { label: "Free", bytes: free + speculative, color: "var(--c-other)" },
  ];
  const bar = $("#mem-bar");
  const legend = $("#mem-legend");
  bar.innerHTML = "";
  legend.innerHTML = "";
  for (const s of segs) {
    const seg = document.createElement("div");
    seg.className = "seg";
    seg.style.width = (s.bytes / total) * 100 + "%";
    seg.style.background = s.color;
    seg.title = `${s.label} — ${fmtBytes(s.bytes)}`;
    bar.appendChild(seg);
    const chip = document.createElement("span");
    chip.className = "chip";
    chip.innerHTML =
      '<span class="swatch" style="background:' +
      s.color +
      '"></span><span></span> <span class="size"></span>';
    chip.children[1].textContent = s.label;
    chip.children[2].textContent = fmtBytes(s.bytes);
    legend.appendChild(chip);
  }
  const list = $("#mem-list");
  list.innerHTML = "";
  for (const p of top) {
    const r = document.createElement("div");
    r.className = "m-row";
    r.innerHTML = '<span class="m-name"></span><span class="m-size"></span>';
    r.querySelector(".m-name").textContent = `${p.name}  ·  pid ${p.pid}`;
    r.querySelector(".m-size").textContent = fmtBytes(p.rssBytes);
    list.appendChild(r);
  }
}

$("#mem-refresh").addEventListener("click", loadMemory);
$("#mem-purge").addEventListener("click", async () => {
  try {
    await post("/api/memory/purge", {});
    toast("Purged — inactive memory evicted.");
    setTimeout(loadMemory, 1000);
  } catch (e) {
    toast("Purge failed: " + e.message, true);
  }
});

// ---- uninstaller ----

let allApps = [];

async function loadApps() {
  $("#app-list").innerHTML = loadingRow();
  let data;
  try {
    data = await (await fetch("/api/apps")).json();
  } catch (e) {
    toast("Failed to load apps: " + e.message, true);
    return;
  }
  allApps = data.apps;
  renderApps();
}

function renderApps() {
  const q = ($("#app-search").value || "").trim().toLowerCase();
  const list = $("#app-list");
  list.innerHTML = "";
  const filtered = allApps.filter(
    (a) =>
      !q ||
      a.name.toLowerCase().includes(q) ||
      a.bundleId.toLowerCase().includes(q),
  );
  for (const a of filtered) {
    const row = document.createElement("div");
    row.className = "row";
    row.innerHTML = `
      <span class="row-spacer"></span>
      <div class="r-main"><div class="r-name"><span class="nm"></span></div><div class="r-path"></div></div>
      <div class="r-status"></div>
      <div class="r-size"></div>
      <div class="r-actions"><button class="btn btn-danger">Uninstall…</button></div>`;
    row.querySelector(".nm").textContent =
      a.name + (a.version ? " " + a.version : "");
    row.querySelector(".r-path").textContent = a.bundleId;
    row
      .querySelector("button")
      .addEventListener("click", () => openUninstallModal(a));
    row.querySelector(".row-spacer").replaceWith(iconCell(a.path, "i-box"));
    list.appendChild(row);
  }
  if (!filtered.length)
    list.innerHTML =
      '<div class="muted" style="padding:12px">No apps match.</div>';
}
$("#app-search").addEventListener("input", renderApps);

let uninstallTarget = null;

async function openUninstallModal(app) {
  uninstallTarget = app;
  $("#uninstall-name").textContent = app.name;
  $("#uninstall-list").innerHTML =
    '<div class="muted">Scanning for leftovers…</div>';
  $("#uninstall-total").textContent = "";
  $("#uninstall-ack").checked = false;
  $("#uninstall-confirm").disabled = true;
  $("#uninstall-modal").hidden = false;
  let data;
  try {
    data = await post("/api/apps/leftovers", {
      path: app.path,
      bundleId: app.bundleId,
      name: app.name,
    });
  } catch (e) {
    $("#uninstall-list").innerHTML = "";
    toast("Failed to scan leftovers: " + e.message, true);
    return;
  }
  const el = $("#uninstall-list");
  el.innerHTML = "";
  for (const i of data.items) {
    const r = document.createElement("div");
    r.className = "m-row";
    r.innerHTML = `<span class="dot dot-${i.isApp ? "risky" : "caution"}"></span><span class="m-name"></span><span class="m-size"></span>`;
    r.querySelector(".m-name").textContent =
      (i.isApp ? "App: " : "") + i.display;
    r.querySelector(".m-size").textContent = fmtBytes(i.bytes);
    el.appendChild(r);
  }
  $("#uninstall-total").textContent =
    `${fmtCount(data.items.length)} items — ${fmtBytes(data.total)}`;
}

$("#uninstall-ack").addEventListener("change", (e) => {
  $("#uninstall-confirm").disabled = !e.target.checked;
});
$("#uninstall-cancel").addEventListener("click", () => {
  $("#uninstall-modal").hidden = true;
});
$("#uninstall-modal").addEventListener("click", (e) => {
  if (e.target === $("#uninstall-modal")) $("#uninstall-modal").hidden = true;
});
$("#uninstall-confirm").addEventListener("click", async () => {
  if (!uninstallTarget) return;
  const target = uninstallTarget;
  $("#uninstall-modal").hidden = true;
  try {
    const r = await post("/api/apps/uninstall", {
      path: target.path,
      bundleId: target.bundleId,
      name: target.name,
      mode: state.mode,
    });
    toast(
      `Uninstalled ${target.name} — removed ${fmtCount(r.removed.length)} item(s).` +
        (r.errors.length ? ` ${r.errors.length} failed.` : ""),
    );
    loadApps();
  } catch (e) {
    toast("Uninstall failed: " + e.message, true);
  }
});

// ---- performance: login items & launch agents ----

async function loadLoginItems() {
  $("#li-list").innerHTML = loadingRow();
  let data;
  try {
    data = await (await fetch("/api/loginitems")).json();
  } catch (e) {
    $("#li-list").innerHTML = "";
    toast("Failed to load login items: " + e.message, true);
    return;
  }
  const list = $("#li-list");
  list.innerHTML = "";
  if (!data.items.length) {
    list.innerHTML = '<div class="muted" style="padding:8px">None found.</div>';
    return;
  }
  for (const { name, path } of data.items) {
    const row = document.createElement("div");
    row.className = "row";
    row.innerHTML = `
      <span class="row-spacer"></span>
      <div class="r-main"><div class="r-name"><span class="nm"></span></div></div>
      <div class="r-status"></div>
      <div class="r-size"></div>
      <div class="r-actions"><button class="btn">Remove</button></div>`;
    row.querySelector(".nm").textContent = name;
    row.querySelector(".row-spacer").replaceWith(iconCell(path, "i-box"));
    row.querySelector("button").addEventListener("click", async () => {
      try {
        await post("/api/loginitems/remove", { name });
        toast(`Removed "${name}" from login items.`);
        loadLoginItems();
      } catch (e) {
        toast("Failed: " + e.message, true);
      }
    });
    list.appendChild(row);
  }
}

async function loadLaunchAgents() {
  $("#la-list").innerHTML = loadingRow();
  let data;
  try {
    data = await (await fetch("/api/launchagents")).json();
  } catch (e) {
    $("#la-list").innerHTML = "";
    toast("Failed to load launch agents: " + e.message, true);
    return;
  }
  const list = $("#la-list");
  list.innerHTML = "";
  if (!data.items.length) {
    list.innerHTML = '<div class="muted" style="padding:8px">None found.</div>';
    return;
  }
  for (const it of data.items) {
    const row = document.createElement("div");
    row.className = "row";
    row.innerHTML = `
      <span class="row-spacer"></span>
      <div class="r-main"><div class="r-name"><span class="nm"></span></div><div class="r-path"></div></div>
      <div class="r-status"></div>
      <div class="r-size"></div>
      <div class="r-actions"><button class="btn"></button></div>`;
    row.querySelector(".nm").textContent = it.label;
    row.querySelector(".r-path").textContent = it.program || "";
    row.querySelector(".r-status").textContent = it.disabled
      ? "disabled"
      : it.running
        ? "running"
        : "not running";
    row.querySelector(".row-spacer").replaceWith(iconCell(it.appPath, "i-bot"));
    const btn = row.querySelector(".r-actions button");
    btn.textContent = it.disabled ? "Enable" : "Disable";
    if (!it.disabled) btn.classList.add("btn-danger");
    btn.addEventListener("click", async () => {
      try {
        await post("/api/launchagents/toggle", {
          file: it.file,
          enable: it.disabled,
        });
        toast(`${it.disabled ? "Enabled" : "Disabled"} ${it.label}`);
        loadLaunchAgents();
      } catch (e) {
        toast("Failed: " + e.message, true);
      }
    });
    list.appendChild(row);
  }
}

$("#run-network").addEventListener("click", async (e) => {
  e.target.disabled = true;
  try {
    await post("/api/maintenance/network", {});
    toast("Network services reset.");
  } catch (err) {
    toast("Failed: " + err.message, true);
  }
  e.target.disabled = false;
});

// ---- status ----

// "2h 15m" / "45m" — AvgTimeToFull/Empty come through in whole minutes.
function fmtMinutes(m) {
  if (!m) return null;
  const h = Math.floor(m / 60);
  return h ? `${h}h ${m % 60}m` : `${m}m`;
}

function renderBattery(b) {
  // Desktops report no AppleSmartBattery node at all — hide the whole block
  // rather than showing a row of em-dashes.
  $("#st-batt-grid").hidden = !b;
  $("#st-batt-empty").hidden = !!b;
  if (!b) {
    $("#st-batt-sub").textContent = "";
    return;
  }

  $("#st-batt-pct").textContent = b.percent + "%";
  $("#st-batt-bar").style.transform =
    `scaleX(${Math.min(100, b.percent) / 100})`;
  $("#st-batt-bar")
    .closest(".s-bar-wrap")
    .classList.toggle("charging", !!b.charging);

  const state = b.charging
    ? "charging"
    : b.pluggedIn
      ? b.fullyCharged
        ? "charged"
        : "on AC"
      : "on battery";
  $("#st-batt-state").textContent = `(${state})`;

  const eta = fmtMinutes(b.minutesRemaining);
  const parts = [];
  if (eta) parts.push(b.charging ? `${eta} until full` : `${eta} remaining`);
  if (b.currentCapacity && b.designCapacity)
    parts.push(`${b.currentCapacity} / ${b.designCapacity} mAh`);
  if (b.failure) parts.push("service recommended");
  $("#st-batt-sub").textContent = parts.join(" · ") || state;

  if (typeof b.health === "number") {
    $("#st-batt-health").textContent = b.health.toFixed(1) + "%";
    $("#st-batt-health-bar").style.transform =
      `scaleX(${Math.min(100, b.health) / 100})`;
  }
  $("#st-batt-cycles").textContent = b.cycleCount ?? "—";
  $("#st-batt-temp").textContent =
    typeof b.temperature === "number" ? b.temperature.toFixed(1) + " °C" : "—";
}

// The limit card only makes sense if the helper found a charge-gate key on
// this Mac — on hardware without one there is nothing to control, so show
// why rather than a slider that silently does nothing.
let limitDirty = false;
function renderCharge(c) {
  const card = $("#st-limit-card");
  if (!c) {
    card.hidden = true;
    return;
  }
  card.hidden = false;

  const usable = c.capability && c.capability !== "none";
  $("#st-limit-range").disabled = !usable;
  $("#st-limit-num").disabled = !usable;
  $("#st-limit-apply").disabled = !usable;

  $("#st-sail").disabled = !usable;

  // Don't yank the controls out from under someone mid-drag.
  if (!limitDirty) {
    const v = c.enabled ? c.limit : 100;
    $("#st-limit-range").value = v;
    $("#st-limit-num").value = v;
    if (c.hysteresis) $("#st-sail").value = String(c.hysteresis);
  }

  $("#st-stale").hidden = !c.stale;

  // The gate can only stop charging, never reverse it — so sitting above the
  // limit (set after already charging past it) needs force-discharge, and
  // that's the only situation worth offering it in.
  const canDischarge =
    usable && c.enabled && c.pluggedIn && c.soc > c.limit && c.soc > 20;
  $("#st-discharge-row").hidden = !(canDischarge || c.discharging);
  $("#st-discharge-toggle").textContent = c.discharging
    ? "Stop discharging"
    : "Discharge to limit";
  $("#st-discharge-state").textContent = c.discharging
    ? `Draining to ${c.limit}% — running off battery while plugged in.`
    : `At ${c.soc}%, above your ${c.limit}% limit — drain down to it?`;

  if (!usable) {
    $("#st-limit-state").textContent =
      "Charge limiting is not supported on this Mac.";
  } else if (!c.enabled) {
    $("#st-limit-state").textContent = "Off — charging to 100%.";
  } else {
    $("#st-limit-state").textContent = c.gateClosed
      ? `Limiting to ${c.limit}% — charging paused at ${c.soc}%.`
      : `Limiting to ${c.limit}% — charging allowed (${c.soc}%).`;
  }
}

// Apple Silicon has no "stop at N%" register — the limit is a polling loop in
// a root LaunchDaemon. Without it installed the slider records a preference
// that nothing acts on, so say that plainly rather than implying it works.
function renderChargeDaemon(state) {
  const running = state === "running";
  $("#st-daemon-toggle").textContent = running
    ? "Remove service"
    : "Install service";
  $("#st-daemon-state").textContent = running
    ? "Enforcement service running."
    : "Enforcement service not installed — the limit will not be applied.";
  $("#st-daemon-state").style.color = running ? "" : "var(--warn, #e0a03a)";
}

// Two mechanisms, deliberately: the SMC gate is precise and does sailing but
// needs our daemon alive; the native limit is coarse but kernel-level and
// survives lid-close. Setting both means neither one's weakness is exposed.
function renderNative(native, limit) {
  const el = $("#st-native-state");
  if (!el) return;
  if (!native || !native.steps) {
    el.textContent = "";
    return;
  }

  const target = Number(limit);
  if (!native.steps.includes(target)) {
    el.textContent = `macOS backup limit unavailable at ${target}% (it supports ${native.steps.join("/")}%). SMC gate only.`;
    return;
  }
  const ready = native.available.includes(target);
  const setup = $("#st-native-setup");

  // macOS exposes no way to *read* its own charge limit, so we can't tell
  // whether it's actually in sync — only whether we have the means to set it.
  // Hence "press Apply" rather than claiming a state we can't verify.
  el.textContent = ready
    ? `macOS backup limit available for ${target}% — Apply sets it too, so the limit holds through sleep and lid-close. It can take up to a minute to show in the menu bar.`
    : `The macOS limit for ${target}% isn't set up yet — Apply will still enforce ${target}% via Owl Cleaner.`;

  if (setup) {
    setup.hidden = ready;
    const missing = native.steps.filter((s) => !native.available.includes(s));
    $("#st-setup-missing").textContent =
      missing.length === native.steps.length
        ? "none created yet"
        : `missing ${missing.join(", ")}%`;
    $("#st-setup-name").textContent = `${native.prefix}${target}`;
  }
}

function renderStatus({
  cpu,
  vm,
  disk,
  net,
  battery,
  charge,
  chargeDaemon,
  native,
}) {
  renderBattery(battery);
  renderCharge(charge);
  if (chargeDaemon) renderChargeDaemon(chargeDaemon);
  if (native && charge)
    renderNative(native, charge.enabled ? charge.limit : 100);
  if (typeof cpu === "number") {
    $("#st-cpu").textContent = cpu.toFixed(1) + "%";
    $("#st-cpu-bar").style.transform = `scaleX(${Math.min(100, cpu) / 100})`;
  }
  if (vm) {
    const used = vm.total - vm.free - vm.speculative;
    const pct = (used / vm.total) * 100;
    $("#st-mem").textContent = `${fmtBytes(used)} / ${fmtBytes(vm.total)}`;
    $("#st-mem-bar").style.transform = `scaleX(${pct / 100})`;
  }
  if (disk) {
    const used = disk.total - disk.free;
    const pct = (used / disk.total) * 100;
    $("#st-disk").textContent = `${fmtBytes(used)} / ${fmtBytes(disk.total)}`;
    $("#st-disk-bar").style.transform = `scaleX(${pct / 100})`;
  }
  if (net) {
    $("#st-net-iface").textContent = `(${net.iface})`;
    $("#st-net").textContent =
      `↓ ${fmtRate(net.rxBps)}/s   ↑ ${fmtRate(net.txBps)}/s`;
  } else {
    $("#st-net-iface").textContent = "";
    $("#st-net").textContent = "measuring…";
  }
}

// Range and number field are two views of one value; keep them in sync and
// flag the pair dirty so live status polls stop overwriting the user's edit.
// Snap to 5% so our target can always mirror into the native limit, which
// only accepts 80/85/90/95/100.
for (const id of ["#st-limit-range", "#st-limit-num"]) {
  $(id).addEventListener("input", (e) => {
    limitDirty = true;
    const raw = Math.min(100, Math.max(20, Number(e.target.value) || 80));
    const v = Math.round(raw / 5) * 5;
    $("#st-limit-range").value = v;
    $("#st-limit-num").value = v;
  });
}

$("#st-limit-apply").addEventListener("click", async (e) => {
  const limit = Number($("#st-limit-num").value);
  e.target.disabled = true;
  try {
    const r = await post("/api/charge-limit", {
      limit,
      sailBand: Number($("#st-sail").value),
    });
    limitDirty = false;
    renderCharge(r.charge);
    if (r.native) renderNative(r.native, limit);
    // The SMC gate applies instantly; the macOS limit goes through Shortcuts
    // and lags by up to a minute, which reads as "it didn't work" unless said.
    toast(
      limit >= 100
        ? "Charge limiting turned off."
        : r.nativeResult === "set"
          ? `Charge limit set to ${limit}%. The macOS limit may take a minute to update.`
          : `Charge limit set to ${limit}%.`,
    );
  } catch (err) {
    toast("Failed: " + err.message, true);
  }
  e.target.disabled = false;
});

$("#st-discharge-toggle").addEventListener("click", async (e) => {
  const on = e.target.textContent.startsWith("Discharge");
  e.target.disabled = true;
  try {
    const r = await post("/api/charge-discharge", { on });
    renderCharge(r.charge);
    toast(on ? "Discharging to the limit." : "Discharge stopped.");
  } catch (err) {
    toast("Failed: " + err.message, true);
  }
  e.target.disabled = false;
});

$("#st-stale-fix").addEventListener("click", async (e) => {
  e.target.disabled = true;
  try {
    const r = await post("/api/charge-restore", {});
    renderCharge(r.charge);
    toast("Charging re-enabled.");
  } catch (err) {
    toast("Failed: " + err.message, true);
  }
  e.target.disabled = false;
});

$("#st-daemon-toggle").addEventListener("click", async (e) => {
  const install = e.target.textContent.startsWith("Install");
  e.target.disabled = true;
  try {
    const r = await post("/api/charge-daemon", { install });
    renderChargeDaemon(r.daemon);
    renderCharge(r.charge);
    toast(
      install
        ? "Charge-limit service installed."
        : "Service removed — charging re-enabled.",
    );
  } catch (err) {
    toast("Failed: " + err.message, true);
  }
  e.target.disabled = false;
});

// Always-visible CPU/network glance in the sidebar — the Status pane has the
// full detail, this is the "is anything hammering my Mac right now" glance.
function renderMenuStats({ cpu, net }) {
  if (typeof cpu === "number") $("#ms-cpu").textContent = cpu.toFixed(0) + "%";
  $("#ms-net").textContent = net
    ? `${net.iface} ↓${fmtRate(net.rxBps)}/s`
    : "—";
}

// ---- history ----

async function loadHistory() {
  $("#history-list").innerHTML = loadingRow();
  let data;
  try {
    data = await (await fetch("/api/history")).json();
  } catch (e) {
    $("#history-list").innerHTML = "";
    toast("Failed to load history: " + e.message, true);
    return;
  }
  const list = $("#history-list");
  list.innerHTML = "";
  if (!data.items.length) {
    list.innerHTML =
      '<div class="muted" style="padding:8px">No operations logged yet.</div>';
    return;
  }
  for (const it of data.items) {
    const r = document.createElement("div");
    r.className = "m-row";
    const ok = it.ok !== false;
    const when = new Date(it.time).toLocaleString();
    const label = historyLabel(it);
    r.innerHTML = `<span class="dot dot-${ok ? "safe" : "risky"}"></span><span class="m-name"></span><span class="m-size"></span>`;
    r.querySelector(".m-name").textContent = `${when} — ${label}`;
    r.querySelector(".m-size").textContent = it.bytes
      ? fmtBytes(it.bytes)
      : ok
        ? ""
        : it.error || "failed";
    list.appendChild(r);
  }
}

const MAINTENANCE_LABELS = {
  lsregister: "Rebuilt Launch Services database",
  fontcache: "Rebuilt font cache",
  network: "Reset network services",
  dock: "Refreshed Finder & Dock",
  difflogs: "Cleaned diagnostic & crash logs",
  spotlight: "Rebuilt Spotlight index",
};

function historyLabel(it) {
  switch (it.action) {
    case "delete":
      return `Deleted ${it.name} (${it.mode})`;
    case "thin":
      return `Stripped architecture from ${it.name}`;
    case "uninstall":
      return `Uninstalled ${it.name}`;
    case "memory-purge":
      return "Purged inactive memory";
    case "loginitem-remove":
      return `Removed login item "${it.name}"`;
    case "launchagent-toggle":
      return `${it.enable ? "Enabled" : "Disabled"} launch agent ${it.file}`;
    case "maintenance":
      return MAINTENANCE_LABELS[it.op] || it.op;
    default:
      return it.action;
  }
}

$("#history-refresh").addEventListener("click", loadHistory);

// ---- settings ----
//
// This pane owns settings.json and nothing else. The clipboard panel and the
// break overlay are native; they watch the file and react. Saves are debounced
// and fire on change, so there's no Save button to forget to press.

// [element id, settings path]. One table drives load, save and the range/number
// pairing — adding a setting means adding a row here and a control in the HTML.
const SETTING_FIELDS = [
  ["cb-enabled", "clipboard", "enabled"],
  ["cb-history", "clipboard", "historySize"],
  ["cb-page", "clipboard", "pageSize"],
  ["cb-concealed", "clipboard", "ignoreConcealed"],
  ["cb-private", "clipboard", "ignorePrivateBrowsing"],
  ["cb-autopaste", "clipboard", "autoPaste"],
  ["br-enabled", "breaks", "enabled"],
  ["br-interval", "breaks", "intervalMinutes"],
  ["br-duration", "breaks", "durationSeconds"],
  ["br-skippable", "breaks", "skippable"],
  ["br-idle", "breaks", "pauseWhenIdle"],
  ["br-alldisplays", "breaks", "allDisplays"],
  ["br-message", "breaks", "customMessage"],
];

let settingsLoaded = false;
// Not in SETTING_FIELDS: a list of bundle ids has no single input to read.
let excludedApps = [];
let appNames = null; // bundleId -> display name, loaded once

function renderExcluded() {
  const box = $("#cb-excluded");
  box.innerHTML = "";
  if (!excludedApps.length) {
    box.innerHTML = '<span class="sub">Nothing excluded.</span>';
    return;
  }
  for (const id of excludedApps) {
    const chip = document.createElement("button");
    chip.className = "chip active";
    chip.type = "button";
    // Fall back to the bundle id when the app isn't installed any more —
    // an uninstall shouldn't silently drop the exclusion.
    chip.textContent = (appNames && appNames[id]) || id;
    chip.title = "Remove " + id;
    chip.innerHTML += ' <svg class="i"><use href="#i-x"/></svg>';
    chip.addEventListener("click", () => {
      excludedApps = excludedApps.filter((x) => x !== id);
      renderExcluded();
      saveSettings();
    });
    box.appendChild(chip);
  }
}

async function loadAppChoices() {
  if (appNames) return;
  let apps = [];
  // /api/apps/all, not /api/apps — the latter is the uninstaller's list and
  // omits /System/Applications, so Safari was missing from the picker.
  try {
    apps = (await (await fetch("/api/apps/all")).json()).apps || [];
  } catch {
    return;
  }
  appNames = {};
  const sel = $("#cb-exclude-add");
  const seen = new Set();
  for (const a of apps) {
    if (!a.bundleId || seen.has(a.bundleId)) continue;
    seen.add(a.bundleId);
    appNames[a.bundleId] = a.name;
    const o = document.createElement("option");
    o.value = a.bundleId;
    o.textContent = a.name;
    sel.appendChild(o);
  }
  renderExcluded();
}

function readSetting(el) {
  if (el.type === "checkbox") return el.checked;
  if (el.type === "number") return Number(el.value);
  return el.value;
}

function writeSetting(el, v) {
  if (el.type === "checkbox") el.checked = !!v;
  else el.value = v;
  // Keep the twin range slider in step with the number input.
  const range = $("#" + el.id + "-range");
  if (range) range.value = v;
}

async function loadSettings() {
  let data;
  try {
    data = await (await fetch("/api/settings")).json();
  } catch (e) {
    toast("Failed to load settings: " + e.message, true);
    return;
  }

  for (const [id, section, key] of SETTING_FIELDS)
    writeSetting($("#" + id), data.settings[section][key]);

  excludedApps = data.settings.clipboard.excludedApps || [];
  renderExcluded();
  loadAppChoices(); // async, re-renders the chips with real names when done

  const { count, pinned, bytes, accessibility, running } = data.clipboard;
  $("#cb-stats").textContent = count
    ? `${fmtCount(count)} item${count === 1 ? "" : "s"} remembered · ${fmtCount(pinned)} pinned · ${fmtBytes(bytes)} on disk`
    : "Nothing remembered yet.";
  // Only warn when we actually know: running in a plain browser there is no
  // native side to have a permission in the first place.
  $("#cb-ax").hidden = !(
    running &&
    data.settings.clipboard.autoPaste &&
    !accessibility
  );

  // Only offer the CopyClip import when there's actually something to import.
  const cc = data.copyclip || { present: false };
  $("#cb-copyclip-card").hidden = !cc.present;
  if (cc.present) {
    $("#cb-copyclip-desc").textContent =
      `Found a CopyClip 2 history on this Mac (${fmtBytes(cc.bytes)}). Merges into your history — ` +
      "nothing is removed or overwritten, and pinned items carry over.";
  }

  settingsLoaded = true;
}

let saveTimer = null;
function saveSettings() {
  // Guard against the change events fired while loadSettings() populates the
  // controls — those would POST the values straight back.
  if (!settingsLoaded) return;
  clearTimeout(saveTimer);
  saveTimer = setTimeout(async () => {
    const payload = { clipboard: {}, breaks: {} };
    for (const [id, section, key] of SETTING_FIELDS)
      payload[section][key] = readSetting($("#" + id));
    payload.clipboard.excludedApps = excludedApps;
    try {
      const { settings } = await post("/api/settings", { settings: payload });
      // Echo back the clamped values so an out-of-range number visibly snaps
      // instead of silently disagreeing with what was saved — but never touch
      // the field being typed in, or a mid-word save rewrites it underneath
      // the cursor ("25" clamped to 10 while reaching for "250").
      for (const [id, section, key] of SETTING_FIELDS) {
        const el = $("#" + id);
        if (el === document.activeElement) continue;
        writeSetting(el, settings[section][key]);
      }
      // Silence looked identical to failure, which is how "it isn't saving"
      // becomes impossible to tell apart from "it saved and I can't see it".
      const mark = $("#cb-saved");
      mark.textContent = "Saved " + new Date().toLocaleTimeString();
      mark.hidden = false;
    } catch (e) {
      toast("Could not save settings: " + e.message, true);
    }
  }, 350);
}

for (const [id] of SETTING_FIELDS) {
  const el = $("#" + id);
  el.addEventListener("change", saveSettings);
  // Text and number fields also save while typing. `change` alone fires only
  // on blur, so typing a value and then quitting the app — or closing the
  // window without clicking away first — silently lost it.
  if (el.type === "text" || el.type === "number")
    el.addEventListener("input", saveSettings);
  const range = $("#" + id + "-range");
  if (range) {
    range.addEventListener("input", () => {
      el.value = range.value;
    });
    range.addEventListener("change", () => {
      el.value = range.value;
      saveSettings();
    });
  }
}

$("#cb-exclude-add").addEventListener("change", (e) => {
  const id = e.target.value;
  e.target.value = ""; // snap back to the "Add an app…" placeholder
  if (!id || excludedApps.includes(id)) return;
  excludedApps.push(id);
  renderExcluded();
  saveSettings();
});

// These three hand off to the native side — it owns the encryption key and is
// the only part that can put a save/open panel on screen.
const clipRequest = (kind, msg) => async () => {
  try {
    await post("/api/clipboard/request", { kind });
    toast(msg);
  } catch (e) {
    toast("Failed: " + e.message, true);
  }
};
$("#cb-export").addEventListener(
  "click",
  clipRequest("export", "Choose where to save…"),
);
$("#cb-import").addEventListener(
  "click",
  clipRequest("import", "Choose a file to import…"),
);
$("#cb-copyclip").addEventListener("click", async () => {
  await clipRequest("copyclip", "Importing from CopyClip 2…")();
  setTimeout(loadSettings, 2500); // refresh the item count once it lands
});

$("#cb-ax-open").addEventListener("click", () =>
  post("/api/settings/accessibility").catch((e) => toast(e.message, true)),
);
$("#cb-clear").addEventListener("click", async () => {
  try {
    await post("/api/clipboard/clear");
    toast("Clipboard history cleared (pinned items kept)");
    // The native side clears asynchronously off its file watcher; re-read once
    // it has had a moment rather than showing a stale count.
    setTimeout(loadSettings, 800);
  } catch (e) {
    toast("Could not clear history: " + e.message, true);
  }
});

// ------------------------------------------------------------- wire up ----

$("#scan-btn").addEventListener("click", () => {
  if (state.scan.status === "scanning")
    post("/api/scan/cancel").catch((e) => toast(e.message, true));
  else post("/api/scan/start").catch((e) => toast(e.message, true));
});
$("#hero-scan").addEventListener("click", () =>
  post("/api/scan/start").catch((e) => toast(e.message, true)),
);
$("#fda-open").addEventListener("click", () =>
  post("/api/settings/fda").catch((e) => toast(e.message, true)),
);
$("#fda-dismiss").addEventListener("click", () => {
  state.fdaDismissed = true;
  sessionStorage.setItem("cleaner-fda-dismissed", "1");
  markDirty();
});
$("#fda-lock").addEventListener("click", () => {
  state.fdaDismissed = false;
  sessionStorage.removeItem("cleaner-fda-dismissed");
  markDirty();
  window.scrollTo({ top: 0, behavior: "smooth" });
});

$("#search").addEventListener("input", (e) => {
  state.filters.q = e.target.value.trim();
  markDirty();
});
$("#min-size").addEventListener("change", (e) => {
  state.filters.minBytes = Number(e.target.value);
  markDirty();
});
$("#sort").addEventListener("change", (e) => {
  state.sort = e.target.value;
  markDirty();
});

$("#detail-back").addEventListener("click", closeGroup);

document.addEventListener("keydown", (e) => {
  if (e.key === "Escape" && !$("#modal").hidden) {
    $("#modal").hidden = true;
    return;
  }
  if (e.key === "Escape" && !$("#thin-modal").hidden) {
    $("#thin-modal").hidden = true;
    return;
  }
  if (e.key === "Escape" && !$("#uninstall-modal").hidden) {
    $("#uninstall-modal").hidden = true;
    return;
  }
  if (
    e.key === "Escape" &&
    state.view.name === "group" &&
    !["INPUT", "SELECT", "TEXTAREA"].includes(document.activeElement.tagName)
  ) {
    closeGroup();
    return;
  }
  if (
    e.key === "/" &&
    !["INPUT", "SELECT", "TEXTAREA"].includes(document.activeElement.tagName)
  ) {
    e.preventDefault();
    $("#search").focus();
  }
});

for (const chip of document.querySelectorAll(".chip[data-safety]")) {
  chip.addEventListener("click", () => {
    const s = chip.dataset.safety;
    state.filters.safety = state.filters.safety === s ? null : s;
    markDirty();
  });
}

function selectAllSafe() {
  for (const i of visibleItems()) {
    // permanentOnly (Trash) never joins bulk-safe: emptying it is irreversible.
    // noTotal items live inside a build dir that gets selected anyway.
    // in the detail view, only the group being looked at is affected
    if (state.view.name === "group" && i.group !== state.view.id) continue;
    if (
      i.safety === "safe" &&
      selectable(i) &&
      !i.permanentOnly &&
      !i.noTotal &&
      !(i.badges || []).includes("active project")
    )
      state.selection.add(i.id);
  }
  markDirty();
}
$("#select-safe").addEventListener("click", selectAllSafe);
$("#detail-safe").addEventListener("click", selectAllSafe);
$("#select-none").addEventListener("click", () => {
  state.selection.clear();
  markDirty();
});
$("#clean-selected-top").addEventListener("click", () =>
  openModal([...state.selection]),
);
$("#detail-clean-selected").addEventListener("click", () =>
  openModal([...state.selection]),
);
$("#sel-clear").addEventListener("click", () => {
  state.selection.clear();
  markDirty();
});
$("#sel-clean").addEventListener("click", () =>
  openModal([...state.selection]),
);

connect();
// hashchange only fires on a change — a cold load (or reload) that's already
// deep-linked into a tool pane needs its data fetched once up front too.
if (viewFromHash().name === "tool") loadToolsTab();
