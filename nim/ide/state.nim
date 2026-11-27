## The IDE's shared state: the project's files, the open documents, the
## settings, and the hooks modules use to reach each other without
## importing each other (the workbench opens a file, the editor asks the
## workbench to show a tool window, and so on).

import std/[tables, json, strutils]
import textbuf, lexer, symbols

type
  Severity* = enum sevError, sevWarning, sevHint

  Problem* = object
    path*: string
    line*, col*: int        ## 0-based
    severity*: Severity
    message*: string

  Caret* = object
    anchor*, head*: Pos
    goal*: int              ## the screen cell kept when moving up and down (-1 none)

  Fold* = object
    start*, stop*: int      ## lines start+1 .. stop are hidden

  Doc* = ref object
    path*: string           ## project path, or "/nim/lib/..." for a library file
    readOnly*: bool
    lang*: Lang
    buf*: Buffer
    carets*: seq[Caret]
    scrollTop*, scrollLeft*: float
    folds*: seq[Fold]
    lexStates*: seq[LexState]   ## the state at the start of each line
    lexValid*: int              ## lexStates[0 ..< lexValid] are right
    syms*: FileSyms
    symsVersion*: int
    problems*: seq[Problem]
    pinned*: bool

  FileEntry* = object
    dir*: bool
    size*: int
    text*: string            ## loaded text (files under 1 MB)
    loaded*: bool
    binary*: bool
    secret*: bool            ## a server folder file that looks like a key or token: never opened
    syms*: FileSyms
    symsVersion*: int        ## -1 until scanned

  Settings* = object
    theme*: string           ## "dark" | "light"
    fontSize*: int
    lineHeight*: float
    keymap*: string          ## "windows" | "macos"
    optimize*: string        ## "" | "O1" | "O2" | "O3" | "Os" | "Oz"
    showWhitespace*: bool
    indentGuides*: bool
    autosave*: bool
    softWrap*: bool
    paramHints*: bool

  Location* = object
    path*: string
    line*, col*: int
    ## An entity bookmark follows a declaration (a proc, a var, a const…) by
    ## name instead of staying on a line number: `entity` is its name, `kind`
    ## its kindLabel ("proc", "let"…), `owner` the routine of a local.
    entity*, kind*, owner*: string
    missing*: bool           ## the entity was not found the last time it was looked up

var
  files* = initOrderedTable[string, FileEntry]()   ## the project folder
  libFiles*: seq[string]                           ## library paths: /nim/lib/..., /bindweb/...
  libTexts* = initTable[string, FileEntry]()       ## library files read so far
  docs*: seq[Doc]                                  ## open editor tabs in order
  active*: Doc                                     ## the editor in front
  recent*: seq[string]                             ## recently opened files, newest first
  problems*: seq[Problem]                          ## compiler problems of the last check / build
  settings* = Settings(theme: "dark", fontSize: 13, lineHeight: 1.5, keymap: "windows",
                       optimize: "", indentGuides: true, autosave: true,
                       paramHints: true)
  isMac*: bool
  backStack*, forwardStack*: seq[Location]
  bookmarks*: seq[Location]
  buildEntry* = "main.nim"
  ## The open project: the browser's IndexedDB project, or a folder on the
  ## local/remote IDE server (ideserve / Flask, see toolchain.js and server/fs_gateway.nim).
  projectKind* = "browser"   ## "browser" | "server"
  projectKey* = "browser"    ## "browser" or "server:<id>": layouts are kept per project
  projectLabel* = "Browser project"
  projectPath* = ""          ## the folder's path on disk

# Hooks, filled in by the modules that own them.
var
  openFile*: proc(path: string, line = -1, col = 0, focus = true)
  showToolWindow*: proc(id: string, focus = true)
  hideToolWindow*: proc(id: string)
  toggleToolWindow*: proc(id: string)
  notify*: proc(text: string, kind = "info")
  refreshProject*: proc()
  refreshTabs*: proc()
  refreshStatus*: proc()
  refreshProblems*: proc()
  repaintEditor*: proc()
  focusEditor*: proc()
  revealInEditor*: proc(line, col: int, select = 0)
  runAction*: proc(id: string): bool
  saveDoc*: proc(d: Doc, after: proc() = nil)
  persistLayout*: proc()
  setProblemsHook*: proc(list: seq[Problem], forPath = "")
  compilerReadyFlag*: bool
  showDiagramHook*: proc(path: string)
  hideDiagramHook*: proc()
  refreshDiagramHook*: proc()
  diagramThemeHook*: proc()
  diagramFocusSearchHook*: proc(): bool
  diagramStatusHook*: proc(): string
  diagramCompilerHook*: proc(raw, path: string, ms: int)
  resetDiagramHook*: proc()

proc isLib*(path: string): bool = path.startsWith("/")
proc isDiagramPath*(path: string): bool = path.startsWith("diagram://")

proc docFor*(path: string): Doc =
  for d in docs:
    if d.path == path: return d

proc primary*(d: Doc): Caret = d.carets[^1]

proc newDoc*(path, text: string, readOnly = false): Doc =
  result = Doc(path: path, readOnly: readOnly, lang: langFor(path), buf: newBuffer(text))
  result.carets = @[Caret(anchor: pos(0, 0), head: pos(0, 0), goal: -1)]
  result.buf.savedVersion = result.buf.version
  result.symsVersion = -1

proc ensureSyms*(d: Doc) =
  if d.symsVersion != d.buf.version:
    d.syms = scanSymbols(d.lang, d.buf.lines)
    d.symsVersion = d.buf.version

proc textOf*(path: string): string =
  ## The current text of a file: its open editor, else what was loaded.
  let d = docFor(path)
  if d != nil: return d.buf.text
  if isLib(path):
    if libTexts.hasKey(path): return libTexts[path].text
    return ""
  if files.hasKey(path): files[path].text else: ""

proc symsOf*(path: string): FileSyms =
  let d = docFor(path)
  if d != nil:
    d.ensureSyms()
    return d.syms
  if isLib(path):
    if libTexts.hasKey(path):
      if libTexts[path].symsVersion < 0:
        libTexts[path].syms = scanSymbols(langFor(path), libTexts[path].text.split('\n'))
        libTexts[path].symsVersion = 0
      return libTexts[path].syms
    return FileSyms(lang: langFor(path))
  if files.hasKey(path) and files[path].loaded and not files[path].binary:
    if files[path].symsVersion < 0:
      files[path].syms = scanSymbols(langFor(path), files[path].text.split('\n'))
      files[path].symsVersion = 0
    return files[path].syms
  FileSyms(lang: langFor(path))

proc entityMatches(s: Sym; b: Location): bool =
  s.name == b.entity and kindLabel(s.kind) == b.kind and s.container == b.owner

proc resolveBookmark*(b: var Location) =
  ## Moves an entity bookmark to where its declaration is now (the closest
  ## match to the old line when the name is declared more than once).
  if b.entity.len == 0: return
  let fs = symsOf(b.path)
  var best = -1
  var bestDist = high(int)
  for i, s in fs.syms:
    if entityMatches(s, b) and abs(s.line - b.line) < bestDist:
      best = i
      bestDist = abs(s.line - b.line)
  if best < 0:
    # Renamed owner or kind changed (let -> var): the same name in the same file.
    for i, s in fs.syms:
      if s.name == b.entity and s.kind != skParam and abs(s.line - b.line) < bestDist:
        best = i
        bestDist = abs(s.line - b.line)
  b.missing = best < 0
  if best >= 0:
    b.line = fs.syms[best].line
    b.col = fs.syms[best].col

proc resolveBookmarks*(path = "") =
  for b in bookmarks.mitems:
    if b.entity.len > 0 and (path.len == 0 or b.path == path): resolveBookmark(b)

proc entityBookmark*(path: string; s: Sym): int =
  ## The index of the bookmark on this entity, or -1.
  for i, b in bookmarks:
    if b.entity.len > 0 and b.path == path and b.entity == s.name and b.kind == kindLabel(s.kind) and
        b.owner == s.container:
      return i
  -1

proc touchRecent*(path: string) =
  let i = recent.find(path)
  if i >= 0: recent.delete(i)
  recent.insert(path, 0)
  if recent.len > 50: recent.setLen(50)

proc displayPath*(path: string): string =
  if path.startsWith("/nim/lib/"): "nim/lib/" & path[9 .. ^1]
  elif path.startsWith("/bindweb/"): "bindweb/" & path[9 .. ^1]
  elif path.startsWith("/libs/"): path[1 .. ^1]
  else: path

proc settingsJson*(): string =
  $(%*{"theme": settings.theme, "fontSize": settings.fontSize, "lineHeight": settings.lineHeight,
       "keymap": settings.keymap, "optimize": settings.optimize, "showWhitespace": settings.showWhitespace,
       "indentGuides": settings.indentGuides, "autosave": settings.autosave, "buildEntry": buildEntry,
       "softWrap": settings.softWrap, "paramHints": settings.paramHints})

proc loadSettings*(s: string) =
  try:
    let j = parseJson(s)
    settings.theme = j{"theme"}.getStr(settings.theme)
    settings.fontSize = j{"fontSize"}.getInt(settings.fontSize)
    settings.lineHeight = j{"lineHeight"}.getFloat(settings.lineHeight)
    settings.keymap = j{"keymap"}.getStr(settings.keymap)
    settings.optimize = j{"optimize"}.getStr(settings.optimize)
    settings.showWhitespace = j{"showWhitespace"}.getBool(settings.showWhitespace)
    settings.indentGuides = j{"indentGuides"}.getBool(settings.indentGuides)
    settings.autosave = j{"autosave"}.getBool(settings.autosave)
    buildEntry = j{"buildEntry"}.getStr(buildEntry)
    settings.softWrap = j{"softWrap"}.getBool(settings.softWrap)
    settings.paramHints = j{"paramHints"}.getBool(settings.paramHints)
  except CatchableError: discard
