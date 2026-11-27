// Entities window (procs, variables, constants — top level and locals — of the
// file or the project) and entity bookmarks that follow their declaration.
//   IDE_URL=http://127.0.0.1:8479/ node tests/entities.mjs
import {chromium} from './playwright.mjs';
const url = process.env.IDE_URL || 'http://127.0.0.1:8479/';
const browser = await chromium.launch({executablePath: process.env.CHROME || '/usr/bin/chromium', headless: true});
const page = await (await browser.newContext({viewport: {width: 1440, height: 900}})).newPage();
const errors = [];
page.on('pageerror', (e) => errors.push(e.message));
let failed = 0;
const check = (name, ok, detail = '') => { console.log((ok ? 'PASS ' : 'FAIL ') + name + (ok ? '' : ' — ' + detail)); if (!ok) failed++; };

const MAIN = `import util

const Greeting = "Hello"
let counter = 0

proc main() =
  let body = getBody()
  var count = 3
  echo body, count

proc greet(name: string): string =
  result = Greeting & name

main()
`;
await page.goto(url);
await page.waitForFunction(() => window.NimIDE);
await page.evaluate(async (main) => {
  for (const f of await window.NimIDE.listFiles()) if (!f.isDir) await window.NimIDE.deletePath(f.path);
  await window.NimIDE.writeFile('main.nim', main);
  await window.NimIDE.writeFile('util.nim', 'proc twice*(x: int): int = x * 2\nconst Limit* = 10\n');
  localStorage.clear();
}, MAIN);
await page.reload();
await page.waitForSelector('body.ready');
await page.waitForTimeout(1500);
const caretLine = async () => {
  const t = await page.locator('.status-bar').textContent();
  const m = t.match(/(\d+):\d+/);
  return m ? +m[1] : -1;
};

// 1. the window, its groups and the locals
await page.keyboard.press('Alt+0');
await page.waitForSelector('.ent-row');
await page.waitForTimeout(400);
const groups = await page.locator('.ent-group').allTextContents();
check('three groups with counts', groups.length === 3 && /Procs\s*›?\s*2|Procs.*2/.test(groups[0]) && groups[1].includes('Variables') && groups[2].includes('Constants'), groups.join(' | '));
const names = await page.locator('.ent-row .tree-name').allTextContents();
check('procs, top-level and local variables, constants', ['main', 'greet', 'counter', 'body', 'count', 'Greeting'].every((n) => names.includes(n)), names.join(','));
check('only this file by default', !names.includes('twice'));
const bodyRow = page.locator('.ent-row', {has: page.locator('.tree-name', {hasText: /^body$/})});
check('a local says its routine', (await bodyRow.locator('.ent-where').textContent()).includes('in main'));

// 2. filter
await page.fill('.ent-filter', 'cou');
await page.waitForTimeout(300);
const filtered = await page.locator('.ent-row .tree-name').allTextContents();
check('filter narrows the list', filtered.length === 2 && filtered.includes('counter') && filtered.includes('count'), filtered.join(','));
await page.fill('.ent-filter', '');
await page.waitForTimeout(300);

// 3. clicking goes there
await bodyRow.click();
await page.waitForTimeout(300);
check('click reveals the declaration', await caretLine() === 7, 'line ' + await caretLine());

// 4. bookmark the local `body` and the proc `greet` from the list
await bodyRow.hover();
await bodyRow.locator('.ent-mark').click();
const greetRow = page.locator('.ent-row', {has: page.locator('.tree-name', {hasText: /^greet$/})});
await greetRow.hover();
await greetRow.locator('.ent-mark').click();
await page.waitForTimeout(300);
check('bookmarked rows are marked', await page.locator('.ent-mark.on').count() === 2);

// 5. type a lot above them: the bookmarks follow
await page.evaluate(() => document.querySelector('.ent-filter').blur());
await page.locator('.editor-host, .editor, canvas').first().click({position: {x: 300, y: 20}}).catch(() => {});
await page.keyboard.press('Control+Home');
for (let i = 0; i < 12; i++) await page.keyboard.type(`# added line ${i}\n`);
await page.waitForTimeout(400);
await page.keyboard.press('Alt+2');
await page.waitForSelector('.ent-bookmark');
const bm = await page.locator('.bookmark-list .tree-row').allTextContents();
check('Bookmarks lists the entities', bm.some((t) => t.includes('body') && t.includes('let in main')) && bm.some((t) => t.includes('greet') && t.includes('proc')), bm.join(' | '));
check('they show the new lines', bm.some((t) => t.includes('body') && t.includes('main.nim:19')) && bm.some((t) => t.includes('greet') && t.includes('main.nim:23')), bm.join(' | '));
await page.locator('.ent-bookmark', {hasText: 'greet'}).click();
await page.waitForTimeout(300);
check('clicking the greet bookmark goes to its moved declaration', await caretLine() === 23, 'line ' + await caretLine());

// 6. F11 on a declaration line makes an entity bookmark too
await page.keyboard.press('Control+Home');
for (let i = 0; i < 15; i++) await page.keyboard.press("ArrowDown");     // line 16: let counter
await page.keyboard.press('F11');
await page.waitForTimeout(300);
const bm2 = await page.locator('.bookmark-list .tree-row').allTextContents();
check('F11 on "let counter" bookmarks the entity', bm2.some((t) => t.includes('counter') && t.includes('let')), bm2.join(' | '));
// …and on a plain line, the line
await page.keyboard.press('Control+Home');
await page.keyboard.press('F11');
await page.waitForTimeout(300);
const bm3 = await page.locator('.bookmark-list .tree-row').allTextContents();
check('F11 on a comment line bookmarks the line', bm3.some((t) => t.startsWith('main.nim:1')), bm3.join(' | '));
await page.keyboard.press('Control+S');
await page.waitForTimeout(500);

// 7. kept across a reload
await page.reload();
await page.waitForSelector('body.ready');
await page.waitForTimeout(1500);
const ls = JSON.parse(await page.evaluate(() => localStorage.getItem('nimide.layout')));
check('entity bookmarks are stored', ls.bookmarks.filter((b) => b.entity).length === 3, JSON.stringify(ls.bookmarks));

// 8. the whole project
await page.keyboard.press('Alt+0');
await page.waitForSelector('.ent-row');
await page.locator('.tw-header button[title^="Show the Whole Project"]').click();
await page.waitForTimeout(400);
const all = await page.locator('.ent-row .tree-name').allTextContents();
check('project scope adds util.nim', all.includes('twice') && all.includes('Limit') && all.includes('greet'), all.join(','));
const twiceWhere = await page.locator('.ent-row', {has: page.locator('.tree-name', {hasText: /^twice$/})}).locator('.ent-where').textContent();
check('project rows name their file', twiceWhere.includes('util.nim:1'), twiceWhere);

// 9. a renamed entity shows as not found
await page.evaluate(async () => {
  const t = (await window.NimIDE.readFile('main.nim')).text.replace('proc greet(', 'proc salute(');
  await window.NimIDE.writeFile('main.nim', t);
});
await page.waitForTimeout(800);
await page.keyboard.press('Alt+2');
await page.waitForTimeout(400);
const bm4 = await page.locator('.bookmark-list .tree-row').allTextContents();
check('a vanished entity says "not found"', bm4.some((t) => t.includes('greet') && t.includes('not found')), bm4.join(' | '));
check('no page errors', errors.length === 0, errors.join(' | '));
await browser.close();
process.exit(failed ? 1 : 0);
