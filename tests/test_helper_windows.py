"""Run the Windows helper on this machine over loopback TCP and check every operation."""
import base64, hashlib, json, os, queue, socket, subprocess, tempfile, threading, time

HELPER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "target", "helper.ps1")
srv = socket.create_server(("127.0.0.1", 0))
srv.settimeout(40)
data_srv = socket.create_server(("127.0.0.1", 0))
data_srv.settimeout(20)
t0 = time.time()
proc = subprocess.Popen(
    ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", HELPER, "-Tcp", "127.0.0.1:%d" % srv.getsockname()[1]],
    env=dict(os.environ, STICK_DATA_PORT=str(data_srv.getsockname()[1])), stdin=subprocess.DEVNULL, creationflags=subprocess.CREATE_NO_WINDOW)
conn, _ = srv.accept()
print("helper connected in %.1fs" % (time.time() - t0))
waiting, lock, counter = {}, threading.Lock(), iter(range(1, 10**6))


def reader():
    try:
        for line in conn.makefile("rb"):
            m = json.loads(line)
            waiting[m["id"]].put(m)
    except OSError:
        pass


threading.Thread(target=reader, daemon=True).start()


def start(op, **kw):
    i = str(next(counter))
    waiting[i] = queue.Queue()
    with lock:
        conn.sendall(json.dumps(dict(kw, id=i, op=op)).encode() + b"\n")
    return i


def finish(i, limit=40):
    parts = {"out": b"", "err": b"", "data": b""}
    while True:
        m = waiting[i].get(timeout=limit)
        for k in parts:
            if k in m:
                parts[k] += base64.b64decode(m[k])
        if m.get("done"):
            return dict(m, **parts)


def call(op, **kw):
    return finish(start(op, **kw))


class Data:
    """A data connection, as the laptop (copy) or the stick (stream) uses it."""

    def __init__(self, kind):
        i = start("data", token="t-" + kind, kind=kind)
        self.conn, _ = data_srv.accept()
        self.pipe = self.conn.makefile("rb")
        assert self.pipe.readline() == ("t-%s\n" % kind).encode() and "error" not in finish(i)

    def send(self, raw):
        self.conn.sendall(raw)

    def ask(self, **m):
        self.send(json.dumps(m).encode() + b"\n")
        return json.loads(self.pipe.readline())

    def put(self, path, content, size=None, digest=None, cut=None, key="0123456789abcdef"):
        r = self.ask(op="put", path=path, size=len(content), mtime=1700000000, key=key)
        if "error" in r:
            return r
        self.send(content[r["have"]:cut])
        if cut:
            return r
        self.send(digest or hashlib.sha256(content).digest())
        return dict(json.loads(self.pipe.readline()), have=r["have"])

    def get(self, path, offset=0):
        r = self.ask(op="get", path=path, offset=offset)
        if "error" in r:
            return r
        return dict(r, data=self.pipe.read(r["size"] - offset), sha=self.pipe.read(32))

    def close(self):
        self.conn.shutdown(socket.SHUT_RDWR)
        self.conn.close()


results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print("%s  %s %s" % ("PASS" if ok else "FAIL", name, "" if ok else detail))


tmp = tempfile.mkdtemp(prefix="stick test ")
try:
    r = call("hello")
    check("hello", r["os"] == "windows" and r["screens"] >= 1 and r["caps"] == ["copy", "stream", "ui"] and len(r["keyboard"]) in (0, 8) and r["user"].lower().endswith(os.environ["USERNAME"].lower()), r)

    # Independent commands run at the same time, which also tests concurrency.
    t = time.time()
    ids = {
        "text": start("run", cmd="Write-Output 'héllo ✓ 日本'; 'a','b'"),
        "native_exit": start("run", cmd="cmd /c exit 7"),
        "error": start("run", cmd="Get-Item C:\\does\\not\\exist -ErrorAction Stop"),
        "syntax": start("run", cmd="if ("),
        "quotes": start("run", cmd="$x = \"it's \"\"q\"\"\"; Write-Output $x"),
        "stderr": start("run", cmd="cmd /c 'echo oops 1>&2'"),
        "big": start("run", cmd="[Console]::Out.Write(('x' * 1000 + [Environment]::NewLine) * 2000)"),
        "long": start("run", cmd="# " + "y" * 60000 + "\nWrite-Output long-ok"),
        "timeout": start("run", cmd="Write-Output before; Start-Sleep 60", timeout_ms=6000),
        "background": start("run", cmd="Start-Process ping -ArgumentList '-n','6','127.0.0.1' -NoNewWindow; 'started'"),
    }
    victim = start("run", cmd="Start-Sleep 60")
    time.sleep(3)
    call("kill", target=victim)
    out = {k: finish(i) for k, i in ids.items()}
    killed = finish(victim)
    check("ran in parallel", time.time() - t < 30, time.time() - t)
    check("unicode output", out["text"]["out"].decode().split() == ["héllo", "✓", "日本", "a", "b"], out["text"])
    check("native exit code", out["native_exit"]["exit"] == 7, out["native_exit"])
    check("error -> stderr, exit 1", out["error"]["exit"] == 1 and b"exist" in out["error"]["err"], out["error"])
    check("errors are plain text", not any(b"CLIXML" in o["err"] or b"</Objs>" in o["err"] for o in out.values()), out["error"]["err"][:300])
    check("syntax error reported", out["syntax"]["exit"] == 1 and out["syntax"]["err"], out["syntax"])
    check("quotes survive", out["quotes"]["out"].decode().strip() == "it's \"q\"", out["quotes"])
    check("native stderr", b"oops" in out["stderr"]["err"] + out["stderr"]["out"], out["stderr"])
    check("2 MB output intact", len(out["big"]["out"]) == 2000 * 1002, len(out["big"]["out"]))
    check("60 KB command", out["long"]["out"].strip() == b"long-ok", out["long"]["err"][:300])
    check("timeout keeps output", out["timeout"]["timed_out"] and out["timeout"]["out"].strip() == b"before", out["timeout"])
    check("background program doesn't block", b"started" in out["background"]["out"] and not out["background"]["timed_out"], out["background"])
    check("kill", not killed["timed_out"] and killed["exit"] != 0, killed)

    call("run", cmd="Set-Location -LiteralPath '%s'" % tmp)
    r = call("run", cmd="(Get-Location).Path")
    check("folder persists between commands", os.path.samefile(r["out"].decode().strip(), tmp), r)

    blob = os.urandom(300_000)
    call("write", path="sub dir\\f.bin", data=base64.b64encode(blob[:200_000]).decode())
    call("write", path="sub dir\\f.bin", data=base64.b64encode(blob[200_000:]).decode(), append=1)
    r = call("read", path="sub dir\\f.bin")
    check("file write, append, read", hashlib.sha256(r["data"]).digest() == hashlib.sha256(blob).digest(), len(r["data"]))
    check("partial read", call("read", path="sub dir\\f.bin", offset=1000, length=50)["data"] == blob[1000:1050])
    check("missing file reports error", "error" in call("read", path="nope.txt"))

    # Copies: `tmp` is still the current folder
    c = Data("copy")
    big = os.urandom(5_000_000)
    r = c.put("in\\é big.bin", big)
    dest = os.path.join(tmp, "in", "é big.bin")
    check("copy to", r == {"ok": True, "have": 0} and open(dest, "rb").read() == big and int(os.path.getmtime(dest)) == 1700000000, r)
    r = c.get("in\\é big.bin")
    check("copy from", r.get("data") == big and r["sha"] == hashlib.sha256(big).digest() and r["mtime"] == 1700000000, r.get("error"))
    r = c.get("in\\é big.bin", offset=4_000_000)
    check("continue a copy from", r["data"] == big[4_000_000:] and r["sha"] == hashlib.sha256(big).digest())
    check("empty file", c.put("empty", b"")["ok"] and c.get("empty")["data"] == b"" and os.path.getsize(os.path.join(tmp, "empty")) == 0)
    check("replace a file", c.put("in\\é big.bin", b"short", key="f" * 16).get("ok") and open(dest, "rb").read() == b"short")
    r = c.put("bad", b"abc", digest=b"x" * 32)
    check("damaged copy refused", "error" in r and not os.path.exists(os.path.join(tmp, "bad")) and not [f for f in os.listdir(tmp) if f.endswith(".part")], r)
    check("errors keep the connection", "error" in c.get("nope") and "error" in c.put("in", b"x") and "error" in c.ask(op="put", path="k", size=1, key="../x")
          and c.ask(op="stat", path="empty")["kind"] == "file" and c.ask(op="stat", path="in")["kind"] == "dir" and c.ask(op="stat", path="zz")["kind"] == "none")
    c.ask(op="mkdir", path="in\\a\\b")
    subprocess.run(["cmd", "/c", "mklink", "/j", os.path.join(tmp, "in", "loop"), tmp], capture_output=True)
    r = c.ask(op="list", path="in")
    check("list a folder, links left out", sorted(r["dirs"]) == ["a", "a/b"] and [(f["p"], f["s"]) for f in r["files"]] == [("é big.bin", 5)] and r["skipped"] == 1, r)
    os.rmdir(os.path.join(tmp, "in", "loop"))
    c.put("resume.bin", big, cut=3_000_000)
    time.sleep(0.5)
    c.close()
    time.sleep(0.5)
    c = Data("copy")
    r = c.put("resume.bin", big)
    check("continue a broken copy to", r.get("ok") and r["have"] == 3_000_000 and open(os.path.join(tmp, "resume.bin"), "rb").read() == big, r)
    c.close()

    v = Data("stream")
    sizes = []
    t = time.time()
    r = v.ask(w=800, q=50)
    if r["size"]:
        first = v.pipe.read(r["size"])
        r2 = v.ask(w=640, q=50)  # new settings count as a change
        second = v.pipe.read(r2["size"])
        check("live screen", first[:3] == second[:3] == b"\xff\xd8\xff" and r["w"] <= 800 and r2["w"] <= 640, (r, r2))
    else:
        check("live screen", False, r)
    v.close()

    subprocess.Popen(["powershell.exe", "-NoProfile", "-Command", """
        Add-Type -AssemblyName System.Windows.Forms; $f = New-Object Windows.Forms.Form -Property @{Text='Stick test window'; Width=400; Height=250; ShowInTaskbar=$false}
        $f.Controls.Add((New-Object Windows.Forms.Button -Property @{Text='Press me'; Left=20; Top=20}))
        $f.Controls.Add((New-Object Windows.Forms.CheckBox -Property @{Text='Tick'; Left=20; Top=60; Checked=$true}))
        $f.Controls.Add((New-Object Windows.Forms.TextBox -Property @{Text='hello é'; Left=20; Top=100}))
        $f.Controls.Add((New-Object Windows.Forms.TextBox -Property @{Text='secret'; Left=20; Top=140; UseSystemPasswordChar=$true}))
        $t = New-Object Windows.Forms.Timer -Property @{Interval=9000}; $t.add_Tick({$f.Close()}); $t.Start(); [void]$f.ShowDialog()"""], creationflags=subprocess.CREATE_NO_WINDOW)
    for _ in range(30):
        r = call("ui", window="Stick test window", max_width=1400)
        if "error" not in r:
            break
        time.sleep(0.3)
    text = r["data"].decode()
    check("window as text", 'button "Press me" (' in text and "[on]" in text and "hello é" in text and r["width"] <= 1400, r.get("error") or text)
    check("passwords are not read", "secret" not in text and "password field (" in text, text)
    check("unknown window", "error" in call("ui", window="no such window here"))

    r = call("screenshot", max_width=800)  # only the format is checked; the picture is not kept
    check("screenshot", r["data"][:3] == b"\xff\xd8\xff" and r.get("width", 0) <= 800, r.get("error"))
finally:
    conn.shutdown(socket.SHUT_RDWR)  # close() alone waits for the reader thread
    conn.close()
    try:
        proc.wait(10)
        check("helper exits on disconnect", True)
    except subprocess.TimeoutExpired:
        proc.kill()
        check("helper exits on disconnect", False)
    subprocess.run(["cmd", "/c", "rmdir", "/s", "/q", tmp])
print("%d/%d passed in %.0fs" % (sum(results), len(results), time.time() - t0))
raise SystemExit(0 if all(results) else 1)
