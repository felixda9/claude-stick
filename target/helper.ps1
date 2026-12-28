# Claude Stick helper for Windows. Runs in a visible window as the logged-in user and
# carries out requests from the stick until the window is closed or the stick is unplugged.
# Protocol: one JSON object per line in each direction, binary data as base64.
param([string]$Com, [string]$Tcp)
$ErrorActionPreference = 'Stop'

Add-Type -ReferencedAssemblies System.Web.Extensions, System.Drawing, System.Windows.Forms -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Msg = System.Collections.Generic.Dictionary<string, object>;

public class StickHelper {
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    const int Chunk = 48 * 1024;
    static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);
    readonly Stream io;
    readonly object writeLock = new object();
    readonly ConcurrentDictionary<string, Process> running = new ConcurrentDictionary<string, Process>();
    string cwd = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    public StickHelper(Stream s) { io = s; SetProcessDPIAware(); }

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
            "screen", new int[] { s.X, s.Y, s.Width, s.Height });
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
        int timeout = (int)Num(m, "timeout_ms", 120000);
        string dir = Str(m, "cwd", cwd), cwdFile = Path.GetTempFileName();
        try {
            ProcessStartInfo si = new ProcessStartInfo("powershell.exe",
                "-NoLogo -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand " + Convert.ToBase64String(Encoding.Unicode.GetBytes(Runner)));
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
        Directory.CreateDirectory(Path.GetDirectoryName(path));
        byte[] b = Convert.FromBase64String(Str(m, "data", ""));
        using (FileStream f = new FileStream(path, Num(m, "append", 0) != 0 ? FileMode.Append : FileMode.Create, FileAccess.Write)) f.Write(b, 0, b.Length);
        Send(id, "done", true, "path", path, "written", b.Length);
    }

    void Screenshot(string id, Msg m) {
        Rectangle v = SystemInformation.VirtualScreen;
        double scale = Math.Min(1.0, (double)Num(m, "max_width", 1600) / v.Width);
        int w = Math.Max(1, (int)(v.Width * scale)), h = Math.Max(1, (int)(v.Height * scale));
        using (Bitmap full = new Bitmap(v.Width, v.Height, PixelFormat.Format24bppRgb))
        using (Bitmap small = new Bitmap(w, h, PixelFormat.Format24bppRgb))
        using (MemoryStream ms = new MemoryStream()) {
            using (Graphics g = Graphics.FromImage(full)) g.CopyFromScreen(v.X, v.Y, 0, 0, v.Size);
            using (Graphics g = Graphics.FromImage(small)) { g.InterpolationMode = InterpolationMode.HighQualityBicubic; g.DrawImage(full, 0, 0, w, h); }
            EncoderParameters q = new EncoderParameters(1);
            q.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, Num(m, "quality", 75));
            foreach (ImageCodecInfo c in ImageCodecInfo.GetImageEncoders()) if (c.MimeType == "image/jpeg") small.Save(ms, c, q);
            byte[] b = ms.ToArray();
            for (int i = 0; i < b.Length; i += Chunk) Send(id, "data", Convert.ToBase64String(b, i, Math.Min(Chunk, b.Length - i)));
            Send(id, "done", true, "width", w, "height", h, "screen", new int[] { v.X, v.Y, v.Width, v.Height });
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
(New-Object StickHelper $stream).Loop()
