## Pure-Nim Web Server Routing, Pages, REST fetch, and XHR Analyzer.
##
## Zero DOM/JS dependencies so both native `core_test` and `ide.wasm` share the
## exact same static route & request mapper. Inspects:
##   - Nim HTTP servers (`asynchttpserver`, `ideserve`, `jester`, `prologue`,
##     Jester, Prologue, Mummy) with indent-aware path/method inheritance, `case path`,
##     `path in [...]`, `startsWith`/`endsWith`, negated guards, auth checks, and
##     served HTML pages.
##   - Flask / Python blueprints (`Blueprint`, `@app.route`, `@bp.get/post/put/delete`,
##     `render_template`).
##   - HTML pages (`.html`/`.htm`: `<title>`, `<meta name="bindweb-entry">`,
##     `<script data-nim="...">`, `<form action>`, `<a href>`).
##   - BindWeb Nim WASM clients (`.nim`): `apis/fetch` (`fetch.get/post/patch`),
##     `Vault` (`v.get/post/request`), `uihost.httpRequest`, `fetchGet/fetchPost/fetchPostJson`,
##     BindWeb Nim XHR (`xhrGet/xhrPost/xhrPut/xhrDelete/xhrRequest/xhrOpen`), `apis/system`
##     navigation (`open_url`/`push_state`), Nim `const` URL bases & `&` path segments.
##   - JavaScript/TypeScript files are intentionally excluded from app/webpage/server architecture.

import std/[tables, sets, strutils, algorithm]

type
  WebSourceFile* = object
    path*: string
    text*: string

  WebTransport* = enum
    wtFetch, wtXhr, wtForm, wtNav

  WebRoute* = object
    id*: string
    path*: string            ## normalized route path, e.g. "/api/notes/:id"
    methods*: seq[string]    ## canonical sorted HTTP verbs: GET, POST, PUT, PATCH, DELETE, ...
    file*: string
    handler*: string         ## enclosing Nim proc / Flask def name
    blueprint*: string       ## Flask blueprint name or Nim handler/module group
    framework*: string       ## "nim" | "flask"
    line*: int               ## 0-based line
    auth*: bool              ## guarded by auth / admin / CSRF check
    servesPage*: string      ## optional HTML page served by this route (e.g. "index.html")
    isPageRoute*: bool       ## serves HTML or redirects to a page
    groupId*: string         ## assigned WebRouteGroup.id

  WebRouteGroup* = object
    id*: string              ## "rgrp:<key>"
    title*: string           ## display label, e.g. "/api/notes" or "Auth (auth_routes.nim)"
    framework*: string       ## "nim" | "flask"
    file*: string
    handler*: string
    line*: int
    routeIndices*: seq[int]

  WebPage* = object
    id*: string              ## "page:<path>"
    path*: string
    name*: string            ## basename
    title*: string
    scripts*: seq[string]    ## resolved or raw script paths
    line*: int

  WebClient* = object
    id*: string              ## "client:<path>"
    path*: string
    name*: string
    kind*: string            ## "js" | "ts" | "nim" | "html"
    callIndices*: seq[int]

  WebClientCall* = object
    id*: string
    fromId*: string          ## "page:<path>" or "client:<path>"
    fromPath*: string
    httpMethod*: string      ## "GET" | "POST" | "PUT" | "PATCH" | "DELETE" | "NAV"
    rawUrl*: string
    normPath*: string
    transport*: WebTransport
    line*: int
    matchedRouteIdx*: int    ## -1 if unmatched
    matchedGroupId*: string

  WebServerFile* = object
    id*: string              ## "srv:<path>"
    path*: string
    name*: string
    framework*: string       ## "nim" | "flask"
    isDispatcher*: bool
    delegatesTo*: seq[string] ## groupIds handled/dispatched by this server file
    line*: int

  WebRouteGraph* = object
    routes*: seq[WebRoute]
    groups*: seq[WebRouteGroup]
    pages*: seq[WebPage]
    clients*: seq[WebClient]
    calls*: seq[WebClientCall]
    servers*: seq[WebServerFile]
    fetchCount*: int
    xhrCount*: int
    formCount*: int
    navCount*: int

const
  MethodOrder = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
  StaticExts = [".css", ".png", ".jpg", ".jpeg", ".gif", ".svg", ".ico", ".woff", ".woff2", ".ttf", ".otf", ".map", ".wasm"]

proc fileExtLower(p: string): string =
  let dot = p.rfind('.')
  let sl = max(p.rfind('/'), p.rfind('\\'))
  if dot > sl and dot >= 0: p[dot .. ^1].toLowerAscii else: ""

proc fileBase(p: string): string =
  let sl = max(p.rfind('/'), p.rfind('\\'))
  if sl >= 0: p[sl + 1 .. ^1] else: p

proc fileDir(p: string): string =
  let sl = max(p.rfind('/'), p.rfind('\\'))
  if sl > 0: p[0 ..< sl] else: ""

proc fileStem(p: string): string =
  let b = fileBase(p)
  let dot = b.rfind('.')
  if dot > 0: b[0 ..< dot] else: b

proc addUnique(s: var seq[string], v: string) =
  if v.len > 0 and v notin s: s.add v

proc sortMethods(ms: var seq[string]) =
  ms.sort(proc(a, b: string): int =
    let ia = MethodOrder.find(a)
    let ib = MethodOrder.find(b)
    let oa = if ia >= 0: ia else: 99
    let ob = if ib >= 0: ib else: 99
    if oa != ob: cmp(oa, ob) else: cmp(a, b))

proc isHttpVerb(s: string): bool =
  s.toUpperAscii in ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

proc normalizeWebPath*(raw: string): string =
  var s = raw.strip()
  if s.len == 0: return ""
  # Strip origin if someone wrote http://localhost:5000/api/...
  let low = s.toLowerAscii
  if low.startsWith("http://") or low.startsWith("https://"):
    let idx = s.find('/', 8)
    if idx >= 0: s = s[idx .. ^1] else: return ""
  # Strip query string and fragment
  for cut in ['?', '#']:
    let ci = s.find(cut)
    if ci >= 0: s = s[0 ..< ci]
  if s.len == 0: return ""
  # Replace JS template expressions ${...} and Flask <...> and {param} with :param
  var outS = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if i + 1 < s.len and s[i] == '$' and s[i + 1] == '{':
      let close = s.find('}', i + 2)
      if close > i:
        let inner = s[i + 2 ..< close].strip()
        if outS.len == 0 and (inner.toLowerAscii.endsWith("base") or inner.toLowerAscii.endsWith("origin") or inner.toLowerAscii.endsWith("host")):
          discard # base URL prefix
        else:
          outS.add ":id"
        i = close + 1
        continue
    elif s[i] == '<':
      let close = s.find('>', i + 1)
      if close > i:
        var pname = s[i + 1 ..< close].strip()
        let colon = pname.rfind(':')
        if colon >= 0: pname = pname[colon + 1 .. ^1]
        if pname.len == 0: pname = "id"
        outS.add ":" & pname
        i = close + 1
        continue
    elif s[i] == '{':
      let close = s.find('}', i + 1)
      if close > i:
        var pname = s[i + 1 ..< close].strip()
        if pname.len == 0: pname = "id"
        outS.add ":" & pname
        i = close + 1
        continue
    outS.add s[i]
    inc i
  s = outS.strip()
  if s.len == 0: return ""
  # Collapse duplicate slashes
  while "//" in s: s = s.replace("//", "/")
  if not s.startsWith("/"):
    if s.startsWith("./"): s = s[1 .. ^1]
    elif ":" in s and not s.startsWith(":"): return ""
    else: s = "/" & s
  if s.len > 1 and s.endsWith("/") and not s.endsWith("/*"):
    s = s[0 .. ^2]
  s

proc isStaticAssetPath(p: string): bool =
  let ext = fileExtLower(p)
  ext in StaticExts

proc extractStrings(line: string, includeBacktick = false): seq[tuple[val: string, pos: int, quote: char]] =
  var i = 0
  while i < line.len:
    let ch = line[i]
    if ch == '"' or ch == '\'' or (includeBacktick and ch == '`'):
      let q = ch
      let startPos = i
      inc i
      var buf = ""
      while i < line.len:
        if line[i] == '\\' and i + 1 < line.len:
          buf.add line[i + 1]
          i += 2
          continue
        if line[i] == q:
          inc i
          break
        buf.add line[i]
        inc i
      result.add (buf, startPos, q)
    else:
      inc i

proc stripNimComment(line: string): string =
  var inStr = false
  var i = 0
  while i < line.len:
    let ch = line[i]
    if ch == '\\' and inStr and i + 1 < line.len:
      result.add ch; result.add line[i + 1]; i += 2; continue
    if ch == '"': inStr = not inStr
    elif ch == '#' and not inStr: break
    result.add ch
    inc i

proc indentOf(line: string): int =
  while result < line.len and line[result] in [' ', '\t']:
    inc result

proc extractHttpMethodsNim(code: string): seq[string] =
  const nimVerbs = [
    ("HttpGet", "GET"), ("HttpPost", "POST"), ("HttpPut", "PUT"),
    ("HttpPatch", "PATCH"), ("HttpDelete", "DELETE"), ("HttpHead", "HEAD"),
    ("HttpOptions", "OPTIONS")
  ]
  for (tok, verb) in nimVerbs:
    if tok in code: result.addUnique verb
  # String-based method checks: meth == "POST", reqMethod == "GET", method in ["GET", "POST"]
  let low = code.toLowerAscii
  if "meth" in low or "method" in low:
    for (val, _, _) in extractStrings(code):
      let u = val.toUpperAscii
      if isHttpVerb(u): result.addUnique u
  sortMethods(result)

proc looksLikeRoutePath(s: string): bool =
  if s.len == 0 or not s.startsWith("/"): return false
  if s.len > 120 or ' ' in s or '\n' in s or '\t' in s: return false
  if s.startsWith("//") or s == "/*": return false
  # Ignore obvious filesystem/system paths unless web-like
  if s.startsWith("/usr/") or s.startsWith("/etc/") or s.startsWith("/srv/") or
     s.startsWith("/var/") or s.startsWith("/opt/") or s.startsWith("/tmp/") or
     s.startsWith("/dev/") or s.startsWith("/proc/") or s.startsWith("/home/"):
    return false
  true

proc findServedHtml(code: string): string =
  for (val, _, _) in extractStrings(code):
    let low = val.toLowerAscii
    if (low.endsWith(".html") or low.endsWith(".htm")) and not low.startsWith("http"):
      return fileBase(val)
  ""

proc isAuthGuardLine(code: string): bool =
  let low = code.toLowerAscii
  "authenticated(" in low or "pluginadmin(" in low or "checkauth(" in low or
  "requireauth" in low or "login_required" in low or "admin_required" in low or
  "role != \"admin\"" in low or "siteauthentication" in low

# -------------------------------------------------------- Nim server --

type
  NimScope = object
    indent: int
    methods: seq[string]
    prefix: string
    routeIdxs: seq[int]
    auth: bool
    inCasePath: bool

proc parseNimServer(src: WebSourceFile, routes: var seq[WebRoute], isServerFile: var bool,
                    handlerProcs: var seq[string], calledProcs: var HashSet[string]) =
  let text = src.text
  let lowAll = text.toLowerAscii
  # Explicit Nim HTTP server framework / request signals vs BindWeb client modules.
  let hasExplicitServer = ("asynchttpserver" in lowAll or "httpget" in lowAll or "httppost" in lowAll or
    "reqmethod" in lowAll or "newasynchttpserver" in lowAll or "acceptrequest" in lowAll or
    "jester" in lowAll or "prologue" in lowAll or "mummy" in lowAll or "httpbeast" in lowAll or
    "router.get" in lowAll or "router.post" in lowAll or "path == \"/" in lowAll or
    "path.startswith(\"/" in lowAll)
  let isBindwebClient = not hasExplicitServer and (
    "import bindweb" in lowAll or "apis/fetch" in lowAll or "apis/dom" in lowAll or
    "apis/system" in lowAll or "uihost" in lowAll or "import vault" in lowAll or
    "fetchpostjson" in lowAll or "xhrrequest(" in lowAll or "xhrpost(" in lowAll)
  if isBindwebClient: return
  let hasServerSignal = hasExplicitServer or "/api/" in lowAll
  if not hasServerSignal: return

  let lines = text.splitLines()
  var curProc = fileStem(src.path)
  var procAuth = false
  var procPrefix = ""
  var localRoutes: seq[WebRoute]
  var scopes: seq[NimScope]
  var routeCountHere = 0
  var implicitMethodIdx = initHashSet[int]()

  proc inheritedMethods(): seq[string] =
    for i in countdown(scopes.high, 0):
      if scopes[i].methods.len > 0: return scopes[i].methods

  proc inheritedPrefix(): string =
    for i in countdown(scopes.high, 0):
      if scopes[i].prefix.len > 0: return scopes[i].prefix
    procPrefix

  proc inheritedAuth(): bool =
    if procAuth: return true
    for sc in scopes:
      if sc.auth: return true
    false

  proc emitRoute(rPath: string, ms: seq[string], lineIdx: int, served = "", authOverride = false): int =
    let norm = normalizeWebPath(rPath)
    if norm.len == 0 or isStaticAssetPath(norm): return -1
    var methods = ms
    if methods.len == 0: methods = inheritedMethods()
    var usedDefault = false
    if methods.len == 0:
      methods = @["GET"]
      usedDefault = true
    sortMethods(methods)
    let isPage = served.len > 0 or (not norm.startsWith("/api/") and fileExtLower(norm) in ["", ".html", ".htm"])
    result = localRoutes.len
    if usedDefault: implicitMethodIdx.incl result
    localRoutes.add WebRoute(
      id: "rt:" & $result,
      path: norm,
      methods: methods,
      file: src.path,
      handler: curProc,
      blueprint: curProc,
      framework: "nim",
      line: lineIdx,
      auth: authOverride or inheritedAuth(),
      servesPage: served,
      isPageRoute: isPage,
      groupId: ""
    )
    inc routeCountHere

  for li, rawLine in lines:
    let code = stripNimComment(rawLine)
    let trimmed = code.strip()
    if trimmed.len == 0: continue
    let ind = indentOf(rawLine)

    # Top-level proc/func resets handler context
    if ind == 0 and (trimmed.startsWith("proc ") or trimmed.startsWith("func ")):
      let afterKw = trimmed[5 .. ^1].strip()
      var pname = ""
      for ch in afterKw:
        if ch.isAlphaNumeric or ch == '_': pname.add ch
        else: break
      if pname.len > 0:
        curProc = pname
        handlerProcs.addUnique pname
      procAuth = false
      procPrefix = ""
      scopes.setLen(0)
      continue

    # Pop scopes that ended (keep `case path` alive for same-indent `of`/`else` branches)
    while scopes.len > 0 and ind <= scopes[^1].indent:
      if ind == scopes[^1].indent and scopes[^1].inCasePath and
         (trimmed.startsWith("of ") or trimmed.startsWith("else:") or trimmed.startsWith("else ")):
        break
      if ind == scopes[^1].indent and (trimmed.startsWith("elif ") or trimmed.startsWith("else:")):
        scopes.setLen(scopes.len - 1)
        break
      scopes.setLen(scopes.len - 1)

    # Track calls to handle* procs (dispatcher wiring)
    if "handle" in trimmed:
      var pos = 0
      while pos < trimmed.len:
        let hIdx = trimmed.find("handle", pos)
        if hIdx < 0: break
        if hIdx == 0 or not (trimmed[hIdx - 1].isAlphaNumeric or trimmed[hIdx - 1] == '_'):
          var j = hIdx
          while j < trimmed.len and (trimmed[j].isAlphaNumeric or trimmed[j] == '_'): inc j
          let ident = trimmed[hIdx ..< j]
          if j < trimmed.len and trimmed[j] == '(' and ident != curProc:
            calledProcs.incl ident
        pos = hIdx + 6

    let lineAuth = isAuthGuardLine(trimmed)
    if lineAuth and not trimmed.startsWith("if path"):
      let lowAuth = trimmed.toLowerAscii
      if "return" in trimmed or "raise" in lowAuth or
         "requireauth(" in lowAuth or "checkauth(" in lowAuth or
         "login_required" in lowAuth or "admin_required" in lowAuth:
        procAuth = true
      elif trimmed.startsWith("if not") and trimmed.endsWith(":"):
        for lk in (li + 1) .. min(lines.high, li + 2):
          let sub = stripNimComment(lines[lk]).strip()
          if sub.len == 0: continue
          if indentOf(lines[lk]) <= ind: break
          if "return" in sub:
            procAuth = true
            break

    # Early return prefix guard: `if not path.startsWith("/api/pi/h/"): return false`
    if trimmed.startsWith("if not") and "startsWith(" in trimmed and "return" in trimmed:
      for (val, _, _) in extractStrings(trimmed):
        if looksLikeRoutePath(val) and val.endsWith("/"):
          procPrefix = val
          break
      let ms = extractHttpMethodsNim(trimmed)
      if ms.len > 0 and "!=" in trimmed:
        scopes.add NimScope(indent: ind - 1, methods: ms, prefix: procPrefix, auth: procAuth)
      continue

    # Negated single-route guard: `if path != "/api/login" or req.reqMethod != HttpPost: return false`
    if trimmed.startsWith("if ") and "path !=" in trimmed and "return" in trimmed:
      let ms = extractHttpMethodsNim(trimmed)
      for (val, _, _) in extractStrings(trimmed):
        if looksLikeRoutePath(val):
          let idx = emitRoute(val, ms, li)
          if idx >= 0:
            scopes.add NimScope(indent: ind - 1, methods: ms, routeIdxs: @[idx], auth: inheritedAuth())
          break
      continue

    # Jester / Prologue / Mummy style DSL: get "/api/...", post "/api/...", router.get("/...", handler)
    if hasExplicitServer:
      block dslCheck:
        let lowT = trimmed.toLowerAscii
        for (kw, verb) in [("get ", "GET"), ("post ", "POST"), ("put ", "PUT"), ("patch ", "PATCH"), ("delete ", "DELETE"),
                           (".get(", "GET"), (".post(", "POST"), (".put(", "PUT"), (".patch(", "PATCH"), (".delete(", "DELETE"),
                           ("addroute(", "GET")]:
          if lowT.startsWith(kw) or (kw.startsWith(".") and kw in lowT):
            if kw.startsWith(".") and not ("router" in lowT or "app." in lowT or "server" in lowT or "group" in lowT):
              continue
            for (val, _, _) in extractStrings(trimmed):
              if looksLikeRoutePath(val):
                let idx = emitRoute(val, @[verb], li, findServedHtml(trimmed))
                if idx >= 0:
                  scopes.add NimScope(indent: ind, methods: @[verb], routeIdxs: @[idx], auth: lineAuth)
                break dslCheck

    # `case path` block
    if trimmed == "case path" or trimmed.startsWith("case path ") or trimmed == "case rest":
      scopes.add NimScope(indent: ind, methods: inheritedMethods(), prefix: inheritedPrefix(),
                        auth: inheritedAuth(), inCasePath: true)
      continue

    # `of "/api/fs/create":` inside `case path`
    if trimmed.startsWith("of ") and scopes.len > 0 and scopes[^1].inCasePath:
      let ms = extractHttpMethodsNim(trimmed)
      let served = findServedHtml(trimmed)
      var emitted: seq[int]
      for (val, _, _) in extractStrings(trimmed):
        let full = if val.startsWith("/"): val
                   elif inheritedPrefix().len > 0: inheritedPrefix() & val
                   else: ""
        if looksLikeRoutePath(full):
          let idx = emitRoute(full, ms, li, served)
          if idx >= 0: emitted.add idx
      if emitted.len > 0:
        scopes.add NimScope(indent: ind, methods: ms, routeIdxs: emitted, auth: lineAuth)
      continue

    # Page mapping expression: `var rel = if path in ["/", "/workspace"]: "index.html" elif path == "/vaults": "vaults.html"`
    if ("if path" in trimmed or "elif path" in trimmed) and (".html" in trimmed.toLowerAscii or ".htm" in trimmed.toLowerAscii) and
       not trimmed.startsWith("if ") and not trimmed.startsWith("elif "):
      let strs = extractStrings(trimmed)
      var pendingPaths: seq[string]
      for (val, _, _) in strs:
        if looksLikeRoutePath(val) and not val.toLowerAscii.endsWith(".html"):
          pendingPaths.add val
        elif val.toLowerAscii.endsWith(".html") or val.toLowerAscii.endsWith(".htm"):
          for pp in pendingPaths:
            discard emitRoute(pp, @["GET"], li, fileBase(val))
          pendingPaths.setLen(0)
      continue

    # Conditional route/method branch (`if ...:` / `elif ...:`)
    if trimmed.startsWith("if ") or trimmed.startsWith("elif "):
      let ms = extractHttpMethodsNim(trimmed)
      let served = findServedHtml(trimmed)
      let hasNot = "not " in trimmed or "notin" in trimmed
      var emitted: seq[int]
      var newPrefix = ""

      # 1. Exact path checks: `path == "/..."`, `path in ["/a", "/b"]`, `rest == "foo"`
      if not hasNot and ("path ==" in trimmed or "path==" in trimmed or "path in [" in trimmed or
          "rest ==" in trimmed or "rest==" in trimmed or "rest in [" in trimmed):
        let pref = inheritedPrefix()
        for (val, _, _) in extractStrings(trimmed):
          if val.startsWith("/") and looksLikeRoutePath(val):
            # Skip static JS/CSS asset list unless it is an .html page
            let ext = fileExtLower(val)
            if ext in [".js", ".css", ".mjs"]: continue
            let pageHint = if ext in [".html", ".htm"]: fileBase(val) else: served
            let idx = emitRoute(val, ms, li, pageHint, lineAuth)
            if idx >= 0: emitted.add idx
          elif pref.len > 0 and ("rest ==" in trimmed or "rest==" in trimmed or "rest in [" in trimmed) and
               val.len > 0 and ' ' notin val and not val.startsWith("."):
            let full = pref & (if pref.endsWith("/"): "" else: "/") & val
            let idx = emitRoute(full, ms, li, served, lineAuth)
            if idx >= 0: emitted.add idx

      # 2. Prefix / suffix checks: `path.startsWith("/api/plugins/") and path.endsWith("/manifest.xml")`
      elif not hasNot and ("path.startsWith(" in trimmed or "rest.endsWith(" in trimmed):
        let strs = extractStrings(trimmed)
        var prefStr = ""
        var endStr = ""
        for (val, pos, _) in strs:
          let before = trimmed[max(0, pos - 24) ..< pos]
          if "startsWith(" in before and looksLikeRoutePath(val):
            prefStr = val
          elif "endsWith(" in before and val.len > 0:
            endStr = val
        if prefStr.len == 0 and endStr.len > 0 and inheritedPrefix().len > 0:
          prefStr = inheritedPrefix()
        if prefStr.len > 0:
          newPrefix = prefStr
          # Don't emit the top-level dispatch guard `if path.startsWith("/api/plugins/") or ...: await handle...`
          let isDispatchGuard = "handle" in trimmed or " or " in trimmed
          if not isDispatchGuard:
            let full = if endStr.len > 0:
                         prefStr & (if prefStr.endsWith("/"): ":id" else: "/:id") & (if endStr.startsWith("/"): endStr else: "/" & endStr)
                       elif prefStr.endsWith("/"):
                         prefStr & ":id"
                       else:
                         prefStr & "/*"
            # Only emit immediately if this line has a method OR handles a terminal branch (not just a namespace wrapper)
            if ms.len > 0 or endStr.len > 0 or (prefStr.count('/') >= 3):
              let idx = emitRoute(full, ms, li, served, lineAuth)
              if idx >= 0: emitted.add idx

      # 3. Pure method sub-branch inside an already-matched route (`if req.reqMethod == HttpPost:`)
      if emitted.len == 0 and ms.len > 0 and not hasNot:
        for si in countdown(scopes.high, 0):
          if scopes[si].routeIdxs.len > 0:
            for rIdx in scopes[si].routeIdxs:
              if rIdx in implicitMethodIdx:
                localRoutes[rIdx].methods.setLen(0)
                implicitMethodIdx.excl rIdx
              for m in ms: localRoutes[rIdx].methods.addUnique m
              sortMethods(localRoutes[rIdx].methods)
            break

      # Push scope for indented children
      if trimmed.endsWith(":") or ":" in trimmed:
        scopes.add NimScope(indent: ind, methods: ms, prefix: newPrefix, routeIdxs: emitted, auth: lineAuth)
      continue

    # Body line inside an active route: check if it serves an HTML page or auth-checks
    if scopes.len > 0:
      let html = findServedHtml(trimmed)
      if html.len > 0 or lineAuth:
        for si in countdown(scopes.high, 0):
          if scopes[si].routeIdxs.len > 0:
            for rIdx in scopes[si].routeIdxs:
              if html.len > 0 and localRoutes[rIdx].servesPage.len == 0:
                localRoutes[rIdx].servesPage = html
                localRoutes[rIdx].isPageRoute = true
              if lineAuth: localRoutes[rIdx].auth = true
            break

  for r in localRoutes: routes.add r
  if routeCountHere > 0 or "newasynchttpserver" in lowAll or "acceptrequest" in lowAll or calledProcs.len > 0:
    isServerFile = routeCountHere > 0 or "newasynchttpserver" in lowAll or "acceptrequest" in lowAll

# ------------------------------------------------------ Flask server --

proc parseFlaskServer(src: WebSourceFile, routes: var seq[WebRoute], isServerFile: var bool) =
  let text = src.text
  if ".route(" notin text and ".get(" notin text and ".post(" notin text and "Blueprint(" notin text:
    return
  let lines = text.splitLines()
  var bpNames = initTable[string, tuple[name, prefix: string]]()
  type PendingRoute = object
    path: string
    methods: seq[string]
    bp: string
    line: int
  var pending: seq[PendingRoute]
  var pendingAuth = false
  var curRouteIdxs: seq[int]
  var curDefIndent = -1

  for li, rawLine in lines:
    let trimmed = rawLine.strip()
    if trimmed.len == 0 or trimmed.startsWith("#"): continue
    let ind = indentOf(rawLine)

    # Blueprint definition: `auth_bp = Blueprint('auth', __name__, url_prefix='/auth')`
    if "Blueprint(" in trimmed and "=" in trimmed:
      let lhs = trimmed.split('=')[0].strip()
      let strs = extractStrings(trimmed)
      let bpName = if strs.len > 0: strs[0].val else: lhs
      var prefix = ""
      if "url_prefix" in trimmed:
        let upIdx = trimmed.find("url_prefix")
        for (val, pos, _) in strs:
          if pos > upIdx and val.startsWith("/"): prefix = val; break
      bpNames[lhs] = (bpName, prefix)
      isServerFile = true
      continue

    # Auth decorator
    if trimmed.startsWith("@") and isAuthGuardLine(trimmed):
      pendingAuth = true
      continue

    # Route decorator: @app.route('/api/notes', methods=['GET', 'POST']) or @bp.post('/login')
    if trimmed.startsWith("@") and (".route(" in trimmed or ".get(" in trimmed or ".post(" in trimmed or
        ".put(" in trimmed or ".patch(" in trimmed or ".delete(" in trimmed):
      let dot = trimmed.find('.')
      let objName = if dot > 1: trimmed[1 ..< dot].strip() else: "app"
      let afterDot = if dot > 0: trimmed[dot + 1 .. ^1] else: ""
      var methods: seq[string]
      if afterDot.startsWith("get("): methods.add "GET"
      elif afterDot.startsWith("post("): methods.add "POST"
      elif afterDot.startsWith("put("): methods.add "PUT"
      elif afterDot.startsWith("patch("): methods.add "PATCH"
      elif afterDot.startsWith("delete("): methods.add "DELETE"
      let strs = extractStrings(trimmed)
      var rPath = ""
      for (val, _, _) in strs:
        if val.startsWith("/") and rPath.len == 0: rPath = val
        elif isHttpVerb(val): methods.addUnique val.toUpperAscii
      if methods.len == 0: methods.add "GET"
      sortMethods(methods)
      var bpLabel = fileStem(src.path)
      if bpNames.hasKey(objName):
        bpLabel = bpNames[objName].name
        if bpNames[objName].prefix.len > 0 and not rPath.startsWith(bpNames[objName].prefix):
          rPath = bpNames[objName].prefix & rPath
      if rPath.len > 0:
        pending.add PendingRoute(path: rPath, methods: methods, bp: bpLabel, line: li)
        isServerFile = true
      continue

    # Handler function after decorators
    if trimmed.startsWith("def ") or trimmed.startsWith("async def "):
      let afterDef = if trimmed.startsWith("async def "): trimmed[10 .. ^1] else: trimmed[4 .. ^1]
      var fnName = ""
      for ch in afterDef:
        if ch.isAlphaNumeric or ch == '_': fnName.add ch
        else: break
      curRouteIdxs.setLen(0)
      curDefIndent = ind
      for pr in pending:
        let norm = normalizeWebPath(pr.path)
        if norm.len == 0: continue
        let idx = routes.len
        routes.add WebRoute(
          id: "rt:" & $idx,
          path: norm,
          methods: pr.methods,
          file: src.path,
          handler: fnName,
          blueprint: pr.bp,
          framework: "flask",
          line: pr.line,
          auth: pendingAuth,
          isPageRoute: not norm.startsWith("/api/"),
          groupId: ""
        )
        curRouteIdxs.add idx
      pending.setLen(0)
      pendingAuth = false
      continue

    # Inside def body: check render_template / send_from_directory
    if curDefIndent >= 0 and ind <= curDefIndent:
      curDefIndent = -1
      curRouteIdxs.setLen(0)
    if curRouteIdxs.len > 0 and ("render_template(" in trimmed or "send_file(" in trimmed or "send_from_directory(" in trimmed):
      let html = findServedHtml(trimmed)
      if html.len > 0:
        for rIdx in curRouteIdxs:
          routes[rIdx].servesPage = html
          routes[rIdx].isPageRoute = true

# --------------------------------------- BindWeb Nim Client / Pages --

proc splitTopLevelArgs(code: string, openParenIdx: int): seq[string] =
  if openParenIdx < 0 or openParenIdx >= code.len: return
  var depth = 0
  var inStr = false
  var start = openParenIdx + 1
  var i = openParenIdx + 1
  while i < code.len:
    let ch = code[i]
    if inStr:
      if ch == '\\' and i + 1 < code.len: i += 2; continue
      if ch == '"': inStr = false
    else:
      if ch == '"': inStr = true
      elif ch in ['(', '[', '{']: inc depth
      elif ch in [')', ']', '}']:
        if depth == 0:
          result.add code[start ..< i].strip()
          return
        dec depth
      elif ch == ',' and depth == 0:
        result.add code[start ..< i].strip()
        start = i + 1
    inc i
  if start < code.len:
    let tail = code[start .. ^1].strip()
    if tail.len > 0: result.add tail

proc splitNimConcat(expr: string): seq[string] =
  var depth = 0
  var inStr = false
  var start = 0
  var i = 0
  while i < expr.len:
    let ch = expr[i]
    if inStr:
      if ch == '\\' and i + 1 < expr.len: i += 2; continue
      if ch == '"': inStr = false
    else:
      if ch == '"': inStr = true
      elif ch in ['(', '[', '{']: inc depth
      elif ch in [')', ']', '}']: depth = max(0, depth - 1)
      elif ch == '&' and depth == 0:
        result.add expr[start ..< i].strip()
        start = i + 1
    inc i
  if start < expr.len:
    result.add expr[start .. ^1].strip()

proc extractNimUrlExpr(expr: string, constStrs: Table[string, string]): string =
  var e = expr.strip()
  # Strip named argument prefix like `url = "/api/..."` or `path = "/api/..."`
  let eq = e.find('=')
  if eq > 0:
    let lhs = e[0 ..< eq].strip()
    var isIdent = lhs.len > 0
    for ch in lhs:
      if not (ch.isAlphaNumeric or ch == '_'): isIdent = false; break
    if isIdent: e = e[eq + 1 .. ^1].strip()
  if e.len == 0: return ""
  let parts = splitNimConcat(e)
  var acc = ""
  for p in parts:
    let tok = p.strip()
    if tok.len == 0: continue
    if tok.len >= 2 and tok[0] == '"' and tok[^1] == '"':
      let strs = extractStrings(tok)
      if strs.len > 0:
        acc.add strs[0].val
    elif constStrs.hasKey(tok):
      acc.add constStrs[tok]
    elif acc.len > 0 and '?' notin acc:
      if acc.endsWith("/"):
        acc.add ":id"
  if acc.startsWith("/") or "/api/" in acc or acc.startsWith("./"):
    return acc
  ""

proc isIdentBoundaryBefore(s: string, idx: int): bool =
  idx == 0 or not (s[idx - 1].isAlphaNumeric or s[idx - 1] == '_')

proc parseNimClientCalls(src: WebSourceFile, calls: var seq[WebClientCall]) =
  let lines = src.text.splitLines()
  let lowAll = src.text.toLowerAscii
  let importsFetch = "apis/fetch" in lowAll or "import fetch" in lowAll

  # Collect Nim const URL bases such as `ApiBase = "/api/v1"`.
  var constStrs = initTable[string, string]()
  for rawLine in lines:
    let trimmed = stripNimComment(rawLine).strip()
    if "=" notin trimmed or trimmed.startsWith("if ") or trimmed.startsWith("elif ") or "==" in trimmed: continue
    let eq = trimmed.find('=')
    if eq <= 0: continue
    var lhs = trimmed[0 ..< eq].strip()
    if lhs.startsWith("const "): lhs = lhs[6 .. ^1].strip()
    elif lhs.startsWith("let "): lhs = lhs[4 .. ^1].strip()
    if lhs.endsWith("*"): lhs = lhs[0 .. ^2].strip()
    var okIdent = lhs.len > 0
    for ch in lhs:
      if not (ch.isAlphaNumeric or ch == '_'): okIdent = false; break
    if not okIdent: continue
    let rhs = trimmed[eq + 1 .. ^1].strip()
    if rhs.len >= 2 and rhs[0] == '"' and rhs[^1] == '"':
      let strs = extractStrings(rhs)
      if strs.len > 0 and strs[0].val.startsWith("/"):
        constStrs[lhs] = strs[0].val

  var localCalls: seq[WebClientCall]
  let baseIdx = calls.len
  proc emitNimCall(li: int, verb, rawUrl: string, tr: WebTransport) =
    let norm = normalizeWebPath(rawUrl)
    if norm.len == 0 or isStaticAssetPath(norm): return
    if tr != wtNav and not looksLikeRoutePath(norm): return
    localCalls.add WebClientCall(
      id: "call:" & $(baseIdx + localCalls.len),
      fromId: "client:" & src.path, fromPath: src.path,
      httpMethod: verb.toUpperAscii, rawUrl: rawUrl, normPath: norm,
      transport: tr, line: li, matchedRouteIdx: -1
    )

  for li, rawLine in lines:
    var code = stripNimComment(rawLine)
    let trimmed = code.strip()
    if trimmed.len == 0: continue
    if trimmed.startsWith("proc ") or trimmed.startsWith("func ") or trimmed.startsWith("template ") or trimmed.startsWith("macro "):
      # Skip proc/func signature header, but still scan inline single-line bodies (`proc f() = v.get(...)`).
      var depth = 0
      var inStr = false
      var bodyStart = -1
      var ci = 0
      while ci < trimmed.len:
        let ch = trimmed[ci]
        if inStr:
          if ch == '\\' and ci + 1 < trimmed.len: ci += 2; continue
          if ch == '"': inStr = false
        else:
          if ch == '"': inStr = true
          elif ch in ['(', '[', '{']: inc depth
          elif ch in [')', ']', '}']: depth = max(0, depth - 1)
          elif ch == '=' and depth == 0:
            let prev = if ci > 0: trimmed[ci - 1] else: ' '
            let next = if ci + 1 < trimmed.len: trimmed[ci + 1] else: ' '
            if prev notin ['=', '!', '<', '>'] and next != '=':
              bodyStart = ci + 1
              break
        inc ci
      if bodyStart < 0: continue
      code = trimmed[bodyStart .. ^1].strip()
      if code.len == 0: continue
    let low = code.toLowerAscii

    # 1. BindWeb Nim XHR calls: xhrOpen/xhrRequest/xhrSend/xhr.open("POST", "/api/...") and xhrGet/xhrPost/...
    var matchedXhr = false
    for pat in ["xhrrequest(", "xhropen(", "xhrsend(", "xhr.open("]:
      let idx = low.find(pat)
      if idx >= 0 and isIdentBoundaryBefore(low, idx):
        let args = splitTopLevelArgs(code, idx + pat.len - 1)
        if args.len >= 2:
          let mStrs = extractStrings(args[0])
          let u0 = extractNimUrlExpr(args[0], constStrs)
          let u1 = extractNimUrlExpr(args[1], constStrs)
          if mStrs.len > 0 and isHttpVerb(mStrs[0].val) and u1.len > 0:
            emitNimCall(li, mStrs[0].val, u1, wtXhr)
            matchedXhr = true
          elif u0.len > 0:
            let m2 = extractStrings(args[1])
            let v = if m2.len > 0 and isHttpVerb(m2[0].val): m2[0].val else: "GET"
            emitNimCall(li, v, u0, wtXhr)
            matchedXhr = true
    for (pat, verb) in [("xhrget(", "GET"), ("xhrpost(", "POST"), ("xhrput(", "PUT"),
                        ("xhrpatch(", "PATCH"), ("xhrdelete(", "DELETE"), ("xhrupload(", "POST")]:
      let idx = low.find(pat)
      if idx >= 0 and isIdentBoundaryBefore(low, idx):
        let args = splitTopLevelArgs(code, idx + pat.len - 1)
        if args.len >= 1:
          let rawUrl = extractNimUrlExpr(args[0], constStrs)
          if rawUrl.len > 0:
            emitNimCall(li, verb, rawUrl, wtXhr)
            matchedXhr = true
    if matchedXhr: continue

    # 2. Generic uihost.httpRequest(url, "GET"|"POST"|..., ...) -> (url, method)
    let hrIdx = low.find("httprequest(")
    if hrIdx >= 0 and isIdentBoundaryBefore(low, hrIdx):
      let args = splitTopLevelArgs(code, hrIdx + 11)
      if args.len >= 2:
        let rawUrl = extractNimUrlExpr(args[0], constStrs)
        let mStrs = extractStrings(args[1])
        if rawUrl.len > 0 and mStrs.len > 0 and isHttpVerb(mStrs[0].val):
          emitNimCall(li, mStrs[0].val, rawUrl, wtFetch)
          continue

    # 3. Generic Nim HTTP client `.request("POST", "/api/...", ...)` -> (method, url)
    let reqIdx = low.find(".request(")
    if reqIdx >= 0:
      let args = splitTopLevelArgs(code, reqIdx + 8)
      if args.len >= 2:
        let mStrs = extractStrings(args[0])
        let rawUrl = extractNimUrlExpr(args[1], constStrs)
        if mStrs.len > 0 and isHttpVerb(mStrs[0].val) and rawUrl.len > 0:
          emitNimCall(li, mStrs[0].val, rawUrl, wtFetch)
          continue

    # 4. Generic pluginAction(s, "/api/plugins/...", ...)
    let paIdx = low.find("pluginaction(")
    if paIdx >= 0 and isIdentBoundaryBefore(low, paIdx):
      let args = splitTopLevelArgs(code, paIdx + 12)
      if args.len >= 2:
        let rawUrl = extractNimUrlExpr(args[1], constStrs)
        if rawUrl.len > 0:
          emitNimCall(li, "POST", rawUrl, wtFetch)
          continue

    # 5. BindWeb `apis/fetch` (`fetch.get/post/put/patch/delete`), `fetchGet/fetchPost/fetchPostJson/fetchBytes`,
    #    and REST client helpers (`v.get/post/put/patch/delete`, `client.get(...)`)
    for (pat, verb) in [("fetchget(", "GET"), ("fetchbytes(", "GET"),
                        ("fetchpostjson(", "POST"), ("fetchpost(", "POST"),
                        ("fetchput(", "PUT"), ("fetchpatch(", "PATCH"), ("fetchdelete(", "DELETE"),
                        (".get(", "GET"), (".post(", "POST"), (".put(", "PUT"),
                        (".patch(", "PATCH"), (".delete(", "DELETE")]:
      let idx = low.find(pat)
      if idx >= 0:
        if not pat.startsWith(".") and not isIdentBoundaryBefore(low, idx): continue
        if pat.startsWith(".") and ("router." in low or "server." in low): continue
        let args = splitTopLevelArgs(code, idx + pat.len - 1)
        if args.len >= 1:
          let rawUrl = extractNimUrlExpr(args[0], constStrs)
          if rawUrl.len > 0 and (rawUrl.startsWith("/api/") or "/api/" in rawUrl or pat.startsWith("fetch") or "fetch." in low):
            emitNimCall(li, verb, rawUrl, wtFetch)

    # 5b. Unqualified `get/post/put/patch/delete("/api/...")` when `apis/fetch` is imported
    if importsFetch:
      for (pat, verb) in [("get(", "GET"), ("post(", "POST"), ("put(", "PUT"), ("patch(", "PATCH"), ("delete(", "DELETE")]:
        let idx = low.find(pat)
        if idx >= 0 and isIdentBoundaryBefore(low, idx) and (idx == 0 or low[idx - 1] != '.'):
          let args = splitTopLevelArgs(code, idx + pat.len - 1)
          if args.len >= 1:
            let rawUrl = extractNimUrlExpr(args[0], constStrs)
            if rawUrl.len > 0 and (rawUrl.startsWith("/api/") or "/api/" in rawUrl):
              emitNimCall(li, verb, rawUrl, wtFetch)

    # 6. BindWeb `apis/system` navigation: `open_url("/login")`, `openUrl("/")`, `push_state("/workspace")`
    for pat in ["open_url(", "openurl(", "push_state(", "pushstate(", "navigate("]:
      let idx = low.find(pat)
      if idx >= 0 and isIdentBoundaryBefore(low, idx):
        let args = splitTopLevelArgs(code, idx + pat.len - 1)
        if args.len >= 1:
          let rawUrl = extractNimUrlExpr(args[0], constStrs)
          if rawUrl.len > 0 and looksLikeRoutePath(rawUrl):
            emitNimCall(li, "GET", rawUrl, wtNav)

  for c in localCalls:
    calls.add c

proc extractHtmlAttr(tag, attrName: string): string =
  let low = tag.toLowerAscii
  let key = attrName.toLowerAscii & "="
  var pos = 0
  while pos < low.len:
    let idx = low.find(key, pos)
    if idx < 0: return ""
    if idx > 0 and low[idx - 1].isAlphaNumeric:
      pos = idx + key.len; continue
    var j = idx + key.len
    while j < tag.len and tag[j] in [' ', '\t']: inc j
    if j < tag.len and tag[j] in ['"', '\'']:
      let q = tag[j]; inc j
      let close = tag.find(q, j)
      if close >= j: return tag[j ..< close]
    else:
      let start = j
      while j < tag.len and tag[j] notin [' ', '\t', '>', '/']: inc j
      return tag[start ..< j]
    pos = idx + key.len
  ""

proc resolveRelativeAsset(htmlPath, rawRef: string, allPaths: HashSet[string]): string =
  var clean = rawRef.strip()
  let q = clean.find('?')
  if q >= 0: clean = clean[0 ..< q]
  if clean.len == 0 or clean.startsWith("http://") or clean.startsWith("https://"):
    return ""
  let dir = fileDir(htmlPath)
  var candidates: seq[string]
  if clean.startsWith("/"):
    let stripped = clean[1 .. ^1]
    candidates.add stripped
    if dir.len > 0: candidates.add dir & "/" & stripped
  else:
    let trimmed = if clean.startsWith("./"): clean[2 .. ^1] else: clean
    if dir.len > 0: candidates.add dir & "/" & trimmed
    candidates.add trimmed
  for c in candidates:
    if c in allPaths: return c
  # Basename fallback when folders differ (e.g. client/app.nim)
  let base = fileBase(clean)
  for p in allPaths:
    if fileBase(p) == base: return p
  # BindWeb WASM stem fallback: app.wasm -> client/app.nim or app.nim
  if fileExtLower(clean) == ".wasm":
    let nimName = fileStem(clean) & ".nim"
    for p in allPaths:
      if fileBase(p) == nimName: return p
  ""

proc parseHtmlPage(src: WebSourceFile, allPaths: HashSet[string], pages: var seq[WebPage],
                   calls: var seq[WebClientCall]) =
  let pageId = "page:" & src.path
  var title = ""
  let low = src.text.toLowerAscii
  let t0 = low.find("<title")
  if t0 >= 0:
    let gt = low.find('>', t0)
    let t1 = low.find("</title>", gt)
    if gt >= 0 and t1 > gt: title = src.text[gt + 1 ..< t1].strip()

  var page = WebPage(id: pageId, path: src.path, name: fileBase(src.path), title: title, line: 0)
  let lines = src.text.splitLines()

  for li, rawLine in lines:
    let lowL = rawLine.toLowerAscii

    # <meta name="bindweb-entry" content="client/app.nim">
    let metaIdx = lowL.find("<meta")
    if metaIdx >= 0 and "bindweb" in lowL:
      let gt = rawLine.find('>', metaIdx)
      let tag = if gt > metaIdx: rawLine[metaIdx .. gt] else: rawLine[metaIdx .. ^1]
      let contentAttr = extractHtmlAttr(tag, "content")
      if contentAttr.len > 0:
        let resolved = resolveRelativeAsset(src.path, contentAttr, allPaths)
        if resolved.len > 0 and fileExtLower(resolved) == ".nim":
          page.scripts.addUnique resolved

    # BindWeb Nim entry links only (`data-nim` / `data-bindweb` / `data-entry` or `.wasm` -> `.nim`).
    # JS script sources and inline JS are intentionally ignored in BindWeb architecture.
    let scIdx = lowL.find("<script")
    if scIdx >= 0:
      let gt = rawLine.find('>', scIdx)
      let tag = if gt > scIdx: rawLine[scIdx .. gt] else: rawLine[scIdx .. ^1]
      var nimAttr = extractHtmlAttr(tag, "data-nim")
      if nimAttr.len == 0: nimAttr = extractHtmlAttr(tag, "data-bindweb")
      if nimAttr.len == 0: nimAttr = extractHtmlAttr(tag, "data-entry")
      let srcAttr = extractHtmlAttr(tag, "src")
      if nimAttr.len > 0:
        let resolved = resolveRelativeAsset(src.path, nimAttr, allPaths)
        if resolved.len > 0 and fileExtLower(resolved) == ".nim":
          page.scripts.addUnique resolved
      elif srcAttr.len > 0 and fileExtLower(srcAttr) in [".nim", ".wasm"]:
        let resolved = resolveRelativeAsset(src.path, srcAttr, allPaths)
        if resolved.len > 0 and fileExtLower(resolved) == ".nim":
          page.scripts.addUnique resolved

    # <form method="POST" action="/api/login">
    let fmIdx = lowL.find("<form")
    if fmIdx >= 0:
      let gt = rawLine.find('>', fmIdx)
      let tag = if gt > fmIdx: rawLine[fmIdx .. gt] else: rawLine[fmIdx .. ^1]
      let act = extractHtmlAttr(tag, "action")
      let methRaw = extractHtmlAttr(tag, "method").toUpperAscii
      let meth = if isHttpVerb(methRaw): methRaw else: "POST"
      if act.len > 0 and act != "#" and not act.startsWith("javascript:"):
        let norm = normalizeWebPath(act)
        if norm.len > 0:
          calls.add WebClientCall(
            id: "call:" & $calls.len,
            fromId: pageId, fromPath: src.path,
            httpMethod: meth, rawUrl: act, normPath: norm,
            transport: wtForm, line: li, matchedRouteIdx: -1
          )

    # <a href="/login">
    var aPos = 0
    while aPos < lowL.len:
      let aIdx = lowL.find("<a ", aPos)
      if aIdx < 0: break
      let gt = rawLine.find('>', aIdx)
      let tag = if gt > aIdx: rawLine[aIdx .. gt] else: rawLine[aIdx .. ^1]
      let href = extractHtmlAttr(tag, "href")
      if href.len > 0 and href.startsWith("/") and not href.startsWith("//") and not isStaticAssetPath(href):
        let norm = normalizeWebPath(href)
        if norm.len > 0:
          calls.add WebClientCall(
            id: "call:" & $calls.len,
            fromId: pageId, fromPath: src.path,
            httpMethod: "GET", rawUrl: href, normPath: norm,
            transport: wtNav, line: li, matchedRouteIdx: -1
          )
      aPos = if gt > aIdx: gt + 1 else: aIdx + 3

  pages.add page

# ------------------------------------------ Matching & Grouping --

proc pathMatchScoreRaw(callPath, routePath: string): int =
  if callPath == routePath: return 100
  let cs = callPath.strip(chars = {'/'}).split('/')
  let rs = routePath.strip(chars = {'/'}).split('/')
  if routePath.endsWith("/*"):
    let pref = routePath[0 ..< routePath.len - 2]
    if callPath == pref or callPath.startsWith(pref & "/"): return 70 + pref.len
    return 0
  if routePath.endsWith("/:id") and cs.len > rs.len:
    let pref = routePath[0 ..< routePath.len - 4]
    if callPath.startsWith(pref & "/"): return 55 + pref.len
  if cs.len != rs.len: return 0
  var score = 50
  for i in 0 ..< rs.len:
    if rs[i] == cs[i]: score += 10
    elif rs[i].startsWith(":") or rs[i] == "*" or cs[i].startsWith(":") or cs[i] == "*": score += 2
    else: return 0
  score

proc pathMatchScore(callPath, routePath: string): int =
  ## Returns >0 if `callPath` matches `routePath` (higher = more specific).
  result = pathMatchScoreRaw(callPath, routePath)
  if result > 0: return
  # Reverse-proxy mount fallback (e.g. `/proxy/api/items` -> `/api/items`).
  let apiIdx = callPath.find("/api/")
  if apiIdx > 0:
    let stripped = callPath[apiIdx .. ^1]
    let sub = pathMatchScoreRaw(stripped, routePath)
    if sub > 0: return max(1, sub - 15)

proc routeNamespace(r: WebRoute): string =
  if r.isPageRoute and not r.path.startsWith("/api/"): return "Pages"
  let segs = r.path.strip(chars = {'/'}).split('/')
  if segs.len >= 2 and segs[0] == "api": return "/api/" & segs[1]
  if segs.len >= 1 and segs[0].len > 0: return "/" & segs[0]
  "Pages"

proc isExcludedWebArchPath*(p: string): bool =
  let norm = p.replace('\\', '/').toLowerAscii
  for seg in norm.split('/'):
    if seg in ["tests", "test", "__tests__", "node_modules", "dist", "backup", "build"]:
      return true
  false

proc analyzeWebRouting*(sources: seq[WebSourceFile]): WebRouteGraph =
  var activeSources: seq[WebSourceFile]
  var allPaths = initHashSet[string]()
  for s in sources:
    if isExcludedWebArchPath(s.path): continue
    let ext = fileExtLower(s.path)
    if ext notin [".nim", ".py", ".html", ".htm"]: continue
    activeSources.add s
    allPaths.incl s.path

  var rawRoutes: seq[WebRoute]
  var rawCalls: seq[WebClientCall]
  var pages: seq[WebPage]
  var serverFiles: seq[WebServerFile]
  var serverCallsMap = initTable[string, HashSet[string]]()

  for s in activeSources:
    let ext = fileExtLower(s.path)
    case ext
    of ".nim":
      var isSrv = false
      var hProcs: seq[string]
      var called = initHashSet[string]()
      parseNimServer(s, rawRoutes, isSrv, hProcs, called)
      if isSrv:
        serverFiles.add WebServerFile(
          id: "srv:" & s.path, path: s.path, name: fileBase(s.path),
          framework: "nim", isDispatcher: called.len > 0, line: 0
        )
        serverCallsMap[s.path] = called
      else:
        parseNimClientCalls(s, rawCalls)
    of ".py":
      var isSrv = false
      parseFlaskServer(s, rawRoutes, isSrv)
      if isSrv:
        serverFiles.add WebServerFile(
          id: "srv:" & s.path, path: s.path, name: fileBase(s.path),
          framework: "flask", isDispatcher: false, line: 0
        )
    of ".html", ".htm":
      parseHtmlPage(s, allPaths, pages, rawCalls)
    else:
      discard

  # Deduplicate routes by (file, handler, path), merging HTTP methods.
  var routeKeyIdx = initTable[string, int]()
  for r in rawRoutes:
    let key = r.file & "|" & r.handler & "|" & r.path
    if routeKeyIdx.hasKey(key):
      let idx = routeKeyIdx[key]
      for m in r.methods: result.routes[idx].methods.addUnique m
      sortMethods(result.routes[idx].methods)
      if r.auth: result.routes[idx].auth = true
      if result.routes[idx].servesPage.len == 0 and r.servesPage.len > 0:
        result.routes[idx].servesPage = r.servesPage
        result.routes[idx].isPageRoute = true
    else:
      let idx = result.routes.len
      var rr = r
      rr.id = "rt:" & $idx
      result.routes.add rr
      routeKeyIdx[key] = idx

  # Group routes into Flask-Blueprint-style Route Groups.
  # First cluster by (file, blueprint/handler). If a single handler owns >8 routes
  # (like a large Nim server dispatcher), subdivide by API namespace (/api/notes, /api/fs, Pages).
  var primaryBuckets = initOrderedTable[string, seq[int]]()
  for i, r in result.routes:
    let pKey = r.file & "|" & r.blueprint
    primaryBuckets.mgetOrPut(pKey, newSeq[int]()).add i

  var finalBuckets = initOrderedTable[string, tuple[title, framework, file, handler: string, line: int, idxs: seq[int]]]()
  for pKey, idxs in primaryBuckets.pairs:
    let firstR = result.routes[idxs[0]]
    if idxs.len > 8:
      for rIdx in idxs:
        let r = result.routes[rIdx]
        let ns = routeNamespace(r)
        let gKey = r.file & "|" & ns
        if not finalBuckets.hasKey(gKey):
          finalBuckets[gKey] = (ns, r.framework, r.file, r.handler, r.line, @[rIdx])
        else:
          finalBuckets[gKey].idxs.add rIdx
    else:
      # Compact display title: e.g. "Auth (/api/login…)" or blueprint/handler name
      let label = if firstR.framework == "flask": firstR.blueprint
                  elif firstR.blueprint == fileStem(firstR.file): fileBase(firstR.file)
                  else: firstR.blueprint
      finalBuckets[pKey] = (label, firstR.framework, firstR.file, firstR.handler, firstR.line, idxs)

  for gKey, b in finalBuckets.pairs:
    let gid = "rgrp:" & $result.groups.len
    var sortedIdxs = b.idxs
    for i in 1 ..< sortedIdxs.len:
      let keyIdx = sortedIdxs[i]
      let keyPath = result.routes[keyIdx].path
      var j = i - 1
      while j >= 0 and cmp(result.routes[sortedIdxs[j]].path, keyPath) > 0:
        sortedIdxs[j + 1] = sortedIdxs[j]
        dec j
      sortedIdxs[j + 1] = keyIdx
    for rIdx in sortedIdxs:
      result.routes[rIdx].groupId = gid
    result.groups.add WebRouteGroup(
      id: gid,
      title: b.title,
      framework: b.framework,
      file: b.file,
      handler: b.handler,
      line: b.line,
      routeIndices: sortedIdxs
    )

  # Wire server files to the route groups they own or delegate to.
  for sf in serverFiles.mitems:
    let called = serverCallsMap.getOrDefault(sf.path)
    for g in result.groups:
      if g.file == sf.path or g.handler in called:
        sf.delegatesTo.addUnique g.id
    if sf.delegatesTo.len > 1:
      sf.isDispatcher = true
  result.servers = serverFiles
  result.pages = pages

  # Deduplicate client calls by (fromId, httpMethod, normPath, transport).
  var callKeySeen = initHashSet[string]()
  for c in rawCalls:
    let key = c.fromId & "|" & c.httpMethod & "|" & c.normPath & "|" & $ord(c.transport)
    if key in callKeySeen: continue
    callKeySeen.incl key
    var cc = c
    cc.id = "call:" & $result.calls.len
    # Match against server routes
    var bestIdx = -1
    var bestScore = 0
    for ri, r in result.routes:
      var sc = pathMatchScore(cc.normPath, r.path)
      if sc == 0: continue
      if cc.httpMethod in r.methods: sc += 40
      if sc > bestScore:
        bestScore = sc
        bestIdx = ri
    if bestIdx >= 0:
      cc.matchedRouteIdx = bestIdx
      cc.matchedGroupId = result.routes[bestIdx].groupId
    case cc.transport
    of wtFetch: inc result.fetchCount
    of wtXhr: inc result.xhrCount
    of wtForm: inc result.formCount
    of wtNav: inc result.navCount
    result.calls.add cc

  # Build Client cards for every non-HTML script that issues calls or is referenced by an HTML page.
  var clients: seq[WebClient]
  var clientMap = initOrderedTable[string, int]()
  proc ensureClient(path: string): int =
    if clientMap.hasKey(path): return clientMap[path]
    let kind = "nim"
    let idx = clients.len
    clients.add WebClient(id: "client:" & path, path: path, name: fileBase(path), kind: kind)
    clientMap[path] = idx
    idx

  for p in result.pages:
    for sc in p.scripts:
      discard ensureClient(sc)
  for ci, c in result.calls:
    if c.fromId.startsWith("client:"):
      let idx = ensureClient(c.fromPath)
      clients[idx].callIndices.add ci
  result.clients = clients
