## Aesthetic obstacle-avoiding orthogonal edge router for Nim Architecture Diagrams.
##
## Pure Nim (zero DOM/JS imports) so both native `core_test` and `ide.wasm` share
## the exact same routing geometry:
##   1. Angle-ordered port spreading along every node side (zero local crossings,
##      zero stacked ports).
##   2. Adaptive orthogonal visibility grid built from obstacle cushions, open
##      corridor centerlines (multi-track in wide gutters), and exact port stubs.
##   3. Congestion- and crossing-aware A* pathfinding that strictly avoids cutting
##      through any card interior.
##   4. Interval-colored parallel channel/track separation so co-corridor runs
##      fan into evenly spaced subway-map lanes instead of overlapping.
##   5. Collision-free edge label placement avoiding cards, bends, and other labels.

import std/[math, algorithm, tables, strutils]

type
  RouterPt* = object
    x*, y*: float64

  RouterRect* = object
    id*: string
    x*, y*, w*, h*: float64

  RouterEdgeIn* = object
    id*, srcId*, dstId*: string
    srcSide*, dstSide*: string
    label*: string

  RouterEdgeOut* = object
    id*: string
    srcSide*, dstSide*: string
    srcFrac*, dstFrac*: float64
    points*: seq[RouterPt]
    hasLabel*: bool
    labelPos*: RouterPt

  PortAttach = object
    edgeIdx: int
    isSrc: bool
    angle: float64

  HeapNode = object
    f: float64
    state: int

  TrackSeg = object
    edgeIdx: int
    segIdx: int
    coord: float64       ## x for vertical, y for horizontal
    lo, hi: float64      ## y-interval for vertical, x-interval for horizontal
    enterDir: int        ## -1 or +1 direction approaching this segment
    exitDir: int         ## -1 or +1 direction leaving this segment

  LabelBox = object
    x0, y0, x1, y1: float64

const
  Eps = 0.05
  HardMargin = 2.0
  SoftPad = 12.0
  BendCost = 48.0
  OverlapBaseCost = 220.0
  OverlapLenFactor = 1.9
  CrossCost = 38.0
  CushionCost = 140.0
  HardBlockCost = 120000.0

proc rpt(x, y: float64): RouterPt {.inline.} = RouterPt(x: x, y: y)

proc sideVec(side: string): (float64, float64) {.inline.} =
  case side
  of "east": (1.0, 0.0)
  of "west": (-1.0, 0.0)
  of "south": (0.0, 1.0)
  else: (0.0, -1.0)

proc sideIsHoriz(side: string): bool {.inline.} =
  side == "east" or side == "west"

proc rectCenter(r: RouterRect): RouterPt {.inline.} =
  rpt(r.x + r.w * 0.5, r.y + r.h * 0.5)

proc portPoint*(r: RouterRect, side: string, frac: float64): RouterPt {.inline.} =
  case side
  of "east": rpt(r.x + r.w, r.y + r.h * frac)
  of "west": rpt(r.x, r.y + r.h * frac)
  of "south": rpt(r.x + r.w * frac, r.y + r.h)
  else: rpt(r.x + r.w * frac, r.y)

proc simplifyPolyline*(pts: openArray[RouterPt]): seq[RouterPt] =
  for p in pts:
    if result.len == 0 or abs(result[^1].x - p.x) > Eps or abs(result[^1].y - p.y) > Eps:
      result.add p
  var j = result.len - 2
  while j > 0:
    let a = result[j - 1]
    let b = result[j]
    let c = result[j + 1]
    if (abs(a.x - b.x) <= Eps and abs(b.x - c.x) <= Eps) or
       (abs(a.y - b.y) <= Eps and abs(b.y - c.y) <= Eps):
      result.delete(j)
    dec j

# --------------------------------------------------------- binary min-heap --

proc heapPush(h: var seq[HeapNode], item: HeapNode) =
  h.add item
  var i = h.len - 1
  while i > 0:
    let p = (i - 1) shr 1
    if h[p].f <= h[i].f: break
    swap(h[p], h[i])
    i = p

proc heapPop(h: var seq[HeapNode]): HeapNode =
  result = h[0]
  let last = h.pop()
  if h.len > 0:
    h[0] = last
    var i = 0
    while true:
      let l = (i shl 1) + 1
      if l >= h.len: break
      let r = l + 1
      var smallest = l
      if r < h.len and h[r].f < h[l].f: smallest = r
      if h[i].f <= h[smallest].f: break
      swap(h[i], h[smallest])
      i = smallest

# -------------------------------------------------- geometry & collisions --

proc segHitsRect*(a, b: RouterPt, r: RouterRect, margin = 0.0): bool =
  ## True if axis-aligned (or general) segment a-b enters rect r expanded by margin.
  let rx0 = r.x - margin
  let ry0 = r.y - margin
  let rx1 = r.x + r.w + margin
  let ry1 = r.y + r.h + margin
  let x0 = min(a.x, b.x)
  let x1 = max(a.x, b.x)
  let y0 = min(a.y, b.y)
  let y1 = max(a.y, b.y)
  if x1 <= rx0 + Eps or x0 >= rx1 - Eps or y1 <= ry0 + Eps or y0 >= ry1 - Eps:
    return false
  # Axis-aligned fast path (always true for orthogonal segments).
  if abs(a.x - b.x) <= Eps or abs(a.y - b.y) <= Eps:
    return true
  # Liang-Barsky fallback for diagonal segments.
  let dx = b.x - a.x
  let dy = b.y - a.y
  var t0 = 0.0
  var t1 = 1.0
  for (p, q) in [(-dx, a.x - rx0), (dx, rx1 - a.x), (-dy, a.y - ry0), (dy, ry1 - a.y)]:
    if abs(p) <= 1e-9:
      if q < 0: return false
    else:
      let t = q / p
      if p < 0:
        if t > t1: return false
        if t > t0: t0 = t
      else:
        if t < t0: return false
        if t < t1: t1 = t
  t0 <= t1

proc boxOverlapsRect(b: LabelBox, r: RouterRect, margin: float64): bool {.inline.} =
  b.x1 > r.x - margin and b.x0 < r.x + r.w + margin and
  b.y1 > r.y - margin and b.y0 < r.y + r.h + margin

proc boxOverlapsBox(a, b: LabelBox, margin: float64): bool {.inline.} =
  a.x1 > b.x0 - margin and a.x0 < b.x1 + margin and
  a.y1 > b.y0 - margin and a.y0 < b.y1 + margin

proc segHitsBox(a, b: RouterPt, box: LabelBox): bool {.inline.} =
  let r = RouterRect(x: box.x0, y: box.y0, w: box.x1 - box.x0, h: box.y1 - box.y0)
  segHitsRect(a, b, r, 2.0)

proc countInteriorNodeIntersections*(pts: openArray[RouterPt], obstacles: openArray[RouterRect]): int =
  ## Counts how many non-terminal segments cut through the strict interior of any card.
  if pts.len < 2: return 0
  for i in 0 ..< pts.len - 1:
    for r in obstacles:
      # Shrink by 1.5px so exact port touches on a card border are never counted.
      if segHitsRect(pts[i], pts[i + 1], r, -1.5):
        inc result

# ------------------------------------------------------ port assignment --

proc sideAngle(selfRect, otherRect: RouterRect, side: string): float64 =
  let sc = rectCenter(selfRect)
  let oc = rectCenter(otherRect)
  let dx = oc.x - sc.x
  let dy = oc.y - sc.y
  case side
  of "east": arctan2(dy, max(24.0, dx))
  of "west": arctan2(dy, max(24.0, -dx))
  of "south": arctan2(dx, max(24.0, dy))
  else: arctan2(dx, max(24.0, -dy))

proc assignPorts(rects: seq[RouterRect], rectById: Table[string, int],
                 edges: seq[RouterEdgeIn], outs: var seq[RouterEdgeOut]) =
  var buckets = initTable[string, seq[PortAttach]]()
  for i, e in edges:
    if not rectById.hasKey(e.srcId) or not rectById.hasKey(e.dstId): continue
    let sr = rects[rectById[e.srcId]]
    let dr = rects[rectById[e.dstId]]
    let sSide = if e.srcSide.len > 0: e.srcSide else: "east"
    let tSide = if e.dstSide.len > 0: e.dstSide else: "west"
    outs[i].srcSide = sSide
    outs[i].dstSide = tSide
    outs[i].srcFrac = 0.5
    outs[i].dstFrac = 0.5
    buckets.mgetOrPut(e.srcId & "|" & sSide, newSeq[PortAttach]()).add(
      PortAttach(edgeIdx: i, isSrc: true, angle: sideAngle(sr, dr, sSide)))
    buckets.mgetOrPut(e.dstId & "|" & tSide, newSeq[PortAttach]()).add(
      PortAttach(edgeIdx: i, isSrc: false, angle: sideAngle(dr, sr, tSide)))

  for key, list in buckets.mpairs:
    if list.len <= 1: continue
    # Sort by angle so rays fan out monotonically without local crossings;
    # deterministic tie-break by edgeIdx keeps parallel pairs aligned on both ends.
    list.sort(proc(a, b: PortAttach): int =
      let da = a.angle - b.angle
      if abs(da) > 1e-4: (if da < 0: -1 else: 1)
      else: cmp(a.edgeIdx, b.edgeIdx))
    let sep = key.find('|')
    let nid = if sep >= 0: key[0 ..< sep] else: key
    let side = if sep >= 0: key[sep + 1 .. ^1] else: "east"
    let r = rects[rectById[nid]]
    let sideLen = if sideIsHoriz(side): r.h else: r.w
    # Keep a clean corner margin and comfortable ~14-26px port spacing.
    let minInset = if sideLen > 0.0: min(0.20, max(0.10, 12.0 / sideLen)) else: 0.16
    let maxSpan = max(0.08, 1.0 - 2.0 * minInset)
    let idealPx = min(26.0, max(12.0, sideLen * 0.15))
    let span = if sideLen > 0.0: min(maxSpan, float64(list.len - 1) * idealPx / sideLen) else: maxSpan
    let lo = 0.5 - span * 0.5
    for k, att in list:
      let frac = lo + span * (float64(k) / float64(list.len - 1))
      if att.isSrc: outs[att.edgeIdx].srcFrac = frac
      else: outs[att.edgeIdx].dstFrac = frac

proc computeStubLen(p: RouterPt, side: string, ownIdx: int, rects: seq[RouterRect]): float64 =
  result = 18.0
  let (vx, vy) = sideVec(side)
  for i, r in rects:
    if i == ownIdx: continue
    if vx > 0.5:
      if p.y >= r.y - 4.0 and p.y <= r.y + r.h + 4.0 and r.x >= p.x - 1.0:
        result = min(result, max(5.0, (r.x - p.x) * 0.45))
    elif vx < -0.5:
      if p.y >= r.y - 4.0 and p.y <= r.y + r.h + 4.0 and r.x + r.w <= p.x + 1.0:
        result = min(result, max(5.0, (p.x - (r.x + r.w)) * 0.45))
    elif vy > 0.5:
      if p.x >= r.x - 4.0 and p.x <= r.x + r.w + 4.0 and r.y >= p.y - 1.0:
        result = min(result, max(5.0, (r.y - p.y) * 0.45))
    else:
      if p.x >= r.x - 4.0 and p.x <= r.x + r.w + 4.0 and r.y + r.h <= p.y + 1.0:
        result = min(result, max(5.0, (p.y - (r.y + r.h)) * 0.45))

# ------------------------------------------------------ visibility grid --

proc buildAxis(pinned: seq[float64], extras: seq[float64], maxCount: int): seq[float64] =
  var p = pinned
  p.sort()
  for v in p:
    if result.len == 0 or abs(v - result[^1]) >= 0.75:
      result.add v
  var ex = extras
  ex.sort()
  var minGap = 6.0
  while true:
    var cand = result
    for v in ex:
      var close = false
      for k in cand:
        if abs(v - k) < minGap: close = true; break
      if not close: cand.add v
    if cand.len <= maxCount or minGap >= 28.0:
      cand.sort()
      return cand
    minGap *= 1.45

proc nearestIdx(vals: seq[float64], target: float64): int =
  var lo = 0
  var hi = vals.len - 1
  while lo < hi:
    let mid = (lo + hi) shr 1
    if vals[mid] < target: lo = mid + 1
    else: hi = mid
  if lo > 0 and abs(vals[lo - 1] - target) < abs(vals[lo] - target): lo - 1 else: lo

proc buildGridCoords(rects: seq[RouterRect], stubs: seq[RouterPt]): (seq[float64], seq[float64]) =
  var pinX, pinY: seq[float64]
  var extX, extY: seq[float64]
  for s in stubs:
    pinX.add s.x
    pinY.add s.y
  var minX = 1e18
  var minY = 1e18
  var maxX = -1e18
  var maxY = -1e18
  var xBounds, yBounds: seq[float64]
  for r in rects:
    minX = min(minX, r.x); minY = min(minY, r.y)
    maxX = max(maxX, r.x + r.w); maxY = max(maxY, r.y + r.h)
    xBounds.add r.x; xBounds.add r.x + r.w
    yBounds.add r.y; yBounds.add r.y + r.h
    extX.add r.x - SoftPad - 2.0
    extX.add r.x + r.w + SoftPad + 2.0
    extY.add r.y - SoftPad - 2.0
    extY.add r.y + r.h + SoftPad + 2.0
  if rects.len > 0:
    for off in [24.0, 48.0]:
      extX.add minX - off; extX.add maxX + off
      extY.add minY - off; extY.add maxY + off
  # Add open corridor centerlines (plus 1/3 and 2/3 tracks in wide rank gutters).
  xBounds.sort()
  for i in 0 ..< xBounds.len - 1:
    let gap = xBounds[i + 1] - xBounds[i]
    if gap >= 14.0:
      extX.add (xBounds[i] + xBounds[i + 1]) * 0.5
      if gap >= 72.0:
        extX.add xBounds[i] + gap * 0.32
        extX.add xBounds[i] + gap * 0.68
  yBounds.sort()
  for i in 0 ..< yBounds.len - 1:
    let gap = yBounds[i + 1] - yBounds[i]
    if gap >= 14.0:
      extY.add (yBounds[i] + yBounds[i + 1]) * 0.5
      if gap >= 72.0:
        extY.add yBounds[i] + gap * 0.32
        extY.add yBounds[i] + gap * 0.68
  (buildAxis(pinX, extX, 110), buildAxis(pinY, extY, 110))

# ----------------------------------------------- channel track separation --

proc separateChannelSegments(polylines: var seq[seq[RouterPt]], rects: seq[RouterRect], vertical: bool) =
  ## Detects interior collinear segments sharing the same corridor and assigns
  ## them evenly spaced parallel lanes (interval graph coloring) within the
  ## obstacle-free gutter width.
  var segs: seq[TrackSeg]
  for ei, pts in polylines:
    if pts.len < 4: continue
    # Interior segments only (1 .. pts.len - 3) so both ends are flanked by
    # perpendicular segments and ports never detach.
    for i in 1 .. pts.len - 3:
      let a = pts[i]
      let b = pts[i + 1]
      if vertical:
        if abs(a.x - b.x) <= Eps and abs(a.y - b.y) > 4.0:
          let prev = pts[i - 1]
          let next = pts[i + 2]
          let eDir = if a.x > prev.x: 1 elif a.x < prev.x: -1 else: 0
          let xDir = if next.x > b.x: 1 elif next.x < b.x: -1 else: 0
          segs.add TrackSeg(edgeIdx: ei, segIdx: i, coord: a.x,
                            lo: min(a.y, b.y), hi: max(a.y, b.y),
                            enterDir: eDir, exitDir: xDir)
      else:
        if abs(a.y - b.y) <= Eps and abs(a.x - b.x) > 4.0:
          let prev = pts[i - 1]
          let next = pts[i + 2]
          let eDir = if a.y > prev.y: 1 elif a.y < prev.y: -1 else: 0
          let xDir = if next.y > b.y: 1 elif next.y < b.y: -1 else: 0
          segs.add TrackSeg(edgeIdx: ei, segIdx: i, coord: a.y,
                            lo: min(a.x, b.x), hi: max(a.x, b.x),
                            enterDir: eDir, exitDir: xDir)
  if segs.len < 2: return

  # Cluster segments sharing nearly the same coordinate (<= 7px) AND overlapping spans.
  var visited = newSeq[bool](segs.len)
  for start in 0 ..< segs.len:
    if visited[start]: continue
    var cluster = @[start]
    visited[start] = true
    var qi = 0
    while qi < cluster.len:
      let cur = segs[cluster[qi]]
      inc qi
      for j in 0 ..< segs.len:
        if visited[j]: continue
        let o = segs[j]
        if abs(o.coord - cur.coord) <= 7.0 and o.lo <= cur.hi + 6.0 and cur.lo <= o.hi + 6.0:
          visited[j] = true
          cluster.add j
    if cluster.len < 2: continue

    # Compute combined channel bounds and safe obstacle-free corridor.
    var spanLo = 1e18
    var spanHi = -1e18
    var avgC = 0.0
    for idx in cluster:
      spanLo = min(spanLo, segs[idx].lo)
      spanHi = max(spanHi, segs[idx].hi)
      avgC += segs[idx].coord
    avgC /= float64(cluster.len)

    var freeLo = avgC - 48.0
    var freeHi = avgC + 48.0
    for r in rects:
      if vertical:
        if r.y - 4.0 <= spanHi and r.y + r.h + 4.0 >= spanLo:
          if r.x + r.w <= avgC + 2.0:
            freeLo = max(freeLo, r.x + r.w + 8.0)
          if r.x >= avgC - 2.0:
            freeHi = min(freeHi, r.x - 8.0)
      else:
        if r.x - 4.0 <= spanHi and r.x + r.w + 4.0 >= spanLo:
          if r.y + r.h <= avgC + 2.0:
            freeLo = max(freeLo, r.y + r.h + 8.0)
          if r.y >= avgC - 2.0:
            freeHi = min(freeHi, r.y - 8.0)
    if freeHi - freeLo < 5.0: continue

    # Sort segments to minimize crossings when peeling off the corridor.
    cluster.sort(proc(a, b: int): int =
      let sa = segs[a]
      let sb = segs[b]
      let ka = (sa.enterDir + sa.exitDir, sa.lo, sa.hi, sa.edgeIdx)
      let kb = (sb.enterDir + sb.exitDir, sb.lo, sb.hi, sb.edgeIdx)
      cmp(ka, kb))

    # Greedy interval coloring so non-overlapping spans reuse the same track.
    var laneEnds: seq[seq[(float64, float64)]]
    var laneOf = newSeq[int](cluster.len)
    for ci, idx in cluster:
      let s = segs[idx]
      var placed = -1
      for li in 0 ..< laneEnds.len:
        var ok = true
        for (a, b) in laneEnds[li]:
          if s.lo <= b + 8.0 and a <= s.hi + 8.0:
            ok = false; break
        if ok: placed = li; break
      if placed < 0:
        placed = laneEnds.len
        laneEnds.add @[]
      laneEnds[placed].add (s.lo, s.hi)
      laneOf[ci] = placed

    let k = laneEnds.len
    if k < 2: continue
    let avail = freeHi - freeLo
    let step = min(11.0, avail / float64(k - 1))
    let totalW = step * float64(k - 1)
    let center = max(freeLo + totalW * 0.5, min(freeHi - totalW * 0.5, avgC))
    let origin = center - totalW * 0.5

    for ci, idx in cluster:
      let s = segs[idx]
      let targetC = origin + float64(laneOf[ci]) * step
      let ei = s.edgeIdx
      let si = s.segIdx
      var a = polylines[ei][si]
      var b = polylines[ei][si + 1]
      let prev = polylines[ei][si - 1]
      let next = polylines[ei][si + 2]
      var na = a
      var nb = b
      if vertical:
        na.x = targetC; nb.x = targetC
      else:
        na.y = targetC; nb.y = targetC
      # Verify shifted segment and both updated flanking segments stay obstacle-free
      # and never flip a terminal port stub backwards.
      var safe = true
      if vertical:
        if si == 1 and abs(a.x - prev.x) > Eps and (na.x - prev.x) * (a.x - prev.x) <= 0.0: safe = false
        if si + 1 == polylines[ei].len - 2 and abs(next.x - b.x) > Eps and (next.x - nb.x) * (next.x - b.x) <= 0.0: safe = false
      else:
        if si == 1 and abs(a.y - prev.y) > Eps and (na.y - prev.y) * (a.y - prev.y) <= 0.0: safe = false
        if si + 1 == polylines[ei].len - 2 and abs(next.y - b.y) > Eps and (next.y - nb.y) * (next.y - b.y) <= 0.0: safe = false
      if safe:
        for r in rects:
          if segHitsRect(na, nb, r, -1.0) or
             segHitsRect(prev, na, r, -1.0) or
             segHitsRect(nb, next, r, -1.0):
            safe = false; break
      if safe:
        polylines[ei][si] = na
        polylines[ei][si + 1] = nb

# -------------------------------------------- collision-free edge labels --

proc placeEdgeLabels(edges: seq[RouterEdgeIn], rects: seq[RouterRect], outs: var seq[RouterEdgeOut]) =
  var placed: seq[LabelBox]
  for ei, e in edges:
    if e.label.len == 0 or outs[ei].points.len < 2: continue
    let pts = outs[ei].points
    let lw = max(30.0, float64(e.label.len) * 6.8 + 14.0)
    let lh = 18.0
    var bestCost = 1e18
    var bestPt = pts[pts.len div 2]
    var totalLen = 0.0
    for i in 0 ..< pts.len - 1:
      totalLen += hypot(pts[i + 1].x - pts[i].x, pts[i + 1].y - pts[i].y)
    var runLen = 0.0
    for i in 0 ..< pts.len - 1:
      let a = pts[i]
      let b = pts[i + 1]
      let segLen = hypot(b.x - a.x, b.y - a.y)
      if segLen < 1.0: continue
      let isHoriz = abs(a.y - b.y) <= Eps
      for t in [0.5, 0.35, 0.65, 0.25, 0.75]:
        let px = a.x + (b.x - a.x) * t
        let py = a.y + (b.y - a.y) * t
        let dEnd = min(t, 1.0 - t) * segLen
        for off in [0.0, -11.0, 11.0]:
          let cx = if isHoriz: px else: px + off
          let cy = if isHoriz: py + off else: py
          let box = LabelBox(x0: cx - lw * 0.5, y0: cy - lh * 0.5, x1: cx + lw * 0.5, y1: cy + lh * 0.5)
          var cost = abs(off) * 3.0
          # Strongly avoid covering any node card.
          for r in rects:
            if boxOverlapsRect(box, r, 4.0):
              cost += 12000.0
            elif boxOverlapsRect(box, r, 10.0):
              cost += 160.0
          # Strongly avoid overlapping another placed label.
          for pb in placed:
            if boxOverlapsBox(box, pb, 4.0):
              cost += 6000.0
          # Prefer spots that do not sit on top of other edges.
          for oj in 0 ..< outs.len:
            if oj == ei: continue
            let opts = outs[oj].points
            for k in 0 ..< opts.len - 1:
              if segHitsBox(opts[k], opts[k + 1], box):
                cost += 380.0
                break
          # Avoid corners and terminal arrowheads.
          if dEnd < 16.0: cost += (16.0 - dEnd) * 14.0
          if segLen < 26.0: cost += 260.0
          # Slight preference for horizontal segments & closeness to overall midpoint.
          if not isHoriz: cost += 22.0
          let fracAlong = if totalLen > 1.0: (runLen + segLen * t) / totalLen else: 0.5
          cost += abs(fracAlong - 0.5) * 40.0
          if cost < bestCost:
            bestCost = cost
            bestPt = rpt(cx, cy)
      runLen += segLen
    outs[ei].hasLabel = true
    outs[ei].labelPos = bestPt
    placed.add LabelBox(x0: bestPt.x - lw * 0.5, y0: bestPt.y - lh * 0.5,
                        x1: bestPt.x + lw * 0.5, y1: bestPt.y + lh * 0.5)

# --------------------------------------------------------- main router --

proc routeOrthogonalEdges*(rects: seq[RouterRect], edges: seq[RouterEdgeIn]): seq[RouterEdgeOut] =
  ## Computes clean, obstacle-avoiding, channel-separated orthogonal routes
  ## with angle-ordered ports and collision-free label positions.
  result = newSeq[RouterEdgeOut](edges.len)
  for i, e in edges:
    result[i] = RouterEdgeOut(id: e.id, srcSide: e.srcSide, dstSide: e.dstSide, srcFrac: 0.5, dstFrac: 0.5)
  if edges.len == 0 or rects.len == 0: return

  var rectById = initTable[string, int]()
  for i, r in rects: rectById[r.id] = i

  # 1. Assign non-overlapping, angle-ordered ports along every card side.
  assignPorts(rects, rectById, edges, result)

  # 2. Compute exact port anchors and obstacle-safe terminal stubs.
  var srcPts = newSeq[RouterPt](edges.len)
  var dstPts = newSeq[RouterPt](edges.len)
  var srcStubs = newSeq[RouterPt](edges.len)
  var dstStubs = newSeq[RouterPt](edges.len)
  var validEdge = newSeq[bool](edges.len)
  var allStubs: seq[RouterPt]

  for i, e in edges:
    if not rectById.hasKey(e.srcId) or not rectById.hasKey(e.dstId) or e.srcId == e.dstId: continue
    let si = rectById[e.srcId]
    let di = rectById[e.dstId]
    let sp = portPoint(rects[si], result[i].srcSide, result[i].srcFrac)
    let dp = portPoint(rects[di], result[i].dstSide, result[i].dstFrac)
    let sLen = computeStubLen(sp, result[i].srcSide, si, rects)
    let dLen = computeStubLen(dp, result[i].dstSide, di, rects)
    let (svx, svy) = sideVec(result[i].srcSide)
    let (dvx, dvy) = sideVec(result[i].dstSide)
    let ss = rpt(sp.x + svx * sLen, sp.y + svy * sLen)
    let dsPt = rpt(dp.x + dvx * dLen, dp.y + dvy * dLen)
    srcPts[i] = sp; dstPts[i] = dp
    srcStubs[i] = ss; dstStubs[i] = dsPt
    validEdge[i] = true
    allStubs.add ss; allStubs.add dsPt

  # 3. Build adaptive orthogonal visibility grid.
  let (xs, ys) = buildGridCoords(rects, allStubs)
  let nx = xs.len
  let ny = ys.len
  if nx < 2 or ny < 2: return

  # Precompute obstacle cost per horizontal & vertical grid segment.
  # 0 = open corridor, 1 = soft cushion around card, 2 = hard interior block.
  var hTier = newSeq[uint8](ny * nx)
  var vTier = newSeq[uint8](ny * nx)
  for iy in 0 ..< ny:
    let y = ys[iy]
    for ix in 0 ..< nx - 1:
      let a = rpt(xs[ix], y)
      let b = rpt(xs[ix + 1], y)
      var tier = 0'u8
      for r in rects:
        if segHitsRect(a, b, r, HardMargin):
          tier = 2'u8; break
        elif tier == 0'u8 and segHitsRect(a, b, r, SoftPad):
          tier = 1'u8
      hTier[iy * nx + ix] = tier
  for iy in 0 ..< ny - 1:
    for ix in 0 ..< nx:
      let x = xs[ix]
      let a = rpt(x, ys[iy])
      let b = rpt(x, ys[iy + 1])
      var tier = 0'u8
      for r in rects:
        if segHitsRect(a, b, r, HardMargin):
          tier = 2'u8; break
        elif tier == 0'u8 and segHitsRect(a, b, r, SoftPad):
          tier = 1'u8
      vTier[iy * nx + ix] = tier

  # Route short local edges first so long skip-rank edges flow cleanly around them.
  var order: seq[int]
  for i in 0 ..< edges.len:
    if validEdge[i]: order.add i
  order.sort(proc(a, b: int): int =
    let da = abs(srcPts[a].x - dstPts[a].x) + abs(srcPts[a].y - dstPts[a].y)
    let db = abs(srcPts[b].x - dstPts[b].x) + abs(srcPts[b].y - dstPts[b].y)
    cmp((da, a), (db, b)))

  var hUse = newSeq[uint16](ny * nx)
  var vUse = newSeq[uint16](ny * nx)
  var hPass = newSeq[uint16](ny * nx)   ## vertices crossed horizontally
  var vPass = newSeq[uint16](ny * nx)   ## vertices crossed vertically

  let totalStates = nx * ny * 2
  var gScore = newSeq[float64](totalStates)
  var parent = newSeq[int32](totalStates)
  var stamp = newSeq[int32](totalStates)
  var curStamp = 0'i32

  var polylines = newSeq[seq[RouterPt]](edges.len)

  # 4. Run congestion- & crossing-aware A* per edge.
  for ei in order:
    let sx = nearestIdx(xs, srcStubs[ei].x)
    let sy = nearestIdx(ys, srcStubs[ei].y)
    let tx = nearestIdx(xs, dstStubs[ei].x)
    let ty = nearestIdx(ys, dstStubs[ei].y)
    let startDir = if sideIsHoriz(result[ei].srcSide): 0 else: 1
    let endDir = if sideIsHoriz(result[ei].dstSide): 0 else: 1
    let startState = (sy * nx + sx) * 2 + startDir
    let goalState = (ty * nx + tx) * 2 + endDir

    inc curStamp
    var open: seq[HeapNode]
    stamp[startState] = curStamp
    gScore[startState] = 0.0
    parent[startState] = -1
    let h0 = abs(xs[sx] - xs[tx]) + abs(ys[sy] - ys[ty])
    open.heapPush HeapNode(f: h0, state: startState)

    var found = false
    while open.len > 0:
      let cur = open.heapPop()
      let st = cur.state
      if st == goalState:
        found = true
        break
      let cg = gScore[st]
      if cur.f > cg + abs(xs[(st shr 1) mod nx] - xs[tx]) + abs(ys[(st shr 1) div nx] - ys[ty]) + 1e-3:
        continue
      let cell = st shr 1
      let dir = st and 1
      let ix = cell mod nx
      let iy = cell div nx

      # Allow zero-length turn at target stub to align with destination port direction.
      if ix == tx and iy == ty and dir != endDir:
        let ng = cg + BendCost
        if stamp[goalState] != curStamp or ng < gScore[goalState]:
          stamp[goalState] = curStamp
          gScore[goalState] = ng
          parent[goalState] = int32(st)
          open.heapPush HeapNode(f: ng, state: goalState)
        continue

      # 4 orthogonal neighbors: (-1,0), (+1,0), (0,-1), (0,+1)
      let badStartNd = case result[ei].srcSide
        of "east": 0
        of "west": 1
        of "south": 2
        else: 3
      let badGoalNd = case result[ei].dstSide
        of "west": 0
        of "east": 1
        of "north": 2
        else: 3
      for nd in 0 .. 3:
        if st == startState and nd == badStartNd: continue
        let nix = ix + (if nd == 0: -1 elif nd == 1: 1 else: 0)
        let niy = iy + (if nd == 2: -1 elif nd == 3: 1 else: 0)
        if nix < 0 or nix >= nx or niy < 0 or niy >= ny: continue
        if nix == tx and niy == ty and nd == badGoalNd: continue
        let newDir = if nd < 2: 0 else: 1
        var stepCost: float64
        if newDir == 0:
          let segX = min(ix, nix)
          let segIdx = iy * nx + segX
          let dist = abs(xs[nix] - xs[ix])
          stepCost = dist
          let tier = hTier[segIdx]
          if tier == 2'u8: stepCost += HardBlockCost + dist * 40.0
          elif tier == 1'u8: stepCost += CushionCost + dist * 0.45
          let u = hUse[segIdx]
          if u > 0'u16:
            stepCost += OverlapBaseCost + float64(u) * (80.0 + dist * OverlapLenFactor)
          let cr = vPass[iy * nx + nix]
          if cr > 0'u16 and not (nix == tx and niy == ty):
            stepCost += CrossCost * float64(cr)
        else:
          let segY = min(iy, niy)
          let segIdx = segY * nx + ix
          let dist = abs(ys[niy] - ys[iy])
          stepCost = dist
          let tier = vTier[segIdx]
          if tier == 2'u8: stepCost += HardBlockCost + dist * 40.0
          elif tier == 1'u8: stepCost += CushionCost + dist * 0.45
          let u = vUse[segIdx]
          if u > 0'u16:
            stepCost += OverlapBaseCost + float64(u) * (80.0 + dist * OverlapLenFactor)
          let cr = hPass[niy * nx + ix]
          if cr > 0'u16 and not (nix == tx and niy == ty):
            stepCost += CrossCost * float64(cr)
        if newDir != dir: stepCost += BendCost

        let nState = (niy * nx + nix) * 2 + newDir
        let ng = cg + stepCost
        if stamp[nState] != curStamp or ng < gScore[nState]:
          stamp[nState] = curStamp
          gScore[nState] = ng
          parent[nState] = int32(st)
          let nh = abs(xs[nix] - xs[tx]) + abs(ys[niy] - ys[ty])
          open.heapPush HeapNode(f: ng + nh, state: nState)

    var rawPts: seq[RouterPt]
    rawPts.add srcPts[ei]
    if found:
      var gridPath: seq[(int, int)]
      var curSt = goalState
      while curSt >= 0:
        let cell = curSt shr 1
        let cix = cell mod nx
        let ciy = cell div nx
        if gridPath.len == 0 or gridPath[^1] != (cix, ciy):
          gridPath.add (cix, ciy)
        curSt = int(parent[curSt])
      gridPath.reverse()
      # Record segment congestion & crossings for subsequent edges.
      for k in 0 ..< gridPath.len - 1:
        let (ax, ay) = gridPath[k]
        let (bx, by) = gridPath[k + 1]
        if ay == by:
          let segIdx = ay * nx + min(ax, bx)
          if hUse[segIdx] < high(uint16): inc hUse[segIdx]
          if hPass[ay * nx + bx] < high(uint16): inc hPass[ay * nx + bx]
        else:
          let segIdx = min(ay, by) * nx + ax
          if vUse[segIdx] < high(uint16): inc vUse[segIdx]
          if vPass[by * nx + ax] < high(uint16): inc vPass[by * nx + ax]
      # Ensure clean orthogonal entry from exact srcPt onto grid & exit to dstPt.
      let pFirst = rpt(xs[gridPath[0][0]], ys[gridPath[0][1]])
      if sideIsHoriz(result[ei].srcSide):
        if abs(pFirst.y - srcPts[ei].y) > Eps: rawPts.add rpt(pFirst.x, srcPts[ei].y)
      else:
        if abs(pFirst.x - srcPts[ei].x) > Eps: rawPts.add rpt(srcPts[ei].x, pFirst.y)
      for (gx, gy) in gridPath:
        rawPts.add rpt(xs[gx], ys[gy])
      let pLast = rpt(xs[gridPath[^1][0]], ys[gridPath[^1][1]])
      if sideIsHoriz(result[ei].dstSide):
        if abs(pLast.y - dstPts[ei].y) > Eps: rawPts.add rpt(pLast.x, dstPts[ei].y)
      else:
        if abs(pLast.x - dstPts[ei].x) > Eps: rawPts.add rpt(dstPts[ei].x, pLast.y)
    else:
      rawPts.add srcStubs[ei]
      rawPts.add dstStubs[ei]
    rawPts.add dstPts[ei]
    polylines[ei] = simplifyPolyline(rawPts)

  # 5. Separate any remaining overlapping collinear segments into evenly spaced tracks.
  separateChannelSegments(polylines, rects, vertical = true)
  separateChannelSegments(polylines, rects, vertical = false)
  for i in 0 ..< edges.len:
    if polylines[i].len >= 2:
      result[i].points = simplifyPolyline(polylines[i])

  # 6. Place edge labels on open, collision-free segments.
  placeEdgeLabels(edges, rects, result)
