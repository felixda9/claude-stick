// Runs on the laptop between Claude Code and the stick. It keeps working when the stick is unplugged or
// moves to another network, and does what needs the laptop itself: file copies and capture card pictures.
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using Msg = System.Collections.Generic.Dictionary<string, object>;

public static class Json {
    static JavaScriptSerializer New() { return new JavaScriptSerializer { MaxJsonLength = int.MaxValue, RecursionLimit = 200 }; }
    public static string Write(object o) { return New().Serialize(o); }
    public static Msg Read(string s) { return New().Deserialize<Msg>(s); }
    public static Msg Obj(params object[] kv) {
        Msg m = new Msg();
        for (int i = 0; i < kv.Length; i += 2) m[(string)kv[i]] = kv[i + 1];
        return m;
    }
    public static object Get(this Msg m, string k) { object v; return m != null && m.TryGetValue(k, out v) ? v : null; }
    public static string Str(this Msg m, string k) { object v = m.Get(k); return v == null ? null : Convert.ToString(v); }
    public static long Num(this Msg m, string k) { return Convert.ToInt64(m.Get(k) ?? 0); }
}

// Starts ssh.exe towards wherever the stick is right now
public class Stick {
    public static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);
    readonly string script; readonly string[] ssh;   // ssh arguments, with root@ADDRESS as the last one
    public readonly string Folder;

    public Stick(string script, string[] ssh, string folder) { this.script = script; this.ssh = ssh; Folder = folder; }

    public static string Quote(string a) { return a != "" && a.IndexOfAny(new[] { ' ', '"', '\t' }) < 0 ? a : "\"" + a.Replace("\"", "\\\"") + "\""; }

    static Process Start(string exe, string args) {
        ProcessStartInfo i = new ProcessStartInfo(exe, args);
        i.UseShellExecute = false; i.CreateNoWindow = true;
        i.RedirectStandardInput = i.RedirectStandardOutput = i.RedirectStandardError = true;
        i.StandardOutputEncoding = i.StandardErrorEncoding = Utf8;
        return Process.Start(i);
    }

    public static string Output(string exe, string args, int seconds, out string errors, out int code) {
        using (Process p = Start(exe, args)) {
            p.StandardInput.Close();
            StringBuilder e = new StringBuilder(), o = new StringBuilder();
            p.ErrorDataReceived += (s, x) => { if (x.Data != null) e.AppendLine(x.Data); };
            p.OutputDataReceived += (s, x) => { if (x.Data != null) o.AppendLine(x.Data); };
            p.BeginErrorReadLine(); p.BeginOutputReadLine();
            if (!p.WaitForExit(seconds * 1000)) { p.Kill(); throw new Exception(Path.GetFileName(exe) + " took too long"); }
            p.WaitForExit();
            errors = e.ToString(); code = p.ExitCode;
            return o.ToString().Trim();
        }
    }

    // Looks on USB, the network, Tailscale and finally the private hotspot. Can take a minute or two.
    public string Find() {
        string errors; int code;
        string found = Output("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File " + Quote(script) + " locate", 200, out errors, out code);
        if (code != 0 || found == "") throw new Exception("Claude Stick was not found. Is it plugged into a computer that is on? It needs up to a minute to start.");
        return found.Split('\n').Last().Trim();
    }

    public Process Connect(string address, string command) {
        List<string> a = new List<string>(ssh);
        a[a.Count - 1] = "root@" + address;
        a.Insert(0, "-T"); a.Add(command);
        return Start("ssh.exe", string.Join(" ", a.Select(Quote)));
    }
}

public class Copier : IDisposable {
    const int Block = 256 * 1024;
    readonly Stick stick; readonly Action<string, double> progress;
    Process ssh; Stream to, from;
    long total, done, skippedSame; int files; readonly List<string> problems = new List<string>();
    readonly Stopwatch time = Stopwatch.StartNew(); long lastTell;

    // The connection broke; everything received so far is kept, so trying again continues
    class Lost : Exception { public Lost(string m) : base(m) { } }

    public Copier(Stick stick, Action<string, double> progress) { this.stick = stick; this.progress = progress ?? ((a, b) => { }); }

    void Open() {
        Close();
        ssh = stick.Connect(stick.Find(), "stick-copy");
        to = ssh.StandardInput.BaseStream; from = ssh.StandardOutput.BaseStream;
        ssh.ErrorDataReceived += (s, e) => { }; ssh.BeginErrorReadLine();
        Msg hello = Reply();
        if (hello.Str("error") != null) throw new Exception(hello.Str("error"));
    }

    void Close() {
        if (ssh == null) return;
        try { ssh.Kill(); } catch (Exception) { }
        ssh.Dispose(); ssh = null;
    }
    public void Dispose() { Close(); }

    Msg Reply() {
        MemoryStream b = new MemoryStream(); int c;
        while ((c = Get1()) != '\n') { if (c < 0) throw new Lost("the connection to the stick was lost"); b.WriteByte((byte)c); }
        return Json.Read(Stick.Utf8.GetString(b.ToArray()));
    }
    int Get1() { try { return from.ReadByte(); } catch (IOException) { return -1; } }

    void Write(byte[] b, int n) {
        try { to.Write(b, 0, n); to.Flush(); } catch (IOException) { throw new Lost("the connection to the stick was lost"); }
    }

    Msg Ask(params object[] kv) {
        byte[] b = Stick.Utf8.GetBytes(Json.Write(Json.Obj(kv)) + "\n");
        Write(b, b.Length);
        Msg r = Reply();
        if (r.Str("error") != null) throw new Exception(r.Str("error"));
        return r;
    }

    string Retry(Func<string> work) {
        for (int again = 0; ; ) {
            long before = done;
            try { if (ssh == null) Open(); return work(); }
            catch (Lost) {
                Close();
                again = done > before ? 0 : again + 1;
                if (again > 4) throw new Exception("the connection kept dropping. Run the same copy again and it continues where it stopped.");
                progress("Connection lost, continuing...", -1);
                Thread.Sleep(2000 * again + 1000);
            }
        }
    }

    void Tell(string name, long position, long size) {
        if (time.ElapsedMilliseconds - lastTell < 1000) return;
        lastTell = time.ElapsedMilliseconds;
        progress(name + "  " + Size(position) + " of " + Size(size), size == 0 ? 1 : (double)position / size);
    }

    public static string Size(double n) {
        string[] unit = { "bytes", "KB", "MB", "GB", "TB" }; int i = 0;
        while (n >= 1000 && i < 4) { n /= 1000; i++; }
        return n.ToString(i == 0 ? "0" : "0.#", System.Globalization.CultureInfo.InvariantCulture) + " " + unit[i];
    }

    string Summary(string where) {
        double s = Math.Max(0.1, time.Elapsed.TotalSeconds);
        StringBuilder b = new StringBuilder();
        b.AppendFormat("Copied {0} {1} ({2}) to {3} in {4}, checked with SHA-256.", files, files == 1 ? "file" : "files", Size(total), where,
            s < 90 ? (int)Math.Ceiling(s) + " s" : (int)Math.Round(s / 60) + " min");
        if (skippedSame > 0) b.AppendFormat(" {0} already there and unchanged.", skippedSame);
        if (problems.Count > 0) b.Append("\nNot copied:\n  " + string.Join("\n  ", problems.Take(30)) + (problems.Count > 30 ? "\n  and " + (problems.Count - 30) + " more" : ""));
        return b.ToString();
    }

    static readonly DateTime Epoch = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc);
    static long Unix(DateTime t) { return (long)(t - Epoch).TotalSeconds; }
    static string Key(string name, long size, long mtime) {
        using (SHA256 sha = SHA256.Create())
            return BitConverter.ToString(sha.ComputeHash(Stick.Utf8.GetBytes(name + "|" + size + "|" + mtime)), 0, 8).Replace("-", "").ToLowerInvariant();
    }
    // Where a copy goes. The same copy must always go to the same place, or repeating it could not continue it:
    // a folder goes inside TO, unless TO already ends with its name. A file goes inside TO if that is a folder.
    static bool Inside(bool folder, string name, string to, bool toIsFolder) {
        return folder ? !string.Equals(Name(to), name, StringComparison.OrdinalIgnoreCase) : toIsFolder || Slash(to);
    }
    static string Name(string path) { return path.TrimEnd('/', '\\').Split('/', '\\').Last(); }
    static bool Slash(string p) { return p.EndsWith("/") || p.EndsWith("\\"); }

    // Hashes the part that is already there, so the checksum always covers the whole file
    static void Skip(SHA256 sha, Stream f, long length, byte[] b) {
        while (length > 0) {
            int n = f.Read(b, 0, (int)Math.Min(b.Length, length));
            if (n == 0) throw new Exception("the file got shorter while it was being copied");
            sha.TransformBlock(b, 0, n, null, 0); length -= n;
        }
    }

    // ---- laptop to computer

    public string ToComputer(string local, string remote) {
        local = Path.GetFullPath(local);
        bool folder = Directory.Exists(local);
        if (!folder && !File.Exists(local)) throw new Exception("not found on this laptop: " + local);
        string target = null; bool started = false;
        return Retry(() => {
            if (target == null) {
                Msg there = Ask("op", "stat", "path", remote);
                target = there.Str("path");
                if (Inside(folder, Name(local), remote, there.Str("kind") == "dir")) target = target.TrimEnd('/', '\\') + "/" + Name(local);
            }
            if (!folder) { Put(new FileInfo(local), target); return Summary(target); }
            Dictionary<string, Msg> have = new Dictionary<string, Msg>();
            if (Ask("op", "stat", "path", target).Str("kind") == "dir")
                foreach (Msg f in ((IEnumerable)Ask("op", "list", "path", target).Get("files")).Cast<Msg>()) have[f.Str("p")] = f;
            Ask("op", "mkdir", "path", target);
            if (!started) problems.Clear();
            started = true;
            Tree(new DirectoryInfo(local), "", target, have);
            return Summary(target);
        });
    }

    readonly HashSet<string> finished = new HashSet<string>();

    void Tree(DirectoryInfo dir, string rel, string target, Dictionary<string, Msg> have) {
        FileSystemInfo[] items;
        try { items = dir.GetFileSystemInfos(); } catch (UnauthorizedAccessException e) { Problem(rel, e.Message); return; }
        foreach (FileSystemInfo i in items) {
            string p = rel == "" ? i.Name : rel + "/" + i.Name;
            if (finished.Contains(p)) continue;
            DirectoryInfo d = i as DirectoryInfo;
            if (d != null) {
                if ((i.Attributes & FileAttributes.ReparsePoint) != 0) { Problem(p, "is a link"); continue; }
                Ask("op", "mkdir", "path", target + "/" + p);
                Tree(d, p, target, have);
                continue;
            }
            FileInfo f = (FileInfo)i; Msg old;
            try {
                if (have.TryGetValue(p, out old) && old.Num("s") == f.Length && Math.Abs(old.Num("t") - Unix(f.LastWriteTimeUtc)) < 2) skippedSame++;
                else Put(f, target + "/" + p);
            } catch (Lost) { throw; } catch (Exception e) { Problem(p, e.Message); }
            finished.Add(p);
        }
    }

    void Problem(string p, string why) { string line = p + ": " + why; if (!problems.Contains(line)) problems.Add(line); }

    void Put(FileInfo f, string target) {
        using (FileStream s = new FileStream(f.FullName, FileMode.Open, FileAccess.Read, FileShare.Read))
        using (SHA256 sha = SHA256.Create()) {
            long size = s.Length, mtime = Unix(f.LastWriteTimeUtc);
            byte[] b = new byte[Block];
            long at = Ask("op", "put", "path", target, "size", size, "mtime", mtime, "key", Key(f.FullName, size, mtime)).Num("have");
            Skip(sha, s, at, b);
            while (at < size) {
                int n = s.Read(b, 0, (int)Math.Min(b.Length, size - at));
                if (n == 0) { Close(); throw new Exception("the file got shorter while it was being copied"); }
                Write(b, n); sha.TransformBlock(b, 0, n, null, 0);
                at += n; done += n; Tell(f.Name, at, size);
            }
            sha.TransformFinalBlock(b, 0, 0);
            Write(sha.Hash, 32);
            Msg r = Reply();
            if (r.Str("error") != null) throw new Exception(r.Str("error"));
            files++; total += size;
        }
    }

    // ---- computer to laptop

    public string FromComputer(string remote, string local) {
        string given = local;
        local = Path.GetFullPath(local);
        return Retry(() => {
            Msg there = Ask("op", "stat", "path", remote);
            if (there.Str("kind") == "none") throw new Exception("not found on the computer: " + there.Str("path"));
            string name = Safe(Name(there.Str("path")));
            string target = Inside(there.Str("kind") == "dir", name, given, Directory.Exists(local)) ? Path.Combine(local, name) : local;
            if (there.Str("kind") == "file") { Get(there.Str("path"), there.Num("size"), there.Num("mtime"), target); return Summary(target); }
            Msg list = Ask("op", "list", "path", remote);
            problems.Clear();
            if (list.Num("skipped") > 0) Problem(list.Num("skipped") + " links or unreadable items", "left out");
            Directory.CreateDirectory(target);
            foreach (object d in (IEnumerable)list.Get("dirs")) {
                string p = Under(target, (string)d);
                if (p == null) Problem((string)d, "this name is not allowed on Windows"); else Directory.CreateDirectory(p);
            }
            foreach (Msg f in ((IEnumerable)list.Get("files")).Cast<Msg>()) {
                string p = Under(target, f.Str("p"));
                if (p == null) { Problem(f.Str("p"), "this name is not allowed on Windows"); continue; }
                FileInfo old = new FileInfo(p);
                if (finished.Contains(p)) continue;
                try {
                    if (old.Exists && old.Length == f.Num("s") && Math.Abs(Unix(old.LastWriteTimeUtc) - f.Num("t")) < 2) skippedSame++;
                    else Get(list.Str("path").TrimEnd('/', '\\') + "/" + f.Str("p"), f.Num("s"), f.Num("t"), p);
                } catch (Lost) { throw; } catch (Exception e) { Problem(f.Str("p"), e.Message); }
                finished.Add(p);
            }
            return Summary(target);
        });
    }

    static readonly Regex Reserved = new Regex(@"^(con|prn|aux|nul|com\d|lpt\d)(\..*)?$", RegexOptions.IgnoreCase);

    static bool Good(string name) {
        return name != "" && name != "." && name != ".." && name.IndexOfAny(Path.GetInvalidFileNameChars()) < 0 && !Reserved.IsMatch(name)
            && !name.EndsWith(".") && !name.EndsWith(" ");
    }
    static string Safe(string name) { if (!Good(name)) throw new Exception("this name is not allowed on Windows: " + name); return name; }

    // Names come from the other computer, so they must never lead outside the chosen folder
    static string Under(string root, string rel) {
        string[] parts = rel.Split('/');
        return parts.All(Good) ? Path.Combine(root, Path.Combine(parts)) : null;
    }

    void Get(string remote, long size, long mtime, string target) {
        if (Directory.Exists(target)) throw new Exception("there is already a folder with that name: " + target);
        string folder = Path.GetDirectoryName(target);
        Directory.CreateDirectory(folder);
        string part = Path.Combine(folder, "." + Path.GetFileName(target) + "." + Key(remote, size, mtime) + ".part");
        bool good;
        using (FileStream f = new FileStream(part, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read))
        using (SHA256 sha = SHA256.Create()) {
            if (f.Length > size) f.SetLength(0);
            byte[] b = new byte[Block];
            long at = f.Length;
            Skip(sha, f, at, b);
            long now = Ask("op", "get", "path", remote, "offset", at).Num("size");
            if (now != size) { Close(); throw new Exception("the file changed while it was being copied"); }
            while (at < size) {
                int n = Receive(b, (int)Math.Min(b.Length, size - at));
                f.Write(b, 0, n); sha.TransformBlock(b, 0, n, null, 0);
                at += n; done += n; Tell(Path.GetFileName(target), at, size);
            }
            byte[] sent = new byte[32], one = new byte[32];
            for (int got = 0; got < 32; ) { int n = Receive(one, 32 - got); Array.Copy(one, 0, sent, got, n); got += n; }
            sha.TransformFinalBlock(b, 0, 0);
            good = sha.Hash.SequenceEqual(sent);
        }
        if (!good) { File.Delete(part); throw new Exception("the file arrived damaged, try again"); }
        File.SetLastWriteTimeUtc(part, Epoch.AddSeconds(mtime));
        if (File.Exists(target)) File.Replace(part, target, null); else File.Move(part, target);
        files++; total += size;
    }

    int Receive(byte[] b, int want) {
        int n;
        try { n = from.Read(b, 0, want); } catch (IOException) { n = 0; }
        if (n == 0) throw new Lost("the connection to the stick was lost");
        return n;
    }
}

public static class Capture {
    public static string Ffmpeg() {
        foreach (string dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';'))
            try { string p = Path.Combine(dir.Trim('"'), "ffmpeg.exe"); if (File.Exists(p)) return p; } catch (ArgumentException) { }
        throw new Exception("ffmpeg is needed for capture card pictures. Install it with: winget install Gyan.FFmpeg");
    }

    public static string[] Devices() {
        string errors; int code;
        Stick.Output(Ffmpeg(), "-hide_banner -list_devices true -f dshow -i dummy", 20, out errors, out code);
        return Regex.Matches(errors, "\"([^\"@][^\"]*)\" \\((?:video|none)\\)").Cast<Match>().Select(m => m.Groups[1].Value).Distinct().ToArray();
    }

    // Never opens a webcam by itself: only something that is clearly a capture card, or what the user chose
    static string Choose(string chosen) {
        string[] all = Devices();
        if (!string.IsNullOrEmpty(chosen)) {
            if (all.Contains(chosen)) return chosen;
            throw new Exception("The capture card '" + chosen + "' is not plugged into this laptop.");
        }
        string[] cards = all.Where(n => Regex.IsMatch(n, "capture|hdmi|usb3?\\.?0? video|cam ?link|ms2109|ms2130", RegexOptions.IgnoreCase)
            && !Regex.IsMatch(n, "webcam|camera|virtual|\\bir\\b", RegexOptions.IgnoreCase)).ToArray();
        if (cards.Length == 1) return cards[0];
        throw new Exception((cards.Length == 0 ? "No HDMI capture card was recognised on this laptop." : "There are several capture cards.") +
            " The user can choose one with: stick capture \"NAME\". Found: " + (all.Length == 0 ? "nothing" : string.Join(", ", all)));
    }

    public static byte[] Picture(string chosen, int maxWidth) {
        // Cards often start with a few black pictures, so skip those
        string args = "-hide_banner -loglevel error -f dshow -rtbufsize 256M -i " + Stick.Quote("video=" + Choose(chosen)) +
            " -vf \"select=gte(n\\,12),scale='min(" + maxWidth + ",iw)':-2\" -frames:v 1 -f image2pipe -c:v mjpeg -q:v 4 -";
        ProcessStartInfo i = new ProcessStartInfo(Ffmpeg(), args);
        i.UseShellExecute = false; i.CreateNoWindow = true; i.RedirectStandardOutput = i.RedirectStandardError = i.RedirectStandardInput = true;
        using (Process p = Process.Start(i)) {
            StringBuilder errors = new StringBuilder();
            p.ErrorDataReceived += (s, e) => { if (e.Data != null) errors.AppendLine(e.Data); };
            p.BeginErrorReadLine();
            using (Timer stop = new Timer(x => { try { p.Kill(); } catch (Exception) { } }, null, 20000, Timeout.Infinite))
            using (MemoryStream ms = new MemoryStream()) {
                p.StandardOutput.BaseStream.CopyTo(ms);
                p.WaitForExit();
                if (ms.Length < 100) throw new Exception("The capture card gave no picture. Is the HDMI cable in, and is no other program (such as a browser) using the card? " + errors.ToString().Trim());
                return ms.ToArray();
            }
        }
    }
}

public class Bridge {
    readonly Stick stick; readonly string cacheFile; readonly Func<string> captureCard;
    readonly TextWriter output; readonly object outLock = new object(), connectLock = new object();
    readonly Dictionary<string, Waiting> waiting = new Dictionary<string, Waiting>();
    Process ssh; TextWriter toStick; int counter; Msg cache; volatile bool ready;

    class Waiting { public readonly ManualResetEvent Ready = new ManualResetEvent(false); public Msg Reply; public Process By; }

    public Bridge(Stick stick, Func<string> captureCard) {
        this.stick = stick; this.captureCard = captureCard;
        cacheFile = Path.Combine(stick.Folder, "tools.json");
        output = new StreamWriter(Console.OpenStandardOutput(), Stick.Utf8) { AutoFlush = true, NewLine = "\n" };
        try { cache = Json.Read(File.ReadAllText(cacheFile)); } catch (Exception) { cache = null; }
    }

    static Msg Tool(string name, string description, string[] required, params object[] properties) {
        return Json.Obj("name", name, "description", description, "inputSchema", Json.Obj("type", "object", "properties", Json.Obj(properties), "required", required));
    }
    static Msg Text(string d) { return Json.Obj("type", "string", "description", d); }

    static readonly Msg[] Own = {
        Tool("copy_to_computer", "Copy a file or a whole folder from this laptop to the target computer. Any type and size; checked afterwards, and an "
            + "interrupted copy continues when repeated. Files that are already there unchanged are left alone.",
            new[] { "from", "to" }, "from", Text("Full path on this laptop"), "to", Text("Path on the target computer. A folder is put inside this path, unless the path ends with the folder's own name")),
        Tool("copy_from_computer", "Copy a file or a whole folder from the target computer to this laptop. Same rules as copy_to_computer.",
            new[] { "from", "to" }, "from", Text("Path on the target computer"), "to", Text("Full path on this laptop. A folder is put inside this path, unless the path ends with the folder's own name")),
        Tool("capture_card_picture", "Picture of the target's screen from an HDMI capture card plugged into this laptop. The way to see the BIOS, the login "
            + "screen or a computer without the helper. The mouse tool then uses this picture's pixels.", new string[0],
            "max_width", Json.Obj("type", "integer", "description", "Default 1400"))
    };

    void Send(Msg m) { lock (outLock) output.WriteLine(Json.Write(m)); }

    public void Run() {
        TextReader input = new StreamReader(Console.OpenStandardInput(), Stick.Utf8);
        // Meet the stick early if it is there, so the first tool call is quick
        Background(delegate { try { Connect(); } catch (Exception) { } });
        string line;
        while ((line = input.ReadLine()) != null) {
            Msg m;
            try { m = Json.Read(line); } catch (Exception) { continue; }
            if (m == null || m.Get("id") == null || m.Get("method") == null) continue;
            Background(delegate { Answer(m); });
        }
        Drop();
    }

    static void Background(ThreadStart work) { Thread t = new Thread(work); t.IsBackground = true; t.Start(); }

    void Answer(Msg m) {
        Msg reply = Json.Obj("jsonrpc", "2.0", "id", m.Get("id")), p = m.Get("params") as Msg ?? new Msg();
        switch (m.Str("method")) {
            case "initialize":
                ready = true;
                reply["result"] = Json.Obj("protocolVersion", p.Str("protocolVersion") ?? "2025-06-18", "capabilities", Json.Obj("tools", Json.Obj("listChanged", true)),
                    "serverInfo", Json.Obj("name", "claude-stick", "version", "0.2.0"), "instructions", (cache.Str("instructions") ?? "These tools act on the computer the "
                    + "Claude Stick is plugged into, the target, not on this laptop.") + " The user can watch the target's screen with 'stick view' on this laptop.");
                break;
            case "ping": reply["result"] = new Msg(); break;
            case "tools/list":
                if (cache == null) try { Connect(); } catch (Exception) { }
                reply["result"] = Json.Obj("tools", (cache == null ? new object[0] : ((IEnumerable)cache.Get("tools")).Cast<object>()).Concat(Own).ToArray());
                break;
            case "tools/call": reply["result"] = Call(p); break;
            default: reply["error"] = Json.Obj("code", -32601, "message", "unknown method: " + m.Str("method")); break;
        }
        Send(reply);
    }

    static Msg Result(bool error, params Msg[] content) { return error ? Json.Obj("content", content, "isError", true) : Json.Obj("content", content); }
    static Msg TextPart(string s) { return Json.Obj("type", "text", "text", s); }

    Msg Call(Msg p) {
        try {
            Msg a = p.Get("arguments") as Msg ?? new Msg();
            switch (p.Str("name")) {
                case "copy_to_computer": case "copy_from_computer":
                    object token = (p.Get("_meta") as Msg).Get("progressToken");
                    using (Copier c = new Copier(stick, (text, part) => {
                        if (token != null && part >= 0) Send(Json.Obj("jsonrpc", "2.0", "method", "notifications/progress",
                            "params", Json.Obj("progressToken", token, "progress", part, "total", 1, "message", text)));
                    }))
                        return Result(false, TextPart(p.Str("name") == "copy_to_computer" ? c.ToComputer(a.Str("from"), a.Str("to")) : c.FromComputer(a.Str("from"), a.Str("to"))));
                case "capture_card_picture":
                    byte[] jpeg = Capture.Picture(captureCard(), a.Get("max_width") == null ? 1400 : (int)a.Num("max_width"));
                    Size size;
                    using (Image i = Image.FromStream(new MemoryStream(jpeg))) size = i.Size;
                    try { Request("stick/picture", Json.Obj("width", size.Width, "height", size.Height)); } catch (Exception) { }
                    return Result(false, Json.Obj("type", "image", "data", Convert.ToBase64String(jpeg), "mimeType", "image/jpeg"), TextPart(size.Width + " x " + size.Height));
            }
            Msg reply = Request("tools/call", p);
            return reply.Get("result") as Msg ?? Result(true, TextPart((reply.Get("error") as Msg).Str("message") ?? "the stick refused"));
        } catch (Exception e) { return Result(true, TextPart(e.Message)); }
    }

    // ---- the connection to the stick

    Msg Request(string method, object args) { Connect(); return Ask(method, args, Timeout.Infinite); }

    Msg Ask(string method, object args, int wait) {
        Waiting w = new Waiting(); string id = Interlocked.Increment(ref counter).ToString();
        lock (waiting) { w.By = ssh; waiting[id] = w; }
        try {
            lock (waiting) toStick.WriteLine(Json.Write(Json.Obj("jsonrpc", "2.0", "id", id, "method", method, "params", args)));
            if (!w.Ready.WaitOne(wait)) throw new Exception("the stick did not answer in time");
            if (w.Reply == null) throw new Exception("The connection to the stick was lost before it answered. Check with status before repeating the action.");
            return w.Reply;
        } catch (IOException) { throw new Exception("The connection to the stick was lost. Try again."); }
        finally { lock (waiting) waiting.Remove(id); }
    }

    void Drop() { try { if (ssh != null) ssh.Kill(); } catch (Exception) { } }

    public void Connect() {
        lock (connectLock) {
            if (ssh != null && !ssh.HasExited) return;
            string address = stick.Find();
            Process p = stick.Connect(address, "stick-mcp");
            string trouble = "";
            p.ErrorDataReceived += (s, e) => { if (!string.IsNullOrWhiteSpace(e.Data)) trouble = e.Data; };
            p.BeginErrorReadLine();
            lock (waiting) { ssh = p; toStick = new StreamWriter(p.StandardInput.BaseStream, Stick.Utf8) { AutoFlush = true, NewLine = "\n" }; }
            Background(delegate { Listen(p); });
            Msg hello, tools;
            try {
                hello = Ask("initialize", Json.Obj("protocolVersion", "2025-06-18"), 60000).Get("result") as Msg;
                tools = Ask("tools/list", new Msg(), 60000).Get("result") as Msg;
            } catch (Exception) { Drop(); throw new Exception("The stick was found but did not let us in" + (trouble == "" ? "." : ": " + trouble)); }
            string fresh = Json.Write(Json.Obj("tools", tools.Get("tools"), "instructions", hello.Str("instructions")));
            if (cache == null || Json.Write(cache) != fresh) {
                cache = Json.Read(fresh);
                File.WriteAllText(cacheFile, fresh);
                if (ready) Send(Json.Obj("jsonrpc", "2.0", "method", "notifications/tools/list_changed"));
            }
        }
    }

    void Listen(Process p) {
        try {
            string line;
            while ((line = p.StandardOutput.ReadLine()) != null) {
                Msg m = Json.Read(line); Waiting w;
                lock (waiting) if (!waiting.TryGetValue(m.Str("id") ?? "", out w)) continue;
                w.Reply = m; w.Ready.Set();
            }
        } catch (Exception) { }
        try { p.Kill(); } catch (Exception) { }
        lock (waiting) foreach (Waiting w in waiting.Values) if (w.By == p) w.Ready.Set();
    }
}
