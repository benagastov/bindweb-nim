/**
 * wcc-compiler.js — the IDE's C compiler: wcc (tyfkda/xcc, built as wasm)
 * compiling Nim's C straight to WebAssembly in a pool of workers.
 *
 * Toolchain: vendor/wcc/cc.wasm (~0.5 MB, the whole compiler + linker) and
 * vendor/wcc/sysroot.tar (headers + libc with musl's libm and float I/O,
 * ~0.3 MB), from toolchain/wcc/ (see toolchain/wcc/README.md).
 *
 * Every compile runs on an in-memory WASI file system (wcc/memwasi.js): no
 * disk, no shared state between jobs. Compiled objects are cached in
 * IndexedDB keyed by SHA-256 over (compiler, prologue, flags, TU source).
 * Huge TUs are split into codegen units (tu-split.js) so all workers share
 * them; a TU whose parts fail is compiled whole instead.
 *
 * Extension points:
 *   - post-link passes: `this.postLink` (default: wcc-backend's
 *     DEFAULT_POST_LINK); each is [name, (bytes) => bytes];
 *   - optimize(wasm, level): Binaryen (vendor/binaryen) in its own worker
 *     pool, loaded on first use (wasm-optimize.js);
 *   - `this.optimizePasses`: a Binaryen pass list (e.g. ['inlining-optimizing',
 *     'dce', 'vacuum']) run instead of the level's default pipeline, on the
 *     whole module (serially, since passes may be global).
 *
 * Optimized modules are cached too (store `optimized`, newest OPT_MAX), keyed
 * by SHA-256 over (Binaryen bytes, level, passes, input module): a rebuild
 * whose wasm did not change skips Binaryen and does not even start it.
 */

import { untar } from './tar.js';
import { splitTU } from './tu-split.js';
import { optimizeParallel } from './wasm-optimize.js';
import { buildWccTU, buildBindwebRuntimeTU, RAISE_STUB_C, WCC_LINK_FLAGS, DEFAULT_POST_LINK } from './wcc/wcc-backend.js';

const CACHE_DB = 'bindweb-wcc-cache';
const CACHE_STORE = 'objects';
const CACHE_MAX = 3000;
const OPT_STORE = 'optimized';
const OPT_MAX = 24;
// TUs at least this big are split into codegen units of ~SPLIT_TARGET each.
const SPLIT_MIN = 640 * 1024;
const SPLIT_TARGET = 512 * 1024;

function idb(request) {
  return new Promise((resolve, reject) => { request.onsuccess = () => resolve(request.result); request.onerror = () => reject(request.error); });
}

async function openCache() {
  const req = indexedDB.open(CACHE_DB, 2);
  req.onupgradeneeded = () => {
    const db = req.result;
    for (const name of [CACHE_STORE, OPT_STORE]) {
      if (!db.objectStoreNames.contains(name)) db.createObjectStore(name).createIndex('used', 'used');
    }
  };
  return idb(req);
}

async function sha256Hex(data) {
  const bytes = typeof data === 'string' ? new TextEncoder().encode(data) : data;
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

/** A pool of module workers; `init` is posted once, jobs get {id, ...}. */
class Pool {
  constructor(url, size, init) {
    this.workers = [];
    this.idle = [];
    this.queue = [];
    this.pending = new Map();
    this.nextId = 1;
    this.ready = Promise.all(Array.from({ length: size }, () => new Promise((resolve, reject) => {
      const w = new Worker(url, { type: 'module' });
      w.onerror = (e) => reject(new Error(`worker: ${e.message || 'failed to start'}`));
      w.onmessage = (ev) => {
        const msg = ev.data;
        if (msg.type === 'ready') { this.workers.push(w); this.idle.push(w); resolve(); return; }
        const done = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        this.idle.push(w);
        done(msg);
        this.pump();
      };
      w.postMessage({ type: 'init', ...init });
    })));
  }

  run(job) {
    return new Promise((resolve) => { this.queue.push({ job, resolve }); this.pump(); });
  }

  pump() {
    while (this.idle.length && this.queue.length) {
      const w = this.idle.pop();
      const { job, resolve } = this.queue.shift();
      const id = this.nextId++;
      this.pending.set(id, resolve);
      w.postMessage({ type: 'job', id, ...job });
    }
  }
}

/** wcc diagnostics, minus the warnings Nim's generated C always triggers. */
function errorLines(stderr) {
  return stderr.split('\n').filter((l) => l.trim() && !/warning/i.test(l) && !/^\s/.test(l)).slice(0, 20).join('\n');
}

export class WccCompiler {
  /**
   * @param {{vendorUrl: string, onLog?: (msg: string, kind?: string) => void}} config
   */
  constructor({ vendorUrl, onLog = () => {} }) {
    this.vendorUrl = vendorUrl;
    this.onLog = onLog;
    /** Post-link passes, applied in order: [name, (bytes) => bytes]. */
    this.postLink = [...DEFAULT_POST_LINK];
    /** Binaryen passes for optimize() instead of the level's pipeline, or null. */
    this.optimizePasses = null;
    /** @private */ this._pool = null;
    /** @private */ this._optPool = null;
  }

  /** Load cc.wasm + sysroot + prologue and start the worker pool. */
  async init() {
    const t0 = performance.now();
    const base = new URL(`${this.vendorUrl}/wcc/`, document.baseURI).href;
    const get = async (url) => {
      const r = await fetch(url);
      if (!r.ok) throw new Error(`${url}: HTTP ${r.status}`);
      return r;
    };
    const [wasmBytes, tarBytes, prologue] = await Promise.all([
      get(`${base}cc.wasm`).then((r) => r.arrayBuffer()),
      get(`${base}sysroot.tar`).then((r) => r.arrayBuffer()),
      get(new URL('./wcc/wcc-prologue.h', import.meta.url).href).then((r) => r.text()),
    ]);
    const module = await WebAssembly.compile(wasmBytes);
    const files = untar(new Uint8Array(tarBytes))
      .filter((e) => e.type === 'file')
      .map((e) => [`/${e.name.replace(/^\.?\//, '')}`, e.data]);
    this._prologue = prologue;
    this._key = await sha256Hex(`${await sha256Hex(new Uint8Array(wasmBytes))}\0${prologue}\0${WCC_LINK_FLAGS.join(' ')}`);

    const cores = navigator.hardwareConcurrency || 4;
    const configured = Number(globalThis.localStorage?.getItem('bindweb.wccWorkers'));
    const size = configured > 0 ? Math.min(32, configured) : Math.max(2, Math.min(16, cores));
    this._pool = new Pool(new URL('./wcc/wcc-worker.js', import.meta.url), size, { module, files });
    await this._pool.ready;
    try { this._cache = await openCache(); } catch (e) { this._cache = null; }
    this.onLog(`wcc: ${size} compile workers ready (${Math.round(performance.now() - t0)} ms, ` +
      `${Math.round((wasmBytes.byteLength + tarBytes.byteLength) / 1024)} KB toolchain)`, 'info');
  }

  /**
   * Turn Nim's C output into wcc translation units.
   * @param {{cfiles: Array<{name: string, data: Uint8Array}>, nimbase: string,
   *          runtimeC?: string, runtimeH?: string}} args
   * @returns {{tus: Array<{name: string, code: string}>, rewrites: number}}
   */
  prepare({ cfiles, nimbase, runtimeC, runtimeH }) {
    const decoder = new TextDecoder();
    let rewrites = 0;
    const tus = cfiles.map(({ name, data }) => {
      const tu = buildWccTU(name, decoder.decode(data), this._prologue, nimbase);
      rewrites += tu.rewrites;
      return { name, code: tu.code };
    });
    tus.push({ name: 'raise-stub.c', code: RAISE_STUB_C });
    if (runtimeC && runtimeH) tus.push({ name: 'bindweb_runtime.c', code: buildBindwebRuntimeTU(runtimeC, runtimeH) });
    return { tus, rewrites };
  }

  /** Expand oversized TUs into codegen units. @private */
  _split(tus) {
    let off = false;
    try { off = globalThis.localStorage?.getItem('bindweb.splitTU') === 'off'; } catch (e) { /* default on */ }
    if (off) return { units: tus.map((t, i) => ({ ...t, of: i })), notes: [] };
    const units = [];
    const notes = [];
    tus.forEach((t, i) => {
      const parts = t.code.length >= SPLIT_MIN
        ? splitTU(t.code, Math.min(this._pool.workers.length, Math.ceil(t.code.length / SPLIT_TARGET)))
        : null;
      if (!parts) { units.push({ ...t, of: i }); return; }
      parts.forEach((code, k) => units.push({ name: `${t.name}#cgu${k + 1}of${parts.length}`, code, of: i }));
      notes.push(`${String(t.name).split('/').pop()} → ${parts.length}`);
    });
    return { units, notes };
  }

  /** Compile units (cache first, then the pool, largest first). @private */
  async _compileUnits(units) {
    const enc = new TextEncoder();
    const keys = await Promise.all(units.map((t) => sha256Hex(`${this._key}\0${t.code}`)));
    const objects = new Array(units.length);
    if (this._cache) {
      const store = this._cache.transaction(CACHE_STORE, 'readonly').objectStore(CACHE_STORE);
      const hits = await Promise.all(keys.map((k) => idb(store.get(k)).catch(() => null)));
      hits.forEach((hit, i) => { if (hit && hit.bytes) objects[i] = hit.bytes; });
    }
    const missing = units.map((t, i) => i).filter((i) => !objects[i]).sort((a, b) => units[b].code.length - units[a].code.length);
    const timings = [];
    const failed = new Map();
    await Promise.all(missing.map(async (i) => {
      const src = `/work/t${i}.c`, obj = `/work/t${i}.o`;
      const r = await this._pool.run({ args: ['-c', '-o', obj, src], files: [[src, enc.encode(units[i].code)]], output: obj });
      timings.push({ name: units[i].name, ms: r.ms, bytes: units[i].code.length });
      if (r.code !== 0 || !r.out) failed.set(i, errorLines(r.stderr) || `wcc exited with code ${r.code}`);
      else objects[i] = r.out;
    }));
    if (this._cache) {
      const now = Date.now();
      const store = this._cache.transaction(CACHE_STORE, 'readwrite').objectStore(CACHE_STORE);
      units.forEach((t, i) => { if (objects[i]) store.put({ bytes: objects[i], used: now }, keys[i]); });
    }
    return { objects, failed, timings, cached: units.length - missing.length };
  }

  /**
   * Compile every TU and link; then the post-link passes.
   * @param {Array<{name: string, code: string}>} tus
   * @returns {Promise<{ok: boolean, wasm: Uint8Array|null, log: string}>}
   */
  async compileAndLink(tus) {
    if (!this._pool) throw new Error('wcc-compiler: init() has not completed');
    const t0 = performance.now();
    let { units, notes } = this._split(tus);
    let r = await this._compileUnits(units);
    // A split part that fails: compile that TU whole instead.
    const badTUs = new Set([...r.failed.keys()].filter((i) => units[i].name.includes('#cgu')).map((i) => units[i].of));
    if (badTUs.size) {
      this.onLog(`wcc: codegen units of ${[...badTUs].map((i) => tus[i].name.split('/').pop()).join(', ')} failed — compiling them whole`, 'warn');
      units = units.filter((u) => !badTUs.has(u.of) || !u.name.includes('#cgu'));
      for (const i of badTUs) units.push({ ...tus[i], of: i });
      notes = notes.filter((n) => ![...badTUs].some((i) => n.startsWith(String(tus[i].name).split('/').pop())));
      r = await this._compileUnits(units);
    }
    if (r.failed.size) {
      const lines = [...r.failed].map(([i, err]) => `${units[i].name}:\n${err}`);
      const log = `wcc: ${r.failed.size} translation unit(s) failed\n${lines.join('\n')}`;
      this.onLog(log.split('\n')[0], 'error');
      return { ok: false, wasm: null, log };
    }
    const tCompile = performance.now();
    if (r.timings.length) {
      const slow = r.timings.sort((a, b) => b.ms - a.ms).slice(0, 5)
        .map((t) => `${String(t.name).split('/').pop()} ${Math.round(t.ms)} ms (${Math.round(t.bytes / 1024)} KB)`);
      this.onLog(`wcc: slowest TUs: ${slow.join(', ')}`, 'info');
    }

    const objNames = units.map((t, i) => `/work/t${i}.o`);
    const link = await this._pool.run({
      args: [...WCC_LINK_FLAGS, '-o', '/work/app.wasm', ...objNames],
      files: objNames.map((n, i) => [n, r.objects[i]]), output: '/work/app.wasm',
    });
    if (link.code !== 0 || !link.out) {
      const log = `wcc: link failed\n${errorLines(link.stderr) || `exit code ${link.code}`}`;
      this.onLog(log.split('\n')[0], 'error');
      return { ok: false, wasm: null, log };
    }
    let wasm = link.out;
    for (const [name, pass] of this.postLink) wasm = pass(wasm);
    const split = notes.length ? ` (split ${notes.join(', ')} codegen units)` : '';
    this.onLog(`wcc: ${units.length} TUs${split} — ${r.cached} from cache, ${units.length - r.cached} compiled on ` +
      `${this._pool.workers.length} workers (${Math.round(tCompile - t0)} ms) + link (${Math.round(performance.now() - tCompile)} ms)`, 'ok');
    this._prune();
    return { ok: true, wasm, log: '' };
  }

  /**
   * Optimize a linked module with Binaryen, spread over workers.
   * @param {Uint8Array} wasm
   * @param {string} level 'O1' | 'O2' | 'O3' | 'Os' | 'Oz'
   * @returns {Promise<{wasm: Uint8Array, mode: string, ms: number}>}
   */
  async optimize(wasm, level) {
    const t0 = performance.now();
    const binaryenUrl = new URL(`${this.vendorUrl}/binaryen/index.js`, document.baseURI).href;
    const passes = this.optimizePasses?.length ? [...this.optimizePasses] : null;
    let key = null;
    if (this._cache) {
      try {
        // The optimizer's own bytes are part of the key: a new Binaryen
        // never serves output of the old one.
        this._binaryenHash ??= fetch(binaryenUrl).then((r) => {
          if (!r.ok) throw new Error(`HTTP ${r.status}`);
          return r.arrayBuffer();
        }).then((b) => sha256Hex(new Uint8Array(b)));
        key = await sha256Hex(`${await this._binaryenHash}\0${level}\0${passes ? passes.join(',') : ''}\0${await sha256Hex(wasm)}`);
        const store = this._cache.transaction(OPT_STORE, 'readonly').objectStore(OPT_STORE);
        const hit = await idb(store.get(key));
        if (hit?.bytes) {
          this._cache.transaction(OPT_STORE, 'readwrite').objectStore(OPT_STORE).put({ bytes: hit.bytes, used: Date.now() }, key);
          return { wasm: hit.bytes, mode: 'from cache', ms: performance.now() - t0 };
        }
      } catch (e) { this._binaryenHash = null; key = null; }
    }
    const result = await this._optimize(wasm, level, passes, binaryenUrl);
    if (key) {
      try {
        this._cache.transaction(OPT_STORE, 'readwrite').objectStore(OPT_STORE).put({ bytes: result.wasm, used: Date.now() }, key);
        this._prune(OPT_STORE, OPT_MAX);
      } catch (e) { /* best effort */ }
    }
    return result;
  }

  /** Run Binaryen (no cache). @private */
  async _optimize(wasm, level, passes, binaryenUrl) {
    if (!this._optPool) {
      const t0 = performance.now();
      const size = Math.max(2, Math.min(16, navigator.hardwareConcurrency || 4));
      this._optPool = new Pool(new URL('./wasm-opt-worker.js', import.meta.url), size, { binaryenUrl });
      try {
        await this._optPool.ready;
      } catch (e) {
        this._optPool = null;
        throw new Error(`the optimizer (vendor/binaryen) could not be loaded: ${e.message || e}`);
      }
      this.onLog(`optimize: Binaryen ready on ${size} workers (${Math.round(performance.now() - t0)} ms)`, 'info');
    }
    const call = async (job) => {
      const r = await this._optPool.run(job);
      if (r.error) throw new Error(`binaryen: ${r.error}`);
      return r.out;
    };
    if (passes) {
      const t0 = performance.now();
      const out = await call({ kind: 'module', bytes: wasm, level, passes });
      return { wasm: out, mode: `serial (${passes.length} custom passes)`, ms: performance.now() - t0 };
    }
    return optimizeParallel(wasm, {
      level,
      workers: this._optPool.workers.length,
      runSlice: (bytes, l, from, to) => call({ kind: 'slice', bytes, level: l, from, to }),
      runModule: (bytes, l, passes) => call({ kind: 'module', bytes, level: l, passes }),
      onLog: this.onLog,
    });
  }

  /** Keep a cache store bounded (least recently used out). @private */
  async _prune(storeName = CACHE_STORE, max = CACHE_MAX) {
    if (!this._cache) return;
    try {
      const store = this._cache.transaction(storeName, 'readwrite').objectStore(storeName);
      const count = await idb(store.count());
      if (count <= max) return;
      let drop = count - max;
      const cursor = store.index('used').openCursor();
      cursor.onsuccess = () => {
        const c = cursor.result;
        if (!c || drop-- <= 0) return;
        c.delete();
        c.continue();
      };
    } catch (e) { /* best effort */ }
  }
}
