## Editing on a document, with no view: multi-caret typing and deleting,
## caret movement, IntelliJ's line commands (duplicate, delete, move, join,
## comment), extend selection, smart indentation. The editor view calls
## these and repaints; tests call them directly.

import std/[strutils, algorithm]
import textbuf, lexer, state

proc indentUnit*(d: Doc): int = (if d.lang == langNim: 2 else: 4)

proc hasSel*(c: Caret): bool = c.anchor != c.head
proc selFrom*(c: Caret): Pos = min(c.anchor, c.head)
proc selTo*(c: Caret): Pos = max(c.anchor, c.head)

proc caretPairs*(d: Doc): seq[(Pos, Pos)] =
  for c in d.carets: result.add (c.anchor, c.head)

proc setCaretPairs*(d: Doc, ps: seq[(Pos, Pos)]) =
  if ps.len == 0: return
  d.carets.setLen(0)
  for (a, h) in ps: d.carets.add Caret(anchor: d.buf.clamp(a), head: d.buf.clamp(h), goal: -1)

proc normalize*(d: Doc) =
  ## Sorts carets and merges overlapping ones; the primary stays last.
  if d.carets.len <= 1: return
  let prim = d.carets[^1]
  var cs = d.carets
  cs.sort(proc(a, b: Caret): int =
    if a.selFrom < b.selFrom: -1 elif b.selFrom < a.selFrom: 1 else: 0)
  var merged: seq[Caret]
  for c in cs:
    if merged.len > 0 and (c.selFrom < merged[^1].selTo or c.selFrom == merged[^1].selTo and
        (not c.hasSel and not merged[^1].hasSel or c.selFrom == merged[^1].selFrom)):
      let a = min(merged[^1].selFrom, c.selFrom)
      let z = max(merged[^1].selTo, c.selTo)
      let forward = merged[^1].anchor <= merged[^1].head
      merged[^1] = Caret(anchor: (if forward: a else: z), head: (if forward: z else: a), goal: -1)
    else: merged.add c
  # Keep the primary caret last.
  var pi = -1
  for i, c in merged:
    if c.selFrom <= prim.head and prim.head <= c.selTo: pi = i
  if pi >= 0 and pi != merged.high:
    let p = merged[pi]
    merged.delete(pi)
    merged.add p
  d.carets = merged

proc shift(p: var Pos, z, e: Pos) =
  ## Moves `p` (at or after `z`) as the text [.., z) became [.., e).
  if p.line == z.line and p.col >= z.col:
    p = pos(e.line, e.col + p.col - z.col)
  elif p.line > z.line:
    p.line += e.line - z.line

proc editAll*(d: Doc, kind: string, now: float,
              fn: proc(c: Caret): (Pos, Pos, string, Pos)) =
  ## For every caret, replaces [a, z) by text and puts the caret at the
  ## returned position (relative: before the edit). Bottom-up, so earlier
  ## carets stay valid; later ones are shifted.
  if d.readOnly: return
  d.normalize()
  d.buf.beginStep(kind, d.caretPairs, now)
  var order = newSeq[int](d.carets.len)
  for i in 0 ..< order.len: order[i] = i
  order.sort(proc(a, b: int): int =
    if d.carets[a].selFrom < d.carets[b].selFrom: 1 elif d.carets[b].selFrom < d.carets[a].selFrom: -1 else: 0)
  var placed = newSeq[Pos](d.carets.len)
  var done: seq[int]
  for i in order:
    let (a, z, text, caretAt) = fn(d.carets[i])
    let e = d.buf.replace(a, z, text)
    placed[i] = caretAt
    for j in done: shift(placed[j], z, e)
    done.add i
  for i in 0 ..< d.carets.len:
    d.carets[i] = Caret(anchor: placed[i], head: placed[i], goal: -1)
  d.normalize()
  d.buf.endStep(d.caretPairs)

proc lineIndent*(d: Doc, line: int): int = leadingSpace(d.buf.lines[line])

proc opensBlock(d: Doc, before: string): bool =
  let t = before.strip(leading = false)
  if t.len == 0: return false
  if d.lang == langNim:
    if t[^1] in {':', '=', '(', '[', '{'}: return true
    let w = t.strip.split(' ')[0]
    return w in ["type", "const", "let", "var", "import"] and t.strip == w
  t[^1] in {'{', '(', '['}

proc newlineText*(d: Doc, at: Pos): (string, int) =
  ## The text Enter inserts at `at` and where the caret goes in it.
  let line = d.buf.lines[at.line]
  let before = line[0 ..< at.col]
  var ind = leadingSpace(line)
  if ind > at.col: ind = at.col
  var pad = line[0 ..< ind]
  if d.opensBlock(before): pad.add spaces(d.indentUnit)
  let after = line[at.col .. ^1]
  if after.len > 0 and after[0] in {'}', ')', ']'} and before.strip(leading = false).len > 0 and
      before.strip(leading = false)[^1] in {'{', '(', '['}:
    # Between a pair: the closing one goes on its own line.
    let closePad = line[0 ..< ind]
    return ("\n" & pad & "\n" & closePad, 1 + pad.len)
  ("\n" & pad, 1 + pad.len)

const Pairs = [('(', ')'), ('[', ']'), ('{', '}'), ('"', '"'), ('\'', '\'')]

proc closerOf(c: char): char =
  for (o, z) in Pairs:
    if o == c: return z
  '\0'

proc isCloser(c: char): bool = c in {')', ']', '}', '"', '\''}

proc typeText*(d: Doc, text: string, now: float) =
  ## Typing: replaces selections, pairs brackets and quotes, steps over a
  ## closing character that is already there.
  let single = text.len == 1
  d.editAll("type", now, proc(c: Caret): (Pos, Pos, string, Pos) =
    let a = c.selFrom
    let z = c.selTo
    let line = d.buf.lines[a.line]
    if single and not c.hasSel:
      let ch = text[0]
      let next = if a.col < line.len: line[a.col] else: '\0'
      if isCloser(ch) and next == ch:
        return (a, a, "", pos(a.line, a.col + 1))
      let closer = closerOf(ch)
      if closer != '\0':
        let prev = if a.col > 0: line[a.col - 1] else: '\0'
        let quote = ch in {'"', '\''}
        let okNext = next in {'\0', ' ', '\t', ')', ']', '}', ',', ';', ':'}
        let okPrev = not quote or not isWordChar(prev)
        if okNext and okPrev and not (ch == '\'' and d.lang == langNim and isWordChar(prev)):
          return (a, a, text & $closer, pos(a.line, a.col + 1))
    if single and c.hasSel and closerOf(text[0]) != '\0' and a.line == z.line:
      # Wrap the selection.
      let inner = d.buf.textRange(a, z)
      return (a, z, text & inner & $closerOf(text[0]), pos(a.line, a.col + 1 + inner.len))
    (a, z, text, endOf(a, text)))

proc insertPlain*(d: Doc, text: string, now: float, kind = "type") =
  ## Inserts text at every caret (paste: one line per caret when they match).
  d.normalize()
  let parts = text.replace("\r\n", "\n").split('\n')
  let perCaret = d.carets.len > 1 and parts.len == d.carets.len
  var starts: seq[Pos]
  for c in d.carets: starts.add c.selFrom
  starts.sort(cmp)
  let whole = text.replace("\r\n", "\n")
  d.editAll(kind, now, proc(c: Caret): (Pos, Pos, string, Pos) =
    let t = if perCaret: parts[max(0, starts.find(c.selFrom))] else: whole
    (c.selFrom, c.selTo, t, endOf(c.selFrom, t)))

proc backspace*(d: Doc, word: bool, now: float) =
  let unit = d.indentUnit
  d.editAll("delete", now, proc(c: Caret): (Pos, Pos, string, Pos) =
    if c.hasSel: return (c.selFrom, c.selTo, "", c.selFrom)
    let p = c.head
    if p.col == 0:
      if p.line == 0: return (p, p, "", p)
      let prev = pos(p.line - 1, d.buf.lines[p.line - 1].len)
      return (prev, p, "", prev)
    let line = d.buf.lines[p.line]
    if word:
      var a = p.col
      while a > 0 and line[a - 1] in {' ', '\t'}: dec a
      if a > 0 and isWordChar(line[a - 1]):
        while a > 0 and isWordChar(line[a - 1]): dec a
      elif a == p.col: a = prevCol(line, a)
      return (pos(p.line, a), p, "", pos(p.line, a))
    if p.col <= leadingSpace(line) and p.col > 0 and line[0 ..< p.col].strip.len == 0:
      # In the indentation: back to the previous indent stop.
      let target = ((p.col - 1) div unit) * unit
      return (pos(p.line, target), p, "", pos(p.line, target))
    let a = prevCol(line, p.col)
    if p.col < line.len and closerOf(line[a]) != '\0' and closerOf(line[a]) == line[p.col] and line[a] != line[p.col] or
        p.col < line.len and line[a] in {'"', '\''} and line[p.col] == line[a]:
      return (pos(p.line, a), pos(p.line, p.col + 1), "", pos(p.line, a))
    (pos(p.line, a), p, "", pos(p.line, a)))

proc deleteForward*(d: Doc, word: bool, now: float) =
  d.editAll("delete", now, proc(c: Caret): (Pos, Pos, string, Pos) =
    if c.hasSel: return (c.selFrom, c.selTo, "", c.selFrom)
    let p = c.head
    let line = d.buf.lines[p.line]
    if p.col >= line.len:
      if p.line >= d.buf.lines.high: return (p, p, "", p)
      return (p, pos(p.line + 1, 0), "", p)
    var z = nextCol(line, p.col)
    if word:
      z = p.col
      while z < line.len and line[z] in {' ', '\t'}: inc z
      if z < line.len and isWordChar(line[z]):
        while z < line.len and isWordChar(line[z]): inc z
      elif z == p.col: z = nextCol(line, z)
    (p, pos(p.line, z), "", p))

proc enter*(d: Doc, now: float) =
  d.editAll("enter", now, proc(c: Caret): (Pos, Pos, string, Pos) =
    let a = c.selFrom
    # Trailing spaces before the caret go.
    var a2 = a
    let line = d.buf.lines[a.line]
    while a2.col > 0 and line[a2.col - 1] == ' ' and line[0 ..< a2.col].strip.len > 0: dec a2.col
    let (text, caretOff) = d.newlineText(a2)
    let ind = caretOff - 1
    (a2, c.selTo, text, pos(a2.line + 1, ind)))

proc selectedLines(c: Caret): (int, int) =
  var a = c.selFrom.line
  var z = c.selTo.line
  if c.hasSel and c.selTo.col == 0 and z > a: dec z
  (a, z)

proc indentLines*(d: Doc, outdent: bool, now: float) =
  let unit = d.indentUnit
  if d.readOnly: return
  d.normalize()
  d.buf.beginStep("indent", d.caretPairs, now)
  var lines: seq[int]
  for c in d.carets:
    let (a, z) = selectedLines(c)
    for l in a .. z:
      if l notin lines: lines.add l
  var newCarets = d.carets
  for l in lines:
    let line = d.buf.lines[l]
    var delta = 0
    if outdent:
      let n = min(leadingSpace(line), unit - (if leadingSpace(line) mod unit == 0: 0 else: unit - leadingSpace(line) mod unit))
      let take = if leadingSpace(line) mod unit == 0: min(unit, leadingSpace(line)) else: leadingSpace(line) mod unit
      discard n
      if take > 0: discard d.buf.replace(pos(l, 0), pos(l, take), "")
      delta = -take
    else:
      if line.strip.len == 0 and lines.len > 1: continue
      discard d.buf.insert(pos(l, 0), spaces(unit))
      delta = unit
    for c in newCarets.mitems:
      if c.anchor.line == l: c.anchor.col = max(0, c.anchor.col + delta)
      if c.head.line == l: c.head.col = max(0, c.head.col + delta)
  d.carets = newCarets
  d.buf.endStep(d.caretPairs)

proc tabKey*(d: Doc, now: float) =
  var multi = false
  for c in d.carets:
    if c.hasSel and c.selFrom.line != c.selTo.line: multi = true
  if multi: d.indentLines(false, now); return
  let unit = d.indentUnit
  d.editAll("type", now, proc(c: Caret): (Pos, Pos, string, Pos) =
    let p = c.selFrom
    let n = unit - (cells(d.buf.lines[p.line], p.col) mod unit)
    (p, c.selTo, spaces(n), pos(p.line, p.col + n)))

# ------------------------------------------------------------- movement --

proc wordLeft*(s: string, col: int): int =
  var i = col
  while i > 0 and s[i - 1] in {' ', '\t'}: dec i
  if i > 0 and isWordChar(s[i - 1]):
    while i > 0 and isWordChar(s[i - 1]): dec i
  elif i > 0:
    let c = s[i - 1]
    while i > 0 and not isWordChar(s[i - 1]) and s[i - 1] notin {' ', '\t'} and s[i - 1] == c: dec i
  i

proc wordRight*(s: string, col: int): int =
  var i = col
  if i < s.len and isWordChar(s[i]):
    while i < s.len and isWordChar(s[i]): inc i
  elif i < s.len and s[i] notin {' ', '\t'}:
    let c = s[i]
    while i < s.len and s[i] == c: inc i
  while i < s.len and s[i] in {' ', '\t'}: inc i
  i

proc moveCarets*(d: Doc, extend: bool, fn: proc(c: Caret): Pos, keepGoal = false) =
  for c in d.carets.mitems:
    let np = d.buf.clamp(fn(c))
    if not keepGoal: c.goal = -1
    c.head = np
    if not extend: c.anchor = np
  d.normalize()

proc collapseOrMove*(d: Doc, extend: bool, left: bool, fn: proc(c: Caret): Pos) =
  ## Left/Right with a selection and no Shift: the caret goes to its edge.
  for c in d.carets.mitems:
    if not extend and c.hasSel:
      let p = if left: c.selFrom else: c.selTo
      c.anchor = p; c.head = p; c.goal = -1
    else:
      let np = d.buf.clamp(fn(c))
      c.head = np
      c.goal = -1
      if not extend: c.anchor = np
  d.normalize()

proc smartHome*(d: Doc, p: Pos): Pos =
  let ind = leadingSpace(d.buf.lines[p.line])
  if p.col == ind and ind > 0: pos(p.line, 0) elif p.col == 0 and ind < d.buf.lines[p.line].len: pos(p.line, ind) else: pos(p.line, ind)

# -------------------------------------------------------- line commands --

proc lineSpans(d: Doc): seq[(int, int)] =
  ## The line ranges the carets cover, merged, top to bottom.
  var spans: seq[(int, int)]
  for c in d.carets: spans.add selectedLines(c)
  spans.sort(proc(a, b: (int, int)): int = cmp(a[0], b[0]))
  for s in spans:
    if result.len > 0 and s[0] <= result[^1][1] + 1: result[^1][1] = max(result[^1][1], s[1])
    else: result.add s

proc duplicate*(d: Doc, now: float) =
  if d.readOnly: return
  var anySel = false
  for c in d.carets:
    if c.hasSel: anySel = true
  if anySel:
    d.editAll("dup", now, proc(c: Caret): (Pos, Pos, string, Pos) =
      let t = d.buf.textRange(c.selFrom, c.selTo)
      (c.selTo, c.selTo, t, c.selTo))
    return
  d.buf.beginStep("dup", d.caretPairs, now)
  let spans = d.lineSpans()
  var added = 0
  var cs = d.carets
  for i in countdown(spans.high, 0):
    let (a, z) = spans[i]
    let block0 = d.buf.lines[a .. z].join("\n")
    discard d.buf.insert(pos(z, d.buf.lines[z].len), "\n" & block0)
    let n = z - a + 1
    for c in cs.mitems:
      if c.head.line >= a and c.head.line <= z:
        c.head.line += n; c.anchor.line += n
      elif c.head.line > z:
        c.head.line += n; c.anchor.line += n
    added += n
  d.carets = cs
  d.buf.endStep(d.caretPairs)

proc deleteLines*(d: Doc, now: float) =
  if d.readOnly: return
  d.buf.beginStep("deleteLine", d.caretPairs, now)
  let spans = d.lineSpans()
  var cs: seq[(Pos, Pos)]
  for i in countdown(spans.high, 0):
    let (a, z) = spans[i]
    if z < d.buf.lines.high:
      discard d.buf.replace(pos(a, 0), pos(z + 1, 0), "")
    elif a > 0:
      discard d.buf.replace(pos(a - 1, d.buf.lines[a - 1].len), pos(z, d.buf.lines[z].len), "")
    else:
      discard d.buf.replace(pos(a, 0), pos(z, d.buf.lines[z].len), "")
    let l = min(a, d.buf.lines.high)
    let p = pos(l, min(leadingSpace(d.buf.lines[l]), d.buf.lines[l].len))
    cs.add (p, p)
  # Later spans were processed first; shift their carets by the lines removed above.
  var removed = 0
  var fixed: seq[(Pos, Pos)]
  for i in 0 .. spans.high:
    let (a, z) = spans[i]
    let p0 = cs[spans.high - i][0]
    let l = max(0, min(p0.line - removed, d.buf.lines.high))
    let p = pos(l, min(p0.col, d.buf.lines[l].len))
    fixed.add (p, p)
    removed += z - a + 1
  d.setCaretPairs(fixed)
  d.normalize()
  d.buf.endStep(d.caretPairs)

proc moveLines*(d: Doc, up: bool, now: float) =
  if d.readOnly: return
  let spans = d.lineSpans()
  if spans.len == 0: return
  if up and spans[0][0] == 0: return
  if not up and spans[^1][1] >= d.buf.lines.high: return
  d.buf.beginStep("moveLine", d.caretPairs, now)
  let order = if up: spans else: spans.reversed
  for (a, z) in order:
    if up:
      let moved = d.buf.lines[a - 1]
      discard d.buf.replace(pos(a - 1, 0), pos(a, 0), "")
      discard d.buf.insert(pos(z - 1, d.buf.lines[z - 1].len), "\n" & moved)
    else:
      let moved = d.buf.lines[z + 1]
      discard d.buf.replace(pos(z, d.buf.lines[z].len), pos(z + 1, moved.len), "")
      discard d.buf.insert(pos(a, 0), moved & "\n")
  let delta = if up: -1 else: 1
  for c in d.carets.mitems:
    c.anchor.line += delta
    c.head.line += delta
  d.buf.endStep(d.caretPairs)

proc commentPrefix*(d: Doc): string = (if d.lang == langC: "//" else: "#")

proc toggleLineComment*(d: Doc, now: float) =
  if d.readOnly or d.lang == langText: return
  let pre = d.commentPrefix
  let spans = d.lineSpans()
  var all = true
  for (a, z) in spans:
    for l in a .. z:
      let t = d.buf.lines[l].strip(trailing = false)
      if t.len > 0 and not t.startsWith(pre): all = false
  d.buf.beginStep("comment", d.caretPairs, now)
  var cs = d.carets
  for (a, z) in spans:
    for l in a .. z:
      let line = d.buf.lines[l]
      var delta = 0
      var at = 0
      if all:
        let ind = leadingSpace(line)
        if line.len > ind and line[ind ..< min(line.len, ind + pre.len)] == pre:
          var n = pre.len
          if ind + n < line.len and line[ind + n] == ' ': inc n
          discard d.buf.replace(pos(l, ind), pos(l, ind + n), "")
          delta = -n; at = ind
      else:
        if line.strip.len == 0 and a != z: continue
        discard d.buf.insert(pos(l, 0), pre & " ")
        delta = pre.len + 1
      for c in cs.mitems:
        if c.anchor.line == l and c.anchor.col >= at: c.anchor.col = max(at, c.anchor.col + delta)
        if c.head.line == l and c.head.col >= at: c.head.col = max(at, c.head.col + delta)
  d.carets = cs
  # One caret without a selection moves down a line, as in IntelliJ.
  if d.carets.len == 1 and not d.carets[0].hasSel and d.carets[0].head.line < d.buf.lines.high:
    let l = d.carets[0].head.line + 1
    let p = pos(l, min(d.carets[0].head.col, d.buf.lines[l].len))
    d.carets[0] = Caret(anchor: p, head: p, goal: -1)
  d.buf.endStep(d.caretPairs)

proc toggleBlockComment*(d: Doc, now: float) =
  if d.readOnly or d.lang == langText: return
  let (open, close) = if d.lang == langC: ("/*", "*/") else: ("#[", "]#")
  d.editAll("comment", now, proc(c: Caret): (Pos, Pos, string, Pos) =
    let t = d.buf.textRange(c.selFrom, c.selTo)
    if t.startsWith(open) and t.endsWith(close) and t.len >= open.len + close.len:
      let inner = t[open.len ..< t.len - close.len]
      return (c.selFrom, c.selTo, inner, c.selFrom)
    (c.selFrom, c.selTo, open & t & close, pos(c.selFrom.line, c.selFrom.col + open.len)))

proc joinLines*(d: Doc, now: float) =
  if d.readOnly: return
  d.editAll("join", now, proc(c: Caret): (Pos, Pos, string, Pos) =
    let l = c.selFrom.line
    if l >= d.buf.lines.high: return (c.head, c.head, "", c.head)
    let line = d.buf.lines[l]
    let next = d.buf.lines[l + 1]
    var cut = leadingSpace(next)
    let pre = d.commentPrefix
    if line.strip.startsWith(pre) and next.strip.startsWith(pre):
      cut += pre.len
      while cut < next.len and next[cut] == ' ': inc cut
    var endCol = line.len
    while endCol > 0 and line[endCol - 1] == ' ': dec endCol
    let joiner = if endCol == 0 or cut >= next.len: "" else: " "
    (pos(l, endCol), pos(l + 1, cut), joiner, pos(l, endCol)))

proc toggleCase*(d: Doc, now: float) =
  if d.readOnly: return
  for c in d.carets.mitems:
    if not c.hasSel:
      let line = d.buf.lines[c.head.line]
      var a = c.head.col
      var b = a
      while a > 0 and isWordChar(line[a - 1]): dec a
      while b < line.len and isWordChar(line[b]): inc b
      c.anchor = pos(c.head.line, a); c.head = pos(c.head.line, b)
  d.editAll("case", now, proc(c: Caret): (Pos, Pos, string, Pos) =
    let t = d.buf.textRange(c.selFrom, c.selTo)
    let n = if t == t.toUpperAscii: t.toLowerAscii else: t.toUpperAscii
    (c.selFrom, c.selTo, n, c.selFrom))

proc startNewLine*(d: Doc, before: bool, now: float) =
  d.editAll("enter", now, proc(c: Caret): (Pos, Pos, string, Pos) =
    let l = c.head.line
    if before:
      let ind = spaces(leadingSpace(d.buf.lines[l]))
      return (pos(l, 0), pos(l, 0), ind & "\n", pos(l, ind.len))
    let e = pos(l, d.buf.lines[l].len)
    let (text, _) = d.newlineText(e)
    (e, e, text, pos(l + 1, text.len - 1)))

# ---------------------------------------------------------- occurrences --

proc wordRange*(d: Doc, p: Pos): (Pos, Pos) =
  let line = d.buf.lines[p.line]
  var a = p.col
  var b = p.col
  while a > 0 and isWordChar(line[a - 1]): dec a
  while b < line.len and isWordChar(line[b]): inc b
  (pos(p.line, a), pos(p.line, b))

proc findForward*(d: Doc, text: string, start: Pos, matchCase = true): (bool, Pos) =
  if text.len == 0 or '\n' in text: return (false, start)
  let needle = if matchCase: text else: text.toLowerAscii
  var l = start.line
  var col = start.col
  for step in 0 .. d.buf.lines.len:
    let line = if matchCase: d.buf.lines[l] else: d.buf.lines[l].toLowerAscii
    let i = line.find(needle, col)
    if i >= 0: return (true, pos(l, i))
    l = (l + 1) mod d.buf.lines.len
    col = 0
  (false, start)

proc addNextOccurrence*(d: Doc): bool =
  ## Alt+J: select the word, then add the next occurrence as a new caret.
  let p = d.carets[^1]
  if not p.hasSel:
    let (a, b) = d.wordRange(p.head)
    if a == b: return false
    for c in d.carets.mitems:
      if not c.hasSel:
        let (a2, b2) = d.wordRange(c.head)
        c.anchor = a2; c.head = b2
    return true
  let text = d.buf.textRange(p.selFrom, p.selTo)
  var start = p.selTo
  for i in 0 .. d.carets.len:
    let (ok, at) = d.findForward(text, start)
    if not ok: return false
    var taken = false
    for c in d.carets:
      if c.selFrom == at: taken = true
    let z = pos(at.line, at.col + text.len)
    if not taken:
      d.carets.add Caret(anchor: at, head: z, goal: -1)
      return true
    start = z
  false

proc selectAllOccurrences*(d: Doc) =
  var p = d.carets[^1]
  if not p.hasSel:
    let (a, b) = d.wordRange(p.head)
    if a == b: return
    p = Caret(anchor: a, head: b, goal: -1)
  let text = d.buf.textRange(p.selFrom, p.selTo)
  if '\n' in text: return
  var cs: seq[Caret]
  for l, line in d.buf.lines:
    var at = 0
    while true:
      let i = line.find(text, at)
      if i < 0: break
      if not (text.len > 0 and isWordChar(text[0]) and i > 0 and isWordChar(line[i - 1]) and not p.hasSel):
        cs.add Caret(anchor: pos(l, i), head: pos(l, i + text.len), goal: -1)
      at = i + max(1, text.len)
  if cs.len > 0:
    d.carets = cs
    d.normalize()

# ------------------------------------------------------ extend selection --

proc bracketRange(d: Doc, a, z: Pos): (bool, Pos, Pos) =
  ## The smallest bracket or quote pair strictly around [a, z).
  let opens = {'(', '[', '{'}
  var depth = 0
  var l = a.line
  var col = a.col - 1
  var openAt = pos(-1, -1)
  var openCh = '\0'
  block search:
    while l >= 0:
      let line = d.buf.lines[l]
      if col >= line.len: col = line.len - 1
      while col >= 0:
        let ch = line[col]
        if ch in {')', ']', '}'}: inc depth
        elif ch in opens:
          if depth == 0: openAt = pos(l, col); openCh = ch; break search
          dec depth
        dec col
      dec l
      if l >= 0: col = d.buf.lines[l].len - 1
      if a.line - l > 2000: break
  if openAt.line < 0: return (false, a, z)
  let closeCh = closerOf(openCh)
  depth = 0
  l = openAt.line
  col = openAt.col + 1
  while l < d.buf.lines.len:
    let line = d.buf.lines[l]
    while col < line.len:
      let ch = line[col]
      if ch in opens: inc depth
      elif ch == closeCh or ch in {')', ']', '}'}:
        if depth == 0:
          return (true, pos(openAt.line, openAt.col + 1), pos(l, col))
        dec depth
      inc col
    inc l
    col = 0
    if l - openAt.line > 5000: break
  (false, a, z)

proc blockRange(d: Doc, line: int): (int, int) =
  ## The indented block containing `line` and its header (Nim) or braces (C).
  let ind = leadingSpace(d.buf.lines[line])
  var h = line
  while h > 0 and (d.buf.lines[h].strip.len == 0 or leadingSpace(d.buf.lines[h]) >= ind): dec h
  var e = line
  while e < d.buf.lines.high and (d.buf.lines[e + 1].strip.len == 0 or leadingSpace(d.buf.lines[e + 1]) >= ind): inc e
  while e > line and d.buf.lines[e].strip.len == 0: dec e
  (h, e)

var selectionStack*: seq[seq[(Pos, Pos)]]

proc extendSelection*(d: Doc) =
  selectionStack.add d.caretPairs
  for c in d.carets.mitems:
    let a = c.selFrom
    let z = c.selTo
    let line = d.buf.lines[a.line]
    # 1. the word
    if not c.hasSel:
      let (wa, wz) = d.wordRange(c.head)
      if wa != wz: c.anchor = wa; c.head = wz; continue
    # 2. inside the enclosing brackets, then with them
    let (ok, ia, iz) = d.bracketRange(a, z)
    if ok and (ia < a or z < iz):
      c.anchor = ia; c.head = iz; continue
    if ok and ia == a and iz == z:
      c.anchor = pos(ia.line, ia.col - 1); c.head = pos(iz.line, iz.col + 1); continue
    # 3. the line's text, then the whole line
    let ind = leadingSpace(d.buf.lines[a.line])
    let lineText = (pos(a.line, ind), pos(z.line, d.buf.lines[z.line].len))
    if a.line == z.line and (lineText[0] < a or z < lineText[1]):
      c.anchor = lineText[0]; c.head = lineText[1]; continue
    # 4. the enclosing block, growing each time
    var (h, e) = d.blockRange(a.line)
    if h == a.line and e <= z.line and h > 0:
      (h, e) = d.blockRange(h)
    if (pos(h, 0) < a or z < pos(e, d.buf.lines[e].len)):
      c.anchor = pos(h, 0); c.head = pos(e, d.buf.lines[e].len); continue
    discard line
    c.anchor = pos(0, 0); c.head = d.buf.lastPos

proc shrinkSelection*(d: Doc) =
  if selectionStack.len > 0: d.setCaretPairs(selectionStack.pop())

# ----------------------------------------------------------------- folds --

proc foldEnd*(d: Doc, line: int): int =
  ## The last line of the region that starts at `line`, or -1.
  let s = d.buf.lines[line]
  if s.strip.len == 0: return -1
  if d.lang == langC:
    var bal = 0
    for ch in s:
      if ch == '{': inc bal
      elif ch == '}': dec bal
    if bal <= 0:
      if s.strip.startsWith("/*") and "*/" notin s:
        for l in line + 1 ..< d.buf.lines.len:
          if "*/" in d.buf.lines[l]: return l
      return -1
    var depth = bal
    for l in line + 1 ..< d.buf.lines.len:
      for ch in d.buf.lines[l]:
        if ch == '{': inc depth
        elif ch == '}':
          dec depth
          if depth == 0: return l
    return -1
  let ind = leadingSpace(s)
  var nxt = line + 1
  while nxt < d.buf.lines.len and d.buf.lines[nxt].strip.len == 0: inc nxt
  if nxt >= d.buf.lines.len or leadingSpace(d.buf.lines[nxt]) <= ind: return -1
  var e = nxt
  for l in nxt ..< d.buf.lines.len:
    if d.buf.lines[l].strip.len == 0: continue
    if leadingSpace(d.buf.lines[l]) <= ind: break
    e = l
  e

proc isFolded*(d: Doc, line: int): int =
  for i, f in d.folds:
    if f.start == line: return i
  -1

proc toggleFold*(d: Doc, line: int): bool =
  let i = d.isFolded(line)
  if i >= 0:
    d.folds.delete(i)
    return true
  let e = d.foldEnd(line)
  if e > line:
    d.folds.add Fold(start: line, stop: e)
    return true
  false

proc fixFolds*(d: Doc) =
  ## Drops folds whose region no longer exists after an edit.
  var kept: seq[Fold]
  for f in d.folds:
    if f.start < d.buf.lines.len:
      let e = d.foldEnd(f.start)
      if e > f.start:
        kept.add Fold(start: f.start, stop: e)
  d.folds = kept
  # A caret must not hide in a fold.
  for c in d.carets:
    for f in d.folds.mitems:
      if c.head.line > f.start and c.head.line <= f.stop: f.stop = -1
  var visible: seq[Fold]
  for f in d.folds:
    if f.stop > f.start: visible.add f
  d.folds = visible

proc visibleLines*(d: Doc): seq[int] =
  ## Buffer lines in display order (folded ones left out).
  if d.folds.len == 0:
    result = newSeq[int](d.buf.lines.len)
    for i in 0 ..< result.len: result[i] = i
    return
  var hidden = newSeq[bool](d.buf.lines.len)
  for f in d.folds:
    for l in f.start + 1 .. min(f.stop, hidden.high): hidden[l] = true
  for i in 0 ..< hidden.len:
    if not hidden[i]: result.add i

proc matchBracket*(d: Doc, p: Pos): (bool, Pos) =
  ## The bracket matching the one at or just before `p`.
  let line = d.buf.lines[p.line]
  var at = -1
  if p.col < line.len and line[p.col] in {'(', ')', '[', ']', '{', '}'}: at = p.col
  elif p.col > 0 and line[p.col - 1] in {'(', ')', '[', ']', '{', '}'}: at = p.col - 1
  if at < 0: return (false, p)
  let ch = line[at]
  let forward = ch in {'(', '[', '{'}
  let (open, close) = case ch
    of '(', ')': ('(', ')')
    of '[', ']': ('[', ']')
    else: ('{', '}')
  var depth = 0
  var l = p.line
  var c = at
  var steps = 0
  while l >= 0 and l < d.buf.lines.len and steps < 200_000:
    let s = d.buf.lines[l]
    while c >= 0 and c < s.len:
      if s[c] == open: depth += (if forward: 1 else: -1)
      elif s[c] == close: depth += (if forward: -1 else: 1)
      if depth == 0: return (true, pos(l, c))
      c += (if forward: 1 else: -1)
      inc steps
    if forward:
      inc l; c = 0
    else:
      dec l
      if l >= 0: c = d.buf.lines[l].len - 1
  (false, p)

proc trimAndTidy*(d: Doc, now: float) =
  ## Reformat Code for a language without a formatter: trailing spaces go,
  ## tabs become spaces in Nim, the file ends with one newline.
  if d.readOnly: return
  d.buf.beginStep("reformat", d.caretPairs, now)
  for l in 0 ..< d.buf.lines.len:
    let line = d.buf.lines[l]
    var e = line.len
    while e > 0 and line[e - 1] in {' ', '\t'}: dec e
    if e < line.len: discard d.buf.replace(pos(l, e), pos(l, line.len), "")
    if d.lang == langNim and '\t' in d.buf.lines[l]:
      let t = d.buf.lines[l]
      var o = ""
      for ch in t:
        if ch == '\t': o.add spaces(2 - o.len mod 2) else: o.add ch
      discard d.buf.replace(pos(l, 0), pos(l, t.len), o)
  while d.buf.lines.len > 1 and d.buf.lines[^1].len == 0 and d.buf.lines[^2].len == 0:
    discard d.buf.replace(pos(d.buf.lines.high - 1, 0), pos(d.buf.lines.high, 0), "")
  if d.buf.lines[^1].len > 0: discard d.buf.insert(d.buf.lastPos, "\n")
  for c in d.carets.mitems:
    c.anchor = d.buf.clamp(c.anchor); c.head = d.buf.clamp(c.head)
  d.buf.endStep(d.caretPairs)
