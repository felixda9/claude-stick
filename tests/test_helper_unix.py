"""Run the Linux helper on this machine over loopback TCP and check every operation.

    python3 tests/test_helper_unix.py path/to/helper-linux-amd64

The screen checks need Xvfb and xsetroot, and are skipped without them."""
import base64, hashlib, http.server, json, os, pty, queue, re, select, shutil, socket, struct, subprocess, sys, tempfile
import threading, time, zlib

BINARY = os.path.abspath(sys.argv[1])
START_SH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "target", "unix", "start.sh")
results, t0 = [], time.time()
tmp = tempfile.mkdtemp(prefix="stick test ")


def check(name, ok, detail=""):
    results.append(bool(ok))
    print("%s  %s %s" % ("PASS" if ok else "FAIL", name, "" if ok else str(detail)[:600]))


def listener():
    s = socket.create_server(("127.0.0.1", 0))
    s.settimeout(20)
    return s


class Helper:
    """One running helper, with this test in the place of the stick."""

    def __init__(self, launch=None, **env):
        self.srv, self.data_srv = listener(), listener()
        self.addr = "127.0.0.1:%d" % self.srv.getsockname()[1]
        self.temp = tempfile.mkdtemp(dir=tmp)
        self.env = {k: v for k, v in os.environ.items() if k not in ("DISPLAY", "WAYLAND_DISPLAY", "XDG_SESSION_TYPE")}
        self.env.update(env, STICK_DATA_PORT=str(self.data_srv.getsockname()[1]), TMPDIR=self.temp)
        self.window = tempfile.TemporaryFile("w+")
        self.proc = launch(self) if launch else subprocess.Popen([BINARY, self.addr], env=self.env, stdin=subprocess.DEVNULL, stdout=self.window)
        self.conn = self.srv.accept()[0]
        self.waiting, self.lock, self.count = {}, threading.Lock(), 0
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        try:
            for line in self.conn.makefile("rb"):
                m = json.loads(line)
                self.waiting[m["id"]].put(m)
        except OSError:
            pass

    def start(self, op, **kw):
        with self.lock:
            self.count += 1
            i = str(self.count)
            self.waiting[i] = queue.Queue()
            self.conn.sendall(json.dumps(dict(kw, id=i, op=op)).encode() + b"\n")
        return i

    def finish(self, i, limit=40):
        parts = {"out": b"", "err": b"", "data": b""}
        while True:
            m = self.waiting[i].get(timeout=limit)
            for k in parts:
                if k in m:
                    raw = base64.b64decode(m[k])
                    assert len(raw) <= 48 * 1024
                    parts[k] += raw
            if m.get("done"):
                return dict(m, **parts)

    def call(self, op, **kw):
        return self.finish(self.start(op, **kw))

    def run(self, cmd, **kw):
        return self.call("run", cmd=cmd, **kw)

    def sleeper(self):
        """Start a command that does not end by itself and return its process id."""
        i = self.start("run", cmd="echo $$; exec sleep 987")
        return int(base64.b64decode(self.waiting[i].get(timeout=5)["out"]))

    def data(self, kind):
        r = self.call("data", token="secret-" + kind, kind=kind)
        if "error" in r:
            raise RuntimeError(r["error"])
        return Data(self.data_srv.accept()[0], "secret-" + kind)

    def close(self):
        self.conn.shutdown(socket.SHUT_RDWR)
        self.conn.close()
        self.proc.wait(10)
        self.window.seek(0)
        return self.window.read()


class Data:
    def __init__(self, conn, token):
        self.conn, self.f = conn, conn.makefile("rb")
        conn.settimeout(20)
        assert self.f.readline() == token.encode() + b"\n"

    def send(self, **kw):
        self.conn.sendall(json.dumps(kw).encode() + b"\n")

    def ask(self, **kw):
        self.send(**kw)
        return json.loads(self.f.readline())

    def put(self, path, blob, key="0123456789abcdef", mtime=1700000000, send=None, digest=None):
        """Returns the first answer and, after sending all or `send` bytes, the final one."""
        first = self.ask(op="put", path=path, size=len(blob), mtime=mtime, key=key)
        if "error" in first:
            return first, None
        rest = blob[first["have"]:]
        if send is not None:
            self.conn.sendall(rest[:send])
            self.close()
            return first, None
        self.conn.sendall(rest + (digest or hashlib.sha256(blob).digest()))
        return first, json.loads(self.f.readline())

    def get(self, path, offset=0):
        head = self.ask(op="get", path=path, offset=offset)
        if "error" in head:
            return head, b"", b""
        return head, self.f.read(head["size"] - offset), self.f.read(32)

    def picture(self, **kw):
        head = self.ask(**kw)
        return head, self.f.read(head["size"])

    def close(self):
        self.conn.shutdown(socket.SHUT_RDWR)
        self.conn.close()


def alive(pid):
    try:
        with open("/proc/%d/stat" % int(pid)) as f:
            return f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except FileNotFoundError:
        return False


def wait_for(what, limit=5):
    end = time.time() + limit
    while not what() and time.time() < end:
        time.sleep(0.05)
    return what()


def jpeg_size(b):
    """Width and height from the picture itself."""
    i = 2
    while b[i + 1] not in (0xC0, 0xC2):
        i += 2 + int.from_bytes(b[i + 2:i + 4], "big")
    h, w = struct.unpack(">HH", b[i + 5:i + 9])
    return w, h


def png(w, h):
    def part(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    rows = zlib.compress((b"\0" + b"\x20\x40\x60" * w) * h)
    return b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + part(b"IDAT", rows) + part(b"IEND", b"")


def commands(h):
    r = h.call("hello")
    check("hello", r["os"] == "linux" and r["user"] and r["host"] == socket.gethostname() and r["admin"] == (os.geteuid() == 0)
          and r["cwd"] == os.path.expanduser("~") and r["keyboard"] == "" and r["arch"] and r["version"], r)
    check("hello without a screen", r["screen"] is None and r["screens"] == 0 and r["caps"] == ["copy"], r)
    r = h.call("screenshot")
    check("screenshot without a screen", "no screen" in r.get("error", "").lower(), r)
    check("live view without a screen", "error" in h.call("data", token="x", kind="stream"))
    check("unknown op", h.call("nonsense").get("error") == "unknown op")
    check("bad request", "error" in h.call("run", cmd=5))

    # Independent commands run at the same time, which also tests concurrency.
    t = time.time()
    late = os.path.join(tmp, "late")
    ids = {k: h.start("run", **dict({"timeout_ms": 30000}, **v)) for k, v in {
        "text": dict(cmd="echo 'héllo ✓ 日本'; echo a; echo b"),
        "exit": dict(cmd="sh -c 'exit 7'"),
        "error": dict(cmd="ls /does/not/exist"),
        "syntax": dict(cmd="if ("),
        "quotes": dict(cmd="x=\"it's \\\"q\\\" \\$HOME\"; echo \"$x\" '\\n'"),
        "big": dict(cmd="yes 0123456789abcde | head -c 2000000"),
        "long": dict(cmd="# " + "y" * 60000 + "\necho long-ok"),
        "long line": dict(cmd="echo " + "z" * 60000),
        "timeout": dict(cmd="echo before; sleep 987 & echo $!; sleep 987", timeout_ms=2000),
        "background": dict(cmd="(sleep 3; echo late; echo ok > '%s') & echo started" % late),
        "signal": dict(cmd="kill -9 $$"),
        "stdin": dict(cmd="cat; read x || echo empty; (: < /dev/tty) 2>/dev/null || echo no terminal"),
        "heredoc": dict(cmd="cat <<END\none\n  two\nEND"),
        "stream": dict(cmd="echo first; sleep 2; echo second"),
        "slow": dict(cmd="sleep 2"),
    }.items()}
    victim = h.start("run", cmd="echo $$; sleep 987 & echo $!; sleep 987")
    first = h.waiting[ids["stream"]].get(timeout=5)
    check("output arrives while running", base64.b64decode(first.get("out", "")) == b"first\n" and time.time() - t < 1.5, first)
    pids = b""
    while pids.count(b"\n") < 2:
        pids += base64.b64decode(h.waiting[victim].get(timeout=5)["out"])
    check("kill", h.call("kill", target=victim)["killed"] is True)
    check("kill of nothing", h.call("kill", target="999999")["killed"] is False)
    t_bg = time.time()
    background = h.finish(ids.pop("background"))
    check("background program doesn't block", background["out"] == b"started\n" and time.time() - t < 2.5, (background, time.time() - t_bg))
    out = {k: h.finish(i) for k, i in ids.items()}
    killed = h.finish(victim)
    check("ran in parallel", time.time() - t < 6, time.time() - t)
    check("unicode output", out["text"]["out"].decode() == "héllo ✓ 日本\na\nb\n" and out["text"]["exit"] == 0, out["text"])
    check("exit code", out["exit"]["exit"] == 7, out["exit"])
    check("errors on stderr", out["error"]["exit"] == 2 and b"exist" in out["error"]["err"] and not out["error"]["out"], out["error"])
    check("syntax error reported", out["syntax"]["exit"] != 0 and b"syntax error" in out["syntax"]["err"], out["syntax"])
    check("quotes survive", out["quotes"]["out"].decode() == "it's \"q\" $HOME \\n\n", out["quotes"])
    check("2 MB output intact", out["big"]["out"] == (b"0123456789abcde\n" * 125000), len(out["big"]["out"]))
    check("60 KB command", out["long"]["out"] == b"long-ok\n" and out["long line"]["out"] == b"z" * 60000 + b"\n", out["long"]["err"])
    check("killed by a signal", out["signal"]["exit"] == 137, out["signal"])
    check("stdin is empty", out["stdin"]["out"] == b"empty\nno terminal\n", out["stdin"])
    check("several lines", out["heredoc"]["out"] == b"one\n  two\n", out["heredoc"])
    before, _, child = out["timeout"]["out"].partition(b"\n")
    check("timeout keeps output", out["timeout"]["timed_out"] and before == b"before" and out["timeout"]["exit"] != 0, out["timeout"])
    check("timeout stops the whole group", wait_for(lambda: not alive(child)), child)
    check("kill stops the whole group", killed["exit"] != 0 and not killed["timed_out"]
          and wait_for(lambda: not any(map(alive, pids.split()))), killed)
    check("background program lives on", wait_for(lambda: os.path.exists(late)))


def folders(h):
    odd = os.path.join(tmp, "a 'b' $c ü")
    os.mkdir(odd)
    r = h.run("cd '%s'; exit 3" % odd.replace("'", "'\\''"))
    check("folder in the reply, also after exit", r["cwd"] == odd and r["exit"] == 3, r)
    check("folder persists between commands", h.run("pwd")["out"].decode() == odd + "\n")
    check("folder persists with a background program", h.run("cd ..; sleep 3 &")["cwd"] == tmp)
    check("variables do not persist", h.run("v=1") and h.run("echo [$v]")["out"] == b"[]\n")
    check("own exit trap", h.run("trap 'echo bye' EXIT; cd /")["out"] == b"bye\n")
    h.run("cd '%s'" % tmp)
    check("cwd option", h.run("pwd", cwd="/usr")["out"] == b"/usr\n")
    r = h.run("echo ran", cwd="/does/not/exist")
    check("missing cwd runs nothing", "error" in r and not r["out"], r)
    h.run("mkdir '%s/gone'; cd '%s/gone'" % (tmp, tmp))
    os.rmdir(os.path.join(tmp, "gone"))
    r = h.run("echo ran")
    check("vanished folder runs nothing", "error" in r and not r["out"], r)
    check("then starts at home", h.run("pwd")["out"].decode().strip() == os.path.expanduser("~"))
    h.run("cd '%s'" % tmp)


def files(h):
    blob = os.urandom(300_000)
    h.call("write", path="sub dir/f.bin", data=base64.b64encode(blob[:200_000]).decode())
    r = h.call("write", path="sub dir/f.bin", data=base64.b64encode(blob[200_000:]).decode(), append=1)
    check("write reply", r["written"] == 100_000 and r["path"] == os.path.join(tmp, "sub dir", "f.bin"), r)
    r = h.call("read", path="sub dir/f.bin")
    check("file write, append, read", r["data"] == blob and r["size"] == len(blob), len(r["data"]))
    check("partial read", h.call("read", path="sub dir/f.bin", offset=1000, length=50)["data"] == blob[1000:1050])
    h.call("write", path="sub dir/f.bin", data=base64.b64encode(b"short").decode())
    check("write replaces", h.call("read", path=os.path.join(tmp, "sub dir/f.bin"))["data"] == b"short")
    check("missing file reports error", "error" in h.call("read", path="nope.txt"))
    check("folder and device refused", all("error" in h.call("read", path=p) for p in (tmp, "/dev/zero")))
    r = h.call("read", path="/${STICK_TEST}/../$STICK_TEST/passwd")
    check("variables in paths", r.get("path") == "/etc/passwd", r)
    open(os.path.join(tmp, "Outer$Inner.class"), "w").close()
    check("unknown variables stay", h.call("read", path="Outer$Inner.class").get("size") == 0)
    check("~ in paths", h.call("read", path="~").get("error", "").startswith(os.path.expanduser("~")), h.call("read", path="~"))


def copies(h):
    d = h.data("copy")
    blob, name = os.urandom(5_000_000), "new folder/ünï cödé ✓ 'q' $x.bin"
    path = os.path.join(tmp, name)
    first, last = d.put(name, blob)
    check("copy put", first == {"have": 0} and last == {"ok": True} and open(path, "rb").read() == blob, (first, last))
    r = d.ask(op="stat", path=name)
    check("copy stat", r == {"kind": "file", "size": len(blob), "mtime": 1700000000, "path": path}, r)
    head, body, digest = d.get(name)
    check("copy get", head == {"size": len(blob), "mtime": 1700000000} and body == blob and digest == hashlib.sha256(blob).digest(), head)
    head, body, digest = d.get(name, offset=4_999_000)
    check("copy get, continued", body == blob[4_999_000:] and digest == hashlib.sha256(blob).digest(), head)
    check("copy get, offset too large", "error" in d.get(name, offset=len(blob) + 1)[0])

    new = os.urandom(3_000_000)
    os.chmod(path, 0o640)
    d.put(name, new, send=1_234_567)
    folder = os.path.dirname(path)
    part = os.path.join(folder, "." + os.path.basename(path) + ".0123456789abcdef.part")
    check("broken copy keeps its part", wait_for(lambda: os.path.exists(part) and os.path.getsize(part) == 1_234_567), os.listdir(folder))
    check("old file is untouched meanwhile", open(path, "rb").read() == blob)
    d = h.data("copy")
    first, last = d.put(name, new)
    check("copy put, continued", first == {"have": 1_234_567} and last == {"ok": True} and open(path, "rb").read() == new, (first, last))
    check("replacing keeps permissions", os.stat(path).st_mode & 0o777 == 0o640, oct(os.stat(path).st_mode))
    check("no part left", os.listdir(folder) == [os.path.basename(path)], os.listdir(folder))

    first, last = d.put(name, blob, digest=b"\0" * 32)
    check("wrong hash refused", "error" in last and open(path, "rb").read() == new and len(os.listdir(folder)) == 1, last)
    check("empty file", d.put("empty", b"")[1] == {"ok": True} and os.path.getsize(os.path.join(tmp, "empty")) == 0)
    head, body, digest = d.get("empty")
    check("empty file back", head["size"] == 0 and digest == hashlib.sha256(b"").digest(), head)
    long_name = "長" * 85  # 255 bytes, the most a file name can have
    check("longest file name", d.put(long_name, b"x")[1] == {"ok": True} and os.path.exists(os.path.join(tmp, long_name)))
    os.symlink("empty", os.path.join(tmp, "link"))
    check("put through a link", d.put("link", b"linked")[1] == {"ok": True} and os.path.islink(os.path.join(tmp, "link"))
          and open(os.path.join(tmp, "empty")).read() == "linked")
    check("put onto a folder", "error" in d.put("new folder", b"x")[0])
    check("put with a bad key", "error" in d.put("x", b"x", key="../../evil")[0])
    check("put that cannot fit", "space" in d.ask(op="put", path="huge", size=1 << 60, mtime=0, key="0" * 16).get("error", ""))
    check("get of nothing", "error" in d.get("nope")[0] and "error" in d.get(tmp)[0])
    check("unknown copy op", d.ask(op="nonsense", path="x") == {"error": "unknown op"})

    check("mkdir", d.ask(op="mkdir", path="tree/sub/deep") == {"ok": True} and d.ask(op="mkdir", path="tree/sub") == {"ok": True})
    check("mkdir over a file", "error" in d.ask(op="mkdir", path="empty"))
    tree = os.path.join(tmp, "tree")
    d.put("tree/a.txt", b"abc", mtime=1600000000)
    d.put("tree/sub/ü b", b"")
    os.symlink("/etc", os.path.join(tree, "link to folder"))
    os.symlink("a.txt", os.path.join(tree, "link to file"))
    os.mkfifo(os.path.join(tree, "pipe"))
    r = d.ask(op="list", path="tree")
    check("folder listing", r["path"] == tree and sorted(r["dirs"]) == ["sub", "sub/deep"] and r["skipped"] == 3
          and {f["p"]: f["s"] for f in r["files"]} == {"a.txt": 3, "sub/ü b": 0} and r["files"][0]["t"] == 1600000000, r)
    r = d.ask(op="list", path="tree/sub/deep")
    check("empty folder listing", r["files"] == [] and r["dirs"] == [] and r["skipped"] == 0, r)
    check("listing of nothing", "error" in d.ask(op="list", path="nope") and "error" in d.ask(op="list", path="empty"))
    kinds = [d.ask(op="stat", path=p).get("kind") for p in ("tree", "nope", "empty/below")]
    check("stat of folder and nothing", kinds[:2] == ["dir", "none"], kinds)
    if os.geteuid():  # root can read everything
        os.chmod(os.path.join(tree, "sub"), 0)
        r = d.ask(op="list", path="tree")
        check("closed folder is skipped", r["dirs"] == ["sub"] and r["skipped"] == 4, r)
        os.chmod(os.path.join(tree, "sub"), 0o700)

    big = os.urandom(1 << 20) * 200
    t = time.time()
    d.put("big", big)
    t_put, t = time.time() - t, time.time()
    ok = d.get("big")[1] == big
    check("200 MB both ways", ok)
    print("      %.0f MB/s in, %.0f MB/s out" % (200 / t_put, 200 / (time.time() - t)))
    d.close()


def screens(h):
    r = h.call("hello")
    check("hello with a screen", r["screen"] == [0, 0, 1280, 720] and r["screens"] == 1 and r["caps"] == ["copy", "stream"], r)
    r = h.call("screenshot", max_width=800)
    check("screenshot", jpeg_size(r["data"]) == (800, 450) == (r["width"], r["height"]) and r["screen"] == [0, 0, 1280, 720], r)
    r = h.call("screenshot")
    check("small screens are not enlarged", jpeg_size(r["data"]) == (1280, 720), r)
    check("quality", len(h.call("screenshot", quality=10)["data"]) < len(h.call("screenshot", quality=95)["data"]))

    def paint(colour):
        subprocess.run(["xsetroot", "-solid", colour], env=h.env, check=True)

    d = h.data("stream")
    head, b = d.picture(w=640, q=60)
    check("live view", (head["w"], head["h"]) == (640, 360) == jpeg_size(b), head)
    t = time.time()
    head = d.picture(w=640, q=60)[0]
    check("live view waits for a change", head == {"size": 0} and 1.8 < time.time() - t < 3, (head, time.time() - t))
    threading.Timer(0.5, paint, ["#204060"]).start()
    t = time.time()
    head = d.picture(w=640, q=60)[0]
    check("live view sees a change", head["size"] > 0 and 0.4 < time.time() - t < 1.5, (head, time.time() - t))

    done = threading.Event()

    def flicker():
        while not done.is_set():
            for c in ("red", "green", "blue"):
                paint(c)
    painter = threading.Thread(target=flicker)
    painter.start()
    t = time.time()
    n = sum(d.picture(w=1280, q=60)[0]["size"] > 0 for _ in range(30)) / (time.time() - t)
    done.set()
    painter.join()
    check("live view rate", 1 < n < 16, n)
    print("      %.1f pictures a second" % n)
    d.close()
    text = h.close()
    check("window says who is watching", "Someone is watching this screen" in text, text)


def start_script():
    """Start it the way a person does: in a terminal, through curl or wget."""
    asked = []

    class Web(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            asked.append(self.path)
            with open(START_SH if self.path == "/" else BINARY, "rb") as f:
                body = f.read()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    web = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Web)
    threading.Thread(target=web.serve_forever, daemon=True).start()
    url = "http://127.0.0.1:%d" % web.server_port
    get = "curl -s" if shutil.which("curl") else "wget -qO-"

    for how in ("Ctrl+C", "closing the terminal"):
        screen = bytearray()

        class Terminal:
            def __init__(self, h):
                self.open = True
                self.pid, self.fd = pty.fork()
                if not self.pid:
                    os.execve("/bin/sh", ["sh", "-c", "%s %s | sh -s %s" % (get, url, h.addr)], dict(h.env, STICK_URL=url))
                threading.Thread(target=self.read, daemon=True).start()

            def read(self):
                try:
                    while self.open:
                        if select.select([self.fd], [], [], 0.1)[0]:
                            screen.extend(os.read(self.fd, 4096))
                except OSError:
                    pass
                os.close(self.fd)

        h = Helper(Terminal)
        pid = h.sleeper()
        check("start.sh runs the helper", b"Claude Stick is connected as" in screen and os.listdir(h.temp), bytes(screen))
        if how == "Ctrl+C":
            os.write(h.proc.fd, b"\x03")
        else:
            h.proc.open = False
        gone = wait_for(lambda: not alive(h.proc.pid) and not alive(pid))
        check("%s ends the helper and its commands" % how, gone, bytes(screen))
        check("%s leaves nothing behind" % how, wait_for(lambda: not os.listdir(h.temp)), os.listdir(h.temp))
        os.waitpid(h.proc.pid, 0)
    check("start.sh picked a helper", all(re.fullmatch("/|/helper-linux-(amd64|arm64|arm|386)", p) for p in asked) and len(asked) == 4, asked)
    with open(START_SH) as f:
        half = f.read().rsplit("main", 1)[0]
    r = subprocess.run(["sh"], input=half, capture_output=True, text=True)
    check("half a start.sh does nothing", r.returncode == 0 and not r.stdout + r.stderr, r)


try:
    h = Helper(STICK_TEST="etc")
    commands(h)
    folders(h)
    files(h)
    copies(h)
    h.run("printf 'one\\033[2J\\n'\necho two")
    sleeper = h.sleeper()
    text = h.close()
    check("helper exits on disconnect", h.proc.returncode == 0)
    check("disconnect stops running commands", wait_for(lambda: not alive(sleeper)))
    check("window text", text.startswith("Claude Stick is connected as ") and "\033" not in text
          and re.search(r"^  \d\d:\d\d:\d\d  run         printf 'one\\033\[2J\\n' \.\.\.$", text, re.M)
          and re.search(r"^  \d\d:\d\d:\d\d  copy to     /.*/big \(200\.0 MB\)$", text, re.M), text[-900:])

    # A computer without bash, for example Alpine
    few = os.path.join(tmp, "few")
    os.mkdir(few)
    for name in ("sh", "cat", "sleep"):
        os.symlink(shutil.which(name), os.path.join(few, name))
    h = Helper(PATH=few)
    r = h.run("echo ü; [ -z \"$BASH_VERSION\" ] && cd /usr; exit 4")
    check("works with plain sh", (r["out"].decode(), r["exit"], r["cwd"]) == ("ü\n", 4, "/usr"), r)
    check("plain sh syntax error", h.run("if (")["exit"] != 0)
    h.close()

    # A Wayland desktop, with a stand-in for its screenshot program
    with open(os.path.join(few, "grim"), "w") as f:
        f.write("#!/bin/sh\ncat '%s/screen.png' > \"$2\"\n" % few)
    os.chmod(os.path.join(few, "grim"), 0o755)
    with open(os.path.join(few, "screen.png"), "wb") as f:
        f.write(png(1000, 500))
    h = Helper(PATH=few, WAYLAND_DISPLAY="wayland-9")
    r = h.call("hello")
    check("screenshot program: hello", r["screen"] == [0, 0, 1000, 500] and "stream" in r["caps"], r)
    r = h.call("screenshot", max_width=500)
    check("screenshot program: picture", jpeg_size(r["data"]) == (500, 250), r)
    d = h.data("stream")
    check("screenshot program: live view", d.picture(w=250, q=50)[0]["w"] == 250 and d.picture(w=250, q=50)[0]["size"] == 0)
    os.remove(os.path.join(few, "grim"))
    r = h.call("screenshot")
    check("no screenshot program", "Install" in r.get("error", ""), r)
    check("live view reports it", "Install" in d.picture(w=250, q=50)[0].get("error", ""))
    h.close()
    check("no pictures left behind", not os.listdir(h.temp), os.listdir(h.temp))

    if shutil.which("Xvfb") and shutil.which("xsetroot"):
        # TCP, because WSL does not let others add a socket to /tmp/.X11-unix
        xvfb = subprocess.Popen(["Xvfb", "-displayfd", "1", "-screen", "0", "1280x720x24", "-listen", "tcp", "-nolisten", "unix",
                                 "-nolisten", "local", "-noreset"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        try:
            screens(Helper(DISPLAY="127.0.0.1:" + xvfb.stdout.readline().decode().strip()))
        finally:
            xvfb.terminate()
            xvfb.wait()
    else:
        print("SKIP  screen checks: Xvfb and xsetroot are not installed")

    start_script()
finally:
    shutil.rmtree(tmp, ignore_errors=True)
print("%d/%d passed in %.0fs" % (sum(results), len(results), time.time() - t0))
raise SystemExit(0 if all(results) else 1)
