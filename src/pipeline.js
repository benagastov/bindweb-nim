/**
 * pipeline.js — orchestrates the full in-browser build:
 *
 *   Nim source --(nim.wasm)--> C files --(wcc fixups)--> wcc (cc.wasm)
 *     --> app.wasm --(post-link passes)--> --(bindweb env + WASI shim)--> app
 *
 * C compiler: wcc (web/src/wcc-compiler.js; prologue and fixups in
 * web/src/wcc/wcc-backend.js). Post-link passes, in order:
 *   1. wcc's own (DEFAULT_POST_LINK: WASI module name),
 *   2. strip names / producers / debug metadata (wasm-obfuscate.js),
 *   3. optionally Binaryen's optimizer (wasm-optimize.js), when `optimize`
 *      is 'O1' | 'O2' | 'O3' | 'Os' | 'Oz'.
 *
 * The run step lives in runtime/run-wasm.js (with the WASI shim in
 * runtime/wasi-shim.js) so the SAME code can be inlined into the static
 * site produced by the Build button — see site-template.js.
 */

import { createWasiShim, ProcExit } from './runtime/wasi-shim.js';
import { runWasmApp } from './runtime/run-wasm.js';
import { obfuscateWasm } from './wasm-obfuscate.js';

/**
 * The C step. Kept as this exact statement: headless build drivers
 * can instrument
 * `const link = await compiler.compileAndLink(cfiles)` as it is served.
 * @param {import('./wcc-compiler.js').WccCompiler} compiler
 * @param {Array<{name: string, code: string}>} cfiles translation units
 */
async function compileC(compiler, cfiles) {
  const link = await compiler.compileAndLink(cfiles);
  return link;
}

/**
 * Compile Nim source to a linked app.wasm (steps 1–3 of the pipeline).
 *
 * This is the shared core of both the Run button (compileAndRun below,
 * which additionally instantiates the wasm in the page) and the Build
 * button (main.js, which stores the wasm into the deployed-site folder).
 *
 * @param {object} args
 * @param {string} args.source Nim source code of the entry file
 * @param {string} [args.outFile] MEMFS path of the entry file
 *   (default: /project/main.nim; multi-file projects pass
 *   /workspace/<entry> — see nim-compiler.js `workspace` option)
 * @param {import('./nim-compiler.js').NimCompiler} args.nim initialized NimCompiler
 * @param {import('./wcc-compiler.js').WccCompiler} args.compiler initialized WccCompiler
 * @param {string} [args.optimize] Binaryen level ('O1'|'O2'|'O3'|'Os'|'Oz'), or none
 * @param {(msg: string, kind?: string) => void} [args.onLog] log sink
 * @returns {Promise<{ok: boolean, stage: string, wasm: Uint8Array|null,
 *   nimStdout: string, nimStderr: string, cLog: string, error?: string}>}
 */
export async function compileToWasm({ source, outFile, nim, compiler, optimize = null, onLog = () => {} }) {
  const result = { ok: false, stage: 'nim', wasm: null, nimStdout: '', nimStderr: '', cLog: '' };

  // -- Step 1: Nim -> C --------------------------------------------------
  onLog('=== step 1: Nim -> C (nim.wasm) ===', 'step');
  const nimResult = await nim.compile(source, outFile ? { outFile } : undefined);
  result.nimStdout = nimResult.stdout;
  result.nimStderr = nimResult.stderr;
  if (nimResult.stdout.trim()) {
    for (const line of nimResult.stdout.trim().split('\n')) onLog(line, 'stdout');
  }
  if (nimResult.stderr.trim()) {
    for (const line of nimResult.stderr.trim().split('\n')) onLog(line, 'stderr');
  }
  if (!nimResult.ok) {
    result.error = `nim compile failed (rc=${nimResult.rc}, ${nimResult.cfiles.length} C files)`;
    onLog(result.error, 'error');
    return result;
  }
  onLog(`nim: ok, ${nimResult.cfiles.length} translation units`, 'ok');

  // -- Step 2: C fixups -------------------------------------------------------
  // The bindweb C runtime comes from the bindweb libpack, via the nim module
  // FS (optional so plain Nim programs build without the pack).
  onLog('=== step 2: C fixups ===', 'step');
  const decoder = new TextDecoder();
  const runtimeCBytes = nim.readLibFile('/bindweb/c/bindweb_runtime.c');
  const runtimeHBytes = nim.readLibFile('/bindweb/c/bindweb_runtime.h');
  const runtimeC = runtimeCBytes && runtimeHBytes ? decoder.decode(runtimeCBytes) : null;
  const runtimeH = runtimeC ? decoder.decode(runtimeHBytes) : null;
  if (!runtimeC) onLog('fixups: bindweb C runtime not found at /bindweb/c/ — continuing without it', 'warn');
  const { tus: cfiles, rewrites } = compiler.prepare({
    cfiles: nimResult.cfiles, nimbase: nim.nimbaseHeader, runtimeC, runtimeH,
  });
  onLog(`fixups: wcc prologue, ${rewrites} control-flow rewrites, raise-stub.c${runtimeC ? ' + bindweb_runtime.c' : ''} (${cfiles.length} TUs)`, 'info');

  // -- Step 3: C -> WASM (wcc) ------------------------------------------------
  onLog('=== step 3: C -> WASM (wcc) ===', 'step');
  result.stage = 'c';
  const link = await compileC(compiler, cfiles);
  result.cLog = link.log;
  if (!link.ok) {
    for (const line of link.log.split('\n')) if (line.trim()) onLog(line, 'stderr');
    result.error = 'C compile/link failed';
    onLog(result.error, 'error');
    return result;
  }
  onLog(`wcc: linked app.wasm (${link.wasm.length} bytes)`, 'ok');

  // -- Step 3b: strip names / producers / debug metadata ----------------------
  let wasm = obfuscateWasm(link.wasm, { decoy: false, stripDebug: true });
  onLog(`release: stripped names, producers and debug metadata (not encryption) ` +
    `(${link.wasm.length} bytes -> ${wasm.length} bytes)`, 'info');

  // -- Step 3c: optimize (Binaryen), when asked -------------------------------
  if (optimize) {
    onLog(`=== step 3c: optimize (Binaryen -${optimize}) ===`, 'step');
    const before = wasm.length;
    const opt = await compiler.optimize(wasm, optimize);
    wasm = opt.wasm;
    onLog(`optimize: -${optimize} ${opt.mode} in ${Math.round(opt.ms)} ms (${before} bytes -> ${wasm.length} bytes)`, 'ok');
  }

  result.ok = true;
  result.wasm = wasm;
  return result;
}

/**
 * Compile Nim source and run the resulting wasm app.
 *
 * @param {object} args
 * @param {string} args.source Nim source code
 * @param {string} [args.outFile] MEMFS path of the entry file
 * @param {import('./nim-compiler.js').NimCompiler} args.nim initialized NimCompiler
 * @param {import('./wcc-compiler.js').WccCompiler} args.compiler initialized WccCompiler
 * @param {string} [args.optimize] see compileToWasm
 * @param {{createBindwebRunner: (el: HTMLElement) => object}} args.runtime
 *   the bindweb browser runtime (web/src/runtime/bindweb-browser-runtime.js)
 * @param {HTMLElement} [args.outputEl] DOM container the app renders into
 *   (extension of the SPEC §4 signature: the runner needs a mount point;
 *   defaults to document.body)
 * @param {(msg: string, kind?: string) => void} [args.onLog] log sink;
 *   kind is one of 'step' | 'info' | 'ok' | 'warn' | 'error' | 'stdout' | 'stderr'
 * @returns {Promise<{ok: boolean, stage: string, nimStdout: string,
 *   nimStderr: string, cLog: string, error?: string}>}
 */
export async function compileAndRun({ source, outFile, nim, compiler, optimize = null, runtime, outputEl, onLog = () => {} }) {
  if (!outputEl) {
    if (typeof document === 'undefined' || !document.body) {
      throw new Error('pipeline: outputEl is required outside a DOM (bindweb app mount point)');
    }
    outputEl = document.body;
  }
  if (!runtime || typeof runtime.createBindwebRunner !== 'function') {
    throw new Error('pipeline: runtime must provide createBindwebRunner(el)');
  }

  const result = await compileToWasm({ source, outFile, nim, compiler, optimize, onLog });
  if (!result.ok) return result;

  // -- Step 4: instantiate + run (ported from legacy IDE step 3) ---------
  onLog('=== step 4: run with bindweb runtime ===', 'step');
  result.stage = 'run';
  const ran = await runWasmApp({
    wasmBytes: result.wasm,
    outputEl,
    onLog,
    createBindwebRunner: runtime.createBindwebRunner,
    createWasiShim,
    ProcExit,
  });
  result.ok = ran.ok;
  if (!ran.ok) result.error = ran.error;
  return result;
}
