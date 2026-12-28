"""Run stickd without a Pi (Linux/WSL): fake USB input, real MCP protocol, real or fake helper.
   test_stickd.py          protocol and keyboard checks
   test_stickd.py --wait   also wait for the real Windows helper on 127.0.0.1:7000"""
import http.client, json, os, shutil, socket, subprocess, sys, tempfile, threading, time, types

here = os.path.dirname(os.path.abspath(__file__))
src = open(here + "/../pi/stickd", encoding="utf-8").read()
src = src.replace('"10.55.0.1"', '"0.0.0.0"').replace("usb_listener(80)", "usb_listener(8080)").replace("/run/stick", "/tmp/stick")
src = src.replace("(USB_IP, 80)", "(USB_IP, 8080)")
# A pretend stick: its files in a temporary folder, and commands that would change this machine replaced
top = tempfile.mkdtemp(prefix="stick-test-")
share = top + "/share"
os.makedirs(share); os.makedirs(top + "/bin"); os.makedirs(top + "/ssh")
for name in ("pi/layouts.json", "pi/view.html", "target/helper.ps1"):
    shutil.copy(here + "/../" + name, share)
open(share + "/start.sh", "w").write("#!/bin/sh\necho start\n")
open(share + "/helper-linux-amd64", "wb").write(b"\x7fELF")
open(top + "/ssh/host.pub", "w").write("ssh-ed25519 AAAAhost root@x\n")
for name in ("stick-card", "chpasswd", "nft", "networkctl", "stick-gadget"):
    open(top + "/bin/" + name, "w").write('#!/bin/sh\necho "%s $*" >> %s/calls\ncat > /dev/null < /dev/null\n' % (name, top))
    os.chmod(top + "/bin/" + name, 0o755)
os.environ["PATH"] = top + "/bin:" + os.environ["PATH"]
for old, new in (("/usr/local/share/claude-stick", share), ("/etc/claude-stick", top + "/conf"), ("/root/.ssh/authorized_keys", top + "/ssh/keys"),
                 ("/etc/ssh/ssh_host_ed25519_key.pub", top + "/ssh/host.pub"), ("/run/systemd", top + "/systemd"), ("/proc/sys/net/ipv4/ip_forward", top + "/forward"),
                 ("/usr/local/sbin/stick-gadget", "stick-gadget")):
    assert old in src, old
    src = src.replace(old, new)
os.makedirs(top + "/conf")
d = types.ModuleType("stickd")
exec(compile(src, "stickd", "exec"), d.__dict__)
reports = []
num = [0]  # Num Lock on the pretend computer


def send(self, dev, r):
    reports.append((dev, bytes(r)))
    num[0] ^= dev == "/dev/hidg0" and r[2] == 83


d.Input._send = send
d.Input.lights = lambda self, wait=0: num[0]
threading.Thread(target=d.main, daemon=True).start()
time.sleep(0.5)
s = socket.socket(socket.AF_UNIX); s.connect("/tmp/stickd.sock"); f = s.makefile("rb"); n = 0
fails = 0


def rpc(method, **params):
    global n
    n += 1
    s.sendall(json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params}).encode() + b"\n")
    return json.loads(f.readline())


def tool(name, **a):
    r = rpc("tools/call", name=name, arguments=a)["result"]
    return r["content"][0].get("text", r["content"][0]), r.get("isError", False)


def check(name, ok, detail=""):
    global fails
    fails += not ok
    print(("PASS  " if ok else "FAIL  ") + name, "" if ok else repr(detail)[:500], flush=True)


r = rpc("initialize", protocolVersion="2025-06-18", capabilities={}, clientInfo={"name": "t", "version": "0"})
check("initialize", r["result"]["serverInfo"]["name"] == "claude-stick", r)
s.sendall(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
tools = rpc("tools/list")["result"]["tools"]
check("tools listed", len(tools) == 13 and all(t["inputSchema"]["type"] == "object" for t in tools), [t["name"] for t in tools])
check("unknown method is an error", "error" in rpc("nope"))
r = tool("run", command="x")
check("run before connect explains itself", r[1] and "iex (irm" in r[0] and "curl" in r[0], r)
reports.clear(); tool("type_text", text="Hi!")
check("typing", [r for _, r in reports if any(r)] == [bytes([2, 0, 11, 0, 0, 0, 0, 0]), bytes([0, 0, 12, 0, 0, 0, 0, 0]), bytes([2, 0, 30, 0, 0, 0, 0, 0])], reports)
reports.clear(); tool("press_keys", keys="ctrl+alt+del")
check("ctrl+alt+del", reports[0][1] == bytes([5, 0, 76, 0, 0, 0, 0, 0]) and not any(reports[-1][1]), reports)
for state in 0, 1:
    num[0] = state; reports.clear(); tool("type_text", text="|", layout="alt")
    digits = [r for _, r in reports if r[2] not in (0, 83)]
    check("alt code 0124, Num Lock %s" % ("on" if state else "off"), [r[2] for r in digits] == [98, 89, 90, 92] and all(r[0] == 4 for r in digits), reports)
    check("Num Lock put back", num[0] == state, reports)
check("bad key reported", tool("press_keys", keys="banana")[1])
reports.clear(); tool("type_text", text="é/à", layout="fr-ca")
check("Canadian French, with a dead key", [(r[0], r[2]) for _, r in reports if r[2]] == [(0, 56), (2, 32), (0, 52), (0, 4)], reports)
r = tool("type_text", text="日", layout="de")
check("impossible character is refused", r[1] and "日" in r[0], r)
check("unknown layout is refused", tool("type_text", text="a", layout="klingon")[1])


def web(port, method, path, body=None, **headers):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    c.request(method, path, body, {k.replace("_", "-"): v for k, v in headers.items()})
    a = c.getresponse()
    return a.status, a.read(), a


ps, sh = web(8080, "GET", "/", User_Agent="Mozilla/5.0 WindowsPowerShell/5.1"), web(8080, "GET", "/", User_Agent="curl/8.5")
check("PowerShell gets the Windows helper", b"$Tcp = '0.0.0.0:7000'" in ps[1] and b"param(" not in ps[1][:900], ps[1][:200])
check("curl gets the Linux and Mac one", sh[1].startswith(b"#!/bin/sh"), sh[1][:100])
check("helper program", web(8080, "GET", "/helper-linux-amd64")[1] == b"\x7fELF" and web(8080, "GET", "/helper-linux-..%2f..")[0] == 404 and web(8080, "GET", "/../conf")[0] == 404)

key = json.dumps({"key": "ssh-ed25519 " + "A" * 68 + " claude-stick"})
check("web pages cannot pair", web(8080, "POST", "/pair", key)[0] == 404 and web(8080, "POST", "/pair", key, X_Claude_Stick="pair", Origin="http://evil")[0] == 404
      and not os.path.exists(top + "/ssh/keys"))
check("bad key cannot pair", web(8080, "POST", "/pair", json.dumps({"key": 'command="x" ssh-ed25519 ' + "A" * 68}), X_Claude_Stick="pair")[0] == 400)
a, b = web(8080, "POST", "/pair", key, X_Claude_Stick="pair"), web(8080, "POST", "/pair", key, X_Claude_Stick="pair")
check("first laptop pairs, second is refused", a[0] == 200 and json.loads(a[1])["host_key"] == "ssh-ed25519 AAAAhost" and b[0] == 409
      and os.stat(top + "/ssh/keys").st_mode & 0o777 == 0o600, (a[:2], b[:2]))

secret = open(top + "/conf/view.key").read()
check("live page needs its link", web(8090, "GET", "/")[0] == 403 and web(8090, "GET", "/?k=wrong")[0] == 403 and web(8090, "GET", "/frame")[0] == 403)
r = web(8090, "GET", "/?k=" + secret)
cookie = r[2].getheader("Set-Cookie", "").split(";")[0]
check("the link opens it", r[0] == 303 and b"<title>Claude Stick" in web(8090, "GET", "/", Cookie=cookie)[1])
check("no helper is explained", web(8090, "GET", "/frame", Cookie=cookie)[0] == 503)
reports.clear()
say = json.dumps({"do": "keys", "mods": 2, "keys": [4]})
check("control only from the page itself", web(8090, "POST", "/input", say, Cookie=cookie)[0] == 403 and web(8090, "POST", "/input", say, Cookie=cookie, Origin="http://evil")[0] == 403
      and web(8090, "POST", "/input", say, Origin="http://127.0.0.1:8090")[0] == 403 and not reports)
check("keys from the page", web(8090, "POST", "/input", say, Cookie=cookie, Origin="http://127.0.0.1:8090")[0] == 200 and reports == [("/dev/hidg0", bytes([2, 0, 4, 0, 0, 0, 0, 0]))], reports)

check("USB mode is remembered", not tool("usb_mode", mode="keyboard")[1] and open(top + "/conf/usb-mode").read() == "keyboard" and '"keyboard"' in tool("status")[0])
check("rescue mode needs its image", tool("usb_mode", mode="rescue")[1])
tool("usb_mode", mode="full")

if "--wait" in sys.argv:
    with d.STATE.ready:
        d.STATE.ready.wait_for(lambda: d.STATE.helper, 40)
    check("real helper connected", d.STATE.helper is not None)
    c = socket.socket(socket.AF_UNIX); c.connect("/tmp/stickd.sock"); c.sendall(b'{"copy":1}\n'); cf = c.makefile("rb")
    check("copy connection", json.loads(cf.readline()) == {"ready": True})
    c.sendall(b'{"op":"stat","path":"C:/Windows"}\n')
    r = json.loads(cf.readline())
    check("copy reaches the helper", r.get("kind") == "dir", r)
    c.shutdown(socket.SHUT_RDWR)
    r = web(8090, "GET", "/frame?w=640&q=40", Cookie=cookie)
    check("live picture", r[0] == 200 and r[1][:3] == b"\xff\xd8\xff" and r[2].getheader("X-Frame") == "1", r[:2])
    check("window as text", tool("read_window")[0].startswith("Window: "), tool("read_window"))
    check("status names the computer", '"os": "windows"' in tool("status")[0], tool("status"))
    r = tool("run", command="Write-Output 'é ok'; exit 3")
    check("run with exit code", r[0].startswith("é ok") and "[exit code 3]" in r[0], r)
    p = "$env:TEMP".replace("$env:TEMP", "%TEMP%\\stick_test_file.txt")
    check("write, edit, read", not tool("write_file", path=p, content="a\r\nb é\r\nc\r\n")[1] and tool("edit_file", path=p, old_text="b é\nc", new_text="B\nC") [0].startswith("Replaced 1")
          and tool("read_file", path=p)[0] == "1\ta\n2\tB\n3\tC", tool("read_file", path=p))
    check("edit with no match fails", tool("edit_file", path=p, old_text="zzz", new_text="")[1])
    tool("run", command="Remove-Item $env:TEMP\\stick_test_file.txt")
    shot, err = tool("screenshot", max_width=640)  # not saved
    check("screenshot", not err and shot["mimeType"] == "image/jpeg", err)
    reports.clear(); tool("mouse", x=320, y=0)
    check("mouse", reports[0][0] == "/dev/hidg1" and abs(int.from_bytes(reports[0][1][1:3], "little") - 16384) < 3, reports[0])
shutil.rmtree(top)
print("failed:", fails, flush=True)
os._exit(bool(fails))
