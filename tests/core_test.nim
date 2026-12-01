## Native checks of the IDE's core (no browser): text buffer, lexers, symbols,
## orthogonal edge router, and Web Routes analyzer.
##   nim c -r --hints:off --path:nim tests/core_test.nim
import std/[strutils, tables]
import ../nim/ide/[textbuf, lexer, symbols, state, edit, fuzzy, arch_router, arch_web, content_model, media_model]

var failed = 0
template check(name: string, cond: bool) =
  if cond: echo "PASS ", name
  else:
    echo "FAIL ", name
    inc failed

block buffer:
  let b = newBuffer("hello\nworld")
  b.beginStep("type", @[(pos(0,5), pos(0,5))], 0)
  let e = b.insert(pos(0, 5), ", there\nbig")
  b.endStep(@[(e, e)])
  check "insert multi-line", b.text == "hello, there\nbig\nworld" and e == pos(1, 3)
  discard b.undo()
  check "undo", b.text == "hello\nworld"
  discard b.redo()
  check "redo", b.text == "hello, there\nbig\nworld"
  discard b.replace(pos(0, 3), pos(2, 2), "")
  check "delete across lines", b.text == "helrld"
  check "cells wide", cells("a日b", 4) == 3 and colAtCell("a日b", 3) == 4

block lex:
  var toks: seq[Token]
  let st = lexLine(langNim, "proc foo*(x: int): string = \"a\\n\" # TODO x", 0, toks)
  var kinds: seq[TokKind]
  for t in toks: kinds.add t.kind
  check "nim keyword+function", kinds[0] == tkKeyword and kinds[1] == tkFunction
  check "nim todo", tkTodo in kinds and tkEscape in kinds and st == 0
  check "nim triple string state", lexLine(langNim, "let s = \"\"\"abc", 0, toks) == 1000
  check "nim block comment", lexLine(langNim, "#[ a #[ b ]# ", 0, toks) == 1
  check "c block comment", lexLine(langC, "int x; /* hi", 0, toks) == 1
  check "normalize", normalizeNim("foo_Bar") == normalizeNim("fooBar") and normalizeNim("Foo") != normalizeNim("foo")

block syms:
  let src = """
import std/[strutils, os], apis/dom
type
  Shape* = object
    width*, height: float
  Color = enum
    red, green
proc area*(s: Shape): float =
  ## The area.
  let w = s.width
  result = w * s.height
const Limit = 10
var counter: int
""".split('\n')
  let fs = scanSymbols(langNim, src)
  var names: seq[string]
  for s in fs.syms: names.add s.name & ":" & kindLabel(s.kind)
  check "imports", fs.imports == @["std/strutils", "std/os", "apis/dom"]
  check "object+fields", "Shape:object" in names and "width:field" in names and "height:field" in names
  check "enum members", "red:enum value" in names and "green:enum value" in names
  check "proc+doc", "area:proc" in names and fs.syms[names.find("area:proc")].doc == "The area."
  check "param+local", "s:parameter" in names and "w:let" in names
  check "const/var", "Limit:const" in names and "counter:var" in names
  let c = scanSymbols(langC, """
#define MAX 3
// adds
static int add(int a, int b) {
  return a + b;
}
typedef struct { int x; } Point;
""".split('\n'))
  var cn: seq[string]
  for s in c.syms: cn.add s.name & ":" & kindLabel(s.kind)
  check "c syms", "MAX:macro" in cn and "add:function" in cn and "Point:typedef" in cn

block editing:
  let d = newDoc("a.nim", "proc f() =\n  echo 1\n")
  d.carets = @[Caret(anchor: pos(1, 8), head: pos(1, 8), goal: -1)]
  d.typeText("(", 0)
  check "pair paren", d.buf.lines[1] == "  echo 1()" and d.primary.head == pos(1, 9)
  d.typeText(")", 0)
  check "step over closer", d.buf.lines[1] == "  echo 1()" and d.primary.head == pos(1, 10)
  d.carets = @[Caret(anchor: pos(0, 10), head: pos(0, 10), goal: -1)]
  d.enter(1)
  check "enter indents after =", d.buf.lines[1] == "  " and d.primary.head == pos(1, 2)
  discard d.buf.undo()
  check "undo enter", d.buf.lines[0] == "proc f() =" and d.buf.lines.len == 3
  let m = newDoc("m.nim", "aa\nbb\ncc")
  m.carets = @[Caret(anchor: pos(0,2), head: pos(0,2), goal: -1), Caret(anchor: pos(1,2), head: pos(1,2), goal: -1),
               Caret(anchor: pos(2,2), head: pos(2,2), goal: -1)]
  m.typeText("x", 0)
  check "multi-caret type", m.buf.text == "aax\nbbx\nccx" and m.carets.len == 3 and m.carets[0].head == pos(0, 3)
  m.backspace(false, 10)
  check "multi-caret backspace", m.buf.text == "aa\nbb\ncc"
  m.insertPlain("1\n2\n3", 20)
  check "paste one line per caret", m.buf.text == "aa1\nbb2\ncc3"
  let l = newDoc("l.nim", "one\ntwo\nthree")
  l.carets = @[Caret(anchor: pos(0,1), head: pos(0,1), goal: -1)]
  l.duplicate(0)
  check "duplicate line", l.buf.text == "one\none\ntwo\nthree" and l.primary.head.line == 1
  l.deleteLines(10)
  check "delete line", l.buf.text == "one\ntwo\nthree"
  l.carets = @[Caret(anchor: pos(1,0), head: pos(1,0), goal: -1)]
  l.moveLines(true, 20)
  check "move line up", l.buf.text == "two\none\nthree" and l.primary.head.line == 0
  l.toggleLineComment(30)
  check "comment line", l.buf.lines[0] == "# two" and l.primary.head.line == 1
  l.carets = @[Caret(anchor: pos(0,3), head: pos(0,3), goal: -1)]
  l.toggleLineComment(40)
  check "uncomment line", l.buf.lines[0] == "two"
  let w = newDoc("w.nim", "foo(bar, baz)")
  w.carets = @[Caret(anchor: pos(0,5), head: pos(0,5), goal: -1)]
  w.extendSelection()
  check "extend: word", w.buf.textRange(w.primary.selFrom, w.primary.selTo) == "bar"
  w.extendSelection()
  check "extend: inside parens", w.buf.textRange(w.primary.selFrom, w.primary.selTo) == "bar, baz"
  w.shrinkSelection()
  check "shrink", w.buf.textRange(w.primary.selFrom, w.primary.selTo) == "bar"
  let o = newDoc("o.nim", "x = a + a + a")
  o.carets = @[Caret(anchor: pos(0,4), head: pos(0,4), goal: -1)]
  discard o.addNextOccurrence()
  discard o.addNextOccurrence()
  discard o.addNextOccurrence()
  check "alt+j occurrences", o.carets.len == 3
  let f = newDoc("f.nim", "proc a() =\n  x\n  y\nz")
  check "fold region", f.foldEnd(0) == 2 and f.toggleFold(0) and f.visibleLines() == @[0, 3]
  let c = newDoc("c.c", "int f() {\n  return 1;\n}")
  check "c fold", c.foldEnd(0) == 2
  check "match bracket", c.matchBracket(pos(0, 8)) == (true, pos(2, 0))

block markers:
  let b = newBuffer("for i in items:")
  let s0 = b.addMarker(pos(0, 4))
  let e0 = b.addMarker(pos(0, 5), right = true)
  let f0 = b.addMarker(pos(0, 9))
  discard b.replace(pos(0, 4), pos(0, 5), "idx")
  check "markers follow a replaced placeholder", b.markerPos(s0) == pos(0, 4) and b.markerPos(e0) == pos(0, 7) and b.markerPos(f0) == pos(0, 11)
  let m = b.addMarker(pos(0, 0))
  discard b.insert(pos(0, 0), "  \n")
  check "markers move down with inserted lines", b.markerPos(m) == pos(0, 0) and b.markerPos(e0) == pos(1, 7)

block matching:
  check "camel humps", fuzzyMatch("cTW", "compileToWasm", strict = true).ok and fuzzyMatch("ctw", "compileToWasm", strict = true).ok
  check "strict rejects scattered letters", not fuzzyMatch("gre", "globalRaiseHook", strict = true).ok
  check "prefix", fuzzyMatch("gre", "greet", strict = true).ok
  check "loose path match", pathMatch("ws/ma", "workspace/main.nim").ok and pathMatch("main", "src/main.nim").ok

block arch_router_tests:
  let nodes3 = @[
    RouterRect(id: "A", x: 40, y: 120, w: 220, h: 140),
    RouterRect(id: "B", x: 400, y: 120, w: 220, h: 140),
    RouterRect(id: "C", x: 760, y: 120, w: 220, h: 140),
  ]
  let edges3 = @[
    RouterEdgeIn(id: "eAB", srcId: "A", dstId: "B", srcSide: "east", dstSide: "west", label: "renderer"),
    RouterEdgeIn(id: "eBC", srcId: "B", dstId: "C", srcSide: "east", dstSide: "west", label: "scene"),
    RouterEdgeIn(id: "eAC", srcId: "A", dstId: "C", srcSide: "east", dstSide: "west", label: "scene"),
  ]
  let out3 = routeOrthogonalEdges(nodes3, edges3)
  var hits3 = 0
  for o in out3: hits3 += countInteriorNodeIntersections(o.points, nodes3)
  check "router: skip-rank edge avoids intermediate card interior", hits3 == 0
  check "router: distinct source ports on multi-out card", abs(out3[0].srcFrac - out3[2].srcFrac) > 0.05
  check "router: distinct target ports on multi-in card", abs(out3[1].dstFrac - out3[2].dstFrac) > 0.05

block web_routes_tests:
  let sources = @[
    WebSourceFile(path: "server/server.nim", text: """
import std/[asynchttpserver, asyncdispatch, strutils]
import routes_auth, routes_notes
proc handle*(req: Request) {.async.} =
  let path = req.url.path
  if path == "/" or path == "/index.html":
    await req.respond(Http200, "index.html"); return
  if path == "/login":
    await req.respond(Http200, "login.html"); return
  if await handleAuth(req, path): return
  if await handleNotes(req, path): return
  if path == "/api/health" and req.reqMethod == HttpGet:
    await req.respond(Http200, "{}"); return
"""),
    WebSourceFile(path: "server/routes_auth.nim", text: """
import std/[asynchttpserver, asyncdispatch]
proc handleAuth*(req: Request, path: string): Future[bool] {.async.} =
  case path
  of "/api/login":
    if req.reqMethod == HttpPost:
      await req.respond(Http200, "{}"); return true
  of "/api/logout":
    if req.reqMethod == HttpPost:
      await req.respond(Http200, "{}"); return true
  of "/api/session":
    if req.reqMethod == HttpGet:
      await req.respond(Http200, "{}"); return true
  else: discard
  return false
"""),
    WebSourceFile(path: "server/routes_notes.nim", text: """
import std/[asynchttpserver, asyncdispatch, strutils]
proc handleNotes*(req: Request, path: string): Future[bool] {.async.} =
  let user = requireAuth(req)
  if path == "/api/notes":
    if req.reqMethod == HttpGet:
      await req.respond(Http200, "[]"); return true
    elif req.reqMethod == HttpPost:
      await req.respond(Http201, "{}"); return true
  if path == "/api/notes/upload" and req.reqMethod == HttpPost:
    await req.respond(Http200, "{}"); return true
  if path.startsWith("/api/notes/"):
    if req.reqMethod == HttpPut:
      await req.respond(Http200, "{}"); return true
    elif req.reqMethod == HttpDelete:
      await req.respond(Http200, "{}"); return true
  return false
"""),
    WebSourceFile(path: "web/index.html", text: """
<!doctype html><html><head><title>App</title><meta name="bindweb-entry" content="client/app.nim" /></head>
<body><a href="/login">Login</a></body></html>
"""),
    WebSourceFile(path: "web/login.html", text: """
<!doctype html><html><head><title>Login</title></head>
<body><form method="POST" action="/api/login"><button>Go</button></form><script data-nim="client/auth.nim"></script></body></html>
"""),
    WebSourceFile(path: "client/app.nim", text: """
import bindweb, apis/fetch, apis/system
proc load() = discard fetch.get("/api/notes", "")
proc add(t: string) = discard fetch.post("/api/notes", t, "")
proc save(id: int) = fetchPut("/api/notes/" & $id, "{}", "")
proc del(id: int) = fetchDelete("/api/notes/" & $id, "")
proc upload(b: string) = xhrRequest("POST", "/api/notes/upload", b)
proc health() = xhrRequest("GET", "/api/health")
"""),
    WebSourceFile(path: "client/auth.nim", text: """
import bindweb, apis/fetch, apis/system
proc checkSession*() = discard fetch.get("/api/session", "")
proc login*() =
  discard fetch.post("/api/login", "{}", "")
  open_url("/")
proc logout*() =
  discard fetch.post("/api/logout", "{}", "")
  open_url("/login")
"""),
    WebSourceFile(path: "tests/e2e.mjs", text: "fetch('/api/notes');"),
    WebSourceFile(path: "web/legacy.js", text: "fetch('/api/notes', { method: 'POST' });")
  ]
  let wg = analyzeWebRouting(sources)
  check "web: discovers all Nim server routes", wg.routes.len >= 9
  check "web: discovers HTML pages linked to BindWeb Nim clients (zero JS)",
    wg.pages.len == 2 and wg.pages[0].scripts == @["client/app.nim"] and wg.pages[1].scripts == @["client/auth.nim"] and
    wg.clients.len == 2 and wg.clients[0].kind == "nim" and wg.clients[1].kind == "nim"
  check "web: detects BindWeb Nim REST fetch, XHR, form, and nav calls",
    wg.fetchCount >= 7 and wg.xhrCount == 2 and wg.formCount == 1 and wg.navCount >= 3
  var matchedAll = true
  for c in wg.calls:
    if c.matchedRouteIdx < 0: matchedAll = false
  check "web: every BindWeb Nim call matches a Nim route", matchedAll
  var notesIdRoute: WebRoute
  for r in wg.routes:
    if r.path == "/api/notes/:id": notesIdRoute = r
  check "web: /api/notes/:id keeps PUT/DELETE and marks auth",
    notesIdRoute.auth and "PUT" in notesIdRoute.methods and "DELETE" in notesIdRoute.methods and "GET" notin notesIdRoute.methods

  let flaskSrc = @[
    WebSourceFile(path: "app.py", text: """
from flask import Flask, Blueprint, render_template
app = Flask(__name__)
notes_bp = Blueprint('notes', __name__, url_prefix='/api/notes')
@app.route('/', methods=['GET'])
def index():
    return render_template('index.html')
@notes_bp.get('/')
def list_notes():
    return []
@notes_bp.post('/<int:note_id>')
def update_note(note_id):
    return {}
""")
  ]
  let fg = analyzeWebRouting(flaskSrc)
  check "web: Flask Blueprint routes & url_prefix resolved", fg.routes.len == 3 and fg.groups.len >= 2
  var sawFlaskParam = false
  for r in fg.routes:
    if r.path == "/api/notes/:note_id" and "POST" in r.methods and r.framework == "flask": sawFlaskParam = true
  check "web: Flask <int:note_id> normalized to :note_id", sawFlaskParam

block pagesAndMedia:
  let sources = @[
    WebSourceFile(path: "server.nim", text: """
import asynchttpserver
proc handle(req: Request, path: string) =
  if path == "/" and req.reqMethod == HttpGet: discard
  if path == "/about" and req.reqMethod == HttpGet: discard
  if path == "/posts/hello-world" and req.reqMethod == HttpGet: discard
"""),
    WebSourceFile(path: "pages/about.html", text: """
<!doctype html><html><head><title>About Us</title><meta name="status" content="published"><meta name="slug" content="/about"></head><body><h1>About</h1><p>Welcome to our site.</p></body></html>
"""),
    WebSourceFile(path: "pages/team.html", text: """
<!doctype html><html><head><title>Team</title><meta name="parent" content="/about"><meta name="status" content="draft"></head><body><h1>Team</h1></body></html>
"""),
    WebSourceFile(path: "posts/hello-world.md", text: """
---
title: Hello World
slug: /posts/hello-world
status: published
date: 2026-11-30
categories: News, Updates
tags: nim, wasm
---
# Hello World
First blog post content here.
"""),
    WebSourceFile(path: "README.md", text: "# Project Readme\nShould be skipped.")
  ]
  let wg = analyzeWebRouting(sources)
  let cat = analyzeContent(sources, wg)
  check "content: discovers pages & posts while skipping README.md",
    cat.pageCount == 2 and cat.postCount == 1 and cat.items.len == 3
  check "content: counts statuses and collects categories/tags",
    cat.publishedCount == 2 and cat.draftCount == 1 and "News" in cat.categories and "nim" in cat.tags
  var aboutLinked = false
  var teamDepth = 0
  var postLinked = false
  for it in cat.items:
    if it.path == "pages/about.html": aboutLinked = it.routePath == "/about"
    if it.path == "pages/team.html": teamDepth = it.depth
    if it.path == "posts/hello-world.md": postLinked = it.routePath == "/posts/hello-world" and it.kind == ckPost
  check "content: pairs pages & posts with Web Routes and resolves hierarchy depth",
    aboutLinked and teamDepth == 1 and postLinked
  let newPg = scaffoldNewPage("Contact Us", "", "/about", "draft", "html")
  check "content: scaffolds new HTML page with meta tags & parent folder",
    newPg.path == "pages/about/contact-us.html" and "<title>Contact Us</title>" in newPg.content and
    "content=\"draft\"" in newPg.content and "content=\"about\"" in newPg.content
  let newPost = scaffoldNewPost("Release Notes", "", "Releases", "v2, ide", "published", "2026-11-30", "md")
  check "content: scaffolds new Markdown post with YAML frontmatter",
    newPost.path == "posts/release-notes.md" and "title: \"Release Notes\"" in newPost.content and
    "tags: [v2, ide]" in newPost.content
  let patchedMd = applyQuickEdit(newPost.content, newPost.path, "Release 2.1", "/posts/release-2-1", "draft", "News", "wasm", "")
  check "content: Quick Edit patches Markdown frontmatter",
    "title: \"Release 2.1\"" in patchedMd and "status: draft" in patchedMd and "slug: \"/posts/release-2-1\"" in patchedMd
  let patchedHtml = applyQuickEdit(newPg.content, newPg.path, "Reach Out", "/contact", "published", "", "", "")
  check "content: Quick Edit patches HTML title & meta",
    "<title>Reach Out</title>" in patchedHtml and "content=\"published\"" in patchedHtml
  var postItem = cat.items[0]
  for it in cat.items:
    if it.path == "posts/hello-world.md": postItem = it
  check "content: generates Nim and Flask route snippets",
    "if path == \"/posts/hello-world\"" in routeSnippetFor(postItem, "nim") and
    "@app.get(\"/posts/hello-world\")" in routeSnippetFor(postItem, "flask")

  check "media: classifies image/video/audio/font/pdf",
    classifyMedia("media/hero.png") == mkImage and classifyMedia("media/demo.mp4") == mkVideo and
    classifyMedia("media/bgm.mp3") == mkAudio and classifyMedia("media/inter.woff2") == mkFont and
    classifyMedia("media/brochure.pdf") == mkDoc
  check "media: formats sizes cleanly", formatMediaSize(512) == "512 B" and formatMediaSize(2048) == "2.0 KB"
  var metaMap = initTable[string, MediaMeta]()
  metaMap["media/hero.png"] = MediaMeta(title: "Hero Banner", alt: "App screenshot", caption: "Main view")
  let parsedMeta = parseMediaMetaMap(serializeMediaMetaMap(metaMap))
  check "media: metadata JSON round-trip", parsedMeta["media/hero.png"].alt == "App screenshot" and parsedMeta["media/hero.png"].caption == "Main view"
  let mediaItems = collectMediaItems(@[
    (path: "media/hero.png", size: 4096, dir: false, secret: false),
    (path: "media/intro.mp3", size: 12000, dir: false, secret: false),
    (path: "main.nim", size: 300, dir: false, secret: false),
    (path: "media", size: 0, dir: true, secret: false)
  ], parsedMeta)
  check "media: collects media files and ignores Nim sources & directories", mediaItems.len == 2
  let heroItem = if mediaItems[0].path == "media/hero.png": mediaItems[0] else: mediaItems[1]
  check "media: context-aware HTML/Markdown/CSS snippets",
    "<figure>" in snippetHtml(heroItem) and "alt=\"App screenshot\"" in snippetHtml(heroItem) and
    "![App screenshot](media/hero.png)" == snippetMarkdown(heroItem) and
    "url('media/hero.png')" == snippetForPath(heroItem, "styles.css") and
    "<figure>" in snippetForPath(heroItem, "pages/home.html") and
    "\"media/hero.png\"" == snippetForPath(heroItem, "main.nim")

quit(if failed == 0: 0 else: 1)
