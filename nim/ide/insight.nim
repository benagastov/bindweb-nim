## Code insight on top of the symbol index: completion, quick
## documentation, parameter info and the icons for each kind of symbol.

import std/[strutils, sets, algorithm, tables]
import state, lexer, symbols, project, fuzzy, textbuf, popups

proc symIcon*(k: SymKind): string =
  case k
  of skProc, skFunc, skConverter, skFunction: "nodes/function"
  of skMethod: "nodes/method"
  of skIterator: "nodes/method"
  of skTemplate, skMacro, skDefine: "nodes/template"
  of skType, skTypedef: "nodes/type"
  of skObject, skStruct: "nodes/class"
  of skEnum: "nodes/enum"
  of skField: "nodes/field"
  of skEnumMember, skConst: "nodes/constant"
  of skLet, skVar: "nodes/variable"
  of skParam: "nodes/parameter"

proc moduleName*(path: string): string =
  var b = path
  let i = b.rfind('/')
  if i >= 0: b = b[i + 1 .. ^1]
  if b.endsWith(".nim"): b = b[0 .. ^5]
  b

proc paramsPart*(sig0: string): string =
  ## "proc foo*(a: int; b = 2): string" -> "(a: int; b = 2): string"
  var sig = sig0
  let hash = sig.find(" #")
  if hash > 0: sig = sig[0 ..< hash].strip
  let open = sig.find('(')
  if open < 0:
    let colon = sig.find(':')
    return if colon >= 0: sig[colon .. ^1] else: ""
  var depth = 0
  for i in open ..< sig.len:
    if sig[i] == '(': inc depth
    elif sig[i] == ')':
      dec depth
      if depth == 0:
        var rest = sig[i + 1 .. ^1]
        let brace = rest.find("{.")
        if brace >= 0: rest = rest[0 ..< brace]
        return sig[open .. i] & rest.strip(trailing = true)
  sig[open .. ^1]

type Candidate* = object
  name*: string
  kind*: SymKind
  keyword*: bool
  path*: string
  sig*: string
  rank*: int           ## lower first: locals, file, imports, system, project
  score*: int
  hits*: seq[int]

proc prefixAt*(d: Doc, p: Pos): (int, bool) =
  ## Where the identifier being typed starts, and whether it follows a dot.
  let line = d.buf.lines[p.line]
  var a = p.col
  while a > 0 and isWordChar(line[a - 1]): dec a
  var k = a - 1
  while k >= 0 and line[k] == ' ': dec k
  (a, k >= 0 and line[k] == '.')

proc completions*(d: Doc, p: Pos): seq[Candidate] =
  let (a, member) = d.prefixAt(p)
  let prefix = d.buf.lines[p.line][a ..< p.col]
  var seen = initHashSet[string]()
  var all: seq[Candidate]
  proc consider(c: Candidate) =
    let key = normalizeIdent(d.lang, c.name) & "|" & $c.kind
    if key in seen: return
    if prefix.len > 0:
      let m = fuzzyMatch(prefix, c.name, strict = true)
      if not m.ok: return
      # The typed letters must start the name or a hump in it.
      if m.hits.len > 0 and toLowerAscii(c.name[m.hits[0]]) != toLowerAscii(prefix[0]): return
      var cc = c
      cc.score = m.score
      cc.hits = m.hits
      seen.incl key
      all.add cc
    else:
      seen.incl key
      all.add c
  d.ensureSyms()
  let memberKinds = {skField, skProc, skFunc, skMethod, skTemplate, skMacro, skIterator, skConverter}
  # Locals in scope and this file.
  for s in d.syms.syms:
    if member and s.kind notin memberKinds: continue
    if s.scopeTo != high(int):
      if p.line < s.scopeFrom or p.line > s.scopeTo: continue
      if s.kind != skParam and s.line > p.line: continue
      if s.line == p.line and s.col <= p.col and s.col + s.name.len >= p.col: continue
      consider Candidate(name: s.name, kind: s.kind, path: d.path, sig: s.signature, rank: 0)
    else:
      if s.line == p.line and s.col + s.name.len == p.col: continue
      consider Candidate(name: s.name, kind: s.kind, path: d.path, sig: s.signature, rank: 1)
  # Imports and system.
  var visited = initHashSet[string]()
  visited.incl d.path
  var order = importedFiles(d.path)
  if d.lang == langNim:
    for sp in systemParts(): order.add sp
  for f in order:
    if f in visited: continue
    visited.incl f
    if isLib(f) and not libTexts.hasKey(f): continue
    let rank = if f.startsWith("/nim/lib/system"): 3 else: 2
    for s in symsOf(f).syms:
      if s.scopeTo != high(int): continue
      if member and s.kind notin memberKinds: continue
      if isLib(f) and not s.exported and d.lang == langNim: continue
      consider Candidate(name: s.name, kind: s.kind, path: f, sig: s.signature, rank: rank)
  # Keywords and builtins.
  if not member:
    let words = if d.lang == langNim: nimKeywords else: cKeywords
    for w in words:
      consider Candidate(name: w, keyword: true, rank: 4)
    if d.lang == langNim:
      for w in nimTypes: consider Candidate(name: w, kind: skType, keyword: true, rank: 4)
    else:
      for w in cTypeNames: consider Candidate(name: w, kind: skType, keyword: true, rank: 4)
  # The rest of the project (exported names).
  if prefix.len >= 2:
    for f, e in files:
      if e.dir or e.binary or f in visited or langFor(f) != d.lang: continue
      for s in symsOf(f).syms:
        if s.scopeTo != high(int) or not (s.exported or d.lang == langC): continue
        if member and s.kind notin memberKinds: continue
        consider Candidate(name: s.name, kind: s.kind, path: f, sig: s.signature, rank: 5)
  all.sort(proc(x, y: Candidate): int =
    let xs = (if x.name.startsWith(prefix): 40 else: 0) + x.score - x.rank * 6
    let ys = (if y.name.startsWith(prefix): 40 else: 0) + y.score - y.rank * 6
    if xs != ys: return cmp(ys, xs)
    cmp(x.name.len, y.name.len))
  if all.len > 200: all.setLen(200)
  all

proc candidateItem*(c: Candidate): PopupItem =
  result.text = c.name
  result.hits = c.hits
  result.icon = if c.keyword and c.kind != skType: "" else: symIcon(c.kind)
  if c.keyword: result.right = (if c.kind == skType: "type" else: "keyword")
  else:
    if isRoutine(c.kind): result.hint = paramsPart(c.sig)
    elif c.sig.len > 0 and c.kind in {skField, skLet, skVar, skConst, skParam}:
      var sig = c.sig
      let hash = sig.find(" #")
      if hash > 0: sig = sig[0 ..< hash]
      let colon = sig.find(':')
      if colon >= 0: result.hint = sig[colon .. ^1].strip(chars = {' ', '='})
    result.right = if c.path.len > 0: moduleName(c.path) else: ""

# ---------------------------------------------------------------- docs --

proc docHtml*(t: Target): string =
  ## Quick Documentation for a declaration, as markup for the popup.
  proc e(s: string): string = s.multiReplace(("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"))
  result = "<div class=\"doc-def\"><code>" & e(t.sym.signature) & "</code></div>"
  var where = displayPath(t.path) & ":" & $(t.sym.line + 1)
  if t.sym.container.len > 0: where = t.sym.container & " · " & where
  result.add "<div class=\"doc-where\">" & e(kindLabel(t.sym.kind)) & " · " & e(where) & "</div>"
  if t.sym.doc.len > 0:
    var body = ""
    for para in t.sym.doc.split("\n\n"):
      var p = e(para)
      # `code` spans, as in Nim's RST doc comments.
      var o = ""
      var inCode = false
      var i = 0
      while i < p.len:
        if p[i] == '`':
          if i + 1 < p.len and p[i + 1] == '`':
            o.add (if inCode: "</code>" else: "<code>")
            inCode = not inCode
            i += 2
            continue
          o.add (if inCode: "</code>" else: "<code>")
          inCode = not inCode
        else: o.add p[i]
        inc i
      if inCode: o.add "</code>"
      body.add "<p>" & o.replace("\n", " ") & "</p>"
    result.add "<div class=\"doc-body\">" & body & "</div>"

proc callContext*(d: Doc, p: Pos): (string, int, Pos) =
  ## For Parameter Info: the routine whose arguments the caret is in, the
  ## argument index, and where its name starts.
  var depth = 0
  var arg = 0
  var l = p.line
  var c = p.col - 1
  var steps = 0
  while l >= 0 and steps < 5000:
    let s = d.buf.lines[l]
    if c >= s.len: c = s.len - 1
    while c >= 0:
      let ch = s[c]
      if ch in {')', ']', '}'}: inc depth
      elif ch in {'[', '{'}:
        if depth == 0: return ("", 0, p)
        dec depth
      elif ch == '(':
        if depth == 0:
          var e = c
          while e > 0 and s[e - 1] == ' ': dec e
          var b = e
          while b > 0 and isWordChar(s[b - 1]): dec b
          return (s[b ..< e], arg, pos(l, b))
        dec depth
      elif ch == ',' and depth == 0: inc arg
      dec c
      inc steps
    dec l
    if l >= 0: c = d.buf.lines[l].len - 1
  ("", 0, p)

proc anyTyped(pieces: seq[string]): bool =
  for p in pieces:
    if ':' in p: return true

proc splitParams*(sig: string): seq[string] =
  ## The parameters of a signature, one per argument (groups like a, b: int
  ## count twice).
  let pp = paramsPart(sig)
  if pp.len == 0 or pp[0] != '(': return
  var depth = 0
  var close = -1
  for i, ch in pp:
    if ch in {'(', '['}: inc depth
    elif ch in {')', ']'}:
      dec depth
      if depth == 0: close = i; break
  if close < 0: return
  let inner = pp[1 ..< close]
  var pieces: seq[string]
  var cur = ""
  depth = 0
  for ch in inner:
    if ch in {'(', '['}: inc depth
    elif ch in {')', ']'}: dec depth
    if ch in {',', ';'} and depth == 0:
      pieces.add cur.strip; cur = ""
    else: cur.add ch
  if cur.strip.len > 0: pieces.add cur.strip
  # Nim groups "a, b: int": a name without a type takes the next one's.
  var pending: seq[string]
  for piece in pieces:
    let colon = piece.find(':')
    if colon < 0 and '=' notin piece and ' ' notin piece and pieces.anyTyped:
      pending.add piece
      continue
    let ty = if colon >= 0: piece[colon .. ^1] else: ""
    for n in pending: result.add n & ty
    pending.setLen(0)
    result.add piece
  for n in pending: result.add n
