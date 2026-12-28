# Local snapshot only. Executed in a reusable runspace, independent of the UI.
param(
    $Google, $IpInfo, [bool]$UseProxy, [long]$UpdatedAtMs,
    [int]$HighLatencyMs, [int]$IntervalMs, [int]$TimeoutMs,
    [int]$WebPort = 25776
)

$ErrorActionPreference = 'Stop'
$temp = $null
try {
    if (!$env:LOCALAPPDATA -or !$Google -or $UpdatedAtMs -le 0) { return }
    $folder = [IO.Path]::Combine($env:LOCALAPPDATA, 'WinGuardMonitor')
    $path = [IO.Path]::Combine($folder, 'taskbar_status.json')
    # IP results may arrive later. Only the Google sample determines freshness.
    $ttlMs = [Math]::Max(10000L, 2L * $IntervalMs + $TimeoutMs + 1000)
    $ok = [bool]$Google.ok
    $safePort = if ($WebPort -ge 1 -and $WebPort -le 65535) { $WebPort } else { 25776 }
    $snapshot = [ordered]@{
        version     = 1
        updatedAtMs = $UpdatedAtMs
        expiresAtMs = $UpdatedAtMs + $ttlMs
        ok          = $ok
        ms          = if ($ok) { [int]$Google.ms } else { -1 }
        highLatency = $ok -and $HighLatencyMs -gt 0 -and $Google.ms -ge $HighLatencyMs
        route       = if ($UseProxy) { 'proxy' } else { 'direct' }
        ipStatus    = if (!$IpInfo) { 'pending' } elseif (!$IpInfo.ok) { 'failed' }
                      elseif ($null -eq $IpInfo.isNative) { 'ok' }
                      elseif ($IpInfo.isNative) { 'native' } else { 'broadcast' }
        countryCode = if ($IpInfo.ok -and $IpInfo.countryCode -match '^[a-z]{2}$') {
            $IpInfo.countryCode.ToUpperInvariant()
        } else { '' }
        webPort     = $safePort
    }
    $json = ConvertTo-Json -InputObject $snapshot -Compress
    [void][IO.Directory]::CreateDirectory($folder)
    $temp = [IO.Path]::Combine($folder, [IO.Path]::GetRandomFileName())
    [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
    if ([IO.File]::Exists($path)) {
        # PowerShell 5.1 would bind a plain $null to an empty backup filename.
        [IO.File]::Replace($temp, $path, [NullString]::Value)
    } else {
        [IO.File]::Move($temp, $path)
    }
    $temp = $null
} catch {
    # A locked or unwritable path must not interrupt monitoring.
} finally {
    if ($temp) { try { [IO.File]::Delete($temp) } catch {} }
}
