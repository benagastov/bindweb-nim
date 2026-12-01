// Generated starter Nim/BindWeb examples.
const EXAMPLE_BUTTONS = `## Buttons -- JS event + Nim closure (WebApp).
## Button 1 is wired with raw JavaScript via inject_script.
## Button 2 is wired with a real Nim callback that captures a local,
## which is what the WebApp event system needs on the WASM backend.

import bindweb, bindwebtypes, bindwebevents
import apis/handles, apis/dom, apis/system

proc main() =
  let body = getBody()

  let container = createElement("div")
  setAttribute(container, "style", "padding:24px; max-width:640px; margin:0 auto; font-family:sans-serif;")
  appendChild(body, container)

  let title = createElement("h1")
  setAttribute(title, "style", "color:#e6edf3;")
  setInnerText(title, "Nim Bindweb DOM Demo")
  appendChild(container, title)

  let subtitle = createElement("p")
  setAttribute(subtitle, "style", "color:#9aa4af; margin-bottom:16px;")
  setInnerText(subtitle, "Button 1 runs JavaScript. Button 2 fires a Nim callback via WebApp.")
  appendChild(container, subtitle)

  # --- Button 1: pure JavaScript via inject_script + addEventListener ---

  let jsBtn = createElement("button")
  setAttribute(jsBtn, "id", "js-color-btn")
  setAttribute(jsBtn, "style", "padding:12px 24px; background:#2196F3; color:#fff; border:none; border-radius:6px; cursor:pointer; font-size:16px; margin-right:8px;")
  setInnerText(jsBtn, "JS: Change Color")
  appendChild(container, jsBtn)

  inject_script("""

    document.getElementById('js-color-btn').addEventListener('click', function(e) {

      e.currentTarget.style.background = '#' + Math.floor(Math.random() * 16777215).toString(16);

    });

  """)

  # --- Button 2: Nim callback via WebApp event system ---

  let nimBtn = createElement("button")
  setAttribute(nimBtn, "style", "padding:12px 24px; background:#4CAF50; color:#fff; border:none; border-radius:6px; cursor:pointer; font-size:16px;")
  setInnerText(nimBtn, "Nim: Click Me!")
  appendChild(container, nimBtn)

  addClickListener(nimBtn)

  let nimResult = createElement("div")
  setAttribute(nimResult, "style", "margin-top:14px; padding:12px; background:#0f2417; border:1px solid #2e7d32; border-radius:6px; color:#7ee787;")
  setInnerText(nimResult, "Status: click the green button - WebApp will dispatch to onClick.")
  appendChild(container, nimResult)

  setTitle("Nim Bindweb DOM Demo")
  flush()

  # --- High-level WebApp event system. clickCount + nimResult are LOCALS, so
  # this handler captures them -> it is a real closure (env != nil), which is the
  # calling convention the dispatcher (and the WASM backend) handle correctly. ---

  let app = newWebApp()
  var clickCount = 0
  app.onClick = proc(ev: ClickEvent) =
    clickCount += 1
    setInnerText(nimResult,
      "Nim handled click #" & $clickCount & " via WebApp.onClick  (handle " & $ev.handle.int32 & ")")
    log("Click event dispatched: Click")
    flush()
  app.run()

main()
`;

const EXAMPLE_ROTATE = `## Rotating canvas -- a 60 FPS animated Canvas 2D scene.
## Uses setMainLoop with a top-level update proc; the rotation state is a
## module-level var so the proc can mutate it on every frame.

import bindweb, bindwebtypes

import apis/handles, apis/dom, apis/canvas, apis/system

var
  ctx: CanvasContext2DHandle
  rotation = 0.0

proc update(timeMs: float64) =
  # Clear and draw rotating rectangle
  setFillStyle(ctx, 30, 30, 50)
  fillRect(ctx, 0, 0, 600, 400)

  # Save context
  save(ctx)

  # Translate to center and rotate
  translate(ctx, 300.0, 200.0)
  rotate(ctx, rotation)

  # Draw colored square
  setFillStyle(ctx, 100, 200, 255)
  fillRect(ctx, -50.0, -50.0, 100.0, 100.0)

  # Draw inner square
  setFillStyle(ctx, 255, 100, 150)
  fillRect(ctx, -25.0, -25.0, 50.0, 50.0)

  restore(ctx)

  # Draw title text
  setFont(ctx, "20px Arial")
  setFillStyle(ctx, 255, 255, 255)
  fillText(ctx, "Canvas Demo from Nim!", 180.0, 30.0)

  setFont(ctx, "14px Arial")
  setFillStyle(ctx, 200, 200, 200)
  fillText(ctx, "Rotating squares with Canvas 2D", 190.0, 55.0)

  # Update rotation
  rotation += 0.02

  flush()

proc main() =
  let body = getBody()

  # Create canvas
  let canvas = createCanvas("demo-canvas", 600.0, 400.0)
  appendChild(body, canvas)

  # Get 2D context
  ctx = getContext2d(canvas)

  # Start animation loop
  setMainLoop(update)

  flush()

main()
`;

const EXAMPLE_MOUSE = `## Mouse interaction -- draw a glowing dot that follows the mouse.
## All interaction state lives as LOCALS captured by the WebApp handlers, so
## each handler is a real closure with a uniform signature (the WASM backend
## needs this: a non-capturing handler gets a different function-table
## signature and dispatching a struct event through it throws
## "function signature mismatch").

import bindweb, bindwebtypes, bindwebevents

import apis/handles, apis/dom, apis/canvas, apis/system, apis/input

proc main() =
  var
    ctx: CanvasContext2DHandle
    mouseX = 300
    mouseY = 200
    isClicking = false

  let body = getBody()
  let canvas = createCanvas("mouse-canvas", 600.0, 400.0)
  appendChild(body, canvas)
  ctx = getContext2d(canvas)
  initMouse(canvas)

  # Nested so it captures the same locals the handlers mutate.
  proc drawFrame() =
    setFillStyle(ctx, 20, 20, 35)
    fillRect(ctx, 0, 0, 600, 400)

    setStrokeStyleStr(ctx, "#333")
    setLineWidth(ctx, 1.0)
    for i in 0..<10:
      let x = float64(i * 60)
      beginPath(ctx)
      moveTo(ctx, x, 0.0)
      lineTo(ctx, x, 400.0)
      stroke(ctx)
      let y = float64(i * 40)
      beginPath(ctx)
      moveTo(ctx, 0.0, y)
      lineTo(ctx, 600.0, y)
      stroke(ctx)

    beginPath(ctx)
    arc(ctx, float64(mouseX), float64(mouseY), 30.0, 0.0, 6.28318)
    if isClicking:
      setFillStyle(ctx, 255, 80, 80)
      setShadow(ctx, 20.0, 0.0, 0.0, "red")
    else:
      setFillStyle(ctx, 80, 255, 120)
      setShadow(ctx, 10.0, 5.0, 5.0, "rgba(0,0,0,0.5)")
    fill(ctx)

    setStrokeStyleStr(ctx, "rgba(255,255,255,0.3)")
    setLineWidth(ctx, 1.0)
    beginPath(ctx)
    moveTo(ctx, float64(mouseX) - 40.0, float64(mouseY))
    lineTo(ctx, float64(mouseX) + 40.0, float64(mouseY))
    stroke(ctx)
    beginPath(ctx)
    moveTo(ctx, float64(mouseX), float64(mouseY) - 40.0)
    lineTo(ctx, float64(mouseX), float64(mouseY) + 40.0)
    stroke(ctx)

    setFont(ctx, "16px monospace")
    setFillStyle(ctx, 255, 255, 255)
    fillText(ctx, "Mouse: (" & $mouseX & ", " & $mouseY & ")", 10.0, 25.0)
    if isClicking:
      fillText(ctx, "CLICKING!", 10.0, 50.0)
    flush()

  let app = newWebApp()
  app.onMouseMove = proc(ev: MouseMoveEvent) =
    mouseX = ev.x
    mouseY = ev.y
  app.onMouseDown = proc(ev: MouseDownEvent) =
    isClicking = true
  app.onMouseUp = proc(ev: MouseUpEvent) =
    isClicking = false

  setTitle("Nim Bindweb Mouse Input Demo")
  app.webloop:
    drawFrame()

main()
`;

const EXAMPLE_HASH = `## Hashing -- uses the nim-lang/checksums library added in the Libraries tab.
## Open the Libraries tab, add https://github.com/nim-lang/checksums,
## then press Run. (Until you do, this fails with "cannot open file: checksums/sha2".)

import checksums/sha2, checksums/md5

proc main() =
  let text = "Hello from Nim in the browser!"
  echo "input:   ", text
  echo "SHA-256: ", $Sha_256.secureHash(text)
  echo "SHA-512: ", $Sha_512.secureHash(text)
  echo "MD5:     ", getMD5(text)

main()
`;

const EXAMPLES = [
  { id: 'buttons', label: 'Buttons (JS + WebApp)', source: EXAMPLE_BUTTONS },
  { id: 'rotate', label: 'Rotating Canvas', source: EXAMPLE_ROTATE },
  { id: 'mouse', label: 'Mouse Interaction', source: EXAMPLE_MOUSE },
  {
    id: 'hash', label: 'Hashing (Libraries tab demo)', source: EXAMPLE_HASH,
    libId: 'checksums', libUrl: 'https://github.com/nim-lang/checksums',
  },
];
export { EXAMPLES };
