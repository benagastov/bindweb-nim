## The tool windows: Project (with External Libraries and the built Site),
## Structure, Bookmarks, Run, Problems, Find, TODO and Preview.

import std/[strutils, json, tables, sets, algorithm]
import dom, state, layout, actions, popups, project, symbols, insight, lexer, editor, edit, textbuf,
       content_ui, media_ui

# ============================================================== Project ==

type
  RowKind = enum rkDir, rkFile, rkLibRoot, rkLibDir, rkLibFile, rkSiteRoot, rkSiteFile, rkProjectRoot, rkLibsRoot

  Row = object
    kind: RowKind
    key: string        ## path (project), lib path, site path
    name: string
    depth: int

var
  tree*: Node
  treeRows: seq[Row]
  treeNodes: seq[Node]
  treeSel = -1
  expanded = initHashSet[string]()
  siteFiles: seq[string]
  speed = ""
  speedBox: Node
  speedTimer: int32

proc childrenOf(dir: string): (seq[string], seq[string]) =
  ## Direct sub-folders and files of a project folder ("" is the root).
  var dirs, fls: seq[string]
  var seenDirs = initHashSet[string]()
  let prefix = if dir.len == 0: "" else: dir & "/"
  for p, e in files:
    if not p.startsWith(prefix) or p == dir: continue
    let rest = p[prefix.len .. ^1]
    let slash = rest.find('/')
    if slash >= 0:
      let d = prefix & rest[0 ..< slash]
      if d notin seenDirs: seenDirs.incl d; dirs.add d
    elif e.dir:
      if p notin seenDirs: seenDirs.incl p; dirs.add p
    else: fls.add p
  dirs.sort(proc(a, b: string): int = cmp(a.toLowerAscii, b.toLowerAscii))
  fls.sort(proc(a, b: string): int = cmp(a.toLowerAscii, b.toLowerAscii))
  (dirs, fls)

proc libChildren(dir: string): (seq[string], seq[string]) =
  var dirs, fls: seq[string]
  var seenDirs = initHashSet[string]()
  let prefix = dir & "/"
  for p in libFiles:
    if not p.startsWith(prefix): continue
    let rest = p[prefix.len .. ^1]
    let slash = rest.find('/')
    if slash >= 0:
      let d = prefix & rest[0 ..< slash]
      if d notin seenDirs: seenDirs.incl d; dirs.add d
    else: fls.add p
  (dirs, fls)

proc collectRows(): seq[Row] =
  result.add Row(kind: rkProjectRoot, key: "", name: "project", depth: 0)
  proc walk(dir: string, depth: int, rows: var seq[Row]) =
    let (dirs, fls) = childrenOf(dir)
    for d in dirs:
      rows.add Row(kind: rkDir, key: d, name: baseName(d), depth: depth)
      if ("p:" & d) in expanded: walk(d, depth + 1, rows)
    for f in fls:
      rows.add Row(kind: rkFile, key: f, name: baseName(f), depth: depth)
  if "p:" in expanded: walk("", 1, result)
  result.add Row(kind: rkSiteRoot, key: "", name: "Site (build output)", depth: 0)
  if "site" in expanded:
    for f in siteFiles: result.add Row(kind: rkSiteFile, key: f, name: f, depth: 1)
  result.add Row(kind: rkLibsRoot, key: "", name: "External Libraries", depth: 0)
  if "libs" in expanded:
    var roots = @[("/nim/lib", "Nim 2.0 standard library"), ("/bindweb", "bindweb")]
    var seenLibs = initHashSet[string]()
    for p in libFiles:
      if p.startsWith("/libs/"):
        let parts = p.split('/')
        if parts.len > 2 and parts[2] notin seenLibs:
          seenLibs.incl parts[2]
          roots.add ("/libs/" & parts[2], parts[2])
    proc walkLib(dir: string, depth: int, rows: var seq[Row]) =
      let (dirs, fls) = libChildren(dir)
      for d in dirs:
        rows.add Row(kind: rkLibDir, key: d, name: baseName(d), depth: depth)
        if ("l:" & d) in expanded: walkLib(d, depth + 1, rows)
      for f in fls: rows.add Row(kind: rkLibFile, key: f, name: baseName(f), depth: depth)
    for (dir, label) in roots:
      result.add Row(kind: rkLibRoot, key: dir, name: label, depth: 1)
      if ("l:" & dir) in expanded: walkLib(dir, 2, result)

proc expKey(r: Row): string =
  case r.kind
  of rkDir: "p:" & r.key
  of rkProjectRoot: "p:"
  of rkLibRoot, rkLibDir: "l:" & r.key
  of rkSiteRoot: "site"
  of rkLibsRoot: "libs"
  else: ""

proc isContainer(r: Row): bool = r.kind in {rkDir, rkProjectRoot, rkLibRoot, rkLibDir, rkSiteRoot, rkLibsRoot}

proc renderTree*()

proc selectRow(i: int, scroll = true) =
  if treeSel >= 0 and treeSel < treeNodes.len: treeNodes[treeSel].removeClass("sel")
  treeSel = clamp(i, -1, treeRows.high)
  if treeSel >= 0:
    treeNodes[treeSel].addClass("sel")
    if scroll: treeNodes[treeSel].call("scrollIntoView", jsJson("{\"block\":\"nearest\"}"))

proc refreshSite*() =
  tc("list", "site", proc(rows: JsonNode) =
    siteFiles.setLen(0)
    if rows.kind == JArray:
      for r in rows:
        if not r["dir"].getBool: siteFiles.add r["path"].getStr
    renderTree())

proc toggleRow(i: int) =
  if i < 0 or i >= treeRows.len: return
  let r = treeRows[i]
  let k = expKey(r)
  if k.len == 0: return
  if k in expanded: expanded.excl k
  else:
    expanded.incl k
    if r.kind == rkLibsRoot: listLibraries(proc() = renderTree())
    if r.kind == rkSiteRoot: refreshSite()
  renderTree()

proc activateRow(i: int) =
  if i < 0 or i >= treeRows.len: return
  let r = treeRows[i]
  case r.kind
  of rkFile, rkLibFile: openFile(r.key)
  of rkSiteFile:
    if r.key.endsWith(".html"):
      showToolWindow("preview", false)
      discard runById("preview.site")
    else: balloon(r.key & " is build output", "info", 2500)
  else: toggleRow(i)

proc rowIcon(r: Row): string =
  case r.kind
  of rkDir, rkLibDir: "nodes/folder"
  of rkProjectRoot: "nodes/module"
  of rkLibRoot: "nodes/library"
  of rkLibsRoot: "nodes/libraryFolder"
  of rkSiteRoot: "nodes/compiledClassesFolder"
  of rkFile, rkLibFile, rkSiteFile: fileIcon(r.key)

proc renderTree*() =
  if tree.isNil: return
  let selKey = if treeSel >= 0 and treeSel < treeRows.len: $treeRows[treeSel].kind & treeRows[treeSel].key else: ""
  treeRows = collectRows()
  tree.dropChildren()
  treeNodes.setLen(0)
  var newSel = -1
  for i, r in treeRows:
    closureScope:
      let row = div0("tree-row")
      row.style("padding-left", $(6 + r.depth * 18) & "px")
      let arrow = span("tree-arrow")
      if r.isContainer:
        arrow.appendChild(icon(if expKey(r) in expanded: "general/chevronDown" else: "general/chevronRight", "ic"))
      row.appendChild(arrow)
      row.appendChild(icon(rowIcon(r), "ic tree-icon"))
      let name = span("tree-name", r.name)
      if r.kind == rkFile and docFor(r.key) != nil and docFor(r.key).buf.modified: name.addClass("modified")
      row.appendChild(name)
      if r.kind == rkFile and r.key == buildEntry: row.appendChild(span("tree-badge", "build entry"))
      if r.kind == rkProjectRoot: row.appendChild(span("tree-hint", "IndexedDB"))
      if r.kind == rkLibRoot and r.key == "/nim/lib": row.appendChild(span("tree-hint", "read-only"))
      let idx = i
      arrow.on("mousedown", proc(e: Event) =
        e.preventDefault(); e.stopPropagation()
        selectRow(idx, false)
        toggleRow(idx))
      row.on("mousedown", proc(e: Event) =
        if e.button == 0:
          selectRow(idx, false)
          tree.focus(preventScroll = true))
      row.on("dblclick", proc(e: Event) = activateRow(idx))
      row.on("click", proc(e: Event) =
        # One click opens a file (preview-tab style), as in the new UI.
        if treeRows[idx].kind in {rkFile, rkLibFile}: openFile(treeRows[idx].key, focus = false))
      row.on("contextmenu", proc(e: Event) =
        e.preventDefault()
        selectRow(idx, false)
        discard runById("project.contextMenu"))
      tree.appendChild(row)
      treeNodes.add row
      if selKey.len > 0 and $r.kind & r.key == selKey: newSel = i
  treeSel = -1
  if newSel >= 0: selectRow(newSel, false)

proc selectedRow*(): (bool, string, bool) =
  ## (has selection, project path or "", is folder)
  if treeSel < 0 or treeSel >= treeRows.len: return (false, "", false)
  let r = treeRows[treeSel]
  case r.kind
  of rkFile: (true, r.key, false)
  of rkDir: (true, r.key, true)
  of rkProjectRoot: (true, "", true)
  else: (false, "", false)

proc selectedLibOrFile*(): string =
  if treeSel < 0 or treeSel >= treeRows.len: return ""
  treeRows[treeSel].key

proc selectInProject*(path: string) =
  ## Expands the folders above `path` and selects it.
  if isLib(path):
    expanded.incl "libs"
    var d = dirName(path)
    while d.len > 1:
      expanded.incl "l:" & d
      d = dirName(d)
  else:
    expanded.incl "p:"
    var d = dirName(path)
    while d.len > 0:
      expanded.incl "p:" & d
      d = dirName(d)
  renderTree()
  for i, r in treeRows:
    if r.key == path and r.kind in {rkFile, rkLibFile}:
      selectRow(i)
      break

proc speedSearch(c: string) =
  speed.add c
  speedBox.text = speed
  speedBox.hidden = false
  if speedTimer != 0: clearTimeout(speedTimer)
  speedTimer = setTimeout(1500, proc() =
    speed = ""
    speedBox.hidden = true)
  let q = speed.toLowerAscii
  for k in 0 ..< treeRows.len:
    let i = (max(0, treeSel) + k) mod treeRows.len
    if q in treeRows[i].name.toLowerAscii:
      selectRow(i)
      return

proc buildProject(tw: ToolWindow) =
  tw.headerButton("general/locate", "Select Opened File (" & prettyKey(shortcutOf("navigate.selectIn")) & ")",
    proc() = discard runById("navigate.selectIn"))
  tw.headerButton("general/add", "New File... (" & prettyKey(shortcutOf("file.new")) & ")",
    proc() = discard runById("file.new"))
  tw.headerButton("general/collapseAll", "Collapse All", proc() =
    expanded.clear()
    expanded.incl "p:"
    renderTree())
  tw.headerButton("general/moreVertical", "Options", proc() = discard runById("project.contextMenu"))
  tree = div0("project-tree")
  tree.setAttribute("tabindex", "0")
  speedBox = div0("speed-search")
  speedBox.hidden = true
  tw.content.kids(tree, speedBox)
  expanded.incl "p:"
  tree.on("keydown", proc(e: Event) =
    let k = keyName(e.key, e.code)
    if e.ctrlKey or e.metaKey or e.altKey: return
    case k
    of "Up": selectRow(max(0, treeSel - 1)); e.preventDefault()
    of "Down": selectRow(min(treeRows.high, treeSel + 1)); e.preventDefault()
    of "Right":
      if treeSel >= 0 and treeRows[treeSel].isContainer and expKey(treeRows[treeSel]) notin expanded: toggleRow(treeSel)
      elif treeSel >= 0: selectRow(min(treeRows.high, treeSel + 1))
      e.preventDefault()
    of "Left":
      if treeSel >= 0 and treeRows[treeSel].isContainer and expKey(treeRows[treeSel]) in expanded: toggleRow(treeSel)
      elif treeSel > 0:
        let dpt = treeRows[treeSel].depth
        var i = treeSel - 1
        while i > 0 and treeRows[i].depth >= dpt: dec i
        selectRow(i)
      e.preventDefault()
    of "Enter":
      if treeSel >= 0:
        activateRow(treeSel)
        if treeRows[treeSel].kind in {rkFile, rkLibFile}: focusEditor()
      e.preventDefault()
    of "Escape":
      if speed.len > 0:
        speed = ""; speedBox.hidden = true
        e.preventDefault(); e.stopPropagation()
    else:
      if e.key.len == 1 and e.key != " ":
        speedSearch(e.key)
        e.preventDefault())
  # Files dropped from the computer join the project.
  tree.on("dragover", proc(e: Event) =
    e.preventDefault()
    tree.addClass("drop"))
  tree.on("dragleave", proc(e: Event) = tree.removeClass("drop"))
  tree.on("drop", proc(e: Event) =
    e.preventDefault()
    tree.removeClass("drop")
    let (ok, path, isDir) = selectedRow()
    let base = if ok: (if isDir: path else: dirName(path)) else: ""
    tc("importFiles", e.dataTransfer.getNode("files"), base, proc(j: JsonNode) =
      if j.kind == JArray:
        balloon("Added " & $j.len & " file" & (if j.len == 1: "" else: "s") & " to the project", "ok")
        refreshProject()))
  renderTree()

# ============================================================ Structure ==

var structList: Node
var structDoc: Doc
var structVersion = -1

proc renderStructure*() =
  if structList.isNil: return
  let d = active
  if d == structDoc and d != nil and structVersion == d.buf.version: return
  structDoc = d
  structList.dropChildren()
  if d == nil:
    structList.appendChild(div0("tw-empty", "No file open"))
    return
  structVersion = d.buf.version
  d.ensureSyms()
  var count = 0
  for s in d.syms.syms:
    closureScope:
      if s.scopeTo != high(int): return
      if s.kind == skParam: return
      let nested = s.container.len > 0 and s.kind in {skField, skEnumMember}
      let row = div0("tree-row struct-row")
      row.style("padding-left", $(8 + (if nested: 20 else: 0)) & "px")
      row.appendChild(icon(symIcon(s.kind), "ic tree-icon"))
      row.appendChild(span("tree-name", s.name))
      if isRoutine(s.kind): row.appendChild(span("tree-hint", paramsPart(s.signature)))
      elif s.kind in {skField, skLet, skVar, skConst}:
        let colon = s.signature.find(':')
        if colon >= 0: row.appendChild(span("tree-hint", s.signature[colon .. ^1]))
      if s.exported: row.appendChild(span("tree-badge exported", "*"))
      let line = s.line
      let col = s.col
      let name = s.name
      row.onClick(proc() =
        pushBack()
        revealInEditor(line, col, name.len))
      structList.appendChild(row)
      inc count
  if count == 0: structList.appendChild(div0("tw-empty", "Nothing to show"))

proc buildStructure(tw: ToolWindow) =
  structList = div0("struct-list")
  structList.setAttribute("tabindex", "0")
  tw.content.appendChild(structList)
  structVersion = -1
  renderStructure()

# ============================================================= Entities ==
# Every proc, variable and constant — top level and inside routines — of the
# open file or the whole project, grouped, filterable, and each one can be
# bookmarked (an entity bookmark follows its declaration as code moves).

var entList, entFilter: Node
var entProject = false            ## scope: the whole project, else the open file
var entKey = ""                   ## what the list was built from, to skip needless redraws
var entQueued = false
var entCollapsed = initHashSet[string]()

proc renderBookmarks*()
proc renderEntities*()

type EntGroup = enum egProcs = "Procs", egVars = "Variables", egConsts = "Constants"

proc entGroupOf(k: SymKind): int =
  if isRoutine(k): ord(egProcs)
  elif k in {skLet, skVar}: ord(egVars)
  elif k in {skConst, skDefine}: ord(egConsts)
  else: -1

proc entityHint(s: Sym): string =
  if isRoutine(s.kind): return paramsPart(s.signature)
  let colon = s.signature.find(':')
  let eq = s.signature.find('=')
  if colon >= 0 and (eq < 0 or colon < eq): return s.signature[colon .. ^1].strip
  if eq >= 0:
    let v = s.signature[eq .. ^1].strip
    return if v.len > 40: v[0 ..< 40] & "…" else: v
  ""

proc toggleEntityBookmark(path: string; s: Sym) =
  let i = entityBookmark(path, s)
  if i >= 0: bookmarks.delete(i)
  else:
    bookmarks.add Location(path: path, line: s.line, col: s.col, entity: s.name, kind: kindLabel(s.kind), owner: s.container)
  entKey = ""
  renderEntities()
  renderBookmarks()
  repaintEditor()
  persistLayout()

proc renderEntitiesNow() =
  if entList.isNil: return
  let tw = toolWindow("entities")
  if tw == nil or not tw.built: return
  var paths: seq[string]
  if entProject:
    for p, e in files:
      if not e.dir and not e.binary and not e.secret and langFor(p) in {langNim, langC}: paths.add p
  elif active != nil: paths.add active.path
  # Rebuild only when a file, the filter or the bookmarks changed.
  var key = (if entProject: "P|" else: "F|") & entFilter.value & "|" & $bookmarks.len
  for p in paths:
    let d = docFor(p)
    key.add "|" & p & ":" & (if d != nil: $d.buf.version else: $files.getOrDefault(p).text.len)
  if key == entKey: return
  entKey = key
  let scroll = entList.getNum("scrollTop")
  entList.dropChildren()
  if paths.len == 0:
    entList.appendChild(div0("tw-empty", "No file open"))
    return
  let q = entFilter.value.strip.toLowerAscii
  var groups: array[3, seq[(string, Sym)]]
  for p in paths:
    let fs = symsOf(p)
    for sy in fs.syms:
      let g = entGroupOf(sy.kind)
      if g < 0 or sy.name.len == 0 or sy.name == "_": continue
      if q.len > 0 and q notin sy.name.toLowerAscii and q notin sy.container.toLowerAscii: continue
      groups[g].add (p, sy)
  var total = 0
  for g in EntGroup:
    closureScope:
      let gname = $g
      let items = groups[ord(g)]
      let head = div0("tree-row group ent-group")
      let open = gname notin entCollapsed
      head.appendChild(span("ent-chev" & (if open: " open" else: ""), "›"))
      head.appendChild(span("tree-name", gname))
      head.appendChild(span("tree-hint", $items.len))
      head.onClick(proc() =
        if gname in entCollapsed: entCollapsed.excl gname else: entCollapsed.incl gname
        entKey = ""
        renderEntitiesNow())
      entList.appendChild(head)
      if open:
        for (p, sy) in items:
          closureScope:
            let path = p
            let sym = sy
            let row = div0("tree-row ent-row")
            row.appendChild(icon(symIcon(sym.kind), "ic tree-icon"))
            row.appendChild(span("tree-name", sym.name))
            let hint = entityHint(sym)
            if hint.len > 0: row.appendChild(span("tree-hint", hint))
            var where = ""
            if sym.container.len > 0: where = "in " & sym.container
            if entProject: where.add (if where.len > 0: " · " else: "") & baseName(path) & ":" & $(sym.line + 1)
            else: where.add (if where.len > 0: " · " else: "") & $(sym.line + 1)
            row.appendChild(span("ent-where", where))
            let marked = entityBookmark(path, sym) >= 0
            let star = h("button", "tool-btn ent-mark" & (if marked: " on" else: ""))
            star.appendChild(icon(if marked: "bookmarks/bookmark" else: "bookmarks/bookmark", "ic"))
            star.setAttribute("title", if marked: "Remove Bookmark" else: "Bookmark " & kindLabel(sym.kind) & " " & sym.name)
            star.on("click", proc(e: Event) =
              e.stopPropagation()
              toggleEntityBookmark(path, sym))
            row.appendChild(star)
            row.setAttribute("title", kindLabel(sym.kind) & " " & sym.name & (if sym.container.len > 0: " in " & sym.container else: "") &
                                      " — " & path & ":" & $(sym.line + 1))
            row.onClick(proc() =
              pushBack()
              if active == nil or active.path != path: openFile(path, sym.line, sym.col)
              revealInEditor(sym.line, sym.col, sym.name.len))
            entList.appendChild(row)
      total += items.len
  if total == 0 and q.len > 0: entList.appendChild(div0("tw-empty", "Nothing matches '" & q & "'"))
  entList.setProp("scrollTop", scroll)

proc renderEntities*() =
  ## Called on every change; the list is rebuilt at most a few times a second.
  if entList.isNil or entQueued: return
  entQueued = true
  discard setTimeout(250, proc() =
    entQueued = false
    renderEntitiesNow())

proc buildEntities(tw: ToolWindow) =
  var scopeBtn: Node
  scopeBtn = tw.headerButton("nodes/folder", "Show the Whole Project (now: this file)", proc() =
    entProject = not entProject
    discard storageSet("nimide.entities.scope", if entProject: "project" else: "file")
    scopeBtn.toggleClass("on", entProject)
    scopeBtn.setAttribute("title", if entProject: "Show This File Only (now: whole project)" else: "Show the Whole Project (now: this file)")
    entKey = ""
    renderEntitiesNow())
  let (ok, v) = storageGet("nimide.entities.scope")
  entProject = ok and v == "project"
  scopeBtn.toggleClass("on", entProject)
  if entProject: scopeBtn.setAttribute("title", "Show This File Only (now: whole project)")
  let wrap = div0("ent-wrap")
  entFilter = h("input", "ent-filter")
  entFilter.setAttribute("placeholder", "Filter procs, variables, constants…")
  entFilter.setAttribute("spellcheck", "false")
  entFilter.on("input", proc(e: Event) = renderEntitiesNow())
  entFilter.on("keydown", proc(e: Event) =
    if e.key == "Escape" and entFilter.value.len > 0:
      e.preventDefault(); e.stopPropagation()
      entFilter.value = ""
      renderEntitiesNow())
  entList = div0("struct-list ent-list")
  entList.setAttribute("tabindex", "0")
  wrap.kids(entFilter, entList)
  tw.content.appendChild(wrap)
  entKey = ""
  renderEntitiesNow()

# ============================================================ Bookmarks ==

var bookmarkList: Node

proc renderBookmarks*() =
  if bookmarkList.isNil: return
  bookmarkList.dropChildren()
  if bookmarks.len == 0:
    var keys: seq[string]
    for k in keymap.getOrDefault("navigate.toggleBookmark"): keys.add prettyKey(k)
    bookmarkList.appendChild(div0("tw-empty", "No bookmarks yet. Put the caret on a line and press " &
      keys.join(" or ") & ", choose Toggle Bookmark in the editor's right-click menu, or click + above. " &
      "On a line that declares a proc, variable or constant the bookmark follows it as the code grows; " &
      "the Entities window bookmarks any of them in one click."))
    return
  resolveBookmarks()
  for i, b in bookmarks:
    closureScope:
      let row = div0("tree-row" & (if b.entity.len > 0: " ent-bookmark" else: "") & (if b.missing: " missing" else: ""))
      if b.entity.len > 0:
        # An entity: its kind's icon, its name, where it is now.
        var k = skVar
        for sk in SymKind:
          if kindLabel(sk) == b.kind: k = sk; break
        row.appendChild(icon(symIcon(k), "ic tree-icon"))
        row.appendChild(span("tree-name", b.entity))
        row.appendChild(span("tree-hint", b.kind & (if b.owner.len > 0: " in " & b.owner else: "") & " · " &
          baseName(b.path) & (if b.missing: " (not found)" else: ":" & $(b.line + 1))))
      else:
        row.appendChild(icon("bookmarks/bookmark", "ic tree-icon"))
        row.appendChild(span("tree-name", baseName(b.path) & ":" & $(b.line + 1)))
        let text = textOf(b.path).split('\n')
        if b.line < text.len: row.appendChild(span("tree-hint", text[b.line].strip))
      let path = b.path
      let line = b.line
      let col = b.col
      let entity = b.entity
      let remove = h("button", "tool-btn row-remove")
      remove.appendChild(icon("general/close"))
      remove.setAttribute("title", "Remove Bookmark")
      row.appendChild(remove)
      remove.on("click", proc(e: Event) =
        e.stopPropagation()
        for k in countdown(bookmarks.high, 0):
          if bookmarks[k].path == path and bookmarks[k].line == line and bookmarks[k].entity == entity: bookmarks.delete(k)
        renderBookmarks()
        renderEntities()
        repaintEditor()
        persistLayout())
      row.onClick(proc() =
        pushBack()
        if entity.len > 0:
          openFile(path, line, col)
          revealInEditor(line, col, entity.len)
        else: openFile(path, line, 0))
      bookmarkList.appendChild(row)

proc buildBookmarks(tw: ToolWindow) =
  tw.headerButton("general/add", "Toggle Bookmark at the Caret (" & prettyKey(shortcutOf("navigate.toggleBookmark")) & ")",
    proc() = discard runById("navigate.toggleBookmark"))
  bookmarkList = div0("struct-list bookmark-list")
  tw.content.appendChild(bookmarkList)
  renderBookmarks()

# ================================================================== Run ==

var consoleEl*: Node
var consoleFollow = true

proc linkify(parent: Node, text: string) =
  ## Compiler locations (file.nim(12, 5)) become links to the code.
  var i = 0
  var last = 0
  while i < text.len:
    let at = text.find(".nim(", i)
    if at < 0: break
    var b = at
    while b > 0 and text[b - 1] notin {' ', '\t', '\'', '"', '('}: dec b
    let close = text.find(')', at)
    if close < 0: break
    let inside = text[at + 5 ..< close].split(',')
    if inside.len == 2 and inside[0].strip.len > 0 and inside[0].strip[0] in {'0'..'9'}:
      var path = text[b .. at + 3]
      if path.startsWith("/workspace/"): path = path[11 .. ^1]
      if b > last: parent.appendChild(createTextNode(text[last ..< b]))
      let a = h("a", "console-link", text[b .. close])
      var ln, cl = 0
      try:
        ln = parseInt(inside[0].strip) - 1
        cl = parseInt(inside[1].strip) - 1
      except ValueError: discard
      let target = if files.hasKey(path): path elif path.startsWith("/nim/lib") or path.startsWith("/bindweb"): path else: ""
      if target.len > 0:
        a.onClick(proc() =
          pushBack()
          openFile(target, ln, cl))
      parent.appendChild(a)
      last = close + 1
    i = close + 1
  if last < text.len: parent.appendChild(createTextNode(text[last .. ^1]))

proc consoleLog*(msg, kind: string) =
  if consoleEl.isNil: return
  let line = div0("console-line " & kind)
  linkify(line, msg)
  consoleEl.appendChild(line)
  # Keep the console bounded.
  let n = consoleEl.getNum("childElementCount")
  if n > 4000: consoleEl.getNode("firstElementChild").dropTree()
  if consoleFollow: consoleEl.setProp("scrollTop", 1e9)

proc consoleClear*() =
  if not consoleEl.isNil: consoleEl.dropChildren()

proc buildRun(tw: ToolWindow) =
  tw.headerButton("run/rerun", "Rerun (" & prettyKey(shortcutOf("run.run")) & ")", proc() = discard runById("run.run"))
  tw.headerButton("run/stop", "Stop (" & prettyKey(shortcutOf("run.stop")) & ")", proc() = discard runById("run.stop"))
  tw.headerButton("general/delete", "Clear All", proc() = consoleClear())
  consoleEl = div0("console")
  consoleEl.setAttribute("tabindex", "0")
  tw.content.appendChild(consoleEl)
  consoleEl.on("scroll", proc(e: Event) =
    let top = consoleEl.getNum("scrollTop")
    let height = consoleEl.getNum("scrollHeight")
    let client = consoleEl.getNum("clientHeight")
    consoleFollow = top + client >= height - 8)

# ============================================================= Problems ==

var problemsEl: Node
var problemsTab = 0      ## 0 current file, 1 project errors
var problemsTabs: seq[Node]

proc sevIcon(s: Severity): string =
  case s
  of sevError: "status/error"
  of sevWarning: "status/warning"
  of sevHint: "status/info"

proc renderProblems*() =
  if problemsEl.isNil: return
  problemsEl.dropChildren()
  for i, t in problemsTabs: t.toggleClass("active", i == problemsTab)
  var list: seq[Problem]
  if problemsTab == 0:
    if active != nil: list = active.problems
  else: list = problems
  if list.len == 0:
    problemsEl.appendChild(div0("tw-empty", if problemsTab == 0:
      "No problems in this file. The compiler checks it when you save (" & prettyKey(shortcutOf("file.save")) &
        "), run or build, or with Inspect Code (" & prettyKey(shortcutOf("analyze.inspectFile")) & ")."
      else: "No errors found by the last build."))
    return
  var byFile = initOrderedTable[string, seq[Problem]]()
  for p in list: byFile.mgetOrPut(p.path, @[]).add p
  for path, ps in byFile:
    closureScope:
      let head = div0("tree-row group")
      head.appendChild(icon(fileIcon(path), "ic tree-icon"))
      head.appendChild(span("tree-name", baseName(path)))
      head.appendChild(span("tree-hint", dirName(displayPath(path)) & "  " & $ps.len & " problem" & (if ps.len == 1: "" else: "s")))
      problemsEl.appendChild(head)
      for p in ps:
        closureScope:
          let row = div0("tree-row problem")
          row.style("padding-left", "28px")
          row.appendChild(icon(sevIcon(p.severity), "ic tree-icon"))
          row.appendChild(span("tree-name", p.message))
          row.appendChild(span("tree-hint", ":" & $(p.line + 1)))
          let pp = p
          row.onClick(proc() =
            pushBack()
            openFile(pp.path, pp.line, pp.col))
          problemsEl.appendChild(row)

proc buildProblems(tw: ToolWindow) =
  let tabs = div0("tw-tabs")
  for i, label in ["File", "Project Errors"]:
    closureScope:
      let t = h("button", "tw-tab", label)
      let idx = i
      t.onClick(proc() =
        problemsTab = idx
        renderProblems())
      tabs.appendChild(t)
      problemsTabs.add t
  tw.header.insertBefore(tabs, tw.actions)
  tw.headerButton("toolwindows/toolWindowInspection", "Inspect Code (" & prettyKey(shortcutOf("analyze.inspectFile")) & ")",
    proc() = discard runById("analyze.inspectFile"))
  problemsEl = div0("struct-list")
  problemsEl.setAttribute("tabindex", "0")
  tw.content.appendChild(problemsEl)
  renderProblems()

# ================================================================= Find ==

var findEl, findTitle: Node

proc showUsages*(title: string, usages: seq[Usage]) =
  showToolWindow("find", false)
  findTitle.text = title & "  " & $usages.len & " result" & (if usages.len == 1: "" else: "s")
  findEl.dropChildren()
  var byFile = initOrderedTable[string, seq[Usage]]()
  for u in usages: byFile.mgetOrPut(u.path, @[]).add u
  for path, us in byFile:
    closureScope:
      let head = div0("tree-row group")
      head.appendChild(icon(fileIcon(path), "ic tree-icon"))
      head.appendChild(span("tree-name", baseName(path)))
      head.appendChild(span("tree-hint", dirName(displayPath(path)) & "  " & $us.len))
      findEl.appendChild(head)
      for u in us:
        closureScope:
          let row = div0("tree-row usage" & (if u.write: " write" else: ""))
          row.style("padding-left", "28px")
          row.appendChild(span("usage-line", $(u.line + 1)))
          var hits: seq[int]
          let ind = leadingSpace(u.text)
          let shown = u.text.strip
          for k in u.col ..< u.col + u.len: hits.add k - ind
          let t = highlighted(shown, hits)
          t.className = "tree-name code"
          row.appendChild(t)
          let uu = u
          row.onClick(proc() =
            pushBack()
            openFile(uu.path, uu.line, uu.col))
          findEl.appendChild(row)
  if usages.len == 0: findEl.appendChild(div0("tw-empty", "No usages found"))

proc showHits*(title: string, hits: seq[TextHit]) =
  var us: seq[Usage]
  for t in hits: us.add Usage(path: t.path, line: t.line, col: t.col, len: t.len, text: t.text)
  showUsages(title, us)

proc buildFind(tw: ToolWindow) =
  findTitle = div0("find-title")
  findEl = div0("struct-list")
  findEl.setAttribute("tabindex", "0")
  tw.content.kids(findTitle, findEl)

# ================================================================= TODO ==

var todoEl: Node

proc renderTodo*() =
  if todoEl.isNil: return
  todoEl.dropChildren()
  let items = todoItems()
  if items.len == 0:
    todoEl.appendChild(div0("tw-empty", "No TODO or FIXME comments in the project"))
    return
  for t in items:
    closureScope:
      let row = div0("tree-row")
      row.appendChild(icon("toolwindows/todo", "ic tree-icon"))
      row.appendChild(span("tree-name", t.text))
      row.appendChild(span("tree-hint", baseName(t.path) & ":" & $(t.line + 1)))
      let tt = t
      row.onClick(proc() =
        pushBack()
        openFile(tt.path, tt.line, tt.col))
      todoEl.appendChild(row)

proc buildTodo(tw: ToolWindow) =
  tw.headerButton("general/refresh", "Refresh", proc() = renderTodo())
  todoEl = div0("struct-list")
  tw.content.appendChild(todoEl)
  renderTodo()

# ============================================================== Preview ==

var previewEl*: Node
var previewTitle: Node

proc setPreviewTitle*(text: string) =
  if not previewTitle.isNil: previewTitle.text = text

proc buildPreview(tw: ToolWindow) =
  tw.headerButton("run/rerun", "Run Again", proc() = discard runById("run.run"))
  tw.headerButton("nodes/compiledClassesFolder", "Show the Built Site", proc() = discard runById("preview.site"))
  tw.headerButton("general/delete", "Clear", proc() = discard runById("run.stop"))
  previewTitle = div0("find-title", "Run a file (" & prettyKey(shortcutOf("run.run")) & ") to see it here")
  previewEl = div0("preview-host")
  tw.content.kids(previewTitle, previewEl)

# ============================================================ register --

proc registerToolWindows*() =
  discard registerToolWindow("project", "Project", "toolwindows/project", "toolwindow.project", sideLeft,
    buildProject, proc() = renderTree())
  discard registerToolWindow("structure", "Structure", "toolwindows/structure", "toolwindow.structure", sideLeft,
    buildStructure, proc() =
      structVersion = -1
      renderStructure())
  discard registerToolWindow("entities", "Entities", "toolwindows/hierarchy", "toolwindow.entities", sideLeft,
    buildEntities, proc() =
      entKey = ""
      renderEntitiesNow())
  discard registerToolWindow("bookmarks", "Bookmarks", "toolwindows/bookmarks", "toolwindow.bookmarks", sideLeft,
    buildBookmarks, proc() = renderBookmarks())
  discard registerToolWindow("pages", "Pages & Posts", "toolwindows/pages", "toolwindow.pages", sideLeft,
    buildPagesPosts, proc() = renderPagesPosts(force = true))
  discard registerToolWindow("media", "Media Library", "toolwindows/media", "toolwindow.media", sideLeft,
    buildMediaLibrary, proc() = renderMediaLibrary(force = true))
  discard registerToolWindow("run", "Run", "toolwindows/run", "toolwindow.run", sideBottom, buildRun)
  discard registerToolWindow("problems", "Problems", "toolwindows/problems", "toolwindow.problems", sideBottom,
    buildProblems, proc() = renderProblems())
  discard registerToolWindow("find", "Find", "toolwindows/find", "toolwindow.find", sideBottom, buildFind)
  discard registerToolWindow("todo", "TODO", "toolwindows/todo", "toolwindow.todo", sideBottom,
    buildTodo, proc() = renderTodo())
  discard registerToolWindow("preview", "Preview", "toolwindows/toolWindowDataView", "toolwindow.preview", sideRight,
    buildPreview)
  # Preview and Run must exist before anything runs.
  for id in ["run", "preview"]:
    closureScope:
      let tw = toolWindow(id)
      if not tw.built:
        tw.built = true
        tw.root = div0("tw")
        tw.header = div0("tw-header")
        tw.actions = div0("tw-actions")
        let hide = h("button", "tool-btn tw-hide")
        hide.appendChild(icon("general/hide"))
        hide.setAttribute("title", "Hide (Shift+Escape)")
        let tid = id
        hide.onClick(proc() = hideToolWindow(tid))
        tw.header.kids(div0("tw-title", tw.title), tw.actions, hide)
        tw.content = div0("tw-content")
        tw.root.kids(tw.header, tw.content)
        tw.build(tw)
