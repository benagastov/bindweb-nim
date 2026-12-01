## Nim Bindweb WASM IDE — entry point. The page (index.html) loads
## toolchain.js, which loads qweb.js, which instantiates this module and
## calls qw_main(): build the workbench, load the project, register every
## action, start the compiler in the background.

import std/[strutils, json, tables, sets]
import ../web/qweb
import dom, state, actions, layout, popups, project, editor, edit, textbuf, lexer, symbols, insight,
       workbench, toolwins, navigation, templates, diagram, examples_data,
       content_model, content_ui, media_ui

{.pragma: wexport, exportc,
  codegenDecl: "__attribute__((export_name(\"$2\"))) $1 $2$3".}

proc NimMain() {.importc, cdecl.}

var started = false
var compilerReady = false
var running = false

proc now(): float = perfNow()

proc ed(): Doc = active

proc withDoc(body: proc(d: Doc)): proc() =
  result = proc() =
    let d = active
    if d != nil and not isDiagramPath(d.path): body(d)

proc hasDoc(): bool = active != nil and not isDiagramPath(active.path)
proc canEdit(): bool = hasDoc() and not active.readOnly

proc changed() =
  docChanged()
  afterChange()
  schedulePagesPostsRefresh()
  if refreshDiagramHook != nil: refreshDiagramHook()

# ------------------------------------------------------------- theme --

proc applyTheme() =
  documentElement.setAttribute("data-theme", settings.theme)
  loadPalette()
  measureFont()
  resize()
  layoutChanged()
  if diagramThemeHook != nil: diagramThemeHook()

proc applyAllSettings() =
  isMac = settings.keymap == "macos"
  macGlyphs = isMac
  useKeymap(isMac)
  applyTheme()
  if not runConfigText.isNil: runConfigText.text = buildEntry
  renderTree()

# ----------------------------------------------------- problems --

proc setProblems(list: seq[Problem], forPath = "") =
  ## Problems from a check of one file replace that file's; from a build,
  ## everything.
  if forPath.len > 0:
    var kept: seq[Problem]
    for p in problems:
      if p.path != forPath: kept.add p
    problems = kept & list
  else:
    problems = list
  for d in docs:
    d.problems.setLen(0)
    for p in problems:
      if p.path == d.path: d.problems.add p
  renderProblems()
  repaintEditor()
  renderStatus()

proc inspectFile(d: Doc, quiet = false) =
  if d == nil or d.lang != langNim or isLib(d.path): return
  if not compilerReady:
    if not quiet: balloon("The compiler is still loading", "info", 2500)
    return
  if running: return
  let path = d.path
  setStatusMessage("Checking " & baseName(path) & "…", "busy")
  tc("check", path, d.buf.text, proc(j: JsonNode) =
    if j{"skippedNative"}.getBool:
      setProblems(@[], path)
      setStatusMessage("Native server module (" & baseName(path) & ") — check natively with nim check", "ok")
      return
    let raw = j{"stderr"}.getStr & "\n" & j{"stdout"}.getStr
    var list: seq[Problem]
    for p in parseCompilerOutput(raw):
      if p.path == path: list.add p
    setProblems(list, path)
    if diagramCompilerHook != nil: diagramCompilerHook(raw, path, j{"ms"}.getInt)
    var errs = 0
    for p in list:
      if p.severity == sevError: inc errs
    setStatusMessage(if errs == 0: "No errors in " & baseName(path) & " (" & $j{"ms"}.getInt & " ms)"
                     else: $errs & " error" & (if errs == 1: "" else: "s") & " in " & baseName(path),
                     if errs == 0: "ok" else: "err")
    if errs > 0 and not quiet: showToolWindow("problems", false))

# ------------------------------------------------------- run / build --

proc runFile(path: string) =
  if not compilerReady:
    balloon("The compiler is still loading — Run starts when it is ready", "info", 3000)
    return
  if running: return
  if not path.endsWith(".nim"):
    balloon("Run compiles a .nim file. Open one, or pick a configuration.", "warning")
    return
  saveAll(proc() =
    running = true
    showToolWindow("run", false)
    showToolWindow("preview", false)
    consoleClear()
    consoleLog("Running " & path & "…", "step")
    setPreviewTitle(path)
    let source = textOf(path)
    tc("run", path, source, settings.optimize, previewEl, proc(j: JsonNode) =
      running = false
      let raw = j{"raw"}.getStr
      let list = parseCompilerOutput(raw)
      setProblems(list, path)
      if diagramCompilerHook != nil: diagramCompilerHook(raw, path, 0)
      if j{"ok"}.getBool:
        let resolved = j{"resolvedPath"}.getStr
        if j{"skippedNative"}.getBool:
          setPreviewTitle(path & " (native server)")
          consoleLog("Native server module: run locally with nim c -r " & path, "info")
        elif resolved.len > 0:
          setPreviewTitle(resolved & " (preview for " & baseName(path) & ")")
          consoleLog("Process started: " & resolved & " (compiled in " & j{"seconds"}.getStr & " s)", "ok")
        else:
          consoleLog("Process started: " & path & " (compiled in " & j{"seconds"}.getStr & " s)", "ok")
      else:
        let err = j{"error"}.getStr
        if err.len > 0: consoleLog(err, "error")
        for line in raw.split('\n'):
          if line.strip.len > 0 and ("Error:" in line or "error:" in line): consoleLog(line, "error")
        consoleLog("Run failed", "error")
        if list.len > 0: showToolWindow("problems", false)))

proc runEntry() =
  let path = if runConfigText.getStr("textContent") == "Current File":
               (if active != nil: active.path else: "")
             else: buildEntry
  runFile(if files.hasKey(path): path else: (if active != nil: active.path else: path))

proc buildProject() =
  if not compilerReady:
    balloon("The compiler is still loading", "info", 2500)
    return
  if running: return
  saveAll(proc() =
    running = true
    showToolWindow("run", false)
    consoleClear()
    consoleLog("Building the project (entry " & buildEntry & ")…", "step")
    let opts = $(%*{"entry": buildEntry, "optimize": settings.optimize, "open": (if active != nil: active.path else: "")})
    tc("build", opts, proc(j: JsonNode) =
      running = false
      var list: seq[Problem]
      if j{"problems"} != nil:
        for pr in j["problems"]:
          for p in parseCompilerOutput(pr{"raw"}.getStr): list.add p
      setProblems(list)
      if j{"ok"}.getBool:
        consoleLog(j{"summary"}.getStr, "ok")
        balloon("Build finished: " & $j{"deployed"}.len & " module" & (if j{"deployed"}.len == 1: "" else: "s"), "ok")
        refreshSite()
        showToolWindow("preview", false)
        discard runById("preview.site")
      else:
        consoleLog(j{"summary"}.getStr, "error")
        if list.len > 0: showToolWindow("problems", false)))

# -------------------------------------------------------- navigation --

proc navigate(back: bool) =
  let fromStack = if back: addr backStack else: addr forwardStack
  let toStack = if back: addr forwardStack else: addr backStack
  if fromStack[].len == 0: return
  if active != nil:
    let p = active.primary.head
    toStack[].add Location(path: active.path, line: p.line, col: p.col)
  let loc = fromStack[].pop()
  openFile(loc.path, loc.line, loc.col)

proc nextError(delta: int) =
  let d = active
  if d == nil or d.problems.len == 0:
    balloon("No problems in this file", "info", 1800)
    return
  let p = d.primary.head
  var list = d.problems
  var best = -1
  if delta > 0:
    for i, pr in list:
      if pr.line > p.line or (pr.line == p.line and pr.col > p.col):
        if best < 0 or pos(pr.line, pr.col) < pos(list[best].line, list[best].col): best = i
    if best < 0:
      best = 0
      for i, pr in list:
        if pos(pr.line, pr.col) < pos(list[best].line, list[best].col): best = i
  else:
    for i, pr in list:
      if pr.line < p.line or (pr.line == p.line and pr.col < p.col):
        if best < 0 or pos(list[best].line, list[best].col) < pos(pr.line, pr.col): best = i
    if best < 0:
      best = 0
      for i, pr in list:
        if pos(list[best].line, list[best].col) < pos(pr.line, pr.col): best = i
  let pr = list[best]
  revealInEditor(pr.line, pr.col)
  balloon(pr.message, if pr.severity == sevError: "error" else: "warning", 3500)

proc nextMethod(delta: int) =
  let d = active
  if d == nil: return
  d.ensureSyms()
  let line = d.primary.head.line
  var lines: seq[int]
  for s in d.syms.syms:
    if isRoutine(s.kind) or isTypeKind(s.kind): lines.add s.line
  var target = -1
  for l in lines:
    if delta > 0 and l > line and (target < 0 or l < target): target = l
    if delta < 0 and l < line and (target < 0 or l > target): target = l
  if target >= 0: revealInEditor(target, leadingSpace(d.buf.lines[target]))

proc toggleBookmark() =
  ## On a line that declares something (proc, var, let, const, type…), the
  ## bookmark is an entity bookmark that follows the declaration as code is
  ## added above it; on any other line it marks the line.
  let d = active
  if d == nil: return
  let l = d.primary.head.line
  resolveBookmarks(d.path)
  for i, b in bookmarks:
    if b.path == d.path and b.line == l:
      bookmarks.delete(i)
      renderBookmarks()
      repaintEditor()
      persistLayout()
      return
  d.ensureSyms()
  let caretCol = d.primary.head.col
  var pick = -1
  for i, s in d.syms.syms:
    if s.line != l or s.kind == skParam: continue
    # Several on one line (var a, b): the one under or before the caret.
    if pick < 0 or (s.col <= caretCol and s.col > d.syms.syms[pick].col) or
        (d.syms.syms[pick].col > caretCol and s.col < d.syms.syms[pick].col):
      pick = i
  if pick >= 0:
    let s = d.syms.syms[pick]
    bookmarks.add Location(path: d.path, line: l, col: s.col, entity: s.name, kind: kindLabel(s.kind), owner: s.container)
  else:
    bookmarks.add Location(path: d.path, line: l)
  renderBookmarks()
  renderEntities()
  repaintEditor()
  persistLayout()

# ------------------------------------------------------- project ops --

proc targetDir(): string =
  let (ok, path, isDir) = selectedRow()
  if ok and focusNow() == fProject: (if isDir: path else: dirName(path))
  elif active != nil and not isLib(active.path): dirName(active.path)
  else: ""

proc newFile(folder = false) =
  let dir = targetDir()
  let prefix = if dir.len > 0: dir & "/" else: ""
  inputDialog(if folder: "New Directory" else: "New File",
    if folder: "Name:" else: "Name (with extension, e.g. util.nim or sub/util.nim):",
    prefix & (if folder: "" else: ".nim"), proc(value: string) =
      var p = value.strip.strip(chars = {'/'})
      if p.len == 0: return
      if files.hasKey(p):
        balloon(p & " already exists", "warning")
        return
      if folder:
        tc("mkdir", "workspace", p, proc(j: JsonNode) =
          if j{"ok"}.getBool: refreshProject())
      else:
        let lang = langFor(p)
        let body = if lang == langNim: "## " & baseName(p) & "\n\n" else: ""
        writeProjectFile(p, body, proc(ok: bool) =
          if ok:
            refreshProject()
            openFile(p, body.count('\n'), 0)),
    selectUntil = (if folder: -1 else: prefix.len), okText = "Create")

proc renameSelected() =
  let (ok, path, isDir) = selectedRow()
  if not ok or path.len == 0: return
  inputDialog("Rename", "Rename " & (if isDir: "directory" else: "file") & " '" & baseName(path) & "' to:",
    path, proc(value: string) =
      let np = value.strip.strip(chars = {'/'})
      if np.len == 0 or np == path: return
      saveAll(proc() =
        tc("rename", "workspace", path, np, proc(j: JsonNode) =
          if not j{"ok"}.getBool:
            balloon("Rename failed: " & j{"error"}.getStr, "error")
            return
          for d in docs:
            if d.path == path: d.path = np
            elif isDir and d.path.startsWith(path & "/"): d.path = np & d.path[path.len .. ^1]
          if buildEntry == path: buildEntry = np
          refreshProject()
          renderTabs())),
    selectUntil = (if isDir: -1 else: path.len - (path.len - path.rfind('.')) ))

proc deleteSelected() =
  let (ok, path, isDir) = selectedRow()
  if not ok or path.len == 0: return
  confirmDialog("Delete", "Delete " & (if isDir: "directory" else: "file") & " '" & path & "'" &
      (if isDir: " and everything in it" else: "") & "? This cannot be undone.", "Delete", proc() =
    tc("remove", "workspace", path, proc(j: JsonNode) =
      for d in docs:
        if d.path == path or (isDir and d.path.startsWith(path & "/")):
          d.buf.savedVersion = d.buf.version
          closeDoc(d)
          break
      refreshProject()), danger = true)

proc projectContextMenu() =
  let (ok, path, isDir) = selectedRow()
  let p = newListPopup("menu")
  var items: seq[PopupItem]
  items.add PopupItem(text: "New File…", icon: "general/add", key: "file.new", right: prettyKey(shortcutOf("file.new")))
  items.add PopupItem(text: "New Directory…", icon: "nodes/folder", key: "file.newFolder")
  items.add PopupItem(text: "Upload Files…", key: "file.upload")
  if ok and path.len > 0:
    items.add PopupItem(text: "Rename…", key: "project.rename", right: prettyKey(shortcutOf("project.rename")), header: " ")
    items.add PopupItem(text: "Delete…", icon: "general/delete", key: "project.delete", right: prettyKey(shortcutOf("project.delete")))
    items.add PopupItem(text: "Copy Path", icon: "general/copy", key: "copyPath")
    if not isDir and path.endsWith(".nim"):
      items.add PopupItem(text: "Run '" & baseName(path) & "'", icon: "run/run", key: "runThis", header: " ",
                          right: prettyKey(shortcutOf("run.runContext")))
      items.add PopupItem(text: "Set as Build Entry", key: "entry")
    elif isDir:
      items.add PopupItem(text: "Show Folder Web Routes", icon: "toolwindows/hierarchy", key: "diagDir", header: " ")
  elif ok:
    items.add PopupItem(text: "Show Web Routes Diagram", icon: "toolwindows/hierarchy", key: "diagram.showRoutes", header: " ",
                        right: prettyKey(shortcutOf("diagram.showRoutes")))
  items.add PopupItem(text: "Open Browser Example…", icon: "nodes/module", key: "file.openExample", header: " ")
  items.add PopupItem(text: "Find in Files…", icon: "general/search", key: "find.inPath", header: " ")
  items.add PopupItem(text: "Reload from Disk", icon: "general/refresh", key: "reload")
  items.add PopupItem(text: "Export Project as ZIP", key: "file.exportProject")
  p.setItems(items)
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    case it.key
    of "copyPath": clipboardWrite(path)
    of "diagDir": openFile("diagram://dir/" & path)
    of "runThis": runFile(path)
    of "entry":
      buildEntry = path
      runConfigText.text = path
      renderTree()
      persistLayout()
    of "reload": refreshProject()
    of "project.rename": renameSelected()
    of "project.delete": deleteSelected()
    else: discard runById(it.key)
  let r = tree.rect
  let sel = tree.query(".tree-row.sel")
  if not sel.isNil:
    let sr = sel.rect
    p.place(sr.left + 40, sr.bottom)
  else: p.place(r.left + 20, r.top + 40)

proc chooseRunConfig() =
  let p = newListPopup("menu", title = "Run")
  var items = @[PopupItem(text: "Current File", icon: "run/run", key: "Current File")]
  for path, e in files:
    if not e.dir and path.endsWith(".nim"):
      items.add PopupItem(text: path, icon: "nim", key: path, right: (if path == buildEntry: "build entry" else: ""))
  items.add PopupItem(text: "Edit Configurations…", key: "edit", header: " ")
  p.setItems(items)
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    if it.key == "edit":
      openSettings()
      return
    if it.key != "Current File":
      buildEntry = it.key
    runConfigText.text = it.key
    renderTree()
    persistLayout()
  let btn = document.query(".run-config")
  let r = btn.rect
  p.place(r.left, r.bottom + 4)

# ------------------------------------------------------ server folders --

proc switchProject(spec: JsonNode) =
  ## Saves everything, then reloads the IDE on the other project.
  saveAll(proc() =
    storeLayout()
    toolchain.call("openProject", toArg($spec)))

proc applyBrowserExample(ex: BrowserExample) =
  let filesArr = newJArray()
  for f in ex.files:
    filesArr.add %*{"path": f.path, "content": f.content}
  let diagTarget = if ex.diagramUrl.len > 0: ex.diagramUrl else: "diagram://routes"
  let payload = $(%*{"files": filesArr, "entry": ex.entry, "openDiagram": ex.openDiagram, "diagramUrl": diagTarget})
  tc("loadExample", payload, proc(j: JsonNode) =
    if not j{"ok"}.getBool:
      balloon("Could not load example: " & j{"error"}.getStr, "error")
      return
    if j{"reloaded"}.getBool: return
    for d in docs: d.buf.savedVersion = d.buf.version
    docs.setLen(0)
    active = nil
    recent.setLen(0)
    bookmarks.setLen(0)
    problems.setLen(0)
    buildEntry = ex.entry
    if not runConfigText.isNil: runConfigText.text = buildEntry
    if resetDiagramHook != nil: resetDiagramHook()
    loadProject(proc() =
      renderTree()
      renderTodo()
      renderBookmarks()
      renderProblems()
      if files.hasKey(ex.entry): openFile(ex.entry, focus = not ex.openDiagram)
      if ex.openDiagram: openFile(diagTarget, focus = true)
      storeLayout()
      balloon("Loaded " & ex.label & " (" & $ex.files.len & " file" & (if ex.files.len == 1: "" else: "s") & ")", "ok", 3400)))

proc openBrowserExample() =
  var catalog: seq[BrowserExample] = WebRouteExamples
  try:
    let raw = toolchain.invoke("examples").toStr
    let arr = parseJson(raw)
    if arr.kind == JArray:
      for item in arr.getElems:
        let id = item{"id"}.getStr
        let label = item{"label"}.getStr(id)
        let src = item{"source"}.getStr
        if id.len > 0 and src.len > 0:
          catalog.add BrowserExample(
            id: "classic:" & id, label: label, subtitle: "1 file · BindWeb starter",
            entry: "main.nim", openDiagram: false, diagramUrl: "",
            files: @[ExampleFile(path: "main.nim", content: src)]
          )
  except CatchableError: discard
  let p = newListPopup("menu", title = "Open Browser Example")
  var items: seq[PopupItem]
  for i, ex in catalog:
    let hdr = if i == 0: "Web Routes Full-Stack Demos"
              elif i == WebRouteExamples.len: "Single-File BindWeb Starters"
              else: ""
    items.add PopupItem(text: ex.label, hint: ex.subtitle,
                        icon: (if ex.openDiagram: "toolwindows/hierarchy" else: "nim"),
                        data: i, header: hdr)
  p.setItems(items)
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    if it.data < 0 or it.data >= catalog.len: return
    let chosen = catalog[it.data]
    let note = if projectKind == "server":
                 "Switch to the Browser Project and load '" & chosen.label & "' (" & $chosen.files.len & " file" & (if chosen.files.len == 1: "" else: "s") & ")? Your local/server folder will not be modified."
               else:
                 "Replace the current Browser Project workspace with '" & chosen.label & "' (" & $chosen.files.len & " file" & (if chosen.files.len == 1: "" else: "s") & ")?"
    confirmDialog("Open Browser Example", note, "Open Example", proc() =
      applyBrowserExample(chosen))
  p.center(0.2)

proc pickServerFolder(info: JsonNode) =
  let p = newListPopup("menu", title = "Open Local / Server Folder")
  var items: seq[PopupItem]
  for r in info{"roots"}.getElems:
    let id = r{"id"}.getStr
    let cur = projectKind == "server" and projectKey == "server:" & id
    items.add PopupItem(text: r{"label"}.getStr(id), icon: "nodes/folder", key: "root:" & id,
                        right: r{"path"}.getStr & (if cur: "  · open" else: ""))
  if items.len == 0:
    items.add PopupItem(text: "No folders are configured (pass --dir or add them to workspaces.conf)", key: "none")
  items.add PopupItem(text: "Browser Project (IndexedDB)", icon: "nodes/module", key: "browser", header: " ",
                      right: (if projectKind == "browser": "open" else: ""))
  items.add PopupItem(text: "Forget Access Token", key: "forget")
  p.setItems(items)
  p.onPick = proc(it: PopupItem, how: string) =
    p.close()
    if it.key.startsWith("root:"):
      let id = it.key[5 .. ^1]
      if projectKind == "server" and projectKey == "server:" & id: return
      switchProject(%*{"kind": "server", "root": id})
    elif it.key == "browser":
      if projectKind != "browser": switchProject(%*{"kind": "browser"})
    elif it.key == "forget":
      tc("setServerToken", toArg(""), proc(j: JsonNode) =
        balloon("The access token is forgotten in this browser", "info"))
  p.center(0.2)

proc askServerToken(j: JsonNode)

proc openServerFolder() =
  tc("serverInfo", proc(j: JsonNode) =
    if not j{"ok"}.getBool:
      balloon("Local/server folders need the IDE served by ideserve (Nim) or server/ide_fs_flask.py " &
              "(Flask). On a plain static server only the browser project is available.", "info", 9000)
      return
    if not j{"enabled"}.getBool:
      balloon("Folder access is turned off on this server (start with --dir/--local-open or configure fs.token).", "info", 7000)
      return
    if j{"authed"}.getBool:
      pickServerFolder(j)
      return
    askServerToken(j))

proc askServerToken(j: JsonNode) =
    inputDialog("Open Server Folder", "Access token for this server's folders:", "", proc(value: string) =
      tc("setServerToken", toArg(value.strip), proc(k: JsonNode) =
        if k{"authed"}.getBool: pickServerFolder(k)
        else: balloon("That access token was not accepted", "error")),
      okText = "Connect",
      note = "The token is in " & j{"tokenHint"}.getStr("the server's token file") &
             ". It stays in this browser; the folders are read and written as the server's user.")
    let fields = document.queryAll(".modal-scrim .field")
    if fields.len > 0: fields[^1].setAttribute("type", "password")

proc refreshProjectImpl() =
  loadProject(proc() =
    # Open editors follow files changed elsewhere (the agent API).
    renderTree()
    renderTodo()
    renderEntities()
    renderBookmarks()
    renderPagesPosts()
    renderMediaLibrary()
    if refreshDiagramHook != nil: refreshDiagramHook())

# ------------------------------------------------------------ actions --

proc reg(id, text, group: string, run: proc(), focus: set[Focus] = {}, icon = "", enabled: proc(): bool = nil) =
  register(id, text, group, run, focus, icon, enabled)

proc registerAll() =
  let E = {fEditor}
  # Navigate
  reg("navigate.searchEverywhere", "Search Everywhere", "Navigate", proc() = openSearchEverywhere(seAll), icon = "general/search")
  reg("navigate.gotoClass", "Go to Class…", "Navigate", proc() = openSearchEverywhere(seClasses))
  reg("navigate.gotoFile", "Go to File…", "Navigate", proc() = openSearchEverywhere(seFiles))
  reg("navigate.gotoSymbol", "Go to Symbol…", "Navigate", proc() = openSearchEverywhere(seSymbols))
  reg("navigate.findAction", "Find Action…", "Navigate", proc() = openSearchEverywhere(seActions))
  reg("navigate.searchText", "Search Text in Project…", "Navigate", proc() = openSearchEverywhere(seText))
  reg("navigate.recentFiles", "Recent Files", "Navigate", openRecentFiles)
  reg("navigate.back", "Back", "Navigate", proc() = navigate(true), icon = "general/chevronLeft")
  reg("navigate.forward", "Forward", "Navigate", proc() = navigate(false), icon = "general/chevronRight")
  reg("navigate.gotoLine", "Go to Line:Column…", "Navigate", openGotoLine, enabled = hasDoc)
  reg("navigate.declaration", "Go to Declaration or Usages", "Navigate",
      withDoc(proc(d: Doc) = discard gotoDeclarationAt(d, d.primary.head)), E)
  reg("navigate.fileStructure", "File Structure", "Navigate", openFileStructure, enabled = hasDoc)
  reg("navigate.nextError", "Next Highlighted Error", "Navigate", proc() = nextError(1), E)
  reg("navigate.prevError", "Previous Highlighted Error", "Navigate", proc() = nextError(-1), E)
  reg("navigate.nextMethod", "Next Method", "Navigate", proc() = nextMethod(1), E)
  reg("navigate.previousMethod", "Previous Method", "Navigate", proc() = nextMethod(-1), E)
  reg("navigate.toggleBookmark", "Toggle Bookmark", "Navigate", toggleBookmark, E, icon = "bookmarks/bookmark")
  reg("navigate.showBookmarks", "Show Bookmarks", "Navigate", proc() = showToolWindow("bookmarks"))
  reg("navigate.selectIn", "Select Opened File", "Navigate", proc() =
    if active != nil:
      showToolWindow("project", false)
      selectInProject(active.path), icon = "general/locate")
  reg("navigate.lastEditLocation", "Last Edit Location", "Navigate", proc() =
    if active != nil and backStack.len > 0: navigate(true))
  # Find
  reg("find.inFile", "Find…", "Edit", proc() = openFind(false), E, icon = "general/search")
  reg("find.replaceInFile", "Replace…", "Edit", proc() = openFind(true), E)
  reg("find.next", "Find Next Occurrence", "Edit", proc() = gotoMatch(1), {fEditor})
  reg("find.previous", "Find Previous Occurrence", "Edit", proc() = gotoMatch(-1), {fEditor})
  reg("find.inPath", "Find in Files…", "Edit", proc() = openFindInFiles(false))
  reg("find.replaceInPath", "Replace in Files…", "Edit", proc() = openFindInFiles(true))
  reg("find.usages", "Find Usages", "Edit", findUsagesAt, E)
  reg("find.highlightUsages", "Highlight Usages in File", "Edit", proc() = afterChange(scroll = false), E)
  # Code
  reg("code.completion", "Code Completion", "Code", proc() = openCompletion(false), E)
  reg("code.parameterInfo", "Parameter Info", "Code", showParameterInfo, E)
  reg("code.quickDocumentation", "Quick Documentation", "Code", showQuickDoc, E)
  reg("code.showIntentions", "Show Context Actions", "Code", proc() =
    let d = active
    if d == nil: return
    for p in d.problems:
      if p.line == d.primary.head.line:
        balloon(p.message, if p.severity == sevError: "error" else: "warning", 5000)
        return
    balloon("No context actions here", "info", 1800), E)
  reg("code.showErrorDescription", "Show Error Description", "Code", proc() = nextError(0), E)
  reg("code.reformat", "Reformat Code", "Code", withDoc(proc(d: Doc) =
    d.trimAndTidy(now()); changed()), E, enabled = canEdit)
  reg("code.commentLine", "Comment with Line Comment", "Code", withDoc(proc(d: Doc) =
    d.toggleLineComment(now()); changed()), E, enabled = canEdit)
  reg("code.commentBlock", "Comment with Block Comment", "Code", withDoc(proc(d: Doc) =
    d.toggleBlockComment(now()); changed()), E, enabled = canEdit)
  reg("code.extendSelection", "Extend Selection", "Edit", withDoc(proc(d: Doc) =
    d.extendSelection(); afterChange()), E)
  reg("code.shrinkSelection", "Shrink Selection", "Edit", withDoc(proc(d: Doc) =
    d.shrinkSelection(); afterChange()), E)
  reg("code.duplicateLine", "Duplicate Line or Selection", "Edit", withDoc(proc(d: Doc) =
    d.duplicate(now()); changed()), E, enabled = canEdit)
  reg("code.deleteLine", "Delete Line", "Edit", withDoc(proc(d: Doc) =
    d.deleteLines(now()); changed()), E, enabled = canEdit)
  reg("code.moveLineUp", "Move Line Up", "Code", withDoc(proc(d: Doc) =
    d.moveLines(true, now()); changed()), E, enabled = canEdit)
  reg("code.moveLineDown", "Move Line Down", "Code", withDoc(proc(d: Doc) =
    d.moveLines(false, now()); changed()), E, enabled = canEdit)
  reg("code.moveStatementUp", "Move Statement Up", "Code", withDoc(proc(d: Doc) =
    d.moveLines(true, now()); changed()), E, enabled = canEdit)
  reg("code.moveStatementDown", "Move Statement Down", "Code", withDoc(proc(d: Doc) =
    d.moveLines(false, now()); changed()), E, enabled = canEdit)
  reg("code.fold", "Collapse", "Code", withDoc(proc(d: Doc) =
    var l = d.primary.head.line
    # The region the caret is in, from the innermost out.
    while l >= 0:
      let e = d.foldEnd(l)
      if e >= d.primary.head.line and d.isFolded(l) < 0 and e > l:
        discard d.toggleFold(l)
        d.carets = @[Caret(anchor: pos(l, d.buf.lines[l].len), head: pos(l, d.buf.lines[l].len), goal: -1)]
        break
      dec l
    afterChange()), E)
  reg("code.unfold", "Expand", "Code", withDoc(proc(d: Doc) =
    let i = d.isFolded(d.primary.head.line)
    if i >= 0: d.folds.delete(i)
    afterChange()), E)
  reg("code.foldAll", "Collapse All", "Code", withDoc(proc(d: Doc) =
    d.folds.setLen(0)
    var l = 0
    while l < d.buf.lines.len:
      let e = d.foldEnd(l)
      if e > l and leadingSpace(d.buf.lines[l]) == 0:
        d.folds.add Fold(start: l, stop: e)
        l = e + 1
      else: inc l
    d.fixFolds()
    afterChange()), E)
  reg("code.unfoldAll", "Expand All", "Code", withDoc(proc(d: Doc) =
    d.folds.setLen(0); afterChange()), E)
  reg("code.addCaretNextOccurrence", "Add Selection for Next Occurrence", "Edit", withDoc(proc(d: Doc) =
    discard d.addNextOccurrence(); afterChange()), E)
  reg("code.unselectOccurrence", "Unselect Occurrence", "Edit", withDoc(proc(d: Doc) =
    if d.carets.len > 1: d.carets.setLen(d.carets.len - 1)
    afterChange()), E)
  reg("code.selectAllOccurrences", "Select All Occurrences", "Edit", withDoc(proc(d: Doc) =
    d.selectAllOccurrences(); afterChange()), E)
  reg("code.addCaretsToLineEnds", "Add Carets to Ends of Selected Lines", "Edit", withDoc(proc(d: Doc) =
    let c = d.primary
    var cs: seq[Caret]
    for l in c.selFrom.line .. c.selTo.line:
      let p = pos(l, d.buf.lines[l].len)
      cs.add Caret(anchor: p, head: p, goal: -1)
    if cs.len > 0: d.carets = cs
    afterChange()), E)
  reg("code.startNewLine", "Start New Line", "Edit", withDoc(proc(d: Doc) =
    d.startNewLine(false, now()); changed()), E, enabled = canEdit)
  reg("code.startNewLineBefore", "Start New Line Before Current", "Edit", withDoc(proc(d: Doc) =
    d.startNewLine(true, now()); changed()), E, enabled = canEdit)
  reg("code.splitLine", "Split Line", "Edit", withDoc(proc(d: Doc) =
    let keep = d.caretPairs
    d.enter(now())
    d.setCaretPairs(keep)
    changed()), E, enabled = canEdit)
  reg("code.joinLines", "Join Lines", "Edit", withDoc(proc(d: Doc) =
    d.joinLines(now()); changed()), E, enabled = canEdit)
  reg("code.toggleCase", "Toggle Case", "Edit", withDoc(proc(d: Doc) =
    d.toggleCase(now()); changed()), E, enabled = canEdit)
  reg("editor.matchBrace", "Move Caret to Matching Brace", "Navigate", withDoc(proc(d: Doc) =
    let (ok, p) = d.matchBracket(d.primary.head)
    if ok:
      d.carets = @[Caret(anchor: p, head: p, goal: -1)]
      afterChange()), E)
  reg("editor.scrollToCenter", "Scroll to Center", "View", proc() = afterChange(center = true), E)
  reg("editor.codeBlockStart", "Move Caret to Code Block Start", "Navigate", withDoc(proc(d: Doc) =
    var l = d.primary.head.line
    let ind = leadingSpace(d.buf.lines[l])
    while l > 0 and (d.buf.lines[l - 1].strip.len == 0 or leadingSpace(d.buf.lines[l - 1]) >= ind): dec l
    d.carets = @[Caret(anchor: pos(l, ind), head: pos(l, ind), goal: -1)]
    afterChange()), E)
  reg("editor.codeBlockEnd", "Move Caret to Code Block End", "Navigate", withDoc(proc(d: Doc) =
    var l = d.primary.head.line
    let ind = leadingSpace(d.buf.lines[l])
    while l < d.buf.lines.high and (d.buf.lines[l + 1].strip.len == 0 or leadingSpace(d.buf.lines[l + 1]) >= ind): inc l
    let p = pos(l, d.buf.lines[l].len)
    d.carets = @[Caret(anchor: p, head: p, goal: -1)]
    afterChange()), E)
  for (id, text, up) in [("editor.cloneCaretAbove", "Clone Caret Above", true), ("editor.cloneCaretBelow", "Clone Caret Below", false)]:
    closureScope:
      let goingUp = up
      reg(id, text, "Edit", withDoc(proc(d: Doc) =
        let c = d.primary.head
        let l = c.line + (if goingUp: -1 else: 1)
        if l >= 0 and l < d.buf.lines.len:
          let p = pos(l, colAtCell(d.buf.lines[l], cells(d.buf.lines[c.line], c.col)))
          d.carets.add Caret(anchor: p, head: p, goal: -1)
          d.normalize()
          afterChange()), E)
  reg("editor.undo", "Undo", "Edit", withDoc(proc(d: Doc) =
    if d.buf.canUndo:
      d.setCaretPairs(d.buf.undo())
      changed()), E, icon = "general/undo")
  reg("editor.redo", "Redo", "Edit", withDoc(proc(d: Doc) =
    if d.buf.canRedo:
      d.setCaretPairs(d.buf.redo())
      changed()), E, icon = "general/redo")
  reg("editor.selectAll", "Select All", "Edit", withDoc(proc(d: Doc) =
    d.carets = @[Caret(anchor: pos(0, 0), head: d.buf.lastPos, goal: -1)]
    afterChange(scroll = false)), E)
  reg("editor.increaseFontSize", "Increase Font Size", "View", proc() =
    settings.fontSize = min(32, settings.fontSize + 1); applyAllSettings(); persistLayout())
  reg("editor.decreaseFontSize", "Decrease Font Size", "View", proc() =
    settings.fontSize = max(8, settings.fontSize - 1); applyAllSettings(); persistLayout())
  reg("editor.copyPath", "Copy Path", "Edit", proc() =
    if active != nil:
      clipboardWrite(displayPath(active.path))
      balloon("Copied " & displayPath(active.path), "ok", 1800), icon = "general/copy")
  reg("editor.toggleSoftWrap", "Soft-Wrap", "View", proc() =
    settings.softWrap = not settings.softWrap
    layoutChanged()
    revealCaret()
    persistLayout(), icon = "general/softWrap")
  reg("editor.toggleParamHints", "Show Parameter Name Hints", "View", proc() =
    settings.paramHints = not settings.paramHints
    layoutChanged()
    persistLayout())
  reg("view.showWhitespace", "Show Whitespaces", "View", proc() =
    settings.showWhitespace = not settings.showWhitespace; repaintEditor(); persistLayout())
  reg("refactor.rename", "Rename…", "Refactor", renameAt, E, enabled = canEdit)
  reg("code.pasteFromHistory", "Paste from History…", "Edit", pasteFromHistory, E, enabled = canEdit)
  reg("code.cyclicExpandWord", "Cyclic Expand Word", "Code", cyclicExpandWord, E, enabled = canEdit)
  reg("code.surroundWith", "Surround With…", "Code", surroundWith, E, enabled = canEdit)
  reg("code.insertLiveTemplate", "Insert Live Template…", "Code", insertLiveTemplate, E, enabled = canEdit)
  reg("editor.copy", "Copy", "Edit", proc() =
    if active != nil:
      let t = copyText(false)
      remember(t)
      clipboardWrite(t), icon = "general/copy", enabled = hasDoc)
  reg("editor.cut", "Cut", "Edit", proc() =
    if active != nil and not active.readOnly:
      let t = copyText(true)
      remember(t)
      clipboardWrite(t), icon = "general/cut", enabled = canEdit)
  reg("editor.paste", "Paste", "Edit", proc() =
    tc("readClipboard", proc(j: JsonNode) =
      if j.kind == JString: paste(j.getStr)
      elif editor.v.clipHistory.len > 0: paste(editor.v.clipHistory[0])), icon = "general/paste", enabled = canEdit)
  reg("project.rename", "Rename…", "hidden", renameSelected, {fProject})
  reg("project.delete", "Delete…", "hidden", deleteSelected, {fProject})
  reg("project.contextMenu", "", "hidden", projectContextMenu)
  reg("project.menu", "", "hidden", proc() =
    let p = newListPopup("menu", title = "Project")
    var head = @[PopupItem(text: "Open Server Folder…", icon: "nodes/folder", key: "file.openServerFolder")]
    if projectKind == "server":
      head.insert(PopupItem(text: projectLabel, icon: "nodes/folder", key: "noop", right: projectPath), 0)
      head.add PopupItem(text: "Open Browser Project", icon: "nodes/module", key: "file.openBrowserProject")
    head.add PopupItem(text: "Open Browser Example…", icon: "toolwindows/hierarchy", key: "file.openExample")
    p.setItems(head & @[PopupItem(text: "Export Project as ZIP", key: "file.exportProject", header: " "),
                 PopupItem(text: "Export Site as ZIP", key: "file.exportSite"),
                 PopupItem(text: "Upload Files…", key: "file.upload"),
                 PopupItem(text: "Reload from Disk", key: "reload")])
    p.onPick = proc(it: PopupItem, how: string) =
      p.close()
      if it.key == "reload": refreshProject()
      elif it.key != "noop": discard runById(it.key)
    let r = document.query(".project-widget").rect
    p.place(r.left, r.bottom + 4))
  # File
  reg("file.save", "Save All", "File", proc() =
    saveAll(proc() =
      setStatusMessage("All files are saved", "ok")
      inspectFile(active, quiet = true)), icon = "general/greenCheckmark")
  reg("file.settings", "Settings…", "File", openSettings, icon = "general/settings")
  reg("file.new", "New File…", "File", proc() = newFile(false), icon = "general/add")
  reg("file.newFolder", "New Directory…", "File", proc() = newFile(true), icon = "nodes/folder")
  reg("content.newPage", "New Page…", "File", proc() = openNewContentDialog(ckPage), icon = "toolwindows/pages")
  reg("content.newPost", "New Post…", "File", proc() = openNewContentDialog(ckPost), icon = "fileTypes/markdown")
  reg("media.upload", "Upload to Media Library…", "File", triggerMediaUpload, icon = "toolwindows/media")
  reg("file.upload", "Upload Files…", "File", proc() =
    let input = h("input")
    input.typ = "file"
    input.setProp("multiple", true)
    input.on("change", proc(e: Event) =
      tc("importFiles", input.getNode("files"), targetDir(), proc(j: JsonNode) =
        if j.kind == JArray:
          balloon("Added " & $j.len & " file(s)", "ok")
          refreshProject()))
    input.click())
  reg("file.openExample", "Open Browser Example…", "File", openBrowserExample, icon = "toolwindows/hierarchy")
  reg("file.openServerFolder", "Open Server Folder…", "File", openServerFolder, icon = "nodes/folder")
  reg("file.openBrowserProject", "Open Browser Project", "File", proc() = switchProject(%*{"kind": "browser"}),
      enabled = proc(): bool = projectKind == "server")
  reg("file.exportProject", "Export Project as ZIP", "File", proc() = tc("exportZip", "workspace", proc(j: JsonNode) = discard))
  reg("file.exportSite", "Export Site as ZIP", "File", proc() =
    tc("exportZip", "site", proc(j: JsonNode) =
      if not j{"ok"}.getBool: balloon("Build the project first", "warning")))
  reg("editor.closeTab", "Close Tab", "Window", proc() = closeDoc(active), enabled = proc(): bool = active != nil)
  reg("diagram.showRoutes", "Show Web Routes Diagram", "View", proc() =
    openFile("diagram://routes"), icon = "toolwindows/hierarchy")
  reg("editor.reopenClosedTab", "Reopen Closed Tab", "Window", reopenClosed)
  reg("editor.nextTab", "Select Next Tab", "Window", proc() =
    if docs.len > 1: openFile(docs[(docs.find(active) + 1) mod docs.len].path))
  reg("editor.prevTab", "Select Previous Tab", "Window", proc() =
    if docs.len > 1: openFile(docs[(docs.find(active) + docs.len - 1) mod docs.len].path))
  # Tool windows
  for t in toolWindows:
    closureScope:
      let id = t.id
      reg(t.actionId, t.title, "Tool Windows", proc() = toggleToolWindow(id), icon = t.iconName)
  reg("view.toolWindows", "Tool Windows…", "View", openRecentFiles)
  reg("toolwindow.hideAll", "Hide All Tool Windows", "Window", toggleMaximizeEditor)
  reg("toolwindow.jumpToLast", "Jump to Last Tool Window", "Window", proc() =
    if lastTool != nil: showToolWindow(lastTool.id))
  reg("toolwindow.hideActive", "Hide Active Tool Window", "Window", proc() =
    let a = activeElement()
    for s in Side:
      if shown[s] != nil and shown[s].root.contains(a):
        hideToolWindow(shown[s].id)
        return
    if lastTool != nil: hideToolWindow(lastTool.id))
  reg("toolwindow.focusEditor", "Focus Editor", "Window", proc() =
    closeCurrent()
    closeDocPopup()
    focusEditor(), {fProject, fTool})
  # Build and run
  reg("build.buildProject", "Build Project", "Build", buildProject, icon = "build/build")
  reg("run.run", "Run", "Run", runEntry, icon = "run/run")
  reg("run.runContext", "Run Current File", "Run", proc() =
    if active != nil: runFile(active.path), icon = "run/run")
  reg("run.stop", "Stop", "Run", proc() =
    if not previewEl.isNil:
      previewEl.dropChildren()
      setPreviewTitle("Stopped")
      consoleLog("Process stopped", "info"), icon = "run/stop")
  reg("run.chooseConfig", "Run…", "Run", chooseRunConfig)
  reg("preview.site", "Show the Built Site", "Build", proc() =
    showToolWindow("preview", false)
    setPreviewTitle("Site")
    tc("showSite", previewEl, proc(j: JsonNode) =
      if not j{"ok"}.getBool:
        setPreviewTitle(j{"error"}.getStr)))
  reg("analyze.inspectFile", "Inspect Code", "Code", proc() = inspectFile(active),
      icon = "toolwins/toolWindowInspection")
  reg("view.quickSwitchScheme", "Switch Theme (Dark / Light)", "View", proc() =
    settings.theme = if settings.theme == "dark": "light" else: "dark"
    applyAllSettings()
    persistLayout())
  reg("view.mainMenu", "", "hidden", openMainMenu)
  reg("help.keymap", "Keymap Reference", "Help", openSettings)
  reg("help.about", "About", "Help", proc() =
    balloon("Nim Bindweb WASM IDE 2.0 — written in Nim, compiled to WebAssembly", "info"))

# ----------------------------------------------------- external writes --

proc onExternal(j: JsonNode) =
  ## The agent API wrote a file or changed the folders.
  if j{"refresh"}.getBool:
    refreshProject()
    return
  let path = j{"path"}.getStr
  let d = docFor(path)
  if d != nil and j{"text"}.kind == JString:
    let text = j["text"].getStr
    if text != d.buf.text:
      d.buf.setText(text)
      d.buf.savedVersion = d.buf.version
      for c in d.carets.mitems:
        c.anchor = d.buf.clamp(c.anchor); c.head = d.buf.clamp(c.head)
      if d == active: changed()
  refreshProject()

# --------------------------------------------------------------- boot --

proc boot() =
  if not started:
    started = true
    NimMain()

proc startIde() =
  toolchain = window.getNode("IdeToolchain")
  let (ok, raw) = storageGet("nimide.settings")
  if ok: loadSettings(raw)
  let platform = navigator.getStr("platform")
  let (hasKeymap, _) = storageGet("nimide.settings")
  if not hasKeymap and (platform.startsWith("Mac") or platform.startsWith("iP")): settings.keymap = "macos"
  isMac = settings.keymap == "macos"
  macGlyphs = isMac
  useKeymap(isMac)
  documentElement.setAttribute("data-theme", settings.theme)
  let root = document.getNode("body")
  popups.overlay = div0("overlay")
  popups.balloons = div0("balloons")
  try:
    let pj = parseJson(toolchain.invoke("projectInfo").toStr)
    projectKind = pj{"kind"}.getStr("browser")
    projectKey = pj{"key"}.getStr("browser")
    projectLabel = pj{"label"}.getStr("Browser project")
    projectPath = pj{"path"}.getStr("")
    let notice = pj{"notice"}.getStr
    if notice.len > 0: discard setTimeout(800, proc() = balloon(notice, "warning", 9000))
  except CatchableError: discard
  registerToolWindows()
  buildWorkbench(root)
  initDiagram(diagramHost)
  setProblemsHook = setProblems
  root.appendChild(popups.overlay)
  root.appendChild(popups.balloons)
  navigation.init()
  navigation.applySettings = applyAllSettings
  runAction = proc(id: string): bool = runById(id)
  repaintEditor = proc() = editor.requestPaint()
  refreshProject = refreshProjectImpl
  refreshProblems = renderProblems
  onLibLoaded = proc() = editor.requestPaint()
  let oldStatus = refreshStatus
  refreshStatus = proc() =
    oldStatus()
    renderStructure()
    renderEntities()
  registerAll()
  initTemplates()
  editor.runFromGutter = proc(path: string) = runFile(path)
  popups.restoreFocus = proc() = focusEditor()
  setStatusMessage("Loading the project…", "busy")
  loadProject(proc() =
    restoreLayout()
    let (hasEntryAfter, entryAfter) = storageGet("nimide.entryAfterLoad")
    if hasEntryAfter and entryAfter.len > 0:
      discard storageSet("nimide.entryAfterLoad", "")
      if files.hasKey(entryAfter):
        buildEntry = entryAfter
        if not runConfigText.isNil: runConfigText.text = buildEntry
        storeLayout()
    let (hasAfter, afterPath) = storageGet("nimide.openAfterLoad")
    if hasAfter and afterPath.len > 0:
      discard storageSet("nimide.openAfterLoad", "")
      openFile(afterPath, focus = true)
    renderTree()
    renderTodo()
    if active != nil: preloadFor(active.path)
    listLibraries(proc() =
      loadLib("/nim/lib/system.nim")
      if active != nil: preloadFor(active.path))
    tc("onStatus", proc(j: JsonNode) =
      setStatusMessage(j{"text"}.getStr, j{"kind"}.getStr, j{"progress"}.getFloat(-1)))
    tc("onLog", proc(j: JsonNode) =
      let kind = j{"kind"}.getStr
      if kind notin ["step"] or true: consoleLog(j{"msg"}.getStr, kind))
    tc("onExternalWrite", onExternal)
    toolchain.call("onSave", callback(proc(e: Event) =
      let ev = e.eventObject
      saveAll(proc() = ev.call("done"))))
    tc("start", proc(j: JsonNode) =
      compilerReady = j{"ok"}.getBool
      compilerReadyFlag = compilerReady
      if compilerReady: setStatusMessage("Ready", "ok")
      else: balloon("The compiler could not be loaded. Check the connection and reload.", "error", 10000)))
  document.getNode("body").addClass("ready")

proc qw_main() {.wexport.} =
  boot()
  startIde()
  flush()
