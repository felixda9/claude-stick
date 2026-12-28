# Claude Stick helper for Windows. Runs in a visible window as the logged-in user and
# carries out requests from the stick until the window is closed or the stick is unplugged.
# Every request is shown in the window.
# Protocol: one JSON object per line in each direction, binary data as base64.
param([string]$Com, [string]$Tcp)
$ErrorActionPreference = 'Stop'

Add-Type -ReferencedAssemblies System.Web.Extensions, System.Drawing, System.Windows.Forms, UIAutomationClient, UIAutomationTypes, WindowsBase -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Automation;
using System.Windows.Forms;
using Msg = System.Collections.Generic.Dictionary<string, object>;

public class StickHelper {
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, IntPtr process);
    [DllImport("user32.dll")] static extern IntPtr GetKeyboardLayout(uint thread);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetKeyboardLayoutName(StringBuilder name);
    [DllImport("user32.dll")] static extern bool GetCursorInfo(ref CursorInfo info);
    [DllImport("user32.dll")] static extern bool GetIconInfo(IntPtr icon, out IconInfo info);
    [DllImport("user32.dll")] static extern bool DrawIconEx(IntPtr dc, int x, int y, IntPtr icon, int w, int h, uint step, IntPtr brush, uint flags);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr o);
    [DllImport("msvcrt.dll", CallingConvention = CallingConvention.Cdecl)] static extern int memcmp(IntPtr a, byte[] b, UIntPtr length);
    [StructLayout(LayoutKind.Sequential)] struct CursorInfo { public int Size, Flags; public IntPtr Cursor; public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct IconInfo { public bool Icon; public int X, Y; public IntPtr Mask, Color; }
    const int Chunk = 48 * 1024;
    static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);
    readonly Stream io;
    readonly object writeLock = new object();
    readonly ConcurrentDictionary<string, Process> running = new ConcurrentDictionary<string, Process>();
    string cwd = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    readonly string host;   // null on the serial port, which has room for one connection only

    public StickHelper(Stream s, string tcpHost) { io = s; host = tcpHost; SetProcessDPIAware(); }

    // One line per request, so the person at this computer can follow along. Written by its own thread:
    // selecting text in the window pauses its output, which must not pause the work.
    static readonly BlockingCollection<string> log = new BlockingCollection<string>(1000);

    static StickHelper() {
        Thread t = new Thread(delegate() { foreach (string line in log.GetConsumingEnumerable()) Console.WriteLine(line); });
        t.IsBackground = true; t.Start();
    }

    static void Log(string what, string detail) {
        StringBuilder b = new StringBuilder();
        string[] lines = (detail ?? "").Trim().Split('\n');
        foreach (char c in lines[0].TrimEnd()) b.Append(char.IsControl(c) ? ' ' : c);
        bool more = lines.Length > 1 || b.Length > 150;
        if (b.Length > 150) b.Length = 150;
        log.TryAdd(string.Format("{0:HH:mm:ss}  {1,-11} {2}{3}", DateTime.Now, what, b, more ? " ..." : ""));
    }

    static string Size(double n) {
        string[] unit = { "bytes", "KB", "MB", "GB", "TB" }; int i = 0;
        while (n >= 1000 && i < 4) { n /= 1000; i++; }
        return n.ToString(i == 0 ? "0" : "0.#") + " " + unit[i];
    }

    static JavaScriptSerializer Json() { return new JavaScriptSerializer { MaxJsonLength = int.MaxValue }; }

    void Send(string id, params object[] kv) {
        Msg m = new Msg(); m["id"] = id;
        for (int i = 0; i < kv.Length; i += 2) m[(string)kv[i]] = kv[i + 1];
        byte[] b = Utf8.GetBytes(Json().Serialize(m) + "\n");
        lock (writeLock) { io.Write(b, 0, b.Length); io.Flush(); }
    }

    static string Str(Msg m, string k, string d) { object v; return m.TryGetValue(k, out v) && v != null ? Convert.ToString(v) : d; }
    static long Num(Msg m, string k, long d) { object v; return m.TryGetValue(k, out v) && v != null ? Convert.ToInt64(v) : d; }

    public void Loop() {
        StreamReader r = new StreamReader(io, Utf8, false, 65536);
        string line;
        try {
            while ((line = r.ReadLine()) != null) {
                if (line.Trim().Length == 0) continue;
                Msg m;
                try { m = Json().Deserialize<Msg>(line); } catch (Exception) { continue; }
                Thread t = new Thread(delegate() { Handle(m); });
                t.IsBackground = true;
                t.Start();
            }
        } finally {
            foreach (string id in running.Keys) Kill(id);
        }
    }

    void Handle(Msg m) {
        string id = Str(m, "id", "");
        try {
            switch (Str(m, "op", "")) {
                case "hello": Hello(id); break;
                case "run": Run(id, m); break;
                case "kill": Send(id, "done", true, "killed", Kill(Str(m, "target", ""))); break;
                case "read": Read(id, m); break;
                case "write": Write(id, m); break;
                case "screenshot": Screenshot(id, m); break;
                case "ui": Ui(id, m); break;
                case "data": Data(id, m); break;
                default: Send(id, "done", true, "error", "unknown op"); break;
            }
        } catch (Exception e) {
            try { Send(id, "done", true, "error", e.Message); } catch (Exception) { }
        }
    }

    void Hello(string id) {
        bool admin = new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
        Rectangle s = SystemInformation.VirtualScreen;
        Send(id, "done", true, "os", "windows", "version", Environment.OSVersion.Version.ToString(), "host", Environment.MachineName,
            "user", Environment.UserDomainName + "\\" + Environment.UserName, "admin", admin, "cwd", cwd,
            "screen", new int[] { s.X, s.Y, s.Width, s.Height }, "screens", Screen.AllScreens.Length,
            "arch", Environment.GetEnvironmentVariable("PROCESSOR_ARCHITECTURE"), "keyboard", Keyboard(),
            "caps", host == null ? new string[] { "ui" } : new string[] { "copy", "stream", "ui" });
    }

    static string Keyboard() {
        StringBuilder name = new StringBuilder(9);
        // The layout's name can only be asked for the current thread; it starts with the user's default one
        long now = GetKeyboardLayout(GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero)).ToInt64();
        if (GetKeyboardLayoutName(name) && GetKeyboardLayout(0).ToInt64() == now) return name.ToString();
        int id = (int)(now >> 16) & 0xFFFF;
        return (id >> 12 == 0xF ? "" : id.ToString("x8"));
    }

    // The command arrives on stdin, so it has no length limit and needs no quoting.
    const string Runner =
        "$ProgressPreference='SilentlyContinue';$u=New-Object Text.UTF8Encoding $false;" +
        "[Console]::OutputEncoding=$u;$OutputEncoding=$u;" +
        "$__c=(New-Object IO.StreamReader([Console]::OpenStandardInput(),$u)).ReadToEnd();$global:LASTEXITCODE=0;$__ok=$true;" +
        "try{. ([scriptblock]::Create($__c)) | Out-Default;$__ok=$?}catch{$__ok=$false;[Console]::Error.WriteLine(($_|Out-String).Trim())}" +
        "finally{[IO.File]::WriteAllText($env:STICK_CWD,(Get-Location -PSProvider FileSystem).ProviderPath)};" +
        "if($LASTEXITCODE){exit $LASTEXITCODE};if(-not $__ok){exit 1}";

    void Run(string id, Msg m) {
        Log("run", Str(m, "cmd", ""));
        int timeout = (int)Num(m, "timeout_ms", 120000);
        string dir = Str(m, "cwd", cwd), cwdFile = Path.GetTempFileName();
        try {
            ProcessStartInfo si = new ProcessStartInfo("powershell.exe",
                "-NoLogo -NoProfile -NonInteractive -OutputFormat Text -Command \"" + Runner + "\"");
            si.UseShellExecute = false; si.CreateNoWindow = true; si.WorkingDirectory = Directory.Exists(dir) ? dir : cwd;
            si.RedirectStandardInput = si.RedirectStandardOutput = si.RedirectStandardError = true;
            si.EnvironmentVariables["STICK_CWD"] = cwdFile;
            using (Process p = Process.Start(si)) {
                running[id] = p;
                Thread o = Pump(id, "out", p.StandardOutput.BaseStream), e = Pump(id, "err", p.StandardError.BaseStream);
                byte[] code = Utf8.GetBytes(Str(m, "cmd", ""));
                try { p.StandardInput.BaseStream.Write(code, 0, code.Length); p.StandardInput.Close(); } catch (IOException) { }
                bool ended = p.WaitForExit(timeout);
                if (!ended) { Kill(id); p.WaitForExit(5000); }
                // A program left running in the background can hold the pipes open; don't wait for it.
                o.Join(1000); e.Join(1000);
                Process gone; running.TryRemove(id, out gone);
                string now = File.ReadAllText(cwdFile);
                if (now.Length > 0) cwd = now;
                Send(id, "done", true, "exit", p.HasExited ? p.ExitCode : -1, "timed_out", !ended, "cwd", cwd);
            }
        } finally { try { File.Delete(cwdFile); } catch (IOException) { } }
    }

    Thread Pump(string id, string name, Stream s) {
        Thread t = new Thread(delegate() {
            byte[] b = new byte[Chunk]; int n;
            try { while ((n = s.Read(b, 0, b.Length)) > 0) Send(id, name, Convert.ToBase64String(b, 0, n)); } catch (Exception) { }
        });
        t.IsBackground = true; t.Start();
        return t;
    }

    bool Kill(string id) {
        Process p;
        if (!running.TryGetValue(id, out p)) return false;
        try {
            ProcessStartInfo si = new ProcessStartInfo("taskkill.exe", "/T /F /PID " + p.Id);
            si.UseShellExecute = false; si.CreateNoWindow = true; si.RedirectStandardOutput = si.RedirectStandardError = true;
            using (Process k = Process.Start(si)) k.WaitForExit(5000);
            return true;
        } catch (Exception) { return false; }
    }

    string Full(string path) { return Path.GetFullPath(Path.Combine(cwd, Environment.ExpandEnvironmentVariables(path))); }

    void Read(string id, Msg m) {
        Log("read", Full(Str(m, "path", "")));
        using (FileStream f = new FileStream(Full(Str(m, "path", "")), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
            f.Seek(Num(m, "offset", 0), SeekOrigin.Begin);
            long left = Num(m, "length", long.MaxValue);
            byte[] b = new byte[Chunk]; int n;
            while (left > 0 && (n = f.Read(b, 0, (int)Math.Min(b.Length, left))) > 0) { Send(id, "data", Convert.ToBase64String(b, 0, n)); left -= n; }
            Send(id, "done", true, "size", f.Length, "path", f.Name);
        }
    }

    void Write(string id, Msg m) {
        string path = Full(Str(m, "path", ""));
        if (Num(m, "append", 0) == 0) Log("write", path);
        Directory.CreateDirectory(Path.GetDirectoryName(path));
        byte[] b = Convert.FromBase64String(Str(m, "data", ""));
        using (FileStream f = new FileStream(path, Num(m, "append", 0) != 0 ? FileMode.Append : FileMode.Create, FileAccess.Write)) f.Write(b, 0, b.Length);
        Send(id, "done", true, "path", path, "written", b.Length);
    }

    static Bitmap Desktop() {
        Rectangle v = SystemInformation.VirtualScreen;
        Bitmap b = new Bitmap(v.Width, v.Height, PixelFormat.Format24bppRgb);
        using (Graphics g = Graphics.FromImage(b)) {
            g.CopyFromScreen(v.X, v.Y, 0, 0, v.Size);
            CursorInfo c = new CursorInfo(); c.Size = Marshal.SizeOf(typeof(CursorInfo));
            IconInfo i;
            if (GetCursorInfo(ref c) && c.Flags == 1 && GetIconInfo(c.Cursor, out i)) {
                IntPtr dc = g.GetHdc();
                DrawIconEx(dc, c.X - v.X - i.X, c.Y - v.Y - i.Y, c.Cursor, 0, 0, 0, IntPtr.Zero, 3);
                g.ReleaseHdc(dc);
                DeleteObject(i.Mask); DeleteObject(i.Color);
            }
        }
        return b;
    }

    static byte[] Jpeg(Bitmap full, int maxWidth, long quality, InterpolationMode mode, out int w, out int h) {
        double scale = Math.Min(1.0, (double)maxWidth / full.Width);
        w = Math.Max(1, (int)(full.Width * scale)); h = Math.Max(1, (int)(full.Height * scale));
        using (Bitmap small = new Bitmap(w, h, PixelFormat.Format24bppRgb))
        using (MemoryStream ms = new MemoryStream()) {
            using (Graphics g = Graphics.FromImage(small)) { g.InterpolationMode = mode; g.DrawImage(full, 0, 0, w, h); }
            EncoderParameters q = new EncoderParameters(1);
            q.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, quality);
            foreach (ImageCodecInfo c in ImageCodecInfo.GetImageEncoders()) if (c.MimeType == "image/jpeg") small.Save(ms, c, q);
            return ms.ToArray();
        }
    }

    void Screenshot(string id, Msg m) {
        Log("screenshot", "");
        Rectangle v = SystemInformation.VirtualScreen;
        int w, h;
        byte[] b;
        using (Bitmap full = Desktop()) b = Jpeg(full, (int)Num(m, "max_width", 1600), Num(m, "quality", 75), InterpolationMode.HighQualityBicubic, out w, out h);
        for (int i = 0; i < b.Length; i += Chunk) Send(id, "data", Convert.ToBase64String(b, i, Math.Min(Chunk, b.Length - i)));
        Send(id, "done", true, "width", w, "height", h, "screen", new int[] { v.X, v.Y, v.Width, v.Height });
    }

    // ---- the window in front, as text

    void Ui(string id, Msg m) {
        string wanted = Str(m, "window", "");
        AutomationElement top = null;
        if (wanted == "") top = AutomationElement.FromHandle(GetForegroundWindow());
        else foreach (AutomationElement e in AutomationElement.RootElement.FindAll(TreeScope.Children, Condition.TrueCondition))
            if (e.Current.Name.IndexOf(wanted, StringComparison.OrdinalIgnoreCase) >= 0) { top = e; break; }
        if (top == null) throw new Exception("no window has \"" + wanted + "\" in its title");
        Log("read window", top.Current.Name);

        Rectangle v = SystemInformation.VirtualScreen;
        double scale = Math.Min(1.0, (double)Num(m, "max_width", 1400) / v.Width);
        CacheRequest cache = new CacheRequest();
        foreach (AutomationProperty p in new AutomationProperty[] { AutomationElement.NameProperty, AutomationElement.ControlTypeProperty,
                AutomationElement.BoundingRectangleProperty, AutomationElement.IsEnabledProperty, AutomationElement.IsOffscreenProperty,
                AutomationElement.HasKeyboardFocusProperty, AutomationElement.IsPasswordProperty, ValuePattern.ValueProperty,
                TogglePattern.ToggleStateProperty, SelectionItemPattern.IsSelectedProperty }) cache.Add(p);
        cache.Add(ValuePattern.Pattern); cache.Add(TogglePattern.Pattern); cache.Add(SelectionItemPattern.Pattern);

        StringBuilder text = new StringBuilder("Window: " + top.Current.Name + "\n(x,y is the middle of each item)\n");
        int count = 0;
        Stopwatch time = Stopwatch.StartNew();
        using (cache.Activate()) Walk(top.GetUpdatedCache(cache), 0, v, scale, text, ref count, time);
        if (count >= MaxItems || time.ElapsedMilliseconds > MaxTime) text.Append("... more items were left out\n");
        byte[] b = Utf8.GetBytes(text.ToString());
        for (int i = 0; i < b.Length; i += Chunk) Send(id, "data", Convert.ToBase64String(b, i, Math.Min(Chunk, b.Length - i)));
        Send(id, "done", true, "width", Math.Max(1, (int)(v.Width * scale)), "height", Math.Max(1, (int)(v.Height * scale)), "items", count);
    }

    const int MaxItems = 400, MaxTime = 8000;

    static object Cached(AutomationElement e, AutomationProperty p) {
        object o = e.GetCachedPropertyValue(p, true);
        return o == AutomationElement.NotSupported ? null : o;
    }

    static void Walk(AutomationElement e, int depth, Rectangle v, double scale, StringBuilder text, ref int count, Stopwatch time) {
        if (count >= MaxItems || time.ElapsedMilliseconds > MaxTime) return;
        AutomationElement.AutomationElementInformation c = e.Cached;
        System.Windows.Rect r = c.BoundingRectangle;
        string kind = c.ControlType.ProgrammaticName.Replace("ControlType.", "").ToLowerInvariant();
        // Nothing from a password field, not even its name: some programs put the password there
        string name = c.IsPassword ? "" : Short(c.Name), value = c.IsPassword ? null : Short(Cached(e, ValuePattern.ValueProperty) as string);
        if (c.IsPassword) kind = "password field";
        bool visible = !c.IsOffscreen && !r.IsEmpty && r.Width > 0;
        bool useful = name != "" || !string.IsNullOrEmpty(value) || kind == "edit" || c.IsPassword || kind == "button" || kind == "checkbox";
        if (visible && useful && depth > 0 && kind != "titlebar" && kind != "scrollbar" && kind != "thumb") {
            count++;
            text.Append(' ', Math.Min(depth - 1, 8) * 2).Append(kind);
            if (name != "") text.Append(" \"").Append(name).Append('"');
            if (!string.IsNullOrEmpty(value) && value != name) text.Append(" = \"").Append(value).Append('"');
            text.AppendFormat(" ({0},{1})", (int)((r.X + r.Width / 2 - v.X) * scale), (int)((r.Y + r.Height / 2 - v.Y) * scale));
            object on = Cached(e, TogglePattern.ToggleStateProperty), picked = Cached(e, SelectionItemPattern.IsSelectedProperty);
            if (on is ToggleState) text.Append((ToggleState)on == ToggleState.On ? " [on]" : " [off]");
            if (picked is bool && (bool)picked) text.Append(" [selected]");
            if (c.HasKeyboardFocus) text.Append(" [focus]");
            if (!c.IsEnabled) text.Append(" [disabled]");
            text.Append('\n');
        }
        if (c.IsOffscreen && depth > 1) return;
        AutomationElement child = null;
        try { child = TreeWalker.ControlViewWalker.GetFirstChild(e, CacheRequest.Current); } catch (ElementNotAvailableException) { }
        while (child != null && count < MaxItems && time.ElapsedMilliseconds < MaxTime) {
            Walk(child, depth + 1, v, scale, text, ref count, time);
            try { child = TreeWalker.ControlViewWalker.GetNextSibling(child, CacheRequest.Current); } catch (ElementNotAvailableException) { break; }
        }
    }

    static string Short(string s) {
        s = (s ?? "").Replace("\r", "").Replace("\n", " ").Trim();
        return s.Length > 200 ? s.Substring(0, 200) + "..." : s;
    }

    // ---- data connections: file copies and the live screen

    void Data(string id, Msg m) {
        string kind = Str(m, "kind", "");
        if (host == null) throw new Exception("this needs the USB network, not the serial port");
        if (kind != "copy" && kind != "stream") throw new Exception("unknown kind of connection");
        string port = Environment.GetEnvironmentVariable("STICK_DATA_PORT");
        TcpClient c = new TcpClient(host, port == null ? 7001 : int.Parse(port));
        c.NoDelay = true;
        Stream s = c.GetStream();
        Line(s, Str(m, "token", ""));
        Send(id, "done", true);
        try { if (kind == "copy") Copies(s); else Pictures(s); }
        catch (IOException) { } catch (ObjectDisposedException) { }
        finally { c.Close(); }
    }

    static void Line(Stream s, string text) { byte[] b = Utf8.GetBytes(text + "\n"); s.Write(b, 0, b.Length); }

    static void Answer(Stream s, params object[] kv) {
        Msg m = new Msg();
        for (int i = 0; i < kv.Length; i += 2) m[(string)kv[i]] = kv[i + 1];
        Line(s, Json().Serialize(m));
    }

    // Byte by byte on purpose: raw file data may follow the line at once
    static Msg Ask(Stream s) {
        MemoryStream b = new MemoryStream(); int c;
        while ((c = s.ReadByte()) != '\n') { if (c < 0) return null; b.WriteByte((byte)c); }
        return Json().Deserialize<Msg>(Utf8.GetString(b.ToArray()));
    }

    void Pictures(Stream s) {
        Log("live screen", "Someone is watching this screen");
        byte[] last = null; string lastSettings = null;
        try {
            Msg m;
            while ((m = Ask(s)) != null) {
                Stopwatch time = Stopwatch.StartNew();
                byte[] jpeg = null; int w = 0, h = 0;
                string settings = Str(m, "w", "") + "," + Str(m, "q", "");
                while (jpeg == null && time.ElapsedMilliseconds < 2000) {
                    long start = time.ElapsedMilliseconds;
                    using (Bitmap full = Desktop()) {
                        if (Changed(full, ref last) || settings != lastSettings) {
                            jpeg = Jpeg(full, (int)Num(m, "w", 1400), Num(m, "q", 55), InterpolationMode.Bilinear, out w, out h);
                            lastSettings = settings;
                        }
                    }
                    if (jpeg == null) Thread.Sleep((int)Math.Max(10, 70 - (time.ElapsedMilliseconds - start)));
                }
                if (jpeg == null) { Answer(s, "size", 0); continue; }
                Answer(s, "size", jpeg.Length, "w", w, "h", h);
                s.Write(jpeg, 0, jpeg.Length);
            }
        } catch (System.ComponentModel.Win32Exception) {
            Answer(s, "size", 0, "error", "The screen cannot be read right now. It may be locked, or asking for administrator approval.");
        } finally { Log("live screen", "Nobody is watching any more"); }
    }

    static bool Same(byte[] a, byte[] b) { for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) return false; return a.Length == b.Length; }

    static bool Changed(Bitmap b, ref byte[] last) {
        BitmapData d = b.LockBits(new Rectangle(0, 0, b.Width, b.Height), ImageLockMode.ReadOnly, b.PixelFormat);
        try {
            int n = d.Stride * d.Height;
            if (last != null && last.Length == n && memcmp(d.Scan0, last, (UIntPtr)(uint)n) == 0) return false;
            if (last == null || last.Length != n) last = new byte[n];
            Marshal.Copy(d.Scan0, last, 0, n);
            return true;
        } finally { b.UnlockBits(d); }
    }

    void Copies(Stream s) {
        Msg m;
        while ((m = Ask(s)) != null) {
            bool raw = false;   // once raw bytes have started, an error can only be told by hanging up
            try {
                string path = Full(Str(m, "path", ""));
                switch (Str(m, "op", "")) {
                    case "stat":
                        FileInfo f = new FileInfo(path);
                        if (f.Exists) Answer(s, "kind", "file", "size", f.Length, "mtime", Unix(f.LastWriteTimeUtc), "path", path);
                        else Answer(s, "kind", Directory.Exists(path) ? "dir" : "none", "size", 0, "mtime", 0, "path", path);
                        break;
                    case "list": List(s, path); break;
                    case "mkdir": Directory.CreateDirectory(path); Answer(s, "ok", true); break;
                    case "put": Put(s, m, path, ref raw); break;
                    case "get": Get(s, m, path, ref raw); break;
                    default: Answer(s, "error", "unknown op"); break;
                }
            } catch (Exception e) {
                if (raw || e is ObjectDisposedException) { Log("copy", "stopped: " + e.Message); return; }
                Answer(s, "error", e.Message);
            }
        }
    }

    static readonly DateTime Epoch = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc);
    static long Unix(DateTime t) { return (long)(t - Epoch).TotalSeconds; }

    static void List(Stream s, string root) {
        if (!Directory.Exists(root)) throw new Exception("no such folder: " + root);
        List<Msg> files = new List<Msg>(); List<string> dirs = new List<string>(); int skipped = 0;
        Stack<string> todo = new Stack<string>(); todo.Push("");
        while (todo.Count > 0) {
            string rel = todo.Pop();
            FileSystemInfo[] items;
            try { items = new DirectoryInfo(Path.Combine(root, rel.Replace('/', '\\'))).GetFileSystemInfos(); }
            catch (Exception) { skipped++; continue; }
            foreach (FileSystemInfo i in items) {
                string p = rel == "" ? i.Name : rel + "/" + i.Name;
                // Links could lead anywhere, even back here. Cloud files are fine: they are not links.
                if ((i.Attributes & FileAttributes.ReparsePoint) != 0 && ((i.Attributes & FileAttributes.Directory) != 0 || i is FileInfo && ((FileInfo)i).Length == 0)) { skipped++; continue; }
                FileInfo f = i as FileInfo;
                if (f == null) { dirs.Add(p); todo.Push(p); continue; }
                Msg e = new Msg(); e["p"] = p; e["s"] = f.Length; e["t"] = Unix(f.LastWriteTimeUtc);
                files.Add(e);
            }
        }
        Answer(s, "path", root, "files", files, "dirs", dirs, "skipped", skipped);
    }

    static void Put(Stream s, Msg m, string path, ref bool raw) {
        long size = Num(m, "size", 0);
        string key = Str(m, "key", ""), folder = Path.GetDirectoryName(path);
        if (key.Length != 16 || key.Trim("0123456789abcdef".ToCharArray()) != "") throw new Exception("bad key");
        if (Directory.Exists(path)) throw new Exception("there is already a folder with that name: " + path);
        Directory.CreateDirectory(folder);
        string part = Path.Combine(folder, "." + Path.GetFileName(path) + "." + key + ".part");
        Log("copy to", path + " (" + Size(size) + ")");
        byte[] hash;
        using (SHA256 sha = SHA256.Create())
        using (FileStream f = new FileStream(part, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read)) {
            if (f.Length > size) f.SetLength(0);
            byte[] b = new byte[Block];
            long have = f.Length;
            Hash(sha, f, have, b);
            Answer(s, "have", have);
            raw = true;
            for (long left = size - have; left > 0; ) {
                int n = s.Read(b, 0, (int)Math.Min(b.Length, left));
                if (n == 0) throw new IOException("the connection ended early");
                f.Write(b, 0, n); sha.TransformBlock(b, 0, n, null, 0); left -= n;
            }
            byte[] sent = new byte[32];
            for (int got = 0, n; got < 32; got += n) if ((n = s.Read(sent, got, 32 - got)) == 0) throw new IOException("the connection ended early");
            raw = false;
            sha.TransformFinalBlock(b, 0, 0); hash = sha.Hash;
            if (!Same(hash, sent)) { f.Close(); File.Delete(part); throw new Exception("the file arrived damaged, try again"); }
            f.Flush(true);
        }
        File.SetLastWriteTimeUtc(part, Epoch.AddSeconds(Num(m, "mtime", 0)));
        if (File.Exists(path)) File.Replace(part, path, null); else File.Move(part, path);
        Answer(s, "ok", true);
    }

    const int Block = 256 * 1024;

    static void Hash(SHA256 sha, Stream f, long length, byte[] b) {
        f.Position = 0;
        while (length > 0) {
            int n = f.Read(b, 0, (int)Math.Min(b.Length, length));
            if (n == 0) throw new IOException("the file got shorter while it was being read");
            sha.TransformBlock(b, 0, n, null, 0); length -= n;
        }
    }

    static void Get(Stream s, Msg m, string path, ref bool raw) {
        using (SHA256 sha = SHA256.Create())
        using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
            long size = f.Length, offset = Num(m, "offset", 0);
            if (offset < 0 || offset > size) throw new Exception("the file is shorter than what was already copied");
            Log("copy from", path + " (" + Size(size) + ")");
            byte[] b = new byte[Block];
            Hash(sha, f, offset, b);
            Answer(s, "size", size, "mtime", Unix(File.GetLastWriteTimeUtc(path)));
            raw = true;
            for (long left = size - offset; left > 0; ) {
                int n = f.Read(b, 0, (int)Math.Min(b.Length, left));
                if (n == 0) throw new IOException("the file got shorter while it was being copied");
                sha.TransformBlock(b, 0, n, null, 0); s.Write(b, 0, n); left -= n;
            }
            sha.TransformFinalBlock(b, 0, 0);
            s.Write(sha.Hash, 0, 32);
        }
    }
}
'@

$Host.UI.RawUI.WindowTitle = 'Claude Stick - close this window to disconnect'
if ($Tcp) {
    $hostName, $port = $Tcp -split ':'
    $client = New-Object Net.Sockets.TcpClient $hostName, ([int]$port)
    $client.NoDelay = $true
    $stream = $client.GetStream()
} else {
    if (-not $Com) {
        $dev = Get-CimInstance Win32_PnPEntity -Filter "DeviceID LIKE 'USB\\VID_1D6B&PID_0104%' AND Name LIKE '%(COM%'" | Select-Object -First 1
        if (-not $dev) { throw 'Claude Stick serial port not found' }
        $Com = [regex]::Match($dev.Name, 'COM\d+').Value
    }
    $serial = New-Object IO.Ports.SerialPort $Com, 115200
    $serial.DtrEnable = $true
    $serial.Open()
    $stream = $serial.BaseStream
}
Write-Host "Claude Stick is connected as $env:USERDOMAIN\$env:USERNAME. Close this window to disconnect."
(New-Object StickHelper $stream, $hostName).Loop()
