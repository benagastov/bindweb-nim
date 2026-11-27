// Portable Playwright loader for browser test suites.
// Uses PLAYWRIGHT_CORE (path to playwright-core/index.mjs) if set,
// otherwise resolves the installed `playwright-core` or `playwright` package.
import {pathToFileURL} from 'node:url';

async function loadPlaywright() {
  const envPath = process.env.PLAYWRIGHT_CORE;
  if (envPath) {
    const spec = envPath.startsWith('file://') ? envPath : pathToFileURL(envPath).href;
    return await import(spec);
  }
  for (const pkg of ['playwright-core', 'playwright']) {
    try {
      return await import(pkg);
    } catch {}
  }
  throw new Error('Playwright not found. Install playwright-core (`npm i -D playwright-core`) or set PLAYWRIGHT_CORE.');
}

const pw = await loadPlaywright();
export const chromium = pw.chromium;
export default pw;
