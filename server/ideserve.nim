## Cross-platform HTTP/HTTPS server for the Nim BindWeb WASM IDE (Windows & Linux).
##
## Serves `dist/` (the browser-based Nim -> WASM IDE, compiler, and Web Routes
## visualizer) and exposes `POST /api/fs` (see `fs_gateway.nim`) so you can open
## and edit real project folders directly on your computer.
##
## Build (no external dependencies; works on Linux, macOS, and Windows):
##   nim c -d:release -o:bin/ideserve server/ideserve.nim          # Linux / macOS
##   nim c -d:release -o:bin/ideserve.exe server/ideserve.nim      # Windows
##   nim c -d:release -d:ssl -o:bin/ideserve server/ideserve.nim   # with HTTPS
##
## Quick usage:
##   ./bin/ideserve --dir /path/to/my-project --local-open
##   bin\ideserve.exe --dir C:\Users\me\my-project --local-open
##
## Environment variables:
##   IDE_HOST          Bind address (default: 127.0.0.1)
##   IDE_PORT          Listen port  (default: 8471)
##   IDE_WEB           Path to built dist/ folder (default: ../dist)
##   IDE_FS_ROOTS      workspaces.conf file (lines: id | Label | /path)
##   IDE_FS_DIR        Optional single folder to expose directly
##   IDE_FS_TOKEN_FILE Token file for remote/LAN access (min 16 chars)
##   IDE_FS_TRASH      Trash folder for deleted files (default: ./.ide-trash)
##   IDE_FS_LOCAL_OPEN Set to 1 for passwordless loopback-only editing
##   IDE_TLS_CERT / IDE_TLS_KEY  Optional TLS certificate & key (requires -d:ssl)

import std/[asyncdispatch, asyncnet, json, net, os, strutils, tables, times, uri]
import fs_gateway

const
  Types = {".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
           ".mjs": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8",
           ".wasm": "application/wasm", ".svg": "image/svg+xml", ".json": "application/json",
           ".png": "image/png", ".ico": "image/x-icon", ".woff2": "font/woff2", ".tar": "application/x-tar",
           ".h": "text/plain; charset=utf-8", ".txt": "text/plain; charset=utf-8", ".md": "text/plain; charset=utf-8",
           ".data": "application/octet-stream"}.toTable
  IdleMs = 30_000
  MaxHeaderLines = 100

var
  host = getEnv("IDE_HOST", "127.0.0.1")
  port = (try: parseInt(getEnv("IDE_PORT", "8471")) except ValueError: 8471)
  webDir = absolutePath(getEnv("IDE_WEB", getAppDir() / ".." / "dist"))
  tlsCert = getEnv("IDE_TLS_CERT")
  tlsKey = getEnv("IDE_TLS_KEY")
  localOpen = getEnv("IDE_FS_LOCAL_OPEN", "0").toLowerAscii in ["1", "true", "yes"]

proc isLoopbackHost(h: string): bool =
  h.toLowerAscii in ["127.0.0.1", "localhost", "::1"]

proc log(msg: string) = echo now().format("yyyy-MM-dd HH:mm:ss"), "  ", msg

proc printHelp() =
  echo "Nim BindWeb WASM IDE Server (Windows & Linux)"
  echo ""
  echo "Usage: ideserve [options]"
  echo "  --host <addr>     Bind address (default: 127.0.0.1)"
  echo "  --port <num>      Port to listen on (default: 8471)"
  echo "  --web <dir>       Path to dist/ folder (default: ../dist)"
  echo "  --dir <path>      Expose a local project folder (repeatable)"
  echo "  --local-open      Skip token prompt on 127.0.0.1 / localhost"
  echo "  --help            Show this message"

proc parseArgs() =
  var i = 1
  while i <= paramCount():
    let a = paramStr(i)
    case a
    of "-h", "--help":
      printHelp()
      quit 0
    of "--host":
      inc i
      if i <= paramCount(): host = paramStr(i)
    of "--port":
      inc i
      if i <= paramCount(): port = parseInt(paramStr(i))
    of "--web":
      inc i
      if i <= paramCount(): webDir = absolutePath(paramStr(i))
    of "--dir":
      inc i
      if i <= paramCount(): addExtraRoot(paramStr(i))
    of "--local-open":
      localOpen = true
    else:
      if dirExists(a): addExtraRoot(a)
    inc i
  if not dirExists(webDir) and dirExists(getCurrentDir() / "dist"):
    webDir = absolutePath(getCurrentDir() / "dist")
  if localOpen and not isLoopbackHost(host):
    log "WARNING: --local-open is ignored because host is not loopback (" & host & "); token auth required."
    localOpen = false

proc send(c: AsyncSocket; code: int; reason: string; headers: seq[(string, string)]; body: string;
          head = false; close = false) {.async.} =
  var s = "HTTP/1.1 " & $code & " " & reason & "\r\n"
  for (k, v) in headers: s.add k & ": " & v & "\r\n"
  s.add "Content-Length: " & $body.len & "\r\n"
  s.add "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n"
  s.add "Content-Security-Policy: frame-ancestors 'self'; object-src 'none'; base-uri 'self'\r\n"
  if tlsCert.len > 0: s.add "Strict-Transport-Security: max-age=31536000\r\n"
  s.add (if close: "Connection: close\r\n" else: "Connection: keep-alive\r\n")
  s.add "\r\n"
  if not head: s.add body
  await c.send(s)

proc serveFile(c: AsyncSocket; meth, path, query: string; headers: Table[string, string]; close: bool) {.async.} =
  var rel = if path == "/" or path == "/index.html": "index.html" else: path[1..^1]
  rel = rel.decodeUrl
  if ".." in rel or rel.startsWith("/") or '\\' in rel or '\0' in rel:
    await c.send(404, "Not Found", @{"Content-Type": "text/plain"}, "Not found\n", meth == "HEAD", close); return
  let file = webDir / rel.replace('/', DirSep)
  let ext = file.splitFile.ext.toLowerAscii
  if not fileExists(file) or not Types.hasKey(ext):
    await c.send(404, "Not Found", @{"Content-Type": "text/plain"}, "Not found\n", meth == "HEAD", close); return
  let info = getFileInfo(file)
  let etag = "\"" & toHex(int64(info.lastWriteTime.toUnix)).toLowerAscii & "-" & toHex(info.size).toLowerAscii & "\""
  let cache = if "v=" in query and rel != "index.html": "public, max-age=31536000, immutable" else: "no-cache"
  var h = @{"Content-Type": Types[ext], "Cache-Control": cache, "ETag": etag}
  if headers.getOrDefault("if-none-match") == etag:
    await c.send(304, "Not Modified", h, "", true, close); return
  await c.send(200, "OK", h, readFile(file), meth == "HEAD", close)

proc handle(c: AsyncSocket) {.async.} =
  try:
    while true:
      let lineFut = c.recvLine()
      if not await withTimeout(lineFut, IdleMs): break
      let line = lineFut.read
      if line.len == 0: break
      let parts = line.strip.split(' ')
      if parts.len < 3: break
      let meth = parts[0].toUpperAscii
      var path = parts[1]
      var query = ""
      let q = path.find('?')
      if q >= 0:
        query = path[q + 1 .. ^1]
        path = path[0..<q]
      var headers: Table[string, string]
      var complete = false
      for _ in 0..<MaxHeaderLines:
        let h = await c.recvLine()
        if h.len == 0: break
        if h == "\r\n": complete = true; break
        let colon = h.find(':')
        if colon > 0: headers[h[0..<colon].strip.toLowerAscii] = h[colon + 1..^1].strip
      if not complete: break
      let close = headers.getOrDefault("connection").toLowerAscii == "close" or parts[2] == "HTTP/1.0"
      let length = (try: parseInt(headers.getOrDefault("content-length", "0")) except ValueError: 0)
      var reqBody = ""
      if length > 0:
        if length > 12_000_000: break
        reqBody = await c.recv(length)
      let secSite = headers.getOrDefault("sec-fetch-site").toLowerAscii
      if path == "/api/fs" and meth == "POST":
        if secSite notin ["", "same-origin", "none"]:
          await c.send(403, "Forbidden", @{"Content-Type": "application/json"}, """{"ok":false,"error":"Cross-site request blocked"}""", false, close)
        else:
          let (code, ans) = handleFs(reqBody, headers.getOrDefault("x-ide-token"), localOpen = localOpen)
          let reason = case code
            of 200: "OK"
            of 400: "Bad Request"
            of 401: "Unauthorized"
            of 403: "Forbidden"
            of 404: "Not Found"
            of 409: "Conflict"
            else: "Internal Server Error"
          await c.send(code, reason, @{"Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"},
                       $ans, false, close)
      elif meth in ["GET", "HEAD"]:
        await c.serveFile(meth, path, query, headers, close)
      else:
        await c.send(405, "Method Not Allowed", @{"Allow": "GET, HEAD, POST", "Content-Type": "text/plain"},
                     "Method not allowed\n", false, close)
      if close: break
  except CatchableError: discard
  try: c.close() except CatchableError: discard

proc main() {.async.} =
  parseArgs()
  let server = newAsyncSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(port), host)
  server.listen()
  when defined(ssl):
    var tls: SslContext = nil
    if tlsCert.len > 0:
      tls = newContext(verifyMode = CVerifyNone, certFile = tlsCert, keyFile = tlsKey)
  else:
    if tlsCert.len > 0: quit "IDE_TLS_CERT set but built without -d:ssl"
  let scheme = if tlsCert.len > 0: "https" else: "http"
  log "Nim BindWeb WASM IDE -> " & scheme & "://" & host & ":" & $port & "  (web: " & webDir & ")"
  let roots = loadRoots()
  if roots.len > 0:
    for r in roots:
      log "  folder [" & r.id & "] " & r.label & " -> " & r.path
  while true:
    let client = await server.accept()
    when defined(ssl):
      if tls != nil:
        try: wrapConnectedSocket(tls, client, handshakeAsServer)
        except CatchableError:
          client.close(); continue
    asyncCheck handle(client)

when isMainModule:
  waitFor main()
