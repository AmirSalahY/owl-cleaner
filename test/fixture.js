// Builds a throwaway home tree for OWL_HOME. Sizes are written as REAL bytes
// on purpose: item size is `st.blocks * 512`, so a sparse file made with
// truncate() measures ~0 and every size assertion built on it would be wrong.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const DAY = 86400000;

export function mkFixture() {
  // Resolved, because macOS's tmpdir is behind a symlink and the delete guard
  // checks where paths really lead.
  const home = fs.realpathSync(
    fs.mkdtempSync(path.join(os.tmpdir(), "owl-fixture-")),
  );
  const h = (...p) => path.join(home, ...p);
  const mk = (...p) => {
    const d = h(...p);
    fs.mkdirSync(d, { recursive: true });
    return d;
  };
  const write = (file, bytes, ageDays) => {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, Buffer.alloc(bytes, 0x61));
    if (ageDays !== undefined) {
      const t = (Date.now() - ageDays * DAY) / 1000;
      fs.utimesSync(file, t, t);
    }
    return file;
  };

  const MB = 1024 * 1024;

  // A cold, comfortably-above-floor pure cache: the canonical auto-select case.
  write(h("Library/Developer/Xcode/DerivedData/App-abc/Build/out.o"), 20 * MB, 200);
  // Same shape but touched today — must be held back by the idle gate.
  write(h("Library/Caches/com.example.hot/blob.bin"), 20 * MB, 0);
  // Below the floor, so not worth pre-ticking even though it is cold.
  write(h("Library/Caches/com.example.tiny/blob.bin"), 1 * MB, 300);
  // Sandboxed app cache, for owner derivation from the bundle-id segment.
  write(h("Library/Containers/com.example.app/Data/Library/Caches/c.bin"), 15 * MB, 100);
  // A re-download cache: regenBytes must equal the measured size.
  write(h(".gradle/caches/modules-2/files/x.jar"), 30 * MB, 120);
  // Trash: safe, but permanentOnly, so never in a bulk selection.
  write(h(".Trash/old.zip"), 40 * MB, 60);
  // A project with build artifacts.
  write(h("Documents/proj/package.json"), 200, 1);
  write(h("Documents/proj/node_modules/dep/index.js"), 12 * MB, 100);
  // The orphan-preferences case: must NOT be offered as a deletable item.
  write(h("Library/Preferences/com.dead.app.plist"), 4096, 400);
  mk("Library/Application Support/com.dead.app");
  write(h("Library/Application Support/com.dead.app/data.db"), 11 * MB, 400);
  // Personal media package: reported, never deletable.
  mk("Pictures/x.photoslibrary");
  write(h("Pictures/x.photoslibrary/big.dat"), 60 * MB, 30);

  return { home, h };
}

export function rmFixture(home) {
  try {
    fs.rmSync(home, { recursive: true, force: true });
  } catch {}
}
