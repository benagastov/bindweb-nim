#!/usr/bin/env node
// Refreshes the public Nim BindWeb WASM IDE web shell & assets in dist/:
//
//   node tools/build.mjs [--no-wasm]
//
// Rebuilds dist/icons.svg, dist/index.html, dist/ide.css, dist/tokens.css,
// dist/toolchain.js, dist/src/site-template.js, dist/fonts/, and dist/build.json
// while preserving the bundled dist/ide.wasm, dist/vendor/, and dist/libpacks/.
import {cpSync, copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync,
  statSync, writeFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {dirname, join, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const IDE = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const ICONS = process.env.OPENIDEA_ICONS || join(IDE, 'web', 'icons');
const DIST = join(IDE, 'dist');

function buildSprite() {
  const names = new Set(['nim', 'custom/menu']);
  for (const f of readdirSync(join(IDE, 'nim', 'ide'))) {
    const text = readFileSync(join(IDE, 'nim', 'ide', f), 'utf8');
    for (const m of text.matchAll(/"([a-zA-Z]+\/[a-zA-Z0-9@]+)"/g)) names.add(m[1]);
  }
  const symbols = [];
  const missing = [];
  for (const name of [...names].sort()) {
    for (const variant of ['', '_dark']) {
      const file = join(ICONS, `${name}${variant}.svg`);
      if (!existsSync(file)) {
        if (variant === '' && !existsSync(join(ICONS, `${name}.svg`))) missing.push(name);
        continue;
      }
      const svg = readFileSync(file, 'utf8').replace(/<!--[^]*?-->/g, '').trim();
      const viewBox = (/viewBox="([^"]+)"/.exec(svg) || [0, '0 0 16 16'])[1];
      const root = (/^<svg[^>]*>/.exec(svg) || [''])[0];
      const keep = [...root.matchAll(/\s(fill|stroke|stroke-width|fill-rule|clip-rule)="([^"]*)"/g)]
        .map((m) => ` ${m[1]}="${m[2]}"`).join('');
      const inner = svg.replace(/^<svg[^>]*>/, '').replace(/<\/svg>\s*$/, '');
      symbols.push(`<symbol id="${name}${variant}" viewBox="${viewBox}"${keep}>${inner}</symbol>`);
    }
  }
  const ids = new Set(symbols.map((s) => /id="([^"]+)"/.exec(s)[1]));
  for (const id of [...ids]) {
    if (!id.endsWith('_dark') && !ids.has(id + '_dark')) {
      const light = symbols.find((s) => s.startsWith(`<symbol id="${id}"`));
      symbols.push(light.replace(`id="${id}"`, `id="${id}_dark"`));
    }
  }
  const real = missing.filter((n) => /^(general|nodes|toolwindows|run|build|status|bookmarks|fileTypes|actions|vcs|gutter|codeInsight)\//.test(n));
  if (real.length) console.warn('[ide] icons not found:', real.join(', '));
  return `<svg xmlns="http://www.w3.org/2000/svg" style="display:none">${symbols.join('')}</svg>`;
}

mkdirSync(DIST, {recursive: true});
for (const f of ['toolchain.js', 'ide.css', 'tokens.css']) {
  copyFileSync(join(IDE, 'web', f), join(DIST, f));
}
const siteTpl = join(IDE, 'web', 'src-public', 'site-template.js');
if (existsSync(siteTpl)) {
  mkdirSync(join(DIST, 'src'), {recursive: true});
  copyFileSync(siteTpl, join(DIST, 'src', 'site-template.js'));
}
writeFileSync(join(DIST, 'icons.svg'), buildSprite());
cpSync(join(IDE, 'web', 'fonts'), join(DIST, 'fonts'), {recursive: true});
for (const f of ['NOTICE', 'LICENSE-OpenIDEA-Apache-2.0.txt']) {
  if (existsSync(join(IDE, f))) copyFileSync(join(IDE, f), join(DIST, f));
}

const version = createHash('sha256').update(Buffer.concat(['ide.wasm', 'qweb.js', 'toolchain.js', 'ide.css', 'icons.svg']
  .filter((f) => existsSync(join(DIST, f))).map((f) => readFileSync(join(DIST, f))))).digest('hex').slice(0, 12);
const sprite = readFileSync(join(DIST, 'icons.svg'), 'utf8');
const page = readFileSync(join(IDE, 'web', 'index.html'), 'utf8')
  .replaceAll('{{VERSION}}', version)
  .replace('{{ICONS}}', sprite);
writeFileSync(join(DIST, 'index.html'), page);
writeFileSync(join(DIST, 'build.json'), JSON.stringify({version, built: new Date().toISOString()}, null, 2) + '\n');
const wasm = existsSync(join(DIST, 'ide.wasm')) ? statSync(join(DIST, 'ide.wasm')).size : 0;
console.log(`[ide] dist ready: ${DIST} (ide.wasm ${(wasm / 1024).toFixed(0)} KB, v=${version})`);
