## Web Routes Diagram tab for the Nim BindWeb WASM IDE.
##
## Visualizes HTTP server routing (Nim asynchttpserver / Jester / Prologue and
## Python Flask blueprints), HTML pages, and BindWeb Nim WASM REST/XHR requests
## with obstacle-avoiding orthogonal edge routing (`arch_router.nim`).

import std/[tables, sets, strutils, math, algorithm]
import ../jsval, ../host, ../geometry, ../canvas, ../painter, ../graph
import dom, state, actions, textbuf, edit, popups, project, symbols, lexer, fuzzy, toolwins, arch_router, arch_web

proc now(): float = perfNow()

type
  NodeTarget = object
    kind: string        ## "webPage" | "webClient" | "webRoute" | "webServer"
    path: string
    name: string
    line*, col*: int

  DiagramPalette = object
    bg, grid, cardFill, cardStroke, headerFill, headerText, bodyText, mutedText: string
    edgeImport, edgeInclude, extFill, extStroke: string
    routeHeader, pageHeader, clientHeader, serverHeader: string
    edgeGet, edgePost, edgeMutate, edgeDelete, edgeXhr, edgePage: string

  DiagramState = ref object
    host, root, toolbar, filterBar, scroller, spacer, baseCanvas, overlayCanvas: Node
    baseCtx, overlayCtx: Node
    baseW, baseH, ovW, ovH: int
    searchInput, statusSpan, zoomLabel: Node
    btnDir, btnScope: Node
    filterChips: seq[(string, Node)]
    g: Graph
    webGraph: WebRouteGraph
    direction: string             ## "LR" | "TB"
    scopeKind: string             ## "project" | "dir" | "file"
    scopePath: string
    showWebPages: bool
    showWebRest: bool
    showWebXhr: bool
    showWebWrite: bool
    showWebRead: bool
    showWebGrouped: bool
    searchQuery: string
    searchMatches: seq[string]
    searchIdx: int
    targets: Table[string, NodeTarget]
    visible: bool
    dirty: bool
    built: bool
    refreshTimer: int32
    panActive: bool
    panMoved: bool
    panStartX, panStartY: float64
    panScrollLeft, panScrollTop: float64
    panShift: bool
    panDownHitId: string
    activePtrs: Table[int, (float64, float64)]
    pinchActive: bool
    pinchStartDist, pinchStartZoom: float64
    lastTapAt, lastTapX, lastTapY: float64
    lastTapHitId: string
    longPressTimer: int32
    needsFitOnResize: bool
    lastTabPath: string

var ds*: DiagramState

proc itemId(v: Val): string =
  if v != nil and v["id"].isStr: v["id"].s else: ""

proc diagramPalette(): DiagramPalette =
  if settings.theme == "light":
    DiagramPalette(
      bg: "#f7f8fa", grid: "#e5e7eb",
      cardFill: "#ffffff", cardStroke: "#c9ced6",
      headerFill: "#edf2fc", headerText: "#1e293b",
      bodyText: "#272d38", mutedText: "#64748b",
      edgeImport: "#475569", edgeInclude: "#0f766e",
      extFill: "#f8fafc", extStroke: "#94a3b8",
      routeHeader: "#dcfce7", pageHeader: "#dbeafe", clientHeader: "#e0e7ff", serverHeader: "#fef3c7",
      edgeGet: "#0284c7", edgePost: "#16a34a", edgeMutate: "#d97706", edgeDelete: "#dc2626", edgeXhr: "#9333ea", edgePage: "#0d9488"
    )
  else:
    DiagramPalette(
      bg: "#1e1f22", grid: "#2b2d30",
      cardFill: "#2b2d30", cardStroke: "#4e5157",
      headerFill: "#2e436e", headerText: "#dfe1e5",
      bodyText: "#ced0d6", mutedText: "#8c8f95",
      edgeImport: "#8c95a6", edgeInclude: "#2aacb8",
      extFill: "#24262a", extStroke: "#5f6269",
      routeHeader: "#1e4535", pageHeader: "#223859", clientHeader: "#2f335c", serverHeader: "#4d3b1e",
      edgeGet: "#38bdf8", edgePost: "#4ade80", edgeMutate: "#fbbf24", edgeDelete: "#f87171", edgeXhr: "#c084fc", edgePage: "#2dd4bf"
    )

# --------------------------------------------------------- graph host --

proc diagramMetrics(): ViewMetrics =
  if ds == nil or ds.scroller.isNil: return ViewMetrics(clientWidth: 800, clientHeight: 600, dpr: 1)
  var dpr = window.getNum("devicePixelRatio")
  if dpr <= 0 or dpr != dpr: dpr = 1
  ViewMetrics(
    clientWidth: max(1.0, ds.scroller.getNum("clientWidth")),
    clientHeight: max(1.0, ds.scroller.getNum("clientHeight")),
    scrollLeft: ds.scroller.getNum("scrollLeft"),
    scrollTop: ds.scroller.getNum("scrollTop"),
    dpr: min(2.0, dpr)
  )

proc paintDiagramFrame(view: Val, realtime: bool) =
  if ds == nil or not ds.visible or ds.baseCanvas.isNil: return
  let sl = ds.scroller.getNum("scrollLeft")
  let st = ds.scroller.getNum("scrollTop")
  let wCss = str(view["width"]) & "px"
  let hCss = str(view["height"]) & "px"
  let leftCss = $int(round(sl)) & "px"
  let topCss = $int(round(st)) & "px"
  for c in [ds.baseCanvas, ds.overlayCanvas]:
    c.style("left", leftCss)
    c.style("top", topCss)
    c.style("width", wCss)
    c.style("height", hCss)
  view["gridMinorColor"] = jstr(if settings.theme == "light": "#eef1f5" else: "#242629")
  view["gridColor"] = jstr(if settings.theme == "light": "#dfe4ea" else: "#2f3237")
  let stats = ds.g.painter.render(view)
  if ds.baseW != stats.pixelWidth:
    ds.baseCanvas.setProp("width", stats.pixelWidth)
    ds.baseW = stats.pixelWidth
  if ds.baseH != stats.pixelHeight:
    ds.baseCanvas.setProp("height", stats.pixelHeight)
    ds.baseH = stats.pixelHeight
  replay(ds.baseCtx, addr ds.g.painter.ctx.buf)
  if ds.ovW != stats.pixelWidth:
    ds.overlayCanvas.setProp("width", stats.pixelWidth)
    ds.ovW = stats.pixelWidth
  if ds.ovH != stats.pixelHeight:
    ds.overlayCanvas.setProp("height", stats.pixelHeight)
    ds.ovH = stats.pixelHeight

proc screenPt(e: Event): Pt =
  let r = rect(ds.scroller)
  pt(e.clientX - r.left, e.clientY - r.top)

proc updateZoomLabel() =
  if ds != nil and not ds.zoomLabel.isNil:
    ds.zoomLabel.text = $int(round(ds.g.zoom * 100.0)) & "%"

proc fitDiagram() =
  if ds == nil or ds.g == nil: return
  let m0 = diagramMetrics()
  if m0.clientWidth <= 20.0 or m0.clientHeight <= 20.0:
    ds.needsFitOnResize = true
    return
  ds.needsFitOnResize = false
  ds.g.fit()
  if ds.g.items.len > 0:
    let b = ds.g.getAllBounds()
    let m = diagramMetrics()
    let cx = (b.x + b.width * 0.5 + ds.g.worldOriginX) * ds.g.zoom
    let cy = (b.y + b.height * 0.5 + ds.g.worldOriginY) * ds.g.zoom
    ds.scroller.setProp("scrollLeft", max(0.0, cx - m.clientWidth * 0.5))
    ds.scroller.setProp("scrollTop", max(0.0, cy - m.clientHeight * 0.5))
    ds.g.render(true)
  updateZoomLabel()

proc diagramStatusText*(): string =
  if ds == nil or ds.g == nil: return ""
  var nodes, edges = 0
  for it in ds.g.items:
    if it.eqs("type", "edge"): inc edges
    elif not it.tr("container"): inc nodes
  var s = "Web Routes · " & $nodes & " nodes · " & $edges & " edges · " & $ds.webGraph.routes.len & " routes"
  if ds.webGraph.fetchCount > 0: s.add " · " & $ds.webGraph.fetchCount & " REST"
  if ds.webGraph.xhrCount > 0: s.add " · " & $ds.webGraph.xhrCount & " XHR"
  s

proc updateStatusLabel() =
  if ds == nil: return
  if not ds.statusSpan.isNil: ds.statusSpan.text = diagramStatusText()
  if refreshStatus != nil and active != nil and isDiagramPath(active.path): refreshStatus()

# ------------------------------------------------ neighborhood focus --

proc applySelectionHighlight() =
  ## Clicking a node keeps its 1-hop neighborhood vivid and softly dims unrelated items.
  if ds == nil or ds.g == nil: return
  var selected = initHashSet[string]()
  for id in ds.g.selection:
    let it = ds.g.getItem(id)
    if it != nil and not it.eqs("type", "edge") and not it.tr("container"): selected.incl id
  var matchSet = initHashSet[string]()
  for id in ds.searchMatches: matchSet.incl id
  var vividNodes = initHashSet[string]()
  var vividEdges = initHashSet[string]()
  if selected.len > 0:
    vividNodes = selected
    for it in ds.g.items:
      if not it.eqs("type", "edge"): continue
      let s = if it["sourceId"].isStr: it["sourceId"].s else: ""
      let t = if it["targetId"].isStr: it["targetId"].s else: ""
      if s in selected or t in selected:
        vividEdges.incl itemId(it)
        if s.len > 0: vividNodes.incl s
        if t.len > 0: vividNodes.incl t
  elif matchSet.len > 0:
    vividNodes = matchSet
  let dimming = vividNodes.len > 0
  for it in ds.g.items:
    let id = itemId(it)
    if it.tr("container"):
      it["opacity"] = jnum(1.0)
    elif it.eqs("type", "edge"):
      let op = if not dimming: 0.95 elif id in vividEdges: 1.0 else: 0.16
      it["opacity"] = jnum(op)
    else:
      let op = if not dimming: 1.0 elif id in vividNodes: 1.0 else: 0.28
      it["opacity"] = jnum(op)
  ds.g.painter.sync(ds.g.items)
  ds.g.render(true)

# ------------------------------------------------ Web Routes scene --

proc collectWebSources(): seq[WebSourceFile] =
  for p, e in files:
    if e.dir or e.binary or e.secret: continue
    if isExcludedWebArchPath(p): continue
    let dot = p.rfind('.')
    if dot < 0: continue
    let ext = p[dot .. ^1].toLowerAscii
    if ext in [".nim", ".py", ".html", ".htm"]:
      result.add WebSourceFile(path: p, text: textOf(p))

proc estimateWidth(lines: seq[string], charPx = 7.2, pad = 28.0, minW = 165.0, maxW = 340.0): float64 =
  var longest = 0
  for ln in lines:
    if ln.len > longest: longest = ln.len
  max(minW, min(maxW, float64(longest) * charPx + pad))

proc makeTableCard(id, title, titleFill, bodyFill, stroke, titleColor, bodyColor: string,
                   sections: seq[string], x, y: float64): Val =
  var allLines = @[title]
  for sec in sections:
    for ln in sec.split('\n'): allLines.add ln
  let w = estimateWidth(allLines, 7.4, 38.0, 190.0, 380.0)
  let titleH = 30.0
  var rowHeights: seq[float64]
  for sec in sections:
    let nLines = max(1, sec.split('\n').len)
    rowHeights.add max(24.0, float64(nLines) * 15.5 + 12.0)
  let n = newObj()
  n["id"] = jstr(id)
  n["type"] = jstr("node")
  n["x"] = jnum(x)
  n["y"] = jnum(y)
  n["width"] = jnum(w)
  n["fill"] = jstr(bodyFill)
  n["stroke"] = jstr(stroke)
  n["strokeWidth"] = jnum(1.3)
  n["textColor"] = jstr(bodyColor)
  n["fontFamily"] = jstr("JetBrains Mono, monospace")
  n["fontSize"] = jnum(11)
  n["shadow"] = jtrue
  if sections.len == 0:
    n["shape"] = jstr("rect")
    n["cornerRadius"] = jnum(7)
    n["height"] = jnum(48.0)
    n["fill"] = jstr(titleFill)
    n["textColor"] = jstr(titleColor)
    n["fontWeight"] = jnum(600)
    n["fontSize"] = jnum(12)
    n["text"] = jstr(title)
    return n
  var totalH = titleH
  for rh in rowHeights: totalH += rh
  n["shape"] = jstr("table")
  n["height"] = jnum(totalH)
  n["rows"] = jnum(sections.len)
  n["columns"] = jnum(1)
  n["fixedRows"] = jtrue
  n["headerRow"] = jfalse
  n["tableTitle"] = jstr(title)
  n["tableTitleHeight"] = jnum(titleH)
  n["tableTitleFill"] = jstr(titleFill)
  n["tableTitleColor"] = jstr(titleColor)
  n["headerFill"] = jstr(titleFill)
  n["tableBorder"] = jnum(1)
  n["tableCellPadding"] = jnum(6)
  let rw = newArr()
  for rh in rowHeights: rw.push jnum(rh)
  n["rowWeights"] = rw
  let cw = newArr()
  cw.push jnum(1.0)
  n["columnWeights"] = cw
  let cells = newObj()
  for r, sec in sections:
    let c = newObj()
    c["text"] = jstr(sec)
    c["align"] = jstr("left")
    c["verticalAlign"] = jstr("top")
    c["fontSize"] = jnum(11)
    c["fontFamily"] = jstr("JetBrains Mono, monospace")
    c["textColor"] = jstr(bodyColor)
    c["fill"] = jstr(bodyFill)
    c["wordWrap"] = jfalse
    cells.put($r & ",0", c)
  n["cells"] = cells
  n

proc makeEdge(id, srcId, dstId, stroke, label, startArrow, endArrow, hollowFill: string,
              dashed = false, dotted = false, strokeWidth = 1.5): Val =
  let e = newObj()
  e["id"] = jstr(id)
  e["type"] = jstr("edge")
  e["sourceId"] = jstr(srcId)
  e["targetId"] = jstr(dstId)
  e["stroke"] = jstr(stroke)
  e["strokeWidth"] = jnum(strokeWidth)
  e["lineStyle"] = jstr("orthogonal")
  e["rounded"] = jtrue
  e["cornerRadius"] = jnum(8.0)
  e["haloColor"] = jstr(hollowFill)
  e["startArrow"] = jstr(startArrow)
  e["endArrow"] = jstr(endArrow)
  e["arrowSize"] = jnum(9.5)
  e["arrowFill"] = jstr(hollowFill)
  if dashed:
    e["dashed"] = jtrue
    let dp = newArr()
    if dotted: dp.push jnum(2.0); dp.push jnum(3.5)
    else: dp.push jnum(6.0); dp.push jnum(4.0)
    e["dashPattern"] = dp
  if label.len > 0:
    e["text"] = jstr(label)
    e["fontSize"] = jnum(10.5)
    e["fontFamily"] = jstr("Inter, system-ui, sans-serif")
    e["textColor"] = jstr(stroke)
    e["labelBackground"] = jstr(hollowFill)
  e

proc anchorOnSide(side: string, frac: float64): Val =
  let a = newObj()
  case side
  of "east": a["x"] = jnum(1.0); a["y"] = jnum(frac)
  of "west": a["x"] = jnum(0.0); a["y"] = jnum(frac)
  of "south": a["x"] = jnum(frac); a["y"] = jnum(1.0)
  else: a["x"] = jnum(frac); a["y"] = jnum(0.0)
  a["side"] = jstr(side)
  a

proc routeDiagramEdges() =
  if ds == nil or ds.g == nil: return
  var rects: seq[RouterRect]
  var edgeVals: seq[Val]
  var edgeIns: seq[RouterEdgeIn]
  for it in ds.g.items:
    if it.eqs("type", "edge"):
      let s = it.so("sourceId", "")
      let t = it.so("targetId", "")
      if s.len == 0 or t.len == 0 or s == t: continue
      edgeVals.add it
      edgeIns.add RouterEdgeIn(
        id: itemId(it), srcId: s, dstId: t,
        srcSide: it.so("sourceSide", "east"),
        dstSide: it.so("targetSide", "west"),
        label: it.so("text", ""))
    elif not it.tr("container"):
      rects.add RouterRect(id: itemId(it), x: nodeX(it), y: nodeY(it), w: nodeW(it), h: nodeH(it))

  if edgeIns.len > 0 and rects.len > 0:
    let routed = routeOrthogonalEdges(rects, edgeIns)
    for i, rOut in routed:
      let e = edgeVals[i]
      e["lineStyle"] = jstr("orthogonal")
      e["sourceSide"] = jstr(rOut.srcSide)
      e["targetSide"] = jstr(rOut.dstSide)
      e["sourceAnchor"] = anchorOnSide(rOut.srcSide, rOut.srcFrac)
      e["targetAnchor"] = anchorOnSide(rOut.dstSide, rOut.dstFrac)
      if rOut.points.len > 2:
        let arr = newArr()
        for k in 1 .. rOut.points.len - 2:
          let wp = newObj()
          wp["x"] = jnum(rOut.points[k].x)
          wp["y"] = jnum(rOut.points[k].y)
          arr.push wp
        e["route"] = arr
      else:
        e["route"] = jnull
      if rOut.hasLabel:
        let lp = newObj()
        lp["x"] = jnum(rOut.labelPos.x)
        lp["y"] = jnum(rOut.labelPos.y)
        e["labelPos"] = lp
      else:
        e.del("labelPos")
    ds.g.painter.sync(ds.g.items)

proc moduleInScope(path: string): bool =
  if ds.scopeKind == "dir" and ds.scopePath.len > 0:
    return path.startsWith(ds.scopePath & "/") or path == ds.scopePath
  if ds.scopeKind == "file" and ds.scopePath.len > 0:
    return path == ds.scopePath
  true

proc rebuildScene*(fitAfter = false) =
  if ds == nil or ds.g == nil: return
  ds.dirty = false
  let pal = diagramPalette()
  ds.g.backgroundColor = pal.bg
  ds.g.gridColor = pal.grid
  ds.g.gridEnabled = true
  ds.g.gridSize = 16
  ds.g.readOnly = true
  ds.g.pageView = false
  ds.g.pageMargin = 400.0
  ds.g.connectionArrows = false
  ds.g.connectionPoints = false
  ds.targets.clear()
  let items = newArr()
  var layoutIds: seq[string]

  ds.webGraph = analyzeWebRouting(collectWebSources())
  let wg = ds.webGraph
  let hasClientSide = (ds.showWebPages and wg.pages.len > 0) or wg.clients.len > 0

  proc methodAllowed(m: string): bool =
    if m in ["POST", "PUT", "PATCH", "DELETE"]: ds.showWebWrite
    else: ds.showWebRead

  proc callAllowed(c: WebClientCall): bool =
    case c.transport
    of wtFetch: ds.showWebRest and methodAllowed(c.httpMethod)
    of wtXhr: ds.showWebXhr and methodAllowed(c.httpMethod)
    of wtForm: ds.showWebPages and ds.showWebWrite
    of wtNav: ds.showWebPages and ds.showWebRead

  proc edgeStyleForCall(c: WebClientCall): tuple[color: string, dashed: bool, arrow: string, tag: string] =
    case c.transport
    of wtXhr: (pal.edgeXhr, true, "classic", "XHR")
    of wtForm: (pal.edgePage, false, "classic", "form")
    of wtNav: (pal.edgePage, true, "open", "nav")
    of wtFetch:
      case c.httpMethod
      of "POST": (pal.edgePost, false, "classic", "REST")
      of "PUT", "PATCH": (pal.edgeMutate, false, "classic", "REST")
      of "DELETE": (pal.edgeDelete, false, "classic", "REST")
      else: (pal.edgeGet, false, "classic", "REST")

  var visibleNodes = initHashSet[string]()
  var idx = 0

  # 1. HTML Page cards
  if ds.showWebPages:
    for p in wg.pages:
      if not moduleInScope(p.path): continue
      var lines: seq[string]
      if p.title.len > 0: lines.add "title: " & p.title
      if p.scripts.len > 0:
        var sn: seq[string]
        var allNim = true
        for sc in p.scripts:
          sn.add baseName(sc)
          if not sc.toLowerAscii.endsWith(".nim"): allNim = false
        let lbl = if allNim: "bindweb: " else: "scripts: "
        lines.add lbl & sn.join(", ")
      var formCnt, navCnt = 0
      for c in wg.calls:
        if c.fromId == p.id:
          if c.transport == wtForm: inc formCnt
          elif c.transport == wtNav: inc navCnt
      if formCnt > 0 or navCnt > 0:
        lines.add $formCnt & " form · " & $navCnt & " nav"
      if lines.len == 0: lines.add p.path
      let node = makeTableCard(p.id, "«page» " & p.name, pal.pageHeader, pal.cardFill, pal.cardStroke,
                               pal.headerText, pal.bodyText, @[lines.join("\n")],
                               float64((idx mod 4) * 280), float64((idx div 4) * 140))
      items.push node
      layoutIds.add p.id
      visibleNodes.incl p.id
      ds.targets[p.id] = NodeTarget(kind: "webPage", path: p.path, name: p.name, line: p.line, col: 0)
      inc idx

  # 2. BindWeb Nim Client cards
  for cl in wg.clients:
    if not moduleInScope(cl.path): continue
    var lines: seq[string]
    var shown = 0
    var totalC = 0
    for ci in cl.callIndices:
      let c = wg.calls[ci]
      if not callAllowed(c): continue
      inc totalC
      if shown < 10:
        let badge = case c.transport
          of wtXhr: "[XHR] "
          of wtFetch: "[REST] "
          of wtForm: "[FORM] "
          of wtNav: "[NAV] "
        lines.add badge & c.httpMethod & " " & c.normPath
        inc shown
    if totalC > shown: lines.add "… +" & $(totalC - shown) & " more"
    if lines.len == 0: lines.add cl.path
    let stereo = if cl.kind == "nim": "«bindweb nim» " else: "«client» "
    let node = makeTableCard(cl.id, stereo & cl.name, pal.clientHeader, pal.cardFill, pal.cardStroke,
                             pal.headerText, pal.bodyText, @[lines.join("\n")],
                             float64((idx mod 4) * 280), float64((idx div 4) * 160))
    items.push node
    layoutIds.add cl.id
    visibleNodes.incl cl.id
    ds.targets[cl.id] = NodeTarget(kind: "webClient", path: cl.path, name: cl.name, line: 0, col: 0)
    inc idx

  # 3. Server Route Cards (Blueprint-grouped OR expanded per-endpoint)
  var routeTargetNode = initTable[int, string]()
  var activeGroups = initHashSet[string]()
  if ds.showWebGrouped:
    for g in wg.groups:
      if not moduleInScope(g.file): continue
      var rlines: seq[string]
      var keptIdxs: seq[int]
      for ri in g.routeIndices:
        let r = wg.routes[ri]
        if r.isPageRoute and not r.path.startsWith("/api/") and not ds.showWebPages: continue
        var okM: seq[string]
        for m in r.methods:
          if methodAllowed(m): okM.add m
        if okM.len == 0: continue
        keptIdxs.add ri
        if rlines.len < 12:
          let lock = if r.auth: " [auth]" else: ""
          let srv = if r.servesPage.len > 0: " → " & r.servesPage else: ""
          rlines.add "[" & okM.join("/") & "] " & r.path & lock & srv
      if keptIdxs.len == 0: continue
      if keptIdxs.len > 12: rlines.add "… +" & $(keptIdxs.len - 12) & " more routes"
      let stereo = if g.framework == "flask": "«blueprint» " else: "«routes» "
      let title = stereo & g.title
      let meta = baseName(g.file) & ":" & $(g.line + 1) & " · " & $keptIdxs.len & " route" & (if keptIdxs.len == 1: "" else: "s")
      let node = makeTableCard(g.id, title, pal.routeHeader, pal.cardFill, pal.cardStroke,
                               pal.headerText, pal.bodyText, @[rlines.join("\n"), meta],
                               float64((idx mod 4) * 320), float64((idx div 4) * 200))
      items.push node
      layoutIds.add g.id
      visibleNodes.incl g.id
      activeGroups.incl g.id
      for ri in keptIdxs: routeTargetNode[ri] = g.id
      ds.targets[g.id] = NodeTarget(kind: "webRoute", path: g.file, name: g.title, line: g.line, col: 0)
      inc idx
  else:
    for ri, r in wg.routes:
      if not moduleInScope(r.file): continue
      if r.isPageRoute and not r.path.startsWith("/api/") and not ds.showWebPages: continue
      var okM: seq[string]
      for m in r.methods:
        if methodAllowed(m): okM.add m
      if okM.len == 0: continue
      let lock = if r.auth: " [auth]" else: ""
      let title = "«" & okM.join("/") & "» " & r.path & lock
      var metaLines = @[r.handler & "() · " & baseName(r.file) & ":" & $(r.line + 1)]
      if r.servesPage.len > 0: metaLines.add "serves: " & r.servesPage
      let node = makeTableCard(r.id, title, pal.routeHeader, pal.cardFill, pal.cardStroke,
                               pal.headerText, pal.bodyText, @[metaLines.join("\n")],
                               float64((idx mod 4) * 290), float64((idx div 4) * 140))
      items.push node
      layoutIds.add r.id
      visibleNodes.incl r.id
      activeGroups.incl r.groupId
      routeTargetNode[ri] = r.id
      ds.targets[r.id] = NodeTarget(kind: "webRoute", path: r.file, name: r.path, line: r.line, col: 0)
      inc idx

  # 4. Nim / Flask Server Dispatcher card(s)
  var activeServers = initHashSet[string]()
  for sf in wg.servers:
    if not moduleInScope(sf.path): continue
    var delGroups: seq[string]
    for gid in sf.delegatesTo:
      if gid in activeGroups: delGroups.add gid
    if delGroups.len < 2 and hasClientSide: continue
    if delGroups.len == 0: continue
    let stereo = if sf.framework == "flask": "«flask app» " else: "«nim server» "
    let meta = $delGroups.len & " route group" & (if delGroups.len == 1: "" else: "s") & " · " & sf.path
    let node = makeTableCard(sf.id, stereo & sf.name, pal.serverHeader, pal.cardFill, pal.cardStroke,
                             pal.headerText, pal.bodyText, @[meta],
                             float64((idx mod 4) * 300), float64((idx div 4) * 150))
    items.push node
    layoutIds.add sf.id
    visibleNodes.incl sf.id
    activeServers.incl sf.id
    ds.targets[sf.id] = NodeTarget(kind: "webServer", path: sf.path, name: sf.name, line: sf.line, col: 0)
    inc idx

  # 5. Unmatched external endpoint stubs for client-only calls
  var unmatchedIds = initTable[string, string]()
  for c in wg.calls:
    if c.fromId notin visibleNodes or not callAllowed(c): continue
    if c.matchedRouteIdx >= 0 and routeTargetNode.hasKey(c.matchedRouteIdx): continue
    if c.matchedRouteIdx >= 0: continue
    if not unmatchedIds.hasKey(c.normPath):
      let uid = "extrt:" & $unmatchedIds.len
      unmatchedIds[c.normPath] = uid
      let node = makeTableCard(uid, "«external API» " & c.normPath, pal.extFill, pal.extFill, pal.extStroke,
                               pal.headerText, pal.mutedText, @["No local server handler found"],
                               float64((idx mod 4) * 280), float64((idx div 4) * 140))
      items.push node
      layoutIds.add uid
      visibleNodes.incl uid
      ds.targets[uid] = NodeTarget(kind: "webRoute", path: c.fromPath, name: c.normPath, line: c.line, col: 0)
      inc idx

  # 6. Edges: Page -> BindWeb Nim Client
  var edgeSeq = 0
  if ds.showWebPages:
    for p in wg.pages:
      if p.id notin visibleNodes: continue
      for sc in p.scripts:
        let cid = "client:" & sc
        if cid in visibleNodes:
          let linkLbl = if sc.toLowerAscii.endsWith(".nim"): "«bindweb wasm»" else: "«script»"
          items.push makeEdge("we:" & $edgeSeq, p.id, cid, pal.edgeImport, linkLbl, "none", "open", pal.bg,
                              dashed = true, dotted = true, strokeWidth = 1.3)
          inc edgeSeq

  # 7. Edges: Client / Page -> Route Group or Endpoint
  var callBuckets = initOrderedTable[string, tuple[src, dst, color, arrow: string, dashed: bool, labels: seq[string]]]()
  for c in wg.calls:
    if c.fromId notin visibleNodes or not callAllowed(c): continue
    let dstId = if c.matchedRouteIdx >= 0 and routeTargetNode.hasKey(c.matchedRouteIdx): routeTargetNode[c.matchedRouteIdx]
                elif c.matchedRouteIdx < 0 and unmatchedIds.hasKey(c.normPath): unmatchedIds[c.normPath]
                else: ""
    if dstId.len == 0 or dstId notin visibleNodes: continue
    let st = edgeStyleForCall(c)
    let bKey = c.fromId & "|" & dstId & "|" & $ord(c.transport) & "|" & st.color
    let lbl = c.httpMethod & " " & c.normPath & " [" & st.tag & "]"
    if not callBuckets.hasKey(bKey):
      callBuckets[bKey] = (c.fromId, dstId, st.color, st.arrow, st.dashed, @[lbl])
    else:
      if lbl notin callBuckets[bKey].labels: callBuckets[bKey].labels.add lbl

  for _, bk in callBuckets.pairs:
    let lbl = if bk.labels.len == 1: bk.labels[0]
              elif bk.labels.len == 2: bk.labels[0] & " +1"
              else: bk.labels[0] & " +" & $(bk.labels.len - 1)
    items.push makeEdge("we:" & $edgeSeq, bk.src, bk.dst, bk.color, lbl, "none", bk.arrow, pal.bg,
                        dashed = bk.dashed, strokeWidth = 1.6)
    inc edgeSeq

  # 8. Edges: Server Dispatcher <-> Route Groups (acyclic L->R)
  for sf in wg.servers:
    if sf.id notin activeServers: continue
    for gid in sf.delegatesTo:
      if ds.showWebGrouped:
        if gid notin visibleNodes: continue
        if hasClientSide:
          items.push makeEdge("we:" & $edgeSeq, gid, sf.id, pal.edgeInclude, "«handler»", "none", "open", pal.bg,
                              dashed = true, strokeWidth = 1.4)
        else:
          items.push makeEdge("we:" & $edgeSeq, sf.id, gid, pal.edgeInclude, "«mount»", "none", "classic", pal.bg,
                              dashed = false, strokeWidth = 1.5)
        inc edgeSeq
      else:
        for ri, r in wg.routes:
          if r.groupId == gid and routeTargetNode.hasKey(ri):
            let tid = routeTargetNode[ri]
            if hasClientSide:
              items.push makeEdge("we:" & $edgeSeq, tid, sf.id, pal.edgeInclude, "", "none", "open", pal.bg,
                                  dashed = true, strokeWidth = 1.3)
            else:
              items.push makeEdge("we:" & $edgeSeq, sf.id, tid, pal.edgeInclude, "", "none", "classic", pal.bg,
                                  dashed = false, strokeWidth = 1.4)
            inc edgeSeq

  # 9. Server-only served HTML pages
  if not hasClientSide and ds.showWebPages:
    var servedCards = initTable[string, string]()
    for ri, r in wg.routes:
      if r.servesPage.len == 0 or not routeTargetNode.hasKey(ri): continue
      let pKey = r.servesPage.toLowerAscii
      let pid = if servedCards.hasKey(pKey): servedCards[pKey]
                else:
                  let nid = "spage:" & pKey
                  servedCards[pKey] = nid
                  let node = makeTableCard(nid, "«page» " & r.servesPage, pal.pageHeader, pal.cardFill, pal.cardStroke,
                                           pal.headerText, pal.mutedText, @["Served HTML page"],
                                           float64((idx mod 4) * 260), float64((idx div 4) * 140))
                  items.push node
                  layoutIds.add nid
                  visibleNodes.incl nid
                  ds.targets[nid] = NodeTarget(kind: "webPage", path: r.file, name: r.servesPage, line: r.line, col: 0)
                  inc idx
                  nid
      items.push makeEdge("we:" & $edgeSeq, routeTargetNode[ri], pid, pal.edgePage, "«serves»", "none", "open", pal.bg,
                          dashed = true, strokeWidth = 1.4)
      inc edgeSeq

  if layoutIds.len == 0:
    let emptyCard = makeTableCard("routes:empty", "«routes» No HTTP routes or requests found", pal.routeHeader,
      pal.cardFill, pal.cardStroke, pal.headerText, pal.mutedText,
      @["Open a Nim HTTP server (asynchttpserver / Jester / Prologue),\nBindWeb Nim WASM client (apis/fetch, XHR), HTML page, or Flask app —\nor try File → Open Browser Example… → Nim Web Server & BindWeb Client."], 80.0, 80.0)
    items.push emptyCard

  let prevSel = ds.g.selection
  ds.g.loadItems(items, resetHistory = true)
  if prevSel.len > 0:
    var keptSel: seq[string]
    for id in prevSel:
      if ds.g.getItem(id) != nil: keptSel.add id
    if keptSel.len > 0: ds.g.setSelection(keptSel, exact = true)
  if layoutIds.len > 0:
    let flowGap = if ds.direction == "TB": 110.0 else: 230.0
    discard ds.g.layoutFlow(layoutIds, direction = ds.direction, gap = flowGap)
  routeDiagramEdges()
  if ds.searchQuery.len > 0:
    ds.searchMatches.setLen(0)
    for id, t in ds.targets.pairs:
      if fuzzyMatch(ds.searchQuery, t.name).ok or fuzzyMatch(ds.searchQuery, t.path).ok:
        ds.searchMatches.add id
    ds.searchMatches.sort()
  applySelectionHighlight()
  ds.g.updateWorldSize()
  if fitAfter:
    fitDiagram()
  else:
    ds.g.render(true)
    updateZoomLabel()
  updateStatusLabel()

# --------------------------------------------------------- exports --

proc downloadText(content, mime, filename: string) =
  let blob = newBlob(content, mime)
  let url = createObjectURL(blob)
  let a = createElement("a")
  a.setProp("href", url)
  a.setProp("download", filename)
  a.click()
  setTimeout(1000, proc() =
    revokeObjectURL(url)
    release(a)
    release(blob))

proc xmlEsc(s: string): string =
  s.multiReplace(("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;"), ("\n", "&#10;"))

proc exportSvg*() =
  if ds == nil or ds.g == nil or ds.g.items.len == 0: return
  let b = ds.g.getAllBounds()
  let pad = 28.0
  let vw = max(200.0, ceil(b.width + pad * 2))
  let vh = max(140.0, ceil(b.height + pad * 2))
  let ox = b.x - pad
  let oy = b.y - pad
  let bg = ds.g.backgroundColor
  var s: seq[string]
  s.add "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"" & $int(vw) & "\" height=\"" & $int(vh) &
        "\" viewBox=\"0 0 " & $int(vw) & " " & $int(vh) & "\">"
  s.add "  <rect width=\"100%\" height=\"100%\" fill=\"" & xmlEsc(bg) & "\" />"
  proc svgArrow(tip, prev: Pt, kind, col, hollow: string): string =
    if kind in ["", "none"]: return ""
    let ang = arctan2(tip.y - prev.y, tip.x - prev.x) * 180.0 / PI
    let tr = "translate(" & $(tip.x - ox) & "," & $(tip.y - oy) & ") rotate(" & $ang & ")"
    case kind
    of "open":
      "  <polyline transform=\"" & tr & "\" points=\"-10,-5 0,0 -10,5\" fill=\"none\" stroke=\"" & xmlEsc(col) & "\" stroke-width=\"1.4\" />"
    else:
      "  <polygon transform=\"" & tr & "\" points=\"0,0 -10,-4.5 -8,0 -10,4.5\" fill=\"" & xmlEsc(col) & "\" />"
  for it in ds.g.items:
    if not it.eqs("type", "edge"): continue
    let pts = edgePoints(it, ds.g.byId)
    if pts.len < 2: continue
    var d = "M" & $(pts[0].x - ox) & "," & $(pts[0].y - oy)
    if it.tr("rounded") and not it.eqs("lineStyle", "curved") and pts.len > 2:
      let maxR = it.fo("cornerRadius", 8.0)
      for i in 1 ..< pts.len - 1:
        let a = pts[i - 1]; let b = pts[i]; let c = pts[i + 1]
        let d1 = hypot(b.x - a.x, b.y - a.y); let d2 = hypot(c.x - b.x, c.y - b.y)
        let r = min(maxR, min(d1, d2) * 0.45)
        if r > 0.5:
          let p1x = b.x + (a.x - b.x) * (r / d1) - ox
          let p1y = b.y + (a.y - b.y) * (r / d1) - oy
          let p2x = b.x + (c.x - b.x) * (r / d2) - ox
          let p2y = b.y + (c.y - b.y) * (r / d2) - oy
          d.add " L" & $p1x & "," & $p1y & " Q" & $(b.x - ox) & "," & $(b.y - oy) & " " & $p2x & "," & $p2y
        else:
          d.add " L" & $(b.x - ox) & "," & $(b.y - oy)
      d.add " L" & $(pts[^1].x - ox) & "," & $(pts[^1].y - oy)
    else:
      for i in 1 ..< pts.len: d.add " L" & $(pts[i].x - ox) & "," & $(pts[i].y - oy)
    let col = it.so("stroke", "#64748b")
    let dash = if it.tr("dashed"): " stroke-dasharray=\"5 4\"" else: ""
    s.add "  <path d=\"" & d & "\" fill=\"none\" stroke=\"" & xmlEsc(col) & "\" stroke-width=\"" &
          $it.fo("strokeWidth", 1.5) & "\" stroke-linejoin=\"round\"" & dash & " />"
    let aEnd = svgArrow(pts[^1], pts[^2], it.so("endArrow", "classic"), col, bg)
    if aEnd.len > 0: s.add aEnd
    let aStart = svgArrow(pts[0], pts[1], it.so("startArrow", "none"), col, bg)
    if aStart.len > 0: s.add aStart
    let lbl = it.so("text", "")
    if lbl.len > 0:
      let lp = it["labelPos"]
      let mid = if truthy(lp) and lp.isObj: toPt(lp) else: pts[pts.len div 2]
      s.add "  <text x=\"" & $(mid.x - ox) & "\" y=\"" & $(mid.y - oy + 4) & "\" text-anchor=\"middle\" fill=\"" & xmlEsc(col) &
            "\" font-family=\"Inter,sans-serif\" font-size=\"10.5\">" & xmlEsc(lbl) & "</text>"
  for it in ds.g.items:
    if it.eqs("type", "edge") or it.tr("container"): continue
    let x = nodeX(it) - ox; let y = nodeY(it) - oy; let w = nodeW(it); let h = nodeH(it)
    let fill = it.so("fill", "#2b2d30")
    let stroke = it.so("stroke", "#4e5157")
    let fg = it.so("textColor", "#dfe1e5")
    s.add "  <rect x=\"" & $x & "\" y=\"" & $y & "\" width=\"" & $w & "\" height=\"" & $h &
          "\" rx=\"5\" fill=\"" & xmlEsc(fill) & "\" stroke=\"" & xmlEsc(stroke) & "\" stroke-width=\"1.3\" />"
    if it.eqs("shape", "table"):
      let grid = tableGrid(it)
      let th = grid.titleHeight
      if th > 0:
        s.add "  <rect x=\"" & $x & "\" y=\"" & $y & "\" width=\"" & $w & "\" height=\"" & $th &
              "\" rx=\"4\" fill=\"" & xmlEsc(it.so("headerFill", fill)) & "\" stroke=\"" & xmlEsc(stroke) & "\" stroke-width=\"1\" />"
        s.add "  <text x=\"" & $(x + w / 2) & "\" y=\"" & $(y + th / 2 + 4) & "\" text-anchor=\"middle\" fill=\"" &
              xmlEsc(fg) & "\" font-family=\"JetBrains Mono,monospace\" font-size=\"11.5\" font-weight=\"700\">" &
              xmlEsc(it.so("tableTitle", "")) & "</text>"
      let cells = it["cells"]
      for r in 0 ..< grid.rows.len:
        let rowY = grid.rows[r].pos - oy
        if r > 0:
          s.add "  <line x1=\"" & $x & "\" y1=\"" & $rowY & "\" x2=\"" & $(x + w) & "\" y2=\"" & $rowY &
                "\" stroke=\"" & xmlEsc(stroke) & "\" stroke-width=\"1\" />"
        let cell = if cells.isObj: cells.get($r & ",0") else: nil
        if cell != nil and cell["text"].isStr:
          var ty = rowY + 15.0
          for ln in cell["text"].s.split('\n'):
            s.add "  <text x=\"" & $(x + 8) & "\" y=\"" & $ty & "\" fill=\"" & xmlEsc(cell.so("textColor", fg)) &
                  "\" font-family=\"JetBrains Mono,monospace\" font-size=\"10.8\">" & xmlEsc(ln) & "</text>"
            ty += 15.0
    else:
      s.add "  <text x=\"" & $(x + w / 2) & "\" y=\"" & $(y + h / 2 + 4) & "\" text-anchor=\"middle\" fill=\"" &
            xmlEsc(fg) & "\" font-family=\"JetBrains Mono,monospace\" font-size=\"12\" font-weight=\"600\">" &
            xmlEsc(it.so("text", "")) & "</text>"
  s.add "</svg>"
  downloadText(s.join("\n"), "image/svg+xml", "web-routes.svg")
  balloon("Exported web-routes.svg", "ok", 2200)

proc exportPng*() =
  if ds == nil or ds.g == nil or ds.g.items.len == 0: return
  let b = ds.g.getAllBounds()
  let pad = 28.0
  let scale = 2.0
  let canvas = createElement("canvas")
  let ctx = canvas.context2d(alpha = false)
  let view = newObj()
  view["zoom"] = jnum(scale)
  view["dpr"] = jnum(1.0)
  view["width"] = jnum(ceil((b.width + pad * 2) * scale))
  view["height"] = jnum(ceil((b.height + pad * 2) * scale))
  view["scrollX"] = jnum((b.x - pad) * scale)
  view["scrollY"] = jnum((b.y - pad) * scale)
  view["background"] = jstr(ds.g.backgroundColor)
  view["grid"] = jfalse
  view["pageView"] = jfalse
  let p = newScenePainter()
  p.sync(ds.g.items)
  let stats = p.render(view)
  canvas.setProp("width", stats.pixelWidth)
  canvas.setProp("height", stats.pixelHeight)
  replay(ctx, addr p.ctx.buf)
  canvasBlob(canvas, "image/png", proc(ok: bool, blob: Node) =
    release(ctx)
    release(canvas)
    if not ok or blob.isNil: return
    let url = createObjectURL(blob)
    let a = createElement("a")
    a.setProp("href", url)
    a.setProp("download", "web-routes.png")
    a.click()
    setTimeout(1000, proc() =
      revokeObjectURL(url)
      release(a)
      release(blob))
    balloon("Exported web-routes.png", "ok", 2200))

# --------------------------------------------------------- toolbar UI --

proc syncToolbar() =
  if ds == nil or not ds.built: return
  ds.btnDir.text = if ds.direction == "LR": "LR →" else: "TB ↓"
  let scopeLbl = if ds.scopeKind == "file" and ds.scopePath.len > 0:
                   "File: " & baseName(ds.scopePath)
                 elif ds.scopeKind == "dir" and ds.scopePath.len > 0:
                   "Dir: " & ds.scopePath
                 else: "Project"
  ds.btnScope.text = scopeLbl
  for (k, chip) in ds.filterChips:
    let on = case k
      of "wpages": ds.showWebPages
      of "wrest": ds.showWebRest
      of "wxhr": ds.showWebXhr
      of "wwrite": ds.showWebWrite
      of "wread": ds.showWebRead
      of "wgroup": ds.showWebGrouped
      else: false
    chip.toggleClass("on", on)

proc panToItem(id: string) =
  let it = ds.g.getItem(id)
  if it == nil: return
  ds.g.setSelection(@[id], exact = true)
  applySelectionHighlight()
  let cx = (nodeX(it) + nodeW(it) / 2 + ds.g.worldOriginX) * ds.g.zoom
  let cy = (nodeY(it) + nodeH(it) / 2 + ds.g.worldOriginY) * ds.g.zoom
  let m = diagramMetrics()
  ds.scroller.setProp("scrollLeft", max(0.0, cx - m.clientWidth / 2))
  ds.scroller.setProp("scrollTop", max(0.0, cy - m.clientHeight / 2))
  ds.g.render(true)

proc openDiagramContextMenuAt(cx, cy: float64) =
  let r = rect(ds.scroller)
  let world = ds.g.eventWorld(pt(cx - r.left, cy - r.top))
  let hit = ds.g.hitTest(world)
  let m = newListPopup("menu")
  var items: seq[PopupItem]
  if hit != nil and not hit.eqs("type", "edge") and ds.targets.hasKey(itemId(hit)):
    let hid = itemId(hit)
    let tgt = ds.targets[hid]
    if not ds.g.isSelected(hid): ds.g.setSelection(@[hid], exact = true)
    applySelectionHighlight()
    items.add PopupItem(text: "Go to Source (" & baseName(tgt.path) & ")", icon: "general/locate", key: "goto")
    items.add PopupItem(text: "Find Usages of '" & tgt.name & "'", icon: "general/search", key: "usages")
    if ds.scopeKind != "project":
      items.add PopupItem(text: "Show Whole Project", key: "showAll", header: " ")
    m.setItems(items)
    m.onPick = proc(it: PopupItem, how: string) =
      m.close()
      case it.key
      of "goto":
        if openFile != nil: openFile(tgt.path, tgt.line, tgt.col, true)
      of "usages":
        let us = findUsages(tgt.name, langNim)
        showToolWindow("find", false)
        showUsages("Usages of '" & tgt.name & "'", us)
      of "showAll":
        ds.scopeKind = "project"; ds.scopePath = ""
        syncToolbar(); rebuildScene(fitAfter = true)
      else: discard
  else:
    items.add PopupItem(text: "Auto-Layout Left → Right", icon: "general/layout", key: "lr")
    items.add PopupItem(text: "Auto-Layout Top → Bottom", icon: "general/layout", key: "tb")
    items.add PopupItem(text: "Fit to View", icon: "image/fitContent", key: "fit", header: " ")
    items.add PopupItem(text: "Export .svg", key: "expSvg", header: " ")
    items.add PopupItem(text: "Export .png", key: "expPng")
    m.setItems(items)
    m.onPick = proc(it: PopupItem, how: string) =
      m.close()
      case it.key
      of "lr": ds.direction = "LR"; syncToolbar(); rebuildScene(fitAfter = true)
      of "tb": ds.direction = "TB"; syncToolbar(); rebuildScene(fitAfter = true)
      of "fit": fitDiagram()
      of "expSvg": exportSvg()
      of "expPng": exportPng()
      else: discard
  m.place(cx, cy)

proc openDiagramContextMenu(e: Event) =
  e.preventDefault()
  openDiagramContextMenuAt(e.clientX, e.clientY)

proc buildDiagramDom() =
  if ds.built: return
  ds.built = true
  ds.root = div0("diag-root")

  ds.toolbar = div0("diag-bar")
  let seg = div0("diag-seg")
  let btnRoutes = h("button", "diag-seg-btn active", "Web Routes")
  btnRoutes.setAttribute("title", "Nim / Flask HTTP Routing, HTML Pages, BindWeb Nim REST & XHR Map")
  btnRoutes.onClick(proc() = rebuildScene(fitAfter = true))
  seg.kids(btnRoutes)

  ds.btnScope = h("button", "diag-btn", "Project")
  ds.btnScope.setAttribute("title", "Choose Web Routes scope (Project / Folder / File)")
  ds.btnScope.onClick(proc() =
    let p = newListPopup("menu", title = "Web Routes Scope")
    var items = @[PopupItem(text: "Whole Project", icon: "nodes/module", key: "project")]
    var dirs = initHashSet[string]()
    var flist: seq[string]
    for sf in collectWebSources():
      flist.add sf.path
      let d = dirName(sf.path)
      if d.len > 0: dirs.incl d
    var dlist: seq[string]
    for d in dirs: dlist.add d
    dlist.sort()
    for i, d in dlist:
      items.add PopupItem(text: d & "/", icon: "nodes/folder", key: "dir:" & d,
                          header: (if i == 0: "Folders" else: ""))
    flist.sort()
    for i, f in flist:
      items.add PopupItem(text: f, icon: fileIcon(f), key: "file:" & f,
                          header: (if i == 0: "Web & Route Files" else: ""))
    p.setItems(items)
    p.onPick = proc(it: PopupItem, how: string) =
      p.close()
      if it.key == "project":
        ds.scopeKind = "project"; ds.scopePath = ""
      elif it.key.startsWith("dir:"):
        ds.scopeKind = "dir"; ds.scopePath = it.key[4 .. ^1]
      elif it.key.startsWith("file:"):
        ds.scopeKind = "file"; ds.scopePath = it.key[5 .. ^1]
      syncToolbar()
      rebuildScene(fitAfter = true)
    let r = ds.btnScope.rect
    p.place(r.left, r.bottom + 4))

  ds.btnDir = h("button", "diag-btn", "LR →")
  ds.btnDir.setAttribute("title", "Toggle Auto-Layout Direction (LR / TB)")
  ds.btnDir.onClick(proc() =
    ds.direction = if ds.direction == "LR": "TB" else: "LR"
    syncToolbar()
    rebuildScene(fitAfter = true))

  proc iconBtn(icName, title: string, cb: proc()): Node =
    let b = h("button", "tool-btn diag-ic-btn")
    b.appendChild(icon(icName, "ic"))
    b.setAttribute("title", title)
    b.onClick(cb)
    b

  let btnLayout = iconBtn("general/layout", "Re-run Auto-Layout", proc() = rebuildScene(fitAfter = true))
  let btnFit = iconBtn("image/fitContent", "Fit Diagram to View (F)", proc() = fitDiagram())
  let btnZoomOut = h("button", "diag-btn compact", "−")
  btnZoomOut.setAttribute("title", "Zoom Out (-)")
  btnZoomOut.onClick(proc() = ds.g.zoomOut(); updateZoomLabel())
  ds.zoomLabel = h("button", "diag-btn compact", "100%")
  ds.zoomLabel.setAttribute("title", "Reset Zoom 100% (0)")
  ds.zoomLabel.onClick(proc() = ds.g.zoomActual(); updateZoomLabel())
  let btnZoomIn = h("button", "diag-btn compact", "+")
  btnZoomIn.setAttribute("title", "Zoom In (+)")
  btnZoomIn.onClick(proc() = ds.g.zoomIn(); updateZoomLabel())
  let btnRefresh = iconBtn("general/refresh", "Refresh Web Routes", proc() = rebuildScene(fitAfter = false))

  let btnExport = h("button", "diag-btn", "Export ▾")
  btnExport.setAttribute("title", "Export Web Routes Diagram (.svg / .png)")
  btnExport.onClick(proc() =
    let p = newListPopup("menu")
    p.setItems(@[
      PopupItem(text: "Export .svg (Vector Diagram)", key: "svg"),
      PopupItem(text: "Export .png (2x Image)", key: "png")
    ])
    p.onPick = proc(it: PopupItem, how: string) =
      p.close()
      case it.key
      of "svg": exportSvg()
      of "png": exportPng()
      else: discard
    let r = btnExport.rect
    p.place(r.left, r.bottom + 4))

  let searchWrap = div0("diag-search")
  searchWrap.appendChild(icon("general/search", "ic"))
  ds.searchInput = h("input", "diag-search-input")
  ds.searchInput.setAttribute("placeholder", "Filter / find route, page, client…")
  ds.searchInput.setAttribute("spellcheck", "false")
  ds.searchInput.on("input", proc(e: Event) =
    ds.searchQuery = ds.searchInput.value.strip
    ds.searchMatches.setLen(0)
    ds.searchIdx = 0
    if ds.searchQuery.len > 0:
      for id, t in ds.targets.pairs:
        if fuzzyMatch(ds.searchQuery, t.name).ok or fuzzyMatch(ds.searchQuery, t.path).ok:
          ds.searchMatches.add id
      ds.searchMatches.sort()
    applySelectionHighlight())
  ds.searchInput.on("keydown", proc(e: Event) =
    if e.key == "Enter" and ds.searchMatches.len > 0:
      e.preventDefault()
      let id = ds.searchMatches[ds.searchIdx mod ds.searchMatches.len]
      inc ds.searchIdx
      panToItem(id)
    elif e.key == "Escape":
      ds.searchInput.value = ""
      ds.searchQuery = ""
      ds.searchMatches.setLen(0)
      applySelectionHighlight()
      ds.scroller.focus(preventScroll = true))
  searchWrap.appendChild(ds.searchInput)

  let btnPages = h("button", "diag-btn accent")
  btnPages.appendChild(icon("toolwindows/pages", "ic"))
  btnPages.appendChild(span("", "Pages & Posts"))
  btnPages.setAttribute("title", "Open Pages & Posts tool window (Alt+Shift+P)")
  btnPages.onClick(proc() = discard runById("toolwindow.pages"))

  ds.toolbar.kids(seg, div0("diag-sep"), btnPages, ds.btnScope, div0("diag-sep"),
                  ds.btnDir, btnLayout, btnFit, btnZoomOut, ds.zoomLabel, btnZoomIn,
                  div0("diag-sep"), btnRefresh, searchWrap, div0("diag-fill"), btnExport)

  ds.filterBar = div0("diag-filters")
  proc addChip(key, label: string) =
    let k = key
    let b = h("button", "diag-chip", label)
    b.onClick(proc() =
      case k
      of "wpages": ds.showWebPages = not ds.showWebPages
      of "wrest": ds.showWebRest = not ds.showWebRest
      of "wxhr": ds.showWebXhr = not ds.showWebXhr
      of "wwrite": ds.showWebWrite = not ds.showWebWrite
      of "wread": ds.showWebRead = not ds.showWebRead
      of "wgroup": ds.showWebGrouped = not ds.showWebGrouped
      else: discard
      syncToolbar()
      rebuildScene(fitAfter = false))
    ds.filterChips.add (k, b)
    ds.filterBar.appendChild(b)
  addChip("wgroup", "Group Blueprints")
  addChip("wpages", "Pages")
  addChip("wrest", "REST / fetch")
  addChip("wxhr", "XHR")
  addChip("wread", "GET")
  addChip("wwrite", "POST / Write")
  ds.statusSpan = span("diag-status")
  ds.filterBar.appendChild(ds.statusSpan)

  ds.scroller = div0("diag-canvas-wrap")
  ds.scroller.setAttribute("tabindex", "0")
  ds.spacer = div0("diag-spacer")
  ds.baseCanvas = createElement("canvas")
  ds.baseCanvas.className = "diag-base-canvas"
  ds.baseCanvas.setAttribute("aria-label", "Web Routes Diagram")
  ds.overlayCanvas = createElement("canvas")
  ds.overlayCanvas.className = "diag-overlay-canvas"
  ds.overlayCanvas.setAttribute("aria-label", "Diagram interactions")
  ds.scroller.kids(ds.spacer, ds.baseCanvas, ds.overlayCanvas)
  ds.baseCtx = ds.baseCanvas.context2d(alpha = false)
  ds.overlayCtx = ds.overlayCanvas.context2d(alpha = true)

  let floatNav = div0("diag-float-nav")
  let fnOut = h("button", "diag-float-btn", "−")
  fnOut.setAttribute("title", "Zoom Out")
  fnOut.onClick(proc() = ds.g.zoomOut(); updateZoomLabel())
  let fnFit = h("button", "diag-float-btn", "Fit")
  fnFit.setAttribute("title", "Fit Diagram to View")
  fnFit.onClick(proc() = fitDiagram())
  let fnIn = h("button", "diag-float-btn", "+")
  fnIn.setAttribute("title", "Zoom In")
  fnIn.onClick(proc() = ds.g.zoomIn(); updateZoomLabel())
  floatNav.kids(fnOut, fnFit, fnIn)

  ds.root.kids(ds.toolbar, ds.filterBar, ds.scroller, floatNav)
  ds.host.appendChild(ds.root)

  ds.g = newGraph()
  ds.g.readOnly = true
  ds.g.pageMargin = 400.0
  viewMetricsHook = diagramMetrics
  setScrollHook = proc(left, top: float64) =
    if left == left: ds.scroller.setProp("scrollLeft", left)
    if top == top: ds.scroller.setProp("scrollTop", top)
  var hooks: GraphHooks
  hooks.render = paintDiagramFrame
  hooks.spacer = proc(w, h: float64) =
    ds.spacer.style("width", $int(round(w)) & "px")
    ds.spacer.style("height", $int(round(h)) & "px")
  hooks.overlay = proc(ctx: Ctx) = replay(ds.overlayCtx, addr ctx.buf)
  hooks.cursor = proc(c: string) = ds.overlayCanvas.style("cursor", c)
  hooks.emit = proc(name: string, data: Val) =
    if name == "selectionchange": applySelectionHighlight()
    elif name == "zoomchange": updateZoomLabel()
  ds.g.hooks = hooks
  ds.g.start()
  ds.overlayCanvas.style("cursor", "grab")

  proc cancelLongPress() =
    if ds.longPressTimer != 0:
      clearTimeout(ds.longPressTimer)
      ds.longPressTimer = 0

  proc clickableHitId(e: Event): string =
    let hit = ds.g.hitTest(ds.g.eventWorld(screenPt(e)))
    if hit != nil and not hit.tr("container"): itemId(hit) else: ""

  proc updateHoverCursor(e: Event) =
    let hid = clickableHitId(e)
    ds.g.hoverId = hid
    ds.overlayCanvas.style("cursor", if hid.len > 0: "pointer" else: "grab")

  proc pinchMetrics(): (float64, float64, float64) =
    var pts: seq[(float64, float64)]
    for _, p in ds.activePtrs.pairs: pts.add p
    if pts.len < 2: return (0.0, 0.0, 0.0)
    let dx = pts[1][0] - pts[0][0]
    let dy = pts[1][1] - pts[0][1]
    (max(1.0, hypot(dx, dy)), (pts[0][0] + pts[1][0]) * 0.5, (pts[0][1] + pts[1][1]) * 0.5)

  proc endPan(e: Event, allowClick: bool) =
    cancelLongPress()
    let isTouch = e.pointerType == "touch"
    if isTouch:
      let pid = int(e.pointerId)
      if ds.activePtrs.hasKey(pid): ds.activePtrs.del(pid)
      if ds.pinchActive:
        if ds.activePtrs.len < 2: ds.pinchActive = false
        ds.panActive = false
        ds.panMoved = false
        try: ds.overlayCanvas.call("releasePointerCapture", e.pointerId)
        except CatchableError: discard
        e.preventDefault()
        return
    if not ds.panActive: return
    let moved = ds.panMoved
    let hid = ds.panDownHitId
    let shift = ds.panShift
    ds.panActive = false
    ds.panMoved = false
    ds.panDownHitId = ""
    try: ds.overlayCanvas.call("releasePointerCapture", e.pointerId)
    except CatchableError: discard
    if allowClick and not moved and (isTouch or e.button == 0):
      if isTouch:
        let t = now()
        if t - ds.lastTapAt < 400.0 and abs(e.clientX - ds.lastTapX) < 28.0 and abs(e.clientY - ds.lastTapY) < 28.0:
          ds.lastTapAt = 0.0
          if hid.len > 0 and hid == ds.lastTapHitId and ds.targets.hasKey(hid):
            let tgt = ds.targets[hid]
            if openFile != nil:
              openFile(tgt.path, tgt.line, tgt.col, true)
              e.preventDefault()
              return
          elif hid.len == 0 and ds.lastTapHitId.len == 0:
            fitDiagram()
            e.preventDefault()
            return
        else:
          ds.lastTapAt = t; ds.lastTapX = e.clientX; ds.lastTapY = e.clientY; ds.lastTapHitId = hid
      if hid.len > 0:
        if shift: ds.g.toggleSelection(hid)
        else: ds.g.setSelection(@[hid], exact = true)
      elif not shift:
        ds.g.setSelection(@[], exact = true)
      applySelectionHighlight()
    if not isTouch: updateHoverCursor(e)
    e.preventDefault()

  ds.scroller.on("scroll", proc(e: Event) = ds.g.render(true), passive = true)
  ds.overlayCanvas.on("pointerdown", proc(e: Event) =
    let isTouch = e.pointerType == "touch"
    if not isTouch and e.button != 0 and e.button != 1: return
    ds.scroller.focus(preventScroll = true)
    try: ds.overlayCanvas.call("setPointerCapture", e.pointerId)
    except CatchableError: discard
    if isTouch:
      ds.activePtrs[int(e.pointerId)] = (e.clientX, e.clientY)
      if ds.activePtrs.len >= 2:
        cancelLongPress()
        ds.panActive = false
        ds.panMoved = false
        ds.pinchActive = true
        let (dist, _, _) = pinchMetrics()
        ds.pinchStartDist = dist
        ds.pinchStartZoom = ds.g.zoom
        e.preventDefault()
        return
      let cx = e.clientX; let cy = e.clientY
      cancelLongPress()
      ds.longPressTimer = setTimeout(550, proc() =
        ds.longPressTimer = 0
        if ds != nil and ds.panActive and not ds.panMoved and not ds.pinchActive:
          ds.panActive = false
          openDiagramContextMenuAt(cx, cy))
    ds.panActive = true
    ds.panMoved = false
    ds.panStartX = e.clientX
    ds.panStartY = e.clientY
    ds.panScrollLeft = ds.scroller.getNum("scrollLeft")
    ds.panScrollTop = ds.scroller.getNum("scrollTop")
    ds.panShift = e.shiftKey
    ds.panDownHitId = if isTouch or e.button == 0: clickableHitId(e) else: ""
    if not isTouch and e.button == 1: ds.overlayCanvas.style("cursor", "grabbing")
    e.preventDefault())
  ds.overlayCanvas.on("pointermove", proc(e: Event) =
    let isTouch = e.pointerType == "touch"
    if isTouch and ds.activePtrs.hasKey(int(e.pointerId)):
      ds.activePtrs[int(e.pointerId)] = (e.clientX, e.clientY)
      if ds.pinchActive and ds.activePtrs.len >= 2:
        let (dist, mx, my) = pinchMetrics()
        let r = rect(ds.scroller)
        let targetZoom = geometry.clamp(ds.pinchStartZoom * (dist / max(1.0, ds.pinchStartDist)), 0.15, 3.0)
        ds.g.setZoom(targetZoom, true, mx - r.left, my - r.top)
        updateZoomLabel()
        e.preventDefault()
        return
    if ds.panActive:
      let dx = e.clientX - ds.panStartX
      let dy = e.clientY - ds.panStartY
      if not ds.panMoved and (dx * dx + dy * dy) >= 25.0:
        ds.panMoved = true
        cancelLongPress()
        if not isTouch: ds.overlayCanvas.style("cursor", "grabbing")
      if ds.panMoved:
        ds.scroller.setProp("scrollLeft", max(0.0, ds.panScrollLeft - dx))
        ds.scroller.setProp("scrollTop", max(0.0, ds.panScrollTop - dy))
        ds.g.render(true)
        e.preventDefault()
    elif not isTouch:
      updateHoverCursor(e))
  ds.overlayCanvas.on("pointerleave", proc(e: Event) =
    if not ds.panActive:
      ds.g.hoverId = ""
      ds.overlayCanvas.style("cursor", "grab"))
  ds.overlayCanvas.on("pointerup", proc(e: Event) = endPan(e, true))
  ds.overlayCanvas.on("pointercancel", proc(e: Event) = endPan(e, false))
  ds.overlayCanvas.on("dblclick", proc(e: Event) =
    e.preventDefault()
    let hit = ds.g.hitTest(ds.g.eventWorld(screenPt(e)))
    if hit != nil and not hit.eqs("type", "edge") and ds.targets.hasKey(itemId(hit)):
      let tgt = ds.targets[itemId(hit)]
      if openFile != nil: openFile(tgt.path, tgt.line, tgt.col, true)
    else:
      fitDiagram())
  ds.overlayCanvas.on("contextmenu", openDiagramContextMenu)
  ds.scroller.on("wheel", proc(e: Event) =
    if e.ctrlKey or e.metaKey or e.altKey:
      let sp = screenPt(e)
      ds.g.setZoom(ds.g.zoom * (if e.deltaY < 0: 1.12 else: 1.0 / 1.12), true, sp.x, sp.y)
      updateZoomLabel()
      e.preventDefault(), passive = false)
  ds.scroller.on("keydown", proc(e: Event) =
    if e.ctrlKey or e.metaKey or e.altKey: return
    case e.key
    of "+", "=": ds.g.zoomIn(); updateZoomLabel(); e.preventDefault()
    of "-", "_": ds.g.zoomOut(); updateZoomLabel(); e.preventDefault()
    of "0": ds.g.zoomActual(); updateZoomLabel(); e.preventDefault()
    of "f", "F": fitDiagram(); e.preventDefault()
    of "Escape":
      ds.g.setSelection(@[], exact = true)
      applySelectionHighlight()
      e.preventDefault()
    of "Enter":
      for id in ds.g.selection:
        if ds.targets.hasKey(id):
          let tgt = ds.targets[id]
          if openFile != nil:
            openFile(tgt.path, tgt.line, tgt.col, true)
            e.preventDefault()
            break
    of "ArrowLeft":
      ds.scroller.setProp("scrollLeft", max(0.0, ds.scroller.getNum("scrollLeft") - 64.0))
      ds.g.render(true); e.preventDefault()
    of "ArrowRight":
      ds.scroller.setProp("scrollLeft", ds.scroller.getNum("scrollLeft") + 64.0)
      ds.g.render(true); e.preventDefault()
    of "ArrowUp":
      ds.scroller.setProp("scrollTop", max(0.0, ds.scroller.getNum("scrollTop") - 64.0))
      ds.g.render(true); e.preventDefault()
    of "ArrowDown":
      ds.scroller.setProp("scrollTop", ds.scroller.getNum("scrollTop") + 64.0)
      ds.g.render(true); e.preventDefault()
    else: discard)
  let observer = construct("ResizeObserver", callback(proc(e: Event) =
    if ds != nil and ds.visible:
      if ds.needsFitOnResize:
        let m = diagramMetrics()
        if m.clientWidth > 20.0 and m.clientHeight > 20.0:
          fitDiagram()
          return
      ds.g.updateWorldSize()
      ds.g.render(true)))
  if not observer.isNil: observer.call("observe", ds.scroller)
  syncToolbar()

# --------------------------------------------------------- public API --

proc parseDiagramUrl(url: string) =
  if url == ds.lastTabPath and not ds.dirty: return
  ds.lastTabPath = url
  let rest = if url.startsWith("diagram://"): url[10 .. ^1] else: "routes"
  if rest.startsWith("file/"):
    ds.scopeKind = "file"; ds.scopePath = rest[5 .. ^1]
  elif rest.startsWith("dir/"):
    ds.scopeKind = "dir"; ds.scopePath = rest[4 .. ^1]
  else:
    ds.scopeKind = "project"; ds.scopePath = ""

proc showDiagram*(url: string) =
  if ds == nil: return
  buildDiagramDom()
  let prevUrl = ds.lastTabPath
  parseDiagramUrl(url)
  ds.visible = true
  syncToolbar()
  if prevUrl != url or ds.dirty or ds.g.items.len == 0:
    rebuildScene(fitAfter = true)
  else:
    ds.g.updateWorldSize()
    ds.g.render(true)
    updateStatusLabel()
  ds.scroller.focus(preventScroll = true)

proc hideDiagram*() =
  if ds != nil: ds.visible = false

proc scheduleDiagramRefresh*() =
  if ds == nil: return
  ds.dirty = true
  if not ds.visible: return
  if ds.refreshTimer != 0: clearTimeout(ds.refreshTimer)
  ds.refreshTimer = setTimeout(350, proc() =
    ds.refreshTimer = 0
    if ds != nil and ds.visible and ds.dirty: rebuildScene(fitAfter = false))

proc applyDiagramTheme*() =
  if ds == nil or not ds.built: return
  if ds.visible: rebuildScene(fitAfter = false)
  else: ds.dirty = true

proc focusDiagramSearch*(): bool =
  if ds == nil or not ds.visible or ds.searchInput.isNil: return false
  ds.searchInput.focus()
  ds.searchInput.call("select")
  true

proc resetDiagram*() =
  if ds == nil: return
  ds.scopeKind = "project"
  ds.scopePath = ""
  ds.searchQuery = ""
  ds.searchMatches.setLen(0)
  ds.searchIdx = 0
  ds.lastTabPath = ""
  ds.dirty = true
  ds.panActive = false
  ds.panMoved = false
  ds.pinchActive = false
  ds.activePtrs.clear()
  if ds.longPressTimer != 0: clearTimeout(ds.longPressTimer); ds.longPressTimer = 0
  if not ds.searchInput.isNil: ds.searchInput.value = ""
  if ds.g != nil: ds.g.setSelection(@[], exact = true)

proc initDiagram*(host: Node) =
  let initPortrait = window.getNum("innerWidth") <= 640 and window.getNum("innerWidth") < window.getNum("innerHeight")
  ds = DiagramState(
    host: host,
    direction: (if initPortrait: "TB" else: "LR"),
    scopeKind: "project",
    showWebPages: true,
    showWebRest: true,
    showWebXhr: true,
    showWebWrite: true,
    showWebRead: true,
    showWebGrouped: true,
    dirty: true,
    targets: initTable[string, NodeTarget]()
  )
  showDiagramHook = showDiagram
  hideDiagramHook = hideDiagram
  refreshDiagramHook = scheduleDiagramRefresh
  diagramThemeHook = applyDiagramTheme
  diagramFocusSearchHook = focusDiagramSearch
  diagramStatusHook = diagramStatusText
  resetDiagramHook = resetDiagram
