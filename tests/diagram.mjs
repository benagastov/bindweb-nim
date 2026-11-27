// Browser checks of the public Web Routes Diagram tab.
//   node tests/diagram.mjs [--shots dir]
import {chromium} from './playwright.mjs';
import {createServer} from 'node:http';
import {createReadStream, existsSync, mkdirSync, readFileSync, statSync} from 'node:fs';
import {dirname, extname, join, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const __dir = dirname(fileURLToPath(import.meta.url));
const distDir = resolve(__dir, '..', 'dist');
const shotsAt = process.argv.indexOf('--shots');
const shots = shotsAt > 0 ? process.argv[shotsAt + 1] : '';
if (shots) mkdirSync(shots, {recursive: true});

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
    const ext = extname(full);
    res.writeHead(200, {
      'Content-Type': MIME[ext] || 'application/octet-stream',
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
    });
    createReadStream(full).pipe(res);
  });
  await new Promise((ok) => srv.listen(0, '127.0.0.1', ok));
  const addr = srv.address();
  return {srv, url: `http://127.0.0.1:${addr.port}/`};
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
const shot = async (name) => { if (shots) await page.screenshot({path: join(shots, `${name}.png`)}); };

try {
  await page.goto(url);
  await page.waitForSelector('body.ready', {timeout: 30000});
  await page.waitForTimeout(900);

  // 1. Open File -> Open Browser Example... -> Nim Web Server & BindWeb Client
  await page.locator('.main-toolbar button[title="Main Menu"]').click();
  await page.waitForTimeout(150);
  await page.locator('.popup.menu .pl-row', {hasText: 'File'}).click();
  await page.waitForTimeout(150);
  await page.locator('.popup.menu .pl-row', {hasText: 'Open Browser Example'}).click();
  await page.waitForTimeout(200);
  const exRows = await page.locator('.popup.menu .pl-text').allTextContents();
  check('Browser Example catalog offers Nim Web Server & BindWeb Client', exRows.some((t) => t.includes('Nim Web Server')), exRows.join(' | '));
  await page.locator('.popup.menu .pl-row', {hasText: 'Nim Web Server'}).click();
  await page.waitForSelector('.modal-scrim .btn.primary', {timeout: 5000});
  await page.locator('.modal-scrim .btn.primary').click();
  await page.waitForSelector('.diag-root', {timeout: 15000});
  await page.waitForTimeout(600);

  // 2. Verify ONLY Web Routes diagram is exposed (no Modules / Types & UFCS / Hooks)
  const segs = await page.locator('.diag-seg-btn').allTextContents();
  const barText = (await page.locator('.diag-bar').textContent()) || '';
  check('public version exposes Web Routes only (no Modules/Types/Hooks)',
    !segs.includes('Modules') && !segs.includes('Types & UFCS') && !segs.includes('Hooks'),
    `segs=${JSON.stringify(segs)} bar=${barText}`);

  const tabName = (await page.locator('.tab.active .tab-name').textContent()) || '';
  check('active tab is Web Routes', tabName === 'Web Routes', tabName);

  const statusText = (await page.locator('.diag-status').textContent()) || '';
  check('Web Routes status reports nodes, edges, routes, REST, and XHR calls',
    statusText.includes('Web Routes') && statusText.includes('nodes') && statusText.includes('edges') &&
    statusText.includes('routes') && statusText.includes('REST') && statusText.includes('XHR'),
    statusText);
  await shot('01-public-web-routes-grouped');

  // 3. Toggle Group Blueprints chip off to expand grouped endpoints into individual cards
  const groupChip = page.locator('.diag-chip', {hasText: 'Group Blueprints'});
  await groupChip.click();
  await page.waitForTimeout(450);
  const expandedStatus = (await page.locator('.diag-status').textContent()) || '';
  check('Toggling Group Blueprints expands grouped endpoints into individual cards',
    expandedStatus.includes('nodes') && expandedStatus !== statusText,
    expandedStatus);
  await shot('02-public-web-routes-expanded');

  // 4. Export SVG and verify 100% BindWeb Nim clients, REST/XHR badges, zero .js
  await page.locator('.diag-btn', {hasText: 'Export'}).click();
  await page.waitForTimeout(150);
  const [dlSvg] = await Promise.all([
    page.waitForEvent('download', {timeout: 10000}),
    page.locator('.popup.menu .pl-row', {hasText: 'Export .svg'}).click(),
  ]);
  const svg = readFileSync(await dlSvg.path(), 'utf8');
  check('Export .svg renders BindWeb Nim clients, REST/XHR labels, and zero .js files',
    svg.startsWith('<svg') && svg.includes('bindweb nim') && svg.includes('app.nim') && svg.includes('auth.nim') &&
    svg.includes('server.nim') && svg.includes('[REST]') && svg.includes('[XHR]') && !svg.includes('.js'),
    `len=${svg.length}`);

  // 5. Light theme toggle and restore
  await page.keyboard.press('Control+`');
  await page.waitForTimeout(400);
  await shot('03-public-web-routes-light');
  await page.keyboard.press('Control+`');
  await page.waitForTimeout(400);

  check('no page or console errors', errors.length === 0, errors.join(' | '));
} finally {
  await browser.close();
  if (srv) srv.close();
}

console.log(failed ? `${failed} check(s) failed` : 'all public Web Routes diagram checks passed');
process.exit(failed ? 1 : 0);
