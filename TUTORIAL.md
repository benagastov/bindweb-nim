# Nim BindWeb WASM IDE — Complete Beginner-to-Advanced Tutorial (Windows & Linux)

This guide walks you step-by-step through installing the IDE, running it locally on **Windows**, **Linux**, or **macOS**, compiling your first **Nim → WebAssembly** app, editing real project folders on disk (**Option B**), and visualizing full-stack APIs with the **Web Routes Diagram**.

---

## Table of Contents

1. [Which Mode Should I Choose? (Option A vs Option B)](#1-which-mode-should-i-choose-option-a-vs-option-b)
2. [Installation & First Launch on Windows](#2-installation--first-launch-on-windows)
3. [Installation & First Launch on Linux & macOS](#3-installation--first-launch-on-linux--macos)
4. [Your First Nim → WebAssembly App (In the Browser)](#4-your-first-nim--webassembly-app-in-the-browser)
5. [Building & Deploying a Standalone Static WASM Website](#5-building--deploying-a-standalone-static-wasm-website)
6. [Option B In-Depth: Editing Real Project Folders on Disk](#6-option-b-in-depth-editing-real-project-folders-on-disk)
7. [Web Routes Diagram Tutorial (Nim Server + BindWeb Client + Flask)](#7-web-routes-diagram-tutorial-nim-server--bindweb-client--flask)
8. [Running the Built-In Nim HTTP Server Locally (Windows & Linux)](#8-running-the-built-in-nim-http-server-locally-windows--linux)
9. [Essential IntelliJ-Style Shortcuts & Productivity Tips](#9-essential-intellij-style-shortcuts--productivity-tips)
10. [Troubleshooting](#10-troubleshooting)

---

## 1. Which Mode Should I Choose? (Option A vs Option B)

The entire IDE (`dist/ide.wasm`) and the Nim → WASM compiler (`dist/vendor/nim/nim.wasm` + `wcc`) run **100% inside your web browser**. The only thing a tiny local server does is hand those files to your browser (and, in Option B, let the browser read/save files in folders you explicitly allow).

| Feature | **Option A: Browser-Only (Static)** | **Option B: Local / Server Folder Mode** |
|---|---|---|
| Requirements | Any static HTTP server (Python, Node, nginx, GitHub Pages) | Python 3 (built-in stdlib, zero pip) **or** native Nim `ideserve` **or** Flask |
| Compile Nim → WASM & Preview | Yes (100% offline in browser) | Yes (100% offline in browser) |
| Web Routes Diagram | Yes (browser projects & built-in examples) | Yes (real folders on your PC + browser projects) |
| Where files are saved | Browser IndexedDB | Directly in your real folder on Windows/Linux disk |
| Switch between Browser & Disk | Browser project only | Switch freely anytime (**Project Menu → Open Local / Server Folder…**) |

**Recommendation:** Start with **Option B** (`start.bat` / `./start.sh`) — it gives you everything in Option A *plus* real local folder editing.

---

## 2. Installation & First Launch on Windows

### Prerequisites
- **Python 3.8+** (recommended, easiest) — OR **Nim 2.0+** (if you want the native `ideserve.exe` binary).
- A modern browser (Chrome, Edge, Brave, or Firefox).

If you don't have Python 3 yet:
- Open **PowerShell** and run:
  ```powershell
  winget install -e --id Python.Python.3.12
  ```
- Or download from [python.org/downloads](https://www.python.org/downloads/) and check **"Add Python to PATH"** during setup.

### Step-by-step
1. **Download or clone** this repository to a folder such as `C:\Tools\bindweb-ide`.
2. **Run one-time setup**:
   - Double-click **`install.bat`** (or run `.\install.ps1` in PowerShell).
   - If Nim is installed, it automatically compiles native `bin\ideserve.exe`.
   - It creates a sample `workspaces.conf` and a **Desktop shortcut** (`Nim BindWeb WASM IDE`).
3. **Start the IDE**:
   - Double-click **`start.bat`** (or the Desktop shortcut), **OR** open PowerShell in the folder:
     ```powershell
     # Option B: edit a real project folder on your PC (no token prompt on localhost)
     .\start.ps1 -Dir "C:\Users\YourName\Projects\my-nim-app"

     # Option B with multiple folders at once
     .\start.ps1 -Dir "C:\Projects\frontend" -Dir "C:\Projects\backend"

     # Option A: browser-only static mode (no disk access)
     .\start.ps1 -Static
     ```
4. Your browser opens **`http://127.0.0.1:8471/`**. Wait a few seconds on the very first load while the browser caches the 12 MB `nim.wasm` + `wcc` compiler toolchain.

---

## 3. Installation & First Launch on Linux & macOS

### Prerequisites
- **Python 3** (pre-installed on almost every Linux distro and macOS) — OR **Nim 2.0+** for native `bin/ideserve`.

### Step-by-step
```bash
git clone https://github.com/benagastov/bindweb-nim-WASM-compiler.git bindweb-ide
cd bindweb-ide

# 1. One-time setup (checks Python 3 / Nim, builds bin/ideserve if Nim is installed,
#    and links ~/.local/bin/bindweb-ide)
./install.sh

# 2. Launch with Option B pointing to your project folder
./start.sh --dir ~/projects/my-nim-app

# Or launch Option A (browser-only static mode)
./start.sh --static
```

Once installed, you can run `bindweb-ide --dir .` from **any** project folder if `~/.local/bin` is in your `PATH`.

---

## 4. Your First Nim → WebAssembly App (In the Browser)

Once **`http://127.0.0.1:8471/`** loads and the bottom status bar says **Ready**:

1. Open **`main.nim`** in the Project tree on the left (or load a starter via **Main Menu (≡) → File → Open Browser Example…**).
2. Try pasting this interactive BindWeb DOM app into `main.nim`:
   ```nim
   import bindweb
   import apis/dom

   var clicks = 0

   let root = dom.body()
   let title = dom.createElement("h2")
   title.setText("Hello from Nim -> WebAssembly!")
   root.appendChild(title)

   let btn = dom.createElement("button")
   btn.setText("Clicked 0 times")
   btn.onClick proc() =
     inc clicks
     btn.setText("Clicked " & $clicks & " times")
   root.appendChild(btn)
   ```
3. Press **`Shift+F10`** (or click the green **▶ Run** button in the top toolbar).
4. Watch the **Run** tool window compile `main.nim → C → .wasm` right inside your browser, and see your live interactive button appear in the **Preview** tool window!
5. **Inspect BindWeb APIs directly**: Hold `Ctrl` and click `bindweb` or `apis/dom` (or expand **External Libraries → bindweb** in the Project tree) to browse `apis/dom.nim`, `apis/canvas.nim`, `apis/fetch.nim`, `apis/audio.nim`, `apis/image.nim`, `apis/system.nim`, and Nim's full standard library.

---

## 5. Building & Deploying a Standalone Static WASM Website

When you want to publish your Nim → WASM app to GitHub Pages, Netlify, Cloudflare Pages, or any web server:

1. Open **Settings (⚙) → Compiler** and pick an optimization level (e.g. `O2` or `Oz` for smaller `.wasm` size).
2. Press **`Ctrl+F9`** (or click the **Build** hammer button in the toolbar).
3. The IDE compiles your project into the **`Site`** folder in the Project tree:
   - `index.html` — self-contained boot page with the BindWeb JS runtime inlined
   - `main.wasm` (plus one `.wasm` per `.nim` module in your project)
4. Click **Preview Site** to test the built static bundle, or right-click **`Site` → Download Site ZIP**.
5. Unzip anywhere and serve with any static host — zero server dependencies.

---

## 6. Option B In-Depth: Editing Real Project Folders on Disk

Option B connects the browser IDE to real folders on your Windows or Linux disk through `POST /api/fs`.

### 6.1 Quick Mode (`--local-open`, localhost only)
Best for single-user local development on your own PC:
- **Windows**:
  ```powershell
  .\start.ps1 -Dir "C:\Users\You\my-app"
  ```
- **Linux / macOS**:
  ```bash
  ./start.sh --dir ~/my-app
  ```
Then inside the IDE:
1. Click the **Project widget** in the top-left (or **File → Open Server Folder…**).
2. Pick your folder (`my-app`) from the popup — **no token prompt needed** because `--local-open` is active on `127.0.0.1`.
3. Edit files, create/rename/delete files, compile WASM, and open the Web Routes Diagram directly on your real codebase. Every save writes immediately to disk.
4. Switch back anytime via **Project widget → Open Browser Project**.

### 6.2 Multi-Folder Config (`workspaces.conf`) + Token Auth
If you work on several repositories or expose the IDE on a LAN/VPN server, configure **`workspaces.conf`** (one folder per line: `id | Label | path`):

**Windows (`workspaces.conf`):**
```text
webapp  | My Nim Web App   | C:\Users\You\Projects\webapp
flask   | Flask API        | C:\Users\You\Projects\flask-api
```

**Linux (`workspaces.conf`):**
```text
webapp  | My Nim Web App   | /home/you/projects/webapp
flask   | Flask API        | /home/you/projects/flask-api
```

Start with token authentication enabled:
- **Windows**: `.\start.ps1 -Token` (auto-generates `fs.token` on first run if missing)
- **Linux**: `./start.sh --token`

In the IDE, click **File → Open Server Folder…** and paste the token from `fs.token` once (saved in browser storage; click *Forget Access Token* anytime to clear it).

### 6.3 Building & Running Native Nim `ideserve` (Optional, Fastest)
You can compile the high-performance native Nim server on either OS:

- **Linux / macOS**:
  ```bash
  nim c -d:release -o:bin/ideserve server/ideserve.nim
  ./bin/ideserve --host 127.0.0.1 --port 8471 --web ./dist --dir ~/my-app --local-open
  ```
  *(Add `-d:ssl` and set `IDE_TLS_CERT` / `IDE_TLS_KEY` if you want native HTTPS.)*

- **Windows (PowerShell / CMD)**:
  ```powershell
  nim c -d:release -o:bin\ideserve.exe server\ideserve.nim
  .\bin\ideserve.exe --host 127.0.0.1 --port 8471 --web .\dist --dir C:\Projects\my-app --local-open
  ```

Once `bin/ideserve` (or `bin\ideserve.exe`) exists, `start.sh` and `start.bat`/`start.ps1` automatically use it!

### 6.4 Using the Flask Backend (`server/ide_fs_flask.py`)
If you prefer integrating the IDE into an existing Python/Flask app:
```bash
pip install flask
IDE_WEB=./dist IDE_FS_DIR=/path/to/project IDE_FS_LOCAL_OPEN=1 python3 server/ide_fs_flask.py
```
Or mount `make_fs_blueprint(...)` in your own Flask application.

### 6.5 Built-in Safety Rules
- **Secrets stay on disk**: `.env`, `*.pem`, `*.key`, `*token*`, `*secret*`, and any file containing private keys or high-entropy API keys are marked locked and never sent to the browser.
- **Symlink jail**: Paths are resolved against `realpath`; symlinks pointing outside a workspace folder are refused.
- **Trash folder**: Deleted files are moved into `.ide-trash/` with a timestamp instead of being permanently deleted.

---

## 7. Web Routes Diagram Tutorial (Nim Server + BindWeb Client + Flask)

The **Web Routes Diagram** automatically scans your open project (browser project *or* real Option B folder) and draws a clean, interactive architecture map showing:

1. **HTML Pages** (`web/*.html`) — `<title>`, `<form method="POST" action="...">`, `<a href="...">`, and BindWeb links (`<meta name="bindweb-entry" content="client/app.nim" />` or `<script data-nim="client/app.nim">`).
2. **BindWeb Nim WASM Clients** (`client/*.nim`) — `apis/fetch` (`fetch.get/post/put/patch/delete`), `xhrRequest`, `fetchPut`/`fetchDelete`, `apis/system` navigation (`open_url`/`navigate`), and Nim `const` URL prefixes.
3. **HTTP Server Route Groups & Endpoints**:
   - **Nim servers** (`std/asynchttpserver`, Jester, Prologue): `if path == "..."`, `case path of "..."`, `path.startsWith("/api/notes/")`, HTTP methods (`HttpGet`/`HttpPost`/`HttpPut`/`HttpDelete`), and auth guards (`authenticated(req)`, `requireAuth(req)`).
   - **Python Flask**: `@app.route(...)`, `@bp.get(...)`, `@bp.post(...)`, `Blueprint(..., url_prefix=...)`, and path parameters (`<int:note_id>` → `:note_id`).

### Try the Built-In Demo Right Now
1. Open **Main Menu (≡) → File → Open Browser Example…**.
2. Select **Nim Web Server & BindWeb Client** and click **Open Example**.
3. The IDE loads a multi-file 100% Nim full-stack project (`server/server.nim`, `server/routes_auth.nim`, `server/routes_notes.nim`, `client/app.nim`, `client/auth.nim`, `web/index.html`, `web/login.html`) and opens the **Web Routes** tab automatically.
4. Explore the interactive diagram:
   - **Pan & Zoom**: Drag the canvas to pan; scroll wheel (or `+` / `-` / `Fit`) to zoom; use the corner minimap to jump.
   - **Grouped vs Expanded**: Toggle the **Expand Routes** chip in the diagram toolbar to switch between compact route-group cards and individual endpoint cards.
   - **Filter & Search**: Type `/api/notes` or `POST` into the diagram filter box to highlight matching nodes and paths.
   - **Jump to Source**: Click any node or route row to inspect its details, or double-click to jump straight to that line in the editor.
   - **Export**: Click **Export** to save the diagram as crisp **SVG** or **PNG**.

### Using It on Your Own Project
Open any Nim web server or Python Flask repository via **Option B** (`./start.sh --dir /path/to/repo` or `.\start.ps1 -Dir C:\path\to\repo`), open the folder in the IDE, and click the **Web Routes Diagram** button in the top toolbar (or **View → Show Web Routes Diagram**).

*(Note: Test folders like `tests/` and `.js`/`.mjs` test scripts are intentionally excluded so your Web Routes architecture stays focused on your Nim/Flask server, HTML pages, and BindWeb Nim clients.)*

---

## 8. Running the Built-In Nim HTTP Server Locally (Windows & Linux)

Remember the runtime split in a full-stack Nim web app:
- **`client/*.nim`** compiles to **WebAssembly** inside the BindWeb IDE and runs in the browser.
- **`server/*.nim`** uses `std/asynchttpserver` (TCP sockets) and compiles to a **native executable** on Windows or Linux.

To run `server/server.nim` from the built-in example natively on your PC (requires [Nim](https://nim-lang.org/install.html)):

- **Linux / macOS**:
  ```bash
  nim c -r server/server.nim
  # Listening on http://127.0.0.1:8080
  ```
- **Windows (PowerShell / CMD)**:
  ```powershell
  nim c -r server\server.nim
  # Listening on http://127.0.0.1:8080
  ```

Then visit `http://127.0.0.1:8080/api/health` to test the live endpoint!

---

## 9. Essential IntelliJ-Style Shortcuts & Productivity Tips

| Action | Windows / Linux | macOS |
|---|---|---|
| **Run current file (Nim → WASM)** | `Shift+F10` | `Ctrl+R` |
| **Build static Site** | `Ctrl+F9` | `Cmd+F9` |
| **Search Everywhere** | `Double Shift` | `Double Shift` |
| **Go to File** | `Ctrl+Shift+N` | `Cmd+Shift+O` |
| **Find Action** | `Ctrl+Shift+A` | `Cmd+Shift+A` |
| **Go to Declaration** | `Ctrl+B` or `Ctrl+Click` | `Cmd+B` or `Cmd+Click` |
| **Find Usages** | `Alt+F7` | `Option+F7` |
| **File Structure** | `Ctrl+F12` | `Cmd+F12` |
| **Entities Tool Window** | `Alt+0` | `Cmd+0` |
| **Toggle Entity Bookmark** | `Ctrl+F11` | `Cmd+F11` |
| **Duplicate Line** | `Ctrl+D` | `Cmd+D` |
| **Delete Line** | `Ctrl+Y` | `Cmd+Backspace` |
| **Toggle Comment** | `Ctrl+/` | `Cmd+/` |
| **Add Next Occurrence (Multi-caret)** | `Alt+J` | `Ctrl+G` |
| **Live Templates (`proc`, `for`, `if`, `main`)** | Type abbrev + `Tab` (or `Ctrl+J`) | Type abbrev + `Tab` (or `Cmd+J`) |
| **Quick Switch Theme (Dark / Light)** | `` Ctrl+` `` | `` Ctrl+` `` |

You can switch between Windows/Linux and macOS keymaps anytime in **Settings (⚙) → Keymap**.

---

## 10. Troubleshooting

- **Windows PowerShell says "running scripts is disabled"**:
  Use `start.bat` / `install.bat` (they run PowerShell with `-ExecutionPolicy Bypass` automatically), or run:
  ```powershell
  powershell -ExecutionPolicy Bypass -File .\start.ps1
  ```
- **Port `8471` is already in use**:
  Pass a different port: `./start.sh --port 8480` or `.\start.ps1 -Port 8480`.
- **Browser shows an older version after updating**:
  Press `Ctrl+Shift+R` (hard reload) to refresh `index.html` and `ide.wasm`.
- **"Local/server folders need the IDE served by ideserve…"**:
  You launched in Option A (`--static` or `python3 -m http.server`). Restart with `./start.sh --dir <folder>` (Linux/macOS) or `.\start.ps1 -Dir <folder>` (Windows).
- **"Refusing --local-open on non-loopback host"**:
  For safety, zero-token `--local-open` is only allowed on `127.0.0.1` / `localhost`. When binding `0.0.0.0` or a LAN IP, remove `--local-open` (or pass `--token`) so `fs.token` protects your files.
- **Want to verify the IDE works without modifying your disk?**
  Run `./start.sh --static` or `.\start.ps1 -Static` — all edits stay inside your browser's IndexedDB.
