// wasm-optimize.js -- Binaryen (binaryen.js, Binaryen compiled to wasm) as a
// post-link optimizer for wcc output, spread over workers.
//
// Binaryen.js is single-threaded: optimize() on a 4 MB module takes over a
// minute. Function-level optimization is independent per function, so each
// worker loads the module, optimizes only its share of the functions and
// emits the module; the optimized bodies are spliced into one module. Every
// worker's non-code sections must come out byte-identical (same types,
// imports, globals, tables, data), otherwise the splice is refused and the
// caller falls back to one serial optimize().
//
// Dependency-free ESM; the same code runs in the browser and in Node.

// ---- wasm binary helpers ----------------------------------------------------
function readU32(b, p) {
  let r = 0, s = 0, c;
  do { c = b[p++]; r |= (c & 0x7f) << s; s += 7; } while (c & 0x80);
  return [r >>> 0, p];
}
function writeU32(n) {
  const out = [];
  do { let c = n & 0x7f; n >>>= 7; if (n) c |= 0x80; out.push(c); } while (n);
  return out;
}

/** Sections of a module: [{id, start, end, body}] (start..end = whole section). */
export function sections(b) {
  const out = [];
  let p = 8;
  while (p < b.length) {
    const start = p, id = b[p++];
    let size; [size, p] = readU32(b, p);
    out.push({ id, start, end: p + size, body: p });
    p += size;
  }
  return out;
}

/** Function bodies of the code section: [{start, end}] (each including its size prefix). */
export function codeBodies(b) {
  const code = sections(b).find((s) => s.id === 10);
  if (!code) return [];
  let [count, p] = readU32(b, code.body);
  const bodies = [];
  for (let i = 0; i < count; i++) {
    const start = p;
    let size; [size, p] = readU32(b, p);
    p += size;
    bodies.push({ start, end: p });
  }
  return bodies;
}

/** Bytes of every section except code (10) and custom (0), concatenated. */
function structureKey(b) {
  return sections(b).filter((s) => s.id !== 10 && s.id !== 0).map((s) => b.subarray(s.start, s.end));
}
function sameStructure(a, b) {
  const x = structureKey(a), y = structureKey(b);
  if (x.length !== y.length) return false;
  for (let i = 0; i < x.length; i++) {
    if (x[i].length !== y[i].length) return false;
    for (let j = 0; j < x[i].length; j++) if (x[i][j] !== y[i][j]) return false;
  }
  return true;
}

/**
 * Splice: take `base`, replace its code section with body i from parts[owner(i)].
 * @param {Uint8Array[]} parts worker outputs (same structure)
 * @param {(i: number) => number} owner which part holds the optimized body i
 */
export function splice(parts, owner) {
  const base = parts[0];
  const bodies = parts.map(codeBodies);
  const n = bodies[0].length;
  const chunks = [];
  let len = 0;
  for (let i = 0; i < n; i++) {
    const src = parts[owner(i)], { start, end } = bodies[owner(i)][i];
    const c = src.subarray(start, end);
    chunks.push(c); len += c.length;
  }
  const countBytes = writeU32(n);
  const sectionLen = countBytes.length + len;
  const head = [10, ...writeU32(sectionLen), ...countBytes];
  const secs = sections(base);
  const code = secs.find((s) => s.id === 10);
  const out = new Uint8Array(base.length - (code.end - code.start) + head.length + len);
  out.set(base.subarray(0, code.start), 0);
  let p = code.start;
  out.set(head, p); p += head.length;
  for (const c of chunks) { out.set(c, p); p += c.length; }
  out.set(base.subarray(code.end), p);
  return out;
}

// ---- binaryen side (runs inside a worker) -----------------------------------
export const LEVELS = {
  O1: { optimize: 1, shrink: 0 }, O2: { optimize: 2, shrink: 0 }, O3: { optimize: 3, shrink: 0 },
  Os: { optimize: 2, shrink: 1 }, Oz: { optimize: 2, shrink: 2 },
};

function features(binaryen) {
  const F = binaryen.Features;
  return F.MVP | F.MutableGlobals | F.BulkMemory | (F.BulkMemoryOpt || 0) | F.SignExt | F.NontrappingFPToInt;
}

/**
 * Optimize functions [from, to) of the module's defined functions; emit the module.
 * @param {object} binaryen the loaded binaryen.js module
 */
export function optimizeSlice(binaryen, bytes, level, from, to) {
  const { optimize, shrink } = LEVELS[level] || LEVELS.O2;
  const mod = binaryen.readBinary(bytes);
  try {
    mod.setFeatures(features(binaryen));
    binaryen.setOptimizeLevel(optimize);
    binaryen.setShrinkLevel(shrink);
    binaryen.setDebugInfo(false);
    const total = mod.getNumFunctions();
    // Imported functions come first in binaryen's list and have no body.
    const imports = total - codeBodies(bytes).length;
    for (let i = from; i < to; i++) mod.optimizeFunction(mod.getFunctionByIndex(imports + i));
    return mod.emitBinary();
  } finally {
    mod.dispose();
  }
}

/** Whole-module serial optimize (the fallback, and for global passes). */
export function optimizeModule(binaryen, bytes, level, passes = null) {
  const { optimize, shrink } = LEVELS[level] || LEVELS.O2;
  const mod = binaryen.readBinary(bytes);
  try {
    mod.setFeatures(features(binaryen));
    binaryen.setOptimizeLevel(optimize);
    binaryen.setShrinkLevel(shrink);
    binaryen.setDebugInfo(false);
    if (passes) mod.runPasses(passes); else mod.optimize();
    if (!mod.validate()) throw new Error('binaryen: optimized module does not validate');
    return mod.emitBinary();
  } finally {
    mod.dispose();
  }
}

/**
 * Parallel optimize driver (main thread side).
 * @param {Uint8Array} bytes linked module
 * @param {{level?: string, workers: number, runSlice: (bytes, level, from, to) => Promise<Uint8Array>,
 *          runModule: (bytes, level, passes) => Promise<Uint8Array>, onLog?: Function}} opts
 *   runSlice/runModule execute optimizeSlice/optimizeModule in a worker.
 * @returns {Promise<{wasm: Uint8Array, mode: 'parallel'|'serial', ms: number}>}
 */
export async function optimizeParallel(bytes, { level = 'O2', workers, runSlice, runModule, onLog = () => {} }) {
  const t0 = performance.now();
  const n = codeBodies(bytes).length;
  const k = Math.max(1, Math.min(workers, Math.ceil(n / 64)));
  // Contiguous slices of roughly equal code size.
  const bodies = codeBodies(bytes);
  const total = bodies.reduce((s, b) => s + b.end - b.start, 0);
  const cuts = [0];
  let acc = 0;
  for (let i = 0; i < n && cuts.length < k; i++) {
    acc += bodies[i].end - bodies[i].start;
    if (acc >= (total * cuts.length) / k) cuts.push(i + 1);
  }
  cuts.push(n);
  const parts = await Promise.all(cuts.slice(0, -1).map((from, j) => runSlice(bytes, level, from, cuts[j + 1])));
  if (parts.every((p) => sameStructure(parts[0], p))) {
    const owner = (i) => { let j = 0; while (i >= cuts[j + 1]) j++; return j; };
    let wasm = splice(parts, owner);
    // Cheap whole-module cleanups after the per-function work.
    wasm = await runModule(wasm, level, ['remove-unused-module-elements', 'duplicate-function-elimination', 'vacuum']);
    return { wasm, mode: 'parallel', ms: performance.now() - t0 };
  }
  onLog('optimize: worker outputs differ in structure; optimizing serially', 'warn');
  return { wasm: await runModule(bytes, level, null), mode: 'serial', ms: performance.now() - t0 };
}
