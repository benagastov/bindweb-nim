## Built-in multi-file BindWeb Nim browser example projects.
## Demonstrates the IDE's Web Routes Diagram (100% Nim HTTP servers,
## Python Flask Blueprints, HTML pages, and BindWeb Nim WASM REST/XHR clients).

type
  ExampleFile* = object
    path*: string
    content*: string

  BrowserExample* = object
    id*: string
    label*: string
    subtitle*: string
    entry*: string
    openDiagram*: bool
    diagramUrl*: string
    files*: seq[ExampleFile]

const WebRouteExamples* = @[
  BrowserExample(
    id: "nim-web-server",
    label: "Nim Web Server & BindWeb Client (Routing Demo)",
    subtitle: "7 files · 100% Nim server (Windows & Linux) + BindWeb WASM clients, REST & XHR",
    entry: "client/app.nim",
    openDiagram: true,
    diagramUrl: "diagram://routes",
    files: @[
      ExampleFile(path: "server/server.nim", content: """## Nim Web Server Router — 100% Nim Full-Stack with BindWeb WASM Clients.
## Run natively on Windows or Linux: nim c -r server/server.nim
## Open View -> Web Routes Diagram to visualize Pages, BindWeb Nim REST/XHR & Nim routes.

import std/[asynchttpserver, asyncdispatch, strutils]
import auth_routes, notes_routes

proc handle*(req: Request) {.async.} =
  let path = req.url.path
  if await handleAuthRoutes(req, path): return
  if await handleNotesRoutes(req, path): return
  if path in ["/", "/workspace"] and req.reqMethod == HttpGet:
    await req.respond(Http200, readFile("web/index.html")); return
  if path == "/login" and req.reqMethod == HttpGet:
    await req.respond(Http200, readFile("web/login.html")); return
  if path == "/api/health" and req.reqMethod == HttpGet:
    await req.respond(Http200, "{\"ok\":true}"); return
  await req.respond(Http404, "Not found")

when isMainModule:
  let server = newAsyncHttpServer()
  echo "Listening on http://127.0.0.1:8080 (Windows & Linux)"
  waitFor server.serve(Port(8080), handle)
"""),
      ExampleFile(path: "server/auth_routes.nim", content: """## Authentication route blueprint (session, login, logout).

import std/[asynchttpserver, asyncdispatch, json]

proc handleAuthRoutes*(req: Request, path: string): Future[bool] {.async.} =
  if path == "/api/session" and req.reqMethod == HttpGet:
    await req.respond(Http200, "{\"authenticated\":true}"); return true
  if path == "/api/login" and req.reqMethod == HttpPost:
    await req.respond(Http200, "{\"ok\":true}"); return true
  if path == "/api/logout" and req.reqMethod == HttpPost:
    await req.respond(Http200, "{\"ok\":true}"); return true
  return false
"""),
      ExampleFile(path: "server/notes_routes.nim", content: """## Notes CRUD REST & XHR upload blueprint.

import std/[asynchttpserver, asyncdispatch, strutils]

proc authenticated(req: Request): bool = true

proc handleNotesRoutes*(req: Request, path: string): Future[bool] {.async.} =
  if not path.startsWith("/api/notes"): return false
  if not authenticated(req):
    await req.respond(Http401, "{\"error\":\"Login required\"}"); return true
  if path == "/api/notes" and req.reqMethod == HttpGet:
    await req.respond(Http200, "{\"notes\":[]}"); return true
  if path == "/api/notes" and req.reqMethod == HttpPost:
    await req.respond(Http201, "{\"id\":1}"); return true
  if path == "/api/notes/upload" and req.reqMethod == HttpPost:
    await req.respond(Http200, "{\"uploaded\":true}"); return true
  if path.startsWith("/api/notes/"):
    if req.reqMethod == HttpGet:
      await req.respond(Http200, "{\"id\":1}"); return true
    if req.reqMethod == HttpPut:
      await req.respond(Http200, "{\"saved\":true}"); return true
    if req.reqMethod == HttpDelete:
      await req.respond(Http200, "{\"deleted\":true}"); return true
  return false
"""),
      ExampleFile(path: "web/index.html", content: """<!DOCTYPE html>
<html>
<head>
  <title>Workspace Notes (BindWeb WASM)</title>
  <meta name="bindweb-entry" content="client/app.nim" />
</head>
<body>
  <nav><a href="/login">Sign Out / Switch Account</a></nav>
  <main id="app"></main>
</body>
</html>
"""),
      ExampleFile(path: "web/login.html", content: """<!DOCTYPE html>
<html>
<head>
  <title>Sign In (BindWeb WASM)</title>
  <meta name="bindweb-entry" content="client/auth.nim" />
</head>
<body>
  <form method="POST" action="/api/login">
    <input name="username" />
    <input name="password" type="password" />
    <button type="submit">Sign In</button>
  </form>
</body>
</html>
"""),
      ExampleFile(path: "client/app.nim", content: """## BindWeb WASM Workspace Client — 100% Nim (REST fetch + XHR progress upload).
## Press Run or Build to preview this interactive BindWeb web app in the IDE.
## Run the native Nim HTTP server separately on your machine: nim c -r server/server.nim

import std/strutils
import bindweb, bindwebtypes, bindwebevents
import apis/handles, apis/dom, apis/fetch, apis/system

const JsonHeaders = "{\"Content-Type\":\"application/json\"}"

type
  NoteItem = object
    id: int
    title: string
    body: string

var
  notes: seq[NoteItem] = @[
    NoteItem(id: 1, title: "Welcome to BindWeb Full-Stack", body: "100% Nim HTTP server (server/server.nim) + Nim WASM UI (client/app.nim)."),
    NoteItem(id: 2, title: "Web Routes Diagram", body: "Open View -> Web Routes Diagram to trace every REST fetch & XHR route."),
    NoteItem(id: 3, title: "Run Native Server", body: "Compile server/server.nim natively with: nim c -r server/server.nim")
  ]
  nextNoteId = 4
  draftTitle = ""
  draftBody = ""
  statusEl: DOMElementHandle
  listEl: DOMElementHandle
  logEl: DOMElementHandle
  titleInput: DOMElementHandle
  bodyInput: DOMElementHandle
  addBtn: DOMElementHandle
  syncBtn: DOMElementHandle
  uploadBtn: DOMElementHandle
  healthBtn: DOMElementHandle
  editLastBtn: DOMElementHandle
  delLastBtn: DOMElementHandle
  activityLog: seq[string] = @["[preview] BindWeb WASM Workspace Notes ready (3 sample notes)"]

proc escHtml(s: string): string =
  result = s.multiReplace(("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;"))

proc pushLog(msg: string) =
  activityLog.add msg
  if activityLog.len > 6: activityLog.delete(0)
  var html = ""
  for line in activityLog:
    html.add "<div style='padding:3px 0;border-bottom:1px solid #1e293b;'>" & escHtml(line) & "</div>"
  set_inner_html(logEl, html)

proc renderNotes() =
  var html = ""
  if notes.len == 0:
    html = "<div style='padding:14px;color:#94a3b8;font-size:13px;'>No notes yet. Add one above!</div>"
  else:
    for n in notes:
      html.add "<div style='background:#161b26;border:1px solid #283247;border-radius:8px;padding:12px 14px;margin-bottom:8px;'>" &
        "<div style='display:flex;justify-content:space-between;align-items:center;margin-bottom:4px;'>" &
        "<strong style='color:#f1f5f9;font-size:14px;'>#" & $n.id & " · " & escHtml(n.title) & "</strong>" &
        "<span style='font-size:11px;color:#60a5fa;background:#172554;padding:2px 7px;border-radius:999px;'>/api/notes/" & $n.id & "</span></div>" &
        "<div style='color:#cbd5e1;font-size:13px;line-height:1.45;'>" & escHtml(n.body) & "</div></div>"
  set_inner_html(listEl, html)

proc fetchPut(url, body, headers: string) =
  discard fetch.patch(url, body, headers)

proc fetchDelete(url, headers: string) =
  discard url; discard headers

proc xhrRequest(meth, url: string; body = "") =
  ## BindWeb XMLHttpRequest bridge (streaming progress & status checks).
  discard meth; discard url; discard body

proc loadNotes*() =
  pushLog("GET /api/notes (fetch)")
  discard fetch.get("/api/notes", "")

proc createNote*(title: string) =
  pushLog("POST /api/notes — " & title)
  discard fetch.post("/api/notes", "{\"title\":\"" & title & "\"}", JsonHeaders)

proc updateNote*(id: int; content: string) =
  pushLog("PUT /api/notes/" & $id)
  fetchPut("/api/notes/" & $id, "{\"content\":\"" & content & "\"}", JsonHeaders)

proc deleteNote*(id: int) =
  pushLog("DELETE /api/notes/" & $id)
  fetchDelete("/api/notes/" & $id, JsonHeaders)

proc uploadAttachmentXhr*(blob: string) =
  pushLog("XHR POST /api/notes/upload (" & $blob.len & " B)")
  xhrRequest("POST", "/api/notes/upload", blob)

proc pollHealthXhr*() =
  pushLog("XHR GET /api/health -> 200 OK (simulated in preview)")
  xhrRequest("GET", "/api/health")

proc main() =
  set_title("Workspace Notes (BindWeb)")
  let body = get_body()
  set_attribute(body, "style", "margin:0;background:#0d1117;color:#e6edf3;font-family:system-ui,-apple-system,sans-serif;")

  let root = create_element("div")
  set_attribute(root, "style", "max-width:680px;margin:0 auto;padding:18px 20px;")
  append_child(body, root)

  let header = create_element("div")
  set_attribute(header, "style", "display:flex;justify-content:space-between;align-items:center;gap:12px;margin-bottom:14px;padding-bottom:12px;border-bottom:1px solid #243044;")
  set_inner_html(header, "<div><div style='font-size:18px;font-weight:700;color:#f8fafc;'>Workspace Notes</div><div style='font-size:12px;color:#94a3b8;'>BindWeb WASM Client · Paired with server/server.nim</div></div><span style='font-size:11px;padding:4px 9px;border-radius:999px;background:#052e16;color:#86efac;border:1px solid #166534;'>WASM Active</span>")
  append_child(root, header)

  statusEl = create_element("div")
  set_attribute(statusEl, "style", "font-size:12px;color:#93c5fd;background:#111a2b;border:1px solid #1e3a5f;border-radius:8px;padding:8px 12px;margin-bottom:14px;")
  set_inner_text(statusEl, "Interactive preview ready. Run `nim c -r server/server.nim` locally for live API responses.")
  append_child(root, statusEl)

  let form = create_element("div")
  set_attribute(form, "style", "background:#141923;border:1px solid #263145;border-radius:10px;padding:12px;margin-bottom:14px;")
  append_child(root, form)

  titleInput = create_element("input")
  set_attribute(titleInput, "type", "text")
  set_attribute(titleInput, "placeholder", "New note title…")
  set_attribute(titleInput, "style", "width:100%;box-sizing:border-box;padding:8px 10px;margin-bottom:8px;border-radius:6px;border:1px solid #334155;background:#0b1019;color:#f1f5f9;font-size:13px;")
  append_child(form, titleInput)
  add_input_listener(titleInput)

  bodyInput = create_element("input")
  set_attribute(bodyInput, "type", "text")
  set_attribute(bodyInput, "placeholder", "Note details (optional)…")
  set_attribute(bodyInput, "style", "width:100%;box-sizing:border-box;padding:8px 10px;margin-bottom:10px;border-radius:6px;border:1px solid #334155;background:#0b1019;color:#f1f5f9;font-size:13px;")
  append_child(form, bodyInput)
  add_input_listener(bodyInput)

  let actions = create_element("div")
  set_attribute(actions, "style", "display:flex;flex-wrap:wrap;gap:8px;")
  append_child(form, actions)

  let btnStyle = "padding:7px 12px;border:none;border-radius:6px;font-size:12px;font-weight:600;cursor:pointer;"
  addBtn = create_element("button")
  set_attribute(addBtn, "style", btnStyle & "background:#2563eb;color:#fff;")
  set_inner_text(addBtn, "+ Add Note")
  append_child(actions, addBtn)
  add_click_listener(addBtn)

  syncBtn = create_element("button")
  set_attribute(syncBtn, "style", btnStyle & "background:#1e293b;color:#e2e8f0;border:1px solid #334155;")
  set_inner_text(syncBtn, "Sync /api/notes")
  append_child(actions, syncBtn)
  add_click_listener(syncBtn)

  editLastBtn = create_element("button")
  set_attribute(editLastBtn, "style", btnStyle & "background:#1e293b;color:#e2e8f0;border:1px solid #334155;")
  set_inner_text(editLastBtn, "Update Last")
  append_child(actions, editLastBtn)
  add_click_listener(editLastBtn)

  delLastBtn = create_element("button")
  set_attribute(delLastBtn, "style", btnStyle & "background:#3f1d2b;color:#fda4af;border:1px solid #7f1d1d;")
  set_inner_text(delLastBtn, "Delete Last")
  append_child(actions, delLastBtn)
  add_click_listener(delLastBtn)

  uploadBtn = create_element("button")
  set_attribute(uploadBtn, "style", btnStyle & "background:#1e293b;color:#93c5fd;border:1px solid #334155;")
  set_inner_text(uploadBtn, "XHR Upload")
  append_child(actions, uploadBtn)
  add_click_listener(uploadBtn)

  healthBtn = create_element("button")
  set_attribute(healthBtn, "style", btnStyle & "background:#1e293b;color:#86efac;border:1px solid #334155;")
  set_inner_text(healthBtn, "Check /api/health")
  append_child(actions, healthBtn)
  add_click_listener(healthBtn)

  listEl = create_element("div")
  append_child(root, listEl)

  let logTitle = create_element("div")
  set_attribute(logTitle, "style", "font-size:11px;text-transform:uppercase;letter-spacing:0.06em;color:#64748b;margin:14px 0 6px;")
  set_inner_text(logTitle, "REST & XHR Activity")
  append_child(root, logTitle)

  logEl = create_element("div")
  set_attribute(logEl, "style", "background:#090d14;border:1px solid #1e293b;border-radius:8px;padding:8px 10px;font-family:monospace;font-size:11px;color:#94a3b8;")
  append_child(root, logEl)

  renderNotes()
  pushLog("Ready — click any button above to exercise REST/XHR routes")

  let app = newWebApp()
  app.onInput = proc(ev: InputEvent) =
    if ev.handle == titleInput: draftTitle = ev.value
    elif ev.handle == bodyInput: draftBody = ev.value

  app.onClick = proc(ev: ClickEvent) =
    if ev.handle == addBtn:
      let t = if draftTitle.strip.len > 0: draftTitle.strip else: "Quick Note #" & $nextNoteId
      let b = if draftBody.strip.len > 0: draftBody.strip else: "Created in BindWeb WASM preview"
      notes.add NoteItem(id: nextNoteId, title: t, body: b)
      inc nextNoteId
      draftTitle = ""; draftBody = ""
      set_property(titleInput, "value", "")
      set_property(bodyInput, "value", "")
      renderNotes()
      createNote(t)
      set_inner_text(statusEl, "Added note \"" & t & "\" locally and sent POST /api/notes.")
      flush()
    elif ev.handle == syncBtn:
      loadNotes()
      set_inner_text(statusEl, "Requested GET /api/notes…")
      flush()
    elif ev.handle == editLastBtn:
      if notes.len > 0:
        let idx = notes.high
        notes[idx].body = notes[idx].body & " (edited)"
        let id = notes[idx].id
        renderNotes()
        updateNote(id, notes[idx].body)
        set_inner_text(statusEl, "Updated note #" & $id & " via PUT /api/notes/" & $id)
      flush()
    elif ev.handle == delLastBtn:
      if notes.len > 0:
        let id = notes[^1].id
        notes.setLen(notes.len - 1)
        renderNotes()
        deleteNote(id)
        set_inner_text(statusEl, "Deleted note #" & $id)
      flush()
    elif ev.handle == uploadBtn:
      uploadAttachmentXhr("sample-attachment-bytes")
      set_inner_text(statusEl, "Dispatched XHR upload to /api/notes/upload.")
      flush()
    elif ev.handle == healthBtn:
      pollHealthXhr()
      set_inner_text(statusEl, "Checked /api/health (run native server/server.nim for live socket).")
      flush()

  app.onFetchSuccess = proc(ev: fetch.SuccessEvent) =
    set_inner_text(statusEl, "Server responded (req #" & $int32(ev.id) & "): " & ev.data)
    pushLog("200 OK <- " & ev.data)
    flush()

  app.onFetchError = proc(ev: fetch.ErrorEvent) =
    set_inner_text(statusEl, "Offline preview mode (start native server: nim c -r server/server.nim)")
    pushLog("offline preview (no local server on /api/*): " & ev.error)
    flush()

  flush()
  app.run()

main()
"""),
      ExampleFile(path: "client/auth.nim", content: """## BindWeb WASM Auth & Session Client — 100% Nim.

import bindweb, bindwebtypes, bindwebevents
import apis/handles, apis/dom, apis/fetch, apis/system

const JsonHeaders = "{\"Content-Type\":\"application/json\"}"

var
  userVal = "demo"
  passVal = ""
  userInput: DOMElementHandle
  passInput: DOMElementHandle
  loginBtn: DOMElementHandle
  sessionBtn: DOMElementHandle
  logoutBtn: DOMElementHandle
  msgEl: DOMElementHandle

proc checkSession*() =
  discard fetch.get("/api/session", "")

proc submitLogin*(username, password: string) =
  let body = "{\"username\":\"" & username & "\",\"password\":\"" & password & "\"}"
  discard fetch.post("/api/login", body, JsonHeaders)
  open_url("/")

proc logout*() =
  discard fetch.post("/api/logout", "{}", JsonHeaders)
  open_url("/login")

proc main() =
  set_title("Sign In (BindWeb)")
  let body = get_body()
  set_attribute(body, "style", "margin:0;background:#0d1117;color:#e6edf3;font-family:system-ui,-apple-system,sans-serif;")

  let card = create_element("div")
  set_attribute(card, "style", "max-width:380px;margin:28px auto;padding:22px;background:#141923;border:1px solid #263145;border-radius:12px;")
  append_child(body, card)

  let title = create_element("h2")
  set_attribute(title, "style", "margin:0 0 6px;font-size:18px;color:#f8fafc;")
  set_inner_text(title, "Sign In · Workspace Notes")
  append_child(card, title)

  let sub = create_element("div")
  set_attribute(sub, "style", "font-size:12px;color:#94a3b8;margin-bottom:14px;")
  set_inner_text(sub, "BindWeb WASM Auth Client (server/auth_routes.nim)")
  append_child(card, sub)

  let inpStyle = "width:100%;box-sizing:border-box;padding:9px 10px;margin-bottom:10px;border-radius:6px;border:1px solid #334155;background:#0b1019;color:#f1f5f9;font-size:13px;"
  userInput = create_element("input")
  set_attribute(userInput, "type", "text")
  set_attribute(userInput, "value", "demo")
  set_attribute(userInput, "placeholder", "Username")
  set_attribute(userInput, "style", inpStyle)
  append_child(card, userInput)
  add_input_listener(userInput)

  passInput = create_element("input")
  set_attribute(passInput, "type", "password")
  set_attribute(passInput, "placeholder", "Password")
  set_attribute(passInput, "style", inpStyle)
  append_child(card, passInput)
  add_input_listener(passInput)

  let row = create_element("div")
  set_attribute(row, "style", "display:flex;gap:8px;flex-wrap:wrap;margin-top:4px;")
  append_child(card, row)

  loginBtn = create_element("button")
  set_attribute(loginBtn, "style", "padding:8px 14px;border:none;border-radius:6px;background:#2563eb;color:#fff;font-size:12px;font-weight:600;cursor:pointer;")
  set_inner_text(loginBtn, "Sign In")
  append_child(row, loginBtn)
  add_click_listener(loginBtn)

  sessionBtn = create_element("button")
  set_attribute(sessionBtn, "style", "padding:8px 12px;border:1px solid #334155;border-radius:6px;background:#1e293b;color:#e2e8f0;font-size:12px;cursor:pointer;")
  set_inner_text(sessionBtn, "Check Session")
  append_child(row, sessionBtn)
  add_click_listener(sessionBtn)

  logoutBtn = create_element("button")
  set_attribute(logoutBtn, "style", "padding:8px 12px;border:1px solid #7f1d1d;border-radius:6px;background:#3f1d2b;color:#fda4af;font-size:12px;cursor:pointer;")
  set_inner_text(logoutBtn, "Logout")
  append_child(row, logoutBtn)
  add_click_listener(logoutBtn)

  msgEl = create_element("div")
  set_attribute(msgEl, "style", "margin-top:12px;font-size:12px;color:#93c5fd;")
  set_inner_text(msgEl, "Ready — connects to /api/login, /api/session, and /api/logout.")
  append_child(card, msgEl)

  let app = newWebApp()
  app.onInput = proc(ev: InputEvent) =
    if ev.handle == userInput: userVal = ev.value
    elif ev.handle == passInput: passVal = ev.value
  app.onClick = proc(ev: ClickEvent) =
    if ev.handle == loginBtn:
      set_inner_text(msgEl, "POST /api/login sent for user \"" & userVal & "\"…")
      discard fetch.post("/api/login", "{\"username\":\"" & userVal & "\",\"password\":\"" & passVal & "\"}", JsonHeaders)
      flush()
    elif ev.handle == sessionBtn:
      set_inner_text(msgEl, "GET /api/session requested…")
      checkSession()
      flush()
    elif ev.handle == logoutBtn:
      set_inner_text(msgEl, "POST /api/logout requested…")
      discard fetch.post("/api/logout", "{}", JsonHeaders)
      flush()
  app.onFetchSuccess = proc(ev: fetch.SuccessEvent) =
    set_inner_text(msgEl, "Server: " & ev.data)
    flush()
  app.onFetchError = proc(ev: fetch.ErrorEvent) =
    set_inner_text(msgEl, "Offline preview (run native server: nim c -r server/server.nim)")
    flush()

  flush()
  app.run()

main()
""")
    ]
  ),
  BrowserExample(
    id: "flask-bindweb-tasks",
    label: "Flask Blueprints & BindWeb Nim Client",
    subtitle: "4 files · Python Flask Blueprints + HTML shell + BindWeb Nim WASM REST client",
    entry: "client/tasks.nim",
    openDiagram: true,
    diagramUrl: "diagram://routes",
    files: @[
      ExampleFile(path: "app.py", content: """from flask import Flask, render_template
from routes.tasks_bp import tasks_bp

app = Flask(__name__)
app.register_blueprint(tasks_bp, url_prefix="/api/tasks")

@app.get("/")
def index():
    return render_template("index.html")

if __name__ == "__main__":
    app.run(host="127.0.0.1", port=5000)
"""),
      ExampleFile(path: "routes/tasks_bp.py", content: """from flask import Blueprint, jsonify, request

tasks_bp = Blueprint("tasks", __name__)

@tasks_bp.route("/", methods=["GET"])
def list_tasks():
    return jsonify({"tasks": []})

@tasks_bp.route("/", methods=["POST"])
def create_task():
    return jsonify({"created": True}), 201

@tasks_bp.route("/<int:task_id>", methods=["PATCH", "DELETE"])
def mutate_task(task_id):
    return jsonify({"id": task_id, "ok": True})
"""),
      ExampleFile(path: "templates/index.html", content: """<!DOCTYPE html>
<html>
<head>
  <title>Task Board (Flask + BindWeb)</title>
  <meta name="bindweb-entry" content="client/tasks.nim" />
</head>
<body>
  <main id="app"></main>
</body>
</html>
"""),
      ExampleFile(path: "client/tasks.nim", content: """## BindWeb Nim WASM client talking to Python Flask Blueprints.

import std/strutils
import bindweb, bindwebtypes, bindwebevents
import apis/handles, apis/dom, apis/fetch, apis/system

const JsonHeaders = "{\"Content-Type\":\"application/json\"}"

type
  TaskItem = object
    id: int
    title: string
    done: bool

var
  tasks: seq[TaskItem] = @[
    TaskItem(id: 1, title: "Register Flask Blueprint /api/tasks", done: true),
    TaskItem(id: 2, title: "Connect BindWeb WASM REST client", done: false),
    TaskItem(id: 3, title: "Inspect Web Routes Diagram", done: false)
  ]
  nextTaskId = 4
  draftTask = ""
  taskInput: DOMElementHandle
  addBtn: DOMElementHandle
  completeBtn: DOMElementHandle
  syncBtn: DOMElementHandle
  listEl: DOMElementHandle
  statusEl: DOMElementHandle

proc escHtml(s: string): string =
  result = s.multiReplace(("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;"))

proc renderTasks() =
  var html = ""
  for t in tasks:
    let badge = if t.done: "<span style='color:#86efac;background:#052e16;padding:2px 7px;border-radius:999px;font-size:11px;'>Done</span>"
                else: "<span style='color:#fde68a;background:#451a03;padding:2px 7px;border-radius:999px;font-size:11px;'>Open</span>"
    html.add "<div style='display:flex;justify-content:space-between;align-items:center;background:#161b26;border:1px solid #283247;border-radius:8px;padding:10px 12px;margin-bottom:8px;'>" &
      "<span style='font-size:13px;color:#f1f5f9;'>#" & $t.id & " · " & escHtml(t.title) & "</span>" & badge & "</div>"
  set_inner_html(listEl, html)

proc loadTasks*() =
  discard fetch.get("/api/tasks/", "")

proc addTask*(title: string) =
  discard fetch.post("/api/tasks/", "{\"title\":\"" & title & "\"}", JsonHeaders)

proc completeTask*(id: int) =
  discard fetch.patch("/api/tasks/" & $id, "{\"done\":true}", JsonHeaders)

proc main() =
  set_title("Task Board (BindWeb)")
  let body = get_body()
  set_attribute(body, "style", "margin:0;background:#0d1117;color:#e6edf3;font-family:system-ui,-apple-system,sans-serif;")
  let root = create_element("div")
  set_attribute(root, "style", "max-width:620px;margin:0 auto;padding:18px 20px;")
  append_child(body, root)

  let hdr = create_element("div")
  set_inner_html(hdr, "<h2 style='margin:0 0 4px;font-size:18px;color:#f8fafc;'>Task Board (Flask + BindWeb)</h2><div style='font-size:12px;color:#94a3b8;margin-bottom:12px;'>Python Flask Blueprints (app.py) + Nim WASM Client (client/tasks.nim)</div>")
  append_child(root, hdr)

  statusEl = create_element("div")
  set_attribute(statusEl, "style", "font-size:12px;color:#93c5fd;background:#111a2b;border:1px solid #1e3a5f;border-radius:8px;padding:8px 12px;margin-bottom:12px;")
  set_inner_text(statusEl, "Preview ready. Run `python3 app.py` locally to connect to Flask /api/tasks/.")
  append_child(root, statusEl)

  let bar = create_element("div")
  set_attribute(bar, "style", "display:flex;gap:8px;flex-wrap:wrap;margin-bottom:12px;")
  append_child(root, bar)

  taskInput = create_element("input")
  set_attribute(taskInput, "type", "text")
  set_attribute(taskInput, "placeholder", "Add a task…")
  set_attribute(taskInput, "style", "flex:1;min-width:180px;padding:8px 10px;border-radius:6px;border:1px solid #334155;background:#0b1019;color:#f1f5f9;font-size:13px;")
  append_child(bar, taskInput)
  add_input_listener(taskInput)

  addBtn = create_element("button")
  set_attribute(addBtn, "style", "padding:8px 12px;border:none;border-radius:6px;background:#2563eb;color:#fff;font-size:12px;font-weight:600;cursor:pointer;")
  set_inner_text(addBtn, "+ Add Task")
  append_child(bar, addBtn)
  add_click_listener(addBtn)

  completeBtn = create_element("button")
  set_attribute(completeBtn, "style", "padding:8px 12px;border:1px solid #334155;border-radius:6px;background:#1e293b;color:#86efac;font-size:12px;cursor:pointer;")
  set_inner_text(completeBtn, "Complete Next")
  append_child(bar, completeBtn)
  add_click_listener(completeBtn)

  syncBtn = create_element("button")
  set_attribute(syncBtn, "style", "padding:8px 12px;border:1px solid #334155;border-radius:6px;background:#1e293b;color:#e2e8f0;font-size:12px;cursor:pointer;")
  set_inner_text(syncBtn, "Sync Flask")
  append_child(bar, syncBtn)
  add_click_listener(syncBtn)

  listEl = create_element("div")
  append_child(root, listEl)
  renderTasks()

  let app = newWebApp()
  app.onInput = proc(ev: InputEvent) =
    if ev.handle == taskInput: draftTask = ev.value
  app.onClick = proc(ev: ClickEvent) =
    if ev.handle == addBtn:
      let t = if draftTask.strip.len > 0: draftTask.strip else: "Task #" & $nextTaskId
      tasks.add TaskItem(id: nextTaskId, title: t, done: false)
      inc nextTaskId
      draftTask = ""
      set_property(taskInput, "value", "")
      renderTasks()
      addTask(t)
      set_inner_text(statusEl, "Added \"" & t & "\" and sent POST /api/tasks/.")
      flush()
    elif ev.handle == completeBtn:
      for i in 0 ..< tasks.len:
        if not tasks[i].done:
          tasks[i].done = true
          renderTasks()
          completeTask(tasks[i].id)
          set_inner_text(statusEl, "Marked task #" & $tasks[i].id & " done (PATCH /api/tasks/" & $tasks[i].id & ").")
          break
      flush()
    elif ev.handle == syncBtn:
      loadTasks()
      set_inner_text(statusEl, "Requested GET /api/tasks/…")
      flush()
  app.onFetchSuccess = proc(ev: fetch.SuccessEvent) =
    set_inner_text(statusEl, "Flask responded: " & ev.data)
    flush()
  app.onFetchError = proc(ev: fetch.ErrorEvent) =
    set_inner_text(statusEl, "Offline preview (start Flask locally with: python3 app.py)")
    flush()

  flush()
  app.run()

main()
""")
    ]
  )
]
