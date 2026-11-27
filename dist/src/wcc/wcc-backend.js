// wcc-backend.js -- how a Nim-generated C file becomes a wcc translation unit,
// and how wcc links them. Shared by the IDE (wcc-compiler.js) and the Node
// test tools; dependency-free ESM.

// Index of the `}` matching the `{` at `open`, skipping strings, chars, comments.
function matchBrace(s, open) {
  let depth = 0;
  for (let i = open; i < s.length; i++) {
    const c = s[i];
    if (c === '"' || c === "'") { for (i++; i < s.length && s[i] !== c; i++) if (s[i] === '\\') i++; }
    else if (c === '/' && s[i + 1] === '*') { const e = s.indexOf('*/', i + 2); i = e < 0 ? s.length : e + 1; }
    else if (c === '/' && s[i + 1] === '/') { const e = s.indexOf('\n', i); i = e < 0 ? s.length : e; }
    else if (c === '{') depth++;
    else if (c === '}' && --depth === 0) return i;
  }
  return -1;
}

/**
 * Nim's goto-based exceptions jump forward into blocks:
 *   `goto L; ... if (COND) { L:; body }`  and  `goto L; ... { L:; body }`.
 * wcc emits structured wasm control flow and only supports forward jumps to
 * labels in the same or an enclosing block, so both shapes are rewritten
 * into equivalent code without jumps into blocks:
 *   `if (!(COND)) goto L_skip; L: ;{ body } L_skip: ;`   and   `L: ;{ body }`.
 * @returns {{text: string, count: number}}
 */
export function hoistNimLabels(src) {
  let count = 0;
  let s = src;
  const re = /if \(([^\n{]*)\) \{(\s*)([A-Za-z_]\w*):;/g;
  let m;
  while ((m = re.exec(s))) {
    const open = m.index + m[0].indexOf('{');
    const close = matchBrace(s, open);
    if (close < 0 || /^\s*else\b/.test(s.slice(close + 1, close + 20))) continue;
    const [, cond, ws, label] = m;
    const head = `if (!(${cond})) goto ${label}_skip; ${label}: ;{${ws}`;
    s = s.slice(0, m.index) + head + s.slice(m.index + m[0].length, close + 1) + ` ${label}_skip: ;` + s.slice(close + 1);
    re.lastIndex = m.index + head.length;
    count++;
  }
  // Only standalone blocks (after `;`, `{` or `}`), never an if/else/loop body.
  s = s.replace(/([;{}]\s*)\{(\s*)([A-Za-z_]\w*):\s*;/g, (_, pre, ws, l) => (count++, `${pre}${l}: ;{${ws}`));
  return { text: s, count };
}

/**
 * Nim's {.computedGoto.} uses GCC's labels-as-values:
 *   static void* T[N] = {&&L0, &&L1, ...};   (block locals)
 *   ...; goto *T[e0];
 *   { decls; L0: body0; goto *T[e1]; }
 *   { decls; L1: body1; goto *T[e2]; } ...
 * wcc has no label addresses; the same control flow as standard C:
 *   int T_cg = 0; ...; T_cg = (e0); while (1) { switch (T_cg) {
 *   case 0: { decls; body0; { T_cg = (e1); continue; } } ... } }
 * Leaving the loop (Nim `break`/`return`) is a forward goto to a label after
 * it, which wcc supports.
 * @returns {{text: string, count: number}}
 */
export function rewriteComputedGoto(src) {
  let s = src, count = 0;
  const declRe = /static void\* (\w+)\[(\d+)\] = \{((?:&&\w+, )*&&\w+)\};/g;
  let m;
  while ((m = declRe.exec(s))) {
    const [decl, table] = m;
    const labels = m[3].split(', ').map((x) => x.slice(2));
    const index = new Map(labels.map((l, i) => [l, i]));
    const cg = `${table}_cg`;
    const gotoRe = new RegExp(`goto \\*${table}\\[(.*?)\\];`, 'g');
    // 1. the table becomes the state variable
    s = s.slice(0, m.index) + `int ${cg} = 0;` + s.slice(m.index + decl.length);
    // 2. the first dispatch opens the loop
    gotoRe.lastIndex = m.index;
    const first = gotoRe.exec(s);
    if (!first) throw new Error(`computed goto: no dispatch for ${table}`);
    const open = `${cg} = (${first[1]}); while (1) { switch (${cg}) {`;
    s = s.slice(0, first.index) + open + s.slice(first.index + first[0].length);
    // 3. each following block holding table labels becomes a case
    let p = first.index + open.length;
    for (;;) {
      const ws = /^\s*/.exec(s.slice(p))[0].length;
      const start = p + ws;
      if (s[start] !== '{') break;
      const end = matchBrace(s, start);
      if (end < 0) break;
      let block = s.slice(start, end + 1);
      const cases = [];
      block = block.replace(/^[ \t]*(\w+):\n/gm, (line, label) => {
        if (!index.has(label)) return line;
        cases.push(index.get(label));
        return '';
      });
      if (!cases.length) break;
      block = block.replace(gotoRe, (_, e) => `{ ${cg} = (${e}); continue; }`);
      const repl = `${cases.map((c) => `case ${c}:`).join(' ')} ${block}`;
      s = s.slice(0, start) + repl + s.slice(end + 1);
      p = start + repl.length;
    }
    s = s.slice(0, p) + ' } }' + s.slice(p);
    declRe.lastIndex = m.index;
    count++;
  }
  return { text: s, count };
}

// ---- post-link passes ---------------------------------------------------------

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

/**
 * Rename an import module (e.g. wcc libc's "wasi_snapshot_preview1" to
 * "wasi_unstable", the name every existing bindweb host — and every app
 * built by earlier IDE versions — imports). Only the import section changes.
 */
export function renameImportModule(bytes, from, to) {
  const enc = new TextEncoder(), dec = new TextDecoder();
  let p = 8;
  while (p < bytes.length) {
    const secStart = p, id = bytes[p++];
    let size; [size, p] = readU32(bytes, p);
    const body = p, end = p + size;
    if (id !== 2) { p = end; continue; }
    let count; [count, p] = readU32(bytes, body);
    const out = [...writeU32(count)];
    let changed = false;
    for (let i = 0; i < count; i++) {
      let len; [len, p] = readU32(bytes, p);
      let mod = dec.decode(bytes.subarray(p, p + len)); p += len;
      if (mod === from) { mod = to; changed = true; }
      const m = enc.encode(mod);
      out.push(...writeU32(m.length), ...m);
      const rest = p;
      let nlen; [nlen, p] = readU32(bytes, p); p += nlen;
      const kind = bytes[p++];
      if (kind === 0) { [, p] = readU32(bytes, p); }                       // func: type index
      else if (kind === 1) { p++; const f = bytes[p++]; [, p] = readU32(bytes, p); if (f & 1) [, p] = readU32(bytes, p); } // table
      else if (kind === 2) { const f = bytes[p++]; [, p] = readU32(bytes, p); if (f & 1) [, p] = readU32(bytes, p); }      // memory
      else if (kind === 3) { p += 2; }                                     // global: valtype, mut
      else if (kind === 4) { p++; [, p] = readU32(bytes, p); }             // tag
      else throw new Error(`import kind ${kind} not supported`);
      out.push(...bytes.subarray(rest, p));
    }
    if (!changed) return bytes;
    const section = [2, ...writeU32(out.length), ...out];
    const result = new Uint8Array(bytes.length - (end - secStart) + section.length);
    result.set(bytes.subarray(0, secStart), 0);
    result.set(section, secStart);
    result.set(bytes.subarray(end), secStart + section.length);
    return result;
  }
  return bytes;
}

/**
 * The default post-link passes for wcc output, applied in order. Each pass is
 * (bytes) => bytes; callers can append their own (the IDE adds stripping and,
 * when asked, the Binaryen optimizer).
 */
export const DEFAULT_POST_LINK = [
  ['wasi-module', (b) => renameImportModule(b, 'wasi_snapshot_preview1', 'wasi_unstable')],
];

/** Link flags: host imports allowed (the bindweb env), a 1 MB stack
 *  (wcc's default is 8 KB), and every non-hidden function exported like
 *  wasm-ld's --export-dynamic. */
export const WCC_LINK_FLAGS = ['-Wl,--allow-undefined', '-Wl,--export-dynamic', '-Wl,--export-table', '--stack-size=1048576'];

/** Drop the per-TU lines the prologue replaces (same as pipeline.js stripNimPrologue). */
export function stripNimPrologue(c) {
  return c.split('\n')
    .filter((l) => !/^#include\s+["<](?:\/lib\/)?nimbase\.h[">]\s*$/.test(l))
    .filter((l) => !/^#define NIM_INTBITS/.test(l))
    .filter((l) => !/^#define NIM_EmulateOverflowChecks/.test(l))
    .filter((l) => !/^#undef (LANGUAGE_C|MIPSEB|MIPSEL|PPC|R3000|R4000|i386|linux|mips|near|far|powerpc|unix)\s*$/.test(l))
    .join('\n');
}

/** Nim's 3-arg main -> the 2-arg form crt calls (same as pipeline.js fixNimMain). */
export function fixNimMain(c) {
  return c.replace(/int main\(int (\w+), char\*\* (\w+), char\*\* (\w+)\) \{/,
    'int main(int $1, char** $2) {\n\tchar** $3 = (char**)0;');
}

/**
 * Assemble a wcc TU from one Nim-generated C file (raw, as nim wrote it).
 * Nim built with -d:nimEmulateOverflowChecks defines nimAddInt & co. itself
 * and says so with `#define NIM_EmulateOverflowChecks`; that define is kept
 * so nimbase.h doesn't add its builtin-based macros on top.
 * @param {string} prologue contents of wcc-prologue.h
 * @param {string} nimbase contents of nimbase.h
 */
export function buildWccTU(name, raw, prologue, nimbase) {
  const emulate = /^#define NIM_EmulateOverflowChecks/m.test(raw);
  const cg = rewriteComputedGoto(fixNimMain(stripNimPrologue(raw)));
  const { text: body, count: hoisted } = hoistNimLabels(cg.text);
  const count = hoisted + cg.count;
  const mode = emulate ? '#define NIM_EmulateOverflowChecks\n' : '';
  return { code: `${prologue}\n${mode}${nimbase}\n/* ===== ${name} ===== */\n${body}\n`, rewrites: count };
}

/** Same as pipeline.js RAISE_STUB_C: WASI has no signals. */
export const RAISE_STUB_C = '__attribute__((weak)) int raise(int sig) { (void)sig; return 0; }\n';

/** The bindweb C runtime as one TU (same as pipeline.js buildBindwebRuntimeTU). */
export function buildBindwebRuntimeTU(runtimeC, runtimeH) {
  const inlined = runtimeC.replace(/#include\s+"bindweb_runtime\.h"/g, runtimeH);
  return `#include <string.h>\n${inlined}`;
}
