"""Run the Windows helper on this machine over loopback TCP and check every operation."""
import base64, hashlib, json, os, queue, socket, subprocess, tempfile, threading, time

HELPER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "target", "helper.ps1")
srv = socket.create_server(("127.0.0.1", 0))
srv.settimeout(40)
t0 = time.time()
proc = subprocess.Popen(
    ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", HELPER, "-Tcp", "127.0.0.1:%d" % srv.getsockname()[1]],
    stdin=subprocess.DEVNULL, creationflags=subprocess.CREATE_NO_WINDOW)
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


results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print("%s  %s %s" % ("PASS" if ok else "FAIL", name, "" if ok else detail))


tmp = tempfile.mkdtemp(prefix="stick test ")
try:
    r = call("hello")
    check("hello", r["os"] == "windows" and r["user"].lower().endswith(os.environ["USERNAME"].lower()), r)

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
