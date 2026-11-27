## The code editor: one canvas painted from Nim (text, selections, carets,
## gutter, folding, indent guides, highlights, the error stripe) inside a
## native scroller, so wheels, trackpads and touch scroll it as any page.
## A hidden textarea at the caret takes typing, IME and the clipboard.

import std/[strutils, math, tables, json, algorithm]
import dom, state, textbuf, lexer, symbols, edit, project, insight, popups, actions
import ../canvas

type
  Palette = object
    bg, fg, gutterFg, gutterCur, curLine, sel, selInactive, caret, indent, indentActive: string
    search, searchCur, brace, usage, usageWrite, foldBg, foldFg, error, warning, weak, ws: string
    stripe, link, run: string
    tok: array[TokKind, string]

  Row = object
    line*, a*, b*: int   ## a line's columns [a, b) on one display row
    indent*: int         ## cells a wrapped row is indented
    first*: bool

  Inlay = object
    col: int
    label: string
    w: float

  DragMode = enum dmNone, dmChar, dmWord, dmLine, dmGutter, dmColumn, dmText

  View = ref object
    host*, scroller, spacer, canvas, input, widget, findBar, findField, replaceField, findCount, tip: Node
    ctx: Node
    rec: Ctx
    w, h, dpr: float
    charW*, lineH*: float
    font, fontItalic: string
    gutterW, textX: float
    vis: seq[Row]
    visWrap: int
    inlays: Table[int, seq[Inlay]]
    inlayDoc: Doc
    inlayVersion: int
    paramCache: Table[string, seq[string]]
    visDoc: Doc
    visVersion, visFolds: int
    rafPending, caretOn, focused: bool
    blinkTimer, idleTimer, tipTimer: int32
    composing: bool
    drag: DragMode
    dragOrigin, dragOriginEnd: Pos
    dragAdd: bool
    hoverLine: int
    usage: seq[Usage]
    usageDoc: Doc
    usageVersion: int
    usageAt: Pos
    findOpen, replaceOpen, findCase, findWord: bool
    matches: seq[(Pos, int)]
    matchCur: int
    matchVersion: int
    completion: ListPopup
    completionAt: int
    maxCells: int
    maxCellsVersion: int
    maxCellsDoc: Doc
    pal: Palette
    linkWord: (int, int, int)  ## line, start, stop of a Ctrl+hover link
    copiedLine: string
    lastScrollTop: float
    sticky: seq[int]
    dndActive: bool
    dndTarget: Pos
    dndStartX, dndStartY: float
    dndCopy: bool
    colOriginCell, colOriginLine: int
    lastClickAt, lastClickX, lastClickY: float
    clickCount: int
    autoTimer: int32
    lastPX, lastPY: float
    touchTracking: bool
    touchId: float
    touchStartX, touchStartY: float
    touchMoved: bool
    clipHistory*: seq[string]
    zoomRest: float

var v*: View
var snippetRanges*: proc(d: Doc): seq[(Pos, Pos, bool)]   ## live template stops to box

proc now(): float = perfNow()

# ------------------------------------------------------------ palette --

proc cssVar(style: Node, name: string): string =
  style.invoke("getPropertyValue", name).toStr.strip

proc loadPalette*() =
  let st = window.invoke("getComputedStyle", documentElement).toNode
  template c(field: untyped, name: string) = v.pal.field = cssVar(st, name)
  c(bg, "--bg-island")
  c(fg, "--fg-editor")
  c(gutterFg, "--fg-line-number")
  c(gutterCur, "--fg-line-number-current")
  c(curLine, "--bg-current-line")
  c(sel, "--bg-editor-selection")
  c(selInactive, "--bg-editor-selection-inactive")
  c(caret, "--caret")
  c(indent, "--border-indent-guide")
  c(indentActive, "--border-indent-guide-active")
  c(search, "--bg-text-search-result")
  c(searchCur, "--bg-text-search-result-current")
  c(brace, "--bg-matched-brace")
  c(usage, "--bg-identifier-under-caret")
  c(usageWrite, "--bg-identifier-under-caret-write")
  c(foldBg, "--bg-fold-placeholder")
  c(foldFg, "--fg-fold-placeholder")
  c(error, "--wave-error")
  c(warning, "--wave-warning")
  c(weak, "--fg-weak-warning")
  c(ws, "--fg-whitespace")
  c(stripe, "--border-strong")
  c(link, "--link")
  c(run, "--success")
  let fg = v.pal.fg
  for k in TokKind: v.pal.tok[k] = fg
  v.pal.tok[tkKeyword] = cssVar(st, "--syn-keyword")
  v.pal.tok[tkType] = cssVar(st, "--syn-class")
  if v.pal.tok[tkType].len == 0: v.pal.tok[tkType] = cssVar(st, "--syn-type")
  v.pal.tok[tkFunction] = cssVar(st, "--syn-function")
  v.pal.tok[tkString] = cssVar(st, "--syn-string")
  v.pal.tok[tkChar] = cssVar(st, "--syn-string")
  v.pal.tok[tkEscape] = cssVar(st, "--syn-escape")
  v.pal.tok[tkNumber] = cssVar(st, "--syn-number")
  v.pal.tok[tkComment] = cssVar(st, "--syn-comment")
  v.pal.tok[tkDocComment] = cssVar(st, "--syn-doc-comment")
  v.pal.tok[tkPragma] = cssVar(st, "--syn-annotation")
  v.pal.tok[tkOperator] = cssVar(st, "--syn-punct")
  v.pal.tok[tkPunct] = cssVar(st, "--syn-punct")
  v.pal.tok[tkPreproc] = cssVar(st, "--syn-annotation")
  v.pal.tok[tkBuiltin] = cssVar(st, "--syn-builtin")
  v.pal.tok[tkTodo] = cssVar(st, "--syn-todo")
  v.pal.tok[tkBacktick] = fg

# ------------------------------------------------------------ metrics --

proc measureFont*() =
  let size = float(settings.fontSize)
  v.font = $settings.fontSize & "px \"JetBrains Mono Variable\", \"JetBrains Mono\", ui-monospace, Menlo, Consolas, monospace"
  v.fontItalic = "italic " & v.font
  v.lineH = round(size * settings.lineHeight)
  let sample = "0123456789abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
  # Straight from the canvas, never cached: the width changes when the
  # editor font finishes loading (until then the fallback font measures).
  v.ctx.setProp("font", v.font)
  let m = v.ctx.invoke("measureText", sample).toNode
  v.charW = m.getNum("width") / float(sample.len)
  m.release()
  if v.charW <= 0: v.charW = size * 0.6

proc gutterFor(d: Doc): float =
  let digits = max(3, len($d.buf.lines.len))
  14 + float(digits) * v.charW + 10 + 14

proc foldsKey(d: Doc): int =
  d.folds.len * 1_000_003 + (if d.folds.len > 0: d.folds[^1].start else: 0)

proc wrapWidth(d: Doc): int =
  ## Cells a row may hold with soft wrap on.
  max(20, int((v.w - gutterFor(d) - 6 - 24) / max(1.0, v.charW)))

proc wrapLine(s: string, l, width: int, rows: var seq[Row]) =
  ## Splits a long line into rows, after a space where one is near; the
  ## rows after the first start at the line's indentation, as in IntelliJ.
  var ind = cells(s, leadingSpace(s))
  if ind > width div 2: ind = 0
  var a = 0
  var first = true
  while true:
    let room = if first: width else: width - ind
    var i = a
    var used = 0
    var lastBreak = -1
    while i < s.len:
      var w = 1
      var n = 1
      if s[i] == '\t': w = 4
      elif uint8(s[i]) >= 0x80:
        n = runeLen(s[i])
        if isWide(runeAt(s, i)): w = 2
      if used + w > room: break
      used += w
      i += n
      if s[i - 1] == ' ' and i > a + 1: lastBreak = i
    if i >= s.len:
      rows.add Row(line: l, a: a, b: s.len, indent: (if first: 0 else: ind), first: first)
      return
    var cut = if lastBreak > a and lastBreak - a > room div 3: lastBreak else: i
    if cut <= a: cut = a + max(1, runeLen(s[a]))
    rows.add Row(line: l, a: a, b: cut, indent: (if first: 0 else: ind), first: first)
    a = cut
    first = false

proc ensureVis(d: Doc) =
  let wrap = if settings.softWrap: wrapWidth(d) else: 0
  if v.visDoc != d or v.visVersion != d.buf.version or v.visFolds != foldsKey(d) or v.visWrap != wrap:
    if d.folds.len > 0: d.fixFolds()
    v.vis.setLen(0)
    for l in d.visibleLines():
      let s = d.buf.lines[l]
      if wrap == 0 or s.len <= wrap or cells(s, s.len) <= wrap:
        v.vis.add Row(line: l, a: 0, b: s.len, first: true)
      else:
        wrapLine(s, l, wrap, v.vis)
    v.visDoc = d
    v.visVersion = d.buf.version
    v.visFolds = foldsKey(d)
    v.visWrap = wrap

proc rowOf(p: Pos): int =
  ## The display row showing position `p` (a folded line shows on its
  ## fold's row; the column at a wrap starts the next row).
  var lo = 0
  var hi = v.vis.high
  while lo < hi:
    let mid = (lo + hi + 1) div 2
    let r = v.vis[mid]
    if r.line < p.line or (r.line == p.line and r.a <= p.col): lo = mid else: hi = mid - 1
  lo

proc displayIndex(line: int): int = rowOf(pos(line, 0))

proc rowEnd(row: int): int =
  ## The last column on a row: a wrapped row ends where the next starts.
  let r = v.vis[row]
  if row + 1 <= v.vis.high and v.vis[row + 1].line == r.line: r.b
  else: (if active != nil: active.buf.lines[r.line].len else: r.b)

proc ensureMaxCells(d: Doc) =
  if v.maxCellsDoc == d and v.maxCellsVersion == d.buf.version: return
  var m = 0
  for l in d.buf.lines:
    if l.len > m:
      let c = cells(l, l.len)
      if c > m: m = c
  v.maxCells = m
  v.maxCellsDoc = d
  v.maxCellsVersion = d.buf.version

proc updateSpacer(d: Doc) =
  d.ensureVis()
  d.ensureMaxCells()
  let height = float(v.vis.len) * v.lineH + max(0.0, v.h - v.lineH * 3)
  let width = if settings.softWrap: v.w - 2 else: gutterFor(d) + 8.0 + float(v.maxCells) * v.charW + 120
  if settings.softWrap: d.scrollLeft = 0
  v.spacer.style("height", $height & "px")
  v.spacer.style("width", $width & "px")

# ------------------------------------------------------------- lexing --

proc ensureLex(d: Doc, upto: int) =
  if d.lexStates.len != d.buf.lines.len + 1:
    d.lexStates.setLen(d.buf.lines.len + 1)
  d.lexValid = min(d.lexValid, d.buf.firstChanged)
  d.buf.firstChanged = high(int)
  if d.lexValid < 1:
    d.lexStates[0] = 0
    d.lexValid = 1
  var toks: seq[Token]
  let target = min(upto + 1, d.buf.lines.len)
  var l = d.lexValid - 1
  while l < target:
    d.lexStates[l + 1] = lexLine(d.lang, d.buf.lines[l], d.lexStates[l], toks)
    inc l
  d.lexValid = max(d.lexValid, target + 1)

# ------------------------------------------------- parameter name hints --

proc paramNames(d: Doc, line, col: int, name: string): seq[string] =
  ## The parameter names of the routine `name` called at line/col, when
  ## its declarations agree on them.
  let key = name & "@" & $line
  if v.paramCache.hasKey(name): return v.paramCache[name]
  discard key
  var found: seq[seq[string]]
  for t in findDecls(d.path, line, col, name):
    if not isRoutine(t.sym.kind): continue
    var names: seq[string]
    for prm in splitParams(t.sym.signature):
      var n = prm
      let colon = n.find(':')
      if colon >= 0: n = n[0 ..< colon]
      let eq = n.find('=')
      if eq >= 0: n = n[0 ..< eq]
      n = n.strip
      if "varargs" in prm: n = ""
      names.add n
    if names notin found: found.add names
  result = if found.len == 1: found[0] else: @[]
  v.paramCache[name] = result

proc lineInlays(d: Doc, l: int): seq[Inlay] =
  ## Parameter names before literal arguments: greet(name: "Nim").
  if not settings.paramHints or d.lang != langNim: return
  if v.inlayDoc != d or v.inlayVersion != d.buf.version:
    v.inlays.clear()
    v.paramCache.clear()
    v.inlayDoc = d
    v.inlayVersion = d.buf.version
  if v.inlays.hasKey(l): return v.inlays[l]
  let s = d.buf.lines[l]
  if '(' notin s:
    v.inlays[l] = @[]
    return
  var toks: seq[Token]
  let st = if l < d.lexValid and l < d.lexStates.len: d.lexStates[l] else: 0
  discard lexLine(d.lang, s, st, toks)
  var stack: seq[(string, int, bool)]   # (routine, argument index, at an argument's start)
  var i = 0
  while i < toks.len:
    let t = toks[i]
    let text = s[t.start ..< t.start + t.len]
    if t.kind == tkPunct and text == "(":
      var name = ""
      if i > 0 and toks[i - 1].kind in {tkIdent, tkFunction, tkBuiltin, tkType} and
          toks[i - 1].start + toks[i - 1].len == t.start:
        name = s[toks[i - 1].start ..< toks[i - 1].start + toks[i - 1].len]
      stack.add (name, 0, true)
    elif t.kind == tkPunct and text == ")":
      if stack.len > 0: discard stack.pop()
    elif t.kind == tkPunct and text == "," and stack.len > 0:
      inc stack[^1][1]
      stack[^1][2] = true
    elif stack.len > 0 and stack[^1][2]:
      stack[^1][2] = false
      let literal = t.kind in {tkNumber, tkString, tkChar} or (t.kind == tkKeyword and text in ["true", "false", "nil"])
      if literal and stack[^1][0].len > 0:
        # Only a bare literal: the next token after it (and its string
        # pieces) is ',' or ')'.
        var j = i + 1
        while j < toks.len and toks[j].kind in {tkString, tkEscape} and t.kind == tkString: inc j
        if j < toks.len and toks[j].kind == tkPunct and s[toks[j].start] in {',', ')'}:
          let names = paramNames(d, l, t.start, stack[^1][0])
          let idx = stack[^1][1]
          if idx < names.len and names[idx].len > 1:
            let label = names[idx] & ":"
            result.add Inlay(col: t.start, label: label, w: float(label.len) * v.charW * 0.86 + 10)
    inc i
  v.inlays[l] = result

# ----------------------------------------------------------- painting --

proc requestPaint*()

proc expandTabs(s: string, startCell: int): string =
  var c = startCell
  for ch in s:
    if ch == '\t':
      let n = 4 - c mod 4
      result.add spaces(n)
      c += n
    else:
      result.add ch
      if (uint8(ch) and 0xC0) != 0x80: inc c

proc xIn(d: Doc, row: int, col: int): float =
  ## The x of a column on a display row: the row's cells, its wrap indent
  ## and the inlay hints before the column.
  let r = v.vis[row]
  let s = d.buf.lines[r.line]
  result = v.textX - d.scrollLeft + float(r.indent + cells(s, col) - cells(s, r.a)) * v.charW
  for inl in lineInlays(d, r.line):
    if inl.col >= r.a and inl.col <= col and inl.col < rowEnd(row): result += inl.w

proc xOf(d: Doc, p: Pos): float = xIn(d, rowOf(p), p.col)

proc colAtX(d: Doc, row: int, x: float): int =
  ## The column on a row nearest to x.
  let r = v.vis[row]
  let s = d.buf.lines[r.line]
  let e = rowEnd(row)
  var col = r.a
  var best = r.a
  var bestDist = abs(xIn(d, row, r.a) - x)
  while col < e:
    col = nextCol(s, col)
    let dist = abs(xIn(d, row, col) - x)
    if dist < bestDist:
      bestDist = dist; best = col
    elif xIn(d, row, col) > x + v.charW * 2: break
  best

proc cellsInRow(d: Doc, row: int, col: int): int =
  let r = v.vis[row]
  let s = d.buf.lines[r.line]
  r.indent + cells(s, col) - cells(s, r.a)

proc colAtRowCell(d: Doc, row: int, cell: int): int =
  ## The column on a row at a screen cell (Up and Down keep the cell).
  let r = v.vis[row]
  let s = d.buf.lines[r.line]
  let e = rowEnd(row)
  var col = r.a
  while col < e and cellsInRow(d, row, nextCol(s, col)) <= cell: col = nextCol(s, col)
  if col < e and cell - cellsInRow(d, row, col) > 0 and
      cellsInRow(d, row, nextCol(s, col)) - cell < cell - cellsInRow(d, row, col): col = nextCol(s, col)
  col

proc lineTop(row: int, d: Doc): float = float(row) * v.lineH - d.scrollTop

proc wave(c: Ctx, x0, x1, y: float, color: string) =
  c.strokeStyle = color
  c.lineWidth = 1
  c.beginPath()
  var x = x0
  var up = true
  c.moveTo(x, y)
  while x < x1:
    x += 2
    c.lineTo(min(x, x1), if up: y - 2 else: y)
    up = not up
  c.stroke()

proc isRunLine*(d: Doc, l: int): bool =
  ## The line Run starts from: `when isMainModule:` or a top-level main.
  if d.lang != langNim: return false
  let s = d.buf.lines[l]
  s.startsWith("when isMainModule") or s.startsWith("proc main(") or s.startsWith("proc main*(")

proc stickyHeaders(d: Doc, firstRow: int): seq[int] =
  ## The block headers (proc, type, if, for...) above the first visible
  ## line whose blocks it is still in, outermost first; at most four. A
  ## line wrapped across the top shows its own first row too.
  if firstRow <= 0 or v.vis.len == 0: return
  for pass in 0 .. 1:
    let row = min(v.vis.high, firstRow + result.len)
    let t = v.vis[row].line
    var found: seq[int]
    var minInd = high(int)
    var k = t
    while k < d.buf.lines.len and d.buf.lines[k].strip.len == 0: inc k
    if k < d.buf.lines.len: minInd = leadingSpace(d.buf.lines[k])
    var l = t - 1
    while l >= 0 and minInd > 0 and t - l < 3000:
      let s = d.buf.lines[l]
      if s.strip.len > 0 and leadingSpace(s) < minInd:
        minInd = leadingSpace(s)
        let first = s.strip
        if not first.startsWith("#") and not first.startsWith("//") and not first.startsWith("}") and
            d.foldEnd(l) >= t and displayIndex(l) < row:
          found.insert(l, 0)
      dec l
    if not v.vis[row].first: found.add t
    if found.len > 4: found = found[found.len - 4 .. ^1]
    if found.len == result.len and found == result: break
    result = found

proc paint() =
  v.rafPending = false
  let d = active
  let c = v.rec
  c.reset()
  c.setTransform(v.dpr, 0, 0, v.dpr, 0, 0)
  c.fillStyle = v.pal.bg
  c.fillRect(0, 0, v.w, v.h)
  if d == nil:
    c.finish()
    v.ctx.replay(addr c.buf)
    return
  v.gutterW = gutterFor(d)
  v.textX = v.gutterW + 6
  d.ensureVis()
  let firstRow = max(0, int(floor(d.scrollTop / v.lineH)))
  let lastRow = min(v.vis.high, int(ceil((d.scrollTop + v.h) / v.lineH)))
  if lastRow < firstRow:
    c.finish(); v.ctx.replay(addr c.buf); return
  d.ensureLex(v.vis[lastRow].line)
  let prim = d.primary
  proc visible(row: int): bool = row >= firstRow and row <= lastRow
  # Current line(s): every row of the caret's line.
  for cr in d.carets:
    if not cr.hasSel:
      var row = displayIndex(cr.head.line)
      while row <= v.vis.high and v.vis[row].line == cr.head.line:
        if visible(row):
          c.fillStyle = v.pal.curLine
          c.fillRect(0, lineTop(row, d), v.w, v.lineH)
        inc row
  # Clip the text area (the gutter is painted after, over it).
  c.save()
  c.beginPath()
  c.rect(v.gutterW, 0, v.w - v.gutterW, v.h)
  c.clip()
  proc spanBg(line, a, z: int, color: string, inset = 1.0, tail = 0.0) =
    ## A background over columns [a, z) of a line, row by row.
    var row = rowOf(pos(line, a))
    while row <= v.vis.high and v.vis[row].line == line:
      let r = v.vis[row]
      let e = rowEnd(row)
      if r.a > z or (r.a == z and z > a): break
      let lo = max(a, r.a)
      let hi = min(z, e)
      if visible(row) and hi >= lo:
        let x0 = xIn(d, row, lo)
        let isLast = row == v.vis.high or v.vis[row + 1].line != line
        var x1 = xIn(d, row, hi) + (if isLast: tail else: 0.0)
        # A hint right at the end belongs to the next text, not this range.
        if hi > lo:
          for inl in lineInlays(d, line):
            if inl.col == hi: x1 -= inl.w
        if x1 > x0 or color == v.pal.brace:
          c.fillStyle = color
          c.fillRect(x0, lineTop(row, d) + inset, max(2.0, x1 - x0), v.lineH - inset * 2)
      if e >= z: break
      inc row
  proc rangeBg(p: Pos, len: int, color: string) =
    if p.line >= d.buf.lines.len: return
    spanBg(p.line, p.col, min(p.col + len, d.buf.lines[p.line].len), color)
  if v.usageDoc == d and v.usageVersion == d.buf.version:
    for u in v.usage: rangeBg(pos(u.line, u.col), u.len, if u.write: v.pal.usageWrite else: v.pal.usage)
  if v.findOpen:
    for i, (p, n) in v.matches: rangeBg(p, n, if i == v.matchCur: v.pal.searchCur else: v.pal.search)
  # Matched brackets.
  if not prim.hasSel:
    let (ok, other) = d.matchBracket(prim.head)
    if ok:
      let line = d.buf.lines[prim.head.line]
      let here = if prim.head.col < line.len and line[prim.head.col] in {'(', ')', '[', ']', '{', '}'}: prim.head
                 else: pos(prim.head.line, prim.head.col - 1)
      rangeBg(here, 1, v.pal.brace)
      rangeBg(other, 1, v.pal.brace)
  # Template stops: the current one boxed.
  if snippetRanges != nil:
    for (a, z, cur) in snippetRanges(d):
      if a.line != z.line: continue
      let row = rowOf(a)
      if not visible(row): continue
      let x0 = xOf(d, a)
      let x1 = max(x0 + 2, xOf(d, z))
      c.strokeStyle = if cur: v.pal.error else: v.pal.stripe
      c.lineWidth = 1
      c.strokeRect(floor(x0) + 0.5, lineTop(row, d) + 1.5, x1 - x0, v.lineH - 3)
  # Selections.
  let selColor = if v.focused: v.pal.sel else: v.pal.selInactive
  for cr in d.carets:
    if not cr.hasSel: continue
    let a = cr.selFrom
    let z = cr.selTo
    let fromLine = max(a.line, v.vis[firstRow].line)
    let toLine = min(z.line, v.vis[lastRow].line)
    for l in fromLine .. toLine:
      let lo = if l == a.line: a.col else: 0
      let hi = if l == z.line: z.col else: d.buf.lines[l].len
      spanBg(l, lo, hi, selColor, 0, if l != z.line: v.charW * 0.5 else: 0)
  # Indent guides.
  let unit = d.indentUnit
  if settings.indentGuides:
    c.lineWidth = 1
    for row in firstRow .. lastRow:
      if not v.vis[row].first: continue
      let l = v.vis[row].line
      var s = d.buf.lines[l]
      var ind = leadingSpace(s)
      if s.strip.len == 0:
        var n = l + 1
        while n < d.buf.lines.len and d.buf.lines[n].strip.len == 0: inc n
        ind = if n < d.buf.lines.len: leadingSpace(d.buf.lines[n]) else: 0
      var k = unit
      while k < ind + (if s.strip.len == 0: 1 else: 0) and k <= ind:
        if k < ind or s.strip.len == 0:
          let x = floor(v.textX + float(k - unit) * v.charW - d.scrollLeft) + 0.5
          c.strokeStyle = v.pal.indent
          c.beginPath()
          c.moveTo(x, lineTop(row, d))
          c.lineTo(x, lineTop(row, d) + v.lineH)
          c.stroke()
        k += unit
  # Text.
  c.textBaseline = "middle"
  var toks: seq[Token]
  var curFont = ""
  let hintFont = $(round(float(settings.fontSize) * 0.86)) & "px " & v.font.split("px ", 1)[1]
  proc drawRow(row: int, top: float) =
    let r = v.vis[row]
    let l = r.line
    let s = d.buf.lines[l]
    let e = rowEnd(row)
    let y = top + v.lineH / 2 + 0.5
    if s.len > 0:
      discard lexLine(d.lang, s, d.lexStates[l], toks)
      proc seg(a0, b0: int, kind: TokKind) =
        let a = max(a0, r.a)
        let b = min(b0, e)
        if b <= a: return
        let piece = s[a ..< b]
        let x = xIn(d, row, a)
        let shown = if '\t' in piece: expandTabs(piece, cells(s, a)) else: piece
        if x > v.w or x + float(cells(s, b) - cells(s, a)) * v.charW < v.gutterW: return
        let f = if kind in {tkDocComment, tkTodo}: v.fontItalic else: v.font
        if f != curFont:
          c.font = f
          curFont = f
        c.fillStyle = v.pal.tok[kind]
        c.fillText(shown, x, y)
      var at = 0
      for t in toks:
        if t.start >= e: break
        if t.start > at: seg(at, t.start, tkText)
        seg(t.start, t.start + t.len, t.kind)
        at = t.start + t.len
      if at < e: seg(at, e, tkText)
      # Parameter name hints.
      for inl in lineInlays(d, l):
        if inl.col < r.a or inl.col >= e: continue
        let xt = xIn(d, row, inl.col)
        c.fillStyle = v.pal.foldBg
        c.beginPath()
        c.roundRect(xt - inl.w + 1, top + 3, inl.w - 4, v.lineH - 6, 3)
        c.fill()
        c.fillStyle = v.pal.foldFg
        c.font = hintFont
        curFont = hintFont
        c.fillText(inl.label, xt - inl.w + 4, y)
    # A folded region's placeholder.
    if row == v.vis.high or v.vis[row + 1].line != l:
      if d.isFolded(l) >= 0:
        let x = xIn(d, row, s.len) + v.charW
        c.fillStyle = v.pal.foldBg
        c.beginPath()
        c.roundRect(x, top + 3, v.charW * 4, v.lineH - 6, 3)
        c.fill()
        c.fillStyle = v.pal.foldFg
        c.font = v.font
        curFont = v.font
        c.fillText(" ...", x - v.charW * 0.3, y)
    if settings.showWhitespace:
      c.fillStyle = v.pal.ws
      for i in r.a ..< e:
        if s[i] == ' ':
          let x = xIn(d, row, i) + v.charW * 0.5
          c.fillRect(x - 0.75, y - 0.75, 1.5, 1.5)
  for row in firstRow .. lastRow:
    drawRow(row, lineTop(row, d))
  # Ctrl+hover link.
  if v.linkWord[2] > v.linkWord[1]:
    let row = rowOf(pos(v.linkWord[0], v.linkWord[1]))
    if visible(row):
      let x0 = xOf(d, pos(v.linkWord[0], v.linkWord[1]))
      let x1 = xIn(d, row, min(v.linkWord[2], rowEnd(row)))
      c.fillStyle = v.pal.link
      c.fillRect(x0, lineTop(row, d) + v.lineH - 4, x1 - x0, 1)
  # Problems: wavy underlines.
  for p in d.problems:
    if p.line >= d.buf.lines.len: continue
    let line = d.buf.lines[p.line]
    if line.len == 0: continue
    var a = clamp(p.col, 0, line.len)
    var b = a
    while b < line.len and isWordChar(line[b]): inc b
    if b == a:
      b = min(line.len, a + 1)
      if a >= line.len: a = max(0, line.len - 1)
    let row = rowOf(pos(p.line, a))
    if not visible(row) or v.vis[row].line != p.line: continue
    let x0 = xIn(d, row, a)
    let x1 = max(x0 + v.charW, xIn(d, row, min(b, rowEnd(row))))
    wave(c, x0, x1, lineTop(row, d) + v.lineH - 3,
         case p.severity
         of sevError: v.pal.error
         of sevWarning: v.pal.warning
         of sevHint: v.pal.weak)
  # Where dragged text would land.
  if v.drag == dmText and v.dndActive:
    let row = rowOf(v.dndTarget)
    if visible(row):
      c.fillStyle = v.pal.caret
      let x = floor(xOf(d, v.dndTarget))
      var yy = lineTop(row, d) + 1
      while yy < lineTop(row, d) + v.lineH - 1:
        c.fillRect(x, yy, 2, 3)
        yy += 5
  # Carets.
  if v.caretOn and v.focused:
    c.fillStyle = v.pal.caret
    for cr in d.carets:
      let row = rowOf(cr.head)
      if not visible(row) or v.vis[row].line != cr.head.line: continue
      c.fillRect(floor(xIn(d, row, cr.head.col)), lineTop(row, d) + 1, 2, v.lineH - 2)
  c.restore()
  # Gutter.
  c.fillStyle = v.pal.bg
  c.fillRect(0, 0, v.gutterW, v.h)
  c.font = v.font
  c.textBaseline = "middle"
  c.textAlign = "right"
  var caretLines: seq[int]
  for cr in d.carets: caretLines.add cr.head.line
  resolveBookmarks(d.path)     # entity bookmarks follow their declarations
  for row in firstRow .. lastRow:
    let r = v.vis[row]
    let l = r.line
    if not r.first:
      # A wrapped row: a small mark instead of a number.
      c.fillStyle = v.pal.gutterFg
      c.fillText("↪", v.gutterW - 24, lineTop(row, d) + v.lineH / 2 + 0.5)
      continue
    let y = lineTop(row, d) + v.lineH / 2 + 0.5
    c.fillStyle = if l in caretLines: v.pal.gutterCur else: v.pal.gutterFg
    c.fillText($(l + 1), v.gutterW - 24, y)
    # Bookmarks.
    for b in bookmarks:
      if b.path == d.path and b.line == l:
        c.fillStyle = v.pal.gutterCur
        let bx = 4.0
        let by = lineTop(row, d) + (v.lineH - 12) / 2
        c.beginPath()
        c.moveTo(bx, by); c.lineTo(bx + 8, by); c.lineTo(bx + 8, by + 12)
        c.lineTo(bx + 4, by + 9); c.lineTo(bx, by + 12); c.closePath()
        c.fill()
    # Run marker on the program's entry.
    if isRunLine(d, l):
      c.fillStyle = v.pal.run
      let ry = lineTop(row, d) + v.lineH / 2
      c.beginPath()
      c.moveTo(5, ry - 5); c.lineTo(13, ry); c.lineTo(5, ry + 5); c.closePath()
      c.fill()
    # Fold markers: always on folded lines, on hover elsewhere.
    let folded = d.isFolded(l) >= 0
    if folded or (v.hoverLine >= 0 and d.foldEnd(l) > l and abs(l - v.hoverLine) < 400):
      let fx = v.gutterW - 13
      let fy = lineTop(row, d) + v.lineH / 2
      c.strokeStyle = v.pal.gutterFg
      c.lineWidth = 1.2
      c.beginPath()
      if folded:
        c.moveTo(fx - 2, fy - 4); c.lineTo(fx + 2, fy); c.lineTo(fx - 2, fy + 4)
      else:
        c.moveTo(fx - 4, fy - 2); c.lineTo(fx, fy + 2); c.lineTo(fx + 4, fy - 2)
      c.stroke()
  c.textAlign = "start"
  # Sticky lines: the headers of the blocks the top line is in.
  v.sticky = stickyHeaders(d, firstRow)
  for i, l in v.sticky:
    let top = float(i) * v.lineH
    c.fillStyle = v.pal.bg
    c.fillRect(0, top, v.w, v.lineH)
    c.save()
    c.beginPath()
    c.rect(v.gutterW, top, v.w - v.gutterW, v.lineH)
    c.clip()
    c.textAlign = "start"
    drawRow(displayIndex(l), top)
    c.restore()
    c.font = v.font
    curFont = ""
    c.textBaseline = "middle"
    c.textAlign = "right"
    c.fillStyle = v.pal.gutterFg
    c.fillText($(l + 1), v.gutterW - 24, top + v.lineH / 2 + 0.5)
    c.textAlign = "start"
  if v.sticky.len > 0:
    c.fillStyle = v.pal.stripe
    c.fillRect(0, float(v.sticky.len) * v.lineH, v.w, 1)
  # Error stripe.
  let total = float(max(1, d.buf.lines.len))
  let stripeX = v.w - 7
  let usable = v.h - 6
  proc mark(line: int, color: string, hgt = 2.0) =
    c.fillStyle = color
    c.fillRect(stripeX, 3 + float(line) / total * usable, 6, hgt)
  if v.findOpen:
    for (p, _) in v.matches: mark(p.line, v.pal.searchCur)
  if v.usageDoc == d:
    for u in v.usage: mark(u.line, v.pal.stripe)
  for p in d.problems:
    mark(p.line, if p.severity == sevError: v.pal.error elif p.severity == sevWarning: v.pal.warning else: v.pal.weak, 3)
  c.finish()
  v.ctx.replay(addr c.buf)

proc requestPaint*() =
  if v == nil or v.rafPending: return
  v.rafPending = true
  requestAnimationFrame(proc(t: float64) = paint())

# --------------------------------------------------------- positioning --

proc placeInput() =
  let d = active
  if d == nil: return
  d.ensureVis()
  let p = d.primary.head
  let row = rowOf(p)
  let x = clamp(xIn(d, row, p.col), v.gutterW, v.w - 4)
  let y = clamp(lineTop(row, d), 0.0, v.h - v.lineH)
  v.input.style("left", $x & "px")
  v.input.style("top", $y & "px")
  v.input.style("height", $v.lineH & "px")

proc syncScroll(d: Doc) =
  ## Pushes the doc's scroll position to the scroller.
  v.scroller.setProp("scrollTop", d.scrollTop)
  v.scroller.setProp("scrollLeft", d.scrollLeft)
  v.lastScrollTop = d.scrollTop

proc revealCaret*(center = false) =
  let d = active
  if d == nil: return
  d.ensureVis()
  updateSpacer(d)
  let p = d.primary.head
  let row = rowOf(p)
  let top = float(row) * v.lineH
  let stickyRoom = float(v.sticky.len) * v.lineH
  if center:
    d.scrollTop = max(0.0, top - v.h / 2 + v.lineH)
  elif top < d.scrollTop + v.lineH + stickyRoom:
    d.scrollTop = max(0.0, top - v.lineH - stickyRoom)
  elif top + v.lineH * 2 > d.scrollTop + v.h:
    d.scrollTop = top + v.lineH * 2 - v.h
  if not settings.softWrap:
    let x = xIn(d, row, p.col) + d.scrollLeft - v.textX
    let textW = v.w - gutterFor(d) - 20
    if x < d.scrollLeft: d.scrollLeft = max(0.0, x - 40)
    elif x > d.scrollLeft + textW: d.scrollLeft = x - textW + 40
  syncScroll(d)
  placeInput()

proc restartBlink() =
  v.caretOn = true
  if v.blinkTimer != 0: clearTimeout(v.blinkTimer)
  proc tick() =
    v.caretOn = not v.caretOn
    requestPaint()
    v.blinkTimer = setTimeout(530, tick)
  v.blinkTimer = setTimeout(800, tick)

proc updateUsages()

proc afterChange*(scroll = true, center = false) =
  ## Every edit or caret move: repaint, keep the caret visible, tell the
  ## status bar, refresh highlights a moment later.
  let d = active
  if d == nil: return
  updateSpacer(d)
  if scroll: revealCaret(center)
  else: placeInput()
  restartBlink()
  requestPaint()
  if refreshStatus != nil: refreshStatus()
  if v.idleTimer != 0: clearTimeout(v.idleTimer)
  v.idleTimer = setTimeout(180, proc() =
    v.idleTimer = 0
    updateUsages())

proc posAt(clientX, clientY: float): (Pos, bool) =
  ## The buffer position at a point, and whether it is over the gutter.
  let d = active
  let r = v.canvas.rect
  let x = clientX - r.left
  let y = clientY - r.top
  d.ensureVis()
  let row = clamp(int(floor((y + d.scrollTop) / v.lineH)), 0, v.vis.high)
  (pos(v.vis[row].line, colAtX(d, row, x)), x < v.gutterW)

# ---------------------------------------------------------- highlights --

proc updateUsages() =
  let d = active
  if d == nil: return
  let p = d.primary
  v.usage.setLen(0)
  v.usageDoc = d
  v.usageVersion = d.buf.version
  if p.hasSel or d.lang == langText:
    requestPaint(); return
  let (name, _, _, _) = d.identAt(p.head)
  let kind = d.tokenKindAt(p.head)
  if name.len == 0 or kind notin {tkIdent, tkFunction, tkType, tkBuiltin, tkBacktick, tkPreproc}:
    requestPaint(); return
  var all: seq[Usage]
  usagesIn(d.path, d.buf.text, d.lang, normalizeIdent(d.lang, name), all)
  if all.len > 1: v.usage = all
  requestPaint()

proc computeMatches*() =
  let d = active
  v.matches.setLen(0)
  if d == nil or v.findField.isNil: return
  let q = v.findField.value
  if q.len == 0:
    v.findCount.text = ""
    requestPaint()
    return
  var hits: seq[TextHit]
  searchText(d.buf.text, q, v.findCase, v.findWord, d.path, hits, 20000)
  for t in hits: v.matches.add (pos(t.line, t.col), t.len)
  v.matchVersion = d.buf.version
  # The current match: the first at or after the caret.
  v.matchCur = 0
  let p = d.primary.selFrom
  for i, (mp, _) in v.matches:
    if p <= mp:
      v.matchCur = i; break
  v.findCount.text = if v.matches.len == 0: "0 results" else: $(v.matchCur + 1) & "/" & $v.matches.len
  v.findCount.toggleClass("none", v.matches.len == 0)
  requestPaint()

proc gotoMatch*(delta: int) =
  let d = active
  if d == nil: return
  if v.matchVersion != d.buf.version: computeMatches()
  if v.matches.len == 0: return
  # From the caret, not the remembered index, after the caret moved.
  let p = d.primary.head
  if delta > 0:
    var i = 0
    while i < v.matches.len and v.matches[i][0] < p: inc i
    if i < v.matches.len and v.matches[i][0] == d.primary.selFrom and d.primary.hasSel: inc i
    v.matchCur = i mod v.matches.len
  else:
    var i = v.matches.high
    let a = d.primary.selFrom
    while i >= 0 and not (v.matches[i][0] < a): dec i
    v.matchCur = (if i < 0: v.matches.high else: i)
  let (mp, n) = v.matches[v.matchCur]
  d.carets = @[Caret(anchor: mp, head: pos(mp.line, mp.col + n), goal: -1)]
  v.findCount.text = $(v.matchCur + 1) & "/" & $v.matches.len
  afterChange(center = true)

# ----------------------------------------------------------- completion --

proc closeCompletion*() =
  if v.completion != nil:
    v.completion.close()
    v.completion = nil

proc acceptCompletion(item: PopupItem, how: string) =
  let d = active
  if d == nil: return
  let name = item.text
  let p = d.primary.head
  let (a, _) = d.prefixAt(p)
  var z = p
  if how == "tab":
    let line = d.buf.lines[p.line]
    var e = p.col
    while e < line.len and isWordChar(line[e]): inc e
    z = pos(p.line, e)
  let kind = SymKind(item.data)
  let routine = item.icon in ["nodes/function", "nodes/method"] and item.right != "keyword"
  let line = d.buf.lines[p.line]
  let parens = routine and (z.col >= line.len or line[z.col] != '(') and d.lang == langC
  let text = name & (if parens: "()" else: "")
  d.buf.beginStep("complete", d.caretPairs, now())
  let e = d.buf.replace(pos(p.line, a), z, text)
  let caretAt = if parens and item.hint.len > 2 and item.hint[1] != ')': pos(e.line, e.col - 1) else: e
  d.carets = @[Caret(anchor: caretAt, head: caretAt, goal: -1)]
  d.buf.endStep(d.caretPairs)
  discard kind
  closeCompletion()
  afterChange()

proc openCompletion*(auto = false) =
  let d = active
  if d == nil or d.readOnly or d.carets.len != 1: return
  let p = d.primary.head
  let (a, member) = d.prefixAt(p)
  if auto and p.col - a < 1 and not member: closeCompletion(); return
  let kind = d.tokenKindAt(pos(p.line, max(0, p.col - 1)))
  if auto and kind in {tkComment, tkDocComment, tkString, tkChar, tkNumber, tkTodo}: closeCompletion(); return
  let cands = d.completions(p)
  if cands.len == 0 or (auto and cands.len == 1 and cands[0].name == d.buf.lines[p.line][a ..< p.col]):
    closeCompletion(); return
  var items: seq[PopupItem]
  for cnd in cands:
    var it = candidateItem(cnd)
    it.data = ord(cnd.kind)
    items.add it
  if v.completion == nil or not v.completion.open:
    v.completion = newListPopup("completion")
    v.completion.keepFocus = true
    v.completion.onPick = acceptCompletion
    let pp = v.completion
    v.completion.onClose = proc() =
      if v.completion == pp: v.completion = nil
  v.completionAt = a
  v.completion.setItems(items)
  let r = v.canvas.rect
  let row = rowOf(p)
  let x = r.left + xOf(d, pos(p.line, a)) - 28
  let y = r.top + lineTop(row, d) + v.lineH
  v.completion.place(x, y, true, v.lineH)

# --------------------------------------------------------------- input --

proc docChanged*() =
  ## After an edit: folds, symbol index and the tab's modified mark.
  let d = active
  if d == nil: return
  if d.folds.len > 0: d.fixFolds()
  if refreshTabs != nil: refreshTabs()

proc edited*() =
  docChanged()
  afterChange()

proc copyText*(cut: bool): string =
  let d = active
  var parts: seq[string]
  var anySel = false
  for c in d.carets:
    if c.hasSel: anySel = true
  if not anySel:
    # No selection: the whole line, as IntelliJ does.
    for c in d.carets: parts.add d.buf.lines[c.head.line] & "\n"
    v.copiedLine = parts.join("")
    if cut and not d.readOnly:
      d.deleteLines(now())
      edited()
    return v.copiedLine
  v.copiedLine = ""
  for c in d.carets:
    if c.hasSel: parts.add d.buf.textRange(c.selFrom, c.selTo)
  if cut and not d.readOnly:
    d.editAll("cut", now(), proc(c: Caret): (Pos, Pos, string, Pos) = (c.selFrom, c.selTo, "", c.selFrom))
    edited()
  parts.join("\n")

proc remember*(text: string) =
  ## Paste from History keeps the last 30 copies.
  if text.len == 0: return
  let i = v.clipHistory.find(text)
  if i >= 0: v.clipHistory.delete(i)
  v.clipHistory.insert(text, 0)
  if v.clipHistory.len > 30: v.clipHistory.setLen(30)

proc paste*(text: string) =
  let d = active
  if d == nil or d.readOnly: return
  if text.len > 0 and text == v.copiedLine and d.carets.len == 1 and not d.primary.hasSel:
    # A copied whole line goes above the caret's line.
    let p = d.primary.head
    d.buf.beginStep("paste", d.caretPairs, now())
    discard d.buf.insert(pos(p.line, 0), text)
    let np = pos(p.line + text.count('\n'), p.col)
    d.carets = @[Caret(anchor: np, head: np, goal: -1)]
    d.buf.endStep(d.caretPairs)
  else:
    d.insertPlain(text, now(), "paste")
  closeCompletion()
  edited()

proc moveVertical(d: Doc, delta: int, extend: bool) =
  d.ensureVis()
  for c in d.carets.mitems:
    let here = rowOf(c.head)
    if c.goal < 0: c.goal = cellsInRow(d, here, c.head.col)
    let target = here + delta
    var np: Pos
    if target < 0: np = pos(0, 0)
    elif target > v.vis.high: np = d.buf.lastPos
    else: np = pos(v.vis[target].line, colAtRowCell(d, target, c.goal))
    if not extend and c.hasSel and delta != 0:
      np = pos(np.line, np.col)
    c.head = np
    if not extend: c.anchor = np
  d.normalize()

proc pageRows(): int = max(1, int(v.h / v.lineH) - 2)

var expandAbbreviation*: proc(d: Doc): bool   ## live templates: abbreviation + Tab
var templateKey*: proc(d: Doc, key: string, shift: bool): bool   ## Tab / Enter between template stops

proc editorKey(e: Event): bool =
  ## Keys the editor handles itself (movement, deleting, Enter, Tab).
  let d = active
  if d == nil: return false
  let k = keyName(e.key, e.code)
  let shift = e.shiftKey
  let ctrl = e.ctrlKey
  let alt = e.altKey
  let meta = e.metaKey
  let wordMod = if isMac: alt else: ctrl
  if v.completion != nil and v.completion.open and not (ctrl or alt or meta):
    if k == "Tab" and templateKey != nil and templateKey(d, "Tab", shift):
      closeCompletion()
      return true
    if k == "Tab" and not shift and expandAbbreviation != nil and expandAbbreviation(d): return true
    if k in ["Up", "Down", "PageUp", "PageDown", "Enter", "Tab", "Escape"]:
      discard v.completion.handleKey(k, e)
      return true
  case k
  of "Left", "Right":
    let left = k == "Left"
    if isMac and meta:
      d.moveCarets(shift, proc(c: Caret): Pos = (if left: d.smartHome(c.head) else: pos(c.head.line, d.buf.lines[c.head.line].len)))
    elif wordMod:
      d.moveCarets(shift, proc(c: Caret): Pos =
        let line = d.buf.lines[c.head.line]
        if left:
          if c.head.col == 0 and c.head.line > 0: pos(c.head.line - 1, d.buf.lines[c.head.line - 1].len)
          else: pos(c.head.line, wordLeft(line, c.head.col))
        else:
          if c.head.col >= line.len and c.head.line < d.buf.lines.high: pos(c.head.line + 1, 0)
          else: pos(c.head.line, wordRight(line, c.head.col)))
    else:
      d.collapseOrMove(shift, left, proc(c: Caret): Pos =
        let line = d.buf.lines[c.head.line]
        if left:
          if c.head.col == 0: (if c.head.line > 0: pos(c.head.line - 1, d.buf.lines[c.head.line - 1].len) else: c.head)
          else: pos(c.head.line, prevCol(line, c.head.col))
        else:
          if c.head.col >= line.len: (if c.head.line < d.buf.lines.high: pos(c.head.line + 1, 0) else: c.head)
          else: pos(c.head.line, nextCol(line, c.head.col)))
    closeCompletion()
    afterChange()
    return true
  of "Up", "Down":
    let delta = if k == "Up": -1 else: 1
    if isMac and meta:
      d.moveCarets(shift, proc(c: Caret): Pos = (if delta < 0: pos(0, 0) else: d.buf.lastPos))
      afterChange(); return true
    if ctrl and not isMac:
      # Scroll by a line, the caret stays.
      d.scrollTop = max(0.0, d.scrollTop + float(delta) * v.lineH)
      syncScroll(d); requestPaint(); return true
    d.moveVertical(delta, shift)
    closeCompletion()
    afterChange()
    return true
  of "PageUp", "PageDown":
    let delta = (if k == "PageUp": -1 else: 1) * pageRows()
    d.moveVertical(delta, shift)
    d.scrollTop = max(0.0, d.scrollTop + float(delta) * v.lineH)
    syncScroll(d)
    afterChange()
    return true
  of "Home", "End":
    if ctrl or meta:
      d.moveCarets(shift, proc(c: Caret): Pos = (if k == "Home": pos(0, 0) else: d.buf.lastPos))
    else:
      d.moveCarets(shift, proc(c: Caret): Pos =
        if k == "Home": d.smartHome(c.head) else: pos(c.head.line, d.buf.lines[c.head.line].len))
    afterChange()
    return true
  of "Backspace":
    if meta and isMac: return false
    d.backspace(wordMod, now())
    edited()
    if v.completion != nil: openCompletion(true)
    return true
  of "Delete":
    d.deleteForward(wordMod, now())
    edited()
    return true
  of "Enter":
    if ctrl or alt or meta or shift: return false
    if templateKey != nil and templateKey(d, "Enter", false): return true
    d.enter(now())
    closeCompletion()
    edited()
    return true
  of "Tab":
    if ctrl or alt or meta: return false
    if templateKey != nil and templateKey(d, "Tab", shift): return true
    if not shift and expandAbbreviation != nil and expandAbbreviation(d): return true
    if shift: d.indentLines(true, now()) else: d.tabKey(now())
    edited()
    return true
  of "Escape":
    if v.completion != nil and v.completion.open:
      closeCompletion(); return true
    if templateKey != nil: discard templateKey(d, "Escape", false)
    if v.findOpen:
      v.findOpen = false
      v.findBar.hidden = true
      requestPaint()
      return true
    if d.carets.len > 1:
      d.carets = @[d.carets[^1]]
      afterChange(); return true
    if d.primary.hasSel:
      d.carets[^1].anchor = d.carets[^1].head
      afterChange(); return true
    return false
  else:
    return false

# --------------------------------------------------------------- mouse --

proc max0(p: Pos, d: Doc): Pos =
  if p.line > d.buf.lines.high: pos(d.buf.lines.high, d.buf.lines[^1].len) else: p

proc cellAt(clientX: float, d: Doc): int =
  let r = v.canvas.rect
  max(0, int(round((clientX - r.left - v.textX + d.scrollLeft) / v.charW)))

proc columnSelect(d: Doc, line, cell: int) =
  ## Alt+drag: one caret per line between the origin and here.
  let a = min(v.colOriginLine, line)
  let z = max(v.colOriginLine, line)
  var cs: seq[Caret]
  for l in a .. z:
    let s = d.buf.lines[l]
    cs.add Caret(anchor: pos(l, colAtCell(s, v.colOriginCell)), head: pos(l, colAtCell(s, cell)), goal: -1)
  if v.colOriginLine > line:
    var rev: seq[Caret]
    for i in countdown(cs.high, 0): rev.add cs[i]
    cs = rev
  d.carets = cs

proc dragTo(p: Pos) =
  let d = active
  if v.drag == dmColumn:
    columnSelect(d, p.line, cellAt(v.lastPX, d))
    afterChange(scroll = false)
    return
  if v.drag == dmText:
    v.dndTarget = p
    requestPaint()
    return
  var c = d.carets[^1]
  case v.drag
  of dmChar: c.head = p
  of dmWord:
    let (a, b) = d.wordRange(p)
    if p < v.dragOrigin:
      c.anchor = v.dragOriginEnd; c.head = a
    else:
      c.anchor = v.dragOrigin; c.head = (if a == b: p else: b)
  of dmLine, dmGutter:
    if p.line < v.dragOrigin.line:
      c.anchor = pos(v.dragOrigin.line + 1, 0).max0(d)
      if v.dragOrigin.line + 1 > d.buf.lines.high: c.anchor = pos(v.dragOrigin.line, d.buf.lines[v.dragOrigin.line].len)
      c.head = pos(p.line, 0)
    else:
      c.anchor = pos(v.dragOrigin.line, 0)
      c.head = if p.line + 1 <= d.buf.lines.high: pos(p.line + 1, 0) else: pos(p.line, d.buf.lines[p.line].len)
  else: discard
  d.carets[^1] = c
  afterChange(scroll = false)

proc gotoDeclarationAt*(d: Doc, p: Pos): bool

var dragListeners: seq[int32]

proc onPointerMove(e: Event)
proc onPointerUp(e: Event)

proc stopAutoScroll() =
  if v.autoTimer != 0:
    clearTimeout(v.autoTimer)
    v.autoTimer = 0

proc autoScroll() =
  ## While a drag is above or below the editor, keep scrolling and
  ## extending, faster the farther out the pointer is.
  v.autoTimer = 0
  let d = active
  if d == nil or v.drag == dmNone: return
  let r = v.canvas.rect
  let y = v.lastPY - r.top
  var delta = 0.0
  if y < 0: delta = -clamp(-y / 3, 2.0, v.lineH * 3)
  elif y > v.h: delta = clamp((y - v.h) / 3, 2.0, v.lineH * 3)
  if delta == 0: return
  d.scrollTop = clamp(d.scrollTop + delta, 0.0, max(0.0, float(v.vis.len) * v.lineH - v.lineH))
  syncScroll(d)
  let (p, _) = posAt(v.lastPX, clamp(v.lastPY, r.top + 1, r.bottom - 1))
  dragTo(p)
  v.autoTimer = setTimeout(30, autoScroll)

proc followDrag(pointerId: float) =
  ## iPad Safari may ignore setPointerCapture for a mouse or trackpad, so a
  ## fast drag outruns the canvas: during a
  ## drag the document follows that pointer.
  for l in dragListeners: off(l)
  dragListeners.setLen(0)
  let moveL = proc(e: Event) =
    if e.pointerId == pointerId and v.drag != dmNone: onPointerMove(e)
  let upL = proc(e: Event) =
    if e.pointerId == pointerId:
      for l in dragListeners: off(l)
      dragListeners.setLen(0)
      onPointerUp(e)
  dragListeners.add document.on("pointermove", moveL, capture = true)
  dragListeners.add document.on("pointerup", upL, capture = true)
  dragListeners.add document.on("pointercancel", upL, capture = true)

proc lineEnd(d: Doc, line: int): Pos =
  if line < d.buf.lines.high: pos(line + 1, 0) else: pos(line, d.buf.lines[line].len)

proc stripeClick(d: Doc, y: float) =
  ## A click on the error stripe goes to the mark there, else that part of the file.
  let total = float(max(1, d.buf.lines.len))
  let usable = v.h - 6
  var best = -1
  var bestDist = 6.0
  var targets: seq[(int, int)]
  for p in d.problems: targets.add (p.line, p.col)
  if v.findOpen:
    for (mp, _) in v.matches: targets.add (mp.line, mp.col)
  if v.usageDoc == d:
    for u in v.usage: targets.add (u.line, u.col)
  for i, (l, _) in targets:
    let my = 3 + float(l) / total * usable
    if abs(my - y) < bestDist:
      bestDist = abs(my - y); best = i
  if best >= 0:
    let p = d.buf.clamp(pos(targets[best][0], targets[best][1]))
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    afterChange(center = true)
  else:
    let line = clamp(int((y - 3) / usable * total), 0, d.buf.lines.high)
    d.scrollTop = max(0.0, float(displayIndex(line)) * v.lineH - v.h / 2)
    syncScroll(d)
    requestPaint()

proc insideSelection(d: Doc, p: Pos): bool =
  for c in d.carets:
    if c.hasSel and c.selFrom <= p and p < c.selTo: return true

var runFromGutter*: proc(path: string)

proc onPointerDown(e: Event) =
  let d = active
  if d == nil: return
  if e.pointerType == "touch":
    # Let single-finger drags scroll the native .ed-scroller; taps place the caret on pointerup.
    v.touchTracking = true
    v.touchId = e.pointerId
    v.touchStartX = e.clientX
    v.touchStartY = e.clientY
    v.touchMoved = false
    return
  if e.button == 2: return
  if e.button != 0 and e.button != 1: return
  e.preventDefault()
  v.input.focus(preventScroll = true)
  closeCompletion()
  v.lastPX = e.clientX
  v.lastPY = e.clientY
  let r = v.canvas.rect
  let x = e.clientX - r.left
  let y = e.clientY - r.top
  # Count clicks ourselves: pointer events always report detail 0.
  let t = now()
  if t - v.lastClickAt < 450 and abs(e.clientX - v.lastClickX) < 5 and abs(e.clientY - v.lastClickY) < 5:
    v.clickCount = (if v.clickCount >= 3: 1 else: v.clickCount + 1)
  else: v.clickCount = 1
  v.lastClickAt = t
  v.lastClickX = e.clientX
  v.lastClickY = e.clientY
  let clicks = v.clickCount
  if x > v.w - 9:
    stripeClick(d, y)
    return
  # A sticky line goes to its header.
  if y < float(v.sticky.len) * v.lineH and e.button == 0:
    let l = v.sticky[clamp(int(y / v.lineH), 0, v.sticky.high)]
    let p = pos(l, leadingSpace(d.buf.lines[l]))
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    d.scrollTop = max(0.0, float(displayIndex(l)) * v.lineH - float(max(0, v.sticky.find(l))) * v.lineH)
    syncScroll(d)
    afterChange(scroll = false)
    return
  let (p, inGutter) = posAt(e.clientX, e.clientY)
  if e.button == 1:
    # Middle button: column selection, as Alt+drag.
    v.drag = dmColumn
    v.colOriginLine = p.line
    v.colOriginCell = cellAt(e.clientX, d)
    columnSelect(d, p.line, v.colOriginCell)
    followDrag(e.pointerId)
    afterChange(scroll = false)
    return
  if inGutter:
    if x < 16 and isRunLine(d, p.line):
      if runFromGutter != nil: runFromGutter(d.path)
      return
    if x > v.gutterW - 20:
      if d.toggleFold(p.line):
        updateSpacer(d)
        requestPaint()
      return
    v.drag = dmGutter
    v.dragOrigin = p
    if e.shiftKey:
      d.carets = @[Caret(anchor: d.primary.anchor, head: lineEnd(d, p.line), goal: -1)]
    else:
      d.carets = @[Caret(anchor: pos(p.line, 0), head: lineEnd(d, p.line), goal: -1)]
    v.canvas.call("setPointerCapture", e.pointerId)
    followDrag(e.pointerId)
    afterChange(scroll = false)
    return
  let modLink = if isMac: e.metaKey else: e.ctrlKey
  if modLink and not e.shiftKey and not e.altKey and clicks == 1:
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    afterChange(scroll = false)
    discard gotoDeclarationAt(d, p)
    return
  if e.altKey and e.shiftKey:
    # Alt+Shift+click adds (or removes) a caret.
    var removed = false
    for i in countdown(d.carets.high, 0):
      if d.carets[i].head == p and d.carets.len > 1:
        d.carets.delete(i); removed = true
    if not removed: d.carets.add Caret(anchor: p, head: p, goal: -1)
    v.drag = dmChar
    v.dragOrigin = p
  elif e.altKey:
    # Alt+drag: column (block) selection.
    v.drag = dmColumn
    v.colOriginLine = p.line
    v.colOriginCell = cellAt(e.clientX, d)
    columnSelect(d, p.line, v.colOriginCell)
  elif clicks >= 3:
    d.carets = @[Caret(anchor: pos(p.line, 0), head: lineEnd(d, p.line), goal: -1)]
    v.drag = dmLine
    v.dragOrigin = p
  elif clicks == 2:
    let (a, b) = d.wordRange(p)
    d.carets = @[Caret(anchor: a, head: (if a == b: p else: b), goal: -1)]
    v.drag = dmWord
    v.dragOrigin = a
    v.dragOriginEnd = b
  elif e.shiftKey:
    d.carets = @[Caret(anchor: d.primary.anchor, head: p, goal: -1)]
    v.drag = dmChar
  elif not d.readOnly and d.insideSelection(p):
    # Pressed on a selection: dragging moves the text (Ctrl copies).
    v.drag = dmText
    v.dndActive = false
    v.dndTarget = p
    v.dndStartX = e.clientX
    v.dndStartY = e.clientY
  else:
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    v.drag = dmChar
  v.canvas.call("setPointerCapture", e.pointerId)
  followDrag(e.pointerId)
  afterChange(scroll = false)

proc showTip(text: string, x, y: float) =
  v.tip.text = text
  v.tip.hidden = false
  v.tip.style("left", $x & "px")
  v.tip.style("top", $y & "px")

proc onPointerMove(e: Event) =
  let d = active
  if d == nil: return
  v.lastPX = e.clientX
  v.lastPY = e.clientY
  let (p, inGutter) = posAt(e.clientX, e.clientY)
  if v.drag != dmNone:
    if v.drag == dmText and not v.dndActive:
      if abs(e.clientX - v.dndStartX) + abs(e.clientY - v.dndStartY) < 5: return
      v.dndActive = true
      v.canvas.style("cursor", "default")
    dragTo(p)
    let r = v.canvas.rect
    let y = e.clientY - r.top
    if (y < 0 or y > v.h) and v.autoTimer == 0: v.autoTimer = setTimeout(30, autoScroll)
    return
  let hl = if inGutter: p.line else: -1
  if hl != v.hoverLine:
    v.hoverLine = hl
    requestPaint()
  # Ctrl+hover: a link to the declaration.
  let modLink = if isMac: e.metaKey else: e.ctrlKey
  var link = (0, 0, 0)
  if modLink and not inGutter:
    let (name, a, b, _) = d.identAt(p)
    if name.len > 0 and d.tokenKindAt(p) in {tkIdent, tkFunction, tkType, tkBuiltin, tkBacktick, tkPreproc}:
      link = (p.line, a, b)
  if link != v.linkWord:
    v.linkWord = link
    v.canvas.style("cursor", if link[2] > link[1]: "pointer" else: "text")
    requestPaint()
  # Problem tooltips.
  if v.tipTimer != 0: clearTimeout(v.tipTimer)
  v.tip.hidden = true
  if not inGutter:
    var msg = ""
    for pr in d.problems:
      if pr.line == p.line and p.col >= pr.col - 1 and p.col <= pr.col + 24: msg = pr.message
    if msg.len > 0:
      let cx = e.clientX
      let cy = e.clientY
      v.tipTimer = setTimeout(400, proc() = showTip(msg, cx + 4, cy + 18))

proc dropText(d: Doc, copy: bool) =
  ## Ends a drag of selected text: moves it (or copies it) to the drop point.
  let target = d.buf.clamp(v.dndTarget)
  let c = d.primary
  if not c.hasSel: return
  if not copy and c.selFrom <= target and target <= c.selTo: return
  let text = d.buf.textRange(c.selFrom, c.selTo)
  d.buf.beginStep("drag", d.caretPairs, now())
  var start = target
  if copy:
    discard d.buf.insert(target, text)
  elif c.selTo <= target:
    # Insert first (after the selection), then delete before it.
    discard d.buf.insert(target, text)
    discard d.buf.replace(c.selFrom, c.selTo, "")
    let removedLines = c.selTo.line - c.selFrom.line
    if target.line == c.selTo.line:
      start = pos(c.selFrom.line, c.selFrom.col + target.col - c.selTo.col)
    else:
      start = pos(target.line - removedLines, target.col)
  else:
    discard d.buf.replace(c.selFrom, c.selTo, "")
    discard d.buf.insert(target, text)
  d.carets = @[Caret(anchor: start, head: endOf(start, text), goal: -1)]
  d.buf.endStep(d.caretPairs)

proc onPointerUp(e: Event) =
  stopAutoScroll()
  let d = active
  if v.drag == dmText and d != nil:
    if v.dndActive:
      dropText(d, if isMac: e.altKey else: e.ctrlKey)
      v.drag = dmNone
      v.dndActive = false
      v.canvas.style("cursor", "text")
      docChanged()
      afterChange()
      return
    # A click on the selection, not a drag: put the caret there.
    let (p, _) = posAt(e.clientX, e.clientY)
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
  if v.drag != dmNone:
    v.drag = dmNone
    if d != nil: d.normalize()
    afterChange(scroll = false)

proc focused*(): bool = v != nil and v.focused

proc focusInput*() =
  if v != nil: v.input.focus(preventScroll = true)

proc resize*() =
  if v == nil: return
  v.w = v.scroller.getNum("clientWidth")
  v.h = v.scroller.getNum("clientHeight")
  v.dpr = max(1.0, window.getNum("devicePixelRatio"))
  v.canvas.setProp("width", round(v.w * v.dpr))
  v.canvas.setProp("height", round(v.h * v.dpr))
  v.canvas.style("width", $v.w & "px")
  v.canvas.style("height", $v.h & "px")
  if active != nil: updateSpacer(active)
  requestPaint()

proc layoutChanged*() =
  ## Soft wrap, hints or the font changed: rows and widths are redone.
  v.visDoc = nil
  v.inlayDoc = nil
  if active != nil:
    updateSpacer(active)
    syncScroll(active)
  placeInput()
  requestPaint()

proc showDoc*(d: Doc) =
  ## Puts a document in the editor.
  active = d
  closeCompletion()
  v.host.toggleClass("empty", d == nil)
  if d == nil:
    requestPaint(); return
  updateSpacer(d)
  syncScroll(d)
  v.usage.setLen(0)
  if v.findOpen: computeMatches()
  afterChange(scroll = false)

proc buildFindBar() =
  v.findBar = div0("find-bar")
  v.findBar.hidden = true
  let row1 = div0("find-row")
  v.findField = h("input", "find-input")
  v.findField.setAttribute("placeholder", "Search")
  v.findField.setAttribute("spellcheck", "false")
  v.findCount = span("find-count")
  proc toggle(label, title: string, get: proc(): bool, set: proc(b: bool)): Node =
    let b = h("button", "find-opt", label)
    b.setAttribute("title", title)
    b.onClick(proc() =
      set(not get())
      b.toggleClass("on", get())
      computeMatches())
    b
  let caseBtn = toggle("Cc", "Match Case", proc(): bool = v.findCase, proc(x: bool) = v.findCase = x)
  let wordBtn = toggle("W", "Words", proc(): bool = v.findWord, proc(x: bool) = v.findWord = x)
  let prev = h("button", "tool-btn")
  prev.appendChild(icon("general/up"))
  prev.setAttribute("title", "Previous Occurrence (Shift+F3)")
  let next = h("button", "tool-btn")
  next.appendChild(icon("general/down"))
  next.setAttribute("title", "Next Occurrence (F3)")
  let closeB = h("button", "tool-btn")
  closeB.appendChild(icon("general/close"))
  row1.kids(icon("general/search", "ic find-icon"), v.findField, caseBtn, wordBtn, v.findCount, prev, next, closeB)
  let row2 = div0("find-row replace-row")
  v.replaceField = h("input", "find-input")
  v.replaceField.setAttribute("placeholder", "Replace")
  v.replaceField.setAttribute("spellcheck", "false")
  let rep = h("button", "btn small", "Replace")
  let repAll = h("button", "btn small", "Replace All")
  row2.kids(icon("general/edit", "ic find-icon"), v.replaceField, rep, repAll)
  v.findBar.kids(row1, row2)
  v.findField.on("input", proc(e: Event) = computeMatches())
  v.findField.on("keydown", proc(e: Event) =
    if e.key == "Enter":
      e.preventDefault()
      gotoMatch(if e.shiftKey: -1 else: 1)
    elif e.key == "Escape":
      e.preventDefault(); e.stopPropagation()
      v.findOpen = false
      v.findBar.hidden = true
      requestPaint()
      focusInput())
  prev.onClick(proc() = gotoMatch(-1))
  next.onClick(proc() = gotoMatch(1))
  closeB.onClick(proc() =
    v.findOpen = false
    v.findBar.hidden = true
    requestPaint()
    focusInput())
  rep.onClick(proc() =
    let d = active
    if d == nil or d.readOnly: return
    if v.matchVersion != d.buf.version: computeMatches()
    if v.matches.len == 0: return
    let (mp, n) = v.matches[clamp(v.matchCur, 0, v.matches.high)]
    d.buf.beginStep("replace", d.caretPairs, now())
    let e2 = d.buf.replace(mp, pos(mp.line, mp.col + n), v.replaceField.value)
    d.carets = @[Caret(anchor: e2, head: e2, goal: -1)]
    d.buf.endStep(d.caretPairs)
    edited()
    computeMatches()
    gotoMatch(1))
  repAll.onClick(proc() =
    let d = active
    if d == nil or d.readOnly: return
    computeMatches()
    let n = v.matches.len
    d.buf.beginStep("replace", d.caretPairs, now())
    for i in countdown(v.matches.high, 0):
      let (mp, len) = v.matches[i]
      discard d.buf.replace(mp, pos(mp.line, mp.col + len), v.replaceField.value)
    for c in d.carets.mitems:
      c.anchor = d.buf.clamp(c.anchor); c.head = d.buf.clamp(c.head)
    d.buf.endStep(d.caretPairs)
    edited()
    computeMatches()
    balloon("Replaced " & $n & " occurrence" & (if n == 1: "" else: "s"), "ok"))

proc openFind*(replace: bool) =
  let d = active
  if d == nil: return
  v.findOpen = true
  v.replaceOpen = replace
  v.findBar.hidden = false
  v.findBar.toggleClass("with-replace", replace)
  let p = d.primary
  if p.hasSel and p.selFrom.line == p.selTo.line:
    v.findField.value = d.buf.textRange(p.selFrom, p.selTo)
  elif not p.hasSel:
    let (name, _, _, _) = d.identAt(p.head)
    if name.len > 0 and v.findField.value.len == 0: v.findField.value = name
  v.findField.focus()
  v.findField.call("select")
  computeMatches()

proc openContextMenu(e: Event) =
  ## The editor's right-click menu, as IntelliJ's (EditorPopupMenu).
  e.preventDefault()
  let d = active
  if d == nil: return
  let (p, inGutter) = posAt(e.clientX, e.clientY)
  if not inGutter and not d.insideSelection(p):
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    afterChange(scroll = false)
  v.input.focus(preventScroll = true)
  let m = newListPopup("menu")
  var items: seq[PopupItem]
  proc add(text, id: string, header = false) =
    var enabled = true
    if registry.hasKey(id): enabled = registry[id].isEnabled
    items.add PopupItem(text: text, key: id, right: prettyKey(shortcutOf(id)), disabled: not enabled,
                        header: (if header: " " else: ""),
                        icon: (if registry.hasKey(id): registry[id].icon else: ""))
  add("Show Context Actions", "code.showIntentions")
  add("Paste", "editor.paste", true)
  add("Copy", "editor.copy")
  add("Cut", "editor.cut")
  add("Paste from History…", "code.pasteFromHistory")
  add("Copy Path", "editor.copyPath")
  add("Go to Declaration or Usages", "navigate.declaration", true)
  add("Find Usages", "find.usages")
  add("Quick Documentation", "code.quickDocumentation")
  add("Rename…", "refactor.rename")
  add("Surround With…", "code.surroundWith", true)
  add("Insert Live Template…", "code.insertLiveTemplate")
  add("Toggle Bookmark", "navigate.toggleBookmark")
  add("Comment with Line Comment", "code.commentLine")
  add("Reformat Code", "code.reformat")
  add("Collapse", "code.fold", true)
  add("Expand", "code.unfold")
  add("Collapse All", "code.foldAll")
  if d.lang == langNim or d.path.endsWith(".py") or d.path.endsWith(".html") or d.path.endsWith(".htm"):
    add("Show Web Routes Diagram", "diagram.showRoutes", true)
  if d.lang == langNim and not d.readOnly:
    add("Run '" & d.path.split('/')[^1] & "'", "run.runContext", true)
  add("Select All", "editor.selectAll", true)
  m.setItems(items)
  m.onPick = proc(it: PopupItem, how: string) =
    m.close()
    if runAction != nil: discard runAction(it.key)
  m.place(e.clientX, e.clientY)

proc initEditor*(host: Node) =
  v = View(rec: newCtx(), hoverLine: -1, dpr: 1)
  v.host = host
  host.addClass("editor-host")
  buildFindBar()
  host.appendChild(v.findBar)
  let body = div0("editor-body")
  v.scroller = div0("ed-scroller")
  v.canvas = h("canvas", "ed-canvas")
  v.spacer = div0("ed-spacer")
  v.scroller.kids(v.canvas, v.spacer)
  v.input = h("textarea", "ed-input")
  for (k, val) in [("autocomplete", "off"), ("autocorrect", "off"), ("autocapitalize", "off"),
                   ("spellcheck", "false"), ("aria-label", "Editor"), ("wrap", "off")]:
    v.input.setAttribute(k, val)
  v.widget = div0("insp-widget")
  v.tip = div0("ed-tip")
  v.tip.hidden = true
  body.kids(v.scroller, v.input, v.widget)
  host.appendChild(body)
  document.getNode("body").appendChild(v.tip)
  v.ctx = context2d(v.canvas, alpha = false)
  measureFont()
  loadPalette()
  let onScroll = proc(e: Event) =
    let d = active
    if d == nil: return
    d.scrollTop = v.scroller.getNum("scrollTop")
    d.scrollLeft = v.scroller.getNum("scrollLeft")
    placeInput()
    requestPaint()
  v.scroller.on("scroll", onScroll, passive = true)
  v.canvas.on("pointerdown", onPointerDown)
  v.canvas.on("contextmenu", openContextMenu)
  let zoom = proc(e: Event) =
    # Ctrl+wheel (and a trackpad pinch) changes the editor font size.
    if not (e.ctrlKey or (isMac and e.metaKey)): return
    e.preventDefault()
    v.zoomRest -= e.deltaY
    let steps = int(v.zoomRest / 40)
    if steps == 0: return
    v.zoomRest -= float(steps) * 40
    settings.fontSize = clamp(settings.fontSize + steps, 8, 40)
    measureFont()
    resize()
    revealCaret()
    if persistLayout != nil: persistLayout()
  v.scroller.on("wheel", zoom, passive = false)
  v.canvas.on("pointermove", proc(e: Event) =
    if v.touchTracking and e.pointerId == v.touchId:
      if abs(e.clientX - v.touchStartX) > 8 or abs(e.clientY - v.touchStartY) > 8:
        v.touchMoved = true
      return
    if v.drag == dmNone: onPointerMove(e))
  v.canvas.on("pointerup", proc(e: Event) =
    if not (v.touchTracking and e.pointerId == v.touchId): return
    let moved = v.touchMoved
    v.touchTracking = false
    if moved: return
    let d = active
    if d == nil: return
    closeCompletion()
    let (p, inGutter) = posAt(e.clientX, e.clientY)
    let r = v.canvas.rect
    let x = e.clientX - r.left
    if inGutter:
      if x < 16 and isRunLine(d, p.line):
        if runFromGutter != nil: runFromGutter(d.path)
        return
      if x > v.gutterW - 20:
        if d.toggleFold(p.line):
          updateSpacer(d)
          requestPaint()
        return
    let t = now()
    if t - v.lastClickAt < 450 and abs(e.clientX - v.lastClickX) < 18 and abs(e.clientY - v.lastClickY) < 18:
      v.clickCount = (if v.clickCount >= 3: 1 else: v.clickCount + 1)
    else: v.clickCount = 1
    v.lastClickAt = t; v.lastClickX = e.clientX; v.lastClickY = e.clientY
    if v.clickCount >= 3:
      d.carets = @[Caret(anchor: pos(p.line, 0), head: lineEnd(d, p.line), goal: -1)]
    elif v.clickCount == 2:
      let (a, b) = d.wordRange(p)
      d.carets = @[Caret(anchor: a, head: (if a == b: p else: b), goal: -1)]
    else:
      d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    afterChange(scroll = false)
    v.input.focus(preventScroll = true))
  v.canvas.on("pointercancel", proc(e: Event) =
    if v.touchTracking and e.pointerId == v.touchId: v.touchTracking = false)
  v.canvas.on("pointerleave", proc(e: Event) =
    if v.hoverLine >= 0:
      v.hoverLine = -1
      requestPaint()
    v.tip.hidden = true)
  v.input.on("focus", proc(e: Event) =
    v.focused = true
    restartBlink()
    requestPaint())
  v.input.on("blur", proc(e: Event) =
    v.focused = false
    if v.linkWord[2] > 0: v.linkWord = (0, 0, 0)
    requestPaint())
  v.input.on("keydown", proc(e: Event) =
    if v.composing: return
    if editorKey(e):
      e.preventDefault()
      e.stopPropagation())
  v.input.on("keyup", proc(e: Event) =
    if v.linkWord[2] > 0 and not (e.ctrlKey or e.metaKey):
      v.linkWord = (0, 0, 0)
      v.canvas.style("cursor", "text")
      requestPaint())
  v.input.on("compositionstart", proc(e: Event) = v.composing = true)
  v.input.on("compositionend", proc(e: Event) =
    v.composing = false
    let t = v.input.value
    v.input.value = ""
    let d = active
    if d != nil and t.len > 0:
      d.insertPlain(t, now())
      edited())
  v.input.on("input", proc(e: Event) =
    if v.composing: return
    let t = v.input.value
    v.input.value = ""
    let d = active
    if d == nil or d.readOnly or t.len == 0: return
    if t.len == 1 or (t.len <= 4 and runeLen(t[0]) == t.len): d.typeText(t, now())
    else: d.insertPlain(t, now())
    edited()
    # Completion as you type, after a letter.
    if isWordChar(t[^1]) or t == ".": openCompletion(true)
    elif v.completion != nil: closeCompletion())
  v.input.on("copy", proc(e: Event) =
    if active == nil: return
    e.preventDefault()
    let t = copyText(false)
    remember(t)
    e.eventObject.getNode("clipboardData").call("setData", "text/plain", t))
  v.input.on("cut", proc(e: Event) =
    if active == nil: return
    e.preventDefault()
    let t = copyText(true)
    remember(t)
    e.eventObject.getNode("clipboardData").call("setData", "text/plain", t))
  v.input.on("paste", proc(e: Event) =
    e.preventDefault()
    let t = e.eventObject.getNode("clipboardData").invoke("getData", "text/plain").toStr
    paste(t))
  let observer = construct("ResizeObserver", callback(proc(e: Event) = resize()))
  observer.call("observe", v.scroller)
  # Re-measure once the editor font has loaded: load it now (a canvas alone
  # may not start the download), and again whenever fonts finish loading.
  let fonts = document.getNode("fonts")
  let remeasure = proc(e: Event) =
    measureFont()
    if active != nil: updateSpacer(active)
    placeInput()
    requestPaint()
  fonts.on("loadingdone", remeasure)
  for f in [v.font, v.fontItalic]:
    let promise = fonts.invoke("load", f).toNode
    promise.call("then", callback(remeasure))
    promise.release()
  fonts.getNode("ready").call("then", callback(remeasure))
  resize()

# ------------------------------------------------------ declarations --

var chooseTargets*: proc(title: string, targets: seq[Target], x, y: float)

proc caretClient*(): (float, float) =
  let d = active
  let r = v.canvas.rect
  let p = d.primary.head
  (r.left + xOf(d, p), r.top + lineTop(rowOf(p), d) + v.lineH)

proc pushBack*() =
  let d = active
  if d == nil: return
  let p = d.primary.head
  let loc = Location(path: d.path, line: p.line, col: p.col)
  if backStack.len == 0 or backStack[^1] != loc: backStack.add loc
  if backStack.len > 100: backStack.delete(0)
  forwardStack.setLen(0)

proc gotoDeclarationAt*(d: Doc, p: Pos): bool =
  let (name, a, _, member) = d.identAt(p)
  if name.len == 0: return false
  var targets = findDecls(d.path, p.line, a, name, member)
  if targets.len == 0 and member: targets = findDecls(d.path, p.line, a, name, false)
  # On the declaration itself: show its usages instead, as IntelliJ does.
  if targets.len > 0 and targets[0].path == d.path and targets[0].sym.line == p.line and
      targets[0].sym.col <= a and a <= targets[0].sym.col + name.len:
    if runAction != nil: discard runAction("find.usages")
    return true
  if targets.len == 0:
    balloon("Cannot find declaration to go to", "warning", 2500)
    return false
  if targets.len == 1:
    pushBack()
    openFile(targets[0].path, targets[0].sym.line, targets[0].sym.col)
    return true
  let (x, y) = caretClient()
  if chooseTargets != nil: chooseTargets("Choose Declaration of " & name, targets, x, y)
  true
