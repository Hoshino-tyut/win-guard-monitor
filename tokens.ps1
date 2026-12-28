# Local usage only. Never load provider configuration or contact a service.
param(
    $Pricing,
    [string]$ProfileRoot = $env:USERPROFILE,
    [datetime]$Now = (Get-Date),
    [hashtable]$Cache = @{},
    [string]$CatalogPath = (Join-Path $PSScriptRoot 'model_pricing.json'),
    [string[]]$ExtraDshDirs = @()
)
$ErrorActionPreference = 'Stop'

# Reject UNC and mapped drives before touching the profile. Check each parent
# before descending so a junction cannot redirect the scan to a remote share.
function Test-LocalDiskPath([string]$Path) {
    if (!$Path -or $Path -notmatch '^[A-Za-z]:[\\/]') { return $false }
    try {
        return ([IO.DriveInfo]::new($Path.Substring(0,3)).DriveType -in 'Fixed','Removable','Ram')
    } catch { return $false }
}
if (!(Test-LocalDiskPath $ProfileRoot)) {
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

$UNKNOWN_MODEL = '(未记录模型)'
function Normalize-ModelName($Model) {
    if ($null -eq $Model) { return '' }
    $s = ([string]$Model).Trim()
    if (!$s) { return '' }
    $s
}

function New-UsageRow(
    $Time,
    [long]$InTok,
    [long]$Cached,
    [long]$OutTok,
    [long]$Calls,
    $Id,
    $Messages = 0,
    [string]$Model = '',
    [long]$CacheWrite = 0,
    $NativeUsd = $null,
    [long]$CallInTok = 0,
    [string]$TargetAgent = ''
) {
    if (!$Time -or $InTok -lt 0 -or $Cached -lt 0 -or $CacheWrite -lt 0 -or $OutTok -lt 0 -or $Calls -lt 0) { return }
    if (!$Messages -and !$InTok -and !$OutTok) { return }
    if ($Time -is [datetime]) { $date = $Time.ToLocalTime().Date }
    else { $date = [datetimeoffset]::Parse($Time,[cultureinfo]::InvariantCulture).LocalDateTime.Date }
    $cacheRead = [math]::Min($InTok, $Cached)
    $cacheWriteClamped = [math]::Min([math]::Max(0L, $InTok - $cacheRead), $CacheWrite)
    $nu = $null
    if ($null -ne $NativeUsd) {
        $v = [double]$NativeUsd
        if ($v -ge 0 -and -not [double]::IsNaN($v) -and -not [double]::IsInfinity($v)) { $nu = $v }
    }
    @{
        Date          = $date
        InTok         = $InTok
        CacheTok      = $cacheRead
        CacheWriteTok = $cacheWriteClamped
        OutTok        = $OutTok
        Calls         = $Calls
        Id            = $Id
        UserMsgs      = $Messages
        Model         = (Normalize-ModelName $Model)
        NativeUsd     = $nu
        CallInTok     = if ($CallInTok -gt 0) { $CallInTok } else { $InTok }
        TargetAgent   = $TargetAgent
    }
}

function Expand-GrokUsageRows($Time, $UsageObj, $BaseId, [int]$Messages) {
    if (!$UsageObj) { return }
    $mu = $UsageObj.modelUsage
    if ($mu -and $mu.PSObject -and $mu.PSObject.Properties) {
        $props = @($mu.PSObject.Properties)
        if ($props.Count -gt 0) {
            $first = $true
            foreach ($p in $props) {
                $mName = Normalize-ModelName $p.Name
                $v = $p.Value
                if (!$v) { continue }
                $rowId = if ($BaseId) { "$BaseId/$mName" } else { $null }
                $nu = if ($null -ne $v.costUsdTicks -and [double]$v.costUsdTicks -gt 0) { [double]$v.costUsdTicks / 10000000000.0 } else { $null }
                $msg = if ($first) { $Messages } else { 0 }
                $first = $false
                New-UsageRow $Time ([long]$v.inputTokens) ([long]$v.cachedReadTokens) ([long]$v.outputTokens) ([long]$v.modelCalls) $rowId $msg $mName ([long]$v.cacheCreationTokens) $nu
            }
            return
        }
    }
    $mName = Normalize-ModelName $(if ($UsageObj.primaryModelId) { $UsageObj.primaryModelId } elseif ($UsageObj.model) { $UsageObj.model } else { '' })
    $nu = if ($null -ne $UsageObj.costUsdTicks -and [double]$UsageObj.costUsdTicks -gt 0) { [double]$UsageObj.costUsdTicks / 10000000000.0 } else { $null }
    New-UsageRow $Time ([long]$UsageObj.inputTokens) ([long]$UsageObj.cachedReadTokens) ([long]$UsageObj.outputTokens) ([long]$UsageObj.modelCalls) $BaseId $Messages $mName ([long]$UsageObj.cacheCreationTokens) $nu
}

function Read-GrokUsage($File) {
    $doc = [IO.File]::ReadAllText($File.FullName) | ConvertFrom-Json
    # Session and model breakdowns cover the same turns. Prefer dated turns.
    $turns = @($doc.turns | Where-Object { $_.endedAt })
    if (!$turns.Count -and $doc.session) {
        $u = $doc.session
        Expand-GrokUsageRows $doc.updatedAt $u $null ([int]$u.turnCount)
    }
    foreach ($u in $turns) {
        $id = if ($null -ne $u.turnNumber) { "$($File.DirectoryName)/$($u.turnNumber)" } else { $null }
        Expand-GrokUsageRows $u.endedAt $u $id 1
    }
}

function Read-UsageLog($File, $Agent) {
    if ($File.Name -eq 'usage.json') { Read-GrokUsage $File; return }
    $marker = @{
        Codex        = '"token_count"|"turn_context"'
        Grok         = '"turn_completed"'
        Copilot      = '"session.usage_record"'
        Antigravity  = '"USER_INPUT"|"input_tokens"|"output_tokens"|"cache_read_tokens"'
        MiniMax      = '"usage"|"role"\s*:\s*"user"'
        'Open Design' = '"event"\s*:\s*"start"|"label"\s*:\s*"model"|"type"\s*:\s*"usage"'
    }[$Agent]
    $prevIn = $prevCache = $prevCacheWrite = $prevOut = 0L
    $curModel = ''
    $runAgent = ''
    $runUserCounted = $false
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
                        if ($o.type -eq 'turn_context') {
                            $m = if ($o.payload.model) { [string]$o.payload.model }
                                 elseif ($o.payload.collaboration_mode -and $o.payload.collaboration_mode.settings -and $o.payload.collaboration_mode.settings.model) { [string]$o.payload.collaboration_mode.settings.model }
                                 else { '' }
                            if ($m) { $curModel = Normalize-ModelName $m }
                            continue
                        }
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
                        $callIn = if ($info.last_token_usage -and [long]$info.last_token_usage.input_tokens -gt 0) { [long]$info.last_token_usage.input_tokens } else { $i }
                        New-UsageRow $o.timestamp $i ([math]::Max(0L,$c)) $out 1 $null 0 $curModel 0 $null $callIn
                    }
                    Grok {
                        $event = $o.params.update
                        if (!$o.timestamp -or $o.method -notin 'session/update','_x.ai/session/update' -or $event.sessionUpdate -ne 'turn_completed') { continue }
                        $u = $event.usage
                        $time = [datetimeoffset]::FromUnixTimeSeconds([long]$o.timestamp).UtcDateTime
                        $id = if ($event.prompt_id) { "$($File.DirectoryName)/$($event.prompt_id)" } else { $o.params._meta.eventId }
                        Expand-GrokUsageRows $time $u $id 1
                    }
                    Copilot {
                        if ($o.type -ne 'session.usage_record') { continue }
                        $u = $o.data.usage
                        $id = if ($u.accounting.usageId) { $u.accounting.usageId } else { $o.id }
                        $m = Normalize-ModelName $(if ($u.model) { $u.model } elseif ($o.data.model) { $o.data.model } else { '' })
                        $nu = $null
                        if ($u.copilotUsage -and $null -ne $u.copilotUsage.totalNanoAiu -and [double]$u.copilotUsage.totalNanoAiu -gt 0) {
                            # 1 AI Credit = 1e9 nano-AIU = $0.01 USD => 1e11 nano-AIU = $1 USD.
                            $nu = [double]$u.copilotUsage.totalNanoAiu / 100000000000.0
                        }
                        New-UsageRow $o.timestamp ([long]$u.inputTokens) ([long]$u.cacheReadTokens) ([long]$u.outputTokens) 1 $id 0 $m ([long]$u.cacheWriteTokens) $nu
                    }
                    Antigravity {
                        if ($o.type -eq 'USER_INPUT') { New-UsageRow $o.created_at 0 0 0 0 $null 1 }
                        # This transcript reports cache reads separately from fresh input.
                        $cw = if ($null -ne $o.cache_write_tokens) { [long]$o.cache_write_tokens } elseif ($null -ne $o.cache_creation_tokens) { [long]$o.cache_creation_tokens } else { 0L }
                        $i = [long]$o.input_tokens + [long]$o.cache_read_tokens + $cw
                        $m = Normalize-ModelName $o.model
                        New-UsageRow $o.created_at $i ([long]$o.cache_read_tokens) ([long]$o.output_tokens) 1 $null 0 $m $cw
                    }
                    MiniMax {
                        $msg = $o.message
                        if (!$msg -or !$msg.timestamp) { continue }
                        $time = [datetimeoffset]::FromUnixTimeMilliseconds([long]$msg.timestamp).UtcDateTime
                        if ($msg.role -eq 'user') {
                            $uid = if ($o.message_id) { "$($File.DirectoryName)/user/$($o.message_id)" } else { $null }
                            New-UsageRow $time 0 0 0 0 $uid 1
                            continue
                        }
                        $u = $msg.usage
                        if (!$u) { continue }
                        # MiniMax logs fresh input separately from cacheRead and cacheWrite.
                        $cr = [long]$u.cacheRead
                        $cw = [long]$u.cacheWrite
                        $i  = [long]$u.input + $cr + $cw
                        $out = [long]$u.output
                        $id = if ($o.message_id) { "$($File.DirectoryName)/$($o.message_id)" } else { $null }
                        $m = Normalize-ModelName $msg.model
                        $nu = if ($u.cost -and $null -ne $u.cost.total -and [double]$u.cost.total -gt 0) { [double]$u.cost.total } else { $null }
                        New-UsageRow $time $i $cr $out 1 $id 0 $m $cw $nu
                    }
                    'Open Design' {
                        if ($o.event -eq 'start') {
                            $runAgent = if ($o.data.agentId) { ([string]$o.data.agentId).Trim().ToLowerInvariant() } else { '' }
                            # Skip runs delegated to agents already counted from their own session logs.
                            if ($runAgent -in 'codex','grok','copilot','antigravity','minimax') { return }
                            continue
                        }
                        if ($o.event -ne 'agent' -or !$o.data) { continue }
                        if ($o.data.type -eq 'status' -and $o.data.label -eq 'model' -and $o.data.model) {
                            $curModel = Normalize-ModelName $o.data.model
                            continue
                        }
                        if ($o.data.type -ne 'usage' -or !$o.data.usage -or !$o.timestamp) { continue }
                        $u = $o.data.usage
                        $rawIn = [long]$u.input_tokens
                        $cr = [long]$u.cached_read_tokens
                        $cw = [long]$u.cached_write_tokens
                        $rawOut = [long]$u.output_tokens
                        $th = [long]$u.thought_tokens
                        $tot = [long]$u.total_tokens
                        $sumAll = $rawIn + $cr + $cw + $rawOut + $th
                        if ($tot -gt 0 -and $sumAll -eq $tot) {
                            $inTot = $rawIn + $cr + $cw
                            $outTot = $rawOut + $th
                        } else {
                            $inTot = $rawIn
                            $outTot = $rawOut
                        }
                        if ($o.data.usageScope -eq 'sessionCumulative') {
                            $i = $inTot - $prevIn
                            $c = $cr - $prevCache
                            $cwt = $cw - $prevCacheWrite
                            $out = $outTot - $prevOut
                            if ($i -lt 0 -or $out -lt 0 -or !($i + $out)) { continue }
                            $prevIn += $i; $prevCache += [math]::Max(0L,$c); $prevCacheWrite += [math]::Max(0L,$cwt); $prevOut += $out
                        } else {
                            $i = $inTot; $c = $cr; $cwt = $cw; $out = $outTot
                        }
                        $time = [datetimeoffset]::FromUnixTimeMilliseconds([long]$o.timestamp).UtcDateTime
                        $id = if ($null -ne $o.id) { "$($File.DirectoryName)/$($o.id)" } else { $null }
                        $um = if (!$runUserCounted) { $runUserCounted = $true; 1 } else { 0 }
                        New-UsageRow $time $i ([math]::Max(0L,$c)) $out 1 $id $um $curModel ([math]::Max(0L,$cwt))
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
    $stamp = "v4/$($File.LastWriteTimeUtc.Ticks)/$($File.Length)"
    if ($Cache[$key].Stamp -ne $stamp) {
        try {
            $rows = @(Read-UsageLog $File $Agent)
            $Cache[$key] = @{Stamp=$stamp; Rows=$rows}
        } catch { return }
    }
    $Cache[$key].Rows
}

# Batch-read uncached DSH .zstd session files in a single Node.js call (built-in zlib.zstdDecompressSync).
function Warm-DshZstdCache($Files) {
    if (!$Files -or !$Files.Count) { return }
    $stale = @()
    foreach ($f in $Files) {
        $key = $f.FullName
        $active[$key] = $true
        $stamp = "v4/$($f.LastWriteTimeUtc.Ticks)/$($f.Length)"
        if ($Cache[$key].Stamp -ne $stamp) { $stale += $f }
    }
    if (!$stale.Count) { return }
    $helper = Join-Path $PSScriptRoot 'read-dsh-zstd.mjs'
    if (!(Test-Path -LiteralPath $helper)) { return }
    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    if (!$nodeCmd) { return }
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $nodeCmd.Source
    $psi.Arguments = '"' + $helper + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $proc = $null
    try {
        $proc = [Diagnostics.Process]::Start($psi)
        $sw = [IO.StreamWriter]::new($proc.StandardInput.BaseStream, [Text.UTF8Encoding]::new($false))
        foreach ($f in $stale) { $sw.WriteLine($f.FullName) }
        $sw.Flush()
        $sw.Close()
        $outText = $proc.StandardOutput.ReadToEnd()
        [void]$proc.WaitForExit(30000)
        if ($proc.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($outText)) { return }
        $stampByPath = @{}
        foreach ($f in $stale) { $stampByPath[$f.FullName] = "v4/$($f.LastWriteTimeUtc.Ticks)/$($f.Length)" }
        foreach ($line in ($outText -split "`r?`n")) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $doc = $line | ConvertFrom-Json
                $fp = [string]$doc.file
                if (!$fp -or !$stampByPath.ContainsKey($fp)) { continue }
                $rows = @()
                foreach ($r in @($doc.rows)) {
                    $time = [datetimeoffset]::FromUnixTimeMilliseconds([long]$r.t).UtcDateTime
                    $prov = if ($r.p) { ([string]$r.p).ToLowerInvariant() } else { '' }
                    $target = if ($prov -match 'opendesign|open-design') { 'Open Design' } else { 'DeepSeek Harness' }
                    $rowId = if ($r.id) { "$fp/$($r.id)" } else { $null }
                    $row = New-UsageRow $time ([long]$r.i) ([long]$r.c) ([long]$r.o) ([long]$r.calls) $rowId ([int]$r.u) ([string]$r.m) ([long]$r.cw) $null 0 $target
                    if ($row) { $rows += $row }
                }
                $Cache[$fp] = @{ Stamp = $stampByPath[$fp]; Rows = $rows }
            } catch { continue }
        }
    } catch {} finally {
        if ($proc) {
            try { if (!$proc.HasExited) { $proc.Kill() } } catch {}
            $proc.Dispose()
        }
    }
}

# Load built-in model pricing catalog (read-only local file next to tokens.ps1).
$catalogVersion = 'builtin'
$catalogMap = @{}
if ($CatalogPath -and (Test-Path -LiteralPath $CatalogPath)) {
    try {
        $catDoc = [IO.File]::ReadAllText($CatalogPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($catDoc.version) { $catalogVersion = [string]$catDoc.version }
        if ($catDoc.models) {
            foreach ($p in $catDoc.models.PSObject.Properties) {
                $k = ([string]$p.Name).Trim().ToLowerInvariant()
                $v = $p.Value
                if (!$k -or !$v) { continue }
                $inR = [double]$v.input
                $cwR = if ($null -ne $v.cacheWrite) { [double]$v.cacheWrite } else { $inR }
                $catalogMap[$k] = @{
                    key                  = $k
                    label                = if ($v.label) { [string]$v.label } else { $p.Name }
                    input                = $inR
                    cacheRead            = [double]$v.cacheRead
                    cacheWrite           = $cwR
                    output               = [double]$v.output
                    longContextThreshold = if ($null -ne $v.longContextThreshold) { [long]$v.longContextThreshold } else { 0L }
                    longContextInput     = if ($null -ne $v.longContextInput) { [double]$v.longContextInput } else { $inR }
                    longContextCacheRead = if ($null -ne $v.longContextCacheRead) { [double]$v.longContextCacheRead } else { [double]$v.cacheRead }
                    longContextOutput    = if ($null -ne $v.longContextOutput) { [double]$v.longContextOutput } else { [double]$v.output }
                }
            }
        }
    } catch {}
}

$rates = @{inputUsdPerM=2.0; cacheUsdPerM=0.2; cacheWriteUsdPerM=2.0; outputUsdPerM=12.0; usdToCny=7.25}
foreach ($key in 'inputUsdPerM','cacheUsdPerM','outputUsdPerM','usdToCny') {
    if ($null -ne $Pricing.$key) { $rates[$key] = [double]$Pricing.$key }
}
if ($null -ne $Pricing.cacheWriteUsdPerM) { $rates.cacheWriteUsdPerM = [double]$Pricing.cacheWriteUsdPerM }
else { $rates.cacheWriteUsdPerM = $rates.inputUsdPerM }

# Parse optional per-model user overrides from $Pricing.modelOverrides.
$overrideMap = @{}
$overrideOut = [ordered]@{}
if ($Pricing -and $null -ne $Pricing.modelOverrides) {
    $rawOv = $Pricing.modelOverrides
    $entries = @()
    if ($rawOv -is [System.Collections.IDictionary]) {
        foreach ($ek in $rawOv.Keys) { $entries += ,@($ek, $rawOv[$ek]) }
    } elseif ($rawOv.PSObject -and $rawOv.PSObject.Properties) {
        foreach ($ep in $rawOv.PSObject.Properties) { $entries += ,@($ep.Name, $ep.Value) }
    }
    foreach ($pair in $entries) {
        $mk = ([string]$pair[0]).Trim().ToLowerInvariant()
        $mv = $pair[1]
        if (!$mk -or !$mv) { continue }
        $inR = if ($null -ne $mv.inputUsdPerM) { [double]$mv.inputUsdPerM } elseif ($null -ne $mv.input) { [double]$mv.input } else { $rates.inputUsdPerM }
        $caR = if ($null -ne $mv.cacheUsdPerM) { [double]$mv.cacheUsdPerM } elseif ($null -ne $mv.cacheRead) { [double]$mv.cacheRead } else { $rates.cacheUsdPerM }
        $cwR = if ($null -ne $mv.cacheWriteUsdPerM) { [double]$mv.cacheWriteUsdPerM } elseif ($null -ne $mv.cacheWrite) { [double]$mv.cacheWrite } else { $inR }
        $ouR = if ($null -ne $mv.outputUsdPerM) { [double]$mv.outputUsdPerM } elseif ($null -ne $mv.output) { [double]$mv.output } else { $rates.outputUsdPerM }
        $overrideMap[$mk] = @{
            key = $mk; label = [string]$pair[0]
            input = $inR; cacheRead = $caR; cacheWrite = $cwR; output = $ouR
            longContextThreshold = 0L; longContextInput = $inR; longContextCacheRead = $caR; longContextOutput = $ouR
        }
        $overrideOut[$mk] = [ordered]@{
            inputUsdPerM      = $inR
            cacheUsdPerM      = $caR
            cacheWriteUsdPerM = $cwR
            outputUsdPerM     = $ouR
        }
    }
}

$sortedCatalogKeys = @($catalogMap.Keys | Sort-Object Length -Descending)
$sortedOverrideKeys = @($overrideMap.Keys | Sort-Object Length -Descending)
$matchCache = @{}

function Find-PricingRule([string]$ModelName, [hashtable]$Map, [string[]]$SortedKeys) {
    if (!$ModelName -or !$Map.Count) { return $null }
    $norm = $ModelName.ToLowerInvariant()
    if ($Map.ContainsKey($norm)) { return $Map[$norm] }
    foreach ($k in $SortedKeys) {
        if ($norm.StartsWith($k)) {
            if ($norm.Length -eq $k.Length) { return $Map[$k] }
            $next = $norm[$k.Length]
            if ($next -eq '-' -or $next -eq ':' -or $next -eq '.' -or $next -eq '_' -or $next -eq '/') {
                return $Map[$k]
            }
        }
    }
    $null
}

function Resolve-ModelPricing([string]$ModelName) {
    $key = if ($ModelName) { $ModelName.ToLowerInvariant() } else { '' }
    if ($matchCache.ContainsKey($key)) { return $matchCache[$key] }
    $ov = Find-PricingRule $key $overrideMap $sortedOverrideKeys
    if ($ov) {
        $res = @{ Source='override'; Rule=$ov }
        $matchCache[$key] = $res
        return $res
    }
    $cat = Find-PricingRule $key $catalogMap $sortedCatalogKeys
    if ($cat) {
        $res = @{ Source='catalog'; Rule=$cat }
        $matchCache[$key] = $res
        return $res
    }
    $res = @{
        Source = 'fallback'
        Rule   = @{
            key = ''; label = ''; input = $rates.inputUsdPerM; cacheRead = $rates.cacheUsdPerM
            cacheWrite = $rates.cacheWriteUsdPerM; output = $rates.outputUsdPerM
            longContextThreshold = 0L; longContextInput = $rates.inputUsdPerM
            longContextCacheRead = $rates.cacheUsdPerM; longContextOutput = $rates.outputUsdPerM
        }
    }
    $matchCache[$key] = $res
    $res
}

function Get-RowCost($Row) {
    $resolved = Resolve-ModelPricing $Row.Model
    if ($resolved.Source -eq 'override') {
        $r = $resolved.Rule
        $fresh = [math]::Max(0L, $Row.InTok - $Row.CacheTok - $Row.CacheWriteTok)
        $usd = ($fresh * $r.input + $Row.CacheTok * $r.cacheRead + $Row.CacheWriteTok * $r.cacheWrite + $Row.OutTok * $r.output) / 1000000.0
        return @{ Usd=$usd; Source='override'; Rule=$r }
    }
    if ($null -ne $Row.NativeUsd) {
        return @{ Usd=[double]$Row.NativeUsd; Source='native'; Rule=$resolved.Rule }
    }
    $r = $resolved.Rule
    $useLong = ($r.longContextThreshold -gt 0 -and $Row.CallInTok -gt $r.longContextThreshold)
    $inR = if ($useLong) { $r.longContextInput } else { $r.input }
    $caR = if ($useLong) { $r.longContextCacheRead } else { $r.cacheRead }
    $cwR = $r.cacheWrite
    $ouR = if ($useLong) { $r.longContextOutput } else { $r.output }
    $fresh = [math]::Max(0L, $Row.InTok - $Row.CacheTok - $Row.CacheWriteTok)
    $usd = ($fresh * $inR + $Row.CacheTok * $caR + $Row.CacheWriteTok * $cwR + $Row.OutTok * $ouR) / 1000000.0
    @{ Usd=$usd; Source=$resolved.Source; Rule=$r }
}

$periods = @{today=$Now.Date; recent7d=$Now.Date.AddDays(-6); month=$Now.Date.AddDays(1-$Now.Day)
             year=$Now.Date.AddDays(1-$Now.DayOfYear); total=[datetime]::MinValue}
$countFields = 'InTok','CacheTok','CacheWriteTok','OutTok','Calls','UserMsgs','Convs'
function New-UsageStats($Name) {
    $s = @{name=$Name; available=$false}
    foreach ($p in $periods.Keys) {
        foreach ($k in $countFields) { $s[$p+$k] = 0L }
        $s[$p+'Usd'] = 0.0
    }
    $s
}
function Finalize-UsageStats($Stats) {
    foreach ($p in $periods.Keys) {
        $Stats[$p+'TotalTok'] = $Stats[$p+'InTok'] + $Stats[$p+'OutTok']
        $usd = [double]$Stats[$p+'Usd']
        $Stats[$p+'Usd'] = [math]::Round($usd, 4)
        $Stats[$p+'Cny'] = [math]::Round($usd * $rates.usdToCny, 2)
    }
    $Stats.totalTok = $Stats.totalTotalTok
}
function Resolve-SourceLabel($SourceSet) {
    $keys = @($SourceSet.Keys)
    if ($keys.Count -eq 0) { return 'fallback' }
    if ($keys.Count -eq 1) { return $keys[0] }
    'mixed'
}

# Discover DSH .zstd session directories safely (local disks only).
$dshDirs = [Collections.Generic.List[string]]::new()
$dshSeenDir = @{}
function Add-DshDir([string]$DirPath) {
    if (!$DirPath -or !(Test-LocalDiskPath $DirPath)) { return }
    $norm = $DirPath.TrimEnd('\','/').ToLowerInvariant()
    if ($dshSeenDir[$norm]) { return }
    $dshSeenDir[$norm] = $true
    [void]$dshDirs.Add($DirPath)
}
Add-DshDir "$ProfileRoot\.dsh\sessions"
foreach ($ed in $ExtraDshDirs) { Add-DshDir $ed }
$isLiveProfile = ([IO.Path]::GetFullPath($ProfileRoot).TrimEnd('\') -ieq [IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\'))
if ($isLiveProfile) {
    if ($env:DSH_HOME) { Add-DshDir (Join-Path $env:DSH_HOME 'sessions') }
    if (Test-Path -LiteralPath 'D:\DSH-Data\home\sessions') { Add-DshDir 'D:\DSH-Data\home\sessions' }
}
$dshFiles = @()
foreach ($dd in $dshDirs) { $dshFiles += @(Get-UsageFiles $dd '*.zstd') }
Warm-DshZstdCache $dshFiles

$sources = [ordered]@{
    Antigravity        = @(Get-UsageFiles "$ProfileRoot\.gemini\antigravity\brain" transcript.jsonl)
    Codex              = @(Get-UsageFiles "$ProfileRoot\.codex\sessions" 'rollout-*.jsonl'
                           Get-UsageFiles "$ProfileRoot\.codex\archived_sessions" 'rollout-*.jsonl')
    Grok               = @(Get-UsageFiles "$ProfileRoot\.grok\sessions" usage.json
                           Get-UsageFiles "$ProfileRoot\.grok\sessions" updates.jsonl)
    Copilot            = @(Get-UsageFiles "$ProfileRoot\.copilot\session-state" events.jsonl)
    MiniMax            = @(Get-UsageFiles "$ProfileRoot\.minimax\v2\sessions" messages.jsonl)
    'Open Design'      = @(Get-UsageFiles "$ProfileRoot\AppData\Roaming\Open Design\namespaces" events.jsonl |
                           Where-Object { $_.Directory -and $_.Directory.Parent -and $_.Directory.Parent.Name -eq 'runs' })
    'DeepSeek Harness' = @()
}

# Pre-build per-agent accumulators so DSH .zstd rows can route by provider
# ('opendesign' -> Open Design, others -> DeepSeek Harness) in a single pass.
$agentBuckets = [ordered]@{}
foreach ($agent in $sources.Keys) {
    $agentBuckets[$agent] = @{
        Stats        = New-UsageStats $agent
        ModelStats   = @{}
        ModelSources = @{}
        AgentSources = @{}
        Seen         = @{}
        Sessions     = @{}
    }
}

function Add-SessionRowsToBucket($Bucket, [string]$SessionKey, $Rows, [string]$FilterTarget = '') {
    if (!$Rows -or !$Rows.Count) { return }
    if ($Bucket.Sessions[$SessionKey]) { return }
    $hits = @{}
    $modelHits = @{}
    $matchedAny = $false
    foreach ($row in $Rows) {
        if ($FilterTarget -and $row.TargetAgent -ne $FilterTarget) { continue }
        $matchedAny = $true
        if ($row.Id) {
            if ($Bucket.Seen[$row.Id]) { continue }
            $Bucket.Seen[$row.Id] = $true
        }
        if ($row.Date -gt $Now.Date) { continue }
        $hasTokens = ($row.InTok + $row.OutTok) -gt 0
        $cost = if ($hasTokens) { Get-RowCost $row } else { @{ Usd=0.0; Source=$null; Rule=$null } }
        $mKey = if ($row.Model) { $row.Model } else { $UNKNOWN_MODEL }
        $mObj = $null
        if ($hasTokens) {
            if (!$Bucket.ModelStats.ContainsKey($mKey)) {
                $mObj = New-UsageStats $mKey
                $resolved = Resolve-ModelPricing $row.Model
                $mObj.label = if ($resolved.Rule.label) { $resolved.Rule.label } else { $mKey }
                $mObj.rates = [ordered]@{
                    input                = $resolved.Rule.input
                    cacheRead            = $resolved.Rule.cacheRead
                    cacheWrite           = $resolved.Rule.cacheWrite
                    output               = $resolved.Rule.output
                    longContextThreshold = $resolved.Rule.longContextThreshold
                }
                $Bucket.ModelStats[$mKey] = $mObj
                $Bucket.ModelSources[$mKey] = @{}
            } else {
                $mObj = $Bucket.ModelStats[$mKey]
            }
            if ($cost.Source) {
                $Bucket.ModelSources[$mKey][$cost.Source] = $true
                $Bucket.AgentSources[$cost.Source] = $true
            }
        }
        foreach ($p in $periods.Keys) {
            if ($row.Date -lt $periods[$p]) { continue }
            $hits[$p] = $true
            foreach ($k in 'InTok','CacheTok','CacheWriteTok','OutTok','Calls','UserMsgs') { $Bucket.Stats[$p+$k] += $row[$k] }
            $Bucket.Stats[$p+'Usd'] += $cost.Usd
            if ($mObj) {
                if (!$modelHits[$mKey]) { $modelHits[$mKey] = @{} }
                $modelHits[$mKey][$p] = $true
                foreach ($k in 'InTok','CacheTok','CacheWriteTok','OutTok','Calls','UserMsgs') { $mObj[$p+$k] += $row[$k] }
                $mObj[$p+'Usd'] += $cost.Usd
            }
        }
    }
    if (!$matchedAny) { return }
    $Bucket.Sessions[$SessionKey] = $true
    foreach ($p in $hits.Keys) { $Bucket.Stats[$p+'Convs']++ }
    foreach ($mk in $modelHits.Keys) {
        foreach ($p in $modelHits[$mk].Keys) { $Bucket.ModelStats[$mk][$p+'Convs']++ }
    }
}

foreach ($agent in $sources.Keys) {
    $bucket = $agentBuckets[$agent]
    $files = $sources[$agent]
    if ($agent -eq 'Codex') { $files = $files | Sort-Object Length -Descending }
    foreach ($file in $files) {
        $session = $file.DirectoryName
        if ($agent -eq 'Codex') {
            $session = $file.Name
            if ($session -match '([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\.jsonl$') { $session = $Matches[1] }
        }
        if ($bucket.Sessions[$session]) { continue }
        $rows = @(Get-UsageRows $file $agent)
        Add-SessionRowsToBucket $bucket $session $rows
    }
}

# Distribute cached DSH .zstd rows by provider ('Open Design' vs 'DeepSeek Harness').
foreach ($file in ($dshFiles | Sort-Object Length -Descending)) {
    $entry = $Cache[$file.FullName]
    if (!$entry -or !$entry.Rows -or !$entry.Rows.Count) { continue }
    $sessionKey = "dsh/$($file.Directory.Name)/$($file.Name)"
    if ($file.FullName -match '([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})') { $sessionKey = "dsh/$($Matches[1])" }
    Add-SessionRowsToBucket $agentBuckets['Open Design'] $sessionKey $entry.Rows 'Open Design'
    Add-SessionRowsToBucket $agentBuckets['DeepSeek Harness'] $sessionKey $entry.Rows 'DeepSeek Harness'
}

$result = New-UsageStats 'All'
$result.agents = @()
foreach ($agent in $agentBuckets.Keys) {
    $bucket = $agentBuckets[$agent]
    $s = $bucket.Stats
    $s.available = $s.totalConvs -gt 0
    $s.pricingSource = Resolve-SourceLabel $bucket.AgentSources
    $mList = @()
    foreach ($mk in $bucket.ModelStats.Keys) {
        $mObj = $bucket.ModelStats[$mk]
        $mObj.available = ($mObj.totalInTok + $mObj.totalOutTok) -gt 0
        $mObj.pricingSource = Resolve-SourceLabel $bucket.ModelSources[$mk]
        Finalize-UsageStats $mObj
        $mList += [pscustomobject]$mObj
    }
    $s.models = @($mList | Sort-Object -Property @{Expression='totalUsd';Descending=$true}, @{Expression='totalTotalTok';Descending=$true})
    foreach ($p in $periods.Keys) {
        foreach ($k in $countFields) { $result[$p+$k] += $s[$p+$k] }
        $result[$p+'Usd'] += $s[$p+'Usd']
    }
    Finalize-UsageStats $s
    $result.agents += [pscustomobject]$s
}
foreach ($key in @($Cache.Keys)) { if (!$active[$key]) { $Cache.Remove($key) } }
Finalize-UsageStats $result
$result.available = $result.totalConvs -gt 0
$result.updatedAt = $Now.ToString('HH:mm:ss')
$result.catalogVersion = $catalogVersion
$result.modelOverrides = $overrideOut
[pscustomobject]($result + $rates)
