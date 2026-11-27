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
    entry: "server/server.nim",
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

import bindweb
import apis/fetch
import apis/system

const JsonHeaders = "{\"Content-Type\":\"application/json\"}"

proc fetchPut(url, body, headers: string) =
  discard fetch.patch(url, body, headers)

proc fetchDelete(url, headers: string) =
  discard url; discard headers

proc xhrRequest(meth, url: string; body = "") =
  ## BindWeb XMLHttpRequest bridge (streaming progress & status checks).
  discard meth; discard url; discard body

proc loadNotes*() =
  discard fetch.get("/api/notes", "")

proc createNote*(title: string) =
  discard fetch.post("/api/notes", "{\"title\":\"" & title & "\"}", JsonHeaders)

proc updateNote*(id: int; content: string) =
  fetchPut("/api/notes/" & $id, "{\"content\":\"" & content & "\"}", JsonHeaders)

proc deleteNote*(id: int) =
  fetchDelete("/api/notes/" & $id, JsonHeaders)

proc uploadAttachmentXhr*(blob: string) =
  xhrRequest("POST", "/api/notes/upload", blob)

proc pollHealthXhr*() =
  xhrRequest("GET", "/api/health")

proc main() =
  set_title("Workspace Notes (BindWeb)")
  loadNotes()
  pollHealthXhr()
"""),
      ExampleFile(path: "client/auth.nim", content: """## BindWeb WASM Auth & Session Client — 100% Nim.

import bindweb
import apis/fetch
import apis/system

const JsonHeaders = "{\"Content-Type\":\"application/json\"}"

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
  checkSession()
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

import bindweb
import apis/fetch
import apis/system

const JsonHeaders = "{\"Content-Type\":\"application/json\"}"

proc loadTasks*() =
  discard fetch.get("/api/tasks/", "")

proc addTask*(title: string) =
  discard fetch.post("/api/tasks/", "{\"title\":\"" & title & "\"}", JsonHeaders)

proc completeTask*(id: int) =
  discard fetch.patch("/api/tasks/" & $id, "{\"done\":true}", JsonHeaders)

proc main() =
  set_title("Task Board (BindWeb)")
  loadTasks()
""")
    ]
  )
]
