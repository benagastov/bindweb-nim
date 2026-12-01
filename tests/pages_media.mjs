// End-to-end browser tests for publicversion Pages & Posts + Media Library.
//   node tests/pages_media.mjs
import {chromium} from './playwright.mjs';
import {createServer} from 'node:http';
import {createReadStream, existsSync, statSync} from 'node:fs';
import {dirname, extname, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const __dir = dirname(fileURLToPath(import.meta.url));
const distDir = resolve(__dir, '..', 'dist');

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.wasm': 'application/wasm',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.json': 'application/json; charset=utf-8',
  '.woff2': 'font/woff2',
  '.tar': 'application/octet-stream',
};

async function startStaticServer(root) {
  const srv = createServer((req, res) => {
    const rawPath = (req.url || '/').split('?')[0];
    const rel = rawPath === '/' ? 'index.html' : decodeURIComponent(rawPath.replace(/^\/+/, ''));
    const full = resolve(root, rel);
    if (!full.startsWith(root) || !existsSync(full) || statSync(full).isDirectory()) {
      res.writeHead(404); res.end('Not found'); return;
    }
    res.writeHead(200, {
      'Content-Type': MIME[extname(full)] || 'application/octet-stream',
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
    });
    createReadStream(full).pipe(res);
  });
  await new Promise((ok) => srv.listen(0, '127.0.0.1', ok));
  return {srv, url: `http://127.0.0.1:${srv.address().port}/`};
}

let srv = null;
let url = process.env.IDE_URL || '';
if (!url) {
  const s = await startStaticServer(distDir);
  srv = s.srv;
  url = s.url;
}

const browser = await chromium.launch({executablePath: process.env.CHROME || '/usr/bin/chromium', headless: true});
const context = await browser.newContext({viewport: {width: 1440, height: 900}, acceptDownloads: true});
const page = await context.newPage();
const errors = [];
page.on('pageerror', (e) => errors.push('pageerror: ' + e.message));
page.on('console', (m) => { if (m.type() === 'error') errors.push('console: ' + m.text()); });

let failed = 0;
const check = (name, ok, detail = '') => {
  console.log((ok ? 'PASS ' : 'FAIL ') + name + (ok ? '' : ' — ' + detail));
  if (!ok) failed++;
};

const SEED = {
  'server.nim': `import asynchttpserver

proc handle(req: Request, path: string) =
  if path == "/" and req.reqMethod == HttpGet: discard
  if path == "/about" and req.reqMethod == HttpGet: discard
  if path.startsWith("/posts/") and req.reqMethod == HttpGet: discard
`,
  'index.html': `<!doctype html><html><head><title>Home</title><meta name="status" content="published"></head><body><h1>Welcome</h1></body></html>
`,
  'pages/about.html': `<!doctype html><html><head><title>About Us</title><meta name="slug" content="/about"><meta name="status" content="published"></head><body><h1>About Us</h1></body></html>
`,
  'posts/hello-world.md': `---
title: "Hello BindWeb"
slug: /posts/hello-world
status: published
date: 2026-11-28
categories: [Engineering]
tags: [nim, wasm]
---

# Hello BindWeb
`,
  'media/logo.svg': `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64"><rect width="64" height="64" rx="12" fill="#2f6feb"/></svg>
`,
};

try {
  await page.goto(url);
  await page.waitForFunction(() => window.NimIDE);
  await page.evaluate(async (seed) => {
    for (const f of await window.NimIDE.listFiles()) if (!f.isDir) await window.NimIDE.deletePath(f.path);
    for (const [k, v] of Object.entries(seed)) await window.NimIDE.writeFile(k, v);
    localStorage.clear();
  }, SEED);
  await page.reload();
  await page.waitForSelector('body.ready');
  await page.waitForTimeout(1200);

  await page.locator('.stripe button[title*="Pages & Posts"]').click();
  await page.waitForSelector('.pp-row');
  await page.waitForTimeout(300);
  const tabsText = (await page.locator('.pp-tab').allTextContents()).join(' | ');
  check('public: Pages & Posts shows All (3) / Pages (2) / Posts (1)', tabsText.includes('All (3)') && tabsText.includes('Pages (2)') && tabsText.includes('Posts (1)'), tabsText);
  check('public: About Us pairs with /about route', (await page.locator('.pp-row[data-path="pages/about.html"] .pp-route-chip.linked').textContent()).includes('/about'));

  await page.locator('.tw-header button[title="Open Web Routes Diagram"]').click();
  await page.waitForSelector('.diag-bar');
  await page.waitForTimeout(400);
  check('public: Web Routes Diagram shows Pages & Posts shortcut', await page.locator('.diag-bar button', {hasText: 'Pages & Posts'}).isVisible());

  await page.locator('.stripe button[title*="Media Library"]').click();
  await page.waitForSelector('.ml-card[data-path="media/logo.svg"]');
  await page.waitForTimeout(300);
  const svgSrc = await page.locator('.ml-card[data-path="media/logo.svg"] img.ml-thumb-img').getAttribute('src');
  check('public: Media Library loads SVG blob preview', !!svgSrc && svgSrc.startsWith('blob:'), svgSrc || 'empty');

  await page.evaluate(() => {
    const pngBytes = Uint8Array.from(atob('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='), (c) => c.charCodeAt(0));
    const file = new File([pngBytes], 'hero.png', {type: 'image/png'});
    const dt = new DataTransfer();
    dt.items.add(file);
    document.querySelector('.ml-drop').dispatchEvent(new DragEvent('drop', {bubbles: true, cancelable: true, dataTransfer: dt}));
  });
  await page.waitForSelector('.ml-card[data-path="media/hero.png"]');
  await page.waitForTimeout(300);
  check('public: Drag-and-drop uploads media/hero.png and shows details', await page.locator('.ml-details').isVisible());
  check('public: no page or console errors', errors.length === 0, errors.join(' | '));
} finally {
  await browser.close();
  if (srv) srv.close();
}
process.exit(failed ? 1 : 0);
