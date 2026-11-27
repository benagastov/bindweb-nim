## The text of one open file: a list of lines, the edits made to it and the
## undo history. Positions are (line, byte column); the editor converts a
## column to screen cells (wide characters take two).

import std/strutils

type
  Pos* = object
    line*, col*: int

  Edit = object
    at: Pos            ## where the change starts
    removed: string    ## the text that was there
    inserted: string   ## the text that replaced it

  Step = object
    edits: seq[Edit]
    before, after: seq[(Pos, Pos)]   ## the carets (anchor, head) around it
    kind: string                     ## "type", "delete", ... (merges runs of typing)
    time: float64

  Marker = object
    pos: Pos
    right: bool        ## an insertion right at the marker pushes it along
    alive: bool

  Buffer* = ref object
    markers: seq[Marker] ## positions that follow edits (template stops)
    lines*: seq[string]
    version*: int          ## grows with every change
    savedVersion*: int     ## the version on disk
    undoStack, redoStack: seq[Step]
    open: bool             ## a step is being recorded
    current: Step
    firstChanged*: int     ## the first line changed since the editor last looked
    eol*: string           ## "\n" or "\r\n", kept when saving

proc pos*(line, col: int): Pos {.inline.} = Pos(line: line, col: col)
proc `<`*(a, b: Pos): bool = a.line < b.line or (a.line == b.line and a.col < b.col)
proc `<=`*(a, b: Pos): bool = not (b < a)
proc `==`*(a, b: Pos): bool = a.line == b.line and a.col == b.col
proc min*(a, b: Pos): Pos = (if a < b: a else: b)
proc max*(a, b: Pos): Pos = (if a < b: b else: a)
proc cmp*(a, b: Pos): int = (if a < b: -1 elif b < a: 1 else: 0)

proc newBuffer*(text: string): Buffer =
  result = Buffer(eol: (if "\r\n" in text: "\r\n" else: "\n"), firstChanged: 0)
  result.lines = text.replace("\r\n", "\n").split('\n')
  if result.lines.len == 0: result.lines = @[""]

proc text*(b: Buffer): string = b.lines.join(b.eol)
proc lineCount*(b: Buffer): int {.inline.} = b.lines.len
proc modified*(b: Buffer): bool = b.version != b.savedVersion
proc lastPos*(b: Buffer): Pos = pos(b.lines.high, b.lines[^1].len)

proc clamp*(b: Buffer, p: Pos): Pos =
  result.line = max(0, min(p.line, b.lines.high))
  result.col = max(0, min(p.col, b.lines[result.line].len))

proc textRange*(b: Buffer, a0, b0: Pos): string =
  let a = min(a0, b0)
  let z = max(a0, b0)
  if a.line == z.line: return b.lines[a.line][a.col ..< z.col]
  result = b.lines[a.line][a.col .. ^1]
  for l in a.line + 1 ..< z.line: result.add "\n" & b.lines[l]
  result.add "\n" & b.lines[z.line][0 ..< z.col]

proc endOf*(start: Pos, text: string): Pos =
  ## Where `text` ends when inserted at `start`.
  let nl = text.count('\n')
  if nl == 0: pos(start.line, start.col + text.len)
  else: pos(start.line + nl, text.len - text.rfind('\n') - 1)

proc rawReplace(b: Buffer, a, z: Pos, text: string): Pos =
  let head = b.lines[a.line][0 ..< a.col]
  let tail = b.lines[z.line][z.col .. ^1]
  let parts = text.split('\n')
  var repl = newSeq[string](parts.len)
  for i, p in parts: repl[i] = p
  repl[0] = head & repl[0]
  repl[^1] = repl[^1] & tail
  # Swap lines a.line..z.line for repl.
  let removedCount = z.line - a.line + 1
  if repl.len == removedCount:
    for i in 0 ..< repl.len: b.lines[a.line + i] = repl[i]
  else:
    var next = newSeqOfCap[string](b.lines.len - removedCount + repl.len)
    for i in 0 ..< a.line: next.add move(b.lines[i])
    for r in repl: next.add r
    for i in z.line + 1 ..< b.lines.len: next.add move(b.lines[i])
    b.lines = next
  inc b.version
  b.firstChanged = min(b.firstChanged, a.line)
  result = endOf(a, text)
  let e = result
  for m in b.markers.mitems:
    if not m.alive or m.pos < a: continue
    if m.pos == a and a == z:
      if m.right: m.pos = e
    elif z <= m.pos:
      if m.pos.line == z.line: m.pos = pos(e.line, e.col + m.pos.col - z.col)
      else: m.pos.line += e.line - z.line
    else:
      m.pos = (if m.right: e else: a)

proc beginStep*(b: Buffer, kind: string, carets: seq[(Pos, Pos)], now: float64) =
  ## Starts recording. A run of the same kind ("type", "delete") within a
  ## second joins the previous step, as typing a word undoes as one.
  if b.open: return
  b.open = true
  b.redoStack.setLen(0)
  if kind in ["type", "delete"] and b.undoStack.len > 0 and b.undoStack[^1].kind == kind and
      now - b.undoStack[^1].time < 1000 and b.undoStack[^1].after == carets:
    b.current = b.undoStack.pop()
  else:
    b.current = Step(kind: kind, before: carets)
  b.current.time = now

proc endStep*(b: Buffer, carets: seq[(Pos, Pos)]) =
  if not b.open: return
  b.open = false
  b.current.after = carets
  if b.current.edits.len > 0: b.undoStack.add b.current
  if b.undoStack.len > 2000: b.undoStack.delete(0)

proc replace*(b: Buffer, a0, z0: Pos, text: string): Pos =
  ## Replaces [a0, z0) by `text`; returns the end of the new text.
  let a = b.clamp(min(a0, z0))
  let z = b.clamp(max(a0, z0))
  let removed = b.textRange(a, z)
  if removed.len == 0 and text.len == 0: return a
  let edit = Edit(at: a, removed: removed, inserted: text)
  if b.open: b.current.edits.add edit
  else:
    b.redoStack.setLen(0)
    b.undoStack.add Step(edits: @[edit], kind: "edit")
  b.rawReplace(a, z, text)

proc insert*(b: Buffer, at: Pos, text: string): Pos = b.replace(at, at, text)

proc addMarker*(b: Buffer, p: Pos, right = false): int =
  ## A position that moves with the text around it.
  b.markers.add Marker(pos: p, right: right, alive: true)
  b.markers.high

proc markerPos*(b: Buffer, i: int): Pos = b.markers[i].pos

proc clearMarkers*(b: Buffer) = b.markers.setLen(0)

proc canUndo*(b: Buffer): bool = b.undoStack.len > 0
proc canRedo*(b: Buffer): bool = b.redoStack.len > 0

proc undo*(b: Buffer): seq[(Pos, Pos)] =
  ## Reverts the last step; returns the carets it had before.
  if b.undoStack.len == 0: return
  let step = b.undoStack.pop()
  for i in countdown(step.edits.high, 0):
    let e = step.edits[i]
    discard b.rawReplace(e.at, endOf(e.at, e.inserted), e.removed)
  b.redoStack.add step
  step.before

proc redo*(b: Buffer): seq[(Pos, Pos)] =
  if b.redoStack.len == 0: return
  let step = b.redoStack.pop()
  for e in step.edits:
    discard b.rawReplace(e.at, endOf(e.at, e.removed), e.inserted)
  b.undoStack.add step
  step.after

proc setText*(b: Buffer, text: string) =
  ## Replaces everything (a file changed on disk); undoable.
  discard b.replace(pos(0, 0), b.lastPos, text.replace("\r\n", "\n"))

# ------------------------------------------------------------- characters --

proc runeLen*(c: char): int {.inline.} =
  let u = uint8(c)
  if u < 0x80: 1 elif u < 0xE0: 2 elif u < 0xF0: 3 else: 4

proc runeAt*(s: string, i: int): int32 =
  let u = uint8(s[i])
  if u < 0x80: return int32(u)
  let n = runeLen(s[i])
  result = int32(u and (if n == 2: 0x1F'u8 elif n == 3: 0x0F'u8 else: 0x07'u8))
  for k in 1 ..< n:
    if i + k < s.len: result = (result shl 6) or int32(uint8(s[i + k]) and 0x3F)

proc isWide*(r: int32): bool =
  ## East Asian wide and fullwidth characters take two cells.
  (r >= 0x1100 and r <= 0x115F) or (r >= 0x2E80 and r <= 0xA4CF) or
    (r >= 0xAC00 and r <= 0xD7A3) or (r >= 0xF900 and r <= 0xFAFF) or
    (r >= 0xFE30 and r <= 0xFE4F) or (r >= 0xFF00 and r <= 0xFF60) or
    (r >= 0xFFE0 and r <= 0xFFE6) or (r >= 0x1F300 and r <= 0x1FAFF) or (r >= 0x20000 and r <= 0x3FFFD)

proc cells*(s: string, upto: int, tab = 4): int =
  ## Screen cells taken by s[0 ..< upto].
  var i = 0
  while i < min(upto, s.len):
    if s[i] == '\t': result = (result div tab + 1) * tab; inc i
    elif uint8(s[i]) < 0x80: inc result; inc i
    else:
      result += (if isWide(runeAt(s, i)): 2 else: 1)
      i += runeLen(s[i])

proc colAtCell*(s: string, cell: int, tab = 4): int =
  ## The byte column nearest to screen cell `cell`.
  var i = 0
  var c = 0
  while i < s.len:
    var w = 1
    var n = 1
    if s[i] == '\t': w = (c div tab + 1) * tab - c
    elif uint8(s[i]) >= 0x80:
      n = runeLen(s[i])
      if isWide(runeAt(s, i)): w = 2
    if c + w div 2 >= cell and c + (w + 1) div 2 > cell: return i
    if c + w > cell: return (if cell - c >= (w + 1) div 2: i + n else: i)
    c += w
    i += n
  s.len

proc prevCol*(s: string, col: int): int =
  result = max(0, col - 1)
  while result > 0 and (uint8(s[result]) and 0xC0) == 0x80: dec result

proc nextCol*(s: string, col: int): int =
  if col >= s.len: return s.len
  min(s.len, col + runeLen(s[col]))

proc isWordChar*(c: char): bool {.inline.} = c in {'a'..'z', 'A'..'Z', '0'..'9', '_'} or uint8(c) >= 0x80

proc leadingSpace*(s: string): int =
  while result < s.len and s[result] in {' ', '\t'}: inc result
