// hledger-lib-wasm/js/storage.js
// Hierarchical in-memory VirtualFS backed by @bjorn3/browser_wasi_shim,
// environment-agnostic WASI setup, and POSIX TZ / DST rule helpers.

const CDN_WASI_SHIM_URL =
  "https://cdn.jsdelivr.net/npm/@bjorn3/browser_wasi_shim@0.4.2/dist/index.js";

const encoder = new TextEncoder();
const decoder = new TextDecoder();

let cachedWasiShimPromise = null;

/**
 * Resolve the @bjorn3/browser_wasi_shim module once, supporting:
 * 1. Explicit caller override (`wasiShim`)
 * 2. Bare package specifier (Node.js, Deno, Bun, Vite/Webpack/Rollup/esbuild, import maps)
 * 3. jsDelivr CDN fallback (bare browser without bundler/import map)
 */
export async function loadWasiShim(override = null) {
  if (override) return override;
  if (!cachedWasiShimPromise) {
    cachedWasiShimPromise = (async () => {
      try {
        return await import("@bjorn3/browser_wasi_shim");
      } catch (bareErr) {
        const isNode = typeof process !== "undefined" && Boolean(process.versions?.node);
        // In Node.js, also check caller's working directory node_modules (e.g. monorepo / tests/)
        let nodeResolveErr = null;
        if (isNode) {
          try {
            const [{ createRequire }, { pathToFileURL }, { resolve }] = await Promise.all([
              import("node:module"),
              import("node:url"),
              import("node:path"),
            ]);
            const req = createRequire(resolve(process.cwd(), "package.json"));
            const resolved = req.resolve("@bjorn3/browser_wasi_shim");
            return await import(pathToFileURL(resolved).href);
          } catch (err) {
            nodeResolveErr = err;
          }
        }
        try {
          return await import(CDN_WASI_SHIM_URL);
        } catch (cdnErr) {
          if (isNode) {
            throw new Error(
              'Could not resolve "@bjorn3/browser_wasi_shim" in Node.js. ' +
                'Install it with `npm install @bjorn3/browser_wasi_shim` or pass `{ wasiShim }` to `HledgerSession.init()`.',
              { cause: nodeResolveErr ?? bareErr ?? cdnErr }
            );
          }
          throw cdnErr;
        }
      }
    })().catch((err) => {
      cachedWasiShimPromise = null;
      throw err;
    });
  }
  return cachedWasiShimPromise;
}

/**
 * Normalize a virtual filesystem path into clean slash-separated segments.
 * Strips leading/trailing slashes and `.` segments; rejects `..` traversal and NUL bytes.
 */
export function normalizeVirtualPath(rawPath, { allowEmpty = false } = {}) {
  if (typeof rawPath !== "string") {
    throw new TypeError(`VirtualFS path must be a string, got ${typeof rawPath}`);
  }
  if (rawPath.includes("\0")) {
    throw new Error(`Invalid VirtualFS path (contains NUL byte): ${JSON.stringify(rawPath)}`);
  }
  const parts = rawPath.replace(/\\/g, "/").split("/");
  const segments = [];
  for (const part of parts) {
    if (part === "" || part === ".") continue;
    if (part === "..") {
      throw new Error(`Invalid VirtualFS path (parent traversal ".." not allowed): ${JSON.stringify(rawPath)}`);
    }
    segments.push(part);
  }
  if (!allowEmpty && segments.length === 0) {
    throw new Error(`Invalid VirtualFS path (empty): ${JSON.stringify(rawPath)}`);
  }
  return segments;
}

function toBytes(content) {
  if (content instanceof Uint8Array) return new Uint8Array(content);
  if (ArrayBuffer.isView(content)) {
    return new Uint8Array(content.buffer, content.byteOffset, content.byteLength).slice();
  }
  if (content instanceof ArrayBuffer) return new Uint8Array(content).slice();
  return encoder.encode(String(content ?? ""));
}

/**
 * Hierarchical virtual filesystem that mirrors files into one or more
 * `@bjorn3/browser_wasi_shim` `PreopenDirectory` trees (creating nested
 * `Directory` nodes automatically and pruning empty directories on delete).
 */
export class VirtualFS {
  /** @type {Map<string, Uint8Array>} normalized path -> bytes */
  #files = new Map();
  /** @type {Array<{ shim: any, rootMap: Map<string, any> }>} bound WASI directory trees */
  #bindings = [];

  setFile(path, content) {
    const segments = normalizeVirtualPath(path);
    const key = segments.join("/");
    const bytes = toBytes(content);
    // Keep #files consistent with WASI tree if a file replaces a directory or vice versa.
    const dirPrefix = `${key}/`;
    for (const existing of [...this.#files.keys()]) {
      if (existing.startsWith(dirPrefix) || key.startsWith(`${existing}/`)) {
        this.#files.delete(existing);
      }
    }
    this.#files.set(key, bytes);
    for (const binding of this.#bindings) {
      this.#insertIntoTree(binding.shim, binding.rootMap, binding.rootDir, segments, bytes);
    }
    return key;
  }

  setFiles(entries) {
    if (!entries) return;
    const pairs =
      entries instanceof Map
        ? entries.entries()
        : Array.isArray(entries)
          ? entries
          : Object.entries(entries);
    for (const [p, content] of pairs) {
      this.setFile(p, content);
    }
  }

  getBytes(path) {
    const key = normalizeVirtualPath(path).join("/");
    const bytes = this.#files.get(key);
    return bytes ? bytes.slice() : null;
  }

  getFile(path) {
    const key = normalizeVirtualPath(path).join("/");
    const bytes = this.#files.get(key);
    return bytes ? decoder.decode(bytes) : null;
  }

  hasFile(path) {
    try {
      const key = normalizeVirtualPath(path).join("/");
      return this.#files.has(key);
    } catch {
      return false;
    }
  }

  deleteFile(path) {
    const segments = normalizeVirtualPath(path);
    const key = segments.join("/");
    const existed = this.#files.delete(key);
    if (existed) {
      for (const binding of this.#bindings) {
        this.#removeFromTree(binding.rootMap, segments);
      }
    }
    return existed;
  }

  renameFile(oldPath, newPath) {
    const oldKey = normalizeVirtualPath(oldPath).join("/");
    const bytes = this.#files.get(oldKey);
    if (!bytes) return false;
    this.setFile(newPath, bytes);
    if (normalizeVirtualPath(newPath).join("/") !== oldKey) {
      this.deleteFile(oldKey);
    }
    return true;
  }

  stat(path) {
    const segments = normalizeVirtualPath(path, { allowEmpty: true });
    if (segments.length === 0) {
      return { type: "directory", path: "", size: 0 };
    }
    const key = segments.join("/");
    const bytes = this.#files.get(key);
    if (bytes) {
      return { type: "file", path: key, size: bytes.byteLength };
    }
    const prefix = `${key}/`;
    for (const k of this.#files.keys()) {
      if (k.startsWith(prefix)) {
        return { type: "directory", path: key, size: 0 };
      }
    }
    return null;
  }

  clear() {
    this.#files.clear();
    for (const binding of this.#bindings) {
      binding.rootMap.clear();
    }
  }

  list(prefix = "") {
    const prefixSegs = normalizeVirtualPath(prefix, { allowEmpty: true });
    const normPrefix = prefixSegs.length ? `${prefixSegs.join("/")}/` : "";
    const exactKey = prefixSegs.join("/");
    const out = [];
    for (const key of this.#files.keys()) {
      if (!normPrefix || key === exactKey || key.startsWith(normPrefix)) {
        out.push(key);
      }
    }
    return out.sort();
  }

  /**
   * Bind a live `@bjorn3/browser_wasi_shim` `PreopenDirectory` backed by this VirtualFS.
   * Subsequent `setFile` / `deleteFile` / `clear` calls update the WASI tree immediately.
   */
  toPreopenDirectory(wasiShim) {
    const rootMap = new Map();
    const preopen = new wasiShim.PreopenDirectory("/", rootMap);
    const rootDir = preopen.dir ?? null;
    for (const [key, bytes] of this.#files.entries()) {
      this.#insertIntoTree(wasiShim, rootMap, rootDir, key.split("/"), bytes);
    }
    const binding = { shim: wasiShim, rootMap, rootDir };
    this.#bindings.push(binding);
    return preopen;
  }

  #insertIntoTree(wasiShim, rootMap, rootDir, segments, bytes) {
    let dirMap = rootMap;
    let parentDir = rootDir;
    for (let i = 0; i < segments.length - 1; i++) {
      const seg = segments[i];
      let next = dirMap.get(seg);
      if (!next || !(next.contents instanceof Map)) {
        const subMap = new Map();
        const DirectoryCtor = wasiShim.Directory;
        next = typeof DirectoryCtor === "function"
          ? new DirectoryCtor(subMap)
          : { contents: subMap };
        if (parentDir && typeof next === "object") next.parent = parentDir;
        dirMap.set(seg, next);
      }
      parentDir = next;
      dirMap = next.contents;
    }
    const leaf = segments[segments.length - 1];
    dirMap.set(leaf, new wasiShim.File(bytes.slice()));
  }

  #removeFromTree(rootMap, segments) {
    const trail = [];
    let dirMap = rootMap;
    for (let i = 0; i < segments.length - 1; i++) {
      const seg = segments[i];
      const next = dirMap.get(seg);
      if (!next || !(next.contents instanceof Map)) return;
      trail.push([dirMap, seg, next.contents]);
      dirMap = next.contents;
    }
    dirMap.delete(segments[segments.length - 1]);
    // Prune empty intermediate directories.
    for (let i = trail.length - 1; i >= 0; i--) {
      const [parentMap, seg, childMap] = trail[i];
      if (childMap.size === 0) parentMap.delete(seg);
      else break;
    }
  }
}

// Default global VirtualFS singleton (backward-compatible BridgeStorage API).
export const BridgeStorage = new VirtualFS();

/**
 * The POSIX TZ string for a date's UTC offset, e.g. "UTC-5:30" for India (UTC+5:30).
 * POSIX counts offsets WEST of UTC, so the sign is the opposite of ISO-8601.
 */
export function posixTimeZone(date = new Date()) {
  const east = -date.getTimezoneOffset(); // minutes east of UTC
  if (!Number.isFinite(east) || east === 0) return "UTC";
  const abs = Math.abs(east);
  return `UTC${east > 0 ? "-" : "+"}${Math.floor(abs / 60)}:${String(abs % 60).padStart(2, "0")}`;
}

function formatPosixOffset(offsetMinutesWest) {
  const sign = offsetMinutesWest < 0 ? "-" : "";
  const abs = Math.abs(offsetMinutesWest);
  const h = Math.floor(abs / 60);
  const m = abs % 60;
  return m === 0 ? `${sign}${h}` : `${sign}${h}:${String(m).padStart(2, "0")}`;
}

/**
 * Probe JS Date across `year` to synthesize a full POSIX TZ rule string with DST transitions
 * (e.g. "STD5DST4,M3.2.0/2,M11.1.0/2") that musl / wasi-libc parses natively.
 * Falls back to `posixTimeZone()` if the zone has no DST transitions in `year`.
 */
export function posixTimeZoneRule(year = new Date().getFullYear()) {
  const jan = new Date(year, 0, 1).getTimezoneOffset();
  const jul = new Date(year, 6, 1).getTimezoneOffset();
  if (!Number.isFinite(jan) || !Number.isFinite(jul) || jan === jul) {
    return posixTimeZone(new Date(year, 0, 1));
  }
  const stdOffset = Math.max(jan, jul);
  const dstOffset = Math.min(jan, jul);

  // Scan day-by-day to find transition days, then refine to the exact hour.
  const transitions = [];
  let prev = new Date(year, 0, 1, 0, 0).getTimezoneOffset();
  for (let day = 1; day <= 366; day++) {
    const d = new Date(year, 0, day, 23, 59);
    if (d.getFullYear() !== year) break;
    const off = d.getTimezoneOffset();
    if (off !== prev) {
      // Binary search minute within this day
      let lo = new Date(year, 0, day, 0, 0).getTime();
      let hi = d.getTime();
      while (hi - lo > 60_000) {
        const mid = Math.floor((lo + hi) / 2);
        if (new Date(mid).getTimezoneOffset() === prev) lo = mid;
        else hi = mid;
      }
      const transLocal = new Date(lo);
      const month = transLocal.getMonth() + 1;
      const dow = transLocal.getDay();
      const dom = transLocal.getDate();
      const week = Math.min(5, Math.floor((dom - 1) / 7) + 1);
      // Local hour just before transition (rounded to nearest hour)
      const hour = Math.round((transLocal.getHours() * 60 + transLocal.getMinutes() + 1) / 60);
      transitions.push({
        toDst: off === dstOffset,
        rule: `M${month}.${week}.${dow}/${hour}`,
      });
      prev = off;
    }
  }

  const startDst = transitions.find((t) => t.toDst);
  const endDst = transitions.find((t) => !t.toDst);
  if (!startDst || !endDst) {
    return posixTimeZone();
  }
  return `STD${formatPosixOffset(stdOffset)}DST${formatPosixOffset(dstOffset)},${startDst.rule},${endDst.rule}`;
}

/**
 * Build a configured WASI instance bound to `fs` (defaults to `BridgeStorage`).
 * Always supplies `TZ=...` and `HOME=/` (required by hledger's RulesReader) unless overridden.
 */
export async function createWasiEnvironment(options = {}) {
  const wasiShim = await loadWasiShim(options.wasiShim ?? null);
  const fs = options.fs ?? BridgeStorage;
  const onStdout = options.onStdout ?? ((msg) => console.log("[hledger-wasm]", msg));
  const onStderr = options.onStderr ?? ((msg) => console.error("[hledger-wasm]", msg));

  const tzValue = options.useDstRule ? posixTimeZoneRule() : posixTimeZone();
  const envMap = new Map([
    ["TZ", tzValue],
    ["HOME", "/"],
  ]);
  if (options.wasiEnv && typeof options.wasiEnv === "object") {
    for (const [k, v] of Object.entries(options.wasiEnv)) {
      if (v === null || v === undefined) envMap.delete(k);
      else envMap.set(k, String(v));
    }
  }
  const env = Array.from(envMap.entries(), ([k, v]) => `${k}=${v}`);

  const virtualDir =
    typeof fs.toPreopenDirectory === "function"
      ? fs.toPreopenDirectory(wasiShim)
      : new wasiShim.PreopenDirectory("/", new Map());

  const fds = [
    new wasiShim.OpenFile(new wasiShim.File([])),
    wasiShim.ConsoleStdout.lineBuffered(onStdout),
    wasiShim.ConsoleStdout.lineBuffered(onStderr),
    virtualDir,
  ];

  return new wasiShim.WASI([], env, fds, { debug: Boolean(options.debug) });
}
