# Claude Stick, laptop side.
#   stick setup              pair a new stick, once, with it plugged into this laptop
#   stick view               watch and control the computer's screen in your browser
#   stick push FROM TO       copy a file or folder to the computer
#   stick pull FROM TO       copy a file or folder from the computer
#   stick doctor             check everything and say what to fix
#   stick ssh [COMMAND]      open a shell on the stick itself
#   stick tailscale          reach the stick from anywhere, and from your phone
#   stick capture [NAME]     choose the HDMI capture card in this laptop
#   stick rescue IMAGE       put the rescue drive on the stick
#   stick update             install this folder's version on the stick
#   stick find               show the stick's address
# (Claude Code uses mcp and locate.)
param([Parameter(Position = 0)][ValidateSet('help', 'setup', 'view', 'push', 'pull', 'doctor', 'ssh', 'tailscale', 'capture', 'rescue', 'update', 'find', 'mcp', 'locate')][string]$Action = 'help',
      [Parameter(ValueFromRemainingArguments)][string[]]$Rest)
$ErrorActionPreference = 'Stop'
$Key = "$HOME\.ssh\claude_stick"
$Dir = "$env:LOCALAPPDATA\ClaudeStick"
$ConfigFile = "$Dir\config.json"
$Usb = '10.55.0.1'
New-Item -ItemType Directory -Force $Dir | Out-Null
# In a UTF-8 console, Windows PowerShell starts everything it pipes to a program with a byte order mark
if ([Console]::InputEncoding.GetPreamble().Length) { [Console]::InputEncoding = New-Object Text.UTF8Encoding $false }

# stdout belongs to MCP, so progress goes to stderr
function Say($m) { [Console]::Error.WriteLine($m) }

function Read-Config {
    if (Test-Path $ConfigFile) { return Get-Content $ConfigFile -Raw | ConvertFrom-Json }
    [pscustomobject]@{ hotspot = $null; password = $null; last = $null }
}
function Save-Config($c) { [IO.File]::WriteAllText($ConfigFile, ($c | ConvertTo-Json)) }
function Set-Config($name, $value) { $c = Read-Config; $c | Add-Member -Force $name $value; Save-Config $c }

function Get-SshArgs($address, [int]$timeout = 5) {
    # One fixed host key for the stick, whatever address it has today
    @('-i', $Key, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', "ConnectTimeout=$timeout",
      '-o', 'HostKeyAlias=claude-stick', '-o', "UserKnownHostsFile=`"$Dir\known_hosts`"",
      '-o', 'StrictHostKeyChecking=yes', '-o', 'ServerAliveInterval=15', "root@$address")
}

# Try every address at once. The list goes from best to worst, and copying over Tailscale is several
# times slower than Wi-Fi, so after the first answer the better ones get half a second more.
function Test-Addresses([string[]]$addresses, [int]$timeoutMs = 2500) {
    $tries = foreach ($a in ($addresses | Where-Object { $_ } | Select-Object -Unique)) {
        $c = New-Object Net.Sockets.TcpClient
        [pscustomobject]@{ Address = $a; Client = $c; Task = $c.ConnectAsync($a, 22) }
    }
    $grace = $null
    try {
        $end = [DateTime]::UtcNow.AddMilliseconds($timeoutMs)
        while ([DateTime]::UtcNow -lt $end) {
            foreach ($t in $tries) {
                if ($t.Task.Status -eq 'RanToCompletion') {
                    if ($t -eq @($tries)[0] -or $grace -and [DateTime]::UtcNow -gt $grace) { return $t.Address }
                    if (-not $grace) { $grace = [DateTime]::UtcNow.AddMilliseconds(500); if ($grace -gt $end) { $end = $grace.AddMilliseconds(200) } }
                    break
                }
            }
            Start-Sleep -Milliseconds 50
        }
    } finally { foreach ($t in $tries) { $t.Client.Close() } }
}

function Wait-WinRt($operation, [Type]$type) {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $asTask = [WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
    $task = $asTask.MakeGenericMethod($type).Invoke($null, @($operation))
    if (-not $task.Wait(20000)) { throw 'Windows did not answer in time' }
    $task.Result
}

function Get-Tethering {
    [void][Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
    [void][Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime]
    $net = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
    if (-not $net) { throw 'this laptop has no internet connection to share' }
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($net)
}

# Host a private 2.4 GHz network that only the stick knows
function Start-Hotspot($config) {
    $t = Get-Tethering
    $ap = $t.GetCurrentAccessPointConfiguration()
    if ($t.TetheringOperationalState -eq 'On' -and $ap.Ssid -ne $config.hotspot) { throw "your hotspot '$($ap.Ssid)' is on; turn it off first" }
    if ($t.TetheringOperationalState -ne 'On') {
        # Session settings leave the user's own hotspot name and password alone
        $s = New-Object Windows.Networking.NetworkOperators.NetworkOperatorTetheringSessionAccessPointConfiguration
        $s.Ssid = $config.hotspot; $s.Passphrase = $config.password; $s.Band = 'TwoPointFourGigahertz'
        $r = Wait-WinRt ($t.StartTetheringAsync($s)) ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
        if ($r.Status -ne 'Success') { throw "could not start the hotspot: $($r.Status) $($r.AdditionalErrorMessage)" }
    }
    $t
}

function Get-WifiName {
    [void][Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
    foreach ($p in [Windows.Networking.Connectivity.NetworkInformation]::GetConnectionProfiles()) {
        if ($p.IsWlanConnectionProfile -and $p.GetNetworkConnectivityLevel() -ne 'None') { return $p.WlanConnectionProfileDetails.GetConnectedSsid() }
    }
}

function Find-Stick([switch]$NoHotspot) {
    $config = Read-Config
    $known = @($Usb, $config.last, 'claudestick.local', $config.tailscale)
    $found = Test-Addresses $known
    # On Wi-Fi the stick knows, it is probably still starting, so wait for it before using the hotspot
    if (-not $found -and -not $NoHotspot) {
        $here = Get-WifiName
        if (-not $here -or $here -eq $config.wifi) {
            Say 'Waiting for the stick to start...'
            $end = [DateTime]::UtcNow.AddSeconds(75)
            while (-not $found -and [DateTime]::UtcNow -lt $end) { $found = Test-Addresses $known }
        }
    }
    if (-not $found -and -not $NoHotspot -and $config.hotspot) {
        Say 'Stick not found on this network. Starting its private hotspot...'
        $t = Start-Hotspot $config
        for ($i = 0; $i -lt 30 -and -not $found; $i++) {
            $guests = @($t.GetTetheringClients() | ForEach-Object { $_.HostNames } | ForEach-Object { $_.CanonicalName })
            $found = Test-Addresses ($guests + 'claudestick.local') 1500
        }
    }
    if (-not $found) { throw 'Claude Stick not found. Is it plugged in? It needs about a minute to start.' }
    if ($found -notin $Usb, $config.last, $config.tailscale) {
        $config | Add-Member -Force last $found
        Save-Config $config
    }
    $found
}

# "SSID KEY" in hex. The password never leaves this computer, only the network key derived from it.
function Get-WifiKey([string]$ssid, [string]$password) {
    $raw = [Text.Encoding]::UTF8.GetBytes($ssid)
    if ($password -match '^[0-9a-fA-F]{64}$') { $psk = $password } else {
        # PBKDF2 by hand: the .NET class rejects network names shorter than 8 bytes
        $mac = New-Object Security.Cryptography.HMACSHA1 (, [Text.Encoding]::UTF8.GetBytes($password))
        $out = foreach ($block in 1, 2) {
            $u = $mac.ComputeHash($raw + [byte[]](0, 0, 0, $block))
            $sum = New-Object Collections.BitArray (, $u)
            for ($i = 1; $i -lt 4096; $i++) { $u = $mac.ComputeHash($u); $sum = $sum.Xor((New-Object Collections.BitArray (, $u))) }
            $b = New-Object byte[] 20; $sum.CopyTo($b, 0); $b
        }
        $psk = -join ($out[0..31] | ForEach-Object { $_.ToString('x2') })
    }
    (-join ($raw | ForEach-Object { $_.ToString('x2') })) + ' ' + $psk.ToLowerInvariant()
}

function Get-CurrentWifi {
    [void][Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
    $net = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
    if (-not $net -or -not $net.IsWlanConnectionProfile) { return }
    $tmp = Join-Path $Dir ([guid]::NewGuid())
    New-Item -ItemType Directory $tmp | Out-Null
    try {
        netsh wlan export profile name="$($net.ProfileName)" key=clear folder="$tmp" | Out-Null
        $file = Get-ChildItem -LiteralPath $tmp -Filter *.xml | Select-Object -First 1
        if (-not $file) { return }
        $x = [xml](Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8)
        $k = $x.WLANProfile.MSM.security.sharedKey
        if ($k -and $k.protected -eq 'false') {
            [pscustomobject]@{ Ssid = $net.WlanConnectionProfileDetails.GetConnectedSsid(); Password = $k.keyMaterial }
        }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
}

function Send-ToStick([string]$text, [string]$command, $address = $Usb) {
    $a = Get-SshArgs $address
    $text | & ssh.exe @a "tr -d '\r' | $command"
    if ($LASTEXITCODE) { throw "the stick refused: $command" }
}

# Give a new stick this laptop's key. It accepts only one, over the USB cable, and answers with its own identity.
function Join-Stick {
    if (-not (Test-Path $Key)) {
        New-Item -ItemType Directory -Force (Split-Path $Key) | Out-Null
        & ssh-keygen.exe -q -t ed25519 -N '""' -C claude-stick -f $Key
        if ($LASTEXITCODE) { throw 'could not make an SSH key' }
    }
    Say 'Looking for the stick on USB...'
    $state = $null
    for ($end = [DateTime]::UtcNow.AddSeconds(150); -not $state; ) {
        try { $state = Invoke-RestMethod "http://$Usb/pair" -TimeoutSec 4 -UseBasicParsing } catch {
            if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { break }  # software from before pairing
            if ([DateTime]::UtcNow -gt $end) { throw 'No stick on USB. Use the port marked USB (not PWR) and a data cable, and wait a minute.' }
            Start-Sleep 1
        }
    }
    if ($state -and -not $state.paired) {
        $body = @{ key = (Get-Content "$Key.pub" -Raw).Trim() } | ConvertTo-Json
        for ($try = 0; ; $try++) {
            try { $r = Invoke-RestMethod "http://$Usb/pair" -Method Post -Body $body -ContentType 'application/json' -Headers @{ 'X-Claude-Stick' = 'pair' } -TimeoutSec 60 -UseBasicParsing; break }
            catch { if ($try -ge 60) { throw 'The stick did not accept this laptop. Unplug it, plug it in again and repeat.' }; Say 'The stick is preparing itself...'; Start-Sleep 5 }
        }
        [IO.File]::WriteAllText("$Dir\known_hosts", "claude-stick $($r.host_key)`n")
        [IO.File]::WriteAllText("$Key.console-password.txt", $r.console_password)
        Say 'Paired: this laptop is now the only one the stick lets in'
    } else {
        # Already paired. Trust its identity now, while it is on the other end of a cable.
        $scan = & cmd.exe /c "ssh-keyscan.exe -t ed25519 $Usb 2>nul" | Where-Object { $_ -match 'ssh-ed25519' } | Select-Object -First 1
        if (-not $scan) { throw 'the stick did not send its SSH identity' }
        [IO.File]::WriteAllText("$Dir\known_hosts", ($scan -replace '^\S+', 'claude-stick') + "`n")
        $a = Get-SshArgs $Usb
        & ssh.exe @a true
        if ($LASTEXITCODE) { throw "This stick belongs to another laptop. To start over, put an empty file named 'pair' on the small partition of its SD card." }
        Say 'Paired: yes'
    }
}

function Install-Stick {
    Join-Stick
    $config = Read-Config
    if (-not $config.hotspot) {
        $rng = New-Object Security.Cryptography.RNGCryptoServiceProvider
        $b = New-Object byte[] 24; $rng.GetBytes($b)
        $abc = 'abcdefghijkmnpqrstuvwxyz23456789'
        $random = -join ($b | ForEach-Object { $abc[$_ % 32] })
        $config | Add-Member -Force hotspot "ClaudeStick-$($random.Substring(0, 4))"
        $config | Add-Member -Force password $random.Substring(4)
        Save-Config $config
    }
    $country = (Get-ItemProperty 'HKCU:\Control Panel\International\Geo' -ErrorAction SilentlyContinue).Name
    if ($country -notmatch '^[A-Z]{2}$') { $country = [Globalization.RegionInfo]::CurrentRegion.TwoLetterISORegionName }
    Send-ToStick '' "stick-wifi country $country"
    Send-ToStick (Get-WifiKey $config.hotspot $config.password) 'stick-wifi add laptop 5'
    Say 'Laptop hotspot: ready'

    $wifi = Get-CurrentWifi
    if ($wifi -and (Read-Host "Let the stick join '$($wifi.Ssid)' too? [Y/n]") -notmatch '^n') {
        Send-ToStick (Get-WifiKey $wifi.Ssid $wifi.Password) 'stick-wifi add home 10'
        Set-Config wifi $wifi.Ssid
        Say 'Wi-Fi: ready'
    }

    if (Get-Command claude -ErrorAction SilentlyContinue) {
        & cmd.exe /c 'claude mcp remove --scope user claude-stick >nul 2>&1'
        & claude mcp add --scope user claude-stick -- powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath mcp | Out-Null
        if ($LASTEXITCODE) { throw 'could not add the stick to Claude Code' }
        (New-Bridge).Connect()
        Say 'Claude Code: ready'
    } else { Say 'Claude Code was not found. Install it and run setup again.' }
    Say 'Done. Plug the stick into any computer and ask Claude to use it.'
}

function Install-Tailscale {
    $a = Get-SshArgs (Find-Stick)
    Say 'Open the link below to add the stick to your Tailscale network.'
    $ip = & ssh.exe @a stick-tailscale | Select-Object -Last 1
    if ($LASTEXITCODE -or $ip -notmatch '^100\.') { throw 'Tailscale did not start on the stick' }
    Set-Config tailscale $ip
    Say "Done. The stick is $ip on your Tailscale network. For your phone, run 'stick view' and press Phone."
}

function Import-Bridge {
    Add-Type -Path "$PSScriptRoot\bridge.cs" -ReferencedAssemblies System.Web.Extensions, System.Drawing, System.Core
}
function New-Link { New-Object Stick $PSCommandPath, ([string[]](Get-SshArgs 'ADDRESS')), $Dir }
function New-Bridge {
    Import-Bridge
    New-Object Bridge (New-Link), ([Func[string]] { (Read-Config).capture })
}

function Copy-Files([scriptblock]$job) {
    if (@($Rest).Count -ne 2) { throw "usage: stick $Action FROM TO" }
    Import-Bridge
    $copier = New-Object Copier (New-Link), ([Action[string, double]] {
        param($text, $part)
        if ($part -ge 0) { Write-Progress -Activity 'Copying' -Status $text -PercentComplete ([Math]::Min(100, 100 * $part)) } else { Say $text }
    })
    try { & $job $copier } catch { throw $_.Exception.GetBaseException().Message } finally { $copier.Dispose() }
}

function Show-Screen {
    $a = Get-SshArgs (Find-Stick)
    $secret = & ssh.exe @a stick-view
    if ($LASTEXITCODE) { throw 'the stick has no live screen page; run: stick update' }
    # Any free port, so a second window works too
    $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0
    $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
    $job = Start-Process ssh.exe -PassThru -NoNewWindow -ArgumentList (@('-N', '-L', "127.0.0.1:${port}:127.0.0.1:8090", '-o', 'ExitOnForwardFailure=yes') +
        ($a | ForEach-Object { if ($_ -match '[ "]') { '"' + $_.Replace('"', '\"') + '"' } else { $_ } }))
    try {
        for ($i = 0; $i -lt 60 -and -not $job.HasExited; $i++) {
            $c = New-Object Net.Sockets.TcpClient
            try { $c.Connect('127.0.0.1', $port); break } catch { Start-Sleep -Milliseconds 250 } finally { $c.Close() }
        }
        if ($Rest -contains '-NoBrowser') { "http://localhost:$port/?k=$secret" } else { Start-Process "http://localhost:$port/?k=$secret" }
        Say 'The screen is open in your browser. Keep this window open while you use it; Ctrl+C ends it.'
        $job.WaitForExit()
    } finally { if (-not $job.HasExited) { $job.Kill() } }
}

function Send-File($file, [string]$command, $address) {
    # cmd passes files through untouched; PowerShell would treat them as text
    $line = (Get-SshArgs $address | ForEach-Object { if ($_ -match '[ "]') { '"' + $_.Replace('"', '\"') + '"' } else { $_ } }) -join ' '
    & cmd.exe /c "ssh.exe $line `"$command`" < `"$file`""
    if ($LASTEXITCODE) { throw "the stick refused: $command" }
}

function Update-Stick {
    $address = Find-Stick
    $file = Join-Path $Dir 'update.tar'
    & "$env:SystemRoot\System32\tar.exe" -cf $file -C "$PSScriptRoot\.." pi target
    if ($LASTEXITCODE) { throw 'could not pack the files' }
    try {
        Send-File $file 'rm -rf /tmp/stick-new && mkdir /tmp/stick-new && tar xf - -C /tmp/stick-new && bash /tmp/stick-new/pi/install.sh && rm -rf /tmp/stick-new && systemctl restart stickd' $address
    } finally { Remove-Item -LiteralPath $file }
    Say 'Updated. If the helper was open on the computer, start it again there.'
}

function Install-Rescue {
    if (@($Rest).Count -ne 1 -or -not (Test-Path -LiteralPath $Rest[0])) { throw 'usage: stick rescue IMAGE' }
    $file = (Resolve-Path -LiteralPath $Rest[0]).ProviderPath
    Say 'Copying. This takes a minute over USB and much longer over Wi-Fi...'
    $sum = Send-File $file 'stick-card store rescue.img' (Find-Stick)
    if ($sum -ne (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash) { throw 'the image arrived damaged, try again' }
    Say "Done. Ask Claude to switch the stick to rescue mode, or run: stick ssh stick-gadget rescue"
}

function Set-Capture {
    Import-Bridge
    $all = [Capture]::Devices()
    if ($Rest) {
        if ($Rest[0] -notin $all) { throw "not plugged in: $($Rest[0]). Found: $($all -join ', ')" }
        Set-Config capture $Rest[0]
    }
    $all | ForEach-Object { if ($_ -eq (Read-Config).capture) { "* $_" } else { "  $_" } }
}

function Test-Everything {
    $script:bad = 0
    function Check($name, [scriptblock]$test, $fix) {
        try { $r = & $test } catch { $r = $null }
        if ($r) { "[ok]  $name$(if ($r -is [string]) { ": $r" })" } else { "[!!]  $name. $fix"; $script:bad++ }
    }
    Check 'SSH key' { Test-Path $Key } "Run 'stick setup' with the stick plugged into this laptop."
    Check 'Claude Code' { (& cmd.exe /c 'claude mcp get claude-stick 2>&1') -match 'mcp' | Out-Null; $LASTEXITCODE -eq 0 } "Run 'stick setup' again."
    $script:at = $null
    Check 'Stick found' { $script:at = Find-Stick; $script:at } 'Plug it into a computer that is on and wait a minute.'
    if ($script:at) {
        $a = Get-SshArgs $script:at
        $info = & ssh.exe @a 'echo in; findmnt -no OPTIONS /card | grep -q ^ro && echo safe; systemctl is-active stickd; iw dev wlan0 link | grep -q Connected && echo wifi; cat /sys/class/udc/*/state; test -d /sys/class/net/tailscale0 && echo tailscale; ss -tnH state established sport = :7000 | grep -q . && echo helper; test -e /card/var/lib/claude-stick/rescue.img && echo rescue'
        Check 'Lets this laptop in' { $info -contains 'in' } "Plug it into this laptop and run 'stick setup'."
        Check 'Safe to unplug' { $info -contains 'safe' } "Run 'stick update', then restart the stick."
        Check 'Stick software' { $info -contains 'active' } "Run 'stick update'."
        Check 'Wi-Fi' { $info -contains 'wifi' } "Run 'stick setup' again while this laptop is on your Wi-Fi."
        Check 'Plugged into a computer' { $info -contains 'configured' } 'Use the port marked USB (not PWR) and a data cable.'
        Check 'Helper running there' { $info -contains 'helper' } "On that computer: iex (irm $Usb) in PowerShell, or curl $Usb | sh on Linux and Mac."
        "      Extras: Tailscale $(if ($info -contains 'tailscale') { 'yes' } else { 'no' }), rescue drive $(if ($info -contains 'rescue') { 'yes' } else { 'no' })"
    }
    if ($script:bad) { exit 1 }
}

switch ($Action) {
    'help' { Get-Content $PSCommandPath | Select-Object -Skip 1 -First 11 | ForEach-Object { $_.TrimStart('#').TrimStart() } }
    'find' { Find-Stick -NoHotspot }
    'locate' { Find-Stick }
    'ssh' { $a = Get-SshArgs (Find-Stick); & ssh.exe @a @Rest; exit $LASTEXITCODE }
    'mcp' { (New-Bridge).Run() }
    'setup' { Install-Stick }
    'view' { Show-Screen }
    'push' { Copy-Files { param($c) $c.ToComputer($Rest[0], $Rest[1]) } }
    'pull' { Copy-Files { param($c) $c.FromComputer($Rest[0], $Rest[1]) } }
    'tailscale' { Install-Tailscale }
    'update' { Update-Stick }
    'rescue' { Install-Rescue }
    'capture' { Set-Capture }
    'doctor' { Test-Everything }
}
