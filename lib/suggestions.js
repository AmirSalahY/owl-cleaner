// Turns scan results into a short ranked to-do list. Pure: no I/O, so the
// ranking can be tested without a scan.
//
// "clean" suggestions only ever contain items the policy already pre-selects
// (`autoSelect`). Everything else opens a list for the user to decide.

const MB = 1024 * 1024;
export const MIN_BYTES = 50 * MB;
export const MAX_SUGGESTIONS = 6;

const REVIEW = {
  trash: ["Empty the Trash", "Already thrown away, still using disk space. Emptying can't be undone."],
  installers: ["Old installers and disk images", "Usually not needed once the app is installed."],
  duplicates: ["Duplicate files", "Identical copies. The newest one is marked to keep."],
  orphans: ["Leftovers from removed apps", "Data for apps that no longer seem to be installed."],
  personal: ["Old downloads and screenshots", "Worth a quick look before you remove them."],
  projects: ["Build folders in your projects", "Rebuilt or downloaded again when you next work on them."],
  binaries: ["Built app packages", "Exported builds you may have already shipped."],
};

const CLEAN_REASON = {
  redownload: "Safe to remove. Downloads again when needed.",
  rebuild: "Safe to remove. Rebuilds itself when needed.",
};

const GONE = ["deleting", "deleted", "gone", "missing", "queued", "thinned"];

export function buildSuggestions(items, { titles = {}, hidden = [] } = {}) {
  const skip = new Set(hidden);
  const clean = new Map();
  const review = new Map();
  const slim = [];
  const push = (map, i) => {
    if (!map.has(i.group)) map.set(i.group, []);
    map.get(i.group).push(i);
  };

  for (const i of items) {
    if (GONE.includes(i.status) || i.ignored) continue;
    if (i.deleteMode === "thin") {
      if (i.tier !== "owned") slim.push(i);
    } else if (i.autoSelect) push(clean, i);
    else if (i.group === "trash" && i.tier !== "owned") push(review, i);
    else if (i.tier === "cost" && REVIEW[i.group] && !i.dupNewest && !i.noTotal)
      push(review, i);
  }

  const sum = (l) => l.reduce((s, i) => s + (i.bytes || 0), 0);
  const out = [];
  for (const [group, list] of clean) {
    const kinds = new Set(list.map((i) => i.regenKind));
    out.push({
      id: `clean:${group}`,
      action: "clean",
      group,
      title: titles[group] || group,
      reason:
        (kinds.size === 1 && CLEAN_REASON[[...kinds][0]]) ||
        "Safe to remove. Comes back on its own when needed.",
      bytes: sum(list),
      count: list.length,
      itemIds: list.map((i) => i.id),
      weight: 1,
    });
  }
  for (const [group, list] of review) {
    const [title, reason] = REVIEW[group];
    out.push({
      id: `review:${group}`,
      action: "review",
      group,
      title,
      reason,
      bytes: sum(list),
      count: list.length,
      itemIds: [],
      weight: group === "trash" ? 0.8 : 0.5,
    });
  }
  if (slim.length)
    out.push({
      id: "slim:universal",
      action: "slim",
      group: "universal",
      title: slim.length === 1 ? "Slim 1 app" : `Slim ${slim.length} apps`,
      reason: "They carry code for a different kind of Mac processor.",
      bytes: sum(slim),
      count: slim.length,
      itemIds: [],
      weight: 0.4,
    });

  return out
    .filter((s) => s.bytes >= MIN_BYTES && !skip.has(s.id))
    .sort((a, b) => b.bytes * b.weight - a.bytes * a.weight)
    .slice(0, MAX_SUGGESTIONS)
    .map(({ weight, ...s }) => s);
}
