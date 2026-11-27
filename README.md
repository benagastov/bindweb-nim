# Nim BindWeb WASM IDE & Compiler

An IntelliJ-style **Nim → WebAssembly IDE** written in **Nim compiled to WebAssembly** (`dist/ide.wasm`), bundling the complete **in-browser BindWeb compiler toolchain** (`nim.wasm` + `wcc` C compiler + Binaryen optimizer + `bindweb` standard library) and an interactive **Web Routes Diagram** visualizer.

No Docker, no cloud account, and no local Nim installation required to compile and run Nim → WebAssembly apps right in your browser.

> **New here?** Read the step-by-step beginner guide in **[TUTORIAL.md](TUTORIAL.md)** (Windows & Linux).

---

## Quick Start (1 Command — Windows, Linux & macOS)

### Windows
1. Download or clone this repository.
2. **Option 1 (Easiest):** Double-click **`install.bat`** once (creates a Desktop shortcut & optional native server), then double-click **`start.bat`**.
3. **Option 2 (PowerShell):**
   ```powershell
   # Open the IDE with Option B (edit real folders on your PC)
   .\start.ps1 -Dir C:\path\to\your\project

   # Or Option A (browser-only static mode, no disk access)
   .\start.ps1 -Static
   ```

### Linux / macOS
```bash
./install.sh                         # checks Python 3 / Nim, builds bin/ideserve if Nim is installed
./start.sh --dir ~/projects/myapp    # Option B: edit real folders on disk
./start.sh --static                  # Option A: browser-only static mode
```

Your browser opens **`http://127.0.0.1:8471/`** automatically.

---

## Key Features

- **Complete In-Browser Nim → WASM Compiler (`dist/`)**: Compiles `.nim` files directly to `.wasm` inside your browser using `nim.wasm` + `wcc` + optional Binaryen `-O1/-O2/-O3/-Os/-Oz` optimization, with live Preview (`Shift+F10`) and static-site Build (`Ctrl+F9` → downloadable ZIP).
- **Web Routes Diagram (`View → Show Web Routes Diagram`)**:
  - Automatically maps **Nim HTTP servers** (`std/asynchttpserver`, Jester, Prologue) and **Python Flask Blueprints** (`@app.route`, `@bp.get/post/put/delete`, `url_prefix`, `<int:id>` normalization).
  - Automatically maps **HTML pages** (`<form action>`, `<a href>`, `<meta name="bindweb-entry">`, `data-nim`) and **BindWeb Nim WASM clients** (`apis/fetch`, `xhrRequest`, `apis/system` navigation).
  - Clean orthogonal obstacle-avoiding routing, grouped/expanded endpoint cards, pan/zoom, minimap, filter/search, click-to-jump to source, and SVG/PNG export.
  - Try it immediately via **File → Open Browser Example… → Nim Web Server & BindWeb Client**.
- **IntelliJ-Style Workbench & Editor** (following OpenIDEA, Apache 2.0):
  - Canvas-rendered editor with line-incremental Nim & C syntax highlighting, multi-caret (`Alt+J`, `Alt+drag`), code folding, bracket matching, soft wrap, parameter hints, live templates (`Ctrl+J`), and sticky lines.
  - Code insight: autocomplete, Go to Declaration (`Ctrl+B` / `Ctrl+Click` into project files, Nim stdlib, and `bindweb`), Find Usages (`Alt+F7`), Rename, File Structure (`Ctrl+F12`), Entities (`Alt+0`), Entity Bookmarks (`Ctrl+F11`), and Search Everywhere (`Double Shift`).
- **Two Local Modes (Windows & Linux)**:
  - **Option A — Browser-Only Static Mode**: Serve `dist/` with any static HTTP server (`python3 -m http.server 8471 -d dist`). Projects stay in browser IndexedDB.
  - **Option B — Local / Server Folder Mode (`POST /api/fs`)**: Open, edit, save, and diagram real folders on your Windows or Linux disk using:
    1. `server/ide_local_server.py` (Python 3 standard library only — zero dependencies),
    2. `server/ideserve.nim` (native Nim binary for Linux, macOS, and Windows `ideserve.exe`), or
    3. `server/ide_fs_flask.py` (drop-in Flask blueprint).

---

## Security for Local & Server Folders (Option B)

Every Option B backend (`ideserve.nim`, `ide_local_server.py`, `ide_fs_flask.py`) enforces the same safety rules:

- **Explicit allowlist**: Only folders passed via `--dir` or listed in `workspaces.conf` are accessible.
- **Loopback guard**: `--local-open` (zero-token convenience mode) is **only** permitted on `127.0.0.1` / `localhost` / `::1`; remote hosts require a strong token in `fs.token` (`X-IDE-Token`).
- **Symlink containment**: Paths are canonicalized and refused if they escape the workspace root.
- **Secret guard**: `.env`, `*.pem`, `*.key`, `*token*`, `*secret*`, and files containing high-entropy credentials or private keys are listed as locked and never sent to or overwritten by the browser.
- **Safe deletes**: Removed files are moved to `.ide-trash/` instead of being permanently unlinked.

---

## Repository Layout

| Path | Description |
|---|---|
| `dist/` | Ready-to-run IDE & bundled BindWeb WASM compiler (`index.html`, `ide.wasm`, `qweb.js`, `toolchain.js`, `src/`, `vendor/`, `libpacks/`) |
| `start.sh`, `start.ps1`, `start.bat` | One-command launchers for Linux, macOS, and Windows |
| `install.sh`, `install.ps1`, `install.bat` | Beginner setup scripts (check prerequisites, build native `ideserve`, create shortcut/link) |
| `TUTORIAL.md` | In-depth beginner-to-advanced guide (Windows & Linux, Option A/B, Nim→WASM, Web Routes Diagram) |
| `nim/ide/` | Full Nim source code of the IDE itself (`editor`, `insight`, `arch_web`, `arch_router`, `diagram`, `workbench`, `examples_data`, …) |
| `web/` | HTML shell, CSS themes, icons, fonts, JS toolchain bridge, and `web/src-public/site-template.js` |
| `server/` | Cross-platform Option B servers: `ideserve.nim` + `fs_gateway.nim` (Nim), `ide_local_server.py` (zero-dep Python), `ide_fs_flask.py` (Flask) |
| `deploy/workspaces.conf` | Example multi-folder workspace configuration template |
| `tools/build.mjs` | Rebuilds `dist/` from `nim/ide/` |
| `tests/` | Native Nim unit tests (`core_test.nim`, `fs_gateway_test.nim`) and Playwright browser suites (`diagram.mjs`, `ide.mjs`, `serverfs.mjs`, `entities.mjs`) |

---

## Building & Testing (Contributors)

```bash
# Native Nim unit tests (editor, lexer, symbols, orthogonal router, Web Routes analyzer)
nim c -r --hints:off --path:nim tests/core_test.nim

# Option B filesystem security & secret-guard tests
nim c -r --hints:off tests/fs_gateway_test.nim

# Build native Option B server (Linux / macOS / Windows)
nim c -d:release -o:bin/ideserve server/ideserve.nim
# On Windows:
# nim c -d:release -o:bin\ideserve.exe server\ideserve.nim

# Refresh dist/ web shell & icon sprite after editing web/
node tools/build.mjs

# Run browser tests against dist/
node tests/diagram.mjs
```

---

## Credits & Licenses

- Workbench design, keymaps, and design tokens (`web/tokens.css`) follow [OpenIDEA](https://github.com/l0ng-ai/openidea) (Apache 2.0, see `LICENSE-OpenIDEA-Apache-2.0.txt` and `NOTICE`).
- Icons are from the JetBrains IntelliJ Platform (Apache 2.0). Not affiliated with JetBrains.
- Fonts: JetBrains Mono and Inter (SIL OFL 1.1, `web/fonts/`).
