"""Local & server folders for the Nim BindWeb WASM IDE, for Flask (Windows & Linux).

Implements the same `POST /api/fs` protocol as `fs_gateway.nim` (ideserve), so a
Python/Flask app can serve `dist/` and let the browser IDE open real folders on
your computer or server. Use it as a blueprint:

    from ide_fs_flask import make_fs_blueprint
    app.register_blueprint(make_fs_blueprint(
        roots=[("myproj", "My Project", "/path/to/project")],
        token_file="fs.token"))

or run it directly for local Windows/Linux editing:

    IDE_WEB=../dist IDE_FS_DIR=/path/to/project IDE_FS_LOCAL_OPEN=1 python3 ide_fs_flask.py

Requests are JSON `{"op": ...}` with header `X-IDE-Token`; see
fs_gateway.nim for the ops. Paths are checked after resolving symlinks;
secret-looking files are listed but never read or written; .git,
node_modules, .venv and similar folders are left out; remove moves to a
trash folder.
"""

import hmac
import json
import os
import re
import shutil
import time

from flask import Blueprint, Flask, Response, request, send_from_directory

SKIP_DIRS = {".git", ".hg", ".svn", "node_modules", ".venv", "venv", "__pycache__", "nimcache",
             ".cache", ".mypy_cache", ".pytest_cache", ".signing", ".ide-trash", ".next", ".gradle"}
SECRET_EXTS = {".pem", ".key", ".p12", ".pfx", ".jks", ".keystore", ".der", ".crt"}
SECRET_NAMES = {".env", ".netrc", ".npmrc", ".pypirc", "id_rsa", "id_ed25519", "id_ecdsa", "credentials",
                "credentials.json", "auth.json", "cookies.json", "cookies.txt", "secrets.json"}
MAX_TEXT_FILE = 1 << 20
MAX_READALL_BYTES = 48 << 20
MAX_LIST_ROWS = 20000
MAX_READALL_FILES = 8000


def load_roots(path):
    roots = []
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except OSError:
        return roots
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("|")
        if len(parts) < 3:
            continue
        rid, label, p = parts[0].strip(), parts[1].strip(), "|".join(parts[2:]).strip()
        if rid and os.path.isabs(p) and os.path.isdir(p):
            roots.append((rid, label, p))
    return roots


def is_secret(rel):
    name = os.path.basename(rel).lower()
    ext = os.path.splitext(name)[1]
    if ext in SECRET_EXTS or name in SECRET_NAMES:
        return True
    if name.startswith((".env.", "id_rsa", "id_ed25519")):
        return True
    if name.endswith(".token") or name == "token" or "secret" in name:
        return True
    if "private_key" in name or "private-key" in name or "privatekey" in name:
        return True
    return name.endswith((".key.json", "-key.json", "_key.json"))


_PREFIXES = [("xoxb-", 12), ("xoxp-", 12), ("xoxa-", 12), ("xoxr-", 12), ("xoxs-", 12), ("xoxc-", 12),
             ("xoxd-", 12), ("xapp-", 12), ("sk-or-v1-", 20), ("sk-ant-", 20), ("sk-proj-", 20),
             ("ghp_", 20), ("gho_", 20), ("ghs_", 20), ("github_pat_", 20), ("glpat-", 16), ("AIza", 30),
             ("AKIA", 16)]
_TOKEN = r"[A-Za-z0-9_.\-/+=:%]"
_PREFIX_RES = [re.compile(r"(?<![A-Za-z0-9])" + re.escape(p) + _TOKEN + "{%d,}" % n) for p, n in _PREFIXES]
_SECRET_KEYS = ("authtoken|auth_token|access_token|accesstoken|refresh_token|refreshtoken|password|passwd|api_key|"
                "apikey|client_secret|secret|ct0|cookie|cookies|token|bearer|session_token|private_key")
_KV_RE = re.compile(r'"(?:%s)"[ \t]*:[ \t]*(["\'])(%s{20,})\1' % (_SECRET_KEYS, _TOKEN), re.I)
_ENV_RE = re.compile(r"^(?:export )?\s*[A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|API_KEY|_KEY)[A-Z0-9_]*\s*=\s*[\"']?"
                     r"([A-Za-z0-9_.\-/+=:]{20,})[\"']?\s*$", re.M)
_PEM_RE = re.compile(r"-----BEGIN [^\n]{0,23}PRIVATE KEY-----[\r\n]+[A-Za-z0-9+/=]{40}")
_DUMMY = ("your", "example", "placeholder", "changeme", "dummy", "fake", "sandbox", "secret", "private",
          "test", "sample", "xxxx", "here", "redacted", "<", "${", "...", "replace", "insert")


def plausible_secret(v):
    """Letters and digits, not a placeholder ("your_api_key_here", "xoxc-sandbox-..."), not a path."""
    if len(v) < 12 or v[0] in "/~$.<":
        return False
    if not (re.search(r"[0-9]", v) and re.search(r"[A-Za-z]", v)):
        return False
    low = v.lower()
    return not any(w in low for w in _DUMMY)


def holds_secret(text):
    """Credential values in a file's text (see holdsSecret in fs_gateway.nim)."""
    if _PEM_RE.search(text):
        return True
    if any(plausible_secret(m.group(0)) for r in _PREFIX_RES for m in r.finditer(text)):
        return True
    if any(plausible_secret(m.group(2)) for m in _KV_RE.finditer(text)):
        return True
    return any(plausible_secret(m.group(1)) for m in _ENV_RE.finditer(text))


class FsError(Exception):
    def __init__(self, code, msg):
        super().__init__(msg)
        self.code = code


def clean_rel(rel):
    r = str(rel or "").strip().replace("\\", "/")
    while r.startswith("./"):
        r = r[2:]
    r = r.strip("/")
    if not r or "\0" in r:
        raise FsError(400, "bad path")
    for part in r.split("/"):
        if part in ("", ".", ".."):
            raise FsError(400, "bad path")
        if skip_dir(part):
            raise FsError(400, "this folder is not opened in the IDE: " + part)
    return r


def inside(child, root):
    c = os.path.normcase(os.path.normpath(child))
    r = os.path.normcase(os.path.normpath(root))
    return c == r or c.startswith(r + os.sep)


def resolve(root_path, rel):
    r = clean_rel(rel)
    base = os.path.realpath(root_path)
    abs_ = os.path.join(base, *r.split("/"))
    if not inside(os.path.realpath(abs_), base):
        raise FsError(400, "path leaves the folder")
    return r, abs_


def skip_dir(name):
    """Version control, dependencies and build caches (nimcache, .build, testcache, cli-cache...)."""
    n = name.lower()
    return n in SKIP_DIRS or n.startswith("nimcache") or n.endswith("cache") or n.startswith(".build")


def looks_binary(data):
    """NUL bytes or not UTF-8: the editor takes UTF-8 text only."""
    if b"\0" in data[:8192]:
        return True
    try:
        data.decode("utf-8")
    except UnicodeDecodeError:
        return True
    return False


def own_like(path, parent, mode):
    if hasattr(os, "chown"):
        try:
            st = os.stat(parent)
            os.chown(path, st.st_uid, st.st_gid)
        except OSError:
            pass
    try:
        os.chmod(path, mode)
    except OSError:
        pass


def make_dirs(d):
    made = []
    while not os.path.isdir(d):
        made.insert(0, d)
        d = os.path.dirname(d)
    for m in made:
        os.mkdir(m)
        own_like(m, os.path.dirname(m), 0o755)


def walk(root_path, with_text):
    base = os.path.realpath(root_path)
    rows, texts, truncated, budget, count = [], [], False, MAX_READALL_BYTES, 0
    stack = [""]
    while stack and not truncated:
        rel_dir = stack.pop()
        try:
            names = sorted(os.listdir(os.path.join(base, rel_dir) if rel_dir else base), key=str.lower, reverse=True)
        except OSError:
            continue
        for name in names:
            rel = rel_dir + "/" + name if rel_dir else name
            abs_ = os.path.join(base, rel)
            if os.path.islink(abs_):
                if not inside(os.path.realpath(abs_), base) or os.path.isdir(abs_):
                    continue
            if os.path.isdir(abs_):
                if skip_dir(name):
                    continue
                rows.append({"path": rel, "dir": True, "size": 0})
                stack.append(rel)
            else:
                try:
                    size = os.path.getsize(abs_)
                except OSError:
                    size = 0
                secret = is_secret(rel)
                row = {"path": rel, "dir": False, "size": size}
                if not secret and size < MAX_TEXT_FILE:
                    # Every small file is read: one holding a credential is marked secret even in `list`.
                    try:
                        data = open(abs_, "rb").read()
                    except OSError:
                        data = b"\0"
                    if not looks_binary(data):
                        text = data.decode("utf-8")
                        if holds_secret(text):
                            secret = True
                        elif with_text and len(texts) < MAX_READALL_FILES:
                            if len(data) > budget:
                                truncated = True
                            else:
                                texts.append({"path": rel, "text": text})
                                budget -= len(data)
                if secret:
                    row["secret"] = True
                rows.append(row)
            count += 1
            if count >= MAX_LIST_ROWS:
                truncated = True
                break
    out = {"ok": True, "rows": rows, "truncated": truncated}
    if with_text:
        out["files"] = texts
    return out


def _dir_root_entry(dir_path, existing):
    abs_p = os.path.abspath(dir_path)
    if not os.path.isdir(abs_p):
        return None
    label = os.path.basename(abs_p.rstrip("/\\")) or "project"
    slug = re.sub(r"[^a-z0-9_-]+", "-", label.lower()).strip("-") or "project"
    ids = {r[0] for r in existing}
    cand, n = slug, 2
    while cand in ids:
        cand = f"{slug}-{n}"
        n += 1
    return (cand, label, abs_p)


def handle_fs(req, token, roots, want_token, trash_dir, local_open=False):
    """(status, answer) for one request; `roots` is [(id, label, path)]."""
    op = req.get("op", "")
    enabled = local_open or len(want_token) >= 16
    authed = local_open or (len(want_token) >= 16 and len(token) == len(want_token)
                            and hmac.compare_digest(token, want_token))
    if op == "info":
        ans = {"ok": True, "enabled": enabled, "server": "flask", "authed": authed,
               "via": "local" if local_open else ("token" if authed else "")}
        if authed:
            ans["roots"] = [{"id": i, "label": l, "path": p} for i, l, p in roots]
        return 200, ans
    if not enabled:
        return 404, {"ok": False, "error": "server folders are not enabled on this server"}
    if not authed:
        return 401, {"ok": False, "error": "wrong or missing access token"}
    try:
        match = [r for r in roots if r[0] == req.get("root")]
        if not match:
            raise FsError(400, "unknown server folder: %s" % req.get("root"))
        rid, _, rpath = match[0]
        if op == "list":
            return 200, walk(rpath, False)
        if op == "readAll":
            return 200, walk(rpath, True)
        if op == "read":
            rel, abs_ = resolve(rpath, req.get("path"))
            if is_secret(rel):
                raise FsError(403, "this file looks like a secret; the IDE does not open it")
            if not os.path.isfile(abs_):
                raise FsError(404, "not found")
            size = os.path.getsize(abs_)
            if size > 8 * MAX_TEXT_FILE:
                return 200, {"ok": True, "binary": True, "size": size}
            data = open(abs_, "rb").read()
            if looks_binary(data):
                return 200, {"ok": True, "binary": True, "size": size}
            if holds_secret(data.decode("utf-8")):
                raise FsError(403, "this file holds a key or token; the IDE does not open it")
            return 200, {"ok": True, "text": data.decode("utf-8"), "size": size}
        if op == "write":
            rel, abs_ = resolve(rpath, req.get("path"))
            if is_secret(rel):
                raise FsError(403, "this file looks like a secret; the IDE does not write it")
            if os.path.isdir(abs_):
                raise FsError(409, "a folder has that name")
            is_new = not os.path.exists(abs_)
            if not is_new and os.path.getsize(abs_) < 8 * MAX_TEXT_FILE:
                old = open(abs_, "rb").read()
                if not looks_binary(old) and holds_secret(old.decode("utf-8")):
                    raise FsError(403, "this file holds a key or token; the IDE does not overwrite it")
            make_dirs(os.path.dirname(abs_))
            with open(abs_, "w", encoding="utf-8", newline="") as f:
                f.write(str(req.get("text", "")))
            if is_new:
                own_like(abs_, os.path.dirname(abs_), 0o644)
            return 200, {"ok": True}
        if op == "mkdir":
            _, abs_ = resolve(rpath, req.get("path"))
            make_dirs(abs_)
            return 200, {"ok": True}
        if op == "remove":
            rel, abs_ = resolve(rpath, req.get("path"))
            if not os.path.lexists(abs_):
                raise FsError(404, "not found")
            dest = os.path.join(trash_dir, time.strftime("%Y%m%d-%H%M%S") + "-" + rid, rel)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            shutil.move(abs_, dest)
            return 200, {"ok": True, "trash": dest}
        if op == "rename":
            rel_a, a = resolve(rpath, req.get("from"))
            rel_b, b = resolve(rpath, req.get("to"))
            if is_secret(rel_a) or is_secret(rel_b):
                raise FsError(403, "secret-looking files are not renamed from the IDE")
            if not os.path.lexists(a):
                raise FsError(404, "not found")
            if os.path.lexists(b):
                raise FsError(409, "the target exists")
            make_dirs(os.path.dirname(b))
            shutil.move(a, b)
            return 200, {"ok": True}
        raise FsError(400, "unknown op: %s" % op)
    except FsError as e:
        return e.code, {"ok": False, "error": str(e)}
    except Exception as e:  # noqa: BLE001 - the IDE shows the message
        return 500, {"ok": False, "error": str(e)}


def make_fs_blueprint(roots=None, roots_file=None, token_file="fs.token",
                      trash_dir=".ide-trash", local_open=False, extra_dir=""):
    """A blueprint with POST /api/fs. `roots` is [(id, label, path)], or read from `roots_file`."""
    bp = Blueprint("ide_fs", __name__)

    @bp.route("/api/fs", methods=["POST"])
    def api_fs():
        site = request.headers.get("Sec-Fetch-Site", "").lower()
        if site not in ("", "same-origin", "none"):
            return Response('{"ok":false,"error":"Cross-site request blocked"}', 403, mimetype="application/json")
        try:
            req = json.loads(request.get_data() or b"{}")
            if not isinstance(req, dict):
                raise ValueError
        except ValueError:
            return Response('{"ok":false,"error":"bad JSON"}', 400, mimetype="application/json")
        try:
            want = open(token_file, encoding="utf-8").read().strip()
        except OSError:
            want = ""
        rs = list(roots) if roots is not None else load_roots(roots_file or "workspaces.conf")
        if extra_dir:
            e = _dir_root_entry(extra_dir, rs)
            if e and all(x[2] != e[2] for x in rs):
                rs.insert(0, e)
        code, ans = handle_fs(req, request.headers.get("X-IDE-Token", ""), rs, want, trash_dir, local_open=local_open)
        resp = Response(json.dumps(ans), code, mimetype="application/json")
        resp.headers["Cache-Control"] = "no-store"
        return resp

    return bp


def make_app(host="127.0.0.1"):
    base = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
    web = os.path.abspath(os.environ.get("IDE_WEB", os.path.join(base, "dist")))
    want_local = os.environ.get("IDE_FS_LOCAL_OPEN", "0").lower() in ("1", "true", "yes")
    local_open = want_local and host.lower() in ("127.0.0.1", "localhost", "::1")
    app = Flask(__name__, static_folder=None)
    app.config["MAX_CONTENT_LENGTH"] = 12 << 20
    app.register_blueprint(make_fs_blueprint(
        roots_file=os.environ.get("IDE_FS_ROOTS", os.path.join(base, "workspaces.conf")),
        token_file=os.environ.get("IDE_FS_TOKEN_FILE", os.path.join(base, "fs.token")),
        trash_dir=os.environ.get("IDE_FS_TRASH", os.path.join(base, ".ide-trash")),
        local_open=local_open,
        extra_dir=os.environ.get("IDE_FS_DIR", "")))

    @app.route("/")
    def index():
        return send_from_directory(web, "index.html")

    @app.route("/<path:p>")
    def files(p):
        return send_from_directory(web, p)

    return app


if __name__ == "__main__":
    h = os.environ.get("IDE_HOST", "127.0.0.1")
    p = int(os.environ.get("IDE_PORT", "8471"))
    make_app(host=h).run(host=h, port=p)
