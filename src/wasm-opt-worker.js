// Worker for wasm-optimize.js: loads binaryen.js (vendor/binaryen/index.js)
// once, then optimizes function slices or whole modules on request.
import { optimizeSlice, optimizeModule } from './wasm-optimize.js';

let binaryen = null;

self.onmessage = async (ev) => {
  const msg = ev.data;
  try {
    if (msg.type === 'init') {
      binaryen = (await import(msg.binaryenUrl)).default;
      self.postMessage({ type: 'ready' });
      return;
    }
    const out = msg.kind === 'slice'
      ? optimizeSlice(binaryen, msg.bytes, msg.level, msg.from, msg.to)
      : optimizeModule(binaryen, msg.bytes, msg.level, msg.passes);
    self.postMessage({ type: 'done', id: msg.id, out }, [out.buffer]);
  } catch (e) {
    self.postMessage({ type: 'done', id: msg.id, error: String(e && e.message || e) });
  }
};
