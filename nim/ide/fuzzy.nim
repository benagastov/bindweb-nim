## The matcher behind Search Everywhere, Go to File and completion, in the
## IntelliJ manner: "cmp" finds compileToWasm, "fb" finds fooBar and
## foo_bar, "ws/ma" finds workspace/main.nim. Letters must appear in order;
## starts of words and runs score higher; case matters only for an
## upper-case pattern letter.

import std/strutils

type Match* = object
  ok*: bool
  score*: int
  hits*: seq[int]   ## matched byte positions in the candidate

proc isWordStart(s: string, i: int): bool =
  if i == 0: return true
  let p = s[i - 1]
  let c = s[i]
  (p in {'_', '-', '.', '/', ' ', '\\', '[', '('} and c != p) or
    (c in {'A'..'Z'} and p in {'a'..'z', '0'..'9'}) or
    (c in {'0'..'9'} and p notin {'0'..'9'})

proc fuzzyMatch*(pattern, candidate: string, strict = false): Match =
  ## Greedy match that prefers word starts, falling back to any letter.
  ## Strict (IntelliJ's camel humps): a letter continues the previous match
  ## or starts a word, nothing in between.
  let pat = pattern.strip
  if pat.len == 0: return Match(ok: true, score: 0)
  var hits: seq[int]
  var score = 0
  var ci = 0
  var prev = -2
  var pi = 0
  while pi < pat.len:
    let pc = pat[pi]
    if pc == ' ' or pc == '*': inc pi; continue
    let want = toLowerAscii(pc)
    let exactCase = pc in {'A'..'Z'}
    # Prefer the next word start that matches, else the next letter (only
    # right after the previous match, so humps are not split arbitrarily).
    var found = -1
    if prev >= 0 and prev + 1 < candidate.len and toLowerAscii(candidate[prev + 1]) == want and
        (not exactCase or candidate[prev + 1] == pc):
      found = prev + 1
    else:
      var j = ci
      while j < candidate.len:
        if toLowerAscii(candidate[j]) == want and (not exactCase or candidate[j] == pc) and isWordStart(candidate, j):
          found = j; break
        inc j
      if found < 0 and not strict:
        j = ci
        while j < candidate.len:
          if toLowerAscii(candidate[j]) == want and (not exactCase or candidate[j] == pc):
            found = j; break
          inc j
    if found < 0: return Match(ok: false)
    if found == prev + 1: score += 15
    if isWordStart(candidate, found): score += 10
    if candidate[found] == pc: score += 1
    if found == 0: score += 8
    hits.add found
    prev = found
    ci = found + 1
    inc pi
  score -= candidate.len div 4
  if candidate.len == pat.len: score += 20
  Match(ok: true, score: score, hits: hits)

proc pathMatch*(pattern, path: string): Match =
  ## Matches the file name first; a pattern with '/' also matches folders.
  let slash = path.rfind('/')
  let name = path[slash + 1 .. ^1]
  if '/' notin pattern:
    var m = fuzzyMatch(pattern, name)
    if m.ok:
      for h in m.hits.mitems: h += slash + 1
      m.score += 30
      return m
    return fuzzyMatch(pattern, path)
  fuzzyMatch(pattern.replace("/", ""), path)
