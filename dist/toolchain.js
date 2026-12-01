/**
 * toolchain.js — the IDE's link to the BindWeb toolchain.
 *
 * The IDE itself (every panel, the editor, search, code insight, Web Routes
 * diagram) is Nim compiled to WebAssembly (ide.wasm, run by qweb.js). What
 * stays in JavaScript is the in-browser compiler toolchain it drives:
 * the Nim compiler (nim.wasm), the C compiler (wcc), the project and site
 * folders in IndexedDB (src/vfs.js), the build pipeline, and the static site
 * template. This file exposes them as window.IdeToolchain and window.NimIDE.
 */

import { NimCompiler } from './src/nim-compiler.js';
import { WccCompiler } from './src/wcc-compiler.js';
import { compileAndRun, compileToWasm } from './src/pipeline.js';
import { createBindwebRunner } from './src/runtime/bindweb-browser-runtime.js';
import { getLibsWithFiles } from './src/libstore.js';
import { fetchManifest } from './src/libpacks.js';
import { untar } from './src/tar.js';
import {
  AREA_WORKSPACE, AREA_SITE, listFiles, readFile, writeFile, makeDir, deletePath,
  renamePath, clearArea, getFilesWithData, isLikelyBinary,
} from './src/vfs.js';
import {
  SITE_GENERATED_MARKER, RUNTIME_SITE_FILES, SITE_BOOT_JS, stripEsmExports, generateSiteIndex,
  rewriteSiteUrls, mimeFor,
} from './src/site-template.js';
import { zipFiles } from './src/zip.js';
import { installNimIDE } from './src/ai-api.js';
import { EXAMPLES } from './examples.js';

const config = { vendorUrl: './vendor', libpacksUrl: './libpacks' };
const VENDOR_FILES = [
  { path: 'nim/nim.wasm', size: 4812366, label: 'Nim compiler' },
  { path: 'nim/nim-bundle.js', size: 6566418, label: 'Nim compiler glue' },
  { path: 'wcc/cc.wasm', size: 484294, label: 'C compiler' },
  { path: 'wcc/sysroot.tar', size: 348160, label: 'C library' },
];
const OPTIMIZE_LEVELS = ['', 'O1', 'O2', 'O3', 'Os', 'Oz'];
const enc = new TextEncoder();
const dec = new TextDecoder();
const area = (a) => (a === 'site' ? AREA_SITE : AREA_WORKSPACE);
const reply = (cb, value) => { if (typeof cb === 'function') cb({ data: JSON.stringify(value === undefined ? null : value) }); };
const fail = (cb, e) => reply(cb, { ok: false, error: String((e && e.message) || e) });

/* ------------------------------------------------------------- listeners -- */

const logListeners = new Set();
let statusListener = null;
let statusText = 'Loading…';
let externalWrite = null;
let saveHook = null;

function log(msg, kind = 'info') {
  for (const fn of logListeners) {
    try { fn(String(msg), kind); } catch (e) { /* a listener failing must not stop the build */ }
  }
}

function status(text, kind = '', progress = -1) {
  statusText = text;
  if (statusListener) statusListener({ data: JSON.stringify({ text, kind, progress }) });
}

/* --------------------------------------------------- local/server folders -- */

/* When the IDE is served by ideserve (Nim), server/ide_local_server.py (Python
   stdlib), or server/ide_fs_flask.py (Flask), the project can be a real folder
   on disk instead of the browser's IndexedDB project:
   POST ./api/fs answers info/list/readAll/read/write/mkdir/remove/rename.
   On a plain static host or CDN ./api/fs does not exist and only the browser
   project is offered. */

const FS_TOKEN_KEY = 'nimide.fsToken';
const PROJECT_KEY = 'nimide.project';
const lsGet = (k) => { try { return localStorage.getItem(k); } catch (e) { return null; } };
const lsSet = (k, v) => {
  try { if (v === null) localStorage.removeItem(k); else localStorage.setItem(k, v); } catch (e) { /* private mode */ }
};
let project = { kind: 'browser', key: 'browser', label: 'Browser project' };
let projectNotice = '';
let serverFiles = new Map();   // path -> Uint8Array, the local/server folder's text files
const serverMode = () => project.kind === 'server';

async function fsCall(op, args = {}) {
  const res = await fetch('./api/fs', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'X-IDE-Fs': '1', 'X-IDE-Token': lsGet(FS_TOKEN_KEY) || '' },
    credentials: 'same-origin',
    body: JSON.stringify({ op, ...args }),
  });
  let j = null;
  try { j = await res.json(); } catch (e) { j = null; }
  if (!j || typeof j !== 'object') throw new Error(`this server has no local/server folder support (HTTP ${res.status})`);
  return j;
}

async function fsOp(op, args = {}) {
  const j = await fsCall(op, { root: project.root, ...args });
  if (!j.ok) throw new Error(j.error || 'server error');
  return j;
}

async function initProject() {
  let want = null;
  try { want = JSON.parse(lsGet(PROJECT_KEY) || 'null'); } catch (e) { want = null; }
  if (!want || want.kind !== 'server' || !want.root) return;
  try {
    const info = await fsCall('info');
    const r = info.authed && (info.roots || []).find((x) => x.id === want.root);
    if (r) {
      project = { kind: 'server', key: `server:${r.id}`, root: r.id, label: r.label, path: r.path, server: info.server || '' };
      return;
    }
    projectNotice = info.authed
      ? `The folder "${want.root}" is no longer offered by the server, so the browser project is open.`
      : 'The local/server folder needs an access token (Project menu › Open Local / Server Folder…), so the browser project is open.';
  } catch (e) {
    projectNotice = `Could not reach the local/server folder API (${e.message || e}), so the browser project is open.`;
  }
}

/** Every project file with its bytes, from IndexedDB or the local/server folder. */
async function workspaceFiles() {
  if (!serverMode()) return getFilesWithData(AREA_WORKSPACE);
  return [...serverFiles].map(([path, data]) => ({ path, data }));
}

/* ------------------------------------------------------------- toolchain -- */

let nim = null;
let wccPromise = null;
let resolveReady;
const readyPromise = new Promise((ok) => { resolveReady = ok; });

function getCompiler() {
  if (!wccPromise) {
    wccPromise = (async () => {
      const c = new WccCompiler({ vendorUrl: config.vendorUrl, onLog: log });
      await c.init();
      return c;
    })();
    wccPromise.catch(() => { wccPromise = null; });
  }
  return wccPromise;
}

async function prefetchVendor() {
  const total = VENDOR_FILES.reduce((n, f) => n + f.size, 0);
  let done = 0;
  const preloaded = new Map();
  for (const file of VENDOR_FILES) {
    let response;
    try { response = await fetch(`${config.vendorUrl}/${file.path}`); } catch (e) { continue; }
    if (!response.ok || !response.body) continue;
    const reader = response.body.getReader();
    const chunks = [];
    for (;;) {
      const { done: end, value } = await reader.read();
      if (end) break;
      chunks.push(value);
      done += value.length;
      status(`Downloading ${file.label}… ${(done / 1048576).toFixed(0)} of ${(total / 1048576).toFixed(0)} MB`,
        'busy', Math.min(1, done / total));
    }
    if (file.path.startsWith('nim/')) {
      preloaded.set(file.path.slice(4), new Blob(chunks, { type: file.path.endsWith('.wasm') ? 'application/wasm' : '' }));
    }
  }
  return preloaded;
}

let started = false;
async function start() {
  if (started) return readyPromise;
  started = true;
  try {
    const preloaded = await prefetchVendor();
    status('Starting the compiler…', 'busy', 1);
    nim = new NimCompiler({
      vendorUrl: config.vendorUrl, libpacksUrl: config.libpacksUrl, onLog: log, preloaded,
      userLibs: getLibsWithFiles,
      workspace: () => workspaceFiles(),
    });
    await Promise.all([nim.init(), getCompiler()]);
    status('Ready', 'ok');
    resolveReady(true);
  } catch (e) {
    status('The compiler failed to load', 'err');
    log(`initialization failed: ${e.message || e}`, 'error');
    resolveReady(false);
  }
  return readyPromise;
}

/* ----------------------------------------------------------- libraries -- */

let libIndex = null;   // Map '/nim/lib/system.nim' -> Uint8Array

async function loadLibs() {
  if (libIndex) return libIndex;
  const map = new Map();
  const manifest = await fetchManifest(config.libpacksUrl);
  for (const pack of manifest.packs) {
    if (!/\.tar$/.test(pack.file)) continue;
    const res = await fetch(`${config.libpacksUrl}/${pack.file}`);
    if (!res.ok) continue;
    for (const entry of untar(new Uint8Array(await res.arrayBuffer()))) {
      if (entry.type === 'dir' || !entry.data) continue;
      const parts = entry.name.split('/').filter(Boolean).slice(pack.strip || 0);
      if (!parts.length) continue;
      map.set(`${pack.mount}/${parts.join('/')}`, entry.data);
    }
  }
  for (const lib of await getLibsWithFiles().catch(() => [])) {
    for (const f of lib.files || []) map.set(`/libs/${lib.name}/${f.path}`, f.data);
  }
  libIndex = map;
  return map;
}

/* --------------------------------------------------------------- build -- */

function wasmPathFor(path) { return path.replace(/\.nim$/, '.wasm'); }

const NATIVE_ONLY_IMPORT_RE = /\b(?:asynchttpserver|asyncdispatch|asyncnet|nativesockets|posix|osproc|jester|prologue|mummy|httpbeast|httpserver|db_sqlite|db_postgres|db_mysql)\b/;

/** True when a Nim source imports native OS/POSIX networking modules not present in nim.wasm. */
function isNativeServerNim(source) {
  const text = String(source || '');
  if (!text) return false;
  let guarded = false;
  for (const rawLine of text.split('\n')) {
    const line = rawLine.replace(/#.*$/, '');
    const trimmed = line.trim();
    if (!trimmed) continue;
    if (/^when\b/.test(trimmed)) {
      if (/\b(?:wasm|emscripten|js)\b/.test(trimmed)) guarded = true;
      continue;
    }
    if (/^\S/.test(line)) guarded = false;
    if (!guarded && /^(?:import|from)\b/.test(trimmed) && NATIVE_ONLY_IMPORT_RE.test(trimmed)) {
      return true;
    }
  }
  return false;
}

/** Pick the best BindWeb WASM client .nim entry when a project mixes native server + WASM client files. */
function findBindwebClientEntry(projectFiles, wasmNimPaths) {
  if (!wasmNimPaths || !wasmNimPaths.size) return '';
  const htmlFiles = (projectFiles || [])
    .filter((f) => f && f.path && /\.html?$/i.test(f.path) && f.data)
    .sort((a, b) => {
      const rank = (p) => (p === 'web/index.html' ? 0 : p === 'index.html' ? 1 : p === 'templates/index.html' ? 2 : 3);
      return rank(a.path) - rank(b.path) || a.path.localeCompare(b.path);
    });
  for (const hf of htmlFiles) {
    const html = dec.decode(hf.data);
    const m = html.match(/<meta\s+[^>]*name=["']bindweb-entry["'][^>]*content=["']([^"']+)["']/i)
      || html.match(/<meta\s+[^>]*content=["']([^"']+)["'][^>]*name=["']bindweb-entry["']/i);
    if (m && m[1] && wasmNimPaths.has(m[1].trim())) return m[1].trim();
  }
  for (const pref of ['client/app.nim', 'main.nim']) {
    if (wasmNimPaths.has(pref)) return pref;
  }
  const sorted = [...wasmNimPaths].sort();
  return sorted.find((p) => p.startsWith('client/')) || sorted[0] || '';
}

function renderNativeServerNotice(outputEl, path) {
  outputEl.innerHTML = '';
  const card = document.createElement('div');
  card.style.cssText = 'padding:20px; font-family:system-ui,sans-serif; color:#e6edf3; line-height:1.55; max-width:560px;';
  card.innerHTML = `<div style="background:#161b26; border:1px solid #30384a; border-radius:10px; padding:16px 18px;">
    <div style="font-weight:600; font-size:15px; margin-bottom:6px; color:#93c5fd;">Native Nim Server Module</div>
    <div style="font-size:13px; color:#cbd5e1; margin-bottom:10px;"><code>${String(path).replace(/[<>&]/g, '')}</code> imports native OS networking (<code>asynchttpserver</code> / POSIX sockets), which runs on the host OS rather than inside the browser's WebAssembly sandbox.</div>
    <div style="font-size:12px; color:#94a3b8; background:#0d1117; border:1px solid #262e3d; border-radius:6px; padding:8px 10px; font-family:monospace;">nim c -r ${String(path).replace(/[<>&]/g, '')}</div>
  </div>`;
  outputEl.appendChild(card);
}

function compileSummary(result) {
  const raw = [result.error, result.nimStderr, result.nimStdout, result.cLog].filter((s) => s && s.trim()).join('\n');
  return { stage: result.stage, raw };
}

let siteRuntime = null;
async function loadRuntimeForSite() {
  if (siteRuntime) return siteRuntime;
  const map = new Map();
  for (const f of RUNTIME_SITE_FILES) {
    const res = await fetch(f.src.replace(/^\.\//, './'));
    if (!res.ok) throw new Error(`could not load ${f.src} (HTTP ${res.status})`);
    map.set(f.dest, stripEsmExports(await res.text()));
  }
  siteRuntime = map;
  return map;
}

let building = false;
async function performBuild(options = {}) {
  const { protectJavaScript, javascriptMode } = await import('./src/javascript-protection.mjs');
  const javascript = javascriptMode(options.javascript);
  const t0 = performance.now();
  if (saveHook) await saveHook();
  const projectFiles = await workspaceFiles();
  const nimFiles = projectFiles.filter((f) => f.path.endsWith('.nim'));
  const data = new Map(nimFiles.map((f) => [f.path, f.data]));
  const wasmNimPaths = new Set();
  const nativeServerPaths = [];
  for (const f of nimFiles) {
    if (isNativeServerNim(dec.decode(f.data))) nativeServerPaths.push(f.path);
    else wasmNimPaths.add(f.path);
  }
  for (const np of nativeServerPaths.sort()) {
    log(`build: skipping native OS server module ${np} (compile natively with: nim c -r ${np})`, 'info');
  }
  const requestedEntry = options.entry || 'main.nim';
  let entry = requestedEntry;
  if (!wasmNimPaths.has(entry)) {
    const fallback = findBindwebClientEntry(projectFiles, wasmNimPaths);
    if (fallback && nativeServerPaths.includes(requestedEntry)) {
      log(`build: ${requestedEntry} is a native Nim server (uses POSIX/sockets) — building BindWeb WASM client ${fallback} for Site preview`, 'info');
      entry = fallback;
    } else if (options.open && wasmNimPaths.has(options.open)) {
      entry = options.open;
    } else {
      entry = fallback;
    }
  }
  if (!entry) {
    return {
      ok: false,
      summary: nativeServerPaths.length
        ? 'No BindWeb WASM client .nim files found (only native server modules exist; run them natively with nim c -r).'
        : 'Nothing to build: add main.nim to the project.',
      deployed: [],
      skipped: [],
    };
  }
  const queue = options.entryOnly ? [entry] : [entry, ...[...wasmNimPaths].filter((p) => p !== entry).sort()];
  const optimize = OPTIMIZE_LEVELS.includes(options.optimize) ? options.optimize : '';
  const compiler = await getCompiler();
  const deployed = [];
  const skipped = [];
  const problems = [];
  log(`build: optimize: ${optimize ? `Binaryen -${optimize}` : 'off'}`, 'info');
  for (let i = 0; i < queue.length; i++) {
    const path = queue[i];
    log(`build: [${i + 1}/${queue.length}] compiling ${path}`, 'step');
    status(`Building ${path} (${i + 1}/${queue.length})…`, 'busy', i / queue.length);
    const result = await compileToWasm({
      source: dec.decode(data.get(path)), outFile: `/workspace/${path}`, nim, compiler,
      optimize: optimize || null, onLog: log,
    });
    if (!result.ok) {
      const s = compileSummary(result);
      problems.push({ path, ...s });
      if (path === entry) {
        status('Build failed', 'err');
        return { ok: false, summary: `${path} failed to compile`, deployed: [], skipped, problems };
      }
      await deletePath(AREA_SITE, wasmPathFor(path));
      log(`build: warning: ${path} failed to compile and was skipped`, 'warn');
      skipped.push(path);
      continue;
    }
    await writeFile(AREA_SITE, wasmPathFor(path), result.wasm);
    deployed.push(wasmPathFor(path));
  }
  const runtime = await loadRuntimeForSite();
  const existing = await readFile(AREA_SITE, 'index.html').catch(() => null);
  const existingText = existing ? dec.decode(existing) : null;
  if (!existingText || existingText.includes(SITE_GENERATED_MARKER)) {
    await deletePath(AREA_SITE, 'nim-runtime');
    const scripts = [
      ...RUNTIME_SITE_FILES.map((f) => ({ name: f.dest.slice('nim-runtime/'.length), code: runtime.get(f.dest) })),
      { name: 'boot.js', code: SITE_BOOT_JS },
    ];
    for (const s of scripts) s.code = await protectJavaScript(s.code, { mode: javascript });
    await writeFile(AREA_SITE, 'index.html',
      generateSiteIndex(entry, wasmPathFor(entry), scripts, { wasmManifest: deployed.slice(), javascript }));
  } else {
    for (const [dest, text] of runtime) {
      await writeFile(AREA_SITE, dest, dest.endsWith('.js') ? await protectJavaScript(text, { mode: javascript }) : text);
    }
    await writeFile(AREA_SITE, 'nim-runtime/boot.js', SITE_BOOT_JS);
  }
  for (const rec of await listFiles(AREA_SITE).catch(() => [])) {
    if (!rec.isDir && rec.path.endsWith('.wasm') && !wasmNimPaths.has(rec.path.replace(/\.wasm$/, '.nim'))) {
      await deletePath(AREA_SITE, rec.path);
    }
  }
  const seconds = ((performance.now() - t0) / 1000).toFixed(1);
  let summary = `build: deployed ${deployed.length} wasm module(s) (${deployed.join(', ')}) + index.html in ${seconds}s`;
  if (skipped.length) summary += ` — skipped ${skipped.join(', ')}`;
  log(summary, skipped.length ? 'warn' : 'ok');
  status(`Built in ${seconds}s`, 'ok');
  return { ok: true, summary, deployed, skipped, problems, seconds, entry };
}

async function runBuild(options = {}) {
  if (building) return { ok: false, summary: 'a build is already running — wait for it to finish', deployed: [], skipped: [] };
  building = true;
  try {
    if (!(await readyPromise)) return { ok: false, summary: 'the compiler is not loaded', deployed: [], skipped: [] };
    return await performBuild(options);
  } catch (e) {
    status('Build failed', 'err');
    log(`build error: ${e.message || e}`, 'error');
    return { ok: false, summary: `build error: ${e.message || e}`, deployed: [], skipped: [] };
  } finally {
    building = false;
  }
}

/* --------------------------------------------------------------- the API -- */

let siteUrls = [];
const mediaUrls = new Map();

function mediaMimeFor(path) {
  const m = mimeFor(path);
  if (m && m !== 'application/octet-stream') return m;
  const ext = String(path || '').toLowerCase().split('.').pop();
  const extra = {
    png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif',
    webp: 'image/webp', svg: 'image/svg+xml', ico: 'image/x-icon', bmp: 'image/bmp', avif: 'image/avif',
    mp4: 'video/mp4', webm: 'video/webm', ogv: 'video/ogg', mov: 'video/quicktime', m4v: 'video/mp4',
    mp3: 'audio/mpeg', wav: 'audio/wav', ogg: 'audio/ogg', m4a: 'audio/mp4', flac: 'audio/flac', aac: 'audio/aac',
    pdf: 'application/pdf', woff: 'font/woff', woff2: 'font/woff2', ttf: 'font/ttf', otf: 'font/otf',
  };
  return extra[ext] || 'application/octet-stream';
}

function sanitizeMediaName(name) {
  const base = String(name || 'file').replace(/\\/g, '/').split('/').pop() || 'file';
  const clean = base.replace(/[\x00-\x1f<>:"|?*]/g, '_').replace(/^\.+/, '');
  return clean || 'media-file';
}

async function readMediaBytes(path) {
  if (serverMode()) {
    if (serverFiles.has(path)) return serverFiles.get(path);
    const j = await fsOp('read', { path });
    if (j && typeof j.text === 'string') return enc.encode(j.text);
    return null;
  }
  return readFile(AREA_WORKSPACE, path);
}

async function uploadMediaFiles(fileList, base = 'media') {
  const prefix = String(base || 'media').replace(/^\/+|\/+$/g, '');
  const done = [];
  for (const f of Array.from(fileList || [])) {
    const clean = sanitizeMediaName(f.name);
    const path = prefix ? `${prefix}/${clean}` : clean;
    const bytes = new Uint8Array(await f.arrayBuffer());
    if (serverMode()) {
      if (isLikelyBinary(bytes)) {
        log(`media upload: ${path} is binary; local/server folders accept text/SVG files only`, 'warn');
        continue;
      }
      await fsOp('write', { path, text: dec.decode(bytes) });
      serverFiles.set(path, bytes);
    } else {
      await writeFile(AREA_WORKSPACE, path, bytes);
    }
    if (mediaUrls.has(path)) {
      const oldUrl = mediaUrls.get(path);
      mediaUrls.delete(path);
      setTimeout(() => URL.revokeObjectURL(oldUrl), 5000);
    }
    done.push(path);
  }
  return done;
}

window.IdeToolchain = {
  start(cb) { start().then((ok) => reply(cb, { ok })); },
  onStatus(cb) { statusListener = cb; status(statusText); },
  onLog(cb) { logListeners.add((msg, kind) => cb({ data: JSON.stringify({ msg, kind }) })); },
  onExternalWrite(cb) { externalWrite = cb; },
  onSave(cb) {
    // The Nim side saves its open editors when asked (before a build).
    saveHook = () => new Promise((ok) => cb({ data: '', done: ok }));
  },
  examples() { return JSON.stringify(EXAMPLES.map((e) => ({ id: e.id, label: e.label, source: e.source }))); },

  list(a, cb) {
    if (a !== 'site' && serverMode()) {
      fsOp('list').then((j) => reply(cb, j.rows.map((r) => ({ path: r.path, dir: !!r.dir, size: r.size || 0, secret: !!r.secret }))),
        (e) => fail(cb, e));
      return;
    }
    listFiles(area(a)).then((rows) => reply(cb, rows.map((r) => ({ path: r.path, dir: !!r.isDir, size: r.size || 0 }))),
      (e) => fail(cb, e));
  },
  read(a, path, cb) {
    if (a !== 'site' && serverMode()) { fsOp('read', { path }).then((j) => reply(cb, j), (e) => fail(cb, e)); return; }
    readFile(area(a), path).then((bytes) => {
      if (!bytes) return reply(cb, { ok: false, error: 'not found' });
      if (isLikelyBinary(bytes)) return reply(cb, { ok: true, binary: true, size: bytes.length });
      reply(cb, { ok: true, text: dec.decode(bytes), size: bytes.length });
    }, (e) => fail(cb, e));
  },
  readAll(a, cb) {
    // Every text file under 1 MB, for indexing and Find in Files.
    if (a !== 'site' && serverMode()) {
      fsOp('readAll').then((j) => {
        serverFiles = new Map(j.files.map((f) => [f.path, enc.encode(f.text)]));
        if (j.truncated) log(`folder: only the first ${j.files.length} text files were loaded (size limit)`, 'warn');
        reply(cb, j.files);
      }, (e) => fail(cb, e));
      return;
    }
    getFilesWithData(area(a)).then((rows) => reply(cb, rows
      .filter((f) => f.data && f.data.length < 1048576 && !isLikelyBinary(f.data))
      .map((f) => ({ path: f.path, text: dec.decode(f.data) }))), (e) => fail(cb, e));
  },
  write(a, path, text, cb) {
    if (a !== 'site' && serverMode()) {
      fsOp('write', { path, text }).then(() => { serverFiles.set(path, enc.encode(text)); reply(cb, { ok: true }); }, (e) => fail(cb, e));
      return;
    }
    writeFile(area(a), path, enc.encode(text)).then(() => reply(cb, { ok: true }), (e) => fail(cb, e));
  },
  mkdir(a, path, cb) {
    if (a !== 'site' && serverMode()) { fsOp('mkdir', { path }).then(() => reply(cb, { ok: true }), (e) => fail(cb, e)); return; }
    makeDir(area(a), path).then(() => reply(cb, { ok: true }), (e) => fail(cb, e)); },
  remove(a, path, cb) {
    if (a !== 'site' && serverMode()) {
      fsOp('remove', { path }).then((j) => {
        for (const k of [...serverFiles.keys()]) if (k === path || k.startsWith(`${path}/`)) serverFiles.delete(k);
        log(`moved ${path} to trash: ${j.trash}`, 'info');
        reply(cb, { ok: true, trash: j.trash });
      }, (e) => fail(cb, e));
      return;
    }
    deletePath(area(a), path).then((n) => reply(cb, { ok: !!n }), (e) => fail(cb, e)); },
  rename(a, from, to, cb) {
    if (a !== 'site' && serverMode()) {
      fsOp('rename', { from, to }).then(() => {
        for (const [k, v] of [...serverFiles]) {
          if (k === from || k.startsWith(`${from}/`)) { serverFiles.delete(k); serverFiles.set(to + k.slice(from.length), v); }
        }
        reply(cb, { ok: true });
      }, (e) => fail(cb, e));
      return;
    }
    renamePath(area(a), from, to).then(() => reply(cb, { ok: true }), (e) => fail(cb, e)); },

  libList(cb) { loadLibs().then((m) => reply(cb, [...m.keys()].sort()), (e) => fail(cb, e)); },
  libRead(path, cb) {
    loadLibs().then((m) => {
      const d = m.get(path);
      reply(cb, d ? { ok: true, text: dec.decode(d) } : { ok: false, error: 'not found' });
    }, (e) => fail(cb, e));
  },

  /** Nim -> C only, for the compiler's own errors on the file (Inspect Code). */
  check(path, source, cb) {
    readyPromise.then(async (ok) => {
      if (!ok) return reply(cb, { ok: false, error: 'the compiler is not loaded' });
      if (isNativeServerNim(source)) {
        return reply(cb, {
          ok: true, skippedNative: true, stderr: '',
          stdout: `Native Nim server module (${path}) uses OS/POSIX networking — check natively with: nim check ${path}`,
          ms: 0,
        });
      }
      const t0 = performance.now();
      const r = await nim.compile(source, { outFile: `/workspace/${path}` });
      reply(cb, { ok: !!r.ok, stderr: r.stderr || '', stdout: r.stdout || '', ms: Math.round(performance.now() - t0) });
    }).catch((e) => fail(cb, e));
  },

  /** Run: compile one file and start it inside `outputEl` (the Preview window). */
  run(path, source, optimize, outputEl, cb) {
    readyPromise.then(async (ok) => {
      if (!ok) return reply(cb, { ok: false, error: 'the compiler is not loaded' });
      if (building) return reply(cb, { ok: false, error: 'a build is running' });
      building = true;
      const t0 = performance.now();
      try {
        let runPath = path;
        let runSource = source;
        let resolvedPath = '';
        if (isNativeServerNim(source)) {
          const projectFiles = await workspaceFiles();
          const wasmNimPaths = new Set();
          const fileMap = new Map();
          for (const f of projectFiles) {
            if (f.path.endsWith('.nim') && f.data) {
              const txt = dec.decode(f.data);
              if (!isNativeServerNim(txt)) {
                wasmNimPaths.add(f.path);
                fileMap.set(f.path, txt);
              }
            }
          }
          const clientEntry = findBindwebClientEntry(projectFiles, wasmNimPaths);
          if (!clientEntry) {
            renderNativeServerNotice(outputEl, path);
            log(`run: ${path} is a native Nim server (run natively with: nim c -r ${path})`, 'info');
            status('Native server module', 'ok');
            return reply(cb, { ok: true, skippedNative: true, seconds: '0.0', stage: 'native', raw: '' });
          }
          log(`run: ${path} is a native Nim server (run natively with: nim c -r ${path}) — previewing BindWeb WASM client ${clientEntry}`, 'info');
          runPath = clientEntry;
          runSource = fileMap.get(clientEntry);
          resolvedPath = clientEntry;
        }
        outputEl.innerHTML = '';
        status(`Running ${runPath}…`, 'busy');
        const r = await compileAndRun({
          source: runSource, outFile: `/workspace/${runPath}`, nim, compiler: await getCompiler(),
          optimize: OPTIMIZE_LEVELS.includes(optimize) && optimize ? optimize : null,
          runtime: { createBindwebRunner }, outputEl, onLog: log,
        });
        const seconds = ((performance.now() - t0) / 1000).toFixed(1);
        status(r.ok ? `Running — compiled in ${seconds}s` : 'Run failed', r.ok ? 'ok' : 'err');
        reply(cb, { ok: !!r.ok, seconds, resolvedPath, ...compileSummary(r) });
      } catch (e) {
        status('Run failed', 'err');
        fail(cb, e);
      } finally {
        building = false;
      }
    });
  },

  build(optionsJson, cb) {
    runBuild(JSON.parse(optionsJson || '{}')).then((r) => reply(cb, r));
  },

  /** Shows the deployed Site folder in an iframe inside `outputEl`. */
  showSite(outputEl, cb) {
    getFilesWithData(AREA_SITE).then((files) => {
      const index = files.find((f) => f.path === 'index.html');
      if (!index) return reply(cb, { ok: false, error: 'Build the project first: the Site folder has no index.html.' });
      for (const u of siteUrls) URL.revokeObjectURL(u);
      siteUrls = [];
      const urls = new Map();
      for (const f of files) {
        const u = URL.createObjectURL(new Blob([f.data], { type: mimeFor(f.path) }));
        siteUrls.push(u);
        urls.set(f.path, u);
      }
      outputEl.innerHTML = '';
      const frame = document.createElement('iframe');
      frame.title = 'Site preview';
      frame.srcdoc = rewriteSiteUrls(dec.decode(index.data), urls);
      outputEl.appendChild(frame);
      reply(cb, { ok: true });
    }, (e) => fail(cb, e));
  },

  exportZip(a, cb) {
    (a === 'site' ? getFilesWithData(AREA_SITE) : workspaceFiles()).then((files) => {
      if (!files.length) return reply(cb, { ok: false, error: 'nothing to export' });
      const blob = new Blob([zipFiles(files.map((f) => ({ name: f.path, data: f.data })))], { type: 'application/zip' });
      const link = document.createElement('a');
      link.href = URL.createObjectURL(blob);
      link.download = a === 'site' ? 'site.zip' : 'project.zip';
      link.click();
      setTimeout(() => URL.revokeObjectURL(link.href), 10000);
      reply(cb, { ok: true, files: files.length });
    }, (e) => fail(cb, e));
  },

  /** Imports files the user picked or dropped into the project. */
  importFiles(fileList, base, cb) {
    (async () => {
      const done = [];
      for (const f of Array.from(fileList || [])) {
        const rel = (f.webkitRelativePath || f.name);
        const path = base ? `${base}/${rel}` : rel;
        const bytes = new Uint8Array(await f.arrayBuffer());
        if (serverMode()) {
          if (isLikelyBinary(bytes)) { log(`upload: ${path} is binary; local/server folders take text files only`, 'warn'); continue; }
          await fsOp('write', { path, text: dec.decode(bytes) });
          serverFiles.set(path, bytes);
        } else {
          await writeFile(AREA_WORKSPACE, path, bytes);
        }
        done.push(path);
      }
      reply(cb, done);
    })().catch((e) => fail(cb, e));
  },

  readMediaUrl(path, cb) {
    (async () => {
      if (mediaUrls.has(path)) return reply(cb, { ok: true, url: mediaUrls.get(path) });
      const bytes = await readMediaBytes(path);
      if (!bytes) return reply(cb, { ok: false, error: 'not found' });
      if (mediaUrls.has(path)) return reply(cb, { ok: true, url: mediaUrls.get(path) });
      const url = URL.createObjectURL(new Blob([bytes], { type: mediaMimeFor(path) }));
      mediaUrls.set(path, url);
      reply(cb, { ok: true, url });
    })().catch((e) => fail(cb, e));
  },
  uploadMedia(fileList, base, cb) {
    uploadMediaFiles(fileList, base).then((done) => reply(cb, done), (e) => fail(cb, e));
  },
  downloadMedia(path, cb) {
    (async () => {
      const bytes = await readMediaBytes(path);
      if (!bytes) return reply(cb, { ok: false, error: 'not found' });
      const blob = new Blob([bytes], { type: mediaMimeFor(path) });
      const link = document.createElement('a');
      link.href = URL.createObjectURL(blob);
      link.download = String(path).split('/').pop() || 'download';
      link.click();
      setTimeout(() => URL.revokeObjectURL(link.href), 10000);
      reply(cb, { ok: true });
    })().catch((e) => fail(cb, e));
  },
  bindMediaDrop(el, base, cb) {
    if (!el || typeof el.addEventListener !== 'function') return;
    const stop = (e) => { e.preventDefault(); e.stopPropagation(); };
    el.addEventListener('dragenter', (e) => { stop(e); el.classList.add('drag-over'); });
    el.addEventListener('dragover', (e) => { stop(e); el.classList.add('drag-over'); });
    el.addEventListener('dragleave', (e) => {
      if (e.target === el) el.classList.remove('drag-over');
    });
    el.addEventListener('drop', (e) => {
      stop(e);
      el.classList.remove('drag-over');
      const fl = e.dataTransfer && e.dataTransfer.files;
      if (!fl || !fl.length) return;
      uploadMediaFiles(fl, base).then((done) => reply(cb, done), (err) => fail(cb, err));
    });
  },

  readClipboard(cb) {
    if (!navigator.clipboard || !navigator.clipboard.readText) return reply(cb, null);
    navigator.clipboard.readText().then((t) => reply(cb, t), () => reply(cb, null));
  },

  /** The open project: {kind: 'browser'|'server', key, label, root?, path?, server?, notice}. */
  projectInfo() { return JSON.stringify({ ...project, notice: projectNotice }); },
  /** What ./api/fs offers: {ok, enabled, authed, server, roots?} or {ok: false} on a static host. */
  serverInfo(cb) {
    fsCall('info').then((j) => reply(cb, j), (e) => reply(cb, { ok: false, enabled: false, error: String(e.message || e) }));
  },
  setServerToken(token, cb) {
    lsSet(FS_TOKEN_KEY, String(token || '').trim() || null);
    fsCall('info').then((j) => reply(cb, j), (e) => fail(cb, e));
  },
  /** Opens another project ({kind: 'browser'} or {kind: 'server', root}) by reloading the IDE. */
  openProject(json) {
    lsSet(PROJECT_KEY, json);
    location.reload();
  },
  /** Loads a multi-file or single-file example into the Browser Project (IndexedDB), leaving local/server folders untouched. */
  loadExample(payloadJson, cb) {
    (async () => {
      const spec = JSON.parse(payloadJson || '{}');
      const list = Array.isArray(spec.files) ? spec.files : [];
      if (!list.length) return reply(cb, { ok: false, error: 'empty example' });
      await clearArea(AREA_WORKSPACE);
      await clearArea(AREA_SITE).catch(() => {});
      for (const f of list) {
        await writeFile(AREA_WORKSPACE, f.path, enc.encode(String(f.content || '')));
      }
      if (serverMode()) {
        lsSet(PROJECT_KEY, JSON.stringify({ kind: 'browser' }));
        lsSet('nimide.layout', null);
        if (spec.entry) lsSet('nimide.entryAfterLoad', spec.entry);
        const diag = spec.diagramUrl || (spec.openDiagram ? 'diagram://routes' : '');
        lsSet('nimide.openAfterLoad', diag || spec.entry || list[0].path);
        reply(cb, { ok: true, reloaded: true, count: list.length });
        setTimeout(() => location.reload(), 30);
        return;
      }
      reply(cb, { ok: true, reloaded: false, count: list.length });
    })().catch((e) => fail(cb, e));
  },

  version() { return '2.0.0'; },
};

/* The programmatic API: file calls go straight to the workspace/site
   folders; a write over an open file reaches its editor. */
installNimIDE({
  version: '2.0.0',
  ready: () => readyPromise,
  status: () => statusText,
  runBuild: (options) => runBuild(options),
  addLogListener: (fn) => { logListeners.add(fn); return () => logListeners.delete(fn); },
  saveOpenFile: () => (saveHook ? saveHook() : Promise.resolve()),
  syncEditor: (path, text) => { if (externalWrite) externalWrite({ data: JSON.stringify({ path, text }) }); },
  refreshTrees: () => { if (externalWrite) externalWrite({ data: JSON.stringify({ refresh: true }) }); },
});

/* Seed an empty project with the first example, then start the IDE. */
(async () => {
  await initProject();
  if (!serverMode()) {
    try {
      const rows = await listFiles(AREA_WORKSPACE);
      if (!rows.some((r) => !r.isDir)) await writeFile(AREA_WORKSPACE, 'main.nim', enc.encode(EXAMPLES[0].source));
    } catch (e) { /* no IndexedDB: the IDE still edits in memory */ }
  }
  const script = document.createElement('script');
  script.src = `qweb.js${document.querySelector('meta[name="ide-version"]') ? `?v=${document.querySelector('meta[name="ide-version"]').content}` : ''}`;
  document.head.appendChild(script);
})();
