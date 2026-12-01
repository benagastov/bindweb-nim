## Pure-Nim Pages & Posts analyzer, scaffolder, and Quick Edit patcher.
##
## Zero DOM/JS dependencies so both native `core_test` and `ide.wasm` share
## the exact same WordPress-style Pages & Posts catalog, paired directly with
## `arch_web.analyzeWebRouting` (the Web Routes diagram).

import std/[strutils, algorithm, sets, tables]
import arch_web

type
  ContentKind* = enum
    ckPage = "page"
    ckPost = "post"

  ContentStatus* = enum
    csPublished = "published"
    csDraft = "draft"
    csScheduled = "scheduled"
    csPrivate = "private"

  ContentItem* = object
    id*: string
    kind*: ContentKind
    title*: string
    slug*: string            ## normalized URL route slug, e.g. "/about", "/posts/hello-world"
    path*: string            ## project file path
    status*: ContentStatus
    author*: string
    date*: string
    categories*: seq[string]
    tags*: seq[string]
    parent*: string          ## parent page slug/name for hierarchical Pages
    depth*: int              ## 0 for top-level pages, 1+ for child pages
    excerpt*: string
    routePath*: string       ## matched server route path from WebRouteGraph, if any
    routeMethods*: string    ## e.g. "GET" or "GET, POST"
    routeFile*: string       ## server file handling this route
    routeLine*: int
    wordCount*: int
    line*: int               ## 0-based line of title

  ContentCatalog* = object
    items*: seq[ContentItem]
    pageCount*: int
    postCount*: int
    publishedCount*: int
    draftCount*: int
    scheduledCount*: int
    privateCount*: int
    categories*: seq[string]
    tags*: seq[string]
    webGraph*: WebRouteGraph

const
  PostDirHints = ["posts", "blog", "articles", "news", "journal", "updates"]
  PageDirHints = ["pages", "views", "templates", "web", "public", "site"]
  DocSkipNames = ["readme.md", "license.md", "changelog.md", "contributing.md", "notice.md",
                  "agents.md", "claude.md", "tutorial.md", "skill.md", "ai.md", "performance.md"]

proc extLower(p: string): string =
  let dot = p.rfind('.')
  let sl = max(p.rfind('/'), p.rfind('\\'))
  if dot > sl and dot >= 0: p[dot .. ^1].toLowerAscii else: ""

proc baseOf(p: string): string =
  let sl = max(p.rfind('/'), p.rfind('\\'))
  if sl >= 0: p[sl + 1 .. ^1] else: p

proc stemOf(p: string): string =
  let b = baseOf(p)
  let dot = b.rfind('.')
  if dot > 0: b[0 ..< dot] else: b

proc dirOf(p: string): string =
  let sl = max(p.rfind('/'), p.rfind('\\'))
  if sl > 0: p[0 ..< sl] else: ""

proc slugify*(raw: string): string =
  var s = raw.strip().toLowerAscii
  var outS = ""
  var dash = false
  for ch in s:
    if ch in {'a'..'z', '0'..'9'}:
      outS.add ch
      dash = false
    elif ch in {' ', '-', '_', '.', '/'}:
      if not dash and outS.len > 0:
        outS.add '-'
        dash = true
  outS = outS.strip(chars = {'-'})
  if outS.len == 0: "untitled" else: outS

proc normalizeSlug*(raw: string): string =
  var s = raw.strip().replace('\\', '/')
  if s.len == 0: return ""
  if not s.startsWith("/"): s = "/" & s
  while "//" in s: s = s.replace("//", "/")
  if s.len > 1 and s.endsWith("/"): s = s[0 .. ^2]
  s

proc parseStatus*(raw: string): ContentStatus =
  case raw.strip().toLowerAscii
  of "draft", "wip", "unpublished": csDraft
  of "scheduled", "future", "pending": csScheduled
  of "private", "hidden": csPrivate
  else: csPublished

proc statusLabel*(s: ContentStatus): string =
  case s
  of csPublished: "Published"
  of csDraft: "Draft"
  of csScheduled: "Scheduled"
  of csPrivate: "Private"

proc parseListVal(raw: string): seq[string] =
  var s = raw.strip()
  if s.startsWith("[") and s.endsWith("]"): s = s[1 .. ^2]
  for part in s.split(','):
    let v = part.strip().strip(chars = {'"', '\''})
    if v.len > 0 and v notin result: result.add v

proc extractFrontmatter*(text: string): tuple[meta: Table[string, string], bodyStartLine: int] =
  result.meta = initTable[string, string]()
  let lines = text.split('\n')
  if lines.len < 3 or lines[0].strip() != "---": return
  var endIdx = -1
  for i in 1 ..< min(lines.len, 60):
    let ln = lines[i].strip()
    if ln == "---" or ln == "...":
      endIdx = i
      break
    let colon = ln.find(':')
    if colon > 0:
      let k = ln[0 ..< colon].strip().toLowerAscii
      let v = ln[colon + 1 .. ^1].strip().strip(chars = {'"', '\''})
      if k.len > 0: result.meta[k] = v
  if endIdx > 0:
    result.bodyStartLine = endIdx + 1
  else:
    result.meta.clear()

proc extractHtmlTagText(html, tag: string): tuple[text: string, line: int] =
  let low = html.toLowerAscii
  let openTag = "<" & tag
  let closeTag = "</" & tag & ">"
  let a = low.find(openTag)
  if a < 0: return ("", 0)
  let gt = html.find('>', a)
  if gt < 0: return ("", 0)
  let b = low.find(closeTag, gt + 1)
  if b < 0: return ("", 0)
  var inner = html[gt + 1 ..< b].strip()
  var clean = ""
  var inTag = false
  for ch in inner:
    if ch == '<': inTag = true
    elif ch == '>': inTag = false
    elif not inTag: clean.add ch
  let ln = html[0 ..< a].count('\n')
  (clean.strip(), ln)

proc extractHtmlMeta*(html: string): Table[string, string] =
  result = initTable[string, string]()
  let low = html.toLowerAscii
  var pos = 0
  while true:
    let a = low.find("<meta", pos)
    if a < 0: break
    let b = html.find('>', a)
    if b < 0: break
    let tag = html[a .. b]
    let tlow = low[a .. b]
    proc attrVal(attrName: string): string =
      for q in ['"', '\'']:
        let needle = attrName & "=" & $q
        let idx = tlow.find(needle)
        if idx >= 0:
          let s = idx + needle.len
          let e = tag.find(q, s)
          if e > s: return tag[s ..< e].strip()
      ""
    let nm = attrVal("name").toLowerAscii
    let ct = attrVal("content")
    if nm.len > 0 and ct.len > 0: result[nm] = ct
    pos = b + 1
  pos = 0
  while true:
    let a = html.find("<!--", pos)
    if a < 0: break
    let b = html.find("-->", a + 4)
    if b < 0: break
    let inside = html[a + 4 ..< b].strip()
    let colon = inside.find(':')
    if colon > 0 and colon < 24:
      let k = inside[0 ..< colon].strip().toLowerAscii
      if k in ["status", "slug", "type", "kind", "category", "categories", "tags", "parent", "author", "date"]:
        let v = inside[colon + 1 .. ^1].strip()
        if v.len > 0 and not result.hasKey(k): result[k] = v
    pos = b + 3

proc countWords(s: string): int =
  var inW = false
  var inTag = false
  for ch in s:
    if ch == '<': inTag = true; inW = false; continue
    if ch == '>': inTag = false; continue
    if inTag: continue
    if ch.isAlphaNumeric:
      if not inW:
        inc result
        inW = true
    else:
      inW = false

proc hasDatePrefix(stem: string): bool =
  if stem.len >= 11 and stem[4] == '-' and stem[7] == '-' and stem[10] == '-':
    for idx in [0, 1, 2, 3, 5, 6, 8, 9]:
      if stem[idx] notin {'0'..'9'}: return false
    return true
  false

proc titleFromStem(stem: string): string =
  var s = stem
  if hasDatePrefix(s): s = s[11 .. ^1]
  var parts: seq[string]
  for w in s.replace('-', ' ').replace('_', ' ').splitWhitespace:
    if w.len > 0: parts.add w[0].toUpperAscii & w[1 .. ^1]
  if parts.len > 0: parts.join(" ") else: stem

proc defaultSlugFor(path: string; kind: ContentKind): string =
  let norm = path.replace('\\', '/')
  let stem = stemOf(norm)
  let dir = dirOf(norm)
  if kind == ckPost:
    let cleanStem = if hasDatePrefix(stem): stem[11 .. ^1] else: stem
    return normalizeSlug("/posts/" & cleanStem)
  if stem.toLowerAscii == "index":
    if dir.len == 0 or dir.toLowerAscii in PageDirHints: return "/"
    return normalizeSlug("/" & dir)
  if dir.len > 0:
    let firstSeg = dir.split('/')[0].toLowerAscii
    if firstSeg in PageDirHints:
      let rest = if dir.len > firstSeg.len: dir[firstSeg.len + 1 .. ^1] else: ""
      if rest.len > 0: return normalizeSlug("/" & rest & "/" & stem)
      return normalizeSlug("/" & stem)
    return normalizeSlug("/" & dir & "/" & stem)
  normalizeSlug("/" & stem)

proc matchRoute(item: ContentItem; wg: WebRouteGraph): int =
  let baseLow = baseOf(item.path).toLowerAscii
  let pathLow = item.path.replace('\\', '/').toLowerAscii
  let slugLow = item.slug.toLowerAscii
  var best = -1
  var bestScore = 0
  for i, r in wg.routes:
    var sc = 0
    if r.servesPage.len > 0:
      let sp = r.servesPage.replace('\\', '/').toLowerAscii
      if sp == pathLow: sc = 100
      elif baseOf(sp) == baseLow: sc = 85
    let rp = r.path.toLowerAscii
    if sc == 0:
      if rp == slugLow: sc = 90
      elif rp == "/" and baseLow == "index.html": sc = 80
      elif item.kind == ckPost and (rp.startsWith("/posts/:") or rp.startsWith("/blog/:") or rp.startsWith("/articles/:")): sc = 65
      elif rp.endsWith("/" & baseLow): sc = 75
    if sc > bestScore:
      bestScore = sc
      best = i
  best

proc analyzeContent*(sources: seq[WebSourceFile]; wg: WebRouteGraph): ContentCatalog =
  result.webGraph = wg
  var catSet = initHashSet[string]()
  var tagSet = initHashSet[string]()
  var items: seq[ContentItem]

  for s in sources:
    if isExcludedWebArchPath(s.path): continue
    let ext = extLower(s.path)
    if ext notin [".html", ".htm", ".md", ".markdown"]: continue
    let norm = s.path.replace('\\', '/')
    let lowBase = baseOf(norm).toLowerAscii
    let segs = dirOf(norm).toLowerAscii.split('/')

    var meta: Table[string, string]
    var bodyStart = 0
    var title = ""
    var titleLine = 0
    var excerpt = ""
    var bodyForWords = s.text

    if ext in [".md", ".markdown"]:
      let fm = extractFrontmatter(s.text)
      meta = fm.meta
      bodyStart = fm.bodyStartLine
      let lines = s.text.split('\n')
      if meta.hasKey("title"): title = meta["title"]
      for i in bodyStart ..< lines.len:
        let ln = lines[i].strip()
        if ln.len == 0: continue
        if title.len == 0 and ln.startsWith("#"):
          title = ln.strip(chars = {'#', ' '})
          titleLine = i
        elif excerpt.len == 0 and not ln.startsWith("#") and not ln.startsWith("```"):
          excerpt = if ln.len > 120: ln[0 ..< 120] & "…" else: ln
        if title.len > 0 and excerpt.len > 0: break
      if bodyStart > 0 and bodyStart < lines.len:
        bodyForWords = lines[bodyStart .. ^1].join("\n")
    else:
      meta = extractHtmlMeta(s.text)
      if meta.hasKey("title"): title = meta["title"]
      if title.len == 0:
        let t = extractHtmlTagText(s.text, "title")
        if t.text.len > 0: title = t.text; titleLine = t.line
      if title.len == 0:
        let h1 = extractHtmlTagText(s.text, "h1")
        if h1.text.len > 0: title = h1.text; titleLine = h1.line
      if meta.hasKey("description"): excerpt = meta["description"]
      else:
        let p = extractHtmlTagText(s.text, "p")
        if p.text.len > 0:
          excerpt = if p.text.len > 120: p.text[0 ..< 120] & "…" else: p.text

    let explicitType = meta.getOrDefault("type", meta.getOrDefault("kind", "")).toLowerAscii
    var isPostDir = false
    var isPageDir = false
    for seg in segs:
      if seg in PostDirHints: isPostDir = true
      if seg in PageDirHints: isPageDir = true

    if ext in [".md", ".markdown"] and explicitType.len == 0 and not isPostDir and not isPageDir:
      if lowBase in DocSkipNames: continue
      if meta.len == 0 and not hasDatePrefix(stemOf(norm)): continue

    let kind = if explicitType == "post": ckPost
               elif explicitType == "page": ckPage
               elif isPostDir or hasDatePrefix(stemOf(norm)): ckPost
               else: ckPage

    if title.len == 0: title = titleFromStem(stemOf(norm))
    let rawSlug = meta.getOrDefault("slug", meta.getOrDefault("route", meta.getOrDefault("permalink", "")))
    let slug = if rawSlug.len > 0: normalizeSlug(rawSlug) else: defaultSlugFor(norm, kind)
    let status = parseStatus(meta.getOrDefault("status", "published"))
    var date = meta.getOrDefault("date", "")
    if date.len == 0 and hasDatePrefix(stemOf(norm)):
      date = stemOf(norm)[0 ..< 10]
    let author = meta.getOrDefault("author", "")
    var cats = parseListVal(meta.getOrDefault("categories", meta.getOrDefault("category", "")))
    if cats.len == 0 and kind == ckPost:
      if segs.len >= 2 and segs[0] in PostDirHints and segs[1].len > 0:
        cats.add titleFromStem(segs[1])
      else:
        cats.add "Uncategorized"
    let tags = parseListVal(meta.getOrDefault("tags", meta.getOrDefault("tag", "")))
    var parent = meta.getOrDefault("parent", "")
    if parent.len == 0 and kind == ckPage:
      if segs.len >= 2 and segs[0] in PageDirHints and segs[1].len > 0:
        parent = segs[1]
      elif segs.len >= 1 and segs[0].len > 0 and segs[0] notin PageDirHints:
        parent = segs[0]

    var item = ContentItem(
      id: (if kind == ckPage: "page:" else: "post:") & norm,
      kind: kind,
      title: title,
      slug: slug,
      path: norm,
      status: status,
      author: author,
      date: date,
      categories: cats,
      tags: tags,
      parent: parent,
      depth: (if parent.len > 0: 1 else: 0),
      excerpt: excerpt,
      routeLine: -1,
      wordCount: countWords(bodyForWords),
      line: titleLine
    )
    let rIdx = matchRoute(item, wg)
    if rIdx >= 0:
      let r = wg.routes[rIdx]
      item.routePath = r.path
      item.routeMethods = r.methods.join(", ")
      item.routeFile = r.file
      item.routeLine = r.line
    for c in item.categories: catSet.incl c
    for t in item.tags: tagSet.incl t
    case item.kind
    of ckPage: inc result.pageCount
    of ckPost: inc result.postCount
    case item.status
    of csPublished: inc result.publishedCount
    of csDraft: inc result.draftCount
    of csScheduled: inc result.scheduledCount
    of csPrivate: inc result.privateCount
    items.add item

  items.sort(proc(a, b: ContentItem): int =
    if a.kind != b.kind: return cmp(ord(a.kind), ord(b.kind))
    if a.kind == ckPage:
      let pa = if a.parent.len > 0: a.parent.toLowerAscii & "/" & a.title.toLowerAscii else: a.title.toLowerAscii
      let pb = if b.parent.len > 0: b.parent.toLowerAscii & "/" & b.title.toLowerAscii else: b.title.toLowerAscii
      return cmp(pa, pb)
    if a.date != b.date: return cmp(b.date, a.date)
    cmp(a.title.toLowerAscii, b.title.toLowerAscii))

  result.items = items
  for c in catSet: result.categories.add c
  result.categories.sort(proc(a, b: string): int = cmp(a.toLowerAscii, b.toLowerAscii))
  for t in tagSet: result.tags.add t
  result.tags.sort(proc(a, b: string): int = cmp(a.toLowerAscii, b.toLowerAscii))

proc scaffoldNewPage*(title, rawSlug, parent, status, format: string): tuple[path, content: string] =
  let t = if title.strip().len > 0: title.strip() else: "New Page"
  let slName = slugify(if rawSlug.strip().len > 0: rawSlug else: t)
  let normSlug = normalizeSlug(if rawSlug.strip().len > 0: rawSlug else: "/" & slName)
  let st = $parseStatus(status)
  let par = parent.strip().strip(chars = {'/'})
  let isMd = format.toLowerAscii in ["md", "markdown"]
  let folder = if par.len > 0: "pages/" & slugify(par) else: "pages"
  let filePath = folder & "/" & slName & (if isMd: ".md" else: ".html")
  if isMd:
    var lines = @[
      "---",
      "type: page",
      "title: \"" & t.replace("\"", "'") & "\"",
      "slug: \"" & normSlug & "\"",
      "status: " & st
    ]
    if par.len > 0: lines.add "parent: \"" & par & "\""
    lines.add "---"
    lines.add ""
    lines.add "# " & t
    lines.add ""
    lines.add "Write your page content here."
    lines.add ""
    return (filePath, lines.join("\n"))
  var metas = @[
    "  <meta charset=\"utf-8\">",
    "  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">",
    "  <title>" & t & "</title>",
    "  <meta name=\"type\" content=\"page\">",
    "  <meta name=\"slug\" content=\"" & normSlug & "\">",
    "  <meta name=\"status\" content=\"" & st & "\">"
  ]
  if par.len > 0: metas.add "  <meta name=\"parent\" content=\"" & par & "\">"
  let html = "<!doctype html>\n<html lang=\"en\">\n<head>\n" & metas.join("\n") &
    "\n</head>\n<body>\n  <main>\n    <h1>" & t & "</h1>\n    <p>Start building your page here.</p>\n  </main>\n</body>\n</html>\n"
  (filePath, html)

proc scaffoldNewPost*(title, rawSlug, category, tags, status, date, format: string): tuple[path, content: string] =
  let t = if title.strip().len > 0: title.strip() else: "Untitled Post"
  let slName = slugify(if rawSlug.strip().len > 0: rawSlug else: t)
  let normSlug = normalizeSlug(if rawSlug.strip().len > 0: rawSlug else: "/posts/" & slName)
  let st = $parseStatus(status)
  let cat = if category.strip().len > 0: category.strip() else: "General"
  let dt = if date.strip().len > 0: date.strip() else: "2026-11-30"
  let tagList = parseListVal(tags)
  let isHtml = format.toLowerAscii in ["html", "htm"]
  let filePath = "posts/" & slName & (if isHtml: ".html" else: ".md")
  if isHtml:
    let html = "<!doctype html>\n<html lang=\"en\">\n<head>\n" &
      "  <meta charset=\"utf-8\">\n" &
      "  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" &
      "  <title>" & t & "</title>\n" &
      "  <meta name=\"type\" content=\"post\">\n" &
      "  <meta name=\"slug\" content=\"" & normSlug & "\">\n" &
      "  <meta name=\"status\" content=\"" & st & "\">\n" &
      "  <meta name=\"date\" content=\"" & dt & "\">\n" &
      "  <meta name=\"categories\" content=\"" & cat & "\">\n" &
      (if tagList.len > 0: "  <meta name=\"tags\" content=\"" & tagList.join(", ") & "\">\n" else: "") &
      "</head>\n<body>\n  <article>\n    <h1>" & t & "</h1>\n    <p>Write your post here.</p>\n  </article>\n</body>\n</html>\n"
    return (filePath, html)
  var lines = @[
    "---",
    "type: post",
    "title: \"" & t.replace("\"", "'") & "\"",
    "slug: \"" & normSlug & "\"",
    "status: " & st,
    "date: " & dt,
    "categories: [" & cat & "]"
  ]
  if tagList.len > 0: lines.add "tags: [" & tagList.join(", ") & "]"
  lines.add "---"
  lines.add ""
  lines.add "# " & t
  lines.add ""
  lines.add "Write your post content here."
  lines.add ""
  (filePath, lines.join("\n"))

proc setHtmlMeta(html, name, value: string): string =
  let low = html.toLowerAscii
  let pat1 = "name=\"" & name.toLowerAscii & "\""
  let pat2 = "name='" & name.toLowerAscii & "'"
  var at = low.find(pat1)
  if at < 0: at = low.find(pat2)
  if at >= 0:
    let startTag = html.rfind('<', 0, at)
    let endTag = html.find('>', at)
    if startTag >= 0 and endTag > startTag:
      let repl = if value.len > 0: "<meta name=\"" & name & "\" content=\"" & value.replace("\"", "&quot;") & "\">" else: ""
      return html[0 ..< startTag] & repl & html[endTag + 1 .. ^1]
  if value.len == 0: return html
  let metaLine = "  <meta name=\"" & name & "\" content=\"" & value.replace("\"", "&quot;") & "\">\n"
  let headEnd = low.find("</head>")
  if headEnd >= 0:
    return html[0 ..< headEnd] & metaLine & html[headEnd .. ^1]
  let headStart = low.find("<head>")
  if headStart >= 0:
    return html[0 ..< headStart + 6] & "\n" & metaLine & html[headStart + 6 .. ^1]
  "<!-- " & name & ": " & value & " -->\n" & html

proc applyQuickEdit*(content, path, title, slug, status, category, tags, parent: string): string =
  let ext = extLower(path)
  let st = $parseStatus(status)
  let sl = if slug.strip().len > 0: normalizeSlug(slug) else: ""
  if ext in [".md", ".markdown"]:
    let lines = content.split('\n')
    var metaLines: seq[string]
    var bodyLines: seq[string]
    var seen = initHashSet[string]()
    let hasFm = lines.len >= 3 and lines[0].strip() == "---"
    var fmEnd = -1
    if hasFm:
      for i in 1 ..< min(lines.len, 60):
        if lines[i].strip() in ["---", "..."]:
          fmEnd = i
          break
    if fmEnd > 0:
      for i in 1 ..< fmEnd:
        let ln = lines[i]
        let colon = ln.find(':')
        if colon > 0:
          let k = ln[0 ..< colon].strip().toLowerAscii
          case k
          of "title":
            metaLines.add "title: \"" & title.strip().replace("\"", "'") & "\""
            seen.incl "title"
          of "slug", "route", "permalink":
            if sl.len > 0: metaLines.add k & ": \"" & sl & "\""
            seen.incl "slug"
          of "status":
            metaLines.add "status: " & st
            seen.incl "status"
          of "category", "categories":
            if category.strip().len > 0:
              metaLines.add "categories: [" & parseListVal(category).join(", ") & "]"
            seen.incl "categories"
          of "tag", "tags":
            if tags.strip().len > 0:
              metaLines.add "tags: [" & parseListVal(tags).join(", ") & "]"
            seen.incl "tags"
          of "parent":
            if parent.strip().len > 0:
              metaLines.add "parent: \"" & parent.strip() & "\""
            seen.incl "parent"
          else:
            metaLines.add ln
        else:
          metaLines.add ln
      if fmEnd + 1 < lines.len: bodyLines = lines[fmEnd + 1 .. ^1]
    else:
      bodyLines = lines
    if "title" notin seen and title.strip().len > 0: metaLines.add "title: \"" & title.strip().replace("\"", "'") & "\""
    if "slug" notin seen and sl.len > 0: metaLines.add "slug: \"" & sl & "\""
    if "status" notin seen: metaLines.add "status: " & st
    if "categories" notin seen and category.strip().len > 0: metaLines.add "categories: [" & parseListVal(category).join(", ") & "]"
    if "tags" notin seen and tags.strip().len > 0: metaLines.add "tags: [" & parseListVal(tags).join(", ") & "]"
    if "parent" notin seen and parent.strip().len > 0: metaLines.add "parent: \"" & parent.strip() & "\""
    return "---\n" & metaLines.join("\n") & "\n---\n" & bodyLines.join("\n")

  var outH = content
  if title.strip().len > 0:
    let low = outH.toLowerAscii
    let a = low.find("<title>")
    let b = if a >= 0: low.find("</title>", a + 7) else: -1
    if a >= 0 and b > a:
      outH = outH[0 ..< a + 7] & title.strip() & outH[b .. ^1]
    else:
      outH = setHtmlMeta(outH, "title", title.strip())
  if sl.len > 0: outH = setHtmlMeta(outH, "slug", sl)
  outH = setHtmlMeta(outH, "status", st)
  if category.strip().len > 0: outH = setHtmlMeta(outH, "categories", parseListVal(category).join(", "))
  if tags.strip().len > 0: outH = setHtmlMeta(outH, "tags", parseListVal(tags).join(", "))
  if parent.strip().len > 0: outH = setHtmlMeta(outH, "parent", parent.strip())
  outH

proc routeSnippetFor*(item: ContentItem; framework = "nim"): string =
  let sl = if item.slug.len > 0: item.slug else: "/" & slugify(item.title)
  if framework == "flask":
    return "@app.get(\"" & sl & "\")\ndef " & slugify(item.title).replace('-', '_') &
      "():\n    return send_from_directory(\".\", \"" & item.path & "\")\n"
  "if path == \"" & sl & "\" and req.reqMethod == HttpGet:\n" &
    "  await req.respond(Http200, readFile(\"" & item.path & "\"), newHttpHeaders({\"Content-Type\": \"text/html; charset=utf-8\"}))\n" &
    "  return\n"
