## Popups: one list component behind completion, Search Everywhere, Recent
## Files, the Switcher, File Structure, context menus and choosers; plus
## small dialogs (a text field with OK / Cancel) and notifications.

import std/[strutils]
import dom, actions

type
  PopupItem* = object
    text*: string
    hits*: seq[int]
    icon*: string
    hint*: string            ## grey text after the name
    right*: string           ## right-aligned (a path, a shortcut, a type)
    header*: string          ## a group title shown above this item
    disabled*: bool
    data*: int
    key*: string

  ListPopup* = ref object
    root*, list*, field*, footer*: Node
    items*: seq[PopupItem]
    sel*: int
    rows: seq[Node]
    onPick*: proc(item: PopupItem, how: string)   ## how: "enter", "click", "tab"
    onQuery*: proc(q: string)
    onClose*: proc()
    onSelect*: proc(item: PopupItem)
    open*: bool
    keepFocus*: bool         ## the editor keeps focus (completion)
    listeners: seq[int32]

var current*: ListPopup     ## the popup that takes the keyboard
var overlay*: Node          ## where popups live (set by the workbench)
var restoreFocus*: proc()   ## where the keyboard goes when a popup closes (the editor)

proc close*(p: ListPopup) =
  if p == nil or not p.open: return
  p.open = false
  for l in p.listeners: off(l)
  p.listeners.setLen(0)
  p.root.dropTree()
  if current == p: current = nil
  if p.onClose != nil: p.onClose()
  # The keyboard goes back to the editor unless something else took it.
  if not p.keepFocus and restoreFocus != nil:
    let a = activeElement()
    if a.isNil or a.matches("body") or p.root.contains(a): restoreFocus()

proc closeCurrent*() =
  if current != nil: current.close()

proc renderRows(p: ListPopup) =
  p.list.dropChildren()
  p.rows.setLen(0)
  for i, it in p.items:
    closureScope:
      if it.header.len > 0:
        p.list.appendChild(div0("pl-header", it.header))
      let row = div0("pl-row" & (if i == p.sel: " sel" else: "") & (if it.disabled: " disabled" else: ""))
      if it.icon.len > 0: row.appendChild(icon(it.icon, "ic pl-icon"))
      let name = highlighted(it.text, it.hits)
      name.className = "pl-text"
      row.appendChild(name)
      if it.hint.len > 0: row.appendChild(span("pl-hint", it.hint))
      if it.right.len > 0: row.appendChild(span("pl-right", it.right))
      let idx = i
      let pp = p
      row.on("mousemove", proc(e: Event) =
        if pp.sel != idx:
          if pp.sel >= 0 and pp.sel < pp.rows.len: pp.rows[pp.sel].removeClass("sel")
          pp.sel = idx
          pp.rows[idx].addClass("sel")
          if pp.onSelect != nil: pp.onSelect(pp.items[idx]))
      row.on("mousedown", proc(e: Event) = e.preventDefault())
      row.on("click", proc(e: Event) =
        if not pp.items[idx].disabled and pp.onPick != nil: pp.onPick(pp.items[idx], "click"))
      p.list.appendChild(row)
      p.rows.add row
  if p.items.len == 0:
    p.list.appendChild(div0("pl-empty", "Nothing found"))

proc setItems*(p: ListPopup, items: seq[PopupItem], keepSel = false) =
  p.items = items
  if not keepSel or p.sel >= items.len: p.sel = 0
  while p.sel < items.len and items[p.sel].disabled: inc p.sel
  if p.sel >= items.len: p.sel = (if items.len > 0: 0 else: -1)
  p.renderRows()
  if p.onSelect != nil and p.sel >= 0 and p.sel < items.len: p.onSelect(items[p.sel])

proc scrollSel(p: ListPopup) =
  if p.sel >= 0 and p.sel < p.rows.len:
    p.rows[p.sel].call("scrollIntoView", jsJson("{\"block\":\"nearest\"}"))

proc move*(p: ListPopup, delta: int) =
  if p.items.len == 0: return
  if p.sel >= 0 and p.sel < p.rows.len: p.rows[p.sel].removeClass("sel")
  var s = p.sel
  for _ in 0 ..< p.items.len:
    s = (s + delta + p.items.len) mod p.items.len
    if not p.items[s].disabled: break
  p.sel = s
  p.rows[s].addClass("sel")
  p.scrollSel()
  if p.onSelect != nil: p.onSelect(p.items[s])

proc pick*(p: ListPopup, how = "enter") =
  if p.sel >= 0 and p.sel < p.items.len and not p.items[p.sel].disabled and p.onPick != nil:
    p.onPick(p.items[p.sel], how)

proc handleKey*(p: ListPopup, key: string, e: Event): bool =
  ## Keys a popup takes while it is open. True when handled.
  case key
  of "Up": p.move(-1); true
  of "Down": p.move(1); true
  of "PageUp": p.move(-10); true
  of "PageDown": p.move(10); true
  of "Enter": p.pick("enter"); true
  of "Tab": p.pick("tab"); true
  of "Escape": p.close(); true
  else: false

proc newListPopup*(cls: string, withField = false, placeholder = "", title = ""): ListPopup =
  result = ListPopup(open: true, sel: 0)
  result.root = div0("popup " & cls)
  if title.len > 0: result.root.appendChild(div0("popup-title", title))
  if withField:
    let wrap = div0("pl-field")
    wrap.appendChild(icon("general/search", "ic pl-search"))
    result.field = h("input", "pl-input")
    result.field.setAttribute("spellcheck", "false")
    result.field.setAttribute("autocomplete", "off")
    if placeholder.len > 0: result.field.setAttribute("placeholder", placeholder)
    wrap.appendChild(result.field)
    result.root.appendChild(wrap)
    let p = result
    result.field.on("input", proc(e: Event) =
      if p.onQuery != nil: p.onQuery(p.field.value))
    result.field.on("keydown", proc(e: Event) =
      let k = keyName(e.key, e.code)
      if not (e.ctrlKey or e.altKey or e.metaKey) and p.handleKey(k, e):
        e.preventDefault(); e.stopPropagation())
  result.list = div0("pl-list")
  result.root.appendChild(result.list)
  result.footer = div0("pl-footer")
  result.root.appendChild(result.footer)
  result.footer.hidden = true
  overlay.appendChild(result.root)
  closeCurrent()
  current = result
  let p = result
  # A click or tap outside closes it.
  let outside = proc(e: Event) =
    if p.open and not p.root.contains(e.target): p.close()
  p.listeners.add document.on("pointerdown", outside, capture = true)

proc place*(p: ListPopup, x, y: float, below = true, anchorH = 0.0) =
  ## Puts the popup at viewport (x, y), kept on screen.
  let vw = window.getNum("innerWidth")
  let vh = window.getNum("innerHeight")
  let r = p.root.rect
  var left = x
  var top = if below: y else: y - r.height
  if left + r.width > vw - 8: left = vw - 8 - r.width
  left = max(8.0, left)
  if below and top + r.height > vh - 8 and y - anchorH - r.height > 8: top = y - anchorH - r.height
  top = max(8.0, min(top, max(8.0, vh - 8 - r.height)))
  p.root.style("left", $left & "px")
  p.root.style("top", $top & "px")

proc center*(p: ListPopup, topFrac = 0.15) =
  p.root.addClass("centered")
  let vh = window.getNum("innerHeight")
  p.root.style("top", $(vh * topFrac) & "px")

# ------------------------------------------------------------ dialogs --

type Dialog* = ref object
  root*, body*, field*: Node
  listeners*: seq[int32]

proc closeDialog*(d: Dialog) =
  for l in d.listeners: off(l)
  d.root.dropTree()
  if restoreFocus != nil: restoreFocus()

proc inputDialog*(title, label, initial: string, onOk: proc(value: string), selectUntil = -1,
                  okText = "OK", note = "") =
  ## A small modal with one text field: rename, new file, go to line.
  let d = Dialog()
  d.root = div0("modal-scrim")
  let box = div0("dialog small")
  box.appendChild(div0("dialog-title", title))
  d.body = div0("dialog-body")
  if label.len > 0: d.body.appendChild(h("label", "dialog-label", label))
  d.field = h("input", "field")
  d.field.setAttribute("spellcheck", "false")
  d.field.value = initial
  d.body.appendChild(d.field)
  if note.len > 0: d.body.appendChild(div0("dialog-note", note))
  box.appendChild(d.body)
  let buttons = div0("dialog-buttons")
  let cancel = h("button", "btn", "Cancel")
  let ok = h("button", "btn primary", okText)
  buttons.kids(cancel, ok)
  box.appendChild(buttons)
  d.root.appendChild(box)
  overlay.appendChild(d.root)
  let done = proc() =
    let v = d.field.value
    d.closeDialog()
    onOk(v)
  ok.onClick(done)
  cancel.onClick(proc() = d.closeDialog())
  d.field.on("keydown", proc(e: Event) =
    if e.key == "Enter": e.preventDefault(); done()
    elif e.key == "Escape": e.preventDefault(); e.stopPropagation(); d.closeDialog())
  d.root.on("mousedown", proc(e: Event) =
    if same(e.target, d.root): d.closeDialog())
  d.field.focus()
  if selectUntil >= 0: d.field.call("setSelectionRange", 0, selectUntil)
  else: d.field.call("select")

proc confirmDialog*(title, message, okText: string, onOk: proc(), danger = false) =
  let d = Dialog()
  d.root = div0("modal-scrim")
  let box = div0("dialog small")
  box.appendChild(div0("dialog-title", title))
  box.appendChild(div0("dialog-body", message))
  let buttons = div0("dialog-buttons")
  let cancel = h("button", "btn", "Cancel")
  let ok = h("button", "btn primary" & (if danger: " danger" else: ""), okText)
  buttons.kids(cancel, ok)
  box.appendChild(buttons)
  d.root.appendChild(box)
  overlay.appendChild(d.root)
  ok.onClick(proc() = d.closeDialog(); onOk())
  cancel.onClick(proc() = d.closeDialog())
  let keys = proc(e: Event) =
    if e.key == "Escape":
      e.preventDefault(); e.stopPropagation(); d.closeDialog()
    elif e.key == "Enter":
      e.preventDefault(); e.stopPropagation(); d.closeDialog(); onOk()
  d.listeners.add document.on("keydown", keys, capture = true)
  ok.focus()

# --------------------------------------------------------- balloons --

var balloons*: Node

proc balloon*(text: string, kind = "info", ms = 4500.0) =
  ## A notification in the bottom-right corner, as IntelliJ's balloons.
  if balloons.isNil: return
  let b = div0("balloon " & kind)
  b.appendChild(icon(case kind
    of "error": "status/error"
    of "warning": "status/warning"
    of "ok": "general/greenCheckmark"
    else: "status/info", "ic balloon-icon"))
  b.appendChild(div0("balloon-text", text))
  let close = h("button", "tool-btn balloon-close")
  close.appendChild(icon("general/close"))
  b.appendChild(close)
  balloons.appendChild(b)
  var gone = false
  let drop = proc() =
    if not gone:
      gone = true
      b.dropTree()
  close.onClick(drop)
  setTimeout(ms, drop)

proc tooltip*(text: string): string = text.replace("\n", " ")
