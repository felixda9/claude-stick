# Flash the SD card inside a Pi that is waiting in USB boot mode (BCM2708 Boot).
# Must run as administrator. Only ever writes to a USB disk that identifies itself as a
# Raspberry Pi in USB boot mode.
param(
    [Parameter(Mandatory)][string]$Image,
    [Parameter(Mandatory)][string]$ImageSha256,
    [Parameter(Mandatory)][string]$Installer,
    [Parameter(Mandatory)][string]$InstallerSha256,
    [Parameter(Mandatory)][string]$Log
)
$ErrorActionPreference = 'Stop'
function Say($m) {
    $line = "$(Get-Date -Format HH:mm:ss) $m"
    Write-Host $line
    # Logging must never interrupt a write, even if someone has the log open
    for ($try = 0; $try -lt 5; $try++) {
        try {
            $f = [IO.File]::Open($Log, 'Append', 'Write', 'ReadWrite')
            $b = [Text.Encoding]::UTF8.GetBytes("$line`r`n"); $f.Write($b, 0, $b.Length); $f.Close()
            return
        } catch { Start-Sleep -Milliseconds 100 }
    }
}

Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;
public static class RawDisk {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string n, uint a, uint s, IntPtr sec, uint d, uint f, IntPtr t);
    const int Chunk = 1 << 20;
    static FileStream Open(int disk, bool write) {
        SafeFileHandle h = CreateFile(@"\\.\PhysicalDrive" + disk, write ? 0xC0000000u : 0x80000000u, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h.IsInvalid) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        return new FileStream(h, write ? FileAccess.ReadWrite : FileAccess.Read, Chunk);
    }
    static int Fill(Stream s, byte[] b, int want) {
        int n = 0;
        while (n < want) { int k = s.Read(b, n, want - n); if (k == 0) break; n += k; }
        return n;
    }
    // The first chunk holds the partition table. It goes last so Windows does not
    // mount half-written partitions and block the rest of the write.
    public static void Write(string image, int disk, Action<int> progress) {
        byte[] first = new byte[Chunk], buf = new byte[Chunk];
        using (FileStream src = File.OpenRead(image))
        using (FileStream dst = Open(disk, true)) {
            if (src.Length % 512 != 0) throw new IOException("image size is not a multiple of 512");
            if (Fill(src, first, Chunk) != Chunk) throw new IOException("image too small");
            dst.Seek(Chunk, SeekOrigin.Begin);
            long done = Chunk; int last = -1, n;
            while ((n = Fill(src, buf, Chunk)) > 0) {
                dst.Write(buf, 0, n); done += n;
                int pct = (int)(done * 100 / src.Length);
                if (pct / 10 != last) { last = pct / 10; progress(pct); }
            }
            dst.Flush();
            dst.Seek(0, SeekOrigin.Begin);
            dst.Write(first, 0, Chunk);
            dst.Flush();
        }
    }
    public static string Hash(int disk, long length) {
        byte[] buf = new byte[Chunk];
        using (SHA256 sha = SHA256.Create())
        using (FileStream src = Open(disk, false)) {
            long left = length;
            while (left > 0) {
                int want = (int)Math.Min(Chunk, left);
                if (Fill(src, buf, want) != want) throw new IOException("short read");
                sha.TransformBlock(buf, 0, want, null, 0); left -= want;
            }
            sha.TransformFinalBlock(buf, 0, 0);
            return BitConverter.ToString(sha.Hash).Replace("-", "");
        }
    }
}
'@

# rpiboot's current bootcode.bin times out while sending start.elf to a Pi Zero W
# (github.com/raspberrypi/usbboot/issues/357), so use the official files from before that change.
function Get-BootFiles($folder) {
    $files = @{ 'bootcode.bin' = 'a9190339a4b5e1e4c1cc40ab9ff319669b9823e789c7e35347be8cfe04cf9d45'
                'start.elf' = 'c2646df7072d48c415ffd848bcdf417fe7eaac86ef7bc65add1354cfe8df159e' }
    New-Item -ItemType Directory -Force $folder | Out-Null
    foreach ($name in $files.Keys) {
        $path = Join-Path $folder $name
        if (-not (Test-Path $path)) {
            Invoke-WebRequest -UseBasicParsing "https://raw.githubusercontent.com/raspberrypi/usbboot/20221215-105525/msd/$name" -OutFile $path
        }
        if ((Get-FileHash $path -Algorithm SHA256).Hash -ne $files[$name]) { Remove-Item $path; throw "$name checksum mismatch" }
    }
}

function Install-Driver($tool, $id, $folder, $extra = '') {
    $options = "-n `"Raspberry Pi USB boot`" -v 0x0a5c -p 0x$id -t 0 -l 0 -o 60000 -d `"$folder`" $extra"
    $p = Start-Process $tool -ArgumentList $options -NoNewWindow -Wait -PassThru -RedirectStandardOutput "$folder.log" -RedirectStandardError "$folder.err"
    Get-Content "$folder.log", "$folder.err" | Select-Object -Last 4 | ForEach-Object { Say "  $_" }
    Say "  driver tool returned $($p.ExitCode)"
}

try {
    Say 'Checking files'
    if ((Get-FileHash $Image -Algorithm SHA256).Hash -ne $ImageSha256) { throw 'image checksum mismatch' }
    if ((Get-FileHash $Installer -Algorithm SHA256).Hash -ne $InstallerSha256) { throw 'installer checksum mismatch' }
    $size = (Get-Item $Image).Length

    $dir = "${env:ProgramFiles(x86)}\Raspberry Pi"
    if (-not (Test-Path "$dir\rpiboot.exe")) {
        Say 'Installing the Raspberry Pi USB boot driver'
        Start-Process $Installer -ArgumentList '/S' -Wait
    }
    if (-not (Test-Path "$dir\rpiboot.exe")) { throw "rpiboot was not installed in $dir" }

    # The installer's own driver step can fail without saying so. The Pi needs two drivers:
    # it changes its USB identity from 2763 to 2764 halfway through starting.
    $ready = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' -and $_.FriendlyName -match 'RPi|Raspberry' }).Count -gt 0
    foreach ($id in '2763', '2764') {
        if (-not (Select-String -Path "$env:windir\INF\oem*.inf" -Pattern "VID_0a5c&PID_$id" -SimpleMatch -Quiet)) {
            Say "Installing the driver for $id"
            Install-Driver "$dir\redist\wdi-simple.exe" $id "$dir\driver$id"
        }
    }
    for ($i = 0; $i -lt 20 -and -not $ready; $i++) {
        $pi = Get-PnpDevice -PresentOnly | Where-Object InstanceId -match 'VID_0A5C&PID_276[34]' | Select-Object -First 1
        if ($pi.Service -eq 'WinUSB') { break }
        Start-Sleep 1
    }
    if (-not $ready -and -not $pi) { throw 'no Pi in USB boot mode; unplug it and plug it back in' }
    if (-not $ready -and $pi.Service -ne 'WinUSB') { throw 'the Pi has no working driver' }

    function Find-PiDisk {
        $d = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' -and $_.FriendlyName -match 'RPi|Raspberry' -and $_.Size -gt 0 })
        if ($d.Count -gt 1) { throw 'more than one Raspberry Pi drive is connected; unplug the others' }
        $d | Select-Object -First 1
    }
    $disk = Find-PiDisk
    if (-not $disk) {
        Say 'Starting the Pi as a USB drive'
        Get-BootFiles "$dir\msd-2022"
        $boot = Start-Process "$dir\rpiboot.exe" -ArgumentList '-v', '-d', 'msd-2022' -WorkingDirectory $dir -PassThru -NoNewWindow `
            -RedirectStandardOutput "$dir\rpiboot.log" -RedirectStandardError "$dir\rpiboot.err"
        for ($i = 0; $i -lt 60 -and -not $disk; $i++) { Start-Sleep 1; $disk = Find-PiDisk }
        if (-not $boot.HasExited) { $boot.Kill() }
    }
    if (-not $disk) {
        Get-Content "$dir\rpiboot.log", "$dir\rpiboot.err" -Tail 15 | ForEach-Object { Say "  $_" }
        throw 'the SD card did not appear as a drive'
    }
    Say ("Found disk {0}: '{1}', {2:N1} GB" -f $disk.Number, $disk.FriendlyName, ($disk.Size / 1GB))
    if ($disk.FriendlyName -notmatch 'RPi|Raspberry') { throw 'new disk is not a Raspberry Pi; nothing was written' }
    if ($disk.IsBoot -or $disk.IsSystem -or $disk.Number -eq 0) { throw 'refusing to write to a system disk' }
    if ($disk.Size -lt $size) { throw 'SD card is too small' }

    if ($disk.PartitionStyle -ne 'RAW') {
        Say 'Erasing the card'
        Clear-Disk -Number $disk.Number -RemoveData -RemoveOEM -Confirm:$false
    }
    Say 'Writing'
    [RawDisk]::Write($Image, $disk.Number, [Action[int]] { param($p) Say "  $p%" })
    Say 'Verifying'
    if ([RawDisk]::Hash($disk.Number, $size) -ne $ImageSha256) { throw 'verification failed: the card does not match the image' }
    Say 'DONE'
} catch {
    Say "FAILED: $($_.Exception.Message)"
    exit 1
}
