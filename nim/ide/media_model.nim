## Pure-Nim Media Library model: media classification, MIME & size helpers,
## context-aware editor insert snippets, and attachment metadata persistence.
##
## Zero DOM/JS dependencies so native `core_test` and `ide.wasm` share it.

import std/[strutils, json, tables, algorithm]

type
  MediaKind* = enum
    mkImage = "image"
    mkVideo = "video"
    mkAudio = "audio"
    mkFont = "font"
    mkDoc = "document"
    mkOther = "other"

  MediaMeta* = object
    title*: string
    alt*: string
    caption*: string
    description*: string

  MediaItem* = object
    path*: string
    name*: string
    ext*: string
    kind*: MediaKind
    mime*: string
    size*: int
    meta*: MediaMeta

const
  ImageExts* = [".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".ico", ".bmp", ".avif"]
  VideoExts* = [".mp4", ".webm", ".mov", ".ogv", ".m4v"]
  AudioExts* = [".mp3", ".wav", ".ogg", ".m4a", ".flac", ".aac"]
  FontExts* = [".woff", ".woff2", ".ttf", ".otf"]
  DocMediaExts* = [".pdf"]
  MediaFolderHints = ["media", "assets", "images", "img", "uploads", "audio", "video", "fonts", "static"]

proc mediaExt*(path: string): string =
  let dot = path.rfind('.')
  let sl = max(path.rfind('/'), path.rfind('\\'))
  if dot > sl and dot >= 0: path[dot .. ^1].toLowerAscii else: ""

proc mediaBase*(path: string): string =
  let sl = max(path.rfind('/'), path.rfind('\\'))
  if sl >= 0: path[sl + 1 .. ^1] else: path

proc mediaStem*(path: string): string =
  let b = mediaBase(path)
  let dot = b.rfind('.')
  if dot > 0: b[0 ..< dot] else: b

proc classifyMedia*(path: string): MediaKind =
  let ext = mediaExt(path)
  if ext in ImageExts: mkImage
  elif ext in VideoExts: mkVideo
  elif ext in AudioExts: mkAudio
  elif ext in FontExts: mkFont
  elif ext in DocMediaExts: mkDoc
  else: mkOther

proc isMediaFile*(path: string): bool =
  let ext = mediaExt(path)
  if ext in ImageExts or ext in VideoExts or ext in AudioExts or ext in FontExts or ext in DocMediaExts:
    return true
  if ext in [".zip", ".csv", ".txt"]:
    let low = path.replace('\\', '/').toLowerAscii
    for seg in low.split('/'):
      if seg in MediaFolderHints: return true
  false

proc mediaMime*(path: string): string =
  case mediaExt(path)
  of ".png": "image/png"
  of ".jpg", ".jpeg": "image/jpeg"
  of ".gif": "image/gif"
  of ".webp": "image/webp"
  of ".svg": "image/svg+xml"
  of ".ico": "image/x-icon"
  of ".bmp": "image/bmp"
  of ".avif": "image/avif"
  of ".mp4", ".m4v": "video/mp4"
  of ".webm": "video/webm"
  of ".mov": "video/quicktime"
  of ".ogv": "video/ogg"
  of ".mp3": "audio/mpeg"
  of ".wav": "audio/wav"
  of ".ogg": "audio/ogg"
  of ".m4a": "audio/mp4"
  of ".flac": "audio/flac"
  of ".aac": "audio/aac"
  of ".woff": "font/woff"
  of ".woff2": "font/woff2"
  of ".ttf": "font/ttf"
  of ".otf": "font/otf"
  of ".pdf": "application/pdf"
  of ".zip": "application/zip"
  of ".csv": "text/csv"
  else: "application/octet-stream"

proc mediaKindLabel*(k: MediaKind): string =
  case k
  of mkImage: "Image"
  of mkVideo: "Video"
  of mkAudio: "Audio"
  of mkFont: "Font"
  of mkDoc: "Document"
  of mkOther: "File"

proc formatMediaSize*(bytes: int): string =
  if bytes < 1024: $bytes & " B"
  elif bytes < 1024 * 1024:
    let kb = float(bytes) / 1024.0
    formatFloat(kb, ffDecimal, 1) & " KB"
  else:
    let mb = float(bytes) / (1024.0 * 1024.0)
    formatFloat(mb, ffDecimal, 2) & " MB"

proc escAttr(s: string): string =
  s.multiReplace(("&", "&amp;"), ("\"", "&quot;"), ("<", "&lt;"), (">", "&gt;"))

proc snippetHtml*(item: MediaItem): string =
  let alt = if item.meta.alt.len > 0: item.meta.alt
            elif item.meta.title.len > 0: item.meta.title
            else: mediaStem(item.path).replace('-', ' ').replace('_', ' ')
  case item.kind
  of mkImage:
    let img = "<img src=\"" & escAttr(item.path) & "\" alt=\"" & escAttr(alt) & "\" loading=\"lazy\">"
    if item.meta.caption.len > 0:
      "<figure>\n  " & img & "\n  <figcaption>" & escAttr(item.meta.caption) & "</figcaption>\n</figure>"
    else: img
  of mkVideo:
    "<video controls preload=\"metadata\" src=\"" & escAttr(item.path) & "\"></video>"
  of mkAudio:
    "<audio controls preload=\"metadata\" src=\"" & escAttr(item.path) & "\"></audio>"
  of mkFont:
    "@font-face { font-family: \"" & escAttr(alt) & "\"; src: url(\"" & escAttr(item.path) & "\"); }"
  else:
    "<a href=\"" & escAttr(item.path) & "\">" & escAttr(alt) & "</a>"

proc snippetMarkdown*(item: MediaItem): string =
  let alt = if item.meta.alt.len > 0: item.meta.alt
            elif item.meta.title.len > 0: item.meta.title
            else: mediaStem(item.path)
  if item.kind == mkImage:
    "![" & alt & "](" & item.path & ")"
  else:
    "[" & alt & "](" & item.path & ")"

proc snippetForPath*(item: MediaItem; targetPath: string): string =
  case mediaExt(targetPath)
  of ".html", ".htm", ".xml", ".svg", ".vue", ".svelte", ".jsx", ".tsx", ".j2", ".jinja", ".jinja2":
    snippetHtml(item)
  of ".css", ".scss", ".sass", ".less":
    if item.kind == mkFont: snippetHtml(item)
    else: "url('" & item.path & "')"
  of ".nim", ".js", ".mjs", ".cjs", ".ts", ".json", ".py", ".c", ".h", ".cpp":
    "\"" & item.path & "\""
  else:
    snippetMarkdown(item)

proc parseMediaMetaMap*(raw: string): Table[string, MediaMeta] =
  result = initTable[string, MediaMeta]()
  if raw.strip().len == 0: return
  try:
    let j = parseJson(raw)
    if j.kind == JObject:
      for k, v in j.pairs:
        if v.kind == JObject:
          result[k] = MediaMeta(
            title: v{"title"}.getStr,
            alt: v{"alt"}.getStr,
            caption: v{"caption"}.getStr,
            description: v{"description"}.getStr
          )
  except CatchableError: discard

proc serializeMediaMetaMap*(m: Table[string, MediaMeta]): string =
  var obj = newJObject()
  for k, v in m.pairs:
    if v.title.len > 0 or v.alt.len > 0 or v.caption.len > 0 or v.description.len > 0:
      obj[k] = %*{"title": v.title, "alt": v.alt, "caption": v.caption, "description": v.description}
  $obj

proc collectMediaItems*(entries: seq[tuple[path: string, size: int, dir: bool, secret: bool]];
                        metaMap: Table[string, MediaMeta]): seq[MediaItem] =
  for e in entries:
    if e.dir or e.secret: continue
    if not isMediaFile(e.path): continue
    let k = classifyMedia(e.path)
    var item = MediaItem(
      path: e.path,
      name: mediaBase(e.path),
      ext: mediaExt(e.path),
      kind: k,
      mime: mediaMime(e.path),
      size: e.size,
      meta: metaMap.getOrDefault(e.path)
    )
    if item.meta.title.len == 0:
      item.meta.title = mediaStem(e.path).replace('-', ' ').replace('_', ' ')
    result.add item
  result.sort(proc(a, b: MediaItem): int =
    if a.kind != b.kind: return cmp(ord(a.kind), ord(b.kind))
    cmp(a.path.toLowerAscii, b.path.toLowerAscii))
