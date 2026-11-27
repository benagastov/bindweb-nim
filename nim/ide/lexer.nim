## Line-at-a-time lexers for Nim and C. Each line starts in the state the
## previous one ended in (inside a block comment or a triple-quoted string),
## so the editor re-lexes only from the first changed line until the states
## agree again.

import std/[sets, strutils]

type
  Lang* = enum langText, langNim, langC

  TokKind* = enum
    tkText, tkIdent, tkKeyword, tkType, tkFunction, tkString, tkChar, tkNumber,
    tkComment, tkDocComment, tkPragma, tkOperator, tkPunct, tkPreproc, tkBuiltin,
    tkEscape, tkTodo, tkBacktick

  Token* = object
    start*, len*: int
    kind*: TokKind

  ## The state between lines: 0 normal; Nim 1..n block comment depth, -1..-n
  ## doc block comment depth, 1000 triple-quoted string; C 1 block comment.
  LexState* = int

const TripleString = 1000

let
  nimKeywords* = toHashSet(["addr", "and", "as", "asm", "bind", "block", "break", "case", "cast",
    "concept", "const", "continue", "converter", "defer", "discard", "distinct", "div", "do", "elif",
    "else", "end", "enum", "except", "export", "finally", "for", "from", "func", "if", "import", "in",
    "include", "interface", "is", "isnot", "iterator", "let", "macro", "method", "mixin", "mod", "nil",
    "not", "notin", "object", "of", "or", "out", "proc", "ptr", "raise", "ref", "return", "shl", "shr",
    "static", "template", "try", "tuple", "type", "using", "var", "when", "while", "xor", "yield",
    "true", "false"])
  nimTypes* = toHashSet(["int", "int8", "int16", "int32", "int64", "uint", "uint8", "uint16", "uint32",
    "uint64", "float", "float32", "float64", "bool", "char", "string", "cstring", "pointer", "seq",
    "array", "openArray", "varargs", "set", "range", "Natural", "Positive", "byte", "void", "auto",
    "untyped", "typed", "typedesc", "Table", "HashSet", "Option", "JsonNode", "cint", "cuint",
    "csize_t", "cfloat", "cdouble", "clong", "cchar", "Exception", "ValueError", "IOError",
    "KeyError", "IndexDefect", "CatchableError", "Defect", "UncheckedArray", "sink", "lent", "owned"])
  nimBuiltins* = toHashSet(["echo", "len", "add", "high", "low", "inc", "dec", "ord", "chr", "new",
    "newSeq", "newString", "result", "assert", "doAssert", "quit", "sizeof", "items", "pairs",
    "mitems", "mpairs", "countup", "countdown", "min", "max", "abs", "succ", "pred", "setLen",
    "del", "delete", "insert", "contains", "isNil", "repr", "typeof", "default", "move", "swap",
    "debugEcho", "toOpenArray", "unsafeAddr", "defined", "declared", "compiles", "fields",
    "fieldPairs", "low", "card", "incl", "excl", "newSeqOfCap", "reset", "wasMoved"])
  cKeywords* = toHashSet(["auto", "break", "case", "const", "continue", "default", "do", "else",
    "enum", "extern", "for", "goto", "if", "inline", "register", "restrict", "return", "sizeof",
    "static", "struct", "switch", "typedef", "union", "volatile", "while", "_Bool", "_Static_assert",
    "_Alignof", "_Noreturn", "NULL", "true", "false", "nullptr", "alignas", "alignof"])
  cTypeNames* = toHashSet(["void", "char", "short", "int", "long", "float", "double", "signed", "unsigned",
    "bool", "size_t", "ssize_t", "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t",
    "uint32_t", "uint64_t", "uintptr_t", "intptr_t", "ptrdiff_t", "FILE", "va_list", "NI", "NU",
    "NI8", "NI16", "NI32", "NI64", "NU8", "NU16", "NU32", "NU64", "NF", "NF32", "NF64", "NIM_BOOL",
    "NCSTRING", "NimStringDesc", "TGenericSeq"])

proc langFor*(path: string): Lang =
  let p = path.toLowerAscii
  if p.endsWith(".nim") or p.endsWith(".nims") or p.endsWith(".nimble") or p.endsWith(".cfg"): langNim
  elif p.endsWith(".c") or p.endsWith(".h") or p.endsWith(".cc") or p.endsWith(".cpp") or p.endsWith(".hpp"): langC
  else: langText

proc langName*(l: Lang): string =
  case l
  of langNim: "Nim"
  of langC: "C"
  of langText: "Plain text"

proc isIdentStart(c: char): bool {.inline.} = c in {'a'..'z', 'A'..'Z', '_'} or uint8(c) >= 0x80
proc isIdentChar(c: char): bool {.inline.} = c in {'a'..'z', 'A'..'Z', '0'..'9', '_'} or uint8(c) >= 0x80

proc add(toks: var seq[Token], start, stop: int, kind: TokKind) =
  if stop > start: toks.add Token(start: start, len: stop - start, kind: kind)

proc todoSplit(toks: var seq[Token], s: string, start, stop: int, kind: TokKind) =
  ## A comment, with TODO / FIXME marked.
  let low = s[start ..< stop]
  var at = -1
  for word in ["TODO", "FIXME"]:
    let i = low.find(word)
    if i >= 0 and (at < 0 or i < at): at = i
  if at < 0: toks.add(start, stop, kind)
  else:
    toks.add(start, start + at, kind)
    toks.add(start + at, stop, tkTodo)

proc numberEnd(s: string, i0: int): int =
  var i = i0
  if i + 1 < s.len and s[i] == '0' and s[i + 1] in {'x', 'X', 'b', 'B', 'o', 'c'}:
    i += 2
    while i < s.len and s[i] in {'0'..'9', 'a'..'f', 'A'..'F', '_'}: inc i
  else:
    while i < s.len and s[i] in {'0'..'9', '_'}: inc i
    if i + 1 < s.len and s[i] == '.' and s[i + 1] in {'0'..'9'}:
      inc i
      while i < s.len and s[i] in {'0'..'9', '_'}: inc i
    if i < s.len and s[i] in {'e', 'E'} and i + 1 < s.len and s[i + 1] in {'0'..'9', '-', '+'}:
      i += 2
      while i < s.len and s[i] in {'0'..'9'}: inc i
  # Type suffixes: 'u8, 'i32, 'f64 (Nim) or u, l, f (C).
  if i < s.len and s[i] == '\'':
    inc i
    while i < s.len and isIdentChar(s[i]): inc i
  while i < s.len and s[i] in {'u', 'U', 'l', 'L', 'f', 'F'}: inc i
  i

proc lexNim*(s: string, state: LexState, toks: var seq[Token]): LexState =
  var st = state
  var i = 0
  var afterDecl = false       # the word after proc/func/... is the declared name
  var inPragma = false
  # Continue a construct from the previous line.
  if st == TripleString:
    let e = s.find("\"\"\"")
    if e < 0:
      toks.add(0, s.len, tkString)
      return st
    i = e + 3
    while i < s.len and s[i] == '"': inc i
    toks.add(0, i, tkString)
    st = 0
  elif st != 0:
    var depth = abs(st)
    let doc = st < 0
    var j = 0
    while j < s.len and depth > 0:
      if s[j] == '#' and j + 1 < s.len and s[j + 1] == '[': inc depth; j += 2
      elif s[j] == ']' and j + 1 < s.len and s[j + 1] == '#': dec depth; j += 2
      else: inc j
    toks.todoSplit(s, 0, j, if doc: tkDocComment else: tkComment)
    if depth > 0: return (if doc: -depth else: depth)
    i = j
    st = 0
  while i < s.len:
    let c = s[i]
    if c == '#':
      if i + 2 < s.len and s[i + 1] == '#' and s[i + 2] == '[' or i + 1 < s.len and s[i + 1] == '[':
        let doc = s[i + 1] == '#'
        var depth = 1
        var j = i + (if doc: 3 else: 2)
        while j < s.len and depth > 0:
          if s[j] == '#' and j + 1 < s.len and s[j + 1] == '[': inc depth; j += 2
          elif s[j] == ']' and j + 1 < s.len and s[j + 1] == '#': dec depth; j += 2
          else: inc j
        toks.todoSplit(s, i, j, if doc: tkDocComment else: tkComment)
        if depth > 0: return (if doc: -depth else: depth)
        i = j
      else:
        let doc = i + 1 < s.len and s[i + 1] == '#'
        toks.todoSplit(s, i, s.len, if doc: tkDocComment else: tkComment)
        return 0
    elif c == '"':
      if i + 2 < s.len and s[i + 1] == '"' and s[i + 2] == '"':
        let e = s.find("\"\"\"", i + 3)
        if e < 0:
          toks.add(i, s.len, tkString)
          return TripleString
        var j = e + 3
        while j < s.len and s[j] == '"': inc j
        toks.add(i, j, tkString)
        i = j
      else:
        var j = i + 1
        let raw = i > 0 and (s[i - 1] in {'r', 'R'}) and (i < 2 or not isIdentChar(s[i - 2]))
        while j < s.len and s[j] != '"':
          if s[j] == '\\' and not raw and j + 1 < s.len:
            toks.add(i, j, tkString)
            toks.add(j, j + 2, tkEscape)
            j += 2
            i = j
            continue
          inc j
        if j < s.len: inc j
        toks.add(i, j, tkString)
        i = j
    elif c == '\'' and i + 2 < s.len and (s[i + 1] != '\\' and s[i + 2] == '\'' or
        s[i + 1] == '\\' and i + 3 < s.len and s[i + 3] == '\''):
      let j = if s[i + 1] == '\\': i + 4 else: i + 3
      toks.add(i, j, tkChar)
      i = j
    elif c in {'0'..'9'}:
      let j = numberEnd(s, i)
      toks.add(i, j, tkNumber)
      i = j
    elif c == '`':
      var j = i + 1
      while j < s.len and s[j] != '`': inc j
      if j < s.len: inc j
      toks.add(i, j, if afterDecl: tkFunction else: tkBacktick)
      afterDecl = false
      i = j
    elif isIdentStart(c):
      var j = i
      while j < s.len and isIdentChar(s[j]): inc j
      let w = s[i ..< j]
      var kind = tkIdent
      if inPragma: kind = tkPragma
      elif afterDecl: kind = tkFunction; afterDecl = false
      elif w in nimKeywords:
        kind = tkKeyword
        if w in ["proc", "func", "method", "iterator", "converter", "template", "macro"]: afterDecl = true
      elif w in nimTypes or (w[0] in {'A'..'Z'} and w.len > 1 and w != w.toUpperAscii): kind = tkType
      elif w in nimBuiltins: kind = tkBuiltin
      elif j < s.len and s[j] == '(': kind = tkIdent
      toks.add(i, j, kind)
      i = j
    elif c == '{' and i + 1 < s.len and s[i + 1] == '.':
      inPragma = true
      toks.add(i, i + 2, tkPragma)
      i += 2
    elif c == '.' and i + 1 < s.len and s[i + 1] == '}':
      inPragma = false
      toks.add(i, i + 2, tkPragma)
      i += 2
    elif c in {'(', ')', '[', ']', '{', '}', ',', ';', ':'}:
      toks.add(i, i + 1, tkPunct)
      inc i
    elif c in {'=', '+', '-', '*', '/', '<', '>', '@', '$', '~', '&', '%', '|', '!', '?', '^', '.'}:
      var j = i
      while j < s.len and s[j] in {'=', '+', '-', '*', '/', '<', '>', '@', '$', '~', '&', '%', '|', '!', '?', '^', '.'}:
        if s[j] == '.' and j + 1 < s.len and s[j + 1] == '}': break
        inc j
      if j == i: j = i + 1
      toks.add(i, j, tkOperator)
      i = j
    else:
      inc i
  0

proc lexC*(s: string, state: LexState, toks: var seq[Token]): LexState =
  var i = 0
  if state == 1:
    let e = s.find("*/")
    if e < 0:
      toks.todoSplit(s, 0, s.len, tkComment)
      return 1
    toks.todoSplit(s, 0, e + 2, tkComment)
    i = e + 2
  let lead = block:
    var k = i
    while k < s.len and s[k] in {' ', '\t'}: inc k
    k
  if lead < s.len and s[lead] == '#' and i == 0:
    # A preprocessor line: the directive, then the rest lexed as code.
    var j = lead + 1
    while j < s.len and s[j] in {' ', '\t'}: inc j
    while j < s.len and isIdentChar(s[j]): inc j
    toks.add(lead, j, tkPreproc)
    i = j
    if s[lead ..< j].endsWith("include"):
      toks.add(j, s.len, tkString)
      return 0
  while i < s.len:
    let c = s[i]
    if c == '/' and i + 1 < s.len and s[i + 1] == '/':
      toks.todoSplit(s, i, s.len, if i + 2 < s.len and s[i + 2] == '/': tkDocComment else: tkComment)
      return 0
    elif c == '/' and i + 1 < s.len and s[i + 1] == '*':
      let e = s.find("*/", i + 2)
      let doc = i + 2 < s.len and s[i + 2] == '*'
      if e < 0:
        toks.todoSplit(s, i, s.len, if doc: tkDocComment else: tkComment)
        return 1
      toks.todoSplit(s, i, e + 2, if doc: tkDocComment else: tkComment)
      i = e + 2
    elif c == '"' or c == '\'':
      var j = i + 1
      while j < s.len and s[j] != c:
        if s[j] == '\\': inc j
        inc j
      if j < s.len: inc j
      toks.add(i, min(j, s.len), if c == '"': tkString else: tkChar)
      i = j
    elif c in {'0'..'9'}:
      let j = numberEnd(s, i)
      toks.add(i, j, tkNumber)
      i = j
    elif isIdentStart(c):
      var j = i
      while j < s.len and isIdentChar(s[j]): inc j
      let w = s[i ..< j]
      var k = j
      while k < s.len and s[k] == ' ': inc k
      let kind =
        if w in cKeywords: tkKeyword
        elif w in cTypeNames or w.endsWith("_t"): tkType
        elif k < s.len and s[k] == '(': tkFunction
        elif w.len > 1 and w == w.toUpperAscii and w[0] notin {'0'..'9'}: tkPreproc
        else: tkIdent
      toks.add(i, j, kind)
      i = j
    elif c in {'(', ')', '[', ']', '{', '}', ',', ';'}:
      toks.add(i, i + 1, tkPunct)
      inc i
    elif c in {'=', '+', '-', '*', '/', '<', '>', '&', '%', '|', '!', '?', '^', '~', ':', '.'}:
      toks.add(i, i + 1, tkOperator)
      inc i
    else:
      inc i
  0

proc lexLine*(lang: Lang, s: string, state: LexState, toks: var seq[Token]): LexState =
  toks.setLen(0)
  case lang
  of langNim: lexNim(s, state, toks)
  of langC: lexC(s, state, toks)
  of langText: 0

proc normalizeNim*(name: string): string =
  ## Nim identifiers compare with the first letter exact and the rest
  ## ignoring case and underscores.
  var n = name
  if n.len >= 2 and n[0] == '`' and n[^1] == '`': n = n[1 .. ^2]
  if n.len == 0: return ""
  result = $n[0]
  for i in 1 ..< n.len:
    if n[i] != '_': result.add toLowerAscii(n[i])

proc normalizeIdent*(lang: Lang, name: string): string =
  if lang == langNim: normalizeNim(name) else: name
