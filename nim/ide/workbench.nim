## The IntelliJ "Islands" workbench: the main toolbar, the tool window
## stripes on both sides, the islands (tool windows left, right and below,
## the editor in the middle), the editor tabs and the status bar; the
## keyboard (shortcuts, Double Shift, the Ctrl+Tab switcher); opening and
## saving files; and the layout kept between visits.

import std/[strutils, json, tables]
import dom, state, layout, actions, popups, editor, edit, textbuf, lexer, project, symbols

var
  frame*, toolbar*, islands*, centerCol*, editorIsland*, tabsBar*, editorHost*, diagramHost*, emptyState*, mobileScrim*: Node
  sideIsland: array[Side, Node]
  splitters: array[Side, Node]
  stripeTop, stripeLeftTop, stripeBottom, stripeRight: Node
  statusBar*, statusPath*, statusMsg*, statusPos*, statusEol*, statusIndent*, statusLang*, statusRO*: Node
  progressBar*: Node
  runConfigText*: Node
  sizes: array[Side, float] = [310.0, 360.0, 240.0]
  closedTabs: seq[string]
  lastShift = 0.0
  shiftAlone = false
  switcher: ListPopup
  autosaveTimer: int32
  maximized = false

proc now(): float = perfNow()

# ---------------------------------------------------------- persistence --

proc layoutKey*(): string =
  ## Each project keeps its own open files, bookmarks and build entry.
  if projectKey == "browser": "nimide.layout" else: "nimide.layout:" & projectKey

proc diagramTabTitle*(path: string): string =
  let rest = if path.startsWith("diagram://"): path[10 .. ^1] else: path
  if rest == "routes" or rest == "project" or rest.len == 0: "Web Routes"
  elif rest.startsWith("file/"): "Web Routes · " & baseName(rest[5 .. ^1])
  elif rest.startsWith("dir/"): "Web Routes · " & rest[4 .. ^1] & "/"
  else: "Web Routes"

proc activateTab*(d: Doc) =
  if d != nil and isDiagramPath(d.path):
    active = d
    editorHost.hidden = true
    diagramHost.hidden = false
    emptyState.hidden = true
    if showDiagramHook != nil: showDiagramHook(d.path)
  else:
    if not diagramHost.isNil: diagramHost.hidden = true
    if not editorHost.isNil: editorHost.hidden = false
    if hideDiagramHook != nil: hideDiagramHook()
    showDoc(d)

proc storeLayout*() =
  var open: seq[string]
  for d in docs:
    if not isLib(d.path) and not isDiagramPath(d.path): open.add d.path
  var sidesOpen = newJArray()
  for s in Side:
    sidesOpen.add %(if shown[s] != nil: shown[s].id else: "")
  let j = %*{"open": open, "active": (if active != nil: active.path else: ""),
             "sides": sidesOpen, "sizes": [sizes[sideLeft], sizes[sideRight], sizes[sideBottom]],
             "recent": recent, "bookmarks": newJArray(), "buildEntry": buildEntry}
  for b in bookmarks:
    if b.entity.len > 0:
      j["bookmarks"].add %*{"path": b.path, "line": b.line, "col": b.col, "entity": b.entity, "kind": b.kind, "owner": b.owner}
    else: j["bookmarks"].add %*{"path": b.path, "line": b.line}
  discard storageSet(layoutKey(), $j)
  discard storageSet("nimide.settings", settingsJson())

# --------------------------------------------------------- tool windows --

proc applySizes() =
  sideIsland[sideLeft].style("width", $sizes[sideLeft] & "px")
  sideIsland[sideRight].style("width", $sizes[sideRight] & "px")
  sideIsland[sideBottom].style("height", $sizes[sideBottom] & "px")

proc buildTool(tw: ToolWindow) =
  if tw.built: return
  tw.built = true
  tw.root = div0("tw")
  tw.header = div0("tw-header")
  let title = div0("tw-title", tw.title)
  tw.actions = div0("tw-actions")
  let hide = h("button", "tool-btn tw-hide")
  hide.appendChild(icon("general/hide"))
  hide.setAttribute("title", "Hide (Shift+Escape)")
  let id = tw.id
  hide.onClick(proc() = hideToolWindow(id))
  tw.header.kids(title, tw.actions, hide)
  tw.content = div0("tw-content")
  tw.root.kids(tw.header, tw.content)
  tw.build(tw)

proc refreshStripes() =
  for t in toolWindows:
    if not t.button.isNil: t.button.toggleClass("active", shown[t.side] == t)

proc isNarrowScreen(): bool = window.getNum("innerWidth") <= 768

proc syncMobileScrim() =
  if mobileScrim.isNil: return
  let activeDrawer = isNarrowScreen() and (shown[sideLeft] != nil or shown[sideRight] != nil)
  mobileScrim.hidden = not activeDrawer

proc doHideTool(id: string)

proc doShowTool(id: string, focus = true) =
  let tw = toolWindow(id)
  if tw == nil: return
  buildTool(tw)
  let side = tw.side
  if isNarrowScreen():
    if side == sideLeft and shown[sideRight] != nil: doHideTool(shown[sideRight].id)
    elif side == sideRight and shown[sideLeft] != nil: doHideTool(shown[sideLeft].id)
  if shown[side] != tw:
    if shown[side] != nil: shown[side].root.remove()
    sideIsland[side].appendChild(tw.root)
    shown[side] = tw
  sideIsland[side].hidden = false
  splitters[side].hidden = false
  lastTool = tw
  refreshStripes()
  syncMobileScrim()
  if tw.onShow != nil: tw.onShow()
  if focus:
    let f = tw.content.query("[tabindex], input, button")
    if not f.isNil: f.focus(preventScroll = true)
  storeLayout()

proc doHideTool(id: string) =
  let tw = toolWindow(id)
  if tw == nil or shown[tw.side] != tw: return
  tw.root.remove()
  shown[tw.side] = nil
  sideIsland[tw.side].hidden = true
  splitters[tw.side].hidden = true
  refreshStripes()
  syncMobileScrim()
  focusInput()
  storeLayout()

proc doToggleTool(id: string) =
  let tw = toolWindow(id)
  if tw == nil: return
  if shown[tw.side] == tw:
    # Focused: hide it; shown but elsewhere: focus it (IntelliJ's Alt+1).
    if tw.root.contains(activeElement()): doHideTool(id)
    else: doShowTool(id)
  else: doShowTool(id)

proc moveToolSide*(id: string, toSide: Side) =
  let tw = toolWindow(id)
  if tw == nil or tw.side == toSide: return
  let wasOpen = shown[tw.side] == tw
  if wasOpen: doHideTool(id)
  tw.side = toSide
  if not tw.button.isNil:
    tw.button.remove()
    case toSide
    of sideLeft: stripeLeftTop.appendChild(tw.button)
    of sideBottom: stripeBottom.appendChild(tw.button)
    of sideRight: stripeRight.appendChild(tw.button)
  if wasOpen: doShowTool(id)
  else: refreshStripes()

proc stripeButton(tw: ToolWindow): Node =
  result = h("button", "stripe-btn")
  result.appendChild(icon(tw.iconName, "ic stripe-ic"))
  let key = prettyKey(shortcutOf(tw.actionId))
  result.setAttribute("title", tw.title & (if key.len > 0: "  " & key else: ""))
  result.setAttribute("aria-label", tw.title)
  let id = tw.id
  result.onClick(proc() =
    if shown[toolWindow(id).side] == toolWindow(id): doHideTool(id) else: doShowTool(id))
  tw.button = result

proc splitter(side: Side): Node =
  result = div0("splitter " & (if side == sideBottom: "horiz" else: "vert"))
  result.hidden = true
  let s = result
  var startPos = 0.0
  var startSize = 0.0
  var moving = false
  s.on("pointerdown", proc(e: Event) =
    e.preventDefault()
    moving = true
    startPos = if side == sideBottom: e.clientY else: e.clientX
    startSize = sizes[side]
    s.call("setPointerCapture", e.pointerId)
    s.addClass("drag"))
  s.on("pointermove", proc(e: Event) =
    if not moving: return
    let p = if side == sideBottom: e.clientY else: e.clientX
    let delta = case side
      of sideLeft: p - startPos
      of sideRight: startPos - p
      of sideBottom: startPos - p
    sizes[side] = clamp(startSize + delta, 120.0, (if side == sideBottom: 900.0 else: 1200.0))
    applySizes())
  s.on("pointerup", proc(e: Event) =
    moving = false
    s.removeClass("drag")
    storeLayout())

# ----------------------------------------------------------------- tabs --

proc closeDoc*(d: Doc)
proc toggleMaximizeEditor*()


proc renderTabs*() =
  tabsBar.dropChildren()
  for d in docs:
    closureScope:
      let tab = div0("tab" & (if d == active: " active" else: "") & (if d.buf.modified: " modified" else: ""))
      let isDiag = isDiagramPath(d.path)
      tab.setAttribute("title", if isDiag: diagramTabTitle(d.path) else: displayPath(d.path))
      tab.appendChild(icon(fileIcon(d.path), "ic tab-ic"))
      tab.appendChild(span("tab-name" & (if d.readOnly and not isDiag: " ro" else: ""),
                           if isDiag: diagramTabTitle(d.path) else: baseName(d.path)))
      if d.buf.modified: tab.appendChild(span("tab-dot"))
      let close = h("button", "tab-close")
      close.appendChild(icon("general/close"))
      close.setAttribute("title", "Close (" & prettyKey(shortcutOf("editor.closeTab")) & ")")
      tab.appendChild(close)
      let path = d.path
      # Double-click maximizes the editor; drag to reorder.
      tab.on("dblclick", proc(e: Event) =
        if not close.contains(e.target): toggleMaximizeEditor())
      tab.setAttribute("draggable", "true")
      tab.on("dragstart", proc(e: Event) =
        e.dataTransfer.call("setData", "text/x-nimide-tab", path)
        e.dataTransfer.setProp("effectAllowed", "move"))
      tab.on("dragover", proc(e: Event) =
        e.preventDefault()
        tab.addClass("drop-before"))
      tab.on("dragleave", proc(e: Event) = tab.removeClass("drop-before"))
      tab.on("drop", proc(e: Event) =
        e.preventDefault()
        let src = e.dataTransfer.invoke("getData", "text/x-nimide-tab").toStr
        let a = docFor(src)
        let b = docFor(path)
        if a == nil or b == nil or a == b: return
        docs.delete(docs.find(a))
        docs.insert(a, docs.find(b))
        renderTabs())
      tab.on("mousedown", proc(e: Event) =
        if e.button == 1:
          e.preventDefault()
          closeDoc(docFor(path))
        elif e.button == 0 and not close.contains(e.target):
          openFile(path)
          # The tab bar is rebuilt and the browser then moves focus off the
          # removed tab: give the keyboard back to the editor afterwards.
          setTimeout(0, proc() = focusEditor()))
      close.on("click", proc(e: Event) =
        e.stopPropagation()
        closeDoc(docFor(path)))
      tab.on("contextmenu", proc(e: Event) =
        e.preventDefault()
        let p = newListPopup("menu")
        var items = @[PopupItem(text: "Close", key: "close", right: prettyKey(shortcutOf("editor.closeTab"))),
                      PopupItem(text: "Close Other Tabs", key: "others"),
                      PopupItem(text: "Close All Tabs", key: "all"),
                      PopupItem(text: "Copy Path", key: "copy", header: " "),
                      PopupItem(text: "Select in Project View", key: "select")]
        p.setItems(items)
        p.onPick = proc(it: PopupItem, how: string) =
          p.close()
          let dd = docFor(path)
          if dd == nil: return
          case it.key
          of "close": closeDoc(dd)
          of "others":
            for o in docs:
              if o != dd: closedTabs.add o.path
            docs = @[dd]
            activateTab(dd)
            renderTabs()
          of "all":
            for o in docs: closedTabs.add o.path
            docs.setLen(0)
            activateTab(nil)
            emptyState.hidden = false
            renderTabs()
          of "copy": clipboardWrite(displayPath(path))
          of "select":
            active = dd
            discard runAction("navigate.selectIn")
        p.place(e.clientX, e.clientY))
      tabsBar.appendChild(tab)
      if d == active: tab.call("scrollIntoView", jsJson("{\"block\":\"nearest\",\"inline\":\"nearest\"}"))
  storeLayout()

# ---------------------------------------------------------- status bar --

proc symbolPath(d: Doc, line: int): seq[Sym] =
  d.ensureSyms()
  for s in d.syms.syms:
    if (isRoutine(s.kind) or isTypeKind(s.kind)) and s.line <= line and line <= s.endLine:
      result.add s

proc renderStatus*() =
  let d = active
  statusPath.dropChildren()
  if d == nil:
    statusPos.text = ""
    statusLang.text = ""
    statusEol.text = ""
    statusIndent.text = ""
    statusRO.hidden = true
    return
  if isDiagramPath(d.path):
    let crumbs = div0("crumbs")
    crumbs.appendChild(span("crumb", "project"))
    crumbs.appendChild(icon("general/chevronRight", "ic crumb-sep"))
    crumbs.appendChild(span("crumb sym", diagramTabTitle(d.path)))
    statusPath.appendChild(crumbs)
    statusPos.text = if diagramStatusHook != nil: diagramStatusHook() else: ""
    statusEol.text = ""
    statusIndent.text = ""
    statusLang.text = "Nim UML"
    statusRO.hidden = true
    return
  let crumbs = div0("crumbs")
  crumbs.appendChild(span("crumb", if isLib(d.path): "External Libraries" else: "project"))
  for part in displayPath(d.path).split('/'):
    crumbs.appendChild(icon("general/chevronRight", "ic crumb-sep"))
    crumbs.appendChild(span("crumb", part))
  let p = d.primary.head
  for s in symbolPath(d, p.line):
    closureScope:
      crumbs.appendChild(icon("general/chevronRight", "ic crumb-sep"))
      let c = span("crumb sym", s.name)
      let line = s.line
      let col = s.col
      c.onClick(proc() =
        pushBack()
        revealInEditor(line, col))
      crumbs.appendChild(c)
  statusPath.appendChild(crumbs)
  var posText = $(p.line + 1) & ":" & $(cells(d.buf.lines[p.line], p.col) + 1)
  if d.carets.len > 1: posText = $d.carets.len & " carets"
  elif d.primary.hasSel:
    let t = d.buf.textRange(d.primary.selFrom, d.primary.selTo)
    posText.add " (" & $t.len & " chars" & (if '\n' in t: ", " & $t.count('\n') & " line breaks" else: "") & ")"
  statusPos.text = posText
  statusEol.text = if d.buf.eol == "\r\n": "CRLF" else: "LF"
  statusIndent.text = $d.indentUnit & " spaces"
  statusLang.text = langName(d.lang)
  statusRO.hidden = not d.readOnly

proc setStatusMessage*(text, kind: string, progress = -1.0) =
  statusMsg.text = text
  statusMsg.className = "status-msg " & kind
  if progress >= 0 and progress < 1:
    progressBar.hidden = false
    progressBar.style("width", $(progress * 100) & "%")
  else:
    progressBar.hidden = true

# --------------------------------------------------------------- files --

proc saveDocImpl(d: Doc, after: proc() = nil) =
  if d == nil or d.readOnly or not d.buf.modified:
    if after != nil: after()
    return
  let version = d.buf.version
  let text = d.buf.text
  writeProjectFile(d.path, text, proc(ok: bool) =
    if ok:
      d.buf.savedVersion = version
      renderTabs()
    else:
      balloon("Could not save " & d.path, "error")
    if after != nil: after())

proc saveAll*(after: proc() = nil) =
  var pending = 0
  for d in docs:
    if d.buf.modified and not d.readOnly: inc pending
  if pending == 0:
    if after != nil: after()
    return
  for d in docs:
    closureScope:
      if d.buf.modified and not d.readOnly:
        saveDocImpl(d, proc() =
          dec pending
          if pending == 0 and after != nil: after())

proc scheduleAutosave*() =
  if not settings.autosave: return
  if autosaveTimer != 0: clearTimeout(autosaveTimer)
  autosaveTimer = setTimeout(900, proc() =
    autosaveTimer = 0
    saveAll())

proc problemsFor*(path: string): seq[Problem] =
  for p in problems:
    if p.path == path: result.add p

proc openDoc(d: Doc, line, col: int, focus: bool) =
  if docFor(d.path) == nil:
    # A new tab goes right after the current one.
    let at = docs.find(active)
    if at >= 0: docs.insert(d, at + 1) else: docs.add d
  emptyState.hidden = true
  let isDiag = isDiagramPath(d.path)
  if not isDiag: d.problems = problemsFor(d.path)
  activateTab(d)
  touchRecent(d.path)
  if not isDiag and line >= 0:
    let p = d.buf.clamp(pos(line, col))
    # Unfold a region that hides the target.
    var kept: seq[Fold]
    for f in d.folds:
      if not (p.line > f.start and p.line <= f.stop): kept.add f
    d.folds = kept
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    afterChange(center = true)
  renderTabs()
  renderStatus()
  if isNarrowScreen():
    if shown[sideLeft] != nil: doHideTool(shown[sideLeft].id)
    if shown[sideRight] != nil: doHideTool(shown[sideRight].id)
  if not isDiag:
    preloadFor(d.path)
    if focus: focusInput()

proc openFileImpl(path: string, line = -1, col = 0, focus = true) =
  let existing = docFor(path)
  if existing != nil:
    openDoc(existing, line, col, focus)
    return
  if isDiagramPath(path):
    openDoc(newDoc(path, "", readOnly = true), -1, 0, focus)
    return
  if isLib(path):
    loadLib(path, proc() =
      if docFor(path) == nil:
        openDoc(newDoc(path, libTexts[path].text, readOnly = true), line, col, focus))
    return
  if not files.hasKey(path):
    balloon("File not found: " & path, "warning")
    return
  let e = files[path]
  if e.dir: return
  if e.secret:
    balloon(baseName(path) & " looks like a key or token, so the server does not open it in the IDE", "info")
    return
  if e.binary:
    balloon(baseName(path) & " is a binary file and cannot be opened in the editor", "info")
    return
  openDoc(newDoc(path, e.text), line, col, focus)

proc closeDoc*(d: Doc) =
  if d == nil: return
  let idx = docs.find(d)
  if idx < 0: return
  if d.buf.modified and not d.readOnly: saveDocImpl(d)
  closedTabs.add d.path
  docs.delete(idx)
  if active == d:
    if docs.len > 0:
      let next = docs[min(idx, docs.high)]
      activateTab(next)
      touchRecent(next.path)
    else:
      activateTab(nil)
      emptyState.hidden = false
  renderTabs()
  renderStatus()

proc reopenClosed*() =
  while closedTabs.len > 0:
    let p = closedTabs.pop()
    if docFor(p) == nil and (files.hasKey(p) or isLib(p) or isDiagramPath(p)):
      openFile(p)
      return

# ------------------------------------------------------------- keyboard --

proc currentFocus(): Focus =
  if current != nil and current.open and not current.keepFocus: return fPopup
  if editor.focused(): return fEditor
  let a = activeElement()
  if not a.isNil:
    if not a.closest(".project-tree").isNil: return fProject
    if not a.closest(".tw").isNil: return fTool
  fOther

proc inTextField(e: Event): bool =
  let t = e.target
  if t.isNil: return false
  if t.matches(".ed-input"): return false
  t.matches("input, textarea, select, [contenteditable]")

proc openSwitcher(back: bool)

proc onKeyDown(e: Event) =
  let key = e.key
  # Double Shift.
  if key == "Shift":
    if not e.eventObject.getBool("repeat"): shiftAlone = true
    return
  shiftAlone = false
  if switcher != nil and switcher.open:
    if key == "Tab":
      e.preventDefault(); e.stopPropagation()
      switcher.move(if e.shiftKey: -1 else: 1)
      return
    if key in ["ArrowUp", "ArrowDown"]:
      e.preventDefault(); e.stopPropagation()
      switcher.move(if key == "ArrowUp": -1 else: 1)
      return
    if key == "Enter":
      e.preventDefault(); e.stopPropagation()
      switcher.pick()
      return
    if key == "Escape":
      e.preventDefault(); switcher.close(); return
  let sc = shortcutString(key, e.code, e.ctrlKey, e.altKey, e.shiftKey, e.metaKey)
  if sc.len == 0: return
  if sc in ["Ctrl+Tab", "Ctrl+Shift+Tab"]:
    e.preventDefault(); e.stopPropagation()
    openSwitcher(sc.endsWith("Shift+Tab"))
    return
  if sc in ["Ctrl+F", "Meta+F"] and active != nil and isDiagramPath(active.path):
    if diagramFocusSearchHook != nil and diagramFocusSearchHook():
      e.preventDefault(); e.stopPropagation()
      return
  if inTextField(e):
    # Fields keep their own keys: only modified shortcuts and F-keys pass.
    let plain = not (e.ctrlKey or e.altKey or e.metaKey) and not key.startsWith("F")
    if plain: return
    if sc in ["Ctrl+A", "Ctrl+C", "Ctrl+V", "Ctrl+X", "Ctrl+Z", "Ctrl+Shift+Z", "Meta+A", "Meta+C",
              "Meta+V", "Meta+X", "Meta+Z", "Meta+Shift+Z", "Ctrl+Left", "Ctrl+Right", "Alt+Left",
              "Alt+Right", "Ctrl+Backspace", "Alt+Backspace", "Ctrl+Enter", "Meta+Enter"]: return
  if current != nil and current.open and not current.keepFocus:
    # A menu without a search field takes the keys itself.
    if current.field.isNil and not (e.ctrlKey or e.altKey or e.metaKey):
      if current.handleKey(keyName(key, e.code), e):
        e.preventDefault()
        e.stopPropagation()
        return
    if sc in ["Escape", "Enter", "Up", "Down", "Tab"]: return
  if dispatch(sc):
    e.preventDefault()
    e.stopPropagation()

proc onKeyUp(e: Event) =
  if e.key == "Shift":
    if shiftAlone:
      let t = now()
      if t - lastShift < 400:
        lastShift = 0
        discard runById("navigate.searchEverywhere")
      else: lastShift = t
    shiftAlone = false
  if (e.key == "Control" or e.key == "Meta") and switcher != nil and switcher.open:
    switcher.pick()

proc openSwitcher(back: bool) =
  if switcher != nil and switcher.open:
    switcher.move(if back: -1 else: 1)
    return
  switcher = newListPopup("switcher", title = "Switcher")
  var items: seq[PopupItem]
  var order: seq[string]
  for r in recent:
    if docFor(r) != nil: order.add r
  for d in docs:
    if d.path notin order: order.add d.path
  for p in order:
    items.add PopupItem(text: baseName(p), icon: fileIcon(p), right: dirName(displayPath(p)), key: p)
  var tws: seq[PopupItem]
  for t in toolWindows:
    tws.add PopupItem(text: t.title, icon: t.iconName, right: prettyKey(shortcutOf(t.actionId)), key: "tw:" & t.id)
  if tws.len > 0: tws[0].header = "Tool Windows"
  if items.len > 0: items[0].header = "Recent Files"
  switcher.setItems(items & tws)
  if items.len > 1: switcher.move(if back: -2 else: 1)
  let sw = switcher
  switcher.onPick = proc(it: PopupItem, how: string) =
    sw.close()
    if it.key.startsWith("tw:"): showToolWindow(it.key[3 .. ^1])
    else: openFile(it.key)
  switcher.center(0.2)

# ------------------------------------------------------------ building --

proc mainToolbar(): Node =
  result = div0("main-toolbar")
  let menuBtn = h("button", "tb-icon menu-btn")
  menuBtn.appendChild(icon("custom/menu", "ic"))
  menuBtn.setAttribute("title", "Main Menu")
  menuBtn.onClick(proc() = discard runById("view.mainMenu"))
  let project = h("button", "tb-widget project-widget")
  var initials = ""
  for w in projectLabel.splitWhitespace:
    if initials.len < 2 and w.len > 0 and w[0].isAlphaNumeric: initials.add w[0].toUpperAscii
  if projectKind == "browser" or initials.len == 0: initials = "NB"
  project.appendChild(span("avatar" & (if projectKind == "server": " server" else: ""), initials))
  project.appendChild(span("widget-text", if projectKind == "server": projectLabel else: "Nim Bindweb WASM IDE"))
  if projectKind == "server": project.addClass("server")
  project.appendChild(icon("general/chevronDown", "ic chevron"))
  project.setAttribute("title", if projectKind == "server": "Server folder " & projectPath else: "Project (browser storage)")
  project.onClick(proc() = discard runById("project.menu"))
  let drag = div0("tb-drag")
  let runConfig = h("button", "tb-widget run-config")
  runConfig.appendChild(icon("nim", "ic"))
  runConfigText = span("widget-text", buildEntry)
  runConfig.appendChild(runConfigText)
  runConfig.appendChild(icon("general/chevronDown", "ic chevron"))
  runConfig.setAttribute("title", "Run/Debug Configurations (" & prettyKey(shortcutOf("run.chooseConfig")) & ")")
  runConfig.onClick(proc() = discard runById("run.chooseConfig"))
  proc tb(iconName, title, id: string, cls = ""): Node =
    let b = h("button", "tb-icon " & cls)
    b.appendChild(icon(iconName, "ic"))
    let k = prettyKey(shortcutOf(id))
    b.setAttribute("title", title & (if k.len > 0: " (" & k & ")" else: ""))
    b.onClick(proc() = discard runById(id))
    b
  let run = tb("run/run", "Run '" & buildEntry & "'", "run.run", "run")
  let build = tb("build/build", "Build Project", "build.buildProject")
  let stop = tb("run/stop", "Stop", "run.stop", "stop")
  let diagBtn = tb("toolwindows/hierarchy", "Web Routes Diagram", "diagram.showRoutes", "diag-tb")
  let search = tb("general/search", "Search Everywhere", "navigate.searchEverywhere")
  let gear = tb("general/settings", "Settings", "file.settings")
  result.kids(menuBtn, project, drag, runConfig, run, build, stop, div0("tb-sep"), diagBtn, search, gear)

proc buildEmptyState(): Node =
  result = div0("empty-state")
  let list = div0("empty-list")
  for (label, id) in [("Search Everywhere", "navigate.searchEverywhere"), ("Go to File", "navigate.gotoFile"),
                      ("Recent Files", "navigate.recentFiles"), ("Find Action", "navigate.findAction"),
                      ("Web Routes Diagram", "diagram.showRoutes"), ("Run", "run.run")]:
    closureScope:
      let row = div0("empty-row")
      row.appendChild(span("empty-label", label))
      row.appendChild(span("empty-key", prettyKey(shortcutOf(id))))
      let aid = id
      row.onClick(proc() = discard runById(aid))
      list.appendChild(row)
  list.appendChild(div0("empty-row note", "Drop files here to add them to the project"))
  result.appendChild(list)

proc buildWorkbench*(root: Node) =
  frame = div0("workbench")
  toolbar = mainToolbar()
  let middle = div0("wb-middle")
  stripeTop = div0("stripe left")
  stripeLeftTop = div0("stripe-group")
  stripeBottom = div0("stripe-group bottom-group")
  stripeTop.kids(stripeLeftTop, div0("stripe-fill"), stripeBottom)
  stripeRight = div0("stripe right")
  islands = div0("islands")
  sideIsland[sideLeft] = div0("island side-island left")
  sideIsland[sideRight] = div0("island side-island right")
  sideIsland[sideBottom] = div0("island bottom-island")
  for s in Side:
    sideIsland[s].hidden = true
    splitters[s] = splitter(s)
  centerCol = div0("center-col")
  editorIsland = div0("island editor-island")
  tabsBar = div0("tabs")
  editorHost = div0("editor-wrap")
  diagramHost = div0("diagram-host")
  diagramHost.hidden = true
  emptyState = buildEmptyState()
  editorIsland.kids(tabsBar, editorHost, diagramHost, emptyState)
  centerCol.kids(editorIsland, splitters[sideBottom], sideIsland[sideBottom])
  mobileScrim = div0("mobile-scrim")
  mobileScrim.hidden = true
  mobileScrim.on("pointerdown", proc(e: Event) =
    if shown[sideLeft] != nil: doHideTool(shown[sideLeft].id)
    if shown[sideRight] != nil: doHideTool(shown[sideRight].id)
    e.preventDefault())
  islands.kids(mobileScrim, sideIsland[sideLeft], splitters[sideLeft], centerCol, splitters[sideRight], sideIsland[sideRight])
  middle.kids(stripeTop, islands, stripeRight)
  statusBar = div0("status-bar")
  statusPath = div0("status-path")
  statusMsg = div0("status-msg")
  progressBar = div0("status-progress")
  progressBar.hidden = true
  let progressWrap = div0("status-progress-wrap")
  progressWrap.appendChild(progressBar)
  statusPos = h("button", "status-item status-pos")
  statusPos.setAttribute("title", "Go to Line:Column (" & prettyKey(shortcutOf("navigate.gotoLine")) & ")")
  statusPos.onClick(proc() = discard runById("navigate.gotoLine"))
  statusEol = span("status-item status-eol")
  let enc = span("status-item status-enc", "UTF-8")
  statusIndent = span("status-item status-indent")
  statusLang = span("status-item status-lang")
  statusRO = span("status-item status-ro ro")
  statusRO.appendChild(icon("general/locked", "ic"))
  statusRO.setAttribute("title", "Read-only: a library file")
  statusRO.hidden = true
  let notifBtn = h("button", "status-item status-notif")
  notifBtn.appendChild(icon("toolwindows/notifications", "ic"))
  notifBtn.setAttribute("title", "Notifications")
  statusBar.kids(statusPath, div0("status-fill"), statusMsg, progressWrap, statusPos, statusEol, enc, statusIndent, statusLang, statusRO, notifBtn)
  frame.kids(toolbar, middle, statusBar)
  root.appendChild(frame)
  initEditor(editorHost)
  # Stripe buttons for every registered tool window.
  for t in toolWindows:
    let b = stripeButton(t)
    case t.side
    of sideLeft: stripeLeftTop.appendChild(b)
    of sideBottom: stripeBottom.appendChild(b)
    of sideRight: stripeRight.appendChild(b)
  applySizes()
  # Hooks for the other modules.
  openFile = openFileImpl
  showToolWindow = doShowTool
  hideToolWindow = doHideTool
  toggleToolWindow = doToggleTool
  refreshTabs = proc() =
    renderTabs()
    scheduleAutosave()
  refreshStatus = renderStatus
  saveDoc = saveDocImpl
  persistLayout = storeLayout
  notify = proc(text: string, kind = "info") = balloon(text, kind)
  revealInEditor = proc(line, col: int, select = 0) =
    let d = active
    if d == nil: return
    let p = d.buf.clamp(pos(line, col))
    d.carets = @[Caret(anchor: p, head: (if select > 0: pos(p.line, p.col + select) else: p), goal: -1)]
    afterChange(center = true)
    focusInput()
  focusEditor = proc() = focusInput()
  focusNow = currentFocus
  document.on("keydown", onKeyDown, capture = true)
  document.on("keyup", onKeyUp, capture = true)
  window.on("resize", proc(e: Event) = syncMobileScrim())
  # Leaving the page saves.
  window.on("blur", proc(e: Event) = saveAll())
  window.on("beforeunload", proc(e: Event) =
    saveAll()
    storeLayout())

proc restoreLayout*() =
  let (ok, raw) = storageGet(layoutKey())
  var j: JsonNode
  if ok:
    try: j = parseJson(raw)
    except CatchableError: j = nil
  if j != nil:
    buildEntry = j{"buildEntry"}.getStr(buildEntry)
    if not runConfigText.isNil: runConfigText.text = buildEntry
    let sz = j{"sizes"}
    if sz != nil and sz.kind == JArray and sz.len == 3:
      for s in Side: sizes[s] = sz[ord(s)].getFloat(sizes[s])
    applySizes()
    if j{"recent"} != nil:
      for r in j["recent"]:
        if files.hasKey(r.getStr) or isLib(r.getStr): recent.add r.getStr
    if j{"bookmarks"} != nil:
      for b in j["bookmarks"]:
        bookmarks.add Location(path: b{"path"}.getStr, line: b{"line"}.getInt, col: b{"col"}.getInt,
                               entity: b{"entity"}.getStr, kind: b{"kind"}.getStr, owner: b{"owner"}.getStr)
    if j{"open"} != nil:
      for p in j["open"]:
        if files.hasKey(p.getStr) and not files[p.getStr].dir: openFile(p.getStr, focus = false)
    let act = j{"active"}.getStr
    if act.len > 0 and docFor(act) != nil: openFile(act, focus = false)
    let sides = j{"sides"}
    if sides != nil and sides.kind == JArray:
      for s in sides:
        let tid = s.getStr
        if tid.len == 0: continue
        let tw = toolWindow(tid)
        if isNarrowScreen() and tw != nil and tw.side != sideBottom: continue
        doShowTool(tid, focus = false)
  else:
    if not isNarrowScreen():
      doShowTool("project", focus = false)
  if docs.len == 0:
    let entry = if files.hasKey(buildEntry): buildEntry elif files.hasKey("main.nim"): "main.nim" else: ""
    if entry.len > 0: openFile(entry, focus = false)
  if docs.len == 0: emptyState.hidden = false
  focusInput()

proc toggleMaximizeEditor*() =
  ## Ctrl+Shift+F12: hide every tool window, or bring them back.
  maximized = not maximized
  frame.toggleClass("maximized", maximized)
  for s in Side:
    sideIsland[s].toggleClass("max-hidden", maximized)
    splitters[s].toggleClass("max-hidden", maximized)
