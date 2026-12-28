# Claude Stick, laptop side.
#   stick.ps1 setup         pair once, with the stick plugged into this laptop
#   stick.ps1 find          show where the stick is
#   stick.ps1 ssh [command] open a shell on the stick
#   stick.ps1 mcp           used by Claude Code
param([Parameter(Position = 0)][ValidateSet('setup', 'find', 'ssh', 'mcp')][string]$Action = 'find',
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

function Find-Stick([switch]$NoHotspot) {
    $config = Read-Config
    $known = @($Usb, $config.last, 'claudestick.local')
    $found = Test-Addresses $known
    if (-not $found -and -not $NoHotspot -and $config.hotspot) {
        Say 'Stick not found on this network. Starting its private hotspot...'
        $t = Start-Hotspot $config
        for ($i = 0; $i -lt 30 -and -not $found; $i++) {
            $guests = @($t.GetTetheringClients() | ForEach-Object { $_.HostNames } | ForEach-Object { $_.CanonicalName })
            $found = Test-Addresses ($guests + 'claudestick.local') 1500
        }
    }
    if (-not $found) { throw 'Claude Stick not found. Is it plugged in? It needs about a minute to start.' }
    if ($found -ne $Usb -and $found -ne $config.last) {
        $config | Add-Member -Force last $found
        Save-Config $config
    }
    $found
}

switch ($Action) {
    'find' { Find-Stick -NoHotspot }
    'ssh' { $a = Get-SshArgs (Find-Stick); & ssh.exe @a @Rest; exit $LASTEXITCODE }
    'mcp' { $a = Get-SshArgs (Find-Stick); & ssh.exe -T @a stick-mcp; exit $LASTEXITCODE }
    'setup' { throw 'setup is not written yet' }
}
