// Small promise helpers for the read-only system checks.

import { execFile } from "node:child_process";

/** Never rejects: a failed probe is an answer ("unknown"), not a crash. */
export function run(cmd, args, { timeout = 15000, env } = {}) {
  return new Promise((resolve) =>
    execFile(
      cmd,
      args,
      { timeout, maxBuffer: 16 * 1024 * 1024, env: env || process.env },
      (err, so, se) =>
        resolve({ ok: !err, code: err ? err.code : 0, out: String(so || ""), err: String(se || "") }),
    ),
  );
}

export async function mapLimit(list, limit, fn) {
  const out = new Array(list.length);
  let next = 0;
  await Promise.all(
    Array.from({ length: Math.min(limit, list.length) }, async () => {
      while (next < list.length) {
        const i = next++;
        out[i] = await fn(list[i], i);
      }
    }),
  );
  return out;
}
