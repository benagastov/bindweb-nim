// Local/server folder checks (POST /api/fs) for Option B:
// opens a folder served by ideserve / ide_local_server.py / ide_fs_flask.py,
// edits and saves a file, verifies secret files stay closed, and switches back.
//   IDE_URL=http://127.0.0.1:8479/ FS_TOKEN=<token> FS_ROOT=p node tests/serverfs.mjs
// (Leave FS_TOKEN empty when testing --local-open mode.)
import {chromium} from './playwright.mjs';

const url = process.env.IDE_URL || 'http://127.0.0.1:8479/';
const token = process.env.FS_TOKEN || '';
const rootId = process.env.FS_ROOT || 'p';
const browser = await chromium.launch({executablePath: process.env.CHROME || '/usr/bin/chromium', headless: true});
const page = await (await browser.newContext({viewport: {width: 1440, height: 900}})).newPage();
const errors = [];
page.on('pageerror', (e) => errors.push(e.message));
let failed = 0;
const check = (name, ok, detail = '') => { console.log((ok ? 'PASS ' : 'FAIL ') + name + (ok ? '' : ' — ' + detail)); if (!ok) failed++; };

const ready = async () => { await page.waitForSelector('body.ready', {timeout: 30000}); await page.waitForTimeout(1000); };

await page.goto(url);
await page.waitForFunction(() => window.NimIDE && window.IdeToolchain);
await page.evaluate(async () => {
  for (const f of await window.NimIDE.listFiles()) if (!f.isDir) await window.NimIDE.deletePath(f.path);
  await window.NimIDE.writeFile('main.nim', 'echo "browser project"\n');
  localStorage.clear();
});
await page.reload();
await ready();

await page.locator('.project-widget').click();
await page.locator('.pl-row', {hasText: 'Open Server Folder'}).click();

if (token) {
  await page.waitForSelector('.modal-scrim .field');
  check('token field is masked', (await page.locator('.modal-scrim .field').getAttribute('type')) === 'password');
  await page.fill('.modal-scrim .field', 'wrong-token-wrong-token');
  await page.keyboard.press('Enter');
  await page.waitForFunction(() => document.body.textContent.includes('was not accepted'), null, {timeout: 8000})
    .then(() => check('a wrong token is refused', true), () => check('a wrong token is refused', false));
  await page.locator('.project-widget').click();
  await page.locator('.pl-row', {hasText: 'Open Server Folder'}).click();
  await page.waitForSelector('.modal-scrim .field');
  await page.fill('.modal-scrim .field', token);
  await page.keyboard.press('Enter');
}

await page.waitForSelector('.pl-row:has-text("Test Proj")', {timeout: 8000});
await Promise.all([page.waitForEvent('load'), page.locator('.pl-row', {hasText: 'Test Proj'}).click()]);
await ready();
check('project widget names the local/server folder', (await page.locator('.project-widget .widget-text').textContent()) === 'Test Proj');
const info = JSON.parse(await page.evaluate(() => window.IdeToolchain.projectInfo()));
check('projectInfo is the local/server folder', info.kind === 'server' && info.root === rootId, JSON.stringify(info));
const tree = await page.locator('.tree-row').allTextContents();
check('tree shows folder files including masked .env', tree.some((t) => t.includes('src')) && tree.some((t) => t.includes('.env')), tree.join(' | '));

// Edit src/main.nim and save to disk
await page.keyboard.press('Control+Shift+N');
await page.keyboard.type('src/main.nim');
await page.waitForTimeout(400);
await page.keyboard.press('Enter');
await page.waitForTimeout(600);
await page.keyboard.press('Control+End');
await page.keyboard.type('\necho "edited from local IDE"');
await page.keyboard.press('Control+S');
await page.waitForTimeout(1200);
const onDisk = await page.evaluate(async ([t, r]) => (await (await fetch('./api/fs', {
  method: 'POST', headers: {'X-IDE-Token': t, 'Content-Type': 'application/json'},
  body: JSON.stringify({op: 'read', root: r, path: 'src/main.nim'})
})).json()).text, [token, rootId]);
check('save writes directly to the local/server folder', (onDisk || '').includes('edited from local IDE'), onDisk);

// Secret files stay unreadable
await page.evaluate(() => window.IdeToolchain.read('workspace', '.env', (r) => { window.__envRead = JSON.parse(r.data); }));
await page.waitForFunction(() => window.__envRead);
check('.env is protected and not readable', (await page.evaluate(() => window.__envRead)).ok === false);

// Switch back to Browser Project
await page.locator('.project-widget').click();
await Promise.all([page.waitForEvent('load'), page.locator('.pl-row', {hasText: 'Open Browser Project'}).click()]);
await ready();
const back = JSON.parse(await page.evaluate(() => window.IdeToolchain.projectInfo()));
check('back on the browser project', back.kind === 'browser');
check('no page errors', errors.length === 0, errors.join(' | '));
await browser.close();
process.exit(failed ? 1 : 0);
