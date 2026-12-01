## Navigation and search popups: Search Everywhere (All, Classes, Files,
## Symbols, Actions, Text), Recent Files, File Structure, Go to Line, Find
## in Files, Choose Declaration, Quick Documentation, Parameter Info,
## Rename, Settings and the main menu.

import std/[strutils, json, tables, sets, algorithm]
import dom, state, actions, popups, project, symbols, insight, fuzzy, lexer, editor, edit, textbuf,
       toolwins, layout

proc now(): float = perfNow()

# ---------------------------------------------------- Search Everywhere --

type SeTab* = enum seAll = "All", seClasses = "Classes", seFiles = "Files", seSymbols = "Symbols",
                  seActions = "Actions", seText = "Text"

var se: ListPopup
var seTab = seAll
var seTabNodes: seq[Node]
var seResults: seq[(string, string, int, int)]   ## kind, path/action id, line, col

proc projectSymbols(types: bool): seq[(string, Sym)] =
  for p, e in files:
    if e.dir or e.binary or langFor(p) == langText: continue
    for s in symsOf(p).syms:
      if s.scopeTo != high(int) or s.kind in {skParam}: continue
      if types and not isTypeKind(s.kind): continue
      if not types and s.kind in {skField, skEnumMember} and false: continue
      result.add (p, s)
  for p, e in libTexts:
    for s in symsOf(p).syms:
      if s.scopeTo != high(int) or not s.exported: continue
      if types and not isTypeKind(s.kind): continue
      result.add (p, s)

proc seQuery(q: string) =
  var items: seq[PopupItem]
  seResults.setLen(0)
  let query = q.strip
  proc addGroup(title: string, group: seq[(PopupItem, (string, string, int, int))], limit: int) =
    var first = true
    for i, (it, r) in group:
      if i >= limit: break
      var item = it
      if first and seTab == seAll: item.header = title
      first = false
      item.data = seResults.len
      items.add item
      seResults.add r
  # Files.
  if seTab in {seAll, seFiles}:
    var group: seq[(int, PopupItem, (string, string, int, int))]
    if query.len == 0 and seTab == seAll:
      for i, r in recent:
        group.add (1000 - i, PopupItem(text: baseName(r), icon: fileIcon(r), right: dirName(displayPath(r))), ("file", r, -1, 0))
    else:
      # "file.nim:12" jumps to a line.
      var q2 = query
      var line = -1
      let colon = q2.rfind(':')
      if colon > 0:
        try:
          line = parseInt(q2[colon + 1 .. ^1]) - 1
          q2 = q2[0 ..< colon]
        except ValueError: discard
      for p, e in files:
        if e.dir: continue
        let m = pathMatch(q2, p)
        if m.ok and (m.score > 0 or q2.len <= 2):
          let slash = p.rfind('/')
          var hits: seq[int]
          for h0 in m.hits:
            if h0 > slash: hits.add h0 - slash - 1
          group.add (m.score + (if p in recent: 10 else: 0),
                     PopupItem(text: baseName(p), hits: hits, icon: fileIcon(p), right: dirName(p)), ("file", p, line, 0))
      if query.len >= 2:
        for p in libFiles:
          if not p.endsWith(".nim") or q2.toLowerAscii notin baseName(p).toLowerAscii: continue
          let m = pathMatch(q2, p)
          if m.ok:
            group.add (m.score - 30, PopupItem(text: baseName(p), icon: fileIcon(p), right: dirName(displayPath(p))), ("file", p, line, 0))
    group.sort(proc(a, b: (int, PopupItem, (string, string, int, int))): int = cmp(b[0], a[0]))
    var g: seq[(PopupItem, (string, string, int, int))]
    for x in group: g.add (x[1], x[2])
    addGroup("Files", g, if seTab == seAll: 8 else: 100)
  # Classes and symbols.
  if seTab in {seAll, seClasses, seSymbols} and query.len > 0:
    let types = seTab == seClasses
    var group: seq[(int, PopupItem, (string, string, int, int))]
    for (p, s) in projectSymbols(types):
      if seTab == seAll and not (isTypeKind(s.kind) or isRoutine(s.kind)): continue
      let m = fuzzyMatch(query, s.name, strict = true)
      if not m.ok: continue
      var it = PopupItem(text: s.name, hits: m.hits, icon: symIcon(s.kind),
                         right: (if s.container.len > 0: s.container & " · " else: "") & displayPath(p))
      if isRoutine(s.kind): it.hint = paramsPart(s.signature)
      group.add (m.score + (if isLib(p): -25 else: 0), it, ("sym", p, s.line, s.col))
    group.sort(proc(a, b: (int, PopupItem, (string, string, int, int))): int = cmp(b[0], a[0]))
    var g: seq[(PopupItem, (string, string, int, int))]
    for x in group: g.add (x[1], x[2])
    addGroup(if types: "Classes" else: "Symbols", g, if seTab == seAll: 8 else: 100)
  # Actions.
  if seTab in {seAll, seActions} and (query.len > 0 or seTab == seActions):
    var group: seq[(int, PopupItem, (string, string, int, int))]
    for a in allActions():
      if a.text.len == 0 or a.group == "hidden": continue
      let m = fuzzyMatch(query, a.text)
      if not m.ok: continue
      group.add (m.score, PopupItem(text: a.text, hits: m.hits, icon: a.icon, hint: a.group,
                                    right: prettyKey(shortcutOf(a.id)), disabled: not a.isEnabled), ("action", a.id, 0, 0))
    group.sort(proc(a, b: (int, PopupItem, (string, string, int, int))): int = cmp(b[0], a[0]))
    var g: seq[(PopupItem, (string, string, int, int))]
    for x in group: g.add (x[1], x[2])
    addGroup("Actions", g, if seTab == seAll: 6 else: 200)
  # Text.
  if seTab == seText and query.len >= 2:
    var hits: seq[TextHit]
    for p in projectTextFiles():
      searchText(textOf(p), query, false, false, p, hits, 200)
    var g: seq[(PopupItem, (string, string, int, int))]
    for t in hits:
      let ind = leadingSpace(t.text)
      var hl: seq[int]
      for k in t.col ..< t.col + t.len: hl.add k - ind
      g.add (PopupItem(text: t.text.strip, hits: hl, icon: fileIcon(t.path), right: baseName(t.path) & ":" & $(t.line + 1)),
             ("file", t.path, t.line, t.col))
    addGroup("Text", g, 200)
  se.setItems(items)

proc openSearchEverywhere*(tab: SeTab, initial = "") =
  if se != nil and se.open:
    seTab = tab
    for i, n in seTabNodes: n.toggleClass("active", i == ord(tab))
    seQuery(se.field.value)
    se.field.focus()
    return
  # Symbols in library files a project imports need them loaded.
  for p in projectTextFiles(): preloadFor(p)
  se = newListPopup("search-everywhere", withField = true,
                    placeholder = "Type / to see commands, or search files, symbols and actions")
  seTab = tab
  seTabNodes.setLen(0)
  let tabs = div0("se-tabs")
  for t in SeTab:
    closureScope:
      let b = h("button", "se-tab" & (if t == tab: " active" else: ""), $t)
      let tt = t
      b.on("mousedown", proc(e: Event) =
        e.preventDefault()
        seTab = tt
        for i, n in seTabNodes: n.toggleClass("active", i == ord(tt))
        seQuery(se.field.value))
      tabs.appendChild(b)
      seTabNodes.add b
  se.root.insertBefore(tabs, se.root.query(".pl-field"))
  se.onQuery = seQuery
  se.footer.hidden = false
  se.footer.text = "Press Tab to switch tabs · Enter to open"
  let tabKey = proc(e: Event) =
    if e.key == "Tab":
      e.preventDefault(); e.stopPropagation()
      let n = (ord(seTab) + (if e.shiftKey: SeTab.high.ord else: 1)) mod (SeTab.high.ord + 1)
      seTab = SeTab(n)
      for i, nd in seTabNodes: nd.toggleClass("active", i == n)
      seQuery(se.field.value)
  se.field.on("keydown", tabKey, capture = true)
  se.onPick = proc(it: PopupItem, how: string) =
    let r = seResults[it.data]
    se.close()
    case r[0]
    of "file", "sym":
      pushBack()
      openFile(r[1], r[2], r[3])
    of "action":
      discard runById(r[1])
  se.center(0.12)
  if initial.len > 0:
    se.field.value = initial
  seQuery(initial)
  se.field.focus()
  se.field.call("select")

# ------------------------------------------------------------ Recent --

proc openRecentFiles*() =
  let p = newListPopup("recent", withField = true, placeholder = "Recent Files", title = "Recent Files")
  proc fill(q: string) =
    var items: seq[PopupItem]
    for r in recent:
      if active != nil and r == active.path and q.len == 0: continue
      let m = fuzzyMatch(q, baseName(r))
      if not m.ok: continue
      items.add PopupItem(text: baseName(r), hits: m.hits, icon: fileIcon(r), right: dirName(displayPath(r)), key: r)
    var tws: seq[PopupItem]
    for t in toolWindows:
      let m = fuzzyMatch(q, t.title)
      if q.len > 0 and not m.ok: continue
      tws.add PopupItem(text: t.title, hits: m.hits, icon: t.iconName, right: prettyKey(shortcutOf(t.actionId)), key: "tw:" & t.id)
    if tws.len > 0: tws[0].header = "Tool Windows"
    p.setItems(items & tws)
  p.onQuery = fill
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    if it.key.startsWith("tw:"): showToolWindow(it.key[3 .. ^1])
    else: openFile(it.key)
  fill("")
  p.center(0.15)
  p.field.focus()

# ---------------------------------------------------- File Structure --

proc openFileStructure*() =
  let d = active
  if d == nil: return
  d.ensureSyms()
  let p = newListPopup("file-structure", withField = true, placeholder = "Search", title = baseName(d.path))
  var syms: seq[Sym]
  for s in d.syms.syms:
    if s.scopeTo == high(int) and s.kind != skParam: syms.add s
  proc fill(q: string) =
    var items: seq[PopupItem]
    for i, s in syms:
      let m = fuzzyMatch(q, s.name)
      if not m.ok: continue
      var it = PopupItem(text: s.name, hits: m.hits, icon: symIcon(s.kind), data: i)
      if isRoutine(s.kind): it.hint = paramsPart(s.signature)
      elif s.container.len > 0: it.right = s.container
      items.add it
    p.setItems(items)
    # Start on the declaration around the caret.
    if q.len == 0:
      let line = d.primary.head.line
      for k, it in items:
        let s = syms[it.data]
        if s.line <= line and line <= s.endLine:
          p.sel = k
      p.setItems(items, keepSel = true)
  p.onQuery = fill
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    let s = syms[it.data]
    pushBack()
    revealInEditor(s.line, s.col, s.name.len)
  fill("")
  p.center(0.15)
  p.field.focus()

# ------------------------------------------------------- Go to Line --

proc openGotoLine*() =
  let d = active
  if d == nil: return
  let p = d.primary.head
  let cur = $(p.line + 1) & ":" & $(p.col + 1)
  inputDialog("Go to Line:Column", "[Line] [:column]:", cur, proc(value: string) =
    let parts = value.strip.split(':')
    try:
      let line = parseInt(parts[0].strip) - 1
      let col = if parts.len > 1 and parts[1].strip.len > 0: parseInt(parts[1].strip) - 1 else: 0
      pushBack()
      revealInEditor(line, col)
    except ValueError: discard)

# ----------------------------------------------------- Find in Files --

proc openFindInFiles*(replace: bool) =
  let p = newListPopup("find-in-files", withField = true, placeholder = "Text to find",
                       title = if replace: "Replace in Files" else: "Find in Files")
  var matchCase = false
  var words = false
  var hits: seq[TextHit]
  let opts = div0("fif-opts")
  let caseB = h("button", "find-opt", "Cc")
  caseB.setAttribute("title", "Match Case")
  let wordB = h("button", "find-opt", "W")
  wordB.setAttribute("title", "Words")
  let count = span("find-count")
  opts.kids(caseB, wordB, count)
  var replField: Node
  if replace:
    replField = h("input", "pl-input fif-replace")
    replField.setAttribute("placeholder", "Replace with")
    replField.setAttribute("spellcheck", "false")
    opts.appendChild(replField)
  let toWindow = h("button", "btn small", "Open in Find Window")
  opts.appendChild(toWindow)
  if replace:
    let allB = h("button", "btn small primary", "Replace All")
    opts.appendChild(allB)
    allB.onClick(proc() =
      let q = p.field.value
      if q.len == 0 or hits.len == 0: return
      let with = replField.value
      var touched = initOrderedTable[string, seq[TextHit]]()
      for t in hits: touched.mgetOrPut(t.path, @[]).add t
      var total = 0
      for path, hs in touched:
        let d = docFor(path)
        if d != nil:
          d.buf.beginStep("replace", d.caretPairs, now())
          for i in countdown(hs.high, 0):
            discard d.buf.replace(pos(hs[i].line, hs[i].col), pos(hs[i].line, hs[i].col + hs[i].len), with)
          for c in d.carets.mitems:
            c.anchor = d.buf.clamp(c.anchor); c.head = d.buf.clamp(c.head)
          d.buf.endStep(d.caretPairs)
          saveDoc(d)
        else:
          var lines = textOf(path).split('\n')
          for i in countdown(hs.high, 0):
            let t = hs[i]
            lines[t.line] = lines[t.line][0 ..< t.col] & with & lines[t.line][t.col + t.len .. ^1]
          writeProjectFile(path, lines.join("\n"))
        total += hs.len
      p.close()
      repaintEditor()
      refreshTabs()
      balloon("Replaced " & $total & " occurrences in " & $touched.len & " files", "ok"))
  p.root.insertBefore(opts, p.list)
  let preview = div0("fif-preview")
  p.root.appendChild(preview)
  proc run(q: string) =
    hits.setLen(0)
    if q.len > 0:
      for path in projectTextFiles():
        searchText(textOf(path), q, matchCase, words, path, hits, 2000)
    var items: seq[PopupItem]
    for i, t in hits:
      if i >= 300: break
      let ind = leadingSpace(t.text)
      var hl: seq[int]
      for k in t.col ..< t.col + t.len: hl.add k - ind
      items.add PopupItem(text: t.text.strip, hits: hl, right: baseName(t.path) & " " & $(t.line + 1), data: i)
    count.text = if q.len == 0: "" else: $hits.len & (if hits.len >= 2000: "+" else: "") & " matches in " &
      $(block:
        var s = initHashSet[string]()
        for t in hits: s.incl t.path
        s.len) & " files"
    p.setItems(items)
  p.onSelect = proc(it: PopupItem) =
    # A few lines of the file around the match.
    preview.dropChildren()
    if it.data >= hits.len: return
    let t = hits[it.data]
    let lines = textOf(t.path).split('\n')
    for l in max(0, t.line - 3) .. min(lines.high, t.line + 3):
      let row = div0("fif-line" & (if l == t.line: " cur" else: ""))
      row.appendChild(span("fif-num", $(l + 1)))
      var hl: seq[int]
      if l == t.line:
        for k in t.col ..< t.col + t.len: hl.add k
      let code = highlighted(lines[l], hl)
      code.className = "fif-code"
      row.appendChild(code)
      preview.appendChild(row)
  caseB.onClick(proc() =
    matchCase = not matchCase
    caseB.toggleClass("on", matchCase)
    run(p.field.value))
  wordB.onClick(proc() =
    words = not words
    wordB.toggleClass("on", words)
    run(p.field.value))
  toWindow.onClick(proc() =
    let q = p.field.value
    p.close()
    showHits("Find '" & q & "' in project", hits))
  p.onQuery = run
  p.onPick = proc(it: PopupItem, how: string) =
    let t = hits[it.data]
    p.close()
    pushBack()
    openFile(t.path, t.line, t.col)
  p.center(0.08)
  if active != nil and active.primary.hasSel and active.primary.selFrom.line == active.primary.selTo.line:
    p.field.value = active.buf.textRange(active.primary.selFrom, active.primary.selTo)
  p.field.focus()
  p.field.call("select")
  run(p.field.value)

# ----------------------------------------------- choose declaration --

proc chooseTargetsImpl(title: string, targets: seq[Target], x, y: float) =
  let p = newListPopup("menu", title = title)
  var items: seq[PopupItem]
  for i, t in targets:
    items.add PopupItem(text: t.sym.name, icon: symIcon(t.sym.kind), hint: paramsPart(t.sym.signature),
                        right: displayPath(t.path) & ":" & $(t.sym.line + 1), data: i)
  p.setItems(items)
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    let t = targets[it.data]
    pushBack()
    openFile(t.path, t.sym.line, t.sym.col)
  p.place(x, y)

# -------------------------------------------------------- Quick Doc --

var docPopup: Node

proc closeDocPopup*() =
  if not docPopup.isNil:
    docPopup.dropTree()
    docPopup = nilNode

proc showQuickDoc*() =
  let d = active
  if d == nil: return
  let p = d.primary.head
  let (name, a, _, member) = d.identAt(p)
  if name.len == 0: return
  var targets = findDecls(d.path, p.line, a, name, member)
  if targets.len == 0 and member: targets = findDecls(d.path, p.line, a, name, false)
  closeDocPopup()
  docPopup = div0("popup doc-popup")
  if targets.len == 0:
    docPopup.appendChild(div0("doc-where", "No documentation found for " & name))
  else:
    let body = div0("doc-content")
    body.html = docHtml(targets[0])
    docPopup.appendChild(body)
  popups.overlay.appendChild(docPopup)
  let (x, y) = caretClient()
  let r = docPopup.rect
  let vw = window.getNum("innerWidth")
  docPopup.style("left", $min(x, vw - r.width - 12) & "px")
  docPopup.style("top", $y & "px")
  let dp = docPopup
  var lid: int32
  let outside = proc(e: Event) =
    if not dp.contains(e.target):
      off(lid)
      if same(docPopup, dp): closeDocPopup()
  lid = document.on("mousedown", outside, capture = true)

# ---------------------------------------------------- Parameter Info --

proc showParameterInfo*() =
  let d = active
  if d == nil: return
  let (name, argIdx, at) = d.callContext(d.primary.head)
  closeDocPopup()
  if name.len == 0: return
  var targets = findDecls(d.path, at.line, at.col, name)
  var sigs: seq[string]
  for t in targets:
    if isRoutine(t.sym.kind) and t.sym.signature notin sigs: sigs.add t.sym.signature
  if sigs.len == 0: return
  docPopup = div0("popup param-popup")
  for s in sigs:
    let row = div0("param-row")
    let params = splitParams(s)
    if params.len == 0: row.text = "<no parameters>"
    for i, prm in params:
      if i > 0: row.appendChild(createTextNode(", "))
      row.appendChild(span(if i == argIdx: "param cur" else: "param", prm))
    docPopup.appendChild(row)
  popups.overlay.appendChild(docPopup)
  let (x, y) = caretClient()
  let r = docPopup.rect
  docPopup.style("left", $x & "px")
  docPopup.style("top", $(y - r.height - editor.v.lineH - 4) & "px")
  let dp = docPopup
  var lid: int32
  let keys = proc(e: Event) =
    if e.key in ["Escape", "Enter", "ArrowUp", "ArrowDown"]:
      off(lid)
      if same(docPopup, dp): closeDocPopup()
  lid = document.on("keydown", keys, capture = true)

# ------------------------------------------------------------ Rename --

proc renameAt*() =
  let d = active
  if d == nil: return
  let p = d.primary.head
  let (name, a, _, member) = d.identAt(p)
  if name.len == 0: return
  let targets = findDecls(d.path, p.line, a, name, member)
  # A local is renamed within its routine; anything else across the project.
  var scopePath = ""
  var sFrom = 0
  var sTo = high(int)
  if targets.len > 0 and targets[0].sym.scopeTo != high(int):
    scopePath = targets[0].path
    sFrom = targets[0].sym.scopeFrom
    sTo = targets[0].sym.scopeTo
  elif targets.len > 0 and isLib(targets[0].path):
    balloon("Cannot rename " & name & ": it is declared in a library", "warning")
    return
  let usages = findUsages(name, d.lang, scopePath, sFrom, sTo)
  var fileSet = initHashSet[string]()
  for u in usages: fileSet.incl u.path
  inputDialog("Rename", "Rename " & (if targets.len > 0: kindLabel(targets[0].sym.kind) & " " else: "") & "'" & name & "' and its usages to:",
    name, proc(newName: string) =
      let nn = newName.strip
      if nn.len == 0 or nn == name: return
      var byFile = initOrderedTable[string, seq[Usage]]()
      for u in usages:
        if not isLib(u.path): byFile.mgetOrPut(u.path, @[]).add u
      for path, us in byFile:
        let dd = docFor(path)
        if dd != nil:
          dd.buf.beginStep("rename", dd.caretPairs, now())
          for i in countdown(us.high, 0):
            discard dd.buf.replace(pos(us[i].line, us[i].col), pos(us[i].line, us[i].col + us[i].len), nn)
          for c in dd.carets.mitems:
            c.anchor = dd.buf.clamp(c.anchor); c.head = dd.buf.clamp(c.head)
          dd.buf.endStep(dd.caretPairs)
          saveDoc(dd)
        else:
          var lines = textOf(path).split('\n')
          for i in countdown(us.high, 0):
            let u = us[i]
            lines[u.line] = lines[u.line][0 ..< u.col] & nn & lines[u.line][u.col + u.len .. ^1]
          writeProjectFile(path, lines.join("\n"))
      repaintEditor()
      refreshTabs()
      balloon("Renamed " & $usages.len & " occurrence" & (if usages.len == 1: "" else: "s") & " in " &
              $byFile.len & " file" & (if byFile.len == 1: "" else: "s"), "ok"),
    note = $usages.len & " usage" & (if usages.len == 1: "" else: "s") & " in " & $fileSet.len & " file" &
           (if fileSet.len == 1: "" else: "s"))

proc findUsagesAt*() =
  let d = active
  if d == nil: return
  let p = d.primary.head
  let (name, a, _, member) = d.identAt(p)
  if name.len == 0: return
  let targets = findDecls(d.path, p.line, a, name, member)
  var usages: seq[Usage]
  if targets.len > 0 and targets[0].sym.scopeTo != high(int):
    usages = findUsages(name, d.lang, targets[0].path, targets[0].sym.scopeFrom, targets[0].sym.scopeTo)
  else:
    usages = findUsages(name, d.lang)
  let what = if targets.len > 0: kindLabel(targets[0].sym.kind) & " " else: ""
  showUsages("Usages of " & what & name & " in " & (if targets.len > 0 and targets[0].sym.scopeTo != high(int): "routine" else: "project"), usages)

# ---------------------------------------------------------- Settings --

var applySettings*: proc()

proc openSettings*() =
  let d = Dialog()
  d.root = div0("modal-scrim")
  let box = div0("dialog settings")
  box.appendChild(div0("dialog-title", "Settings"))
  let body = div0("settings-body")
  let nav = div0("settings-nav")
  let page = div0("settings-page")
  body.kids(nav, page)
  box.appendChild(body)
  let buttons = div0("dialog-buttons")
  let ok = h("button", "btn primary", "OK")
  buttons.appendChild(ok)
  box.appendChild(buttons)
  d.root.appendChild(box)
  popups.overlay.appendChild(d.root)
  proc changed() =
    if applySettings != nil: applySettings()
    persistLayout()
  proc rowSelect(label: string, options: seq[(string, string)], get: proc(): string, set: proc(v: string)): Node =
    let row = div0("set-row")
    row.appendChild(h("label", "set-label", label))
    let sel = h("select", "field")
    for (val, text) in options:
      let o = h("option", "", text)
      o.setAttribute("value", val)
      sel.appendChild(o)
    sel.value = get()
    sel.on("change", proc(e: Event) =
      set(sel.value)
      changed())
    row.appendChild(sel)
    row
  proc rowCheck(label: string, get: proc(): bool, set: proc(v: bool)): Node =
    let row = div0("set-row")
    let lab = h("label", "set-check")
    let cb = h("input")
    cb.typ = "checkbox"
    cb.checked = get()
    cb.on("change", proc(e: Event) =
      set(cb.checked)
      changed())
    lab.kids(cb, span("", label))
    row.appendChild(lab)
    row
  proc rowText(label, placeholder: string, secret: bool, get: proc(): string, set: proc(v: string)): Node =
    let row = div0("set-row")
    row.appendChild(h("label", "set-label", label))
    let inp = h("input", "field")
    inp.typ = if secret: "password" else: "text"
    inp.setAttribute("placeholder", placeholder)
    inp.value = get()
    inp.on("change", proc(e: Event) =
      set(inp.value)
      changed())
    row.appendChild(inp)
    row
  proc show(section: string) =
    page.dropChildren()
    for n in nav.queryAll(".settings-item"): n.toggleClass("active", n.getStr("textContent") == section)
    page.appendChild(div0("settings-h", section))
    case section
    of "Appearance":
      page.appendChild(rowSelect("Theme", @[("dark", "Islands Dark"), ("light", "Islands Light")],
        proc(): string = settings.theme, proc(x: string) = settings.theme = x))
    of "Editor":
      page.appendChild(rowSelect("Font size", @[("11", "11"), ("12", "12"), ("13", "13"), ("14", "14"), ("15", "15"),
        ("16", "16"), ("18", "18"), ("20", "20")],
        proc(): string = $settings.fontSize, proc(x: string) = settings.fontSize = parseInt(x)))
      page.appendChild(rowSelect("Line height", @[("1.2", "1.2"), ("1.4", "1.4"), ("1.5", "1.5"), ("1.6", "1.6"), ("1.8", "1.8")],
        proc(): string = $settings.lineHeight, proc(x: string) = settings.lineHeight = parseFloat(x)))
      page.appendChild(rowCheck("Show whitespaces", proc(): bool = settings.showWhitespace,
        proc(x: bool) = settings.showWhitespace = x))
      page.appendChild(rowCheck("Show indent guides", proc(): bool = settings.indentGuides,
        proc(x: bool) = settings.indentGuides = x))
      page.appendChild(rowCheck("Soft-wrap long lines", proc(): bool = settings.softWrap,
        proc(x: bool) = settings.softWrap = x))
      page.appendChild(rowCheck("Show parameter name hints (inlay hints)", proc(): bool = settings.paramHints,
        proc(x: bool) = settings.paramHints = x))
      page.appendChild(rowCheck("Save files automatically", proc(): bool = settings.autosave,
        proc(x: bool) = settings.autosave = x))
    of "Keymap":
      page.appendChild(rowSelect("Keymap", @[("windows", "IntelliJ IDEA (Windows / Linux)"), ("macos", "IntelliJ IDEA (macOS)")],
        proc(): string = settings.keymap, proc(x: string) =
          settings.keymap = x
          show("Keymap")))
      let filter = h("input", "field")
      filter.setAttribute("placeholder", "Search actions")
      page.appendChild(filter)
      let list = div0("keymap-list")
      page.appendChild(list)
      proc fill(q: string) =
        list.dropChildren()
        var acts = allActions()
        acts.sort(proc(a, b: Action): int = cmp(a.group & a.text, b.group & b.text))
        for a in acts:
          if a.group == "hidden": continue
          if q.len > 0 and not fuzzyMatch(q, a.text).ok: continue
          let row = div0("keymap-row")
          row.appendChild(span("km-group", a.group))
          row.appendChild(span("km-text", a.text))
          row.appendChild(span("km-key", prettyKey(shortcutOf(a.id))))
          list.appendChild(row)
      filter.on("input", proc(e: Event) = fill(filter.value))
      fill("")
    of "Build":
      page.appendChild(rowSelect("Optimize with Binaryen", @[("", "Off (fastest builds)"), ("O1", "-O1"), ("O2", "-O2 (speed)"),
        ("O3", "-O3"), ("Os", "-Os (size)"), ("Oz", "-Oz")],
        proc(): string = settings.optimize, proc(x: string) = settings.optimize = x))
      var entries: seq[(string, string)]
      for p, e in files:
        if not e.dir and p.endsWith(".nim"): entries.add (p, p)
      if entries.len > 0:
        page.appendChild(rowSelect("Build entry (the module the site boots)", entries,
          proc(): string = buildEntry, proc(x: string) = buildEntry = x))
      page.appendChild(div0("set-note", "Run compiles the open file and starts it in the Preview window. " &
        "Build compiles every .nim file of the project into the Site folder."))
    of "About":
      page.appendChild(div0("set-note", "Nim Bindweb WASM IDE 2.0 — the IDE itself is Nim compiled to WebAssembly. " &
        "Its workbench, keymap and look follow OpenIDEA (Apache 2.0), which follows IntelliJ IDEA; " &
        "icons are JetBrains' IntelliJ Platform icons (Apache 2.0); fonts JetBrains Mono and Inter (SIL OFL 1.1). " &
        "Not affiliated with JetBrains."))
  for section in ["Appearance", "Editor", "Keymap", "Build", "About"]:
    closureScope:
      let item = div0("settings-item", section)
      let s = section
      item.onClick(proc() = show(s))
      nav.appendChild(item)
  show("Appearance")
  ok.onClick(proc() = d.closeDialog())
  d.root.on("mousedown", proc(e: Event) =
    if same(e.target, d.root): d.closeDialog())
  let esc = proc(e: Event) =
    if e.key == "Escape":
      e.preventDefault(); e.stopPropagation()
      d.closeDialog()
  d.root.on("keydown", esc)
  ok.focus()

# --------------------------------------------------------- Main menu --

const Menus* = [
  ("File", @["file.new", "file.newFolder", "content.newPage", "content.newPost", "media.upload", "file.upload", "file.save", "-", "file.openExample",
             "file.openServerFolder", "file.openBrowserProject", "-", "file.exportProject", "file.exportSite",
             "-", "file.settings"]),
  ("Edit", @["editor.undo", "editor.redo", "-", "editor.cut", "editor.copy", "editor.paste", "code.pasteFromHistory",
             "-", "editor.selectAll", "editor.copyPath", "-", "find.inFile",
             "find.replaceInFile", "find.inPath", "find.replaceInPath", "-", "code.addCaretNextOccurrence",
             "code.selectAllOccurrences", "code.extendSelection", "code.shrinkSelection", "-", "code.duplicateLine",
             "code.deleteLine", "code.joinLines", "code.toggleCase"]),
  ("View", @["view.toolWindows", "toolwindow.pages", "toolwindow.media", "toolwindow.hideAll", "-", "diagram.showRoutes",
             "-", "view.quickSwitchScheme", "editor.increaseFontSize",
             "editor.decreaseFontSize", "editor.toggleSoftWrap", "editor.toggleParamHints", "view.showWhitespace"]),
  ("Navigate", @["navigate.back", "navigate.forward", "-", "navigate.searchEverywhere", "navigate.gotoClass",
                 "navigate.gotoFile", "navigate.gotoSymbol", "navigate.findAction", "-", "navigate.recentFiles",
                 "navigate.gotoLine", "navigate.fileStructure", "diagram.showRoutes", "-", "navigate.declaration", "find.usages",
                 "navigate.nextError", "navigate.prevError", "navigate.nextMethod", "navigate.previousMethod", "-",
                 "navigate.toggleBookmark", "navigate.showBookmarks", "navigate.selectIn"]),
  ("Code", @["code.completion", "code.parameterInfo", "code.quickDocumentation", "-", "code.insertLiveTemplate",
             "code.surroundWith", "code.cyclicExpandWord", "-", "code.commentLine",
             "code.commentBlock", "code.reformat", "-", "code.fold", "code.unfold", "code.foldAll", "code.unfoldAll",
             "-", "code.moveLineUp", "code.moveLineDown", "-", "analyze.inspectFile"]),
  ("Refactor", @["refactor.rename"]),
  ("Build", @["build.buildProject", "preview.site"]),
  ("Run", @["run.run", "run.runContext", "run.stop", "run.chooseConfig"]),
  ("Help", @["help.keymap", "help.about"]),
]

proc openMainMenu*() =
  let vw = window.getNum("innerWidth")
  let mobile = vw <= 720
  let p = newListPopup(if mobile: "menu main-menu mobile-menu" else: "menu main-menu")
  var rootItems: seq[PopupItem]
  for i, (title, _) in Menus: rootItems.add PopupItem(text: title, data: i, right: "›", key: "cat")
  if mobile:
    # Drill-down single-pane menu so submenus never clip off narrow phone screens.
    var inSub = false
    var showRoot: proc()
    proc showSub(idx: int) =
      inSub = true
      let (title, ids) = Menus[idx]
      var subItems: seq[PopupItem]
      subItems.add PopupItem(text: "‹  " & title, right: "Back", key: "__back__")
      var sep = true
      for id in ids:
        if id == "-":
          sep = true
          continue
        if not registry.hasKey(id): continue
        let a = registry[id]
        subItems.add PopupItem(text: a.text, icon: a.icon, right: prettyKey(shortcutOf(id)),
                               header: (if sep: " " else: ""), disabled: not a.isEnabled, key: id)
        sep = false
      p.setItems(subItems)
      p.place(8, 44)
    showRoot = proc() =
      inSub = false
      p.setItems(rootItems)
      p.place(8, 44)
    p.onPick = proc(it: PopupItem, how: string) =
      if not inSub:
        showSub(it.data)
      elif it.key == "__back__":
        showRoot()
      else:
        p.close()
        discard runById(it.key)
    showRoot()
    p.root.setAttribute("tabindex", "0")
    p.root.focus()
    p.root.on("keydown", proc(e: Event) =
      let k = keyName(e.key, e.code)
      if inSub and (k == "Left" or k == "Backspace"):
        showRoot(); e.preventDefault()
      elif p.handleKey(k, e): e.preventDefault())
    return
  p.setItems(rootItems)
  var sub: Node
  proc openSub(idx: int) =
    if not sub.isNil: sub.dropTree()
    sub = div0("submenu")
    let (_, ids) = Menus[idx]
    for id in ids:
      closureScope:
        if id == "-":
          sub.appendChild(div0("menu-sep"))
          return
        if not registry.hasKey(id): return
        let a = registry[id]
        let row = div0("pl-row" & (if a.isEnabled: "" else: " disabled"))
        if a.icon.len > 0: row.appendChild(icon(a.icon, "ic pl-icon"))
        else: row.appendChild(span("pl-icon-space"))
        row.appendChild(span("pl-text", a.text))
        row.appendChild(span("pl-right", prettyKey(shortcutOf(id))))
        let aid = id
        row.on("mousedown", proc(e: Event) = e.preventDefault())
        row.onClick(proc() =
          p.close()
          discard runById(aid))
        sub.appendChild(row)
    p.root.appendChild(sub)
    let pr = p.root.rect
    let vh = window.getNum("innerHeight")
    var topOff = float(idx) * 28 + 6
    sub.style("top", $topOff & "px")
    let sr = sub.rect
    if pr.top + topOff + sr.height > vh - 8:
      topOff = max(0.0, vh - 8 - sr.height - pr.top)
      sub.style("top", $topOff & "px")
    if pr.right + 4 + sr.width > vw - 8:
      let shift = max(8.0, vw - 8 - sr.width) - pr.left
      sub.style("left", $shift & "px")
  p.onSelect = proc(it: PopupItem) = openSub(it.data)
  p.onPick = proc(it: PopupItem, how: string) = openSub(it.data)
  p.place(8, 40)
  p.root.setAttribute("tabindex", "0")
  p.root.focus()
  p.root.on("keydown", proc(e: Event) =
    let k = keyName(e.key, e.code)
    if p.handleKey(k, e): e.preventDefault())

proc init*() =
  editor.chooseTargets = chooseTargetsImpl
