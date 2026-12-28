# Claude Stick, laptop side.
#   stick.ps1 setup         pair once, with the stick plugged into this laptop
#   stick.ps1 find          show where the stick is
#   stick.ps1 ssh [command] open a shell on the stick
#   stick.ps1 tailscale     reach the stick from anywhere through your Tailscale network
#   stick.ps1 mcp           used by Claude Code
param([Parameter(Position = 0)][ValidateSet('setup', 'find', 'ssh', 'tailscale', 'mcp')][string]$Action = 'find',
      [Parameter(ValueFromRemainingArguments)][string[]]$Rest)
$ErrorActionPreference = 'Stop'
$Key = "$HOME\.ssh\claude_stick"
$Dir = "$env:LOCALAPPDATA\ClaudeStick"
$ConfigFile = "$Dir\config.json"
$Usb = '10.55.0.1'
New-Item -ItemType Directory -Force $Dir | Out-Null

# stdout belongs to MCP, so progress goes to stderr
function Say($m) { [Console]::Error.WriteLine($m) }

function Read-Config {
    if (Test-Path $ConfigFile) { return Get-Content $ConfigFile -Raw | ConvertFrom-Json }
    [pscustomobject]@{ hotspot = $null; password = $null; last = $null }
}
function Save-Config($c) { [IO.File]::WriteAllText($ConfigFile, ($c | ConvertTo-Json)) }

function Get-SshArgs($address, [int]$timeout = 5) {
    # One fixed host key for the stick, whatever address it has today
    @('-i', $Key, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', "ConnectTimeout=$timeout",
      '-o', 'HostKeyAlias=claude-stick', '-o', "UserKnownHostsFile=`"$Dir\known_hosts`"",
      '-o', 'StrictHostKeyChecking=yes', '-o', 'ServerAliveInterval=15', "root@$address")
}

# Try every address at once and return the first that answers on the SSH port
function Test-Addresses([string[]]$addresses, [int]$timeoutMs = 2500) {
    $tries = foreach ($a in ($addresses | Where-Object { $_ } | Select-Object -Unique)) {
        $c = New-Object Net.Sockets.TcpClient
        [pscustomobject]@{ Address = $a; Client = $c; Task = $c.ConnectAsync($a, 22) }
    }
    try {
        $end = [DateTime]::UtcNow.AddMilliseconds($timeoutMs)
        while ([DateTime]::UtcNow -lt $end) {
            foreach ($t in $tries) { if ($t.Task.Status -eq 'RanToCompletion') { return $t.Address } }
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

# The password never leaves this computer, only the network key derived from it
function New-WifiProfile($name, [string]$ssid, [string]$password, [int]$priority) {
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
    @("[connection]", "id=$name", "uuid=$([guid]::NewGuid())", "type=wifi", "autoconnect=true", "autoconnect-priority=$priority", "autoconnect-retries=0", "",
      "[wifi]", "mode=infrastructure", "ssid=$(($raw | ForEach-Object { "$_;" }) -join '')", "",
      "[wifi-security]", "key-mgmt=wpa-psk", "pmf=1", "psk=$psk", "",
      "[ipv4]", "method=auto", "", "[ipv6]", "method=auto", "") -join "`n"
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

function Send-ToStick([string]$text, [string]$command) {
    $a = Get-SshArgs $Usb
    $text | & ssh.exe @a "tr -d '\r' | $command"
    if ($LASTEXITCODE) { throw "the stick refused: $command" }
}

function Install-Stick {
    if (-not (Test-Path $Key)) { throw "SSH key not found: $Key" }
    if (-not (Test-Addresses @($Usb) 5000)) { throw 'Plug the stick into this laptop first (its USB port, not PWR), wait a minute and try again.' }
    $config = Read-Config

    # Trust the stick's identity now, while it is on the other end of a cable
    $scan = & cmd.exe /c "ssh-keyscan.exe -t ed25519 $Usb 2>nul" | Where-Object { $_ -match 'ssh-ed25519' } | Select-Object -First 1
    if (-not $scan) { throw 'the stick did not send its SSH identity' }
    [IO.File]::WriteAllText("$Dir\known_hosts", ($scan -replace '^\S+', 'claude-stick') + "`n")

    if (-not $config.hotspot) {
        $rng = New-Object Security.Cryptography.RNGCryptoServiceProvider
        $b = New-Object byte[] 24; $rng.GetBytes($b)
        $abc = 'abcdefghijkmnpqrstuvwxyz23456789'
        $random = -join ($b | ForEach-Object { $abc[$_ % 32] })
        $config | Add-Member -Force hotspot "ClaudeStick-$($random.Substring(0, 4))"
        $config | Add-Member -Force password $random.Substring(4)
        Save-Config $config
    }
    $folder = '/etc/NetworkManager/system-connections'
    $save = "(umask 077; cat > $folder/{0}.nmconnection) && nmcli connection load $folder/{0}.nmconnection"
    Send-ToStick (New-WifiProfile 'laptop' $config.hotspot $config.password 5) ($save -f 'laptop')
    Say 'Laptop hotspot: ready'

    $wifi = Get-CurrentWifi
    if ($wifi -and (Read-Host "Let the stick join '$($wifi.Ssid)' too? [Y/n]") -notmatch '^n') {
        Send-ToStick (New-WifiProfile 'home' $wifi.Ssid $wifi.Password 10) ($save -f 'home')
        $config | Add-Member -Force wifi $wifi.Ssid
        Save-Config $config
        Say 'Wi-Fi: ready'
    }

    if (Get-Command claude -ErrorAction SilentlyContinue) {
        & cmd.exe /c 'claude mcp remove --scope user claude-stick >nul 2>&1'
        & claude mcp add --scope user claude-stick -- powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath mcp | Out-Null
        if ($LASTEXITCODE) { throw 'could not add the stick to Claude Code' }
        Say 'Claude Code: ready'
    } else { Say 'Claude Code was not found. Install it and run setup again.' }
    Say 'Done. Plug the stick into any computer and ask Claude to use it.'
}

function Install-Tailscale {
    $a = Get-SshArgs (Find-Stick)
    Say 'Open the link below to add the stick to your Tailscale network.'
    $ip = & ssh.exe @a stick-tailscale | Select-Object -Last 1
    if ($LASTEXITCODE -or $ip -notmatch '^100\.') { throw 'Tailscale did not start on the stick' }
    $config = Read-Config
    $config | Add-Member -Force tailscale $ip
    Save-Config $config
    Say "Done. The stick is $ip on your Tailscale network."
}

switch ($Action) {
    'find' { Find-Stick -NoHotspot }
    'ssh' { $a = Get-SshArgs (Find-Stick); & ssh.exe @a @Rest; exit $LASTEXITCODE }
    'mcp' { $a = Get-SshArgs (Find-Stick); & ssh.exe -T @a stick-mcp; exit $LASTEXITCODE }
    'setup' { Install-Stick }
    'tailscale' { Install-Tailscale }
}
