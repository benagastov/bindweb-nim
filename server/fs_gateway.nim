## Local & server folders for the Nim BindWeb WASM IDE (`POST /api/fs`).
##
## Works cross-platform on Windows, Linux, and macOS. Lets the browser IDE open
## real project folders on your machine (or a remote server) instead of its
## IndexedDB browser workspace. The same protocol is implemented for Flask in
## `ide_fs_flask.py`; on a plain static host, `/api/fs` is absent and the IDE
## runs in browser-only mode.
##
## Request: JSON `{"op": ...}` with header `X-IDE-Token: <token>` (or no token
## when started with `--local-open` / `IDE_FS_LOCAL_OPEN=1` on 127.0.0.1).
##   info                          -> {ok, enabled, server, authed, roots?}
##   list    {root}                -> {ok, rows: [{path, dir, size, secret?}], truncated}
##   readAll {root}                -> {ok, files: [{path, text}], truncated}
##   read    {root, path}          -> {ok, text | binary, size}
##   write   {root, path, text}    -> {ok}
##   mkdir   {root, path}          -> {ok}
##   remove  {root, path}          -> {ok, trash}   (moved to trash, never hard-deleted)
##   rename  {root, from, to}      -> {ok}
##
## Folders come from `--dir`, `IDE_FS_DIR`, and/or `IDE_FS_ROOTS` (default
## `workspaces.conf`, lines `id | Label | /absolute/path`). Paths are checked
## after resolving symlinks. Secret-looking files (.env, keys, tokens) are
## listed but never read or overwritten. VCS/cache folders are skipped.

import std/[json, os, strutils, times, algorithm]
when not defined(windows):
  import std/posix
from std/unicode import validateUtf8

type
  FsRoot* = object
    id*, label*, path*: string

const
  SkipDirs = [".git", ".hg", ".svn", "node_modules", ".venv", "venv", "__pycache__", "nimcache",
              ".cache", ".mypy_cache", ".pytest_cache", ".signing", ".ide-trash", ".next", ".gradle"]
  SecretExts = [".pem", ".key", ".p12", ".pfx", ".jks", ".keystore", ".der", ".crt"]
  SecretNames = [".env", ".netrc", ".npmrc", ".pypirc", "id_rsa", "id_ed25519", "id_ecdsa", "credentials",
                 "credentials.json", "auth.json", "cookies.json", "cookies.txt", "secrets.json"]
  MaxTextFile = 1_048_576
  MaxReadAllBytes = 48 * 1_048_576
  MaxListRows = 20_000
  MaxReadAllFiles = 8_000

var extraRoots*: seq[FsRoot]

proc defaultBaseDir(): string =
  let parent = parentDir(getAppDir())
  if fileExists(parent / "workspaces.conf") or dirExists(parent / "dist"): parent
  else: getCurrentDir()

proc rootsFile(): string = getEnv("IDE_FS_ROOTS", defaultBaseDir() / "workspaces.conf")
proc tokenFile(): string = getEnv("IDE_FS_TOKEN_FILE", defaultBaseDir() / "fs.token")
proc trashDir(): string = getEnv("IDE_FS_TRASH", defaultBaseDir() / ".ide-trash")

proc slugifyRootId(p: string; existing: seq[FsRoot]): string =
  let base = extractFilename(p.strip(leading = false, trailing = true, chars = {'/', '\\'})).toLowerAscii
  var s = ""
  for c in base:
    if c in {'a'..'z', '0'..'9', '-', '_'}: s.add c
    elif c in {' ', '.'}: s.add '-'
  s = s.strip(chars = {'-'})
  if s.len == 0: s = "project"
  var cand = s
  var n = 2
  while true:
    var clash = false
    for r in existing:
      if r.id == cand: clash = true; break
    if not clash: return cand
    cand = s & "-" & $n
    inc n

proc addExtraRoot*(dirPath: string; label = "") =
  let absPath = absolutePath(dirPath)
  if not dirExists(absPath): return
  for r in extraRoots:
    if r.path == absPath: return
  let id = slugifyRootId(absPath, extraRoots)
  let lbl = if label.len > 0: label else: extractFilename(absPath.strip(leading = false, trailing = true, chars = {'/', '\\'}))
  extraRoots.add FsRoot(id: id, label: (if lbl.len > 0: lbl else: id), path: absPath)

proc loadRoots*(): seq[FsRoot] =
  for r in extraRoots:
    if dirExists(r.path): result.add r
  let envDir = getEnv("IDE_FS_DIR").strip
  if envDir.len > 0:
    let absDir = absolutePath(envDir)
    if dirExists(absDir):
      var seen = false
      for r in result:
        if r.path == absDir: seen = true; break
      if not seen:
        let id = slugifyRootId(absDir, result)
        let lbl = extractFilename(absDir.strip(leading = false, trailing = true, chars = {'/', '\\'}))
        result.add FsRoot(id: id, label: (if lbl.len > 0: lbl else: id), path: absDir)
  let f = rootsFile()
  if not fileExists(f): return
  for raw in readFile(f).splitLines:
    let line = raw.strip
    if line.len == 0 or line.startsWith("#"): continue
    let parts = line.split('|')
    if parts.len < 3: continue
    let r = FsRoot(id: parts[0].strip, label: parts[1].strip, path: parts[2 .. ^1].join("|").strip)
    if r.id.len == 0 or not r.path.isAbsolute or not dirExists(r.path): continue
    var dup = false
    for x in result:
      if x.id == r.id: dup = true; break
    if not dup: result.add r

proc loadToken(): string =
  try: readFile(tokenFile()).strip except CatchableError: ""

proc sameToken(a, b: string): bool =
  ## Constant time for equal lengths.
  if a.len != b.len or a.len < 16: return false
  var diff = 0
  for i in 0 ..< a.len: diff = diff or (ord(a[i]) xor ord(b[i]))
  diff == 0

proc isSecret*(rel: string): bool =
  let name = rel.extractFilename.toLowerAscii
  let ext = name.splitFile.ext
  if ext in SecretExts: return true
  if name in SecretNames or name.startsWith(".env.") or name.startsWith("id_rsa") or name.startsWith("id_ed25519"): return true
  if name.endsWith(".token") or name == "token" or name.contains("secret"): return true
  if name.contains("private_key") or name.contains("private-key") or name.contains("privatekey"): return true
  if name.endsWith(".key.json") or name.endsWith("-key.json") or name.endsWith("_key.json"): return true
  false

const
  TokenPrefixes = [("xoxb-", 12), ("xoxp-", 12), ("xoxa-", 12), ("xoxr-", 12), ("xoxs-", 12), ("xoxc-", 12),
                   ("xoxd-", 12), ("xapp-", 12), ("sk-or-v1-", 20), ("sk-ant-", 20), ("sk-proj-", 20),
                   ("ghp_", 20), ("gho_", 20), ("ghs_", 20), ("github_pat_", 20), ("glpat-", 16), ("AIza", 30),
                   ("AKIA", 16)]
  SecretKeys = ["authtoken", "auth_token", "access_token", "accesstoken", "refresh_token", "refreshtoken",
                "password", "passwd", "api_key", "apikey", "client_secret", "secret", "ct0", "cookie",
                "cookies", "token", "bearer", "session_token", "private_key"]

proc tokenChar(c: char): bool = c in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', '/', '+', '=', ':', '%'}

const DummyWords = ["your", "example", "placeholder", "changeme", "dummy", "fake", "sandbox", "secret", "private",
                    "test", "sample", "xxxx", "here", "redacted", "<", "${", "...", "replace", "insert"]

proc plausibleSecret(v: string): bool =
  ## A value that looks like a real credential: letters and digits, not a
  ## placeholder ("your_api_key_here", "xoxc-sandbox-…"), not a path.
  if v.len < 12 or v[0] in {'/', '~', '$', '.', '<'}: return false
  var letters, digits = false
  for c in v:
    if c in {'0'..'9'}: digits = true
    elif c in {'a'..'z', 'A'..'Z'}: letters = true
  if not (letters and digits): return false
  let low = v.toLowerAscii
  for w in DummyWords:
    if w in low: return false
  true

proc holdsSecret*(text: string): bool =
  ## Credential values in a file's text: private keys, provider tokens, and
  ## `"authToken": "<long value>"` / `API_TOKEN=<long value>` fields. Code
  ## that only names such fields is not caught (the value must be there).
  var pk = text.find("-----BEGIN ")
  while pk >= 0:
    # A PEM block: "-----BEGIN … PRIVATE KEY-----", a line break, then base64.
    let e = text.find("PRIVATE KEY-----", pk)
    if e > pk and e - pk < 40 and '\n' notin text[pk ..< e]:
      var j = e + 16
      while j < text.len and text[j] in {'\r', '\n'}: inc j
      var n = 0
      while j + n < text.len and text[j + n] in {'A'..'Z', 'a'..'z', '0'..'9', '+', '/', '='}: inc n
      if j > e + 16 and n >= 40: return true
    pk = text.find("-----BEGIN ", pk + 1)
  for (pre, minTail) in TokenPrefixes:
    var at = text.find(pre)
    while at >= 0:
      var j = at + pre.len
      while j < text.len and tokenChar(text[j]): inc j
      let before = if at > 0: text[at - 1] else: ' '
      if j - at - pre.len >= minTail and not (before in {'a'..'z', 'A'..'Z', '0'..'9'}) and
          plausibleSecret(text[at ..< j]): return true
      at = text.find(pre, at + 1)
  # "key": "value"  (JSON, also key: 'value' in YAML/JS)
  var i = 0
  let low = text.toLowerAscii
  while i < low.len:
    let q = low.find('"', i)
    if q < 0: break
    let q2 = low.find('"', q + 1)
    if q2 < 0: break
    let key = low[q + 1 ..< q2]
    if key in SecretKeys:
      var j = q2 + 1
      while j < low.len and low[j] in {' ', '\t'}: inc j
      if j < low.len and low[j] == ':':
        inc j
        while j < low.len and low[j] in {' ', '\t'}: inc j
        if j < low.len and low[j] in {'"', '\''}:
          let quote = low[j]
          var k = j + 1
          while k < low.len and tokenChar(text[k]): inc k
          if k < low.len and low[k] == quote and k - j - 1 >= 20 and plausibleSecret(text[j + 1 ..< k]): return true
    i = q2 + 1
  # ENV_STYLE_TOKEN=value lines
  for line in text.splitLines:
    let eq = line.find('=')
    if eq <= 0: continue
    var name = line[0 ..< eq].strip
    if name.startsWith("export "): name = name[7 .. ^1].strip
    if name.len == 0 or not name.allCharsInSet({'A'..'Z', '0'..'9', '_'}): continue
    if not (name.contains("TOKEN") or name.contains("SECRET") or name.contains("PASSWORD") or
            name.contains("API_KEY") or name.endsWith("_KEY")): continue
    var v = line[eq + 1 .. ^1].strip.strip(chars = {'"', '\''})
    if v.len >= 20 and v.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', '/', '+', '=', ':'}) and plausibleSecret(v): return true
  false

proc skipDir(name: string): bool =
  ## Version control, dependencies and build caches (nimcache, .build, testcache, cli-cache…).
  let n = name.toLowerAscii
  n in SkipDirs or n.startsWith("nimcache") or n.endsWith("cache") or n.startsWith(".build")

proc cleanRel(rel: string): string =
  ## A project-relative path, or raises.
  var r = rel.strip.replace('\\', '/')
  while r.startsWith("./"): r = r[2 .. ^1]
  r = r.strip(chars = {'/'})
  if r.len == 0 or '\0' in r: raise newException(ValueError, "bad path")
  for part in r.split('/'):
    if part in ["", ".", ".."]: raise newException(ValueError, "bad path")
    if skipDir(part): raise newException(ValueError, "this folder is not opened in the IDE: " & part)
  r

proc realOf(p: string): string =
  ## realpath of p, or of its nearest existing parent with the rest appended.
  var head = p
  var tail: seq[string]
  while not (fileExists(head) or dirExists(head) or symlinkExists(head)):
    let (parent, name) = head.splitPath
    if parent == head or parent.len == 0: break
    tail.insert(name, 0)
    head = parent
  result = try: expandFilename(head) except OSError: head
  for t in tail: result = result / t

proc normPathCmp(p: string): string =
  result = p.replace('\\', '/').strip(leading = false, trailing = true, chars = {'/'})
  when defined(windows):
    result = result.toLowerAscii

proc inside(child, root: string): bool =
  let c = normPathCmp(child)
  let r = normPathCmp(root)
  c == r or c.startsWith(r & "/")

proc resolve(root: FsRoot; rel: string): (string, string) =
  ## (relative, absolute) for a path inside the root, symlinks resolved.
  let r = cleanRel(rel)
  let base = expandFilename(root.path)
  let abs = base / r.replace('/', DirSep)
  let real = realOf(abs)
  if not inside(real, base): raise newException(ValueError, "path leaves the folder")
  (r, abs)

proc looksBinary(data: string): bool =
  ## NUL bytes or not UTF-8: the editor takes UTF-8 text only.
  let n = min(data.len, 8192)
  for i in 0 ..< n:
    if data[i] == '\0': return true
  validateUtf8(data) >= 0

proc ownLike(path, parent: string; mode: int) =
  ## Preserve parent folder ownership on POSIX; no-op on Windows.
  when not defined(windows):
    var st: Stat
    if stat(parent.cstring, st) == 0:
      discard chown(path.cstring, st.st_uid, st.st_gid)
    discard chmod(path.cstring, Mode(mode))
  else:
    discard path; discard parent; discard mode

proc walk(root: FsRoot; withText: bool): JsonNode =
  let base = expandFilename(root.path)
  var rows = newJArray()
  var texts = newJArray()
  var truncated = false
  var budget = MaxReadAllBytes
  var stack = @[""]
  var count = 0
  while stack.len > 0 and not truncated:
    let relDir = stack.pop()
    var entries: seq[(PathComponent, string)]
    try:
      for kind, p in walkDir(if relDir.len > 0: base / relDir else: base, relative = true):
        entries.add (kind, p)
    except OSError: continue
    entries.sort(proc(a, b: (PathComponent, string)): int = cmp(b[1].toLowerAscii, a[1].toLowerAscii))
    for (kind, name) in entries:
      let rel = if relDir.len > 0: relDir & "/" & name else: name
      let abs = base / rel
      var isDir = kind == pcDir
      if kind == pcLinkToDir or kind == pcLinkToFile:
        # A link is shown only when it stays inside the folder.
        let real = realOf(abs)
        if not inside(real, base): continue
        isDir = dirExists(real)
        if isDir: continue      # no following links into loops
      if isDir:
        if skipDir(name): continue
        rows.add %*{"path": rel, "dir": true, "size": 0}
        stack.add rel
      else:
        var size = 0
        try: size = int(getFileSize(abs)) except OSError: discard
        var secret = isSecret(rel)
        var row = %*{"path": rel, "dir": false, "size": size}
        if not secret and size < MaxTextFile:
          # Every small file is read: one holding a credential is marked secret even in `list`.
          var data = ""
          try: data = readFile(abs)
          except IOError, OSError: discard
          if not looksBinary(data):
            if holdsSecret(data): secret = true
            elif withText and texts.len < MaxReadAllFiles:
              if data.len > budget: truncated = true
              else:
                texts.add %*{"path": rel, "text": data}
                budget -= data.len
        if secret: row["secret"] = %true
        rows.add row
      inc count
      if count >= MaxListRows:
        truncated = true; break
  if withText: %*{"ok": true, "files": texts, "rows": rows, "truncated": truncated}
  else: %*{"ok": true, "rows": rows, "truncated": truncated}

proc fail(msg: string): JsonNode = %*{"ok": false, "error": msg}

proc findRoot(roots: seq[FsRoot]; id: string): FsRoot =
  for r in roots:
    if r.id == id: return r
  raise newException(ValueError, "unknown server folder: " & id)

proc handleFs*(body, token: string; localOpen = false): (int, JsonNode) =
  ## The HTTP status and the JSON answer for one /api/fs request.
  var req: JsonNode
  try: req = parseJson(body)
  except CatchableError: return (400, fail("bad JSON"))
  if req.kind != JObject: return (400, fail("bad JSON"))
  let op = req{"op"}.getStr
  let want = loadToken()
  let enabled = localOpen or want.len >= 16
  let authed = localOpen or (want.len >= 16 and sameToken(token, want))
  if op == "info":
    var ans = %*{"ok": true, "enabled": enabled, "server": "ideserve", "authed": authed,
                 "via": (if localOpen: "local" elif authed: "token" else: ""),
                 "tokenHint": tokenFile()}
    if authed:
      let roots = newJArray()
      for r in loadRoots(): roots.add %*{"id": r.id, "label": r.label, "path": r.path}
      ans["roots"] = roots
    return (200, ans)
  if not enabled: return (404, fail("server folders are not enabled on this server"))
  if not authed: return (401, fail("wrong or missing access token"))
  try:
    let root = findRoot(loadRoots(), req{"root"}.getStr)
    case op
    of "list": return (200, walk(root, false))
    of "readAll": return (200, walk(root, true))
    of "read":
      let (rel, abs) = resolve(root, req{"path"}.getStr)
      if isSecret(rel): return (403, fail("this file looks like a secret; the IDE does not open it"))
      if not fileExists(abs): return (404, fail("not found"))
      let size = int(getFileSize(abs))
      if size > 8 * MaxTextFile: return (200, %*{"ok": true, "binary": true, "size": size})
      let data = readFile(abs)
      if looksBinary(data): return (200, %*{"ok": true, "binary": true, "size": size})
      if holdsSecret(data): return (403, fail("this file holds a key or token; the IDE does not open it"))
      return (200, %*{"ok": true, "text": data, "size": size})
    of "write":
      let (rel, abs) = resolve(root, req{"path"}.getStr)
      if isSecret(rel): return (403, fail("this file looks like a secret; the IDE does not write it"))
      if dirExists(abs): return (409, fail("a folder has that name"))
      let isNew = not fileExists(abs)
      if not isNew:
        let old = try: readFile(abs) except IOError, OSError: ""
        if old.len < 8 * MaxTextFile and not looksBinary(old) and holdsSecret(old):
          return (403, fail("this file holds a key or token; the IDE does not overwrite it"))
      let parent = abs.parentDir
      if not dirExists(parent):
        var made: seq[string]
        var d = parent
        while not dirExists(d):
          made.insert(d, 0)
          d = d.parentDir
        for m in made:
          createDir(m)
          ownLike(m, m.parentDir, 0o755)
      writeFile(abs, req{"text"}.getStr)
      if isNew: ownLike(abs, parent, 0o644)
      return (200, %*{"ok": true})
    of "mkdir":
      let (_, abs) = resolve(root, req{"path"}.getStr)
      if not dirExists(abs):
        var made: seq[string]
        var d = abs
        while not dirExists(d):
          made.insert(d, 0)
          d = d.parentDir
        for m in made:
          createDir(m)
          ownLike(m, m.parentDir, 0o755)
      return (200, %*{"ok": true})
    of "remove":
      let (rel, abs) = resolve(root, req{"path"}.getStr)
      if not (fileExists(abs) or dirExists(abs)): return (404, fail("not found"))
      let dest = trashDir() / (now().format("yyyyMMdd-HHmmss") & "-" & root.id) / rel
      createDir(dest.parentDir)
      if dirExists(abs): moveDir(abs, dest) else: moveFile(abs, dest)
      return (200, %*{"ok": true, "trash": dest})
    of "rename":
      let (relA, a) = resolve(root, req{"from"}.getStr)
      let (relB, b) = resolve(root, req{"to"}.getStr)
      if isSecret(relA) or isSecret(relB): return (403, fail("secret-looking files are not renamed from the IDE"))
      if not (fileExists(a) or dirExists(a)): return (404, fail("not found"))
      if fileExists(b) or dirExists(b): return (409, fail("the target exists"))
      if not dirExists(b.parentDir):
        createDir(b.parentDir)
        ownLike(b.parentDir, b.parentDir.parentDir, 0o755)
      if dirExists(a): moveDir(a, b) else: moveFile(a, b)
      return (200, %*{"ok": true})
    else: return (400, fail("unknown op: " & op))
  except ValueError as e: return (400, fail(e.msg))
  except CatchableError as e: return (500, fail(e.msg))
