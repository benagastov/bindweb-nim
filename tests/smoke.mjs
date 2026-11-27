// Opens the IDE in headless Chromium, waits for it, reports errors, saves a screenshot.
//   IDE_URL=http://127.0.0.1:8471/ node tests/smoke.mjs [shot.png]
import {chromium} from './playwright.mjs';
const url = process.env.IDE_URL || 'http://127.0.0.1:8471/';
const browser = await chromium.launch({executablePath: process.env.CHROME || '/usr/bin/chromium', headless: true});
const page = await browser.newPage({viewport: {width: 1440, height: 900}});
const errors = [];
page.on('pageerror', (e) => errors.push('pageerror: ' + e.message));
page.on('console', (m) => { if (m.type() === 'error' || m.type() === 'warning') errors.push(m.type() + ': ' + m.text()); });
await page.goto(url);
await page.waitForSelector('body.ready', {timeout: 20000}).catch(() => errors.push('never ready'));
await page.waitForTimeout(2500);
await page.screenshot({path: process.argv[2] || 'shot.png'});
console.log(errors.slice(0, 30).join('\n') || 'no errors');
await browser.close();
