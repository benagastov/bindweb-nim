/**
 * bindweb-ext.js — runtime half of the BindWeb extension APIs
 * (libpacks/src/bindweb/apis/pathbuf.nim, domx.nim, inputx.nim, files.nim, gpux.nim).
 *
 *   const runner = createBindwebRunner(el);
 *   installBindwebExtensions(runner);          // before the module is instantiated
 *
 * The generated runtime hands unknown opcodes to runner.extend() handlers, so
 * nothing here changes an existing command or event. Command opcodes are
 * 0x200 and up; event opcodes 0x60–0x65 (plus the pen channel, 0x30, whose
 * layout apis/pen.nim defines; this writer appends predicted samples and the
 * element's handle after the samples, which pen.nim's parser ignores).
 *
 * Big data never goes through an event: Nim passes a pointer for what it
 * sends (path geometry, pixels, file bytes — and flushes at once, so the
 * memory is still what it wrote), and what comes back (IndexedDB values,
 * files, data URLs, prompt answers) waits in a blob table that Nim reads with
 * bindweb_x_blob_size / bindweb_x_blob_read.
 */
export function installBindwebExtensions(runner) {
  runner.extend(api => {
    const { commands: C, env, elements, contexts, decoder } = api;
    const encoder = new TextEncoder();
    const mem = () => api.memory;

    // ── argument readers (the command buffer's layout: 4-byte slots, f64
    //    aligned to 8, strings as length + bytes padded to 4) ─────────────
    let V = null;
    const views = () => (V = api.views());
    const I = p => V.i32[p >> 2];
    const D = p => { if (p % 8) p += 8 - (p % 8); return [V.f64[p >> 3], p + 8]; };
    const S = p => { const n = V.i32[p >> 2]; const s = decoder.decode(V.u8.subarray(p + 4, p + 4 + n)); return [s, p + 4 + ((n + 3) & ~3)]; };
    const str = (ptr, len) => decoder.decode(new Uint8Array(mem().buffer, ptr, len));

    // ── event writer ─────────────────────────────────────────────────────
    class W {
      constructor() { this.b = new ArrayBuffer(256); this.v = new DataView(this.b); this.n = 0; }
      room(k) { if (this.n + k <= this.b.byteLength) return; const nb = new ArrayBuffer(Math.max(this.b.byteLength * 2, this.n + k)); new Uint8Array(nb).set(new Uint8Array(this.b, 0, this.n)); this.b = nb; this.v = new DataView(nb); }
      i32(x) { this.room(4); this.v.setInt32(this.n, x | 0, true); this.n += 4; return this; }
      f32(x) { this.room(4); this.v.setFloat32(this.n, +x || 0, true); this.n += 4; return this; }
      str(s) { const e = encoder.encode(String(s ?? '')); this.i32(e.length); this.room(e.length + 3); new Uint8Array(this.b, this.n, e.length).set(e); this.n += (e.length + 3) & ~3; return this; }
      bytes() { return new Uint8Array(this.b, 0, this.n); }
    }
    const send = (opcode, w) => { if (api.pushRawEvent(opcode, w.bytes())) api.triggerUpdate(); };

    // ── blob table ───────────────────────────────────────────────────────
    const blobs = new Map(); let nextBlob = 1;
    const putBlob = bytes => { const id = nextBlob++; blobs.set(id, bytes); return id; };
    env.bindweb_x_blob_size = id => (blobs.has(id) ? blobs.get(id).length : -1);
    env.bindweb_x_blob_read = (id, ptr, cap) => {
      const b = blobs.get(id); if (!b) return -1;
      const n = Math.min(cap, b.length); new Uint8Array(mem().buffer, ptr, n).set(b.subarray(0, n)); blobs.delete(id); return n;
    };
    env.bindweb_x_blob_drop = id => { blobs.delete(id); };

    // ════ pathbuf.nim: canvas ════════════════════════════════════════════
    const patterns = new Map();
    // 0x200 FILL_PATH_BUFFER ctx, ptr, count, rule — ops in float32:
    // 0 moveTo x y · 1 lineTo x y · 2 circle x y r · 3 closePath · 4 quad x0 y0 … x3 y3
    C.set(0x200, p => {
      views();
      const ctx = contexts[I(p)], ptr = I(p + 4) >>> 0, count = I(p + 8), rule = I(p + 12);
      if (ctx && count > 0) {
        const f = new Float32Array(mem().buffer, ptr, count), path = new Path2D();
        for (let i = 0; i < count;) {
          const op = f[i];
          if (op === 0) { path.moveTo(f[i + 1], f[i + 2]); i += 3; }
          else if (op === 1) { path.lineTo(f[i + 1], f[i + 2]); i += 3; }
          else if (op === 2) { const x = f[i + 1], y = f[i + 2], r = f[i + 3]; path.moveTo(x + r, y); path.arc(x, y, r, 0, Math.PI * 2, false); i += 4; }
          else if (op === 3) { path.closePath(); i += 1; }
          else if (op === 4) { path.moveTo(f[i + 1], f[i + 2]); path.lineTo(f[i + 3], f[i + 4]); path.lineTo(f[i + 5], f[i + 6]); path.lineTo(f[i + 7], f[i + 8]); path.closePath(); i += 9; }
          else break;
        }
        ctx.fill(path, rule ? 'evenodd' : 'nonzero');
      }
      return p + 16;
    });
    // 0x201 PUT_IMAGE_DATA ctx, ptr, w, h, dx, dy (RGBA bytes)
    C.set(0x201, p => {
      views();
      const ctx = contexts[I(p)], ptr = I(p + 4) >>> 0, w = I(p + 8), h = I(p + 12);
      if (ctx && w > 0 && h > 0) ctx.putImageData(new ImageData(new Uint8ClampedArray(mem().buffer, ptr, w * h * 4).slice(), w, h), I(p + 16), I(p + 20));
      return p + 24;
    });
    // 0x202 CREATE_PATTERN id, ctx, sourceCanvas, repetition
    C.set(0x202, p => {
      views();
      const id = I(p), ctx = contexts[I(p + 4)], src = elements[I(p + 8)];
      const [rep, q] = S(p + 12);
      if (ctx && src) patterns.set(id, ctx.createPattern(src, rep || 'repeat'));
      return q;
    });
    // 0x203 SET_FILL_PATTERN ctx, id, a b c d e f
    C.set(0x203, p => {
      views();
      const ctx = contexts[I(p)], pat = patterns.get(I(p + 4));
      let q = p + 8; const m = [];
      for (let k = 0; k < 6; k++) { const [v, n] = D(q); m.push(v); q = n; }
      if (ctx && pat) { try { pat.setTransform(new DOMMatrix(m)); } catch {} ctx.fillStyle = pat; }
      return q;
    });
    // 0x204 DRAW_CANVAS ctx, sourceCanvas, dx, dy, dw, dh (dw < 0: natural size)
    C.set(0x204, p => {
      views();
      const ctx = contexts[I(p)], src = elements[I(p + 4)];
      let q = p + 8; const a = [];
      for (let k = 0; k < 4; k++) { const [v, n] = D(q); a.push(v); q = n; }
      if (ctx && src) { if (a[2] < 0) ctx.drawImage(src, a[0], a[1]); else ctx.drawImage(src, a[0], a[1], a[2], a[3]); }
      return q;
    });
    // 0x205 CANVAS_SIZE canvas, w, h (backing pixels), cssW, cssH (≤ 0: leave)
    C.set(0x205, p => {
      views();
      const c = elements[I(p)], w = I(p + 4), h = I(p + 8);
      let [cw, q] = D(p + 12); const [ch, q2] = D(q);
      if (c) { if (c.width !== w) c.width = w; if (c.height !== h) c.height = h; if (cw > 0) c.style.width = cw + 'px'; if (ch > 0) c.style.height = ch + 'px'; }
      return q2;
    });
    // 0x206 CLEAR_CANVAS ctx: identity transform and clear everything
    C.set(0x206, p => {
      views();
      const ctx = contexts[I(p)];
      if (ctx) { ctx.setTransform(1, 0, 0, 1, 0, 0); ctx.clearRect(0, 0, ctx.canvas.width, ctx.canvas.height); }
      return p + 4;
    });
    // 0x207 DEFINE_PATH id, ptr, count · 0x208 FILL_PATH ctx, id, rule · 0x209 DROP_PATH id
    const paths = new Map();
    const buildPath = (ptr, count) => {
      const f = new Float32Array(mem().buffer, ptr, count), path = new Path2D();
      for (let i = 0; i < count;) {
        const op = f[i];
        if (op === 0) { path.moveTo(f[i + 1], f[i + 2]); i += 3; }
        else if (op === 1) { path.lineTo(f[i + 1], f[i + 2]); i += 3; }
        else if (op === 2) { const x = f[i + 1], y = f[i + 2], r = f[i + 3]; path.moveTo(x + r, y); path.arc(x, y, r, 0, Math.PI * 2, false); i += 4; }
        else if (op === 3) { path.closePath(); i += 1; }
        else if (op === 4) { path.moveTo(f[i + 1], f[i + 2]); path.lineTo(f[i + 3], f[i + 4]); path.lineTo(f[i + 5], f[i + 6]); path.lineTo(f[i + 7], f[i + 8]); path.closePath(); i += 9; }
        else break;
      }
      return path;
    };
    C.set(0x207, p => { views(); const id = I(p), count = I(p + 8); paths.set(id, count > 0 ? buildPath(I(p + 4) >>> 0, count) : new Path2D()); return p + 12; });
    C.set(0x208, p => { views(); const ctx = contexts[I(p)], path = paths.get(I(p + 4)); if (ctx && path) ctx.fill(path, I(p + 8) ? 'evenodd' : 'nonzero'); return p + 12; });
    C.set(0x209, p => { views(); paths.delete(I(p)); return p + 4; });
    env.bindweb_x_canvas_data_url = (canvas, mimePtr, mimeLen, quality) => {
      const c = elements[canvas]; if (!c) return -1;
      return putBlob(encoder.encode(c.toDataURL(str(mimePtr, mimeLen) || 'image/png', quality)));
    };

    // ════ domx.nim ═══════════════════════════════════════════════════════
    // 0x210 SET_STYLE handle, prop, value (el.style: allowed under a strict CSP)
    C.set(0x210, p => {
      views();
      const el = elements[I(p)]; const [prop, q] = S(p + 4); const [val, q2] = S(q);
      if (el) { if (val === '') el.style.removeProperty(prop); else el.style.setProperty(prop, val); }
      return q2;
    });
    // 0x211 LISTEN_ACTIONS root: clicks / input / change on [data-act] inside it
    // → ACTION (0x60) kind (0 click, 1 input, 2 change), act, arg, value
    C.set(0x211, p => {
      views();
      const root = elements[I(p)];
      if (root) {
        const fire = (kind, el) => {
          const value = el.type === 'checkbox' ? (el.checked ? 'true' : 'false') : (el.value ?? '');
          send(0x60, new W().i32(kind).str(el.dataset.act).str(el.dataset.arg || '').str(kind ? value : ''));
        };
        root.addEventListener('click', e => {
          const el = e.target.closest?.('[data-act]');
          if (!el || !root.contains(el) || el.matches('input:not([type=button]),select,textarea')) return;
          if (el.disabled) return;
          fire(0, el);
        });
        root.addEventListener('input', e => { const el = e.target.closest?.('[data-act]'); if (el && root.contains(el)) fire(1, el); });
        root.addEventListener('change', e => { const el = e.target.closest?.('[data-act]'); if (el && root.contains(el)) fire(2, el); });
      }
      return p + 4;
    });
    // 0x212 TOGGLE_CLASS handle, class, on
    C.set(0x212, p => {
      views();
      const el = elements[I(p)]; const [cls, q] = S(p + 4); const on = I(q);
      if (el) el.classList.toggle(cls, !!on);
      return q + 4;
    });
    // 0x213 SET_VALUE handle, value (checkbox, radio: "true"/"false" checks it)
    C.set(0x213, p => {
      views();
      const el = elements[I(p)]; const [v, q] = S(p + 4);
      if (el) { if (el.type === 'checkbox' || el.type === 'radio') el.checked = v === 'true'; else el.value = v; }
      return q;
    });
    // 0x214 SET_DISABLED handle, on
    C.set(0x214, p => { views(); const el = elements[I(p)]; if (el) el.disabled = !!I(p + 4); return p + 8; });
    // 0x215 CLICK handle (e.g. a hidden file input; needs the user's gesture)
    C.set(0x215, p => { views(); elements[I(p)]?.click?.(); return p + 4; });
    env.bindweb_x_get_rect = (handle, out) => {
      const el = elements[handle]; const f = new Float64Array(mem().buffer, out, 4);
      if (!el?.getBoundingClientRect) { f.fill(0); return 0; }
      const r = el.getBoundingClientRect(); f[0] = r.left; f[1] = r.top; f[2] = r.width; f[3] = r.height; return 1;
    };
    env.bindweb_x_prompt = (mp, ml, dp, dl) => {
      const v = window.prompt(str(mp, ml), str(dp, dl)); return v == null ? -1 : putBlob(encoder.encode(v));
    };
    env.bindweb_x_confirm = (mp, ml) => (window.confirm(str(mp, ml)) ? 1 : 0);
    env.bindweb_x_local_get = (kp, kl) => {
      let v = null; try { v = localStorage.getItem(str(kp, kl)); } catch {}
      return v == null ? -1 : putBlob(encoder.encode(v));
    };
    env.bindweb_x_local_set = (kp, kl, vp, vl) => { try { localStorage.setItem(str(kp, kl), str(vp, vl)); return 1; } catch { return 0; } };

    // ════ inputx.nim ═════════════════════════════════════════════════════
    // 0x220 LISTEN_POINTERS handle, flags — PEN_SAMPLES (0x30) for every
    // pointer on the element. flags: 1 capture on down · 2 own touch (no
    // scroll, zoom, magnifier or callout) · 4 hover moves · 8 predicted samples
    const KIND = { pen: 0, touch: 1, mouse: 2 };
    C.set(0x220, p => {
      views();
      const handle = I(p), flags = I(p + 4), el = elements[handle];
      if (!el) return p + 8;
      const sample = (w, e, base) => w.f32(e.clientX).f32(e.clientY).f32(e.pressure).f32(e.tiltX || 0).f32(e.tiltY || 0).f32(e.timeStamp - base);
      const emit = (phase, e, list, predicted) => {
        const base = e.timeStamp, w = new W();
        w.i32(phase).i32(KIND[e.pointerType] ?? 0).i32(e.pointerId).i32(e.buttons).f32(e.width || 0).f32(e.height || 0).i32(0)
          .i32(list.length).i32(Math.floor(base)).f32(base - Math.floor(base));
        for (const s of list) sample(w, s, base);
        w.i32(predicted.length); for (const s of predicted) sample(w, s, base);
        w.i32(handle);
        send(0x30, w);
      };
      el.addEventListener('pointerdown', e => {
        if (flags & 1) { try { el.setPointerCapture(e.pointerId); } catch {} }
        emit(0, e, [e], []);
      });
      el.addEventListener('pointermove', e => {
        if (!e.buttons && !(flags & 4)) return;
        const list = e.getCoalescedEvents?.() || [];
        const pred = (flags & 8) && e.buttons && e.getPredictedEvents ? e.getPredictedEvents() : [];
        emit(1, e, list.length ? list : [e], pred);
      });
      el.addEventListener('pointerup', e => emit(2, e, [e], []));
      el.addEventListener('pointercancel', e => emit(3, e, [e], []));
      el.addEventListener('pointerleave', e => { if (!e.buttons) emit(4, e, [], []); });
      if (flags & 2) {
        el.style.touchAction = 'none';
        for (const t of ['touchstart', 'touchmove', 'touchend']) el.addEventListener(t, e => { if (e.cancelable) e.preventDefault(); }, { passive: false });
        for (const t of ['gesturestart', 'gesturechange', 'gestureend']) document.addEventListener(t, e => e.preventDefault());
        el.addEventListener('contextmenu', e => e.preventDefault());
        el.addEventListener('dblclick', e => e.preventDefault());
      }
      return p + 8;
    });
    // 0x221 LISTEN_KEYS preventList ("z,y,s": Ctrl/Cmd+key keeps from the
    // browser) → KEY (0x61) type (0 down, 1 up), mods (1 ctrl 2 meta 4 shift
    // 8 alt 16 in a text field 32 repeat), key, code
    C.set(0x221, p => {
      views();
      const [list] = S(p); const prevent = new Set(list.split(',').map(s => s.trim().toLowerCase()).filter(Boolean));
      const on = (type, e) => {
        const inField = !!e.target?.closest?.('input, textarea, select, [contenteditable]');
        const mods = (e.ctrlKey ? 1 : 0) | (e.metaKey ? 2 : 0) | (e.shiftKey ? 4 : 0) | (e.altKey ? 8 : 0) | (inField ? 16 : 0) | (e.repeat ? 32 : 0);
        if (!inField && (e.ctrlKey || e.metaKey) && prevent.has(String(e.key).toLowerCase())) e.preventDefault();
        send(0x61, new W().i32(type).i32(mods).str(e.key).str(e.code));
      };
      document.addEventListener('keydown', e => on(0, e));
      document.addEventListener('keyup', e => on(1, e));
      return S(p)[1];
    });
    // 0x222 LISTEN_WHEEL handle → WHEEL (0x62) x, y, dx, dy (px), mods, handle
    C.set(0x222, p => {
      views();
      const handle = I(p), el = elements[handle];
      el?.addEventListener('wheel', e => {
        e.preventDefault();
        const k = e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? window.innerHeight : 1;
        const mods = (e.ctrlKey ? 1 : 0) | (e.metaKey ? 2 : 0) | (e.shiftKey ? 4 : 0) | (e.altKey ? 8 : 0);
        send(0x62, new W().f32(e.clientX).f32(e.clientY).f32(e.deltaX * k).f32(e.deltaY * k).i32(mods).i32(handle));
      }, { passive: false });
      return p + 4;
    });
    // 0x223 LISTEN_VIEWPORT → VIEWPORT (0x63) width, height (CSS px), devicePixelRatio, now and on every change
    C.set(0x223, p => {
      let last = '';
      const fire = () => {
        const w = document.documentElement.clientWidth || window.innerWidth, h = document.documentElement.clientHeight || window.innerHeight, d = window.devicePixelRatio || 1;
        const key = w + 'x' + h + '@' + d; if (key === last) return; last = key;
        send(0x63, new W().f32(w).f32(h).f32(d));
      };
      window.addEventListener('resize', fire);
      window.visualViewport?.addEventListener('resize', fire);
      const watchDpr = () => { const m = matchMedia(`(resolution: ${window.devicePixelRatio}dppx)`); m.addEventListener?.('change', () => { fire(); watchDpr(); }, { once: true }); };
      try { watchDpr(); } catch {}
      fire();
      return p;
    });
    // 0x224 LISTEN_PAGE_HIDE → VISIBILITY-like (0x66) state: 0 visible, 1 hidden, 2 pagehide
    C.set(0x224, p => {
      const fire = s => send(0x66, new W().i32(s));
      document.addEventListener('visibilitychange', () => fire(document.visibilityState === 'hidden' ? 1 : 0));
      window.addEventListener('pagehide', () => fire(2));
      return p;
    });

    // ════ files.nim: IndexedDB, downloads, file picker, share ════════════
    const schema = new Map(), dbs = new Map();
    function openDb(name) {
      if (dbs.has(name)) return dbs.get(name);
      const want = schema.get(name);
      const pr = (async () => {
        if (!want && indexedDB.databases) {
          const list = await indexedDB.databases();
          if (!list.some(d => d.name === name)) return null;      // never create someone else's database
        }
        const open = version => new Promise((res, rej) => {
          const r = version ? indexedDB.open(name, version) : indexedDB.open(name);
          r.onupgradeneeded = () => { for (const s of want || []) if (!r.result.objectStoreNames.contains(s)) r.result.createObjectStore(s); };
          r.onsuccess = () => res(r.result); r.onerror = () => rej(r.error); r.onblocked = () => rej(new Error('blocked'));
        });
        let db = await open(0);
        const missing = [...(want || [])].filter(s => !db.objectStoreNames.contains(s));
        if (missing.length) { const v = db.version + 1; db.close(); db = await open(v); }
        db.onversionchange = () => { db.close(); dbs.delete(name); };
        return db;
      })();
      pr.catch(() => dbs.delete(name));
      dbs.set(name, pr);
      return pr;
    }
    // status 0 ok · 1 not found · 2 error; kind 0 bytes · 1 JSON (a stored
    // object, typed arrays as plain arrays) · 2 text · 3 key list ("\n")
    const reply = (req, status, kind = 0, bytes = null, msg = '') =>
      send(0x64, new W().i32(req).i32(status).i32(kind).i32(bytes ? putBlob(bytes) : -1).i32(bytes ? bytes.length : 0).str(msg));
    const toBytes = v => {
      if (v instanceof Uint8Array) return [0, v];
      if (v instanceof ArrayBuffer) return [0, new Uint8Array(v)];
      if (ArrayBuffer.isView(v)) return [0, new Uint8Array(v.buffer, v.byteOffset, v.byteLength)];
      if (typeof v === 'string') return [2, encoder.encode(v)];
      return [1, encoder.encode(JSON.stringify(v, (k, x) => (ArrayBuffer.isView(x) ? Array.from(x) : x)))];
    };
    async function idb(req, dbName, store, mode, fn) {
      try {
        const db = await openDb(dbName);
        if (!db || !db.objectStoreNames.contains(store)) return reply(req, 1);
        const tx = db.transaction(store, mode), r = fn(tx.objectStore(store));
        await new Promise((res, rej) => { tx.oncomplete = res; tx.onerror = () => rej(tx.error); tx.onabort = () => rej(tx.error || new Error('aborted')); });
        return r;
      } catch (err) { reply(req, 2, 0, null, String(err?.message || err)); return null; }
    }
    // 0x230 IDB_SCHEMA db, stores ("a,b"): the stores this app keeps
    C.set(0x230, p => { views(); const [db, q] = S(p); const [stores, q2] = S(q); schema.set(db, new Set(stores.split(',').filter(Boolean))); return q2; });
    // 0x231 IDB_PUT req, db, store, key, ptr, len (bytes)
    C.set(0x231, p => {
      views();
      const req = I(p); const [db, a] = S(p + 4); const [store, b] = S(a); const [key, c] = S(b);
      const bytes = new Uint8Array(mem().buffer, I(c) >>> 0, I(c + 4)).slice();
      idb(req, db, store, 'readwrite', s => s.put(bytes, key)).then(r => r && reply(req, 0));
      return c + 8;
    });
    // 0x232 IDB_GET req, db, store, key
    C.set(0x232, p => {
      views();
      const req = I(p); const [db, a] = S(p + 4); const [store, b] = S(a); const [key, c] = S(b);
      idb(req, db, store, 'readonly', s => s.get(key)).then(r => {
        if (!r) return; if (r.result === undefined) return reply(req, 1);
        const [kind, bytes] = toBytes(r.result); reply(req, 0, kind, bytes);
      });
      return c;
    });
    // 0x233 IDB_DELETE req, db, store, key
    C.set(0x233, p => {
      views();
      const req = I(p); const [db, a] = S(p + 4); const [store, b] = S(a); const [key, c] = S(b);
      idb(req, db, store, 'readwrite', s => s.delete(key)).then(r => r && reply(req, 0));
      return c;
    });
    // 0x234 IDB_KEYS req, db, store
    C.set(0x234, p => {
      views();
      const req = I(p); const [db, a] = S(p + 4); const [store, b] = S(a);
      idb(req, db, store, 'readonly', s => s.getAllKeys()).then(r => r && reply(req, 0, 3, encoder.encode((r.result || []).map(String).join('\n'))));
      return b;
    });
    // 0x235 DOWNLOAD_BYTES ptr, len, filename, mime
    const download = (blob, name) => {
      const a = document.createElement('a'); a.href = URL.createObjectURL(blob); a.download = name;
      document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(a.href), 30000);
    };
    C.set(0x235, p => {
      views();
      const bytes = new Uint8Array(mem().buffer, I(p) >>> 0, I(p + 4)).slice();
      const [name, a] = S(p + 8); const [mime, b] = S(a);
      download(new Blob([bytes], { type: mime || 'application/octet-stream' }), name);
      return b;
    });
    // 0x236 DOWNLOAD_CANVAS canvas, filename, mime
    C.set(0x236, p => {
      views();
      const c = elements[I(p)]; const [name, a] = S(p + 4); const [mime, b] = S(a);
      c?.toBlob(blob => blob && download(blob, name), mime || 'image/png');
      return b;
    });
    // 0x237 SHARE_CANVAS canvas, filename, title (the share sheet; a download without one)
    C.set(0x237, p => {
      views();
      const c = elements[I(p)]; const [name, a] = S(p + 4); const [title, b] = S(a);
      c?.toBlob(async blob => {
        if (!blob) return;
        const file = new File([blob], name, { type: blob.type });
        try { if (navigator.canShare?.({ files: [file] })) await navigator.share({ files: [file], title }); else download(blob, name); }
        catch (err) { if (err?.name !== 'AbortError') download(blob, name); }
      }, 'image/png');
      return b;
    });
    env.bindweb_x_can_share = () => (navigator.canShare && navigator.share ? 1 : 0);
    // 0x238 OPEN_FILE req, accept → FILE (0x65) req, status, blob, size, name
    C.set(0x238, p => {
      views();
      const req = I(p); const [accept, a] = S(p + 4);
      const input = document.createElement('input'); input.type = 'file'; input.accept = accept; input.hidden = true;
      input.addEventListener('change', async () => {
        const f = input.files?.[0]; input.remove();
        if (!f) return send(0x65, new W().i32(req).i32(1).i32(-1).i32(0).str(''));
        try { const bytes = new Uint8Array(await f.arrayBuffer()); send(0x65, new W().i32(req).i32(0).i32(putBlob(bytes)).i32(bytes.length).str(f.name)); }
        catch { send(0x65, new W().i32(req).i32(2).i32(-1).i32(0).str(f.name)); }
      });
      document.body.appendChild(input); input.click();
      return a;
    });
    // 0x239 PERSIST_STORAGE: ask the browser to keep this site's data
    C.set(0x239, p => { try { navigator.storage?.persist?.(); } catch {} return p; });

    // ════ gpux.nim: WebGPU ═══════════════════════════════════════════════
    // Objects live in one table under ids Nim chooses. A descriptor's
    // "module" / "buffer" / "texture" / "sampler" / "layout" fields take ids.
    const G = { adapter: null, dev: null, format: 'bgra8unorm', objs: new Map(), enc: null, pass: null, lost: false, drawn: new Set(), status: 0 };
    env.bindweb_x_gpu_status = () => G.status;
    globalThis.__bindwebGpu = G;      // for tests and the console
    const gpuEvent = (status, msg = '') => (G.status = [2, 1, 3, 2][status],
      send(0x67, new W().i32(status).str(G.format).i32(G.dev ? G.dev.limits.maxTextureDimension2D : 0).str(msg)));
    const gobj = id => G.objs.get(id);
    const resolveIds = v => {
      if (Array.isArray(v)) return v.map(resolveIds);
      if (!v || typeof v !== 'object') return v === 'preferred' ? G.format : v;
      const o = {};
      for (const [k, x] of Object.entries(v)) {
        if (k === 'module' || k === 'sampler') o[k] = gobj(x);
        else if (k === 'buffer') o[k] = gobj(x);
        else if (k === 'texture') { const t = gobj(x); o.resource = t?.createView ? t.createView() : t; }
        else if (k === 'layout' && x && typeof x === 'object') o[k] = gobj(x.pipeline)?.getBindGroupLayout(x.group || 0);
        else o[k] = resolveIds(x);
      }
      return o;
    };
    const gpuView = id => { const o = gobj(id); if (!o) return null; return o.__canvasCtx ? o.ctx.getCurrentTexture().createView() : o.createView(); };
    // 0x240 GPU_INIT powerPreference → GPU (0x67) status, format, maxTexture, message
    C.set(0x240, p => {
      views(); const [pref, q] = S(p);
      G.status = 0;
      (async () => {
        try {
          if (!navigator.gpu) return gpuEvent(0, 'navigator.gpu missing');
          G.adapter = await navigator.gpu.requestAdapter({ powerPreference: pref || undefined }) || await navigator.gpu.requestAdapter();
          if (!G.adapter) return gpuEvent(0, 'no adapter');
          G.dev = await G.adapter.requestDevice(); G.lost = false;
          G.format = navigator.gpu.getPreferredCanvasFormat();
          const dev = G.dev;
          dev.lost.then(info => { if (G.dev !== dev) return; console.warn('WebGPU device lost:', info?.reason, info?.message); G.lost = true; gpuEvent(2, String(info?.message || 'lost')); });
          G.dev.onuncapturederror = e => { console.error('WebGPU:', e.error?.message || e.error); };
          gpuEvent(1);
        } catch (err) { gpuEvent(3, String(err?.message || err)); }
      })();
      return q;
    });
    // 0x241 GPU_CANVAS id, canvas, alphaMode
    C.set(0x241, p => {
      views(); const id = I(p), el = elements[I(p + 4)]; const [mode, q] = S(p + 8);
      if (G.dev && el) {
        const ctx = el.getContext('webgpu');
        if (ctx) { ctx.configure({ device: G.dev, format: G.format, alphaMode: mode || 'premultiplied' }); G.objs.set(id, { __canvasCtx: true, ctx }); }
      }
      return q;
    });
    // 0x242 GPU_SHADER id, code
    C.set(0x242, p => { views(); const id = I(p); const [code, q] = S(p + 4); if (G.dev) G.objs.set(id, G.dev.createShaderModule({ code })); return q; });
    // 0x243 GPU_PIPELINE id, descriptor (JSON)
    C.set(0x243, p => {
      views(); const id = I(p); const [json, q] = S(p + 4);
      if (G.dev) { const d = resolveIds(JSON.parse(json)); if (!d.layout) d.layout = 'auto'; G.objs.set(id, G.dev.createRenderPipeline(d)); }
      return q;
    });
    // 0x244 GPU_BUFFER id, size, usage
    C.set(0x244, p => { views(); const id = I(p); if (G.dev) G.objs.set(id, G.dev.createBuffer({ size: Math.max(16, (I(p + 4) + 3) & ~3), usage: I(p + 8) })); return p + 12; });
    // 0x245 GPU_WRITE_BUFFER id, offset, ptr, len
    C.set(0x245, p => {
      views(); const b = gobj(I(p)), len = I(p + 12);
      if (G.dev && b && len > 0) G.dev.queue.writeBuffer(b, I(p + 4), mem().buffer, I(p + 8) >>> 0, (len + 3) & ~3);
      return p + 16;
    });
    // 0x246 GPU_TEXTURE id, w, h, usage, samples, format
    C.set(0x246, p => {
      views(); const id = I(p); const [format, q] = S(p + 20);
      if (G.dev) G.objs.set(id, G.dev.createTexture({ size: [Math.max(1, I(p + 4)), Math.max(1, I(p + 8))], usage: I(p + 12), sampleCount: I(p + 16) || 1, format: format === 'preferred' ? G.format : format }));
      return q;
    });
    // 0x247 GPU_WRITE_TEXTURE id, ptr, w, h, bytesPerRow
    C.set(0x247, p => {
      views(); const t = gobj(I(p)), w = I(p + 8), h = I(p + 12), bpr = I(p + 16);
      if (G.dev && t) G.dev.queue.writeTexture({ texture: t }, new Uint8Array(mem().buffer, I(p + 4) >>> 0, bpr * h), { bytesPerRow: bpr }, [w, h]);
      return p + 20;
    });
    // 0x248 GPU_SAMPLER id, descriptor
    C.set(0x248, p => { views(); const id = I(p); const [json, q] = S(p + 4); if (G.dev) G.objs.set(id, G.dev.createSampler(JSON.parse(json || '{}'))); return q; });
    // 0x249 GPU_BIND_GROUP id, pipeline, group, entries (JSON)
    C.set(0x249, p => {
      views(); const id = I(p), pl = gobj(I(p + 4)), group = I(p + 8); const [json, q] = S(p + 12);
      if (G.dev && pl) {
        const entries = JSON.parse(json).map(e => {
          if ('buffer' in e) return { binding: e.binding, resource: { buffer: gobj(e.buffer), offset: e.offset || 0, size: e.size } };
          if ('texture' in e) return { binding: e.binding, resource: gobj(e.texture).createView() };
          if ('sampler' in e) return { binding: e.binding, resource: gobj(e.sampler) };
          return e;
        });
        G.objs.set(id, G.dev.createBindGroup({ layout: pl.getBindGroupLayout(group), entries }));
      }
      return q;
    });
    // 0x24A GPU_DESTROY id
    C.set(0x24A, p => { views(); const id = I(p), o = gobj(id); if (o && o.destroy) { try { o.destroy(); } catch {} } if (o?.__canvasCtx) { try { o.ctx.unconfigure(); } catch {} } G.objs.delete(id); return p + 4; });
    // 0x24B GPU_BEGIN_PASS color, resolve, clear, depth, storeColor, r g b a depthClear
    C.set(0x24B, p => {
      views();
      const color = I(p), resolve = I(p + 4), clear = I(p + 8), depth = I(p + 12), store = I(p + 16);
      let q = p + 20, r, g, b, a, dc;
      [r, q] = D(q); [g, q] = D(q); [b, q] = D(q); [a, q] = D(q); [dc, q] = D(q);
      if (!G.dev || G.lost) { G.pass = null; return q; }
      if (G.pass) { G.pass.end(); G.pass = null; }
      if (!G.enc) G.enc = G.dev.createCommandEncoder();
      const view = gpuView(color);
      if (!view) return q;
      const att = { view, loadOp: clear ? 'clear' : 'load', storeOp: store ? 'store' : 'discard', clearValue: { r, g, b, a } };
      if (resolve) att.resolveTarget = gpuView(resolve);
      for (const t of [color, resolve]) { const o = gobj(t); if (o?.__canvasCtx) G.drawn.add(o.ctx.canvas); }
      const desc = { colorAttachments: [att] };
      if (depth) desc.depthStencilAttachment = { view: gpuView(depth), depthClearValue: dc, depthLoadOp: 'clear', depthStoreOp: 'discard' };
      G.pass = G.enc.beginRenderPass(desc);
      return q;
    });
    // 0x24C SET_PIPELINE id · 0x24D SET_BIND_GROUP index, id · 0x24E SET_VERTEX_BUFFER slot, id, offset
    C.set(0x24C, p => { views(); const o = gobj(I(p)); if (G.pass && o) G.pass.setPipeline(o); return p + 4; });
    C.set(0x24D, p => { views(); const o = gobj(I(p + 4)); if (G.pass && o) G.pass.setBindGroup(I(p), o); return p + 8; });
    C.set(0x24E, p => { views(); const o = gobj(I(p + 4)); if (G.pass && o) G.pass.setVertexBuffer(I(p), o, I(p + 8)); return p + 12; });
    // 0x24F DRAW vertexCount, instanceCount, firstVertex, firstInstance
    C.set(0x24F, p => { views(); if (G.pass) G.pass.draw(I(p), I(p + 4), I(p + 8), I(p + 12)); return p + 16; });
    // 0x250 SET_SCISSOR x, y, w, h
    C.set(0x250, p => { views(); if (G.pass) G.pass.setScissorRect(I(p), I(p + 4), I(p + 8), I(p + 12)); return p + 16; });
    // 0x251 END_PASS · 0x252 SUBMIT · 0x253 SET_STENCIL_REFERENCE v
    C.set(0x251, p => { if (G.pass) { G.pass.end(); G.pass = null; } return p; });
    C.set(0x252, p => {
      if (G.pass) { G.pass.end(); G.pass = null; }
      if (G.enc && G.dev) { G.dev.queue.submit([G.enc.finish()]); }
      G.enc = null;
      // Tests (globalThis.__gpuxSnapshot): a canvas's picture can only be read
      // in the task that drew it, so a 2D copy is kept on el.__snap.
      if (globalThis.__gpuxSnapshot) for (const el of G.drawn) {
        const s = el.__snap || (el.__snap = document.createElement('canvas')); s.id = s.id || (el.id || 'gpu') + '-snap';
        if (s.width !== el.width || s.height !== el.height) { s.width = el.width; s.height = el.height; }
        const g = s.getContext('2d'); g.clearRect(0, 0, s.width, s.height); g.drawImage(el, 0, 0);
      }
      G.drawn.clear();
      return p;
    });
    C.set(0x253, p => { views(); if (G.pass) G.pass.setStencilReference(I(p)); return p + 4; });
  });
  return runner;
}
export default installBindwebExtensions;
