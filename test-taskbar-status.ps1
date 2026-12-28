$ErrorActionPreference = 'Stop'
$writer = Join-Path $PSScriptRoot 'taskbar-status.ps1'
$original = $env:LOCALAPPDATA
$root = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
$folder = Join-Path $root 'WinGuardMonitor'
$path = Join-Path $folder 'taskbar_status.json'
$google = @{ ok = $true; ms = 42; err = 'private-error' }
$ip = @{ ok = $true; countryCode = 'jp'; isNative = $false; ip = '192.0.2.3' }

function Assert-Status($Condition, $Description) {
    if (!$Condition) { throw $Description }
    Write-Host "PASS $Description"
}

try {
    $env:LOCALAPPDATA = $root
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    & $writer $google $null $true $now 1200 1000 3500
    $first = [IO.File]::ReadAllText($path)
    $s = $first | ConvertFrom-Json
    Assert-Status ($s.version -eq 1 -and $s.ok -and $s.ms -eq 42 -and !$s.highLatency -and
        $s.route -eq 'proxy' -and $s.ipStatus -eq 'pending') 'first publish'
    Assert-Status ($s.updatedAtMs -eq $now -and $s.expiresAtMs -eq $now + 10000) 'default expiry'

    # A reader holding the previous file must see its complete, unchanged contents.
    $handle = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        & $writer $google $ip $true $now 1200 1000 3500
        $second = [IO.File]::ReadAllText($path)
        $s = $second | ConvertFrom-Json
        $reader = [IO.StreamReader]::new($handle)
        Assert-Status ($reader.ReadToEnd() -ceq $first -and $s.countryCode -eq 'JP' -and
            $s.ipStatus -eq 'broadcast') 'atomic replacement with open reader'
        Assert-Status ($s.expiresAtMs -eq $now + 10000 -and $second -notmatch 'private-error|192\.0\.2\.3') 'IP update preserves expiry and privacy'
    } finally { $handle.Dispose() }

    $handle = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    try {
        & $writer @{ok=$false} $null $false $now 1200 1000 3500
        Assert-Status ([IO.File]::ReadAllText($path) -ceq $second -and
            @(Get-ChildItem -LiteralPath $folder -Force).Count -eq 1) 'locked target keeps last good file and removes temp'
    } finally { $handle.Dispose() }

    & $writer @{ok=$true;ms=1200} $null $false $now 1200 15000 3500
    $s = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    Assert-Status ($s.highLatency -and $s.route -eq 'direct' -and $s.expiresAtMs -eq $now + 34500) 'threshold and long interval'
    & $writer @{ok=$false} @{ok=$false} $false ($now - 11000) 1200 1000 3500
    $s = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    Assert-Status (!$s.ok -and $s.ms -eq -1 -and !$s.highLatency -and $s.ipStatus -eq 'failed' -and
        $s.expiresAtMs -lt $now -and $s.webPort -eq 25776) 'expired offline sample and default webPort'
    & $writer $google $ip $true $now 1200 1000 3500 31080
    $s = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    Assert-Status ($s.webPort -eq 31080) 'custom webPort published'
    & $writer $google $ip $true $now 1200 1000 3500 0
    $s = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    Assert-Status ($s.webPort -eq 25776) 'invalid webPort falls back to 25776'
} finally {
    $env:LOCALAPPDATA = $original
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
