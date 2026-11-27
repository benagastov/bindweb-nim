// Browser checks of the Nim Bindweb WASM IDE (dist/ served at IDE_URL).
//   IDE_URL=http://127.0.0.1:8471/ node tests/ide.mjs [--shots dir]
import {chromium} from './playwright.mjs';
import {mkdirSync} from 'node:fs';
const url = process.env.IDE_URL || 'http://127.0.0.1:8471/';
const shotsAt = process.argv.indexOf('--shots');
const shots = shotsAt > 0 ? process.argv[shotsAt + 1] : '';
if (shots) mkdirSync(shots, {recursive: true});
const browser = await chromium.launch({executablePath: process.env.CHROME || '/usr/bin/chromium', headless: true});
const context = await browser.newContext({viewport: {width: 1440, height: 900}});
const page = await context.newPage();
// The editor font arrives late (a slow line) and the fallback is narrower
// (Consolas on Windows is 0.55em, JetBrains Mono 0.6em): the editor must
// re-measure when the font arrives.
await page.addInitScript(() => {
  if (window !== window.top || !document.documentElement) return;
  const style = document.createElement('style');
  style.textContent = '@font-face { font-family: "JetBrains Mono"; src: local("DejaVu Sans"); }';
  document.documentElement.appendChild(style);
});
await page.route('**/fonts/jetbrains-mono-*.woff2', async (route) => {
  await new Promise((ok) => setTimeout(ok, 2500));
  await route.continue();
});
const errors = [];
page.on('pageerror', (e) => errors.push(e.message));
page.on('console', (m) => { if (m.type() === 'error') errors.push(m.text()); });
let failed = 0;
const check = (name, ok, detail = '') => { console.log((ok ? 'PASS ' : 'FAIL ') + name + (ok ? '' : ' — ' + detail)); if (!ok) failed++; };
const shot = async (name) => { if (shots) await page.screenshot({path: `${shots}/${name}.png`}); };
const key = (k) => page.keyboard.press(k);
const read = (path) => page.evaluate((p) => window.NimIDE.readFile(p).then((r) => r && r.text), path);

await page.goto(url);
// A clean project for every run.
await page.waitForFunction(() => window.NimIDE);
await page.evaluate(async () => {
  for (const f of await window.NimIDE.listFiles()) if (!f.isDir) await window.NimIDE.deletePath(f.path);
  await window.NimIDE.writeFile('main.nim', 'import util\n\nproc greet(name: string): string =\n  ## Says hello.\n  result = "Hello, " & name\n\necho greet("Nim")\necho twice(21)\n');
  await window.NimIDE.writeFile('util.nim', 'proc twice*(x: int): int =\n  ## Doubles `x`.\n  x * 2\n\ntype Shape* = object\n  width*, height*: float\n');
  localStorage.clear();
});
await page.reload();
await page.waitForSelector('body.ready');
await page.waitForTimeout(800);
check('workbench up', await page.locator('.main-toolbar').count() === 1 && await page.locator('.tab.active').count() === 1);
check('project tree lists files', (await page.locator('.project-tree .tree-name').allTextContents()).join(',').includes('util.nim'));

// Columns match the glyphs drawn once the font is in.
await page.waitForTimeout(3000);
await page.locator('.ed-canvas').click({position: {x: 400, y: 20}});
await key('Control+Home'); await key('Home');
const x0 = await page.evaluate(() => parseFloat(document.querySelector('.ed-input').style.left));
for (let i = 0; i < 10; i++) await key('ArrowRight');
const x10 = await page.evaluate(() => parseFloat(document.querySelector('.ed-input').style.left));
const real = await page.evaluate(() => {
  const c = document.createElement('canvas').getContext('2d');
  c.font = '13px "JetBrains Mono Variable"';
  return c.measureText('0123456789').width / 10;
});
check('editor columns use the loaded font width', Math.abs((x10 - x0) / 10 - real) < 0.005, `editor ${(x10 - x0) / 10}, font ${real}`);

// Clicks reach the row clicked (closures made in loops once all saw the last row).
await page.locator('.project-tree .tree-name', {hasText: 'util.nim'}).click();
await page.waitForTimeout(300);
check('clicking util.nim in the tree opens it', (await page.locator('.tab.active .tab-name').textContent()) === 'util.nim');
await page.locator('.tab', {hasText: 'main.nim'}).click();
await page.waitForTimeout(200);
check('clicking the main.nim tab switches to it', (await page.locator('.tab.active .tab-name').textContent()) === 'main.nim');
const arrowOf = (name) => page.locator('.project-tree .tree-row', {hasText: name}).first().locator('.tree-arrow');
await arrowOf('External Libraries').click(); await page.waitForTimeout(800);
await arrowOf('bindweb').click(); await page.waitForTimeout(300);
const before = (await page.locator('.project-tree .tree-row').allTextContents()).length;
await arrowOf('External Libraries').click(); await page.waitForTimeout(300);
const after = (await page.locator('.project-tree .tree-row').allTextContents()).length;
check('the arrow clicked collapses its own folder', after < before && after <= 5, `${before} -> ${after}`);
await page.locator('.ed-canvas').click({position: {x: 400, y: 20}});
await page.keyboard.press('Control+Shift+N');
await page.keyboard.type('nim');
await page.waitForTimeout(200);
const second = (await page.locator('.search-everywhere .pl-text').allTextContents())[1];
await page.locator('.search-everywhere .pl-row').nth(1).click();
await page.waitForTimeout(300);
check('clicking the second search result opens it', (await page.locator('.tab.active .tab-name').textContent()) === second, second);
await page.locator('.tab', {hasText: 'main.nim'}).click();
await page.waitForTimeout(200);

// Typing in the editor.
await page.locator('.ed-canvas').click({position: {x: 400, y: 20}});
await key('Control+End');
await page.keyboard.type('let n = gre');
await page.waitForTimeout(250);
const completion = page.locator('.popup.completion');
check('completion pops up while typing', await completion.count() === 1, 'no popup');
check('completion offers greet', (await completion.locator('.pl-text').allTextContents()).includes('greet'));
await shot('completion');
await key('Enter');
await page.keyboard.type('("x")');
await page.waitForTimeout(1200);
let text = await read('main.nim');
check('typed text autosaved, brackets paired', /let n = greet\("x"\)$/m.test(text), JSON.stringify(text.slice(-40)));

// Undo / redo.
await key('Control+Z');
await page.waitForTimeout(1100);
text = await read('main.nim');
check('undo', !text.includes('greet("x")'), text.slice(-40));
await key('Control+Shift+Z');

// Go to declaration across files: put the caret on twice and press Ctrl+B.
const caretTo = async (line, col) => {
  await key('Control+Home');
  for (let i = 0; i < line; i++) await key('ArrowDown');
  await key('Home');
  for (let i = 0; i < col; i++) await key('ArrowRight');
};
await caretTo(7, 7);
await key('Control+B');
await page.waitForTimeout(500);
check('Ctrl+B opens util.nim', (await page.locator('.tab.active .tab-name').textContent()) === 'util.nim');
check('status shows the routine', (await page.locator('.status-path').textContent()).includes('util.nim'));
await key('Control+Alt+ArrowLeft');
await page.waitForTimeout(300);
check('back returns to main.nim', (await page.locator('.tab.active .tab-name').textContent()) === 'main.nim');

// Search Everywhere with Double Shift.
await key('Shift'); await key('Shift');
await page.waitForTimeout(200);
check('Double Shift opens Search Everywhere', await page.locator('.search-everywhere').count() === 1);
await page.keyboard.type('twi');
await page.waitForTimeout(200);
check('finds the symbol twice', (await page.locator('.search-everywhere .pl-text').allTextContents()).includes('twice'));
await shot('search-everywhere');
await key('Escape');

// Go to File.
await key('Control+Shift+N');
await page.keyboard.type('util');
await key('Enter');
await page.waitForTimeout(200);
check('Go to File opens util.nim', (await page.locator('.tab.active .tab-name').textContent()) === 'util.nim');

// Find Action.
await key('Control+Shift+A');
await page.keyboard.type('dupl line');
await page.waitForTimeout(150);
check('Find Action finds Duplicate Line', (await page.locator('.search-everywhere .pl-text').first().textContent()).startsWith('Duplicate Line'));
await key('Escape');

// Line commands.
await page.locator('.ed-canvas').click({position: {x: 400, y: 10}});
await key('Control+Home');
await key('Control+D');
await page.waitForTimeout(1100);
text = await read('util.nim');
check('Ctrl+D duplicates the line', text.startsWith('proc twice*(x: int): int =\nproc twice*(x: int): int ='), text.slice(0, 60));
await key('Control+Y');
await key('ArrowUp');
await key('Control+/');
await page.waitForTimeout(1100);
text = await read('util.nim');
check('Ctrl+Y deletes it, Ctrl+/ comments', text.startsWith('# proc twice*'), text.slice(0, 40));
await key('ArrowUp');
await key('Control+/');
await page.waitForTimeout(1100);
check('Ctrl+/ again uncomments', (await read('util.nim')).startsWith('proc twice*'));

// Find usages.
await caretTo(0, 7);
await key('Alt+F7');
await page.waitForTimeout(300);
const usages = await page.locator('.usage').count();
check('Find Usages lists both files', usages >= 2, String(usages));
await shot('usages');

// File Structure and Recent Files.
await key('Control+F12');
await page.waitForTimeout(150);
const fs = await page.locator('.file-structure .pl-text').allTextContents();
check('File Structure lists twice and Shape', fs.includes('twice') && fs.includes('Shape'), fs.join(','));
await key('Escape');
await key('Control+E');
await page.waitForTimeout(150);
check('Recent Files shows main.nim', (await page.locator('.recent .pl-text').allTextContents()).includes('main.nim'));
await key('Escape');

// Find in file.
await key('Control+F');
await page.keyboard.type('width');
await page.waitForTimeout(150);
check('find bar counts matches', (await page.locator('.find-count').textContent()).includes('/1') || (await page.locator('.find-count').textContent()).includes('1/1'));
await key('Escape');

// Multiple carets: Alt+J three times on "x".
await caretTo(2, 0);
await key('Alt+J'); await key('Alt+J');
await page.waitForTimeout(100);
console.log('  alt+j focus:', await page.evaluate(() => document.activeElement.className), await page.locator('.status-bar').textContent());
check('Alt+J adds carets', (await page.locator('.status-bar').textContent()).includes('carets') ||
  (await page.locator('.status-bar').textContent()).includes('chars'));
await key('Escape'); await key('Escape');

// Theme switch.
await key('Control+`');
await page.waitForTimeout(300);
check('Ctrl+` switches to the light theme', await page.evaluate(() => document.documentElement.dataset.theme) === 'light');
await shot('light');
await key('Control+`');

// Run: compiles main.nim and starts it in the Preview window.
await page.evaluate(() => window.NimIDE.ready());
await page.locator('.tab', {hasText: 'main.nim'}).click();
await key('Shift+F10');
await page.waitForFunction(() => /Process started|Run failed/.test(document.querySelector('.console')?.textContent || ''), null, {timeout: 60000})
  .catch(async () => { await shot('run-timeout'); console.log('focus:', await page.evaluate(() => document.activeElement.className),
    'status:', await page.locator('.status-msg').textContent(), 'console:', (await page.locator('.console').textContent()).slice(-200)); });
const consoleText = await page.locator('.console').textContent();
check('Run compiles and starts the program', consoleText.includes('Process started'), consoleText.slice(-300));
await page.waitForTimeout(500);
await shot('run');

// A compile error shows in Problems and in the editor.
await page.evaluate(() => window.NimIDE.writeFile('bad.nim', 'echo undefinedThing\n'));
await page.waitForTimeout(500);
await key('Control+Shift+N'); await page.keyboard.type('bad.nim'); await key('Enter');
await page.waitForTimeout(300);
await key('Control+Shift+F10');
await page.waitForSelector('.problem', {timeout: 120000});
await page.waitForTimeout(300);
const probs = await page.locator('.problem').allTextContents();
check('compile error listed in Problems', probs.some((p) => p.includes('undeclared identifier')), probs.join(' | '));
await shot('problems');

// ---- mouse and editing features ported from IntelliJ ----
await page.evaluate(() => window.NimIDE.writeFile('play.nim',
  'proc alpha(x: int): int =\n  let beta = x + 1\n  result = beta * 2\n\nlet gamma = alpha(3)\necho gamma\n'));
await page.waitForTimeout(600);
await key('Control+Shift+N'); await page.keyboard.type('play.nim'); await key('Enter');
await page.waitForTimeout(400);
const box = await page.locator('.ed-canvas').boundingBox();
// Metrics from the caret: column width, text start, line height.
await page.locator('.ed-canvas').click({position: {x: box.width - 40, y: 5}});
await key('Control+Home');
const m = await page.evaluate(() => { const s = document.querySelector('.ed-input').style; return {x: parseFloat(s.left), h: parseFloat(s.height)}; });
await key('ArrowRight');
const cw = (await page.evaluate(() => parseFloat(document.querySelector('.ed-input').style.left))) - m.x;
const at = (line, col) => ({x: box.x + m.x + col * cw + cw / 2, y: box.y + line * m.h + m.h / 2});
const status = () => page.locator('.status-bar').textContent();
const fileText = () => read('play.nim');
let pt = at(1, 7);
await page.mouse.dblclick(pt.x, pt.y);
check('double-click selects the word', (await status()).includes('(4 chars)'), await status());
pt = at(2, 4);
await page.mouse.click(pt.x, pt.y, {clickCount: 3});
await page.waitForTimeout(100);
check('triple-click selects the line', (await status()).includes('(20 chars, 1 line breaks)'), await status());
// Alt+drag: a column of carets.
const a0 = at(0, 0), a2 = at(2, 2);
await page.keyboard.down('Alt');
await page.mouse.move(a0.x, a0.y); await page.mouse.down(); await page.mouse.move(a2.x, a2.y, {steps: 5}); await page.mouse.up();
await page.keyboard.up('Alt');
check('Alt+drag makes a column selection', (await status()).includes('3 carets'), await status());
await key('Escape'); await key('Escape');
// Right-click menu.
pt = at(4, 13);
await page.mouse.click(pt.x, pt.y, {button: 'right'});
await page.waitForTimeout(150);
const menu = await page.locator('.popup.menu .pl-text').allTextContents();
check('right-click opens the editor menu', menu.includes('Go to Declaration or Usages') && menu.includes('Paste'), menu.join(','));
await page.locator('.popup.menu .pl-row', {hasText: 'Go to Declaration or Usages'}).click();
await page.waitForTimeout(200);
check('its Go to Declaration reaches alpha', (await status()).includes('1:'), await status());
// Live template: abbreviation + Tab.
await key('Control+End');
await page.keyboard.type('proc');
await key('Tab');
await page.keyboard.type('delta');
await page.waitForTimeout(1100);
check('proc + Tab expands a template', (await fileText()).includes('proc delta(args) ='), (await fileText()).slice(-40));
await key('Escape');
// Cyclic expand word.
await key('Control+End'); await key('Enter');
await page.keyboard.type('echo gam');
await key('Alt+/');
await page.waitForTimeout(1100);
check('Alt+/ expands to a word in the file', (await fileText()).includes('echo gamma\n') || (await fileText()).endsWith('echo gamma'), (await fileText()).slice(-30));
// Paste from History.
pt = at(1, 7);
await page.mouse.dblclick(pt.x, pt.y);
await key('Control+C');
await key('Control+End');
await key('Control+Shift+V');
await page.waitForTimeout(150);
check('Paste from History lists the copy', (await page.locator('.clip-history .pl-text').allTextContents()).includes('beta'));
await key('Escape');
check('Escape closes a menu', await page.locator('.clip-history').count() === 0);
// Drag selected text somewhere else.
pt = at(5, 5);
await page.mouse.dblclick(pt.x, pt.y);
const from = at(5, 6), to = at(4, 0);
await page.mouse.move(from.x, from.y); await page.mouse.down(); await page.mouse.move(to.x, to.y, {steps: 8}); await page.mouse.up();
await page.waitForTimeout(1100);
check('dragging a selection moves the text', (await fileText()).includes('gammalet gamma = alpha(3)\necho \n'), JSON.stringify((await fileText()).split('\n').slice(4, 6)));
await key('Control+Z');
// Ctrl+wheel zooms the editor font.
const size0 = await page.evaluate(() => JSON.parse(localStorage.getItem('nimide.settings')).fontSize);
pt = at(2, 2);
await page.mouse.move(pt.x, pt.y);
await page.keyboard.down('Control'); await page.mouse.wheel(0, -120); await page.keyboard.up('Control');
await page.waitForTimeout(300);
const size1 = await page.evaluate(() => JSON.parse(localStorage.getItem('nimide.settings')).fontSize);
check('Ctrl+wheel enlarges the font', size1 > size0, `${size0} -> ${size1}`);
await page.keyboard.down('Control'); await page.mouse.wheel(0, 120); await page.keyboard.up('Control');
// Surround With.
await key('Control+Home');
await key('Control+Alt+T');
await page.waitForTimeout(150);

await page.locator('.popup.menu .pl-row', {hasText: 'when'}).click();
await page.waitForTimeout(1100);
check('Surround With wraps the line', (await fileText()).startsWith('when defined(wasm):\n  proc alpha'), (await fileText()).slice(0, 40));
await shot('features');

// Template placeholders: Tab goes from one to the next, then into the body.
await key('Control+End'); await key('Enter');
await page.keyboard.type('for');
await key('Tab');
await page.keyboard.type('k');
await key('Tab');
await page.keyboard.type('items');
await key('Tab');
await page.keyboard.type('echo k');
await page.waitForTimeout(1100);
check('Tab hops through a template\'s placeholders', /for k in items:\n\s+echo k/.test(await fileText()), JSON.stringify((await fileText()).slice(-40)));

// Parameter name hints push the text after them along.
const actionByName = async (name) => {
  await key('Control+Shift+A'); await page.keyboard.type(name); await page.waitForTimeout(150); await key('Enter'); await page.waitForTimeout(200);
};
await page.evaluate(() => window.NimIDE.writeFile('hints.nim', 'proc area(width: int, height: int): int = width * height\necho area(3, 4)\n'));
await page.waitForTimeout(500);
await key('Control+Shift+N'); await page.keyboard.type('hints.nim'); await key('Enter');
await page.waitForTimeout(500);
await key('Control+Home'); await key('ArrowDown'); await key('End'); await key('ArrowLeft');
const withHints = await page.evaluate(() => parseFloat(document.querySelector('.ed-input').style.left));
await actionByName('Show Parameter Name Hints');
const noHints = await page.evaluate(() => parseFloat(document.querySelector('.ed-input').style.left));
check('a hint (x:) sits before the literal argument', withHints - noHints > cw * 2, `${withHints} vs ${noHints}`);
await actionByName('Show Parameter Name Hints');
await page.waitForTimeout(200);
// The text is still drawn around the hints (a hint once filled the whole editor).
const textPixels = await page.evaluate(() => {
  const cv = document.querySelector('.ed-canvas');
  const c = document.createElement('canvas'); c.width = cv.width; c.height = cv.height;
  const g = c.getContext('2d'); g.drawImage(cv, 0, 0);
  const data = g.getImageData(0, 0, c.width, Math.min(c.height, 200)).data;
  const colours = new Set();
  for (let i = 0; i < data.length; i += 4 * 7) colours.add((data[i] >> 4) + ',' + (data[i + 1] >> 4) + ',' + (data[i + 2] >> 4));
  return colours.size;
});
check('text still drawn with hints on', textPixels > 12, String(textPixels));
await shot('hints');

// Soft wrap.
await page.evaluate(() => window.NimIDE.writeFile('wide.nim', 'let s = "' + 'word '.repeat(80) + '"\necho s\n'));
await page.waitForTimeout(500);
await key('Control+Shift+N'); await page.keyboard.type('wide.nim'); await key('Enter');
await page.waitForTimeout(300);
const hscroll = () => page.evaluate(() => { const s = document.querySelector('.ed-scroller'); return s.scrollWidth > s.clientWidth + 2; });
check('a long line scrolls sideways', await hscroll());
await actionByName('Soft-Wrap');
check('Soft-Wrap removes the sideways scroll', !(await hscroll()));
await key('Control+Home');
const top0 = await page.evaluate(() => parseFloat(document.querySelector('.ed-input').style.top));
await key('ArrowDown');
const top1 = await page.evaluate(() => parseFloat(document.querySelector('.ed-input').style.top));
check('Down moves within the wrapped line', (await status()).includes('1:') && top1 > top0, (await status()) + ` ${top0}->${top1}`);
await shot('softwrap');
await actionByName('Soft-Wrap');

// Bookmarks: Ctrl+F11 (Chrome keeps F11 for full screen), the menu, the window.
await page.locator('.tab', {hasText: 'main.nim'}).click();
await page.waitForTimeout(100);
check('clicking a tab gives the keyboard to the editor', await page.evaluate(() => document.activeElement.className) === 'ed-input');
await key('Control+Home'); await key('ArrowDown'); await key('ArrowDown');
await key('Control+F11');
await page.waitForTimeout(200);
await key('Alt+2');
await page.waitForTimeout(300);

// line 3 declares proc greet: the bookmark follows that entity
check('Ctrl+F11 adds a bookmark', (await page.locator('.bookmark-list .tree-row').allTextContents()).some((t) => t.includes('greet') && t.includes('main.nim:3')));
await page.locator('.ed-canvas').click({position: {x: 400, y: 5}});
const bm = await page.locator('.ed-canvas').boundingBox();
await page.mouse.click(bm.x + 300, bm.y + 5 + m.h * 4, {button: 'right'});
await page.locator('.popup.menu .pl-row', {hasText: 'Toggle Bookmark'}).click();
await page.waitForTimeout(200);
check('the right-click menu adds one too', (await page.locator('.bookmark-list .tree-row').count()) === 2);
await page.locator('.bookmark-list .tree-row').first().hover();
await page.locator('.bookmark-list .row-remove').first().click();
await page.waitForTimeout(200);
check('a bookmark row can be removed', (await page.locator('.bookmark-list .tree-row').count()) === 1);

check('no page errors', errors.length === 0, errors.join(' | '));
console.log(failed ? `${failed} check(s) failed` : 'all IDE checks passed');
await browser.close();
process.exit(failed ? 1 : 0);
