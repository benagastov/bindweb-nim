## The project: its files (loaded once from the project folder in
## IndexedDB, kept in memory for indexing and search), the libraries the
## compiler sees (Nim's standard library, bindweb, installed libraries),
## and code insight across them: resolving imports, finding declarations
## and usages, renaming, searching text.

import std/[tables, strutils, json, algorithm, sets]
import dom, state, lexer, symbols, textbuf

type
  Usage* = object
    path*: string
    line*, col*, len*: int
    text*: string            ## the line, for the result list
    write*: bool             ## assigned or declared here

  Target* = object
    path*: string
    sym*: Sym

var
  projectLoaded* = false
  libLoading = initHashSet[string]()
  onLibLoaded*: proc()            ## repaint/refresh when a library file arrives
  libsListed = false

# ----------------------------------------------------------- loading --

proc loadProject*(done: proc()) =
  ## Lists the project folder and loads every text file under 1 MB.
  tc("list", "workspace", proc(rows: JsonNode) =
    var next = initOrderedTable[string, FileEntry]()
    if rows.kind == JArray:
      for r in rows:
        let p = r["path"].getStr
        var e = FileEntry(dir: r["dir"].getBool, size: r["size"].getInt, symsVersion: -1, secret: r{"secret"}.getBool)
        if files.hasKey(p) and files[p].loaded:
          e.text = files[p].text; e.loaded = true; e.binary = files[p].binary
        next[p] = e
    tc("readAll", "workspace", proc(all: JsonNode) =
      if all.kind == JArray:
        for f in all:
          let p = f["path"].getStr
          if next.hasKey(p):
            next[p].text = f["text"].getStr
            next[p].loaded = true
      for p, e in next.mpairs:
        if not e.dir and not e.loaded: e.binary = true
      files = next
      var sortedKeys: seq[string]
      for k in files.keys: sortedKeys.add k
      sortedKeys.sort(proc(a, b: string): int =
        # Folders before files at each level, then by name.
        cmp(a.toLowerAscii, b.toLowerAscii))
      var sorted = initOrderedTable[string, FileEntry]()
      for k in sortedKeys: sorted[k] = files[k]
      files = sorted
      projectLoaded = true
      if done != nil: done()))

proc listLibraries*(done: proc()) =
  if libsListed:
    if done != nil: done()
    return
  tc("libList", proc(rows: JsonNode) =
    libFiles.setLen(0)
    if rows.kind == JArray:
      for r in rows: libFiles.add r.getStr
    libsListed = true
    if done != nil: done())

proc loadLib*(path: string, done: proc() = nil) =
  if libTexts.hasKey(path):
    if done != nil: done()
    return
  if path in libLoading: return
  libLoading.incl path
  tc("libRead", path, proc(j: JsonNode) =
    libLoading.excl path
    if j{"ok"}.getBool:
      libTexts[path] = FileEntry(text: j["text"].getStr, loaded: true, symsVersion: -1)
      if done != nil: done()
      if onLibLoaded != nil: onLibLoaded())

proc readLibText*(path: string, done: proc(text: string; ok: bool)) =
  ## A library file's text; unlike loadLib, `done` is always called (ok=false when missing).
  if libTexts.hasKey(path):
    done(libTexts[path].text, true); return
  tc("libRead", path, proc(j: JsonNode) =
    if j{"ok"}.getBool:
      if not libTexts.hasKey(path):
        libTexts[path] = FileEntry(text: j["text"].getStr, loaded: true, symsVersion: -1)
      done(libTexts[path].text, true)
    else: done("", false))

proc writeProjectFile*(path, text: string, done: proc(ok: bool) = nil) =
  tc("write", "workspace", path, text, proc(j: JsonNode) =
    let ok = j{"ok"}.getBool
    if ok:
      var e = files.getOrDefault(path, FileEntry(symsVersion: -1))
      e.text = text; e.loaded = true; e.binary = false; e.size = text.len; e.symsVersion = -1
      files[path] = e
    if done != nil: done(ok))

# ------------------------------------------------------------ imports --

const StdDirs = ["/nim/lib/std/", "/nim/lib/pure/", "/nim/lib/pure/collections/", "/nim/lib/core/",
                 "/nim/lib/pure/concurrency/", "/nim/lib/impure/", "/nim/lib/"]

proc libHas(p: string): bool =
  # libFiles is sorted; a binary search keeps this cheap.
  libFiles.binarySearch(p) >= 0

proc resolveImport*(fromPath, name: string): string =
  ## The file an `import name` in `fromPath` means, or "".
  var n = name.strip.strip(chars = {'"'})
  if n.len == 0: return ""
  if not n.endsWith(".nim"): n.add ".nim"
  let base = dirName(fromPath)
  if not isLib(fromPath):
    var rel = if base.len > 0: base & "/" & n else: n
    # Normalise ./ and ../
    var parts: seq[string]
    for p in rel.split('/'):
      if p == "." or p.len == 0: continue
      if p == "..":
        if parts.len > 0: parts.setLen(parts.len - 1)
      else: parts.add p
    rel = parts.join("/")
    if files.hasKey(rel): return rel
    if files.hasKey(n): return n
  else:
    let rel = base & "/" & n
    if libHas(rel): return rel
  if n.startsWith("std/"):
    let short = n[4 .. ^1]
    for d in StdDirs:
      if libHas(d & short): return d & short
  if n.startsWith("pkg/"): n = n[4 .. ^1]
  for d in StdDirs:
    if libHas(d & n): return d & n
  if libHas("/bindweb/" & n): return "/bindweb/" & n
  for p in libFiles:
    if p.startsWith("/libs/") and (p.endsWith("/" & n)): return p
  ""

proc importedFiles*(path: string): seq[string] =
  ## The files `path` imports and includes (resolved), then system.
  let fs = symsOf(path)
  for name in fs.imports & fs.includes:
    let r = resolveImport(path, name)
    if r.len > 0 and r notin result: result.add r
  if fs.lang == langNim:
    for s in ["/nim/lib/system.nim"]:
      if libHas(s) and s notin result: result.add s

proc systemParts*(): seq[string] =
  ## system.nim includes most of its body from lib/system/*.nim.
  for p in libFiles:
    if p.startsWith("/nim/lib/system/") and p.endsWith(".nim") and p.count('/') == 4: result.add p

proc preloadFor*(path: string) =
  ## Loads the libraries a file uses, so insight can see them.
  if langFor(path) != langNim: return
  listLibraries(proc() =
    for p in importedFiles(path):
      if isLib(p): loadLib(p)
    loadLib("/nim/lib/system.nim"))

# ------------------------------------------------------------ lookups --

proc wordAt*(line: string, col: int): (int, int) =
  ## The identifier around `col` as [a, b), or (col, col).
  var a = min(col, line.len)
  var b = a
  while a > 0 and isWordChar(line[a - 1]): dec a
  while b < line.len and isWordChar(line[b]): inc b
  if a < b and line[a] in {'0'..'9'}: return (col, col)
  (a, b)

proc scopeOk(s: Sym, line: int): bool = line >= s.scopeFrom and line <= s.scopeTo

proc findDecls*(path: string, line, col: int, name: string, member = false): seq[Target] =
  ## Declarations `name` (as typed at line/col of path) may refer to, best first.
  let lang = langFor(path)
  let norm = normalizeIdent(lang, name)
  let fs = symsOf(path)
  # Locals and this file's own declarations, innermost scope first.
  var best: seq[(int, Sym)]
  for s in fs.syms:
    if s.norm != norm: continue
    if member and s.kind notin {skField, skProc, skFunc, skMethod, skTemplate, skMacro, skIterator, skConverter}: continue
    if s.scopeTo != high(int):
      if not scopeOk(s, line) or (s.kind notin {skParam} and s.line > line): continue
      best.add (s.scopeTo - s.scopeFrom, s)
    else:
      best.add (high(int), s)
  best.sort(proc(a, b: (int, Sym)): int = cmp(a[0], b[0]))
  for (_, s) in best: result.add Target(path: path, sym: s)
  if result.len > 0 and result[0].sym.scopeTo != high(int): return @[result[0]]
  # Imported modules, then system, then the whole project.
  var seen = initHashSet[string]()
  seen.incl path
  var order = importedFiles(path)
  if lang == langNim:
    for p in systemParts(): order.add p
  for p in files.keys:
    if not files[p].dir and langFor(p) == lang: order.add p
  for p in order:
    if p in seen: continue
    seen.incl p
    if isLib(p) and not libTexts.hasKey(p): continue
    for s in symsOf(p).syms:
      if s.norm == norm and s.scopeTo == high(int):
        if member and s.kind notin {skField, skProc, skFunc, skMethod, skTemplate, skMacro, skIterator, skConverter}: continue
        result.add Target(path: p, sym: s)

proc identAt*(d: Doc, p: Pos): (string, int, int, bool) =
  ## The identifier at a position: (name, start, stop, after a dot).
  let line = d.buf.lines[p.line]
  var (a, b) = wordAt(line, p.col)
  if a == b and p.col > 0:
    (a, b) = wordAt(line, p.col - 1)
  if a == b: return ("", 0, 0, false)
  var k = a - 1
  while k >= 0 and line[k] == ' ': dec k
  (line[a ..< b], a, b, k >= 0 and line[k] == '.')

proc tokenKindAt*(d: Doc, p: Pos): TokKind =
  ## The lexer's kind of the token at `p` (comments and strings are no code).
  var toks: seq[Token]
  let st = if p.line < d.lexStates.len and p.line < d.lexValid: d.lexStates[p.line] else: 0
  discard lexLine(d.lang, d.buf.lines[p.line], st, toks)
  for t in toks:
    if p.col >= t.start and p.col < t.start + t.len: return t.kind
    if p.col == t.start + t.len and t.kind in {tkIdent, tkFunction, tkType, tkBuiltin, tkKeyword}: return t.kind
  tkText

proc usagesIn*(path, text: string, lang: Lang, norm: string, into: var seq[Usage]) =
  var toks: seq[Token]
  var state: LexState = 0
  var ln = 0
  for line in text.split('\n'):
    toks.setLen(0)
    state = lexLine(lang, line, state, toks)
    for t in toks:
      if t.kind in {tkIdent, tkFunction, tkType, tkBuiltin, tkBacktick, tkPragma, tkPreproc}:
        var w = line[t.start ..< t.start + t.len]
        if normalizeIdent(lang, w) == norm:
          var after = t.start + t.len
          while after < line.len and line[after] in {' ', '*'}: inc after
          let write = after < line.len and line[after] == '=' and (after + 1 >= line.len or line[after + 1] != '=')
          into.add Usage(path: path, line: ln, col: t.start, len: t.len, text: line, write: write)
    inc ln

proc findUsages*(name: string, lang: Lang, scopePath = "", scopeFrom = 0, scopeTo = high(int)): seq[Usage] =
  ## Every use of `name` in the project (or in one scope of one file).
  let norm = normalizeIdent(lang, name)
  if scopePath.len > 0:
    var all: seq[Usage]
    usagesIn(scopePath, textOf(scopePath), lang, norm, all)
    for u in all:
      if u.line >= scopeFrom and u.line <= scopeTo: result.add u
    return
  for p, e in files:
    if e.dir or e.binary or langFor(p) != lang: continue
    usagesIn(p, textOf(p), lang, norm, result)
  for d in docs:
    if isLib(d.path) and d.lang == lang: usagesIn(d.path, d.buf.text, lang, norm, result)

# --------------------------------------------------------------- search --

type TextHit* = object
  path*: string
  line*, col*, len*: int
  text*: string

proc isWordBoundary(s: string, a, b: int): bool =
  (a == 0 or not isWordChar(s[a - 1])) and (b >= s.len or not isWordChar(s[b]))

proc searchText*(text, query: string, matchCase, wholeWords: bool, path: string, into: var seq[TextHit], limit = 5000) =
  if query.len == 0: return
  let q = if matchCase: query else: query.toLowerAscii
  var ln = 0
  for line in text.split('\n'):
    let hay = if matchCase: line else: line.toLowerAscii
    var at = 0
    while true:
      let i = hay.find(q, at)
      if i < 0: break
      if not wholeWords or isWordBoundary(line, i, i + q.len):
        into.add TextHit(path: path, line: ln, col: i, len: q.len, text: line)
        if into.len >= limit: return
      at = i + max(1, q.len)
    inc ln

proc projectTextFiles*(): seq[string] =
  for p, e in files:
    if not e.dir and not e.binary: result.add p

proc todoItems*(): seq[TextHit] =
  ## TODO and FIXME comments in the project.
  for p in projectTextFiles():
    let lang = langFor(p)
    if lang == langText: continue
    var toks: seq[Token]
    var state: LexState = 0
    var ln = 0
    for line in textOf(p).split('\n'):
      toks.setLen(0)
      state = lexLine(lang, line, state, toks)
      for t in toks:
        if t.kind == tkTodo:
          result.add TextHit(path: p, line: ln, col: t.start, len: t.len, text: line[t.start .. ^1].strip)
      inc ln

# ------------------------------------------------------- compiler output --

proc parseCompilerOutput*(raw: string): seq[Problem] =
  ## "/workspace/main.nim(4, 10) Error: undeclared identifier: 'foo'"
  ## and C's "file.c:12:5: error: ...".
  var seen = initHashSet[string]()
  for line0 in raw.split('\n'):
    let line = line0.strip
    var p: Problem
    let paren = line.find(".nim(")
    if paren > 0:
      let close = line.find(')', paren)
      let colon = line.find(' ', close)
      if close < 0 or colon < 0: continue
      var path = line[0 .. paren + 3]
      let pos = line[paren + 5 ..< close].split(',')
      if pos.len < 2: continue
      try:
        p.line = parseInt(pos[0].strip) - 1
        p.col = parseInt(pos[1].strip) - 1
      except ValueError: continue
      let rest = line[colon + 1 .. ^1]
      if rest.startsWith("Error:"): p.severity = sevError; p.message = rest[6 .. ^1].strip
      elif rest.startsWith("Warning:"): p.severity = sevWarning; p.message = rest[8 .. ^1].strip
      elif rest.startsWith("Hint:"): p.severity = sevHint; p.message = rest[5 .. ^1].strip
      else: continue
      path = path.replace('\\', '/')
      if path.startsWith("/workspace/"): path = path[11 .. ^1]
      elif path.startsWith("/project/"): path = path[9 .. ^1]
      elif path.startsWith("/work/"): path = path[6 .. ^1]
      if not path.startsWith("/"):
        var segs: seq[string]
        for seg in path.split('/'):
          if seg.len == 0 or seg == ".": continue
          if seg == "..":
            if segs.len > 0: discard segs.pop()
          else: segs.add seg
        path = segs.join("/")
      p.path = path
    else:
      # C diagnostics: path:line:col: error: message
      let parts = line.split(':', 4)
      if parts.len < 5: continue
      let sev = parts[3].strip
      if sev notin ["error", "warning"]: continue
      try:
        p.line = parseInt(parts[1]) - 1
        p.col = parseInt(parts[2]) - 1
      except ValueError: continue
      p.path = parts[0]
      p.severity = if sev == "error": sevError else: sevWarning
      p.message = parts[4].strip
    let key = p.path & ":" & $p.line & ":" & $p.col & p.message
    if key in seen: continue
    seen.incl key
    result.add p
