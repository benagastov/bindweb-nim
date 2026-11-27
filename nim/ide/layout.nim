## Tool windows, as in IntelliJ: each has a side (left, right, bottom), a
## stripe button, a header with its own actions, and content built once.

import dom

type
  Side* = enum sideLeft, sideRight, sideBottom

  ToolWindow* = ref object
    id*, title*, iconName*, actionId*: string
    side*: Side
    root*, header*, actions*, content*: Node
    button*: Node
    built*: bool
    build*: proc(tw: ToolWindow)
    onShow*: proc()

var
  toolWindows*: seq[ToolWindow]
  shown*: array[Side, ToolWindow]      ## what each side shows (nil: closed)
  lastTool*: ToolWindow

proc registerToolWindow*(id, title, iconName, actionId: string, side: Side,
                         build: proc(tw: ToolWindow), onShow: proc() = nil): ToolWindow =
  result = ToolWindow(id: id, title: title, iconName: iconName, actionId: actionId, side: side,
                      build: build, onShow: onShow)
  toolWindows.add result

proc toolWindow*(id: string): ToolWindow =
  for t in toolWindows:
    if t.id == id: return t

proc headerButton*(tw: ToolWindow, iconName, title: string, action: proc()): Node {.discardable.} =
  result = h("button", "tool-btn")
  result.appendChild(icon(iconName))
  result.setAttribute("title", title)
  result.onClick(action)
  tw.actions.appendChild(result)
