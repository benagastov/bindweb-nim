## Media Library tool window — WordPress-style media manager for project assets.
##
## Supports Grid & List views, drag-and-drop & file-picker upload into `media/`,
## media-type filters, search, Bulk Select delete, live visual/audio/video previews,
## Attachment Details (Title, Alt Text, Caption, Description), and context-aware
## Insert into Editor (HTML, Markdown, CSS, Nim/JS).

import std/[strutils, sets, tables, json, algorithm]
import dom, state, layout, popups, project, editor, media_model

var
  mlDropEl, mlSearchEl, mlFiltersEl, mlBulkBar, mlBulkCount, mlItemsEl, mlDetailsEl: Node
  mlViewBtn, mlBulkBtn: Node
  mlItems: seq[MediaItem]
  mlGridMode = true
  mlKindFilter = "all"      ## "all" | "image" | "video" | "audio" | "document" | "font"
  mlBulkMode = false
  mlSelected = initHashSet[string]()
  mlActivePath = ""
  mlMetaLoadedKey = ""
  mlMetaMap = initTable[string, MediaMeta]()
  mlUrlCache = initTable[string, string]()
  mlDirty = true

proc renderMediaLibrary*(force = false)

proc ensureMediaMetaLoaded() =
  if mlMetaLoadedKey == projectKey: return
  mlMetaLoadedKey = projectKey
  let (ok, raw) = storageGet("nimide.media:" & projectKey)
  mlMetaMap = if ok: parseMediaMetaMap(raw) else: initTable[string, MediaMeta]()

proc persistMediaMeta() =
  discard storageSet("nimide.media:" & projectKey, serializeMediaMetaMap(mlMetaMap))

proc loadThumbInto(path: string; imgNode: Node) =
  if mlUrlCache.hasKey(path):
    imgNode.setAttribute("src", mlUrlCache[path])
    return
  tc("readMediaUrl", path, proc(j: JsonNode) =
    if j{"ok"}.getBool:
      let u = j{"url"}.getStr
      if u.len > 0:
        mlUrlCache[path] = u
        imgNode.setAttribute("src", u))

proc mediaIconFor(k: MediaKind): string =
  case k
  of mkImage: "fileTypes/image"
  of mkFont: "fileTypes/font"
  of mkVideo, mkAudio: "fileTypes/binaryData"
  of mkDoc: "fileTypes/text"
  of mkOther: "fileTypes/unknown"

proc insertMediaIntoEditor*(item: MediaItem) =
  let d = active
  if d != nil and not d.readOnly and not isDiagramPath(d.path):
    let snip = snippetForPath(item, d.path)
    paste(snip)
    if focusEditor != nil: focusEditor()
    balloon("Inserted " & item.name & " into " & baseName(d.path), "ok", 2200)
  else:
    let snip = snippetHtml(item)
    clipboardWrite(snip)
    balloon("No editable file open — copied HTML snippet for " & item.name, "info", 2600)

proc triggerMediaUpload*() =
  let inp = h("input")
  inp.typ = "file"
  inp.setProp("multiple", true)
  inp.setAttribute("accept", "image/*,video/*,audio/*,.pdf,.svg,.woff,.woff2,.ttf,.otf")
  inp.on("change", proc(e: Event) =
    tc("uploadMedia", inp.getNode("files"), "media", proc(j: JsonNode) =
      if j.kind == JArray and j.len > 0:
        mlActivePath = j[0].getStr
        mlUrlCache.clear()
        balloon("Uploaded " & $j.len & " media file(s) to media/", "ok", 2800)
        if refreshProject != nil: refreshProject()
      elif j.kind == JObject and not j{"ok"}.getBool:
        balloon("Upload failed: " & j{"error"}.getStr("unknown error"), "error")))
  inp.click()

proc filteredMedia(): seq[MediaItem] =
  let q = if not mlSearchEl.isNil: mlSearchEl.value.strip().toLowerAscii else: ""
  for it in mlItems:
    if mlKindFilter != "all" and $it.kind != mlKindFilter: continue
    if q.len > 0:
      let hay = (it.path & " " & it.name & " " & it.meta.title & " " & it.meta.alt & " " &
                 it.meta.caption & " " & it.meta.description).toLowerAscii
      if q notin hay: continue
    result.add it

proc findMediaByPath(path: string): (bool, MediaItem) =
  for it in mlItems:
    if it.path == path: return (true, it)
  (false, MediaItem())

proc renderDetailsPanel() =
  if mlDetailsEl.isNil: return
  mlDetailsEl.dropChildren()
  if mlActivePath.len == 0:
    mlDetailsEl.hidden = true
    return
  let (found, item) = findMediaByPath(mlActivePath)
  if not found:
    mlActivePath = ""
    mlDetailsEl.hidden = true
    return
  mlDetailsEl.hidden = false

  let head = div0("ml-det-head")
  head.appendChild(span("ml-det-title", "Attachment Details"))
  let closeBtn = h("button", "tool-btn")
  closeBtn.appendChild(icon("general/close"))
  closeBtn.setAttribute("title", "Close details")
  closeBtn.onClick(proc() =
    mlActivePath = ""
    renderDetailsPanel()
    for c in mlItemsEl.queryAll(".ml-card.active, .ml-list-row.active"): c.removeClass("active"))
  head.appendChild(closeBtn)
  mlDetailsEl.appendChild(head)

  # Visual / audio / video preview
  let prev = div0("ml-preview")
  let itemPath = item.path
  case item.kind
  of mkImage:
    let img = h("img", "ml-preview-img")
    img.setAttribute("alt", item.meta.alt)
    loadThumbInto(itemPath, img)
    prev.appendChild(img)
  of mkVideo:
    let vid = h("video", "ml-preview-vid")
    vid.setAttribute("controls", "true")
    vid.setAttribute("preload", "metadata")
    loadThumbInto(itemPath, vid)
    prev.appendChild(vid)
  of mkAudio:
    let aud = h("audio", "ml-preview-aud")
    aud.setAttribute("controls", "true")
    aud.setAttribute("preload", "metadata")
    loadThumbInto(itemPath, aud)
    prev.appendChild(aud)
  of mkFont:
    let fbox = div0("ml-preview-badge")
    fbox.kids(icon("fileTypes/font", "ic ml-big-ic"), span("ml-font-sample", "AaBbCc 0123"))
    prev.appendChild(fbox)
  else:
    let fbox = div0("ml-preview-badge")
    fbox.kids(icon(mediaIconFor(item.kind), "ic ml-big-ic"), span("", item.ext.toUpperAscii))
    prev.appendChild(fbox)
  mlDetailsEl.appendChild(prev)

  # File facts
  let facts = div0("ml-facts")
  facts.appendChild(div0("ml-fact-path", item.path))
  facts.appendChild(div0("ml-fact-sub", mediaKindLabel(item.kind) & " · " & item.mime & " · " & formatMediaSize(item.size)))
  mlDetailsEl.appendChild(facts)

  # WordPress Attachment Metadata fields
  let fields = div0("ml-meta-fields")
  proc metaRow(labelText, initVal, placeholder: string; onSave: proc(v: string)): Node =
    let r = div0("ml-meta-row")
    r.appendChild(h("label", "ml-meta-label", labelText))
    let inp = h("input", "ml-meta-input")
    inp.value = initVal
    inp.setAttribute("placeholder", placeholder)
    inp.on("change", proc(e: Event) = onSave(inp.value))
    r.appendChild(inp)
    r

  fields.appendChild(metaRow("Title", item.meta.title, "Attachment title", proc(v: string) =
    var m = mlMetaMap.getOrDefault(itemPath)
    m.title = v.strip()
    mlMetaMap[itemPath] = m
    persistMediaMeta()
    renderMediaLibrary(force = true)))
  fields.appendChild(metaRow("Alt Text", item.meta.alt, "Describe image for accessibility", proc(v: string) =
    var m = mlMetaMap.getOrDefault(itemPath)
    m.alt = v.strip()
    mlMetaMap[itemPath] = m
    persistMediaMeta()))
  fields.appendChild(metaRow("Caption", item.meta.caption, "Optional figcaption text", proc(v: string) =
    var m = mlMetaMap.getOrDefault(itemPath)
    m.caption = v.strip()
    mlMetaMap[itemPath] = m
    persistMediaMeta()))
  fields.appendChild(metaRow("Description", item.meta.description, "Notes or usage context", proc(v: string) =
    var m = mlMetaMap.getOrDefault(itemPath)
    m.description = v.strip()
    mlMetaMap[itemPath] = m
    persistMediaMeta()))
  mlDetailsEl.appendChild(fields)

  # Action buttons
  let curItem = proc(): MediaItem =
    var it = item
    if mlMetaMap.hasKey(itemPath):
      let m = mlMetaMap[itemPath]
      it.meta = m
      if it.meta.title.len == 0: it.meta.title = mediaStem(itemPath).replace('-', ' ').replace('_', ' ')
    it

  let acts = div0("ml-det-acts")
  let bInsert = h("button", "ml-btn primary", "Insert")
  bInsert.setAttribute("title", "Insert context-aware snippet into the active editor")
  bInsert.onClick(proc() = insertMediaIntoEditor(curItem()))

  let bPath = h("button", "ml-btn", "Copy Path")
  bPath.onClick(proc() =
    clipboardWrite(itemPath)
    balloon("Copied path: " & itemPath, "ok", 2000))

  let bHtml = h("button", "ml-btn", "HTML")
  bHtml.setAttribute("title", "Copy HTML tag")
  bHtml.onClick(proc() =
    clipboardWrite(snippetHtml(curItem()))
    balloon("Copied HTML snippet", "ok", 2000))

  let bMd = h("button", "ml-btn", "Markdown")
  bMd.setAttribute("title", "Copy Markdown link")
  bMd.onClick(proc() =
    clipboardWrite(snippetMarkdown(curItem()))
    balloon("Copied Markdown snippet", "ok", 2000))

  let bDl = h("button", "ml-btn", "Download")
  bDl.onClick(proc() =
    tc("downloadMedia", itemPath, proc(j: JsonNode) =
      if not j{"ok"}.getBool: balloon("Download failed: " & j{"error"}.getStr, "error")))

  let bRen = h("button", "ml-btn", "Rename")
  bRen.onClick(proc() =
    inputDialog("Rename Media", "New path:", itemPath, proc(nv: string) =
      let target = nv.strip().strip(chars = {'/'})
      if target.len == 0 or target == itemPath: return
      tc("rename", "workspace", itemPath, target, proc(j: JsonNode) =
        if j{"ok"}.getBool:
          if mlMetaMap.hasKey(itemPath):
            mlMetaMap[target] = mlMetaMap[itemPath]
            mlMetaMap.del(itemPath)
            persistMediaMeta()
          mlUrlCache.del(itemPath)
          mlActivePath = target
          balloon("Renamed to " & target, "ok", 2200)
          if refreshProject != nil: refreshProject()
        else:
          balloon("Rename failed: " & j{"error"}.getStr, "error"))
    , okText = "Rename"))

  let bDel = h("button", "ml-btn danger", "Delete")
  bDel.onClick(proc() =
    confirmDialog("Delete Media Permanently", "Delete " & itemPath & "?", "Delete", proc() =
      tc("remove", "workspace", itemPath, proc(j: JsonNode) =
        mlMetaMap.del(itemPath)
        persistMediaMeta()
        mlUrlCache.del(itemPath)
        mlSelected.excl itemPath
        if mlActivePath == itemPath: mlActivePath = ""
        balloon("Deleted " & itemPath, "ok", 2200)
        if refreshProject != nil: refreshProject())
    , danger = true))

  acts.kids(bInsert, bPath, bHtml, bMd, bDl, bRen, bDel)
  mlDetailsEl.appendChild(acts)

proc renderMediaViewOnly() =
  if mlItemsEl.isNil: return
  var counts: array[MediaKind, int]
  for it in mlItems: inc counts[it.kind]

  # Filter chips
  mlFiltersEl.dropChildren()
  for (key, lbl, cnt) in [
    ("all", "All", mlItems.len),
    ("image", "Images", counts[mkImage]),
    ("video", "Video", counts[mkVideo]),
    ("audio", "Audio", counts[mkAudio]),
    ("document", "Docs", counts[mkDoc]),
    ("font", "Fonts", counts[mkFont])
  ]:
    if key != "all" and cnt == 0: continue
    closureScope:
      let k = key
      let b = h("button", "pp-pill" & (if mlKindFilter == k: " on" else: ""),
                if key == "all": lbl & " " & $cnt else: lbl & " " & $cnt)
      b.onClick(proc() =
        mlKindFilter = k
        renderMediaViewOnly())
      mlFiltersEl.appendChild(b)

  if not mlBulkBtn.isNil: mlBulkBtn.toggleClass("on", mlBulkMode)
  if not mlBulkBar.isNil:
    mlBulkBar.hidden = not mlBulkMode
    if not mlBulkCount.isNil: mlBulkCount.text = $mlSelected.len & " selected"
  if not mlViewBtn.isNil:
    mlViewBtn.setAttribute("title", if mlGridMode: "Switch to List View" else: "Switch to Grid View")

  mlItemsEl.className = if mlGridMode: "ml-items grid" else: "ml-items list"
  mlItemsEl.dropChildren()
  let shownItems = filteredMedia()
  if shownItems.len == 0:
    let empty = div0("pp-empty")
    empty.appendChild(div0("pp-empty-msg",
      if mlItems.len == 0: "No media files yet. Upload or drop images, audio, video, PDFs or fonts."
      else: "No media matches this filter."))
    let bUp = h("button", "btn primary", "+ Upload Media")
    bUp.onClick(triggerMediaUpload)
    empty.appendChild(bUp)
    mlItemsEl.appendChild(empty)
    renderDetailsPanel()
    return

  for it in shownItems:
    closureScope:
      let item = it
      let isActive = item.path == mlActivePath
      let isChecked = item.path in mlSelected
      if mlGridMode:
        let card = div0("ml-card" & (if isActive: " active" else: "") & (if isChecked: " checked" else: ""))
        card.setAttribute("data-path", item.path)
        card.setAttribute("title", item.path & " (" & formatMediaSize(item.size) & ")")
        if mlBulkMode:
          let cb = h("input", "ml-card-cb")
          cb.typ = "checkbox"
          cb.checked = isChecked
          cb.on("click", proc(e: Event) = e.stopPropagation())
          cb.on("change", proc(e: Event) =
            if cb.checked: mlSelected.incl item.path else: mlSelected.excl item.path
            renderMediaViewOnly())
          card.appendChild(cb)
        let thumb = div0("ml-thumb")
        if item.kind == mkImage:
          let img = h("img", "ml-thumb-img")
          img.setAttribute("alt", item.meta.alt)
          img.setAttribute("loading", "lazy")
          loadThumbInto(item.path, img)
          thumb.appendChild(img)
        else:
          thumb.appendChild(icon(mediaIconFor(item.kind), "ic ml-thumb-ic"))
          thumb.appendChild(span("ml-thumb-ext", item.ext.strip(chars = {'.'}).toUpperAscii))
        card.appendChild(thumb)
        card.appendChild(div0("ml-card-name", item.name))
        card.onClick(proc() =
          if mlBulkMode:
            if item.path in mlSelected: mlSelected.excl item.path else: mlSelected.incl item.path
            renderMediaViewOnly()
          else:
            mlActivePath = item.path
            renderMediaViewOnly())
        card.on("dblclick", proc(e: Event) = insertMediaIntoEditor(item))
        mlItemsEl.appendChild(card)
      else:
        let row = div0("ml-list-row" & (if isActive: " active" else: "") & (if isChecked: " checked" else: ""))
        row.setAttribute("data-path", item.path)
        if mlBulkMode:
          let cb = h("input", "pp-cb")
          cb.typ = "checkbox"
          cb.checked = isChecked
          cb.on("click", proc(e: Event) = e.stopPropagation())
          cb.on("change", proc(e: Event) =
            if cb.checked: mlSelected.incl item.path else: mlSelected.excl item.path
            renderMediaViewOnly())
          row.appendChild(cb)
        let mini = div0("ml-mini-thumb")
        if item.kind == mkImage:
          let img = h("img", "ml-mini-img")
          loadThumbInto(item.path, img)
          mini.appendChild(img)
        else:
          mini.appendChild(icon(mediaIconFor(item.kind), "ic"))
        row.appendChild(mini)
        let info = div0("ml-list-info")
        info.appendChild(div0("ml-list-title", item.meta.title))
        info.appendChild(div0("ml-list-sub", item.path & " · " & formatMediaSize(item.size)))
        row.appendChild(info)
        let bIns = h("button", "pp-mini-btn", "Insert")
        bIns.on("click", proc(e: Event) =
          e.stopPropagation()
          insertMediaIntoEditor(item))
        row.appendChild(bIns)
        row.onClick(proc() =
          mlActivePath = item.path
          renderMediaViewOnly())
        row.on("dblclick", proc(e: Event) = insertMediaIntoEditor(item))
        mlItemsEl.appendChild(row)

  renderDetailsPanel()

proc renderMediaLibrary*(force = false) =
  if mlItemsEl.isNil: return
  let tw = toolWindow("media")
  if not force and (tw == nil or shown[tw.side] != tw):
    mlDirty = true
    return
  mlDirty = false
  ensureMediaMetaLoaded()
  var entries: seq[tuple[path: string, size: int, dir: bool, secret: bool]]
  for p, e in files:
    entries.add (p, e.size, e.dir, e.secret)
  mlItems = collectMediaItems(entries, mlMetaMap)
  var valid = initHashSet[string]()
  for it in mlItems: valid.incl it.path
  var keep = initHashSet[string]()
  for p in mlSelected:
    if p in valid: keep.incl p
  mlSelected = keep
  if mlActivePath.len > 0 and mlActivePath notin valid: mlActivePath = ""
  renderMediaViewOnly()

proc bulkDeleteMedia() =
  if mlSelected.len == 0: return
  var paths: seq[string]
  for p in mlSelected: paths.add p
  confirmDialog("Delete Media", "Delete " & $paths.len & " selected media file(s)?", "Delete", proc() =
    var remaining = paths.len
    for p in paths:
      closureScope:
        let path = p
        tc("remove", "workspace", path, proc(j: JsonNode) =
          mlMetaMap.del(path)
          mlUrlCache.del(path)
          if mlActivePath == path: mlActivePath = ""
          dec remaining
          if remaining == 0:
            persistMediaMeta()
            mlSelected.clear()
            balloon("Deleted " & $paths.len & " media file(s)", "ok", 2400)
            if refreshProject != nil: refreshProject())
  , danger = true)

proc buildMediaLibrary*(tw: ToolWindow) =
  tw.headerButton("general/add", "Upload Media…", triggerMediaUpload)
  mlViewBtn = tw.headerButton("general/layout", "Switch Grid / List View", proc() =
    mlGridMode = not mlGridMode
    renderMediaViewOnly())
  mlBulkBtn = tw.headerButton("actions/checked", "Bulk Select", proc() =
    mlBulkMode = not mlBulkMode
    if not mlBulkMode: mlSelected.clear()
    renderMediaViewOnly())
  tw.headerButton("general/refresh", "Refresh Media Library", proc() =
    mlUrlCache.clear()
    renderMediaLibrary(force = true))

  let wrap = div0("ml-wrap")
  mlDropEl = div0("ml-drop")
  mlDropEl.appendChild(icon("general/add", "ic ml-drop-ic"))
  mlDropEl.appendChild(span("ml-drop-text", "Drop files here or click to upload"))
  mlDropEl.onClick(triggerMediaUpload)
  tc("bindMediaDrop", mlDropEl, "media", proc(j: JsonNode) =
    if j.kind == JArray and j.len > 0:
      mlActivePath = j[0].getStr
      mlUrlCache.clear()
      balloon("Uploaded " & $j.len & " media file(s) to media/", "ok", 2800)
      if refreshProject != nil: refreshProject()
    elif j.kind == JObject and not j{"ok"}.getBool:
      balloon("Upload failed: " & j{"error"}.getStr("unknown error"), "error"))

  let controls = div0("pp-controls")
  mlSearchEl = h("input", "pp-search")
  mlSearchEl.setAttribute("placeholder", "Search media by name, title, alt…")
  mlSearchEl.setAttribute("spellcheck", "false")
  mlSearchEl.on("input", proc(e: Event) = renderMediaViewOnly())
  controls.appendChild(mlSearchEl)

  mlFiltersEl = div0("pp-pills ml-filters")

  mlBulkBar = div0("pp-bulk-bar")
  mlBulkBar.hidden = true
  mlBulkCount = span("pp-bulk-count", "0 selected")
  let bSelAll = h("button", "pp-mini-btn", "All")
  bSelAll.onClick(proc() =
    let list = filteredMedia()
    if mlSelected.len == list.len and list.len > 0: mlSelected.clear()
    else:
      for it in list: mlSelected.incl it.path
    renderMediaViewOnly())
  let bDel = h("button", "pp-mini-btn danger", "Delete")
  bDel.onClick(bulkDeleteMedia)
  mlBulkBar.kids(mlBulkCount, bSelAll, bDel)

  mlItemsEl = div0("ml-items grid")
  mlItemsEl.setAttribute("tabindex", "0")
  mlDetailsEl = div0("ml-details")
  mlDetailsEl.hidden = true

  wrap.kids(mlDropEl, controls, mlFiltersEl, mlBulkBar, mlItemsEl, mlDetailsEl)
  tw.content.appendChild(wrap)
  renderMediaLibrary(force = true)
