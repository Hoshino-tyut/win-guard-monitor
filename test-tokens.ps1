$ErrorActionPreference = 'Stop'
$scan = Join-Path $PSScriptRoot 'tokens.ps1'
$dir = Join-Path ([IO.Path]::GetTempPath()) ('usage-test-' + [guid]::NewGuid())
$now = [datetime]::new(2026,12,26,12,0,0)
$cache = @{}
function Write-Fixture($Path,$Lines) {
    $file = Join-Path $dir $Path
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
    [IO.File]::WriteAllLines($file,[string[]]$Lines,[Text.UTF8Encoding]::new($false))
}
function Assert-Usage($Condition,$Title) {
    if (!$Condition) { throw "FAIL $Title" }
    Write-Host "PASS $Title"
}
function Get-Sample {
    & $scan -ProfileRoot $dir -Now $now -Cache $cache
}
try {
    $rejected = $false
    try { & $scan -ProfileRoot '\\invalid\share' } catch { $rejected = $_.Exception.Message -like '*local disk*' }
    Assert-Usage $rejected 'Reject UNC paths before disk access'
    $empty = Get-Sample
    Assert-Usage (!$empty.available -and $empty.totalTok -eq 0 -and $empty.agents.Count -eq 4) 'Empty installation'
    $stamp = $now.ToUniversalTime().ToString('o')
    $yesterday = $now.Date.AddSeconds(-1).ToUniversalTime().ToString('o')
    $first = '{"timestamp":"@","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":20}}}}'.Replace('@',$yesterday)
    $next = '{"timestamp":"@","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":300,"cached_input_tokens":140,"output_tokens":50,"reasoning_output_tokens":30},"last_token_usage":{"input_tokens":200,"cached_input_tokens":100,"output_tokens":30}}}}'.Replace('@',$stamp)
    $last = '{"timestamp":"@","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":10,"cached_input_tokens":5,"output_tokens":2}}}}'.Replace('@',$stamp)
    Write-Fixture '.codex\sessions\nested\rollout-a.jsonl' @($first,$next,$next,$first,'{"type":"token_count"')
    Write-Fixture '.codex\archived_sessions\rollout-a.jsonl' @($first,$next)
    Write-Fixture '.codex\archived_sessions\rollout-b.jsonl' @($last,$last)
    Write-Fixture '.codex\sessions\rollout-c.jsonl.zst' @($next)
    Write-Fixture '.codex\sessions\other.jsonl' @($next)
    $s = Get-Sample
    Assert-Usage ($s.todayInTok -eq 210 -and $s.todayCacheTok -eq 105 -and $s.todayOutTok -eq 32 -and $s.todayCalls -eq 2) 'Codex local midnight deltas, last-only events and cache'
    Assert-Usage ($s.monthTotalTok -eq 362 -and $s.totalCalls -eq 3 -and $s.totalConvs -eq 2) 'Archive deduplication, stale snapshots and file filters'
    $usage = '{"updatedAt":"2026-12-26T08:00:00","session":{"inputTokens":300,"outputTokens":15,"modelCalls":5},"turns":[{"turnNumber":1,"endedAt":"2026-11-30T12:00:00","inputTokens":100,"cachedReadTokens":90,"outputTokens":5,"modelCalls":2},{"turnNumber":2,"endedAt":"2026-12-26T08:00:00","inputTokens":200,"cachedReadTokens":180,"outputTokens":10,"reasoningTokens":8,"modelCalls":3}]}'
    $update = '{"timestamp":@,"method":"_x.ai/session/update","params":{"update":{"sessionUpdate":"turn_completed","prompt_id":"one","usage":{"inputTokens":40,"outputTokens":5,"cachedReadTokens":30,"modelCalls":2}}}}'.Replace('@',([datetimeoffset]$now).ToUnixTimeSeconds())
    Write-Fixture '.grok\sessions\one\usage.json' $usage
    Write-Fixture '.grok\sessions\one\updates.jsonl' $update
    Write-Fixture '.grok\sessions\two\usage.json' '{'
    Write-Fixture '.grok\sessions\two\updates.jsonl' @($update,$update,$update.Replace('turn_completed','agent_message_chunk'))
    Write-Fixture '.grok\sessions\three\usage.json' '{"updatedAt":"2025-12-31T12:00:00","session":{"inputTokens":100,"outputTokens":8,"modelCalls":1}}'
    $g = (Get-Sample).agents | Where-Object { $_.name -eq 'Grok' }
    Assert-Usage ($g.todayTotalTok -eq 255 -and $g.todayCalls -eq 5 -and $g.todayCacheTok -eq 210) 'Grok turns and completed updates fallback without stream duplicates'
    Assert-Usage ($g.monthTotalTok -eq 255 -and $g.yearTotalTok -eq 360 -and $g.totalTok -eq 468) 'Grok month, year and session-only fallback'
    $cp = '{"type":"session.usage_record","timestamp":"2026-12-26T11:00:00","data":{"usage":{"accounting":{"usageId":"u1"},"inputTokens":100,"cacheReadTokens":70,"cacheWriteTokens":29,"outputTokens":20,"reasoningTokens":5}}}'
    Write-Fixture '.copilot\session-state\a\events.jsonl' @($cp,$cp,$cp.Replace('session.usage_record','session.shutdown'))
    Write-Fixture '.gemini\antigravity\brain\x\transcript.jsonl' @(
        '{"type":"USER_INPUT","created_at":"2026-12-26T11:00:00"}',
        '{"type":"PLANNER_RESPONSE","created_at":"2026-12-26T11:00:00","input_tokens":1000000,"cache_read_tokens":2000000,"output_tokens":500000}')
    $s = Get-Sample
    $a = $s.agents[0]; $c = $s.agents[3]
    Assert-Usage ($a.todayCny -eq 60.9 -and $a.todayTotalTok -eq 3500000 -and $a.todayUserMsgs -eq 1) 'Antigravity fresh input plus separate cache and pricing'
    Assert-Usage ($c.todayTotalTok -eq 120 -and $c.todayCacheTok -eq 70 -and $c.todayCalls -eq 1) 'Copilot usage IDs, cache included once'
    Assert-Usage ($s.todayTotalTok -eq 3500617 -and $s.todayCalls -eq 9 -and $s.totalTok -eq 3500950) 'Totals match all four agents'
    $free = & $scan -ProfileRoot $dir -Now $now.AddDays(1) -Cache $cache -Pricing @{inputUsdPerM=0;cacheUsdPerM=0;outputUsdPerM=0}
    Assert-Usage ($free.todayTotalTok -eq 0 -and $free.totalCny -eq 0 -and $free.totalTok -eq $s.totalTok) 'Midnight and zero-rate repricing on warm cache'
    Write-Fixture '.codex\archived_sessions\rollout-b.jsonl' @($last,$last.Replace('"input_tokens":10','"input_tokens":25'))
    Assert-Usage ((Get-Sample).totalTok -eq ($s.totalTok+27)) 'Changed file refresh'
    $worker = [PowerShell]::Create()
    try {
        foreach ($round in 1,2) {
            $worker.Commands.Clear()
            [void]$worker.AddCommand($scan).AddParameter('ProfileRoot',$dir).AddParameter('Now',$now).AddParameter('Cache',$cache)
            $handle = $worker.BeginInvoke()
            $obj = $worker.EndInvoke($handle)[0]
            $json = $obj | ConvertTo-Json -Depth 5 -Compress
            Assert-Usage (!$worker.HadErrors -and ($json|ConvertFrom-Json).agents[1].todayTotalTok -eq 269) "Dashboard worker JSON round $round"
        }
    } finally { $worker.Dispose() }
    Write-Host "PowerShell $($PSVersionTable.PSVersion) tests passed"
} finally {
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
