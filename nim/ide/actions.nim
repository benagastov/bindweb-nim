## Actions and the keymap. Every command the IDE has is an action with an
## id, a name for Find Action and the menus, and a handler; the keymap
## binds shortcuts to ids, IntelliJ IDEA's default keymaps for
## Windows/Linux and macOS (the same ids as OpenIDEA's keymaps).

import std/[tables, strutils, sequtils]
import dom

type
  Focus* = enum fEditor, fProject, fTool, fPopup, fOther

  Action* = object
    id*, text*, group*: string
    icon*: string
    focus*: set[Focus]            ## where the shortcut works (empty: everywhere)
    run*: proc()
    enabled*: proc(): bool

var
  registry* = initOrderedTable[string, Action]()
  focusNow*: proc(): Focus      ## set by the workbench

proc register*(id, text, group: string, run: proc(), focus: set[Focus] = {},
               icon = "", enabled: proc(): bool = nil) =
  registry[id] = Action(id: id, text: text, group: group, run: run, focus: focus, icon: icon, enabled: enabled)

proc isEnabled*(a: Action): bool = a.enabled == nil or a.enabled()

const
  WindowsKeys* = {
    "navigate.searchEverywhere": "Shift Shift",
    "navigate.gotoClass": "Ctrl+N",
    "navigate.gotoFile": "Ctrl+Shift+N",
    "navigate.gotoSymbol": "Ctrl+Alt+Shift+N",
    "navigate.findAction": "Ctrl+Shift+A",
    "navigate.switcher": "Ctrl+Tab",
    "navigate.recentFiles": "Ctrl+E",
    "navigate.back": "Ctrl+Alt+Left",
    "navigate.forward": "Ctrl+Alt+Right",
    "navigate.gotoLine": "Ctrl+G",
    "navigate.declaration": "Ctrl+B",
    "navigate.fileStructure": "Ctrl+F12",
    "navigate.nextError": "F2",
    "navigate.prevError": "Shift+F2",
    "navigate.toggleBookmark": "F11|Ctrl+F11",
    "navigate.showBookmarks": "Shift+F11",
    "navigate.nextMethod": "Alt+Down",
    "navigate.previousMethod": "Alt+Up",
    "navigate.selectIn": "Alt+F1",
    "navigate.lastEditLocation": "Ctrl+Shift+Backspace",
    "find.inFile": "Ctrl+F",
    "find.replaceInFile": "Ctrl+R",
    "find.next": "F3",
    "find.previous": "Shift+F3",
    "find.inPath": "Ctrl+Shift+F",
    "find.replaceInPath": "Ctrl+Shift+R",
    "find.usages": "Alt+F7",
    "find.highlightUsages": "Ctrl+Shift+F7",
    "code.completion": "Ctrl+Space",
    "code.parameterInfo": "Ctrl+P",
    "code.quickDocumentation": "Ctrl+Q",
    "code.showIntentions": "Alt+Enter",
    "code.reformat": "Ctrl+Alt+L",
    "code.commentLine": "Ctrl+/",
    "code.commentBlock": "Ctrl+Shift+/",
    "code.extendSelection": "Ctrl+W",
    "code.shrinkSelection": "Ctrl+Shift+W",
    "code.duplicateLine": "Ctrl+D",
    "code.deleteLine": "Ctrl+Y",
    "code.moveLineUp": "Alt+Shift+Up",
    "code.moveLineDown": "Alt+Shift+Down",
    "code.moveStatementUp": "Ctrl+Shift+Up",
    "code.moveStatementDown": "Ctrl+Shift+Down",
    "code.fold": "Ctrl+-",
    "code.unfold": "Ctrl+=",
    "code.foldAll": "Ctrl+Shift+-",
    "code.unfoldAll": "Ctrl+Shift+=",
    "code.addCaretNextOccurrence": "Alt+J",
    "code.selectAllOccurrences": "Ctrl+Alt+Shift+J",
    "code.unselectOccurrence": "Alt+Shift+J",
    "code.addCaretsToLineEnds": "Alt+Shift+G",
    "code.startNewLine": "Shift+Enter",
    "code.startNewLineBefore": "Ctrl+Alt+Enter",
    "code.splitLine": "Ctrl+Enter",
    "code.joinLines": "Ctrl+Shift+J",
    "code.toggleCase": "Ctrl+Shift+U",
    "code.autoIndentLines": "Ctrl+Alt+I",
    "code.showErrorDescription": "Ctrl+F1",
    "code.pasteFromHistory": "Ctrl+Shift+V",
    "code.cyclicExpandWord": "Alt+/",
    "code.surroundWith": "Ctrl+Alt+T",
    "code.insertLiveTemplate": "Ctrl+J",
    "editor.matchBrace": "Ctrl+Shift+M",
    "editor.scrollToCenter": "Ctrl+M",
    "editor.codeBlockStart": "Ctrl+[",
    "editor.codeBlockEnd": "Ctrl+]",
    "editor.cloneCaretAbove": "Ctrl+Alt+Shift+Up",
    "editor.cloneCaretBelow": "Ctrl+Alt+Shift+Down",
    "editor.undo": "Ctrl+Z",
    "editor.redo": "Ctrl+Shift+Z",
    "editor.selectAll": "Ctrl+A",
    "editor.increaseFontSize": "Alt+Shift+.",
    "editor.decreaseFontSize": "Alt+Shift+,",
    "editor.copyPath": "Ctrl+Shift+C",
    "refactor.rename": "Shift+F6",
    "file.save": "Ctrl+S",
    "file.settings": "Ctrl+Alt+S",
    "file.new": "Alt+Insert",
    "editor.closeTab": "Ctrl+F4",
    "editor.nextTab": "Alt+Right",
    "editor.prevTab": "Alt+Left",
    "editor.reopenClosedTab": "Ctrl+Shift+T",
    "project.delete": "Delete",
    "project.rename": "Shift+F6",
    "toolwindow.project": "Alt+1",
    "toolwindow.bookmarks": "Alt+2",
    "toolwindow.find": "Alt+3",
    "toolwindow.run": "Alt+4",
    "toolwindow.problems": "Alt+6",
    "toolwindow.structure": "Alt+7",
    "toolwindow.todo": "Alt+8",
    "toolwindow.preview": "Alt+9",
    "toolwindow.entities": "Alt+0",
    "toolwindow.pages": "Alt+Shift+P",
    "toolwindow.media": "Alt+Shift+M",
    "toolwindow.terminal": "Alt+F12",
    "toolwindow.hideAll": "Ctrl+Shift+F12",
    "toolwindow.jumpToLast": "F12",
    "toolwindow.hideActive": "Shift+Escape",
    "toolwindow.focusEditor": "Escape",
    "build.buildProject": "Ctrl+F9",
    "run.run": "Shift+F10",
    "run.runContext": "Ctrl+Shift+F10",
    "run.stop": "Ctrl+F2",
    "run.chooseConfig": "Alt+Shift+F10",
    "analyze.inspectFile": "Alt+Shift+I",
    "view.quickSwitchScheme": "Ctrl+`",
    "diagram.showRoutes": "Ctrl+Alt+Shift+U",
  }

  MacKeys* = {
    "navigate.searchEverywhere": "Shift Shift",
    "navigate.gotoClass": "Meta+O",
    "navigate.gotoFile": "Meta+Shift+O",
    "navigate.gotoSymbol": "Meta+Alt+O",
    "navigate.findAction": "Meta+Shift+A",
    "navigate.switcher": "Ctrl+Tab",
    "navigate.recentFiles": "Meta+E",
    "navigate.back": "Meta+[",
    "navigate.forward": "Meta+]",
    "navigate.gotoLine": "Meta+L",
    "navigate.declaration": "Meta+B",
    "navigate.fileStructure": "Meta+F12",
    "navigate.nextError": "F2",
    "navigate.prevError": "Shift+F2",
    "navigate.toggleBookmark": "F3|Alt+F3",
    "navigate.showBookmarks": "Meta+F3",
    "navigate.nextMethod": "Ctrl+Down",
    "navigate.previousMethod": "Ctrl+Up",
    "navigate.selectIn": "Alt+F1",
    "navigate.lastEditLocation": "Meta+Shift+Backspace",
    "find.inFile": "Meta+F",
    "find.replaceInFile": "Meta+R",
    "find.next": "Meta+G",
    "find.previous": "Meta+Shift+G",
    "find.inPath": "Meta+Shift+F",
    "find.replaceInPath": "Meta+Shift+R",
    "find.usages": "Alt+F7",
    "find.highlightUsages": "Meta+Shift+F7",
    "code.completion": "Ctrl+Space",
    "code.parameterInfo": "Meta+P",
    "code.quickDocumentation": "F1",
    "code.showIntentions": "Alt+Enter",
    "code.reformat": "Meta+Alt+L",
    "code.commentLine": "Meta+/",
    "code.commentBlock": "Meta+Alt+/",
    "code.extendSelection": "Alt+Up",
    "code.shrinkSelection": "Alt+Down",
    "code.duplicateLine": "Meta+D",
    "code.deleteLine": "Meta+Backspace",
    "code.moveLineUp": "Alt+Shift+Up",
    "code.moveLineDown": "Alt+Shift+Down",
    "code.moveStatementUp": "Meta+Shift+Up",
    "code.moveStatementDown": "Meta+Shift+Down",
    "code.fold": "Meta+-",
    "code.unfold": "Meta+=",
    "code.foldAll": "Meta+Shift+-",
    "code.unfoldAll": "Meta+Shift+=",
    "code.addCaretNextOccurrence": "Ctrl+G",
    "code.selectAllOccurrences": "Ctrl+Meta+G",
    "code.unselectOccurrence": "Ctrl+Shift+G",
    "code.addCaretsToLineEnds": "Alt+Shift+G",
    "code.startNewLine": "Shift+Enter",
    "code.startNewLineBefore": "Meta+Alt+Enter",
    "code.splitLine": "Meta+Enter",
    "code.joinLines": "Ctrl+Shift+J",
    "code.toggleCase": "Meta+Shift+U",
    "code.autoIndentLines": "Ctrl+Alt+I",
    "code.showErrorDescription": "Meta+F1",
    "code.pasteFromHistory": "Meta+Shift+V",
    "code.cyclicExpandWord": "Alt+/",
    "code.surroundWith": "Meta+Alt+T",
    "code.insertLiveTemplate": "Meta+J",
    "editor.matchBrace": "Ctrl+M",
    "editor.scrollToCenter": "Ctrl+L",
    "editor.codeBlockStart": "Meta+Alt+[",
    "editor.codeBlockEnd": "Meta+Alt+]",
    "editor.cloneCaretAbove": "Meta+Alt+Shift+Up",
    "editor.cloneCaretBelow": "Meta+Alt+Shift+Down",
    "editor.undo": "Meta+Z",
    "editor.redo": "Meta+Shift+Z",
    "editor.selectAll": "Meta+A",
    "editor.increaseFontSize": "Alt+Shift+.",
    "editor.decreaseFontSize": "Alt+Shift+,",
    "editor.copyPath": "Meta+Shift+C",
    "refactor.rename": "Shift+F6",
    "file.save": "Meta+S",
    "file.settings": "Meta+,",
    "file.new": "Meta+N",
    "editor.closeTab": "Meta+W",
    "editor.nextTab": "Ctrl+Right",
    "editor.prevTab": "Ctrl+Left",
    "editor.reopenClosedTab": "Meta+Shift+T",
    "project.delete": "Backspace",
    "project.rename": "Shift+F6",
    "toolwindow.project": "Meta+1",
    "toolwindow.bookmarks": "Meta+2",
    "toolwindow.find": "Meta+3",
    "toolwindow.run": "Meta+4",
    "toolwindow.problems": "Meta+6",
    "toolwindow.structure": "Meta+7",
    "toolwindow.todo": "Meta+8",
    "toolwindow.preview": "Meta+9",
    "toolwindow.entities": "Meta+0",
    "toolwindow.pages": "Meta+Shift+P",
    "toolwindow.media": "Meta+Shift+M",
    "toolwindow.terminal": "Alt+F12",
    "toolwindow.hideAll": "Meta+Shift+F12",
    "toolwindow.jumpToLast": "F12",
    "toolwindow.hideActive": "Shift+Escape",
    "toolwindow.focusEditor": "Escape",
    "build.buildProject": "Meta+F9",
    "run.run": "Ctrl+R",
    "run.runContext": "Ctrl+Shift+R",
    "run.stop": "Meta+F2",
    "run.chooseConfig": "Ctrl+Alt+R",
    "analyze.inspectFile": "Alt+Shift+I",
    "view.quickSwitchScheme": "Ctrl+`",
    "diagram.showRoutes": "Meta+Alt+Shift+U",
  }

var keymap* = initTable[string, seq[string]]()    ## action id -> shortcuts
var byKey = initTable[string, seq[string]]()       ## shortcut -> action ids

proc useKeymap*(mac: bool) =
  keymap.clear()
  byKey.clear()
  for (id, keys) in (if mac: MacKeys else: WindowsKeys):
    for k in keys.split('|'):
      keymap.mgetOrPut(id, @[]).add k
      byKey.mgetOrPut(k, @[]).add id

proc shortcutOf*(id: string): string =
  let ks = keymap.getOrDefault(id)
  if ks.len > 0: ks[0] else: ""

var macGlyphs* = false

proc prettyKey*(k: string): string =
  ## "Ctrl+Shift+N" as shown in menus: glyphs on a Mac (⇧⌘O).
  if k.len == 0: return ""
  if k == "Shift Shift": return (if macGlyphs: "⇧⇧" else: "Double Shift")
  if not macGlyphs: return k.replace("Meta", "Win")
  var mods = ""
  var key = ""
  for part in k.split('+'):
    case part
    of "Ctrl": mods.add "⌃"
    of "Alt": mods.add "⌥"
    of "Shift": mods.add "⇧"
    of "Meta": mods.add "⌘"
    of "": key.add "+"
    else: key = part
  key = case key
    of "Up": "↑"
    of "Down": "↓"
    of "Left": "←"
    of "Right": "→"
    of "Enter": "↩"
    of "Backspace": "⌫"
    of "Delete": "⌦"
    of "Escape": "⎋"
    of "Tab": "⇥"
    of "Space": "Space"
    else: key
  mods & key

proc keyName*(key, code: string): string =
  ## The key part of a shortcut, from KeyboardEvent.key/.code; shifted
  ## symbols name their key ("Ctrl+Shift+/", not "Ctrl+?").
  if code.startsWith("Key") and code.len == 4: return $code[3]
  if code.startsWith("Digit") and code.len == 6: return $code[5]
  case code
  of "Slash": return "/"
  of "Minus", "NumpadSubtract": return "-"
  of "Equal", "NumpadAdd": return "="
  of "BracketLeft": return "["
  of "BracketRight": return "]"
  of "Backslash": return "\\"
  of "Comma": return ","
  of "Period": return "."
  of "Semicolon": return ";"
  of "Quote": return "'"
  of "Backquote": return "`"
  of "Space": return "Space"
  else: discard
  case key
  of "ArrowUp": "Up"
  of "ArrowDown": "Down"
  of "ArrowLeft": "Left"
  of "ArrowRight": "Right"
  of " ": "Space"
  of "Esc": "Escape"
  of "Del": "Delete"
  else:
    if key.len == 1: key.toUpperAscii else: key

proc shortcutString*(key, code: string, ctrl, alt, shift, meta: bool): string =
  let k = keyName(key, code)
  if k in ["Control", "Alt", "Shift", "Meta", "OS", "AltGraph"]: return ""
  var parts: seq[string]
  if ctrl: parts.add "Ctrl"
  if alt: parts.add "Alt"
  if shift: parts.add "Shift"
  if meta: parts.add "Meta"
  parts.add k
  parts.join("+")

proc actionsFor*(shortcut: string): seq[string] = byKey.getOrDefault(shortcut)

proc dispatch*(shortcut: string): bool =
  ## Runs the action bound to `shortcut` that fits the focus. True when one ran.
  let f = if focusNow != nil: focusNow() else: fOther
  for id in byKey.getOrDefault(shortcut):
    if not registry.hasKey(id): continue
    let a = registry[id]
    if a.focus.len > 0 and f notin a.focus: continue
    if not a.isEnabled: continue
    a.run()
    return true
  false

proc runById*(id: string): bool =
  if not registry.hasKey(id): return false
  let a = registry[id]
  if not a.isEnabled: return false
  a.run()
  true

proc allActions*(): seq[Action] = toSeq(registry.values)
