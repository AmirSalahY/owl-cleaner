// Which app owns a cleanable path, so the cleaner can say "Quit Chrome first"
// instead of silently deleting a live app's state.
//
// Pattern-first by design: most catalog paths already contain a bundle id
// (~/Library/Containers/<id>, ~/Library/Caches/<id>, Group Containers/<team>.<id>),
// so extraction covers the bulk with zero per-entry annotation. Explicit
// `owner:` opts in categories.js are only for the paths no pattern can reach
// (Docker, simulators, ~/.claude, JetBrains).

import path from "node:path";
import { HOME, FRIENDLY, prettyName } from "./categories.js";

const LIB = path.join(HOME, "Library");

// Directories whose immediate child is a bundle id.
const BUNDLE_ID_PARENTS = [
  path.join(LIB, "Containers"),
  path.join(LIB, "Caches"),
  path.join(LIB, "HTTPStorages"),
  path.join(LIB, "WebKit"),
  path.join(LIB, "Saved Application State"),
];

const GROUP_PARENTS = [
  path.join(LIB, "Group Containers"),
  path.join(LIB, "Containers"),
];

const REVERSE_DNS = /^[a-z0-9-]+(\.[a-z0-9-]+){1,}$/i;

function childSegment(p, parent) {
  if (p !== parent && !p.startsWith(parent + path.sep)) return null;
  const rest = p.slice(parent.length + 1);
  if (!rest) return null;
  return rest.split(path.sep)[0];
}

/**
 * "6N38VWS5BX.ru.keepcoder.Telegram" -> "ru.keepcoder.Telegram"
 * "group.net.whatsapp.WhatsApp.shared" -> "net.whatsapp.WhatsApp.shared"
 * This is what makes the sandboxed messaging apps resolve to a real owner.
 */
function stripGroupPrefix(seg) {
  if (seg.startsWith("group.")) return seg.slice("group.".length);
  const m = seg.match(/^[A-Z0-9]{10}\.(.+)$/);
  return m ? m[1] : seg;
}

function named(bundleId, extra = {}) {
  return {
    bundleId,
    // prettyName appends the raw id for item titles; an owner is just a name.
    name: prettyName(bundleId).replace(` (${bundleId})`, ""),
    ...extra,
  };
}

/**
 * Resolve the owning app for an item. First hit wins.
 * Returns {bundleId?, name?, appPath?, procName?} or null.
 */
export function ownerFor(item) {
  // 1. A real .app path already resolved by the scanner is the strongest signal.
  if (item.appPath) {
    return {
      appPath: item.appPath,
      name: path.basename(item.appPath, ".app"),
      bundleId: item.ownerBundleId || null,
    };
  }

  // 2. Explicit annotation from the catalog.
  if (item.owner) {
    if (typeof item.owner === "string") {
      return REVERSE_DNS.test(item.owner)
        ? named(item.owner)
        : { name: item.owner, procName: item.owner };
    }
    return item.owner;
  }

  const p = item.path;
  if (!p) return null;

  // 3. Bundle id as a path segment.
  for (const parent of BUNDLE_ID_PARENTS) {
    const seg = childSegment(p, parent);
    if (!seg) continue;
    const id = seg.replace(/\.savedState$/, "");
    if (REVERSE_DNS.test(id)) return named(id);
  }
  for (const parent of GROUP_PARENTS) {
    const seg = childSegment(p, parent);
    if (!seg) continue;
    const id = stripGroupPrefix(seg);
    if (REVERSE_DNS.test(id)) return named(id);
  }

  // 4. ~/Library/Application Support/<Name> — covers the whole Electron sweep
  //    and the Sparkle leftovers scan, both of which already key on this dir.
  const seg = childSegment(p, path.join(LIB, "Application Support"));
  if (seg) {
    if (REVERSE_DNS.test(seg)) return named(seg);
    return { name: FRIENDLY[seg] || seg, procName: seg };
  }

  return null;
}

/** Owl Cleaner's own files: it can't quit itself halfway through a clean. */
export function isSelf(owner) {
  return (
    !!owner &&
    (!!owner.bundleId?.startsWith("com.owlcleaner.") ||
      owner.name === "Owl Cleaner")
  );
}
