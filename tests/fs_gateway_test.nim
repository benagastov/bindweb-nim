## Server folders (server/fs_gateway.nim): what counts as a secret, which
## folders are skipped, and that paths cannot leave the folder.
##   nim c -r -d:ssl tests/fs_gateway_test.nim
import std/[os, json, strutils, sequtils]
import ../server/fs_gateway

proc check(name: string; ok: bool) =
  echo (if ok: "PASS " else: "FAIL "), name
  if not ok: quit 1

# credential values are caught…
for t in ["{\"authToken\": \"" & "a1b2c3d4e5f6a7b8c9d0e1f2" & "\"}",
          "SLACK = \"xoxb-" & "123456789012-abcdefghijkl\"",
          "OPENROUTER_API_KEY=sk-or-v1-" & "0123456789abcdef0123456789abcdef",
          "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n",
          "export GITHUB_TOKEN=ghp_" & "abcdefghijklmnopqrstuvwxyz0123",
          "{\"password\": 'hunter2hunter2hunter2'}",
          "aws = AKIA" & "2QXW7RTY4UIO3P5L"]:
  check("secret: " & t[0 ..< min(t.len, 32)].replace("\n", " "), holdsSecret(t))
# …but code and docs that only name them are not
for t in ["let tok = j{\"authToken\"}.getStr",
          "proc auth_token(): string = getEnv(\"SLACK_TOKEN\")",
          "Set `OPENROUTER_API_KEY=<your key>` in the env file.",
          "if token.len > 0: headers[\"Authorization\"] = \"Bearer \" & token",
          "{\"token\": \"\"}",
          "\"password\": \"short\"",
          "const MaxTokens = 4096\nCONTEXT_TOKENS=128000",
          "export ANTHROPIC_API_KEY=your_api_key_here",
          "let fake = \"xoxc-sandbox-f00ba4\"",
          "IDE_TLS_KEY=/etc/letsencrypt/live/x/privkey.pem",
          "if text.find(\"-----BEGIN \") >= 0 and \"PRIVATE KEY-----\" in line: discard",
          "{\"token\": \"abcdefghijklmnop\"}",
          "export CUSTOM_API_KEY=token-abc123"]:
  check("not secret: " & t[0 ..< min(t.len, 32)], not holdsSecret(t))
check("name: .env is secret", isSecret(".env") and isSecret("a/.env.local") and isSecret("k/server.pem"))
check("name: std/private is not", not isSecret("lib/std/private/since.nim") and not isSecret("src/main.nim"))

# a folder with a cache, a secret file and a link out
let tmp = getTempDir() / "fsgw-test-" & $getCurrentProcessId()
createDir(tmp / "proj" / "src"); createDir(tmp / "proj" / "nimcache"); createDir(tmp / "proj" / ".build")
writeFile(tmp / "proj" / "src" / "main.nim", "echo 1\n")
writeFile(tmp / "proj" / "nimcache" / "x.c", "int x;\n")
writeFile(tmp / "proj" / "accounts.json", "{\"authToken\": \"0123456789abcdef0123456789\"}")
createSymlink("/etc", tmp / "proj" / "etc")
writeFile(tmp / "roots.conf", "t | Test | " & tmp / "proj" & "\n")
writeFile(tmp / "tok", "0123456789abcdef0123456789abcdef")
putEnv("IDE_FS_ROOTS", tmp / "roots.conf"); putEnv("IDE_FS_TOKEN_FILE", tmp / "tok"); putEnv("IDE_FS_TRASH", tmp / "trash")
const T = "0123456789abcdef0123456789abcdef"
let (c0, a0) = handleFs("""{"op":"list","root":"t"}""", "nope-nope-nope-nope")
check("wrong token is 401", c0 == 401 and not a0["ok"].getBool)
let (_, all) = handleFs("""{"op":"readAll","root":"t"}""", T)
var paths: seq[string]
for r in all["rows"]: paths.add r["path"].getStr & (if r{"secret"}.getBool: "!" else: "")
check("caches skipped, link out skipped, credential file marked: " & paths.join(","),
      "src/main.nim" in paths and "accounts.json!" in paths and not paths.anyIt(it.startsWith("nimcache") or it.startsWith(".build") or it.startsWith("etc")))
check("credential file text not sent", all["files"].len == 1 and all["files"][0]["path"].getStr == "src/main.nim")
check("read of credential file refused", handleFs("""{"op":"read","root":"t","path":"accounts.json"}""", T)[0] == 403)
check("overwrite of credential file refused", handleFs("""{"op":"write","root":"t","path":"accounts.json","text":"x"}""", T)[0] == 403)
check("../ refused", handleFs("""{"op":"read","root":"t","path":"../tok"}""", T)[0] == 400)
check("link out refused", handleFs("""{"op":"read","root":"t","path":"etc/hostname"}""", T)[0] == 400)
check("write + remove to trash", handleFs("""{"op":"write","root":"t","path":"src/n/x.nim","text":"y"}""", T)[0] == 200 and
      handleFs("""{"op":"remove","root":"t","path":"src/n"}""", T)[0] == 200 and not dirExists(tmp / "proj/src/n") and dirExists(tmp / "trash"))
removeDir(tmp)
echo "fs gateway checks passed"
