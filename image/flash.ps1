# Flash the SD card inside a Pi that is waiting in USB boot mode (BCM2708 Boot).
# Must run as administrator. Only ever writes to a disk that appears after rpiboot
# starts, is on USB, and identifies itself as a Raspberry Pi.
param(
    [Parameter(Mandatory)][string]$Image,
    [Parameter(Mandatory)][string]$ImageSha256,
    [Parameter(Mandatory)][string]$Installer,
    [Parameter(Mandatory)][string]$InstallerSha256,
    [Parameter(Mandatory)][string]$Log
)
$ErrorActionPreference = 'Stop'
function Say($m) { $line = "$(Get-Date -Format HH:mm:ss) $m"; Write-Host $line; Add-Content -Path $Log -Value $line -Encoding UTF8 }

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

    $before = @(Get-Disk | ForEach-Object UniqueId)
    Say 'Starting the Pi as a USB drive'
    $boot = Start-Process "$dir\rpiboot.exe" -ArgumentList '-d', 'msd' -WorkingDirectory $dir -PassThru -WindowStyle Hidden
    $disk = $null
    for ($i = 0; $i -lt 90 -and -not $disk; $i++) {
        Start-Sleep 1
        $new = @(Get-Disk | Where-Object { $_.UniqueId -notin $before -and $_.BusType -eq 'USB' -and $_.Size -gt 0 })
        if ($new.Count -gt 1) { throw 'more than one new USB disk appeared; unplug the others' }
        if ($new.Count -eq 1) { $disk = $new[0] }
    }
    if (-not $boot.HasExited) { $boot.Kill() }
    if (-not $disk) { throw 'the SD card did not appear as a drive' }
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
