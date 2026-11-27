## What a source file declares: procs, types, fields, constants, variables,
## parameters (Nim), and functions, structs and macros (C). Read from the
## lexer's tokens and the indentation, without a full parse, so it is fast
## enough to redo on every change and still right for ordinary code.

import std/[strutils]
import lexer

type
  SymKind* = enum
    skProc, skFunc, skMethod, skIterator, skConverter, skTemplate, skMacro,
    skType, skObject, skEnum, skField, skEnumMember, skConst, skLet, skVar, skParam,
    skFunction, skStruct, skDefine, skTypedef

  Sym* = object
    name*: string
    norm*: string            ## the name as Nim compares it
    kind*: SymKind
    line*, col*: int
    endLine*: int            ## the last line of a routine's body or a type's fields
    scopeFrom*, scopeTo*: int ## where a local is visible (whole file for top level)
    signature*: string
    doc*: string
    exported*: bool
    container*: string       ## the type of a field, the routine of a local
    baseType*: string        ## parent type for `object of Base` or distinct/alias target
    typeMods*: string        ## "object" | "ref object" | "ptr object" | "variant" | "ref variant" | "enum" | "distinct" | "concept" | "alias"
    fieldType*: string       ## declared type expression of a field (after `:`)
    receiver*: string        ## base type of a routine's first parameter (for UFCS binding)
    isVariantBranch*: bool   ## discriminator field (`case kind*: Kind`) in an object variant

  FileSyms* = object
    lang*: Lang
    syms*: seq[Sym]
    imports*: seq[string]    ## module paths as written: "std/strutils", "apis/dom"
    includes*: seq[string]
    exports*: seq[string]    ## re-exported modules (`export foo, bar`)

const RoutineWords = ["proc", "func", "method", "iterator", "converter", "template", "macro"]

proc routineKind(w: string): SymKind =
  case w
  of "proc": skProc
  of "func": skFunc
  of "method": skMethod
  of "iterator": skIterator
  of "converter": skConverter
  of "template": skTemplate
  else: skMacro

proc kindLabel*(k: SymKind): string =
  case k
  of skProc: "proc"
  of skFunc: "func"
  of skMethod: "method"
  of skIterator: "iterator"
  of skConverter: "converter"
  of skTemplate: "template"
  of skMacro: "macro"
  of skType: "type"
  of skObject: "object"
  of skEnum: "enum"
  of skField: "field"
  of skEnumMember: "enum value"
  of skConst: "const"
  of skLet: "let"
  of skVar: "var"
  of skParam: "parameter"
  of skFunction: "function"
  of skStruct: "struct"
  of skDefine: "macro"
  of skTypedef: "typedef"

proc isRoutine*(k: SymKind): bool = k in {skProc, skFunc, skMethod, skIterator, skConverter, skTemplate, skMacro, skFunction}
proc isTypeKind*(k: SymKind): bool = k in {skType, skObject, skEnum, skStruct, skTypedef}

proc indentOf(s: string): int =
  while result < s.len and s[result] == ' ': inc result

proc blank(s: string): bool =
  let i = indentOf(s)
  i >= s.len or s[i] == '#'

proc tokText(s: string, t: Token): string = s[t.start ..< t.start + t.len]

proc blockEnd(lines: seq[string], decl: int, indent: int): int =
  ## The last line indented deeper than `indent` after line `decl`.
  result = decl
  var i = decl + 1
  while i < lines.len:
    if not blank(lines[i]):
      if indentOf(lines[i]) <= indent: break
      result = i
    inc i

proc docAfter(lines: seq[string], decl: int): string =
  ## The `##` comment lines right after a declaration.
  var i = decl + 1
  while i < lines.len:
    let t = lines[i].strip
    if not t.startsWith("##"): break
    if result.len > 0: result.add "\n"
    result.add t[2 .. ^1].strip(trailing = false)
    inc i

proc docBefore(lines: seq[string], decl: int): string =
  ## Comments right above a C declaration.
  var i = decl - 1
  var parts: seq[string]
  while i >= 0:
    let t = lines[i].strip
    if t.startsWith("//"): parts.insert(t.strip(chars = {'/', ' '}), 0)
    elif t.startsWith("*") or t.startsWith("/*") or t.endsWith("*/"):
      parts.insert(t.strip(chars = {'/', '*', ' '}), 0)
    else: break
    dec i
  parts.join("\n").strip

proc signatureOf(lines: seq[string], decl: int): string =
  ## A routine's header, joined across lines up to its `=`.
  result = lines[decl].strip
  var i = decl
  while not (result.endsWith("=") or result.endsWith("{") or result.endsWith(";")) and i + 1 < lines.len and i - decl < 6:
    inc i
    let t = lines[i].strip
    if t.len == 0 or t.startsWith("#"): break
    result.add " " & t
  if result.endsWith("="): result = result[0 .. ^2].strip
  if result.endsWith("{"): result = result[0 .. ^2].strip

proc addSym(fs: var FileSyms, name: string, kind: SymKind, line, col: int, exported = false) : int {.discardable.} =
  var n = name
  if n.len >= 2 and n[0] == '`': n = n[1 .. ^2]
  fs.syms.add Sym(name: n, norm: normalizeIdent(fs.lang, n), kind: kind, line: line, col: col,
                  endLine: line, scopeFrom: 0, scopeTo: high(int), exported: exported)
  fs.syms.high

proc parseImports(fs: var FileSyms, rest: string, into: var seq[string]) =
  ## "std/[strutils, os], foo, bar/baz except x"
  var s = rest
  let hashAt = s.find('#')
  if hashAt >= 0: s = s[0 ..< hashAt]
  var i = 0
  var prefix = ""
  var cur = ""
  var inBracket = false
  proc emit(cur: var string, prefix: string, into: var seq[string]) =
    let c = cur.strip
    if c.len > 0 and c notin ["except", "as"]:
      into.add((prefix & c).replace(" ", "").replace("\"", ""))
    cur = ""
  while i < s.len:
    let c = s[i]
    if c == '[':
      prefix = cur.strip
      cur = ""
      inBracket = true
    elif c == ']':
      emit(cur, prefix, into)
      inBracket = false
      prefix = ""
    elif c == ',':
      emit(cur, prefix, into)
    elif c == ' ' and cur.strip in ["except", "as"]:
      cur = ""
      break
    else: cur.add c
    inc i
  if not inBracket: emit(cur, prefix, into)

proc paramsOf(fs: var FileSyms, lines: seq[string], decl, bodyEnd: int, routine: string) =
  ## Parameter names between the routine's parentheses.
  var text = ""
  var i = decl
  while i < lines.len and i - decl < 8:
    text.add lines[i] & " "
    if ')' in lines[i] or lines[i].strip.endsWith("="): break
    inc i
  let open = text.find('(')
  if open < 0: return
  var depth = 0
  var j = open
  var close = -1
  while j < text.len:
    if text[j] in {'(', '['}: inc depth
    elif text[j] in {')', ']'}:
      dec depth
      if depth == 0: close = j; break
    inc j
  if close < 0: return
  let inner = text[open + 1 ..< close]
  # Split on ';' and top-level ',' groups: "a, b: int; c = 2"
  for group in inner.split(';'):
    let colon = group.find(':')
    let eq = group.find('=')
    let namesPart = if colon >= 0: group[0 ..< colon] elif eq >= 0: group[0 ..< eq] else: group
    for raw in namesPart.split(','):
      let n = raw.strip
      if n.len == 0 or not (n[0] in {'a'..'z', 'A'..'Z', '_'}): continue
      var w = ""
      for ch in n:
        if ch in {'a'..'z', 'A'..'Z', '0'..'9', '_'}: w.add ch else: break
      if w.len == 0: continue
      let col = max(0, lines[decl].find(w))
      let k = fs.addSym(w, skParam, decl, col)
      fs.syms[k].container = routine
      fs.syms[k].scopeFrom = decl
      fs.syms[k].scopeTo = bodyEnd
      fs.syms[k].signature = n & (if colon >= 0: ": " & group[colon + 1 .. ^1].strip else: "")

proc stripNimComment(s: string): string =
  var inStr = false
  var i = 0
  while i < s.len:
    if s[i] == '"' and (i == 0 or s[i - 1] != '\\'): inStr = not inStr
    elif s[i] == '#' and not inStr: return s[0 ..< i].strip
    inc i
  s.strip

proc leadingIdent(s: string): string =
  var i = 0
  while i < s.len and s[i] in {' ', '\t', '*'}: inc i
  let start = i
  if i < s.len and s[i] == '`':
    inc i
    while i < s.len and s[i] != '`': inc i
    return s[start + 1 ..< i]
  while i < s.len and s[i] in {'a'..'z', 'A'..'Z', '0'..'9', '_'}: inc i
  s[start ..< i]

proc extractFieldType*(line: string): string =
  ## Type expression after the top-level `:` of a field line, without comments or defaults.
  let clean = stripNimComment(line)
  var depth = 0
  var colon = -1
  for i, ch in clean:
    if ch in {'(', '[', '{'}: inc depth
    elif ch in {')', ']', '}'}: depth = max(0, depth - 1)
    elif ch == ':' and depth == 0: colon = i; break
  if colon < 0: return ""
  var rest = clean[colon + 1 .. ^1].strip
  depth = 0
  for i, ch in rest:
    if ch in {'(', '[', '{'}: inc depth
    elif ch in {')', ']', '}'}: depth = max(0, depth - 1)
    elif ch == '=' and depth == 0:
      rest = rest[0 ..< i].strip
      break
  rest

proc extractReceiver*(sig: string): string =
  ## Base type name of a Nim routine's first parameter (for UFCS method binding).
  var depth = 0
  var open = -1
  for i, ch in sig:
    if ch in {'[', '{'}: inc depth
    elif ch in {']', '}'}: depth = max(0, depth - 1)
    elif ch == '(' and depth == 0: open = i; break
  if open < 0: return ""
  var j = open + 1
  var pDepth = 1
  var colon = -1
  while j < sig.len and pDepth > 0:
    let ch = sig[j]
    if ch in {'(', '[', '{'}: inc pDepth
    elif ch in {')', ']', '}'}: dec pDepth
    elif ch == ':' and pDepth == 1: colon = j; break
    elif ch == ';' and pDepth == 1: break
    inc j
  if colon < 0: return ""
  var k = colon + 1
  var typeEnd = sig.len
  pDepth = 0
  while k < sig.len:
    let ch = sig[k]
    if ch in {'(', '[', '{'}: inc pDepth
    elif ch in {')', ']', '}'}: 
      if pDepth == 0: typeEnd = k; break
      dec pDepth
    elif ch in {',', ';', '='} and pDepth == 0: typeEnd = k; break
    inc k
  var t = sig[colon + 1 ..< typeEnd].strip
  while true:
    var stripped = false
    for kw in ["var ", "lent ", "sink ", "ref ", "ptr ", "owned "]:
      if t.startsWith(kw): t = t[kw.len .. ^1].strip; stripped = true; break
    if not stripped: break
  if t.startsWith("openArray[") or t.startsWith("seq[") or t.startsWith("varargs[") or
      t.startsWith("typedesc[") or t.startsWith("proc"):
    return ""
  leadingIdent(t)

proc parseTypeDeclInfo(line: string): (SymKind, string, string) =
  ## Returns (kind, typeMods, baseType) for a Nim type declaration line.
  let clean = stripNimComment(line)
  var depth = 0
  var eq = -1
  for i, ch in clean:
    if ch in {'(', '[', '{'}: inc depth
    elif ch in {')', ']', '}'}: depth = max(0, depth - 1)
    elif ch == '=' and depth == 0: eq = i; break
  if eq < 0: return (skType, "alias", "")
  var rhs = clean[eq + 1 .. ^1].strip
  # Strip leading pragmas like `{.pure.}`
  if rhs.startsWith("{."):
    let pEnd = rhs.find(".}")
    if pEnd >= 0: rhs = rhs[pEnd + 2 .. ^1].strip
  proc hasWord(text, word: string): int =
    var at = 0
    while true:
      let idx = text.find(word, at)
      if idx < 0: return -1
      let beforeOk = idx == 0 or text[idx - 1] notin {'a'..'z', 'A'..'Z', '0'..'9', '_'}
      let after = idx + word.len
      let afterOk = after >= text.len or text[after] notin {'a'..'z', 'A'..'Z', '0'..'9', '_'}
      if beforeOk and afterOk: return idx
      at = idx + 1
  if hasWord(rhs, "enum") >= 0:
    return (skEnum, "enum", "")
  let objAt = hasWord(rhs, "object")
  if objAt >= 0:
    let prefix = rhs[0 ..< objAt].strip
    let mods = if prefix == "ref" or prefix.endsWith(" ref"): "ref object"
               elif prefix == "ptr" or prefix.endsWith(" ptr"): "ptr object"
               else: "object"
    var base = ""
    let afterObj = rhs[objAt + 6 .. ^1].strip
    let ofAt = hasWord(afterObj, "of")
    if ofAt >= 0:
      base = leadingIdent(afterObj[ofAt + 2 .. ^1])
    return (skObject, mods, base)
  if hasWord(rhs, "concept") >= 0:
    return (skObject, "concept", "")
  if rhs.startsWith("distinct "):
    return (skType, "distinct", leadingIdent(rhs[9 .. ^1]))
  (skType, "alias", rhs)

proc scanNim(fs: var FileSyms, lines: seq[string]) =
  var toks: seq[Token]
  var state: LexState = 0
  var section = ""          # "type", "const", "let", "var" while inside such a block
  var sectionIndent = -1
  var itemIndent = -1
  var typeName = ""         # the object or enum whose fields follow
  var typeIndent = -1
  var typeKind = skType
  var typeSymIdx = -1
  var variantCaseIndent = -1
  var routines: seq[(int, int, string, int)]   # (from, to, name, indent) enclosing routines
  for ln, s in lines:
    let startState = state
    toks.setLen(0)
    state = lexNim(s, state, toks)
    if startState != 0 or toks.len == 0: continue
    let ind = indentOf(s)
    let first = toks[0]
    let w0 = tokText(s, first)
    # Leave sections and types that this line is not inside.
    if section.len > 0 and ind <= sectionIndent and not blank(s): section = ""; itemIndent = -1
    if typeName.len > 0 and ind <= typeIndent and not blank(s): typeName = ""; typeSymIdx = -1; variantCaseIndent = -1
    if variantCaseIndent >= 0 and ind <= variantCaseIndent and not blank(s) and w0 notin ["of", "else", "elif"]:
      variantCaseIndent = -1
    while routines.len > 0 and ln > routines[^1][1]: discard routines.pop()
    let scopeFrom = if routines.len > 0: routines[^1][0] else: 0
    let scopeTo = if routines.len > 0: routines[^1][1] else: high(int)
    let owner = if routines.len > 0: routines[^1][2] else: ""
    template local(k: int) =
      fs.syms[k].scopeFrom = scopeFrom
      fs.syms[k].scopeTo = scopeTo
      if owner.len > 0 and fs.syms[k].container.len == 0: fs.syms[k].container = owner
    if first.kind == tkKeyword and w0 in ["import", "include", "from", "export"]:
      if w0 == "from":
        let im = s.find(" import ")
        let modName = if im > 0: s[first.start + 4 ..< im].strip else: s[first.start + 4 .. ^1].strip
        fs.imports.add modName
      elif w0 == "include": fs.parseImports(s[first.start + 7 .. ^1], fs.includes)
      elif w0 == "export": fs.parseImports(s[first.start + 6 .. ^1], fs.exports)
      else: fs.parseImports(s[first.start + 6 .. ^1], fs.imports)
      continue
    if first.kind == tkKeyword and w0 in RoutineWords and toks.len > 1:
      let nameTok = toks[1]
      let name = tokText(s, nameTok)
      let exported = nameTok.start + nameTok.len < s.len and s[nameTok.start + nameTok.len] == '*'
      let k = fs.addSym(name, routineKind(w0), ln, nameTok.start, exported)
      let e = blockEnd(lines, ln, ind)
      fs.syms[k].endLine = e
      fs.syms[k].signature = signatureOf(lines, ln)
      fs.syms[k].receiver = extractReceiver(fs.syms[k].signature)
      fs.syms[k].doc = docAfter(lines, ln)
      local(k)
      fs.paramsOf(lines, ln, e, fs.syms[k].name)
      routines.add (ln, e, fs.syms[k].name, ind)
      continue
    if first.kind == tkKeyword and w0 in ["type", "const", "let", "var"]:
      if toks.len == 1:
        section = w0
        sectionIndent = ind
        itemIndent = -1
        continue
      # One-line form: "let x = 1", "var a, b: int", "type X = object"
      var i = 1
      while i < toks.len and toks[i].kind notin {tkOperator} and tokText(s, toks[i]) notin [":", "="]:
        if toks[i].kind in {tkIdent, tkType, tkBuiltin, tkBacktick, tkFunction}:
          let name = tokText(s, toks[i])
          let exported = toks[i].start + toks[i].len < s.len and s[toks[i].start + toks[i].len] == '*'
          let kind = case w0
            of "type": skType
            of "const": skConst
            of "let": skLet
            else: skVar
          let k = fs.addSym(name, kind, ln, toks[i].start, exported)
          fs.syms[k].signature = s.strip
          fs.syms[k].doc = docAfter(lines, ln)
          local(k)
          if w0 == "type":
            let (tk, mods, base) = parseTypeDeclInfo(s)
            fs.syms[k].kind = tk
            fs.syms[k].typeMods = mods
            fs.syms[k].baseType = base
            if tk in {skObject, skEnum}:
              typeName = name; typeIndent = ind; typeKind = tk; typeSymIdx = k; variantCaseIndent = -1
              fs.syms[k].endLine = blockEnd(lines, ln, ind)
        elif toks[i].kind == tkPragma:
          break
        inc i
      continue
    # Inside a type's fields or an enum's values.
    if typeName.len > 0 and ind > typeIndent and section.len > 0 or typeName.len > 0 and ind > typeIndent:
      if ind > typeIndent and (itemIndent < 0 or ind > itemIndent):
        if first.kind == tkKeyword and w0 == "case" and typeKind == skObject and toks.len > 1:
          # Variant discriminator: `case kind*: SymKind`
          variantCaseIndent = ind
          if typeSymIdx >= 0 and typeSymIdx < fs.syms.len:
            if fs.syms[typeSymIdx].typeMods == "ref object": fs.syms[typeSymIdx].typeMods = "ref variant"
            elif fs.syms[typeSymIdx].typeMods == "ptr object": fs.syms[typeSymIdx].typeMods = "ptr variant"
            else: fs.syms[typeSymIdx].typeMods = "variant"
          let dt = toks[1]
          if dt.kind in {tkIdent, tkType, tkBuiltin, tkBacktick}:
            let name = tokText(s, dt)
            let exported = dt.start + dt.len < s.len and s[dt.start + dt.len] == '*'
            let k = fs.addSym(name, skField, ln, dt.start, exported)
            fs.syms[k].container = typeName
            fs.syms[k].signature = s.strip
            fs.syms[k].fieldType = extractFieldType(s)
            fs.syms[k].isVariantBranch = true
            fs.syms[k].doc = docAfter(lines, ln)
            local(k)
          continue
        if first.kind in {tkIdent, tkType, tkBuiltin, tkBacktick, tkKeyword} and w0 notin ["case", "of", "else", "when"]:
          let fType = if typeKind == skEnum: "" else: extractFieldType(s)
          for t in toks:
            if t.kind == tkPunct and tokText(s, t) == ":": break
            if t.kind == tkOperator and tokText(s, t) == "=": break
            if t.kind in {tkIdent, tkType, tkBuiltin, tkBacktick}:
              let name = tokText(s, t)
              let exported = t.start + t.len < s.len and s[t.start + t.len] == '*'
              let k = fs.addSym(name, (if typeKind == skEnum: skEnumMember else: skField), ln, t.start, exported)
              fs.syms[k].container = typeName
              fs.syms[k].signature = s.strip
              fs.syms[k].fieldType = fType
              if typeKind == skObject and variantCaseIndent >= 0 and ind > variantCaseIndent:
                fs.syms[k].isVariantBranch = true
              fs.syms[k].doc = docAfter(lines, ln)
              local(k)
          continue
    if section.len > 0 and ind > sectionIndent:
      if itemIndent < 0: itemIndent = ind
      if ind == itemIndent and first.kind in {tkIdent, tkType, tkBuiltin, tkBacktick, tkFunction}:
        for t in toks:
          if t.kind == tkPunct and tokText(s, t) == ":": break
          if t.kind == tkOperator and tokText(s, t) == "=": break
          if t.kind == tkPragma: break
          if t.kind in {tkIdent, tkType, tkBuiltin, tkBacktick, tkFunction}:
            let name = tokText(s, t)
            let exported = t.start + t.len < s.len and s[t.start + t.len] == '*'
            let kind = case section
              of "type": skType
              of "const": skConst
              of "let": skLet
              else: skVar
            let k = fs.addSym(name, kind, ln, t.start, exported)
            fs.syms[k].signature = s.strip
            fs.syms[k].doc = docAfter(lines, ln)
            local(k)
            if section == "type":
              let (tk, mods, base) = parseTypeDeclInfo(s)
              fs.syms[k].kind = tk
              fs.syms[k].typeMods = mods
              fs.syms[k].baseType = base
              if tk in {skObject, skEnum}:
                typeName = name; typeIndent = ind; typeKind = tk; typeSymIdx = k; variantCaseIndent = -1
                fs.syms[k].endLine = blockEnd(lines, ln, ind)
                # "X = enum a, b, c" on one line
                if typeKind == skEnum:
                  let e = s.find("enum")
                  if e >= 0 and s.len > e + 4:
                    for raw in s[e + 4 .. ^1].split(','):
                      let n = raw.strip.split({' ', '='})[0]
                      if n.len > 0 and n[0] in {'a'..'z', 'A'..'Z'}:
                        let m = fs.addSym(n, skEnumMember, ln, max(0, s.find(n, e)))
                        fs.syms[m].container = name
              break
            if section != "var" and section != "let": break

proc scanC(fs: var FileSyms, lines: seq[string]) =
  var toks: seq[Token]
  var state: LexState = 0
  var depth = 0
  for ln, s in lines:
    let startState = state
    toks.setLen(0)
    state = lexC(s, state, toks)
    if startState == 0 and toks.len > 0:
      let first = toks[0]
      let w0 = tokText(s, first)
      if first.kind == tkPreproc and w0.endsWith("define") and toks.len > 1:
        let k = fs.addSym(tokText(s, toks[1]), skDefine, ln, toks[1].start)
        fs.syms[k].signature = s.strip
        fs.syms[k].doc = docBefore(lines, ln)
      elif first.kind == tkPreproc and w0.endsWith("include"):
        let inc0 = s.find({'"', '<'})
        if inc0 >= 0:
          let inc1 = s.find({'"', '>'}, inc0 + 1)
          if inc1 > inc0: fs.includes.add s[inc0 + 1 ..< inc1]
      elif depth == 0:
        if w0 in ["struct", "enum", "union"] and toks.len > 1 and toks[1].kind in {tkIdent, tkType, tkPreproc}:
          let k = fs.addSym(tokText(s, toks[1]), skStruct, ln, toks[1].start)
          fs.syms[k].signature = s.strip.strip(chars = {'{', ' '})
          fs.syms[k].doc = docBefore(lines, ln)
        elif w0 == "typedef":
          # The name is the last identifier before ';' (possibly lines later).
          var j = ln
          var semi = -1
          var d = 0
          block find:
            while j < lines.len and j - ln < 200:
              for x, ch in lines[j]:
                if ch == '{': inc d
                elif ch == '}': dec d
                elif ch == ';' and d == 0: semi = x; break find
              inc j
          if semi >= 0:
            let t = lines[j]
            var e = semi - 1
            while e >= 0 and t[e] in {' ', ')'}: dec e
            var b = e
            while b >= 0 and t[b] in {'a'..'z', 'A'..'Z', '0'..'9', '_'}: dec b
            if e > b:
              let k = fs.addSym(t[b + 1 .. e], skTypedef, j, b + 1)
              fs.syms[k].signature = s.strip
              fs.syms[k].doc = docBefore(lines, ln)
        else:
          # "type name(args) {" or "type\nname(args)": a function definition.
          var fnTok = -1
          for i, t in toks:
            if t.kind == tkFunction and i > 0: fnTok = i; break
          if fnTok > 0 and not s.strip.endsWith(";") and toks[0].kind in {tkType, tkKeyword, tkIdent, tkPreproc}:
            let t = toks[fnTok]
            var hasBody = '{' in s
            if not hasBody and ln + 1 < lines.len and lines[ln + 1].strip.startsWith("{"): hasBody = true
            if not hasBody:
              var j = ln + 1
              while j < lines.len and j - ln < 8:
                if '{' in lines[j]: hasBody = true; break
                if ';' in lines[j]: break
                inc j
            if hasBody:
              let k = fs.addSym(tokText(s, t), skFunction, ln, t.start, true)
              fs.syms[k].signature = signatureOf(lines, ln)
              fs.syms[k].doc = docBefore(lines, ln)
              # The body ends at the matching close brace.
              var d = 0
              var j = ln
              var seen = false
              block scan:
                while j < lines.len:
                  for ch in lines[j]:
                    if ch == '{': inc d; seen = true
                    elif ch == '}':
                      dec d
                      if seen and d == 0: break scan
                  inc j
              fs.syms[k].endLine = min(j, lines.high)
    # Track brace depth so only file-level declarations count.
    if startState == 0:
      for t in toks:
        if t.kind == tkPunct:
          let ch = s[t.start]
          if ch == '{': inc depth
          elif ch == '}': depth = max(0, depth - 1)

proc scanSymbols*(lang: Lang, lines: seq[string]): FileSyms =
  result.lang = lang
  case lang
  of langNim: result.scanNim(lines)
  of langC: result.scanC(lines)
  of langText: discard
