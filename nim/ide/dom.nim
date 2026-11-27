## Small helpers over qweb for building the workbench: elements with
## classes, icons from the sprite, listeners, and calls into the toolchain
## (window.IdeToolchain) that answer through a callback with JSON.

import std/[json, strutils]
import ../web/qweb
import ../host

export qweb, host

proc h*(tag: string, cls = "", text = ""): Node =
  result = createElement(tag)
  if cls.len > 0: result.className = cls
  if text.len > 0: result.text = text

proc div0*(cls = "", text = ""): Node = h("div", cls, text)
proc span*(cls = "", text = ""): Node = h("span", cls, text)

proc kids*(parent: Node, children: varargs[Node]): Node {.discardable.} =
  for c in children: parent.appendChild(c)
  parent

proc attr*(n: Node, name, value: string): Node {.discardable.} =
  n.setAttribute(name, value)
  n

const SvgNs = "http://www.w3.org/2000/svg"

proc icon*(name: string, cls = "ic"): Node =
  ## An icon from icons.svg: light and dark variants share an id, the theme
  ## picks the symbol through CSS (`#name` and `#name_dark`).
  result = createElementNS(SvgNs, "svg")
  result.setAttribute("class", cls)
  result.setAttribute("aria-hidden", "true")
  let light = createElementNS(SvgNs, "use")
  light.setAttribute("href", "#" & name)
  light.setAttribute("class", "i-light")
  let dark = createElementNS(SvgNs, "use")
  dark.setAttribute("href", "#" & name & "_dark")
  dark.setAttribute("class", "i-dark")
  result.appendChild(light)
  result.appendChild(dark)

proc setIcon*(svg: Node, name: string) =
  svg.dropChildren()
  let light = createElementNS(SvgNs, "use")
  light.setAttribute("href", "#" & name)
  light.setAttribute("class", "i-light")
  let dark = createElementNS(SvgNs, "use")
  dark.setAttribute("href", "#" & name & "_dark")
  dark.setAttribute("class", "i-dark")
  svg.appendChild(light)
  svg.appendChild(dark)

proc onClick*(n: Node, cb: proc()) =
  n.on("click", proc(e: Event) = cb())

proc esc*(s: string): string =
  s.multiReplace(("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;"))

proc highlighted*(text: string, hits: seq[int]): Node =
  ## A span with the matched letters of a search in bold.
  result = span()
  var i = 0
  var run = ""
  var runHit = false
  proc flushRun(parent: Node, run: var string, hit: bool) =
    if run.len == 0: return
    if hit: parent.appendChild(span("hit", run)) else: parent.appendChild(createTextNode(run))
    run = ""
  while i < text.len:
    let hit = i in hits
    if hit != runHit:
      flushRun(result, run, runHit)
      runHit = hit
    run.add text[i]
    inc i
  flushRun(result, run, runHit)

# ------------------------------------------------------------ toolchain --

var toolchain*: Node   ## window.IdeToolchain, set at boot

proc jsonCb*(cb: proc(j: JsonNode)): Node =
  ## A JS callback for a toolchain call: it passes {data: JSON}.
  callback(proc(e: Event) =
    let d = e.data
    var j: JsonNode
    try: j = if d.len > 0: parseJson(d) else: newJNull()
    except CatchableError: j = newJNull()
    cb(j))

proc tcCall(meth: string, args: seq[JsArg], cb: proc(j: JsonNode)) =
  ## Calls window.IdeToolchain[meth](...args, callback).
  var all = args
  if cb != nil: all.add toArg(jsonCb(cb))
  toolchain.call(meth, all)

proc tc*(meth: string, cb: proc(j: JsonNode)) = tcCall(meth, @[], cb)
proc tc*(meth: string, a: JsArg, cb: proc(j: JsonNode) = nil) = tcCall(meth, @[a], cb)
proc tc*(meth: string, a, b: JsArg, cb: proc(j: JsonNode) = nil) = tcCall(meth, @[a, b], cb)
proc tc*(meth: string, a, b, c: JsArg, cb: proc(j: JsonNode) = nil) = tcCall(meth, @[a, b, c], cb)
proc tc*(meth: string, a, b, c, d: JsArg, cb: proc(j: JsonNode) = nil) = tcCall(meth, @[a, b, c, d], cb)

proc clamp*(x, lo, hi: float): float = max(lo, min(hi, x))
proc clamp*(x, lo, hi: int): int = max(lo, min(hi, x))

proc baseName*(path: string): string =
  let i = path.rfind('/')
  if i < 0: path else: path[i + 1 .. ^1]

proc dirName*(path: string): string =
  let i = path.rfind('/')
  if i < 0: "" else: path[0 ..< i]

proc fileIcon*(path: string): string =
  if path.startsWith("diagram://"): return "toolwindows/hierarchy"
  let p = path.toLowerAscii
  if p.endsWith(".nim") or p.endsWith(".nims") or p.endsWith(".nimble"): "nim"
  elif p.endsWith(".c"): "fileTypes/c"
  elif p.endsWith(".h"): "fileTypes/h"
  elif p.endsWith(".cpp") or p.endsWith(".cc") or p.endsWith(".hpp"): "fileTypes/cpp"
  elif p.endsWith(".js") or p.endsWith(".mjs"): "fileTypes/javaScript"
  elif p.endsWith(".ts"): "fileTypes/typeScript"
  elif p.endsWith(".html") or p.endsWith(".htm"): "fileTypes/html"
  elif p.endsWith(".css"): "fileTypes/css"
  elif p.endsWith(".json"): "fileTypes/json"
  elif p.endsWith(".md"): "fileTypes/markdown"
  elif p.endsWith(".toml") or p.endsWith(".cfg"): "fileTypes/config"
  elif p.endsWith(".yaml") or p.endsWith(".yml"): "fileTypes/yaml"
  elif p.endsWith(".wasm"): "fileTypes/binaryData"
  elif p.endsWith(".png") or p.endsWith(".jpg") or p.endsWith(".jpeg") or p.endsWith(".gif") or
      p.endsWith(".svg") or p.endsWith(".webp"): "fileTypes/image"
  elif p.endsWith(".zip") or p.endsWith(".tar"): "fileTypes/archive"
  elif p.endsWith(".sh"): "fileTypes/shell"
  elif p.endsWith(".txt") or p.endsWith(".log"): "fileTypes/text"
  else: "fileTypes/unknown"
