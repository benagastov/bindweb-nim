#!/usr/bin/env python3
r"""Zero-dependency cross-platform local server for the Nim BindWeb WASM IDE.

Runs with Python 3 standard library only (no pip, no Flask, no Nim required)
on Windows, Linux, and macOS. Serves `dist/` AND implements the exact same
`POST /api/fs` protocol as `ideserve.nim` and `ide_fs_flask.py` (Option B),
so you can open, edit, and diagram real folders on your machine.

Quick usage:
  python3 server/ide_local_server.py --dir /path/to/my-project --local-open
  py      server\ide_local_server.py --dir C:\Users\you\my-project --local-open
"""

import argparse
import base64
import datetime
import hmac
import json
import mimetypes
import os
import re
import secrets
import shutil
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_FILE_BYTES = 1024 * 1024
MAX_TOTAL_BYTES = 48 * 1024 * 1024
MAX_FILES = 4000

SKIP_DIRS = {
    ".git", ".hg", ".svn", "node_modules", "__pycache__", ".venv", "venv",
    "nimcache", "dist", ".cache", "target", "vendor",
}

SECRET_BASENAMES = {
    ".env", "env", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
    ".npmrc", ".pypirc", ".netrc", "credentials", "secrets", "vault.key",
}
SECRET_EXTS = {".pem", ".key", ".p12", ".pfx", ".jks", ".kdbx", ".keystore", ".ppk", ".ovpn"}
SECRET_PARTS = ("secret", "token", "passwd", "password", "credential", "apikey", "api_key", "auth_key", "privkey", "private_key")

SECRET_KEY_RE = re.compile(
    r'''(?i)(?:api[_-]?key|access[_-]?token|auth[_-]?token|refresh[_-]?token|'''
    r'''bot[_-]?token|client[_-]?secret|secret[_-]?key|private[_-]?key|'''
    r'''signing[_-]?key|password|passwd|session[_-]?secret|jwt[_-]?secret)'''
    r'''["']?\s*[:=]\s*["']?([^\s"',;}\])]{16,})'''
)
SECRET_PREFIX_RE = re.compile(
    r"(?:-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----|"
    + r"\b" + "xo" + r"x[bpoas]-[A-Za-z0-9-]{10,}|"
    + r"\bsk-(?:or-v1-|ant-|proj-)?[A-Za-z0-9_-]{20,}|"
    + r"\bgh[pousr]_[A-Za-z0-9]{20,}|"
    + r"\bAKIA[0-9A-Z]{16}\b)"
)
PLACEHOLDER_WORDS = ("example", "placeholder", "changeme", "your_", "<your", "dummy", "sample", "fake", "sandbox", "abcdef")

MIME_EXTRA = {
    ".html": "text/html; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".mjs": "application/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".wasm": "application/wasm",
    ".svg": "image/svg+xml",
    ".json": "application/json; charset=utf-8",
    ".woff2": "font/woff2",
    ".tar": "application/octet-stream",
    ".png": "image/png",
    ".ico": "image/x-icon",
}


def is_loopback(host: str) -> bool:
    return host in ("127.0.0.1", "localhost", "::1")


def clean_rel(path: str) -> str:
    if not path:
        return ""
    p = path.replace("\\", "/").strip("/")
    if not p or "\x00" in p or ":" in p.split("/")[0]:
        raise ValueError("bad path")
    parts = []
    for seg in p.split("/"):
        if not seg or seg == ".":
            continue
        if seg == "..":
            raise ValueError("path escapes workspace")
        parts.append(seg)
    return "/".join(parts)


def inside(child: str, root: str) -> bool:
    c = os.path.normcase(os.path.normpath(child))
    r = os.path.normcase(os.path.normpath(root))
    return c == r or c.startswith(r + os.sep)


def resolve_in_root(root_path: str, rel: str):
    r = clean_rel(rel)
    base = os.path.realpath(root_path)
    abs_path = os.path.join(base, *r.split("/")) if r else base
    if not inside(os.path.realpath(abs_path), base):
        raise ValueError("symlink outside workspace")
    parent = os.path.dirname(abs_path)
    if parent and not inside(os.path.realpath(parent), base):
        raise ValueError("parent outside workspace")
    return r, abs_path


def skip_dir(name: str) -> bool:
    low = name.lower()
    return low in SKIP_DIRS or low.startswith("nimcache") or low.startswith(".build") or low.endswith("cache")


def is_secret_name(rel: str) -> bool:
    base = os.path.basename(rel).lower()
    if base in SECRET_BASENAMES or base.startswith(".env."):
        return True
    _, ext = os.path.splitext(base)
    if ext in SECRET_EXTS:
        return True
    if any(p in base for p in SECRET_PARTS) and ext not in (".nim", ".py", ".js", ".mjs", ".ts", ".c", ".h", ".md", ".html", ".css"):
        return True
    return False


def _looks_high_entropy(val: str) -> bool:
    if len(val) < 16:
        return False
    low = val.lower()
    if any(w in low for w in PLACEHOLDER_WORDS):
        return False
    if val.isdigit() or "$" in val or "{" in val:
        return False
    classes = (any(c.islower() for c in val) + any(c.isupper() for c in val) + any(c.isdigit() for c in val))
    return classes >= 2 and len(set(val)) >= 8


def holds_secret(text: str) -> bool:
    if not text:
        return False
    for line in text.splitlines():
        if SECRET_PREFIX_RE.search(line):
            if "find(" in line or "in line" in line or "re.compile" in line or "fake" in line.lower():
                continue
            return True
        for m in SECRET_KEY_RE.finditer(line):
            if _looks_high_entropy(m.group(1)):
                return True
    return False


def is_binary_bytes(data: bytes) -> bool:
    if not data:
        return False
    if b"\x00" in data[:8192]:
        return True
    try:
        data.decode("utf-8")
        return False
    except UnicodeDecodeError:
        return True


def slugify_id(path: str, used: set) -> str:
    base = os.path.basename(os.path.abspath(path).rstrip("/\\")).lower() or "project"
    slug = re.sub(r"[^a-z0-9_-]+", "-", base).strip("-") or "project"
    cand = slug
    n = 2
    while cand in used:
        cand = f"{slug}-{n}"
        n += 1
    return cand


def load_roots(roots_file: str, extra_dirs: list) -> list:
    out = []
    used = set()
    if roots_file and os.path.isfile(roots_file):
        with open(roots_file, "r", encoding="utf-8", errors="replace") as f:
            for raw in f:
                line = raw.strip()
                if not line or line.startswith("#"):
                    continue
                parts = [p.strip() for p in line.split("|")]
                if len(parts) < 3:
                    continue
                rid, label, rpath = parts[0], parts[1], os.path.abspath(os.path.expanduser(parts[2]))
                if rid and os.path.isdir(rpath) and rid not in used:
                    used.add(rid)
                    out.append({"id": rid, "label": label or rid, "path": rpath})
    for d in extra_dirs:
        abs_p = os.path.abspath(os.path.expanduser(d))
        if not os.path.isdir(abs_p):
            continue
        if any(os.path.normcase(x["path"]) == os.path.normcase(abs_p) for x in out):
            continue
        rid = slugify_id(abs_p, used)
        used.add(rid)
        label = os.path.basename(abs_p.rstrip("/\\")) or rid
        out.append({"id": rid, "label": label, "path": abs_p})
    return out


def read_token(token_file: str) -> str:
    if not token_file or not os.path.isfile(token_file):
        return ""
    with open(token_file, "r", encoding="utf-8", errors="replace") as f:
        tok = f.read().strip()
    return tok if len(tok) >= 16 else ""


def walk_root(root_path: str, with_text: bool):
    base = os.path.realpath(root_path)
    rows = []
    texts = []
    total_bytes = 0
    count = 0
    truncated = False
    for dirpath, dirnames, filenames in os.walk(base):
        if truncated:
            break
        dirnames[:] = sorted(d for d in dirnames if not skip_dir(d))
        rel_dir = os.path.relpath(dirpath, base).replace("\\", "/")
        if rel_dir == ".":
            rel_dir = ""
        if rel_dir:
            rows.append({"path": rel_dir, "dir": True, "size": 0})
            count += 1
            if count >= MAX_FILES:
                truncated = True
                break
        for fname in sorted(filenames):
            if count >= MAX_FILES:
                truncated = True
                break
            rel = f"{rel_dir}/{fname}" if rel_dir else fname
            abs_p = os.path.join(dirpath, fname)
            if not inside(os.path.realpath(abs_p), base):
                continue
            try:
                size = os.path.getsize(abs_p)
            except OSError:
                continue
            count += 1
            secret = is_secret_name(rel)
            row = {"path": rel, "dir": False, "size": size}
            if not secret and size <= MAX_FILE_BYTES:
                try:
                    with open(abs_p, "rb") as f:
                        raw = f.read()
                except OSError:
                    raw = b""
                if raw and not is_binary_bytes(raw):
                    try:
                        text = raw.decode("utf-8")
                    except UnicodeDecodeError:
                        text = None
                    if text is not None:
                        if holds_secret(text):
                            secret = True
                        elif with_text:
                            if total_bytes + len(raw) > MAX_TOTAL_BYTES:
                                truncated = True
                            else:
                                total_bytes += len(raw)
                                texts.append({"path": rel, "text": text})
                elif with_text and not raw:
                    texts.append({"path": rel, "text": ""})
            if secret:
                row["secret"] = True
            rows.append(row)
    if with_text:
        return {"ok": True, "files": texts, "rows": rows, "truncated": truncated}
    return {"ok": True, "rows": rows, "truncated": truncated}


def trash_path(trash_dir: str, root_id: str, rel: str, abs_path: str) -> str:
    os.makedirs(trash_dir, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    safe = rel.replace("/", "__").replace("\\", "__")
    dst = os.path.join(trash_dir, f"{stamp}__{root_id}__{safe}")
    shutil.move(abs_path, dst)
    return dst


def handle_fs(body: bytes, token: str, cfg: dict):
    try:
        req = json.loads(body.decode("utf-8")) if body else {}
    except Exception:
        return 400, {"ok": False, "error": "bad JSON"}
    if not isinstance(req, dict):
        return 400, {"ok": False, "error": "bad JSON"}
    op = str(req.get("op", ""))
    roots = load_roots(cfg["roots_file"], cfg["extra_dirs"])
    want = read_token(cfg["token_file"])
    local_open = bool(cfg["local_open"])
    enabled = (local_open or len(want) >= 16) and len(roots) > 0
    authed = local_open or (len(want) >= 16 and len(token) > 0 and hmac.compare_digest(token, want))
    if op == "info":
        return 200, {
            "ok": True,
            "enabled": enabled,
            "server": "ide_local_server",
            "authed": authed,
            "via": "local" if local_open else ("token" if authed else ""),
            "tokenHint": cfg["token_file"] or "fs.token",
            "roots": ([{"id": r["id"], "label": r["label"], "path": r["path"]} for r in roots] if authed else []),
        }
    if not enabled:
        return 503, {"ok": False, "error": "folder access is disabled"}
    if not authed:
        return 401, {"ok": False, "error": "invalid access token"}
    rid = str(req.get("root", ""))
    root = next((r for r in roots if r["id"] == rid), None)
    if root is None:
        return 404, {"ok": False, "error": f"unknown root: {rid}"}
    try:
        if op == "list":
            return 200, walk_root(root["path"], False)
        if op == "readAll":
            return 200, walk_root(root["path"], True)
        if op == "read":
            rel, abs_p = resolve_in_root(root["path"], str(req.get("path", "")))
            if not os.path.isfile(abs_p):
                return 404, {"ok": False, "error": "not found"}
            if is_secret_name(rel):
                return 403, {"ok": False, "error": "secret file stays on disk"}
            with open(abs_p, "rb") as f:
                raw = f.read()
            if len(raw) > MAX_FILE_BYTES or is_binary_bytes(raw):
                return 200, {"ok": True, "path": rel, "binary": True, "size": len(raw)}
            text = raw.decode("utf-8")
            if holds_secret(text):
                return 403, {"ok": False, "error": "secret file stays on disk"}
            return 200, {"ok": True, "path": rel, "binary": False, "size": len(raw), "text": text}
        if op == "write":
            rel, abs_p = resolve_in_root(root["path"], str(req.get("path", "")))
            if not rel:
                return 400, {"ok": False, "error": "missing path"}
            if is_secret_name(rel):
                return 403, {"ok": False, "error": "cannot modify secret file"}
            if os.path.isfile(abs_p):
                with open(abs_p, "rb") as f:
                    old = f.read()
                if not is_binary_bytes(old) and holds_secret(old.decode("utf-8", errors="ignore")):
                    return 403, {"ok": False, "error": "cannot modify secret file"}
            if "b64" in req:
                data = base64.b64decode(str(req["b64"]))
            else:
                data = str(req.get("text", "")).encode("utf-8")
            if len(data) > MAX_FILE_BYTES:
                return 413, {"ok": False, "error": "file too large"}
            os.makedirs(os.path.dirname(abs_p), exist_ok=True)
            with open(abs_p, "wb") as f:
                f.write(data)
            return 200, {"ok": True, "path": rel, "size": len(data)}
        if op == "mkdir":
            rel, abs_p = resolve_in_root(root["path"], str(req.get("path", "")))
            if not rel:
                return 400, {"ok": False, "error": "missing path"}
            os.makedirs(abs_p, exist_ok=True)
            return 200, {"ok": True, "path": rel}
        if op == "remove":
            rel, abs_p = resolve_in_root(root["path"], str(req.get("path", "")))
            if not rel or not os.path.exists(abs_p):
                return 404, {"ok": False, "error": "not found"}
            if is_secret_name(rel):
                return 403, {"ok": False, "error": "cannot remove secret file"}
            dst = trash_path(cfg["trash_dir"], rid, rel, abs_p)
            return 200, {"ok": True, "path": rel, "trash": dst}
        if op == "rename":
            old_rel, old_abs = resolve_in_root(root["path"], str(req.get("from", "")))
            new_rel, new_abs = resolve_in_root(root["path"], str(req.get("to", "")))
            if not old_rel or not new_rel or not os.path.exists(old_abs):
                return 404, {"ok": False, "error": "not found"}
            if is_secret_name(old_rel) or is_secret_name(new_rel):
                return 403, {"ok": False, "error": "cannot rename secret file"}
            os.makedirs(os.path.dirname(new_abs), exist_ok=True)
            shutil.move(old_abs, new_abs)
            return 200, {"ok": True, "from": old_rel, "to": new_rel}
    except ValueError as e:
        return 400, {"ok": False, "error": str(e)}
    except OSError as e:
        return 500, {"ok": False, "error": str(e)}
    return 400, {"ok": False, "error": f"unknown op: {op}"}


def make_handler(web_dir: str, cfg: dict):
    web_real = os.path.realpath(web_dir)

    class IdeHandler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def _send_common_headers(self):
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Cross-Origin-Opener-Policy", "same-origin")
            self.send_header("Cross-Origin-Embedder-Policy", "require-corp")

        def do_OPTIONS(self):
            self.send_response(204)
            self._send_common_headers()
            self.end_headers()

        def do_POST(self):
            parsed = urllib.parse.urlsplit(self.path)
            if parsed.path != "/api/fs":
                self.send_error(404, "Not found")
                return
            sfs = (self.headers.get("Sec-Fetch-Site") or "").lower()
            if sfs and sfs not in ("same-origin", "none"):
                body = json.dumps({"ok": False, "error": "cross-site request refused"}).encode("utf-8")
                self.send_response(403)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self._send_common_headers()
                self.end_headers()
                self.wfile.write(body)
                return
            length = int(self.headers.get("Content-Length") or "0")
            if length > 4 * 1024 * 1024:
                self.send_error(413, "Request too large")
                return
            raw = self.rfile.read(length) if length > 0 else b""
            token = (self.headers.get("X-IDE-Token") or "").strip()
            code, ans = handle_fs(raw, token, cfg)
            body = json.dumps(ans).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self._send_common_headers()
            self.end_headers()
            self.wfile.write(body)

        def _serve_static(self, head_only: bool):
            parsed = urllib.parse.urlsplit(self.path)
            rel = urllib.parse.unquote(parsed.path.lstrip("/")) or "index.html"
            target = os.path.realpath(os.path.join(web_real, *rel.split("/")))
            if not inside(target, web_real) or not os.path.isfile(target):
                self.send_error(404, "Not found")
                return
            _, ext = os.path.splitext(target.lower())
            ctype = MIME_EXTRA.get(ext) or mimetypes.guess_type(target)[0] or "application/octet-stream"
            size = os.path.getsize(target)
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(size))
            self.send_header("Cache-Control", "no-cache" if ext in (".html", ".json", ".wasm") else "public, max-age=3600")
            self._send_common_headers()
            self.end_headers()
            if not head_only:
                with open(target, "rb") as f:
                    shutil.copyfileobj(f, self.wfile)

        def do_GET(self):
            self._serve_static(False)

        def do_HEAD(self):
            self._serve_static(True)

    return IdeHandler


def main():
    script_dir = os.path.dirname(os.path.abspath(__file__))
    default_web = os.path.abspath(os.path.join(script_dir, "..", "dist"))
    p = argparse.ArgumentParser(description="Zero-dependency local server for Nim BindWeb WASM IDE (Windows & Linux)")
    p.add_argument("--host", default=os.environ.get("IDE_HOST", "127.0.0.1"))
    p.add_argument("--port", type=int, default=int(os.environ.get("IDE_PORT", "8471")))
    p.add_argument("--web", default=os.environ.get("IDE_WEB", default_web))
    p.add_argument("--dir", action="append", default=[], help="Expose a local project folder (repeatable)")
    p.add_argument("--roots", default=os.environ.get("IDE_FS_ROOTS", os.path.join(script_dir, "..", "workspaces.conf")))
    p.add_argument("--token-file", default=os.environ.get("IDE_FS_TOKEN_FILE", os.path.join(script_dir, "..", "fs.token")))
    p.add_argument("--trash", default=os.environ.get("IDE_FS_TRASH", os.path.join(script_dir, "..", ".ide-trash")))
    p.add_argument("--local-open", action="store_true", default=(os.environ.get("IDE_FS_LOCAL_OPEN", "") == "1"),
                   help="Skip token prompt on loopback (127.0.0.1 / localhost only)")
    args = p.parse_args()

    extra_dirs = list(args.dir)
    env_dir = os.environ.get("IDE_FS_DIR", "").strip()
    if env_dir:
        extra_dirs.append(env_dir)

    if args.local_open and not is_loopback(args.host):
        sys.stderr.write("Refusing --local-open on non-loopback host; bind 127.0.0.1 or use fs.token\n")
        sys.exit(2)

    if not os.path.isdir(args.web):
        sys.stderr.write(f"Web folder not found: {args.web}\n")
        sys.exit(2)

    if not args.local_open and not os.path.isfile(args.token_file) and (extra_dirs or os.path.isfile(args.roots)):
        tok = secrets.token_hex(24)
        with open(args.token_file, "w", encoding="utf-8") as f:
            f.write(tok + "\n")
        print(f"[ide] created local access token in {args.token_file}")

    cfg = {
        "roots_file": args.roots,
        "extra_dirs": extra_dirs,
        "token_file": args.token_file,
        "trash_dir": args.trash,
        "local_open": args.local_open,
    }
    roots = load_roots(cfg["roots_file"], cfg["extra_dirs"])
    srv = ThreadingHTTPServer((args.host, args.port), make_handler(args.web, cfg))
    print(f"[ide] Nim BindWeb WASM IDE running at http://{args.host}:{args.port}/")
    if roots:
        mode = "local-open (no token needed on localhost)" if args.local_open else f"token ({args.token_file})"
        print(f"[ide] Option B folder access: {len(roots)} folder(s), auth={mode}")
        for r in roots:
            print(f"      - {r['id']} ({r['label']}): {r['path']}")
    else:
        print("[ide] Option A browser-only mode (pass --dir <folder> to edit local folders)")
    sys.stdout.flush()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print("\n[ide] stopped.")


if __name__ == "__main__":
    main()
