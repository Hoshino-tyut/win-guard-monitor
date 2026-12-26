# Local usage only. Never load provider configuration or contact a service.
param(
    $Pricing,
    [string]$ProfileRoot = $env:USERPROFILE,
    [datetime]$Now = (Get-Date),
    [hashtable]$Cache = @{}
)
$ErrorActionPreference = 'Stop'

# Reject UNC and mapped drives before touching the profile. Check each parent
# before descending so a junction cannot redirect the scan to a remote share.
if ($ProfileRoot -notmatch '^[A-Za-z]:[\\/]' -or
    [IO.DriveInfo]::new($ProfileRoot.Substring(0,3)).DriveType -notin 'Fixed','Removable','Ram') {
    throw 'Usage statistics require a local disk path.'
}
$skipFlags = [IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Offline
function Get-UsageFiles([string]$Path, [string]$Pattern) {
    $dir = [IO.DirectoryInfo]::new($Path)
    $target = $dir
    $parents = [Collections.Stack]::new()
    while ($dir) { $parents.Push($dir); $dir = $dir.Parent }
    foreach ($parent in $parents) {
        if (!$parent.Exists -or ($parent.Attributes -band $skipFlags)) { return }
    }
    Find-UsageFiles $target $Pattern
}
function Find-UsageFiles($dir, $Pattern) {
    try { $items = $dir.GetFileSystemInfos() } catch { return }
    foreach ($item in $items) {
        if ($item.Attributes -band $skipFlags) { continue }
        if ($item -is [IO.DirectoryInfo]) { Find-UsageFiles $item $Pattern }
        elseif ($item.Name -like $Pattern) { $item }
    }
}

function New-UsageRow($Time, [long]$InTok, [long]$Cached, [long]$OutTok, [long]$Calls, $Id, $Messages=0) {
    if (!$Time -or $InTok -lt 0 -or $Cached -lt 0 -or $OutTok -lt 0 -or $Calls -lt 0) { return }
    if (!$Messages -and !$InTok -and !$OutTok) { return }
    if ($Time -is [datetime]) { $date = $Time.ToLocalTime().Date }
    else { $date = [datetimeoffset]::Parse($Time,[cultureinfo]::InvariantCulture).LocalDateTime.Date }
    @{ Date=$date; InTok=$InTok; CacheTok=[math]::Min($InTok,$Cached); OutTok=$OutTok
       Calls=$Calls; Id=$Id; UserMsgs=$Messages }
}

function Read-GrokUsage($File) {
    $doc = [IO.File]::ReadAllText($File.FullName) | ConvertFrom-Json
    # Session and model breakdowns cover the same turns. Prefer dated turns.
    $turns = @($doc.turns | Where-Object { $_.endedAt })
    if (!$turns.Count -and $doc.session) {
        $u = $doc.session
        New-UsageRow $doc.updatedAt $u.inputTokens $u.cachedReadTokens $u.outputTokens $u.modelCalls $null $u.turnCount
    }
    foreach ($u in $turns) {
        $id = if ($null -ne $u.turnNumber) { "$($File.DirectoryName)/$($u.turnNumber)" }
        New-UsageRow $u.endedAt $u.inputTokens $u.cachedReadTokens $u.outputTokens $u.modelCalls $id 1
    }
}

function Read-UsageLog($File, $Agent) {
    if ($File.Name -eq 'usage.json') { Read-GrokUsage $File; return }
    $marker = @{ Codex='"token_count"'; Grok='"turn_completed"'
                 Copilot='"session.usage_record"'; Antigravity='"USER_INPUT"|"input_tokens"|"output_tokens"|"cache_read_tokens"' }[$Agent]
    $prevIn = $prevCache = $prevOut = 0L
    $lastOnly = @{}
    $reader = $null
    $stream = [IO.File]::Open($File.FullName,'Open','Read','ReadWrite, Delete')
    try {
        $reader = [IO.StreamReader]::new($stream,[Text.Encoding]::UTF8)
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($line -notmatch $marker) { continue }
            try {
                $o = $line | ConvertFrom-Json
                switch ($Agent) {
                    Codex {
                        if ($o.type -ne 'event_msg' -or $o.payload.type -ne 'token_count') { continue }
                        $info = $o.payload.info
                        $u = $info.total_token_usage
                        if ($u) {
                            # High-water marks suppress repeated snapshots, including stale replays.
                            $i = [long]$u.input_tokens - $prevIn
                            $c = [long]$u.cached_input_tokens - $prevCache
                            $out = [long]$u.output_tokens - $prevOut
                            if ($i -lt 0 -or $out -lt 0 -or !($i + $out)) { continue }
                        } else {
                            $u = $info.last_token_usage
                            if (!$u -or !$o.timestamp) { continue }
                            $eventKey = "$($o.timestamp)/$($o.ordinal)/$($u.input_tokens)/$($u.cached_input_tokens)/$($u.output_tokens)"
                            if ($lastOnly[$eventKey]) { continue }
                            $lastOnly[$eventKey] = $true
                            $i = [long]$u.input_tokens
                            $c = [long]$u.cached_input_tokens
                            $out = [long]$u.output_tokens
                        }
                        $prevIn += $i; $prevCache += $c; $prevOut += $out
                        New-UsageRow $o.timestamp $i ([math]::Max(0L,$c)) $out 1 $null
                    }
                    Grok {
                        $event = $o.params.update
                        if (!$o.timestamp -or $o.method -notin 'session/update','_x.ai/session/update' -or $event.sessionUpdate -ne 'turn_completed') { continue }
                        $u = $event.usage
                        $time = [datetimeoffset]::FromUnixTimeSeconds([long]$o.timestamp).UtcDateTime
                        $id = if ($event.prompt_id) { "$($File.DirectoryName)/$($event.prompt_id)" } else { $o.params._meta.eventId }
                        New-UsageRow $time $u.inputTokens $u.cachedReadTokens $u.outputTokens $u.modelCalls $id 1
                    }
                    Copilot {
                        if ($o.type -ne 'session.usage_record') { continue }
                        $u = $o.data.usage
                        $id = if ($u.accounting.usageId) { $u.accounting.usageId } else { $o.id }
                        New-UsageRow $o.timestamp $u.inputTokens $u.cacheReadTokens $u.outputTokens 1 $id
                    }
                    Antigravity {
                        if ($o.type -eq 'USER_INPUT') { New-UsageRow $o.created_at 0 0 0 0 $null 1 }
                        # This transcript reports cache reads separately from fresh input.
                        $i = [long]$o.input_tokens + [long]$o.cache_read_tokens
                        New-UsageRow $o.created_at $i $o.cache_read_tokens $o.output_tokens 1 $null
                    }
                }
            } catch { continue } # Truncated or malformed line, never print its contents.
        }
    } finally {
        if ($reader) { $reader.Dispose() }
        $stream.Dispose()
    }
}

# Cache only normalized counters in memory. Rebuild the totals on every scan
# so date changes, repricing, moved archives and deleted logs take effect.
$active = @{}
function Get-UsageRows($File,$Agent) {
    $key = $File.FullName
    $active[$key] = $true
    $stamp = "$($File.LastWriteTimeUtc.Ticks)/$($File.Length)"
    if ($Cache[$key].Stamp -ne $stamp) {
        try {
            $rows = @(Read-UsageLog $File $Agent)
            $Cache[$key] = @{Stamp=$stamp; Rows=$rows}
        } catch { return }
    }
    $Cache[$key].Rows
}

$rates = @{inputUsdPerM=2.0; cacheUsdPerM=0.2; outputUsdPerM=12.0; usdToCny=7.25}
foreach ($key in @($rates.Keys)) {
    if ($null -ne $Pricing.$key) { $rates[$key] = [double]$Pricing.$key }
}
$periods = @{today=$Now.Date; month=$Now.Date.AddDays(1-$Now.Day)
             year=$Now.Date.AddDays(1-$Now.DayOfYear); total=[datetime]::MinValue}
$fields = 'InTok','CacheTok','OutTok','Calls','UserMsgs','Convs'
function New-UsageStats($Name) {
    $s = @{name=$Name; available=$false}
    foreach ($p in $periods.Keys) { foreach ($k in $fields) { $s[$p+$k] = 0L } }
    $s
}
function Set-UsageCosts($Stats) {
    foreach ($p in $periods.Keys) {
        $i = $Stats[$p+'InTok']; $c = $Stats[$p+'CacheTok']; $out = $Stats[$p+'OutTok']
        $Stats[$p+'TotalTok'] = $i + $out
        $usd = ($i-$c)*$rates.inputUsdPerM + $c*$rates.cacheUsdPerM + $out*$rates.outputUsdPerM
        $Stats[$p+'Cny'] = [math]::Round($usd*$rates.usdToCny/1000000.0,2)
    }
    $Stats.totalTok = $Stats.totalTotalTok
}

$sources = [ordered]@{
    Antigravity = @(Get-UsageFiles "$ProfileRoot\.gemini\antigravity\brain" transcript.jsonl)
    Codex = @(Get-UsageFiles "$ProfileRoot\.codex\sessions" 'rollout-*.jsonl'
              Get-UsageFiles "$ProfileRoot\.codex\archived_sessions" 'rollout-*.jsonl')
    Grok = @(Get-UsageFiles "$ProfileRoot\.grok\sessions" usage.json
             Get-UsageFiles "$ProfileRoot\.grok\sessions" updates.jsonl)
    Copilot = @(Get-UsageFiles "$ProfileRoot\.copilot\session-state" events.jsonl)
}
$result = New-UsageStats 'All'
$result.agents = @()
foreach ($agent in $sources.Keys) {
    $s = New-UsageStats $agent
    $seen = @{}; $sessions = @{}
    $files = $sources[$agent]
    if ($agent -eq 'Codex') { $files = $files | Sort-Object Length -Descending }
    foreach ($file in $files) {
        $session = $file.DirectoryName
        if ($agent -eq 'Codex') {
            $session = $file.Name
            if ($session -match '([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\.jsonl$') { $session = $Matches[1] }
        }
        if ($sessions[$session]) { continue }
        $rows = @(Get-UsageRows $file $agent)
        if (!$rows.Count) { continue }
        $sessions[$session] = $true
        $hits = @{}
        foreach ($row in $rows) {
            if ($row.Id) {
                if ($seen[$row.Id]) { continue }
                $seen[$row.Id] = $true
            }
            if ($row.Date -gt $Now.Date) { continue }
            foreach ($p in $periods.Keys) {
                if ($row.Date -lt $periods[$p]) { continue }
                $hits[$p] = $true
                foreach ($k in 'InTok','CacheTok','OutTok','Calls','UserMsgs') { $s[$p+$k] += $row[$k] }
            }
        }
        foreach ($p in $hits.Keys) { $s[$p+'Convs']++ }
    }
    $s.available = $s.totalConvs -gt 0
    foreach ($p in $periods.Keys) { foreach ($k in $fields) { $result[$p+$k] += $s[$p+$k] } }
    Set-UsageCosts $s
    $result.agents += $s
}
foreach ($key in @($Cache.Keys)) { if (!$active[$key]) { $Cache.Remove($key) } }
Set-UsageCosts $result
$result.available = $result.totalConvs -gt 0
$result.updatedAt = $Now.ToString('HH:mm:ss')
[pscustomobject]($result + $rates)
