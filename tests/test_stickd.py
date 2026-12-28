"""Run stickd without a Pi (Linux/WSL): fake USB input, real MCP protocol, real or fake helper.
   test_stickd.py          protocol and keyboard checks
   test_stickd.py --wait   also wait for the real Windows helper on 127.0.0.1:7000"""
import json, os, socket, sys, threading, time, types

here = os.path.dirname(os.path.abspath(__file__))
src = open(here + "/../pi/stickd", encoding="utf-8").read()
src = src.replace('"10.55.0.1"', '"0.0.0.0"').replace("usb_listener(80)", "usb_listener(8080)").replace("/run/stick", "/tmp/stick")
src = src.replace("/usr/local/share/claude-stick", here + "/../target").replace("(USB_IP, 80)", "(USB_IP, 8080)")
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
check("tools listed", len(tools) == 11 and all(t["inputSchema"]["type"] == "object" for t in tools), [t["name"] for t in tools])
check("unknown method is an error", "error" in rpc("nope"))
check("run before connect explains itself", tool("run", command="x") == ("Not connected to the computer yet. Call the connect tool first.", True))
reports.clear(); tool("type_text", text="Hi!")
check("typing", [r for _, r in reports if any(r)] == [bytes([2, 0, 11, 0, 0, 0, 0, 0]), bytes([0, 0, 12, 0, 0, 0, 0, 0]), bytes([2, 0, 30, 0, 0, 0, 0, 0])], reports)
reports.clear(); tool("press_keys", keys="ctrl+alt+del")
check("ctrl+alt+del", reports[0][1] == bytes([5, 0, 76, 0, 0, 0, 0, 0]) and not any(reports[-1][1]), reports)
for state in 0, 1:
    num[0] = state; reports.clear(); tool("type_text", text="|", method="alt")
    digits = [r for _, r in reports if r[2] not in (0, 83)]
    check("alt code 0124, Num Lock %s" % ("on" if state else "off"), [r[2] for r in digits] == [98, 89, 90, 92] and all(r[0] == 4 for r in digits), reports)
    check("Num Lock put back", num[0] == state, reports)
check("bad key reported", tool("press_keys", keys="banana")[1])

if "--wait" in sys.argv:
    with d.STATE.ready:
        d.STATE.ready.wait_for(lambda: d.STATE.helper, 40)
    check("real helper connected", d.STATE.helper is not None)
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
print("failed:", fails, flush=True)
os._exit(bool(fails))
