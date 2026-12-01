## Pages & Posts tool window — WordPress-style content manager paired with
## the IDE's Web Routes diagram (`arch_web.analyzeWebRouting`).
##
## Lives on the left stripe beside Structure, Entities and Bookmarks.

import std/[strutils, sets, tables, json, algorithm]
import dom, state, layout, popups, project, editor, edit, textbuf, arch_web, content_model

var
  ppTabsEl, ppPillsEl, ppSearchEl, ppCatEl, ppBulkBar, ppBulkCount, ppListEl: Node
  ppBulkBtn: Node
  ppCatalog: ContentCatalog
  ppKindFilter = "all"      ## "all" | "page" | "post"
  ppStatusFilter = "all"    ## "all" | "published" | "draft" | "scheduled" | "private"
  ppCatFilter = ""
  ppBulkMode = false
  ppSelected = initHashSet[string]()
  ppDirty = true
  ppRefreshTimer: int32 = 0

proc renderPagesPosts*(force = false)

proc collectContentSources(): seq[WebSourceFile] =
  for p, e in files:
    if e.dir or e.binary or e.secret: continue
    result.add WebSourceFile(path: p, text: textOf(p))

proc applyContentPatch(path, newText: string; after: proc() = nil) =
  let d = docFor(path)
  if d != nil and not d.readOnly:
    let oldEnd = d.buf.lastPos
    d.buf.beginStep("quick-edit", d.caretPairs, perfNow())
    discard d.buf.replace(pos(0, 0), oldEnd, newText)
    let np = d.buf.clamp(d.primary.head)
    d.carets = @[Caret(anchor: np, head: np, goal: -1)]
    d.buf.endStep(d.caretPairs)
    if saveDoc != nil:
      saveDoc(d, proc() =
        if refreshProject != nil: refreshProject()
        if after != nil: after())
    else:
      if refreshProject != nil: refreshProject()
      if after != nil: after()
  else:
    writeProjectFile(path, newText, proc(ok: bool) =
      if ok:
        if refreshProject != nil: refreshProject()
        if after != nil: after()
      else:
        balloon("Could not save " & path, "error"))

proc makeFormRow(labelText: string; ctrl: Node): Node =
  result = div0("pp-form-row")
  result.appendChild(h("label", "dialog-label", labelText))
  result.appendChild(ctrl)

proc makeSelect(options: seq[(string, string)]; initial: string): Node =
  result = h("select", "field")
  for (v, lbl) in options:
    let o = h("option", "", lbl)
    o.setAttribute("value", v)
    result.appendChild(o)
  result.value = initial

proc openNewContentDialog*(kind: ContentKind) =
  let d = Dialog()
  d.root = div0("modal-scrim")
  let box = div0("dialog pp-dialog")
  let isPage = kind == ckPage
  box.appendChild(div0("dialog-title", if isPage: "New Page" else: "New Post"))
  d.body = div0("dialog-body")

  let titleInp = h("input", "field")
  titleInp.setAttribute("placeholder", if isPage: "e.g. About Us" else: "e.g. Launching BindWeb 2.0")
  let slugInp = h("input", "field")
  slugInp.setAttribute("placeholder", if isPage: "/about-us" else: "/posts/launching-bindweb-2-0")
  var slugTouched = false
  slugInp.on("input", proc(e: Event) = slugTouched = slugInp.value.strip().len > 0)
  titleInp.on("input", proc(e: Event) =
    if not slugTouched:
      let sl = slugify(titleInp.value)
      slugInp.value = if isPage: "/" & sl else: "/posts/" & sl)

  let statusSel = makeSelect(@[
    ("published", "Published"),
    ("draft", "Draft"),
    ("scheduled", "Scheduled"),
    ("private", "Private")
  ], "published")

  let fmtSel = makeSelect(@[
    ("html", "HTML (.html)"),
    ("md", "Markdown (.md)")
  ], if isPage: "html" else: "md")

  d.body.appendChild(makeFormRow("Title", titleInp))
  d.body.appendChild(makeFormRow("URL Slug / Route", slugInp))

  var parentSel: Node
  var catInp, tagsInp, dateInp: Node
  if isPage:
    var pOpts = @[("", "(No Parent — Top Level)")]
    var seen = initHashSet[string]()
    for it in ppCatalog.items:
      if it.kind == ckPage:
        let key = slugify(it.title)
        if key notin seen:
          seen.incl key
          pOpts.add (key, it.title & " (" & it.slug & ")")
    parentSel = makeSelect(pOpts, "")
    d.body.appendChild(makeFormRow("Parent Page", parentSel))
  else:
    catInp = h("input", "field")
    catInp.value = "General"
    catInp.setAttribute("placeholder", "General, Updates, Engineering")
    tagsInp = h("input", "field")
    tagsInp.setAttribute("placeholder", "release, tutorial, wasm")
    dateInp = h("input", "field")
    dateInp.value = "2026-11-30"
    dateInp.setAttribute("placeholder", "YYYY-MM-DD")
    d.body.appendChild(makeFormRow("Categories", catInp))
    d.body.appendChild(makeFormRow("Tags (comma-separated)", tagsInp))
    d.body.appendChild(makeFormRow("Publish Date", dateInp))

  let row2 = div0("pp-form-grid")
  row2.kids(makeFormRow("Status", statusSel), makeFormRow("Format", fmtSel))
  d.body.appendChild(row2)
  box.appendChild(d.body)

  let buttons = div0("dialog-buttons")
  let cancel = h("button", "btn", "Cancel")
  let ok = h("button", "btn primary", if isPage: "Create Page" else: "Create Post")
  buttons.kids(cancel, ok)
  box.appendChild(buttons)
  d.root.appendChild(box)
  popups.overlay.appendChild(d.root)

  let submit = proc() =
    let t = titleInp.value.strip()
    let sl = slugInp.value.strip()
    let st = statusSel.value
    let fmt = fmtSel.value
    let made = if isPage:
      scaffoldNewPage(t, sl, parentSel.value, st, fmt)
    else:
      scaffoldNewPost(t, sl, catInp.value, tagsInp.value, st, dateInp.value, fmt)
    if files.hasKey(made.path):
      balloon("File already exists: " & made.path, "warning")
      return
    d.closeDialog()
    writeProjectFile(made.path, made.content, proc(okWrite: bool) =
      if okWrite:
        balloon("Created " & made.path, "ok", 2800)
        if refreshProject != nil: refreshProject()
        if openFile != nil: openFile(made.path, 0, 0, true)
      else:
        balloon("Could not create " & made.path, "error"))

  ok.onClick(submit)
  cancel.onClick(proc() = d.closeDialog())
  titleInp.on("keydown", proc(e: Event) =
    if e.key == "Enter": e.preventDefault(); submit()
    elif e.key == "Escape": e.preventDefault(); e.stopPropagation(); d.closeDialog())
  d.root.on("mousedown", proc(e: Event) =
    if same(e.target, d.root): d.closeDialog())
  titleInp.focus()

proc openQuickEditDialog*(item: ContentItem) =
  let d = Dialog()
  d.root = div0("modal-scrim")
  let box = div0("dialog pp-dialog")
  box.appendChild(div0("dialog-title", "Quick Edit — " & baseName(item.path)))
  d.body = div0("dialog-body")

  let titleInp = h("input", "field")
  titleInp.value = item.title
  let slugInp = h("input", "field")
  slugInp.value = item.slug
  let statusSel = makeSelect(@[
    ("published", "Published"),
    ("draft", "Draft"),
    ("scheduled", "Scheduled"),
    ("private", "Private")
  ], $item.status)

  d.body.appendChild(makeFormRow("Title", titleInp))
  d.body.appendChild(makeFormRow("Slug / Route", slugInp))
  d.body.appendChild(makeFormRow("Status", statusSel))

  var parentInp, catInp, tagsInp: Node
  if item.kind == ckPage:
    parentInp = h("input", "field")
    parentInp.value = item.parent
    parentInp.setAttribute("placeholder", "Parent slug (blank for top level)")
    d.body.appendChild(makeFormRow("Parent Page", parentInp))
  else:
    catInp = h("input", "field")
    catInp.value = item.categories.join(", ")
    tagsInp = h("input", "field")
    tagsInp.value = item.tags.join(", ")
    d.body.appendChild(makeFormRow("Categories", catInp))
    d.body.appendChild(makeFormRow("Tags", tagsInp))

  box.appendChild(d.body)
  let buttons = div0("dialog-buttons")
  let cancel = h("button", "btn", "Cancel")
  let ok = h("button", "btn primary", "Update")
  buttons.kids(cancel, ok)
  box.appendChild(buttons)
  d.root.appendChild(box)
  popups.overlay.appendChild(d.root)

  let itemPath = item.path
  let isPage = item.kind == ckPage
  let submit = proc() =
    let cur = textOf(itemPath)
    let updated = applyQuickEdit(
      cur, itemPath,
      titleInp.value, slugInp.value, statusSel.value,
      (if isPage: "" else: catInp.value),
      (if isPage: "" else: tagsInp.value),
      (if isPage: parentInp.value else: "")
    )
    d.closeDialog()
    applyContentPatch(itemPath, updated, proc() =
      balloon("Updated " & baseName(itemPath), "ok", 2200))

  ok.onClick(submit)
  cancel.onClick(proc() = d.closeDialog())
  titleInp.on("keydown", proc(e: Event) =
    if e.key == "Enter": e.preventDefault(); submit()
    elif e.key == "Escape": e.preventDefault(); e.stopPropagation(); d.closeDialog())
  d.root.on("mousedown", proc(e: Event) =
    if same(e.target, d.root): d.closeDialog())
  titleInp.focus()

proc bulkSetStatus(newStatus: string) =
  if ppSelected.len == 0: return
  var targets: seq[ContentItem]
  for it in ppCatalog.items:
    if it.path in ppSelected: targets.add it
  if targets.len == 0: return
  var remaining = targets.len
  for it in targets:
    closureScope:
      let item = it
      let updated = applyQuickEdit(
        textOf(item.path), item.path, item.title, item.slug, newStatus,
        item.categories.join(", "), item.tags.join(", "), item.parent
      )
      applyContentPatch(item.path, updated, proc() =
        dec remaining
        if remaining == 0:
          ppSelected.clear()
          balloon("Updated " & $targets.len & " item(s) to " & newStatus, "ok", 2400))

proc bulkDeleteSelected() =
  if ppSelected.len == 0: return
  var paths: seq[string]
  for p in ppSelected: paths.add p
  confirmDialog("Delete Content", "Delete " & $paths.len & " selected page/post file(s)?", "Delete", proc() =
    var remaining = paths.len
    for p in paths:
      closureScope:
        let path = p
        tc("remove", "workspace", path, proc(j: JsonNode) =
          dec remaining
          if remaining == 0:
            ppSelected.clear()
            balloon("Deleted " & $paths.len & " item(s)", "ok", 2400)
            if refreshProject != nil: refreshProject())
  , danger = true)

proc filteredItems(): seq[ContentItem] =
  let q = if not ppSearchEl.isNil: ppSearchEl.value.strip().toLowerAscii else: ""
  for it in ppCatalog.items:
    if ppKindFilter == "page" and it.kind != ckPage: continue
    if ppKindFilter == "post" and it.kind != ckPost: continue
    if ppStatusFilter != "all" and $it.status != ppStatusFilter: continue
    if ppCatFilter.len > 0 and ppCatFilter notin it.categories: continue
    if q.len > 0:
      let hay = (it.title & " " & it.slug & " " & it.path & " " & it.routePath & " " &
                 it.categories.join(" ") & " " & it.tags.join(" ")).toLowerAscii
      if q notin hay: continue
    result.add it

proc renderPagesListOnly() =
  if ppListEl.isNil: return
  # Tabs
  ppTabsEl.dropChildren()
  for (key, lbl, cnt) in [
    ("all", "All", ppCatalog.items.len),
    ("page", "Pages", ppCatalog.pageCount),
    ("post", "Posts", ppCatalog.postCount)
  ]:
    closureScope:
      let k = key
      let b = h("button", "pp-tab" & (if ppKindFilter == k: " active" else: ""), lbl & " (" & $cnt & ")")
      b.onClick(proc() =
        ppKindFilter = k
        renderPagesListOnly())
      ppTabsEl.appendChild(b)

  # Status pills
  ppPillsEl.dropChildren()
  for (key, lbl, cnt) in [
    ("all", "All", ppCatalog.items.len),
    ("published", "Published", ppCatalog.publishedCount),
    ("draft", "Draft", ppCatalog.draftCount),
    ("scheduled", "Scheduled", ppCatalog.scheduledCount),
    ("private", "Private", ppCatalog.privateCount)
  ]:
    if key != "all" and cnt == 0: continue
    closureScope:
      let k = key
      let b = h("button", "pp-pill" & (if ppStatusFilter == k: " on" else: ""),
                if key == "all": lbl else: lbl & " " & $cnt)
      b.onClick(proc() =
        ppStatusFilter = k
        renderPagesListOnly())
      ppPillsEl.appendChild(b)

  # Category dropdown
  if not ppCatEl.isNil:
    ppCatEl.dropChildren()
    let allOpt = h("option", "", "All categories")
    allOpt.setAttribute("value", "")
    ppCatEl.appendChild(allOpt)
    for c in ppCatalog.categories:
      let o = h("option", "", c)
      o.setAttribute("value", c)
      ppCatEl.appendChild(o)
    if ppCatFilter notin ppCatalog.categories: ppCatFilter = ""
    ppCatEl.value = ppCatFilter
    ppCatEl.hidden = ppCatalog.categories.len == 0 or ppKindFilter == "page"

  # Bulk bar
  if not ppBulkBtn.isNil: ppBulkBtn.toggleClass("on", ppBulkMode)
  if not ppBulkBar.isNil:
    ppBulkBar.hidden = not ppBulkMode
    if not ppBulkCount.isNil: ppBulkCount.text = $ppSelected.len & " selected"

  # Rows
  ppListEl.dropChildren()
  let rows = filteredItems()
  if rows.len == 0:
    let empty = div0("pp-empty")
    empty.appendChild(div0("pp-empty-msg",
      if ppCatalog.items.len == 0: "No pages or posts in this project yet."
      else: "No pages or posts match this filter."))
    let cta = div0("pp-empty-actions")
    let bPage = h("button", "btn primary", "+ New Page")
    bPage.onClick(proc() = openNewContentDialog(ckPage))
    let bPost = h("button", "btn", "+ New Post")
    bPost.onClick(proc() = openNewContentDialog(ckPost))
    let bRoute = h("button", "btn", "Web Routes")
    bRoute.onClick(proc() =
      if openFile != nil: openFile("diagram://routes", -1, 0, true))
    cta.kids(bPage, bPost, bRoute)
    empty.appendChild(cta)
    ppListEl.appendChild(empty)
    return

  for it in rows:
    closureScope:
      let item = it
      let row = div0("pp-row" & (if item.path in ppSelected: " selected" else: ""))
      row.setAttribute("data-path", item.path)
      row.setAttribute("data-kind", $item.kind)
      if ppBulkMode:
        let cb = h("input", "pp-cb")
        cb.typ = "checkbox"
        cb.checked = item.path in ppSelected
        cb.on("change", proc(e: Event) =
          if cb.checked: ppSelected.incl item.path else: ppSelected.excl item.path
          renderPagesListOnly())
        row.appendChild(cb)

      let main = div0("pp-row-main")
      let top = div0("pp-row-top")
      if item.kind == ckPage and item.depth > 0:
        top.appendChild(span("pp-indent", "—"))
      let icName = if item.path.toLowerAscii.endsWith(".md") or item.path.toLowerAscii.endsWith(".markdown"): "fileTypes/markdown" else: "fileTypes/html"
      top.appendChild(icon(icName, "ic pp-ic"))
      top.appendChild(span("pp-title", item.title))
      let kindTag = span("pp-kind " & $item.kind, if item.kind == ckPage: "Page" else: "Post")
      top.appendChild(kindTag)
      if item.status != csPublished:
        top.appendChild(span("pp-status st-" & $item.status, statusLabel(item.status)))
      else:
        top.appendChild(span("pp-status st-published", "Published"))
      main.appendChild(top)

      let meta = div0("pp-row-meta")
      meta.appendChild(span("pp-slug", item.slug))
      meta.appendChild(span("pp-path", item.path))
      if item.date.len > 0: meta.appendChild(span("pp-meta-chip", item.date))
      if item.kind == ckPost and item.categories.len > 0:
        meta.appendChild(span("pp-meta-chip cat", item.categories[0]))
      for tg in item.tags:
        meta.appendChild(span("pp-meta-chip tag", "#" & tg))
      meta.appendChild(span("pp-words", $item.wordCount & "w"))
      main.appendChild(meta)

      let rbar = div0("pp-row-route")
      if item.routePath.len > 0:
        let rbtn = h("button", "pp-route-chip linked", "⇄ " & (if item.routeMethods.len > 0: item.routeMethods & " " else: "") & item.routePath)
        rbtn.setAttribute("title", "Jump to server route in " & item.routeFile & ":" & $(item.routeLine + 1))
        rbtn.on("click", proc(e: Event) =
          e.stopPropagation()
          if openFile != nil and item.routeFile.len > 0:
            openFile(item.routeFile, max(0, item.routeLine), 0, true))
        rbar.appendChild(rbtn)
      else:
        let rbtn = h("button", "pp-route-chip unlinked", "+ Copy Route")
        rbtn.setAttribute("title", "No server route matched — click to copy Nim route snippet")
        rbtn.on("click", proc(e: Event) =
          e.stopPropagation()
          let fw = if ppCatalog.webGraph.servers.len > 0 and ppCatalog.webGraph.servers[0].framework == "flask": "flask" else: "nim"
          clipboardWrite(routeSnippetFor(item, fw))
          balloon("Copied " & fw.toUpperAscii & " route snippet for " & item.slug, "ok", 2600))
        rbar.appendChild(rbtn)
      main.appendChild(rbar)

      main.onClick(proc() =
        if openFile != nil: openFile(item.path, item.line, 0, true))
      row.appendChild(main)

      let acts = div0("pp-row-acts")
      let bEdit = h("button", "tool-btn pp-act")
      bEdit.appendChild(icon("actions/editSource"))
      bEdit.setAttribute("title", "Open in Editor")
      bEdit.on("click", proc(e: Event) =
        e.stopPropagation()
        if openFile != nil: openFile(item.path, item.line, 0, true))
      let bQuick = h("button", "tool-btn pp-act")
      bQuick.appendChild(icon("general/edit"))
      bQuick.setAttribute("title", "Quick Edit")
      bQuick.on("click", proc(e: Event) =
        e.stopPropagation()
        openQuickEditDialog(item))
      let bDiag = h("button", "tool-btn pp-act")
      bDiag.appendChild(icon("toolwindows/hierarchy"))
      bDiag.setAttribute("title", "Open Web Routes Diagram")
      bDiag.on("click", proc(e: Event) =
        e.stopPropagation()
        if openFile != nil: openFile("diagram://routes", -1, 0, true))
      let bDel = h("button", "tool-btn pp-act")
      bDel.appendChild(icon("general/delete"))
      bDel.setAttribute("title", "Delete")
      bDel.on("click", proc(e: Event) =
        e.stopPropagation()
        confirmDialog("Delete " & (if item.kind == ckPage: "Page" else: "Post"),
          "Delete " & item.path & "?", "Delete", proc() =
            tc("remove", "workspace", item.path, proc(j: JsonNode) =
              ppSelected.excl item.path
              balloon("Deleted " & item.path, "ok", 2200)
              if refreshProject != nil: refreshProject()),
          danger = true))
      acts.kids(bEdit, bQuick, bDiag, bDel)
      row.appendChild(acts)
      ppListEl.appendChild(row)

proc renderPagesPosts*(force = false) =
  if ppListEl.isNil: return
  let tw = toolWindow("pages")
  if not force and (tw == nil or shown[tw.side] != tw):
    ppDirty = true
    return
  ppDirty = false
  let sources = collectContentSources()
  let wg = analyzeWebRouting(sources)
  ppCatalog = analyzeContent(sources, wg)
  # Drop stale selections
  var valid = initHashSet[string]()
  for it in ppCatalog.items: valid.incl it.path
  var keep = initHashSet[string]()
  for p in ppSelected:
    if p in valid: keep.incl p
  ppSelected = keep
  renderPagesListOnly()

proc schedulePagesPostsRefresh*() =
  ppDirty = true
  let tw = toolWindow("pages")
  if tw == nil or shown[tw.side] != tw: return
  if ppRefreshTimer != 0: clearTimeout(ppRefreshTimer)
  ppRefreshTimer = setTimeout(280, proc() =
    ppRefreshTimer = 0
    renderPagesPosts(force = true))

proc buildPagesPosts*(tw: ToolWindow) =
  tw.headerButton("general/add", "New Page…", proc() = openNewContentDialog(ckPage))
  tw.headerButton("fileTypes/markdown", "New Post…", proc() = openNewContentDialog(ckPost))
  tw.headerButton("toolwindows/hierarchy", "Open Web Routes Diagram", proc() =
    if openFile != nil: openFile("diagram://routes", -1, 0, true))
  ppBulkBtn = tw.headerButton("actions/checked", "Bulk Select", proc() =
    ppBulkMode = not ppBulkMode
    if not ppBulkMode: ppSelected.clear()
    renderPagesListOnly())
  tw.headerButton("general/refresh", "Refresh Pages & Posts", proc() = renderPagesPosts(force = true))

  let wrap = div0("pp-wrap")
  ppTabsEl = div0("pp-tabs")
  ppPillsEl = div0("pp-pills")
  let controls = div0("pp-controls")
  ppSearchEl = h("input", "pp-search")
  ppSearchEl.setAttribute("placeholder", "Search pages, posts, slugs, routes…")
  ppSearchEl.setAttribute("spellcheck", "false")
  ppSearchEl.on("input", proc(e: Event) = renderPagesListOnly())
  ppCatEl = h("select", "pp-cat")
  ppCatEl.on("change", proc(e: Event) =
    ppCatFilter = ppCatEl.value
    renderPagesListOnly())
  controls.kids(ppSearchEl, ppCatEl)

  ppBulkBar = div0("pp-bulk-bar")
  ppBulkBar.hidden = true
  ppBulkCount = span("pp-bulk-count", "0 selected")
  let bSelAll = h("button", "pp-mini-btn", "All")
  bSelAll.onClick(proc() =
    let rows = filteredItems()
    if ppSelected.len == rows.len and rows.len > 0: ppSelected.clear()
    else:
      for r in rows: ppSelected.incl r.path
    renderPagesListOnly())
  let bPub = h("button", "pp-mini-btn", "Publish")
  bPub.onClick(proc() = bulkSetStatus("published"))
  let bDraft = h("button", "pp-mini-btn", "Draft")
  bDraft.onClick(proc() = bulkSetStatus("draft"))
  let bDel = h("button", "pp-mini-btn danger", "Delete")
  bDel.onClick(proc() = bulkDeleteSelected())
  ppBulkBar.kids(ppBulkCount, bSelAll, bPub, bDraft, bDel)

  ppListEl = div0("pp-list")
  ppListEl.setAttribute("tabindex", "0")
  wrap.kids(ppTabsEl, ppPillsEl, controls, ppBulkBar, ppListEl)
  tw.content.appendChild(wrap)
  renderPagesPosts(force = true)
