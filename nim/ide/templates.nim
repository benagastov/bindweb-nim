## Live templates (Ctrl+J, or an abbreviation and Tab), Surround With
## (Ctrl+Alt+T), Cyclic Expand Word (Alt+/) and Paste from History
## (Ctrl+Shift+V), as in IntelliJ. In a template `${text}` is selected
## after it is inserted (type to replace it) and `$|` is where the caret
## goes when there is nothing to select.

import std/[strutils, sets]
import dom, state, edit, textbuf, lexer, popups, editor, fuzzy, actions

type Tpl = object
  abbr, desc, body: string
  lang: Lang

const
  NimTemplates = [
    ("proc", "proc declaration", "proc ${name}(${args}) =\n  $|"),
    ("func", "func declaration", "func ${name}(${args}): ${int} =\n  $|"),
    ("iter", "iterator", "iterator ${items}(${args}): ${int} =\n  $|"),
    ("tmpl", "template", "template ${name}(${args}) =\n  $|"),
    ("macro", "macro", "macro ${name}(${args}): untyped =\n  $|"),
    ("for", "for loop over a range", "for ${i} in ${0 ..< n}:\n  $|"),
    ("fore", "for loop over items", "for ${item} in ${items}:\n  $|"),
    ("if", "if statement", "if ${cond}:\n  $|"),
    ("ife", "if / else", "if ${cond}:\n  $|\nelse:\n  discard"),
    ("while", "while loop", "while ${cond}:\n  $|"),
    ("case", "case statement", "case ${x}\nof ${value}:\n  $|\nelse:\n  discard"),
    ("type", "object type", "type\n  ${Name}* = object\n    $|"),
    ("enum", "enum type", "type\n  ${Name}* = enum\n    $|"),
    ("main", "when isMainModule", "when isMainModule:\n  $|"),
    ("try", "try / except", "try:\n  $|\nexcept CatchableError as e:\n  echo e.msg"),
    ("echo", "echo", "echo ${x}"),
    ("imp", "import", "import ${std/strutils}"),
    ("bw", "bindweb page skeleton", "import bindweb, bindwebtypes\nimport apis/handles, apis/dom, apis/system\n\n" &
           "proc main() =\n  let body = getBody()\n  $|\n  flush()\n\nmain()"),
  ]
  CTemplates = [
    ("main", "main function", "int main(void) {\n    $|\n    return 0;\n}"),
    ("fn", "function", "static ${int} ${name}(${void}) {\n    $|\n}"),
    ("for", "for loop", "for (int ${i} = 0; i < ${n}; i++) {\n    $|\n}"),
    ("if", "if statement", "if (${cond}) {\n    $|\n}"),
    ("while", "while loop", "while (${cond}) {\n    $|\n}"),
    ("struct", "typedef struct", "typedef struct {\n    $|\n} ${Name};"),
    ("inc", "#include", "#include ${<stdio.h>}"),
    ("def", "#define", "#define ${NAME} $|"),
    ("ifdef", "#ifdef block", "#ifdef ${NAME}\n$|\n#endif"),
  ]
  NimSurround = [
    ("if", "if ${cond}:", ""), ("ife", "if ${cond}:", "else:\n  discard"), ("when", "when ${defined(wasm)}:", ""),
    ("while", "while ${cond}:", ""), ("for", "for ${item} in ${items}:", ""), ("block", "block ${name}:", ""),
    ("try", "try:", "except CatchableError as e:\n  echo e.msg"), ("tryf", "try:", "finally:\n  discard"),
  ]
  CSurround = [
    ("if", "if (${cond}) {", "}"), ("while", "while (${cond}) {", "}"), ("for", "for (int i = 0; i < ${n}; i++) {", "}"),
    ("block", "{", "}"), ("ifdef", "#ifdef ${NAME}", "#endif"),
  ]

proc templatesFor(lang: Lang): seq[Tpl] =
  if lang == langNim:
    for (a, d, b) in NimTemplates: result.add Tpl(abbr: a, desc: d, body: b, lang: lang)
  elif lang == langC:
    for (a, d, b) in CTemplates: result.add Tpl(abbr: a, desc: d, body: b, lang: lang)

proc renderAll(body, indent: string): (string, seq[(int, int)], int) =
  ## The text to insert, every `${...}` as (start, len) in order, and the
  ## `$|` offset (-1 when there is none). Lines after the first get `indent`.
  var o = ""
  var stops: seq[(int, int)]
  var caretAt = -1
  var i = 0
  while i < body.len:
    if body[i] == '$' and i + 1 < body.len and body[i + 1] == '{':
      let e = body.find('}', i + 2)
      let inner = body[i + 2 ..< e]
      stops.add (o.len, inner.len)
      o.add inner
      i = e + 1
    elif body[i] == '$' and i + 1 < body.len and body[i + 1] == '|':
      caretAt = o.len
      i += 2
    elif body[i] == '\n':
      o.add "\n" & indent
      inc i
    else:
      o.add body[i]
      inc i
  (o, stops, caretAt)

proc render(body, indent: string): (string, int, int) =
  ## The text and the first stop to select (or the caret, length 0).
  let (o, stops, caretAt) = renderAll(body, indent)
  if stops.len > 0: (o, stops[0][0], stops[0][1]) else: (o, max(0, caretAt), 0)

proc offsetPos(start: Pos, text: string, off: int): Pos = endOf(start, text[0 ..< off])

# ------------------------------------------------------ template session --
# While a template's placeholders are being filled in, Tab and Enter go to
# the next one (Shift+Tab back), and the last goes to `$|`, as IntelliJ's
# live templates do. The stops are buffer markers, so they follow typing.

type Session = object
  doc: Doc
  stops: seq[(int, int)]   ## marker ids: start, end
  final: int               ## marker id of `$|`, or -1
  cur: int
  active: bool

var session: Session

proc endSession() =
  if session.active:
    session.active = false
    session.doc.buf.clearMarkers()
    repaintEditor()

proc stopRange(i: int): (Pos, Pos) =
  let b = session.doc.buf
  (b.markerPos(session.stops[i][0]), b.markerPos(session.stops[i][1]))

proc selectStop(i: int) =
  let d = session.doc
  if i >= session.stops.len:
    let p = if session.final >= 0: d.buf.markerPos(session.final) else: stopRange(session.stops.high)[1]
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    endSession()
  else:
    session.cur = i
    let (a, z) = stopRange(i)
    d.carets = @[Caret(anchor: a, head: z, goal: -1)]
  afterChange()

proc onTemplateKey(d: Doc, key: string, shift: bool): bool =
  if not session.active or session.doc != d: return false
  if key == "Escape":
    endSession()
    return false
  let (a, z) = stopRange(session.cur)
  let h = d.primary.head
  if d.carets.len != 1 or h < a or z < h:
    endSession()
    return false
  if key == "Tab" and shift: selectStop(max(0, session.cur - 1))
  else: selectStop(session.cur + 1)
  true

proc sessionRanges(d: Doc): seq[(Pos, Pos, bool)] =
  if not session.active or session.doc != d: return
  for i in 0 ..< session.stops.len:
    let (a, z) = stopRange(i)
    result.add (a, z, i == session.cur)

proc insertTemplate(d: Doc, t: Tpl, a, z: Pos) =
  endSession()
  let indent = spaces(leadingSpace(d.buf.lines[a.line]))
  let (text, stops, caretAt) = renderAll(t.body, indent)
  d.buf.beginStep("template", d.caretPairs, perfNow())
  discard d.buf.replace(a, z, text)
  d.buf.endStep(d.caretPairs)
  if stops.len > 0:
    session = Session(doc: d, active: true, final: -1)
    for (off, len) in stops:
      session.stops.add (d.buf.addMarker(offsetPos(a, text, off)), d.buf.addMarker(offsetPos(a, text, off + len), right = true))
    if caretAt >= 0: session.final = d.buf.addMarker(offsetPos(a, text, caretAt), right = true)
    edited()
    selectStop(0)
  else:
    let p = offsetPos(a, text, max(0, caretAt))
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    edited()

proc expandAbbr(d: Doc): bool =
  ## An abbreviation right before the caret, then Tab.
  if d.readOnly or d.carets.len != 1 or d.primary.hasSel: return false
  let p = d.primary.head
  let line = d.buf.lines[p.line]
  var a = p.col
  while a > 0 and isWordChar(line[a - 1]): dec a
  if a == p.col or line[0 ..< a].strip.len > 0: return false
  let word = line[a ..< p.col]
  for t in templatesFor(d.lang):
    if t.abbr == word:
      closeCompletion()
      insertTemplate(d, t, pos(p.line, a), p)
      return true
  false

proc insertLiveTemplate*() =
  let d = active
  if d == nil or d.readOnly: return
  let all = templatesFor(d.lang)
  if all.len == 0:
    balloon("No live templates for this file type", "info", 2000)
    return
  let p = newListPopup("menu templates", withField = true, placeholder = "Template", title = "Insert Live Template")
  proc fill(q: string) =
    var items: seq[PopupItem]
    for i, t in all:
      let m = fuzzyMatch(q, t.abbr)
      if q.len > 0 and not m.ok: continue
      items.add PopupItem(text: t.abbr, hits: m.hits, hint: t.desc, data: i)
    p.setItems(items)
  p.onQuery = fill
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    let c = d.primary
    insertTemplate(d, all[it.data], c.selFrom, c.selTo)
  fill("")
  let (x, y) = caretClient()
  p.place(x, y)
  p.field.focus()

proc surroundWith*() =
  let d = active
  if d == nil or d.readOnly or d.lang == langText: return
  let p = newListPopup("menu", title = "Surround With")
  var items: seq[PopupItem]
  let choices = if d.lang == langNim: @NimSurround else: @CSurround
  for i, (abbr, head, tail) in choices:
    items.add PopupItem(text: head.replace("${", "").replace("}", "") & (if tail.len > 0: " … " & tail.split('\n')[0] else: ""),
                        right: abbr, data: i)
  if d.lang == langNim:
    items.add PopupItem(text: "#[ … ]#", right: "comment", data: -1)
  p.setItems(items)
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    if it.data < 0:
      d.toggleBlockComment(perfNow())
      edited()
      return
    let (_, head, tail) = choices[it.data]
    let c = d.primary
    var a = c.selFrom.line
    var z = c.selTo.line
    if c.hasSel and c.selTo.col == 0 and z > a: dec z
    let ind = leadingSpace(d.buf.lines[a])
    let indent = spaces(ind)
    let unit = spaces(d.indentUnit)
    var body: seq[string]
    for l in a .. z:
      let s = d.buf.lines[l]
      body.add (if s.strip.len == 0: s else: unit & s)
    let (headText, selA, selLen) = render(head, indent)
    var text = indent & headText & "\n" & body.join("\n")
    if tail.len > 0:
      let (tailText, _, _) = render(tail, indent)
      text.add "\n" & indent & tailText
    d.buf.beginStep("surround", d.caretPairs, perfNow())
    discard d.buf.replace(pos(a, 0), pos(z, d.buf.lines[z].len), text)
    let sa = pos(a, ind + selA)
    d.carets = @[Caret(anchor: sa, head: pos(a, ind + selA + selLen), goal: -1)]
    d.buf.endStep(d.caretPairs)
    edited()
  let (x, y) = caretClient()
  p.place(x, y)

# --------------------------------------------------- cyclic expand word --

var expandState: tuple[doc: Doc, line, start: int, prefix: string, words: seq[string], index, version: int]

proc cyclicExpandWord*() =
  ## Alt+/: completes the word before the caret from the words in the open
  ## files, nearest first; pressing again goes to the next one.
  let d = active
  if d == nil or d.readOnly or d.carets.len != 1: return
  let p = d.primary.head
  let line = d.buf.lines[p.line]
  let again = expandState.doc == d and expandState.version == d.buf.version and expandState.line == p.line and
              expandState.words.len > 0
  if not again:
    var a = p.col
    while a > 0 and isWordChar(line[a - 1]): dec a
    let prefix = line[a ..< p.col]
    if prefix.len == 0: return
    var words: seq[string]
    var seen = initHashSet[string]()
    seen.incl prefix
    proc collect(lines: seq[string], order: seq[int]) =
      for l in order:
        var i = 0
        let s = lines[l]
        while i < s.len:
          if isWordChar(s[i]) and (i == 0 or not isWordChar(s[i - 1])):
            var j = i
            while j < s.len and isWordChar(s[j]): inc j
            let w = s[i ..< j]
            if w.len > prefix.len and w.startsWith(prefix) and w notin seen:
              seen.incl w
              words.add w
            i = j
          else: inc i
    var order: seq[int]
    for k in 0 ..< d.buf.lines.len:
      if p.line - k >= 0: order.add p.line - k
      if p.line + k + 1 < d.buf.lines.len and k > 0: order.add p.line + k
    if d.buf.lines.len > 1 and p.line + 1 < d.buf.lines.len: order.add p.line + 1
    collect(d.buf.lines, order)
    for o in docs:
      if o != d:
        var all: seq[int]
        for k in 0 ..< o.buf.lines.len: all.add k
        collect(o.buf.lines, all)
    if words.len == 0:
      balloon("No suggestions", "info", 1200)
      return
    expandState = (d, p.line, a, prefix, words, -1, 0)
  expandState.index = (expandState.index + 1) mod (expandState.words.len + 1)
  let word = if expandState.index == expandState.words.len: expandState.prefix else: expandState.words[expandState.index]
  d.buf.beginStep("expand", d.caretPairs, perfNow())
  let e = d.buf.replace(pos(p.line, expandState.start), p, word)
  d.carets = @[Caret(anchor: e, head: e, goal: -1)]
  d.buf.endStep(d.caretPairs)
  expandState.version = d.buf.version
  edited()

# ---------------------------------------------------- paste from history --

proc pasteFromHistory*() =
  let d = active
  if d == nil or d.readOnly: return
  if editor.v.clipHistory.len == 0:
    balloon("Nothing has been copied yet", "info", 1800)
    return
  let p = newListPopup("menu clip-history", title = "Paste from History")
  var items: seq[PopupItem]
  for i, t in editor.v.clipHistory:
    let first = t.strip.split('\n')[0]
    let more = t.count('\n')
    items.add PopupItem(text: (if first.len > 80: first[0 ..< 80] & "…" else: first),
                        right: (if more > 0: $(more + 1) & " lines" else: ""), data: i)
  p.setItems(items)
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    let t = editor.v.clipHistory[it.data]
    remember(t)
    paste(t)
  p.center(0.2)

proc initTemplates*() =
  editor.expandAbbreviation = expandAbbr
  editor.templateKey = onTemplateKey
  editor.snippetRanges = sessionRanges
