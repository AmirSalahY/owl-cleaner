// Classification policy: turns a scanned item into the four things the UI
// actually needs to know — which surface it belongs on (`tier`), which endpoint
// applies (`action`), whether to pre-tick it (`autoSelect`), and why not
// (`blockers`).
//
// The load-bearing invariant: **`tier` is a pure function of catalog data and
// never changes at runtime.** If a live signal (a running app, a freshly
// touched cache) could move an item between tiers, a row would jump between
// panes mid-scan — and the SSE `items` protocol is a keyed merge with no "moved
// collection" event, so the client would have to diff tiers and re-home rows.
// Everything volatile lives in `autoSelect`/`blockers` instead, which are free
// to flip on every update.
//
// Pure and dependency-free on purpose, so it can be unit-tested without a scan.

export const ACTIVE_PROJECT_DAYS = 30; // build dir counts as "in use"
export const STALE_DOWNLOAD_DAYS = 90; // Downloads leftovers grouping

// ---------------------------------------------------------- annotations ----
// These are expressed as patterns over the home-relative `display` path rather
// than as a `regenKind:`/`alwaysCold:` opt on each of the ~164 catalog entries.
// One reviewable table beats 60 scattered edits to a 2000-line file, it cannot
// drift out of sync with itself, and it automatically covers the dynamically
// enumerated sweeps (Electron, Chromium, sandbox) that have no T(...) call to
// annotate in the first place. An explicit opt on an item still wins.

// The one kind that can carry a truthful, self-maintaining byte count: what
// comes back is a re-download of exactly what we measured.
export const REDOWNLOAD = [
  /^~\/\.gradle\/(caches|wrapper\/dists|jdks)/,
  /^~\/\.m2\/(repository|wrapper)/,
  /^~\/\.(npm|yarn|pnpm-store|bun|cargo|pub-cache|cocoapods|gem)(\/|$)/,
  /^~\/Library\/pnpm\/store/,
  /^~\/Library\/Caches\/(pip|uv|Homebrew|CocoaPods|ms-playwright|deno)/,
  /^~\/(go\/pkg\/mod|\.rustup)/,
  /^~\/\.(ollama|cache\/huggingface|cache\/torch|cache\/whisper|lmstudio)/,
  /^~\/\.vagrant\.d\/boxes/,
  /^~\/\.pulumi\/plugins/,
  /^~\/Library\/Caches\/(pypoetry|electron|electron-builder|Yarn)/,
  /^~\/\.(poetry|electron|electron-gyp|node-gyp)(\/|$)/,
  /modules-2/,
  /\/(node_modules|Pods|Carthage|vendor|\.venv)(\/|$)/,
];

// Regenerated locally with no network: the cost is CPU, not bandwidth.
export const REBUILD = [
  /DerivedData/,
  /\/(build|target|\.next|\.dart_tool|\.gradle)(\/|$)/,
];

const matchAny = (list, str) => !!str && list.some((re) => re.test(str));

/** regenKind inferred from the path, when the catalog didn't state one. */
export function inferRegenKind(item) {
  const d = item.display;
  if (matchAny(REDOWNLOAD, d)) return "redownload";
  if (matchAny(REBUILD, d)) return "rebuild";
  return null;
}

/** Days since `mtimeMs`, or null when unknown. */
export function ageInDays(mtimeMs, now = Date.now()) {
  if (!mtimeMs || mtimeMs <= 0) return null;
  return Math.max(0, (now - mtimeMs) / 86400000);
}

/**
 * Which surface the item belongs on. Catalog data only — see the invariant above.
 *   reclaim — pure cache; deleting costs nothing but a slower next run
 *   cost    — re-downloadable or rebuildable; costs time, bandwidth or minor state
 *   owned   — your data, or root-owned. Shown with its size, never with a checkbox.
 */
export function tierFor(item) {
  if (item.displayOnly) return "owned";
  if (item.safety === "risky") return "owned";
  if (item.safety === "caution") return "cost";
  return "reclaim";
}

export function actionFor(item) {
  if (tierFor(item) === "owned") return "report";
  if (item.deleteMode === "thin") return "thin";
  return "delete";
}

const TERMINAL = ["deleting", "deleted", "gone", "missing"];

/**
 * Machine-readable reasons this item is not pre-ticked. Rebuilt from scratch on
 * every call — `classify` runs repeatedly as sizes and app state land, so
 * appending would accumulate duplicates.
 */
export function blockersFor(item, ctx = {}) {
  const out = [];
  const tier = tierFor(item);

  if (tier === "owned") out.push("owned");
  if (item.needs === "fda" && !ctx.fda) out.push("needs-fda");
  if (item.runningApp) out.push("app-running");
  if (item.denied > 0 || item.error) out.push("unreadable");
  if (TERMINAL.includes(item.status)) out.push("terminal");

  // The three the native UI was missing entirely, enforced here so a stale or
  // buggy client cannot pre-tick them either.
  if (item.permanentOnly) out.push("is-trash");
  if (item.dupNewest) out.push("keep-newest");
  if (item.noTotal) out.push("counted-elsewhere");
  // The user's own "never suggest this" list.
  if (item.ignored) out.push("ignored");

  const badges = item.badges || [];
  if (badges.some((b) => /^pinned/i.test(b))) out.push("pinned");
  if (item.activeProject || badges.includes("active project"))
    out.push("active-project");

  // Deliberately NOT gated on age or size.
  //
  // An earlier cut blocked auto-selection on "touched in the last COLD_DAYS"
  // and "smaller than FLOOR_BYTES". Measured against a real home directory
  // that left 17.5 GB of reclaimable cache with only 0.1 GB pre-selected —
  // pressing Clean would have freed 100 MB out of 17 GB, which is exactly the
  // uselessness this rework set out to fix.
  //
  // The reasoning was wrong, not just the constants: for the reclaim tier
  // (safety "safe" — regenerated automatically, costing nothing but a slower
  // next run) neither recency nor size is a risk signal. A cache written an
  // hour ago is no more dangerous to delete than a year-old one; it just
  // refills sooner. The real hazard is an app writing to it right now, and
  // that is `app-running` above.
  //
  // Age stays valuable, but as *information* for the cost tier — where the
  // user decides by hand and "untouched 11 months" is what settles it — and as
  // a sort key. See ageDays on the wire.

  return out;
}

/**
 * Regeneration cost. `redownload` is the only kind that can carry a truthful,
 * self-maintaining number: what comes back is a re-fetch of exactly what we
 * measured. Everything else would be a hand-authored constant that rots, so it
 * stays null and the UI falls back to the prose `regen` string.
 */
export function regenFor(item) {
  const tier = tierFor(item);
  const kind =
    item.regenKind ||
    inferRegenKind(item) ||
    // The fallback must never *claim* a download. An earlier cut defaulted the
    // whole cost tier to "redownload", which then assigned every unannotated
    // item its full size as regenBytes — so duplicate movies, orphaned app
    // leftovers and Zoom recordings were all reported as "will be
    // re-downloaded". On a real machine the cost tier is tens of GB, so the
    // confirmation dialog's re-download figure was dominated by files that
    // nothing will ever fetch again, and unticking the genuine caches barely
    // moved it. "unknown" makes no numeric claim and lets the UI fall back to
    // the per-entry prose in `regen`, which is accurate.
    (tier === "owned" ? "loss" : tier === "reclaim" ? "rebuild" : "unknown");

  let bytes = null;
  // Only an explicitly annotated or path-inferred re-download may assert a
  // byte count, because only there is "what comes back" the same as what we
  // measured.
  if (kind === "redownload") bytes = item.sized ? item.bytes : null;
  else if (kind === "free") bytes = 0;

  return { regenKind: kind, regenBytes: bytes };
}

/**
 * Idempotent: assigns tier/action/blockers/autoSelect/regen onto the item and
 * reports whether anything actually changed, so callers can skip emitting an
 * SSE update that would only churn the 10 Hz coalescer.
 */
export function classify(item, ctx = {}) {
  const before =
    item.tier +
    "|" +
    item.action +
    "|" +
    item.autoSelect +
    "|" +
    (item.blockers || []).join(",") +
    "|" +
    item.regenKind +
    "|" +
    item.regenBytes;

  item.tier = tierFor(item);
  item.action = actionFor(item);
  item.blockers = blockersFor(item, ctx);
  item.autoSelect = item.tier === "reclaim" && item.blockers.length === 0;

  const { regenKind, regenBytes } = regenFor(item);
  item.regenKind = regenKind;
  item.regenBytes = regenBytes;

  const after =
    item.tier +
    "|" +
    item.action +
    "|" +
    item.autoSelect +
    "|" +
    item.blockers.join(",") +
    "|" +
    item.regenKind +
    "|" +
    item.regenBytes;

  return before !== after;
}
