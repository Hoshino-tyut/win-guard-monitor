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
    Assert-Usage (!$empty.available -and $empty.totalTok -eq 0 -and $empty.agents.Count -eq 7) 'Empty installation'

    # Use a separate profile for the same model on two agents, spanning local midnight.
    $weekRoot = Join-Path $dir 'week'
    $weekCache = @{}
    $start = $now.Date.AddDays(-6)
    Write-Fixture 'week\.gemini\antigravity\brain\a\transcript.jsonl' @(
        '{"type":"PLANNER_RESPONSE","created_at":"@","model":"Shared-Model","input_tokens":100000}'.Replace('@',$start.AddSeconds(-1).ToUniversalTime().ToString('o')),
        '{"type":"PLANNER_RESPONSE","created_at":"@","model":"Shared-Model","input_tokens":1000000,"cache_read_tokens":2000000,"cache_write_tokens":500000,"output_tokens":100000}'.Replace('@',$start.ToUniversalTime().ToString('o'))
    )
    Write-Fixture 'week\.grok\sessions\b\usage.json' '{"turns":[{"turnNumber":1,"endedAt":"2026-12-26T10:00:00","primaryModelId":"shared-model","inputTokens":1000000,"cachedReadTokens":500000,"cacheCreationTokens":250000,"outputTokens":125000,"modelCalls":2}]}'
    $week = & $scan -ProfileRoot $weekRoot -Now $now -Cache $weekCache
    Assert-Usage ($week.todayTotalTok -eq 1125000 -and $week.recent7dTotalTok -eq 4725000 -and
        $week.monthTotalTok -eq 4825000 -and $week.yearTotalTok -eq 4825000 -and $week.totalTok -eq 4825000) 'recent7d starts at local midnight on day -6, keeps day -7 in month/year/total'
    $sharedAgents = @($week.agents | Where-Object { $_.available })
    $sharedModels = @($sharedAgents.models | Where-Object { $_.name -eq 'shared-model' })
    Assert-Usage ($sharedModels.Count -eq 2 -and $sharedModels[0].recent7dTotalTok -eq 3600000 -and
        $sharedModels[1].recent7dTotalTok -eq 1125000) 'recent7d shared model retains separate Antigravity and Grok usage'
    $expected = @{InTok=4500000; CacheTok=2500000; CacheWriteTok=750000; OutTok=225000; TotalTok=4725000
                  Calls=3; UserMsgs=1; Convs=2; Usd=7.2; Cny=52.2}
    foreach ($key in $expected.Keys) {
        $field = 'recent7d' + $key
        if ($week.$field -ne $expected[$key] -or $empty.$field -ne 0) { throw "FAIL summary $field" }
        foreach ($agent in $week.agents) {
            $modelValue = if ($agent.available) { $agent.models[0].$field } else { 0 }
            if ($null -eq $agent.$field -or $agent.$field -ne $modelValue) { throw "FAIL $($agent.name) $field" }
        }
        if (([decimal]$sharedModels[0].$field + [decimal]$sharedModels[1].$field) -ne $expected[$key]) { throw "FAIL model sum $field" }
    }
    Write-Host 'PASS recent7d counters and prices match across summary, agents and models'
    $tomorrow = & $scan -ProfileRoot $weekRoot -Now $now.AddDays(1) -Cache $weekCache
    Assert-Usage ($tomorrow.recent7dTotalTok -eq 1125000 -and $tomorrow.agents[0].models[0].recent7dTotalTok -eq 0 -and
        $tomorrow.totalTok -eq $week.totalTok) 'recent7d rolls forward on warm cache without changing lifetime totals'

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
            $json = $obj | ConvertTo-Json -Depth 6 -Compress
            Assert-Usage (!$worker.HadErrors -and ($json|ConvertFrom-Json).agents[1].todayTotalTok -eq 269) "Dashboard worker JSON round $round"
        }
    } finally { $worker.Dispose() }

    # --- Per-model pricing, native log costs, cache writes, long-context & overrides ---
    $dir2 = Join-Path ([IO.Path]::GetTempPath()) ('usage-model-test-' + [guid]::NewGuid())
    $cache2 = @{}
    function Write-Fixture2($Path,$Lines) {
        $file = Join-Path $dir2 $Path
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
        [IO.File]::WriteAllLines($file,[string[]]$Lines,[Text.UTF8Encoding]::new($false))
    }
    try {
        # 1. Antigravity: gemini-4-neon-medium ($3/$0.15/$15), claude-opus-5-5-high ($4/$0.20/$5/$20), and unknown model (fallback)
        Write-Fixture2 '.gemini\antigravity\brain\s1\transcript.jsonl' @(
            '{"type":"PLANNER_RESPONSE","created_at":"2026-12-26T10:00:00","model":"gemini-4-neon-medium","input_tokens":1000000,"cache_read_tokens":2000000,"output_tokens":100000}',
            '{"type":"PLANNER_RESPONSE","created_at":"2026-12-26T10:05:00","model":"claude-opus-5-5-high","input_tokens":500000,"cache_read_tokens":1000000,"cache_write_tokens":200000,"output_tokens":100000}',
            '{"type":"PLANNER_RESPONSE","created_at":"2026-12-26T10:10:00","model":"mystery-model-x","input_tokens":1000000,"cache_read_tokens":0,"output_tokens":0}'
        )
        # 2. Codex: gpt-6.3-astra standard (<=272K: $8/$0.4/$40) + long-context (>272K: $16/$0.8/$60)
        $ctx = '{"timestamp":"2026-12-26T10:00:00Z","type":"turn_context","payload":{"model":"gpt-6.3-astra"}}'
        $cxStd = '{"timestamp":"2026-12-26T10:01:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100000,"cached_input_tokens":50000,"output_tokens":10000},"last_token_usage":{"input_tokens":100000,"cached_input_tokens":50000,"output_tokens":10000}}}}'
        $cxLong = '{"timestamp":"2026-12-26T10:02:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":400000,"cached_input_tokens":250000,"output_tokens":20000},"last_token_usage":{"input_tokens":300000,"cached_input_tokens":200000,"output_tokens":10000}}}}'
        Write-Fixture2 '.codex\sessions\rollout-11111111-2222-3333-4444-555555555555.jsonl' @($ctx, $cxStd, $cxLong)
        # 3. Grok: native costUsdTicks ($1.057796) + multi-model breakdown
        $gkDoc = '{"updatedAt":"2026-12-26T10:00:00","turns":[{"turnNumber":1,"endedAt":"2026-12-26T10:00:00","primaryModelId":"grok-4.7-build","inputTokens":1530229,"cachedReadTokens":1444736,"cacheCreationTokens":0,"outputTokens":27407,"modelCalls":26,"costUsdTicks":10577960000,"modelUsage":{"grok-4.7-build":{"inputTokens":1530229,"cachedReadTokens":1444736,"cacheCreationTokens":0,"outputTokens":27407,"modelCalls":26,"costUsdTicks":10577960000}}}]}'
        Write-Fixture2 '.grok\sessions\g1\usage.json' $gkDoc
        # 4. Copilot: native totalNanoAiu (1e11 = $1) + cacheWriteTokens inside inputTokens
        $cpNative = '{"type":"session.usage_record","timestamp":"2026-12-26T10:00:00","data":{"usage":{"accounting":{"usageId":"cp1"},"model":"gpt-6-luna","inputTokens":18178,"cacheReadTokens":17232,"cacheWriteTokens":943,"outputTokens":149,"copilotUsage":{"totalNanoAiu":36499500}}}}'
        Write-Fixture2 '.copilot\session-state\c1\events.jsonl' @($cpNative)
        # 5. MiniMax: fresh input separated from cacheRead/cacheWrite, cost.total=0 falls through to catalog
        $msTs = ([datetimeoffset]$now).ToUnixTimeMilliseconds()
        $mmUser = '{"message_id":"u1","message":{"role":"user","timestamp":' + $msTs + '}}'
        $mmM4   = '{"message_id":"m1","message":{"role":"assistant","model":"MiniMax-M4","timestamp":' + $msTs + ',"usage":{"input":1000000,"output":100000,"cacheRead":2000000,"cacheWrite":0,"totalTokens":3100000,"cost":{"total":0}}}}'
        $mmDs   = '{"message_id":"m2","message":{"role":"assistant","model":"DeepSeek-Flash","timestamp":' + $msTs + ',"usage":{"input":1000000,"output":500000,"cacheRead":1000000,"cacheWrite":0,"totalTokens":2500000,"cost":{"total":0}}}}'
        Write-Fixture2 '.minimax\v2\sessions\2026\12\26\s1\messages.jsonl' @($mmUser, $mmM4, $mmM4, $mmDs)
        # 6. Open Design: amr (deepseek-v4.1-flash) counted with thought_tokens; delegated codex run skipped
        $odAmr = @(
            '{"id":1,"event":"start","data":{"agentId":"amr","streamFormat":"acp-json-rpc"}}',
            ('{"id":2,"event":"agent","data":{"type":"status","label":"model","model":"deepseek-v4.1-flash"},"timestamp":' + $msTs + '}'),
            ('{"id":3,"event":"agent","data":{"type":"usage","usage":{"input_tokens":100000,"output_tokens":50000,"cached_read_tokens":200000,"thought_tokens":50000,"total_tokens":400000}},"timestamp":' + $msTs + '}')
        )
        $odCodex = @(
            '{"id":1,"event":"start","data":{"agentId":"codex","streamFormat":"codex-app-server"}}',
            ('{"id":2,"event":"agent","data":{"type":"usage","usage":{"input_tokens":500000,"output_tokens":10000,"cached_read_tokens":100000,"total_tokens":510000},"usageScope":"sessionCumulative"},"timestamp":' + $msTs + '}')
        )
        Write-Fixture2 'AppData\Roaming\Open Design\namespaces\release-stable-win\data\runs\r-amr\events.jsonl' $odAmr
        Write-Fixture2 'AppData\Roaming\Open Design\namespaces\release-stable-win\data\runs\r-codex\events.jsonl' $odCodex

        # 7. DSH .zstd: multi-frame concatenated zstd (like real DSH append logs) with both opendesign & deepseek-account
        $dshPath = Join-Path $dir2 '.dsh\sessions\mix\session-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.zstd'
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dshPath))
        $dshFrame1 = @(
            ('{"type":"model/selection","seq":1,"time":' + $msTs + ',"data":{"model":"deepseek-v4.1-flash-1214","provider":"opendesign"}}'),
            ('{"type":"user/message","seq":2,"time":' + $msTs + ',"data":{}}'),
            ('{"type":"assistant/message","seq":3,"time":' + $msTs + ',"data":{"usage":{"inputTokens":100000,"cacheReadTokens":1000000,"outputTokens":100000,"totalTokens":1200000}}}')
        ) -join "`n"
        $dshFrame2 = @(
            ('{"type":"model/selection","seq":4,"time":' + $msTs + ',"data":{"model":"deepseek-v4-pro","provider":"deepseek-account"}}'),
            ('{"type":"assistant/message","seq":5,"time":' + $msTs + ',"data":{"usage":{"inputTokens":1000000,"cacheReadTokens":1000000,"outputTokens":500000,"totalTokens":2500000}}}')
        ) -join "`n"
        $f1Tmp = Join-Path $dir2 'dsh-f1.jsonl'
        $f2Tmp = Join-Path $dir2 'dsh-f2.jsonl'
        [IO.File]::WriteAllText($f1Tmp, $dshFrame1 + "`n", [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText($f2Tmp, $dshFrame2 + "`n", [Text.UTF8Encoding]::new($false))
        & node -e "const fs=require('fs'),z=require('zlib');fs.writeFileSync(process.argv[3],Buffer.concat([z.zstdCompressSync(fs.readFileSync(process.argv[1])),z.zstdCompressSync(fs.readFileSync(process.argv[2]))]))" $f1Tmp $f2Tmp $dshPath
        Remove-Item $f1Tmp, $f2Tmp -Force

        $mRes = & $scan -ProfileRoot $dir2 -Now $now -Cache $cache2
        $ag = $mRes.agents | Where-Object { $_.name -eq 'Antigravity' }
        $cx = $mRes.agents | Where-Object { $_.name -eq 'Codex' }
        $gk = $mRes.agents | Where-Object { $_.name -eq 'Grok' }
        $cp = $mRes.agents | Where-Object { $_.name -eq 'Copilot' }
        $mm = $mRes.agents | Where-Object { $_.name -eq 'MiniMax' }
        $od = $mRes.agents | Where-Object { $_.name -eq 'Open Design' }
        $dh = $mRes.agents | Where-Object { $_.name -eq 'DeepSeek Harness' }

        # Antigravity expected USD:
        # neon-medium: 1M*3 + 2M*0.15 + 0.1M*15 = 3 + 0.3 + 1.5 = $4.80
        # opus-5-5-high: 0.5M*4 + 1M*0.2 + 0.2M*5 + 0.1M*20 = 2 + 0.2 + 1 + 2 = $5.20
        # mystery-model-x (fallback $2/$0.2/$12): 1M*2 = $2.00
        $mNeon = $ag.models | Where-Object { $_.name -eq 'gemini-4-neon-medium' }
        $mOpus = $ag.models | Where-Object { $_.name -eq 'claude-opus-5-5-high' }
        $mUnk  = $ag.models | Where-Object { $_.name -eq 'mystery-model-x' }
        Assert-Usage ($mNeon.todayUsd -eq 4.8 -and $mNeon.pricingSource -eq 'catalog') 'Antigravity prefix catalog pricing (gemini-4-neon-medium)'
        Assert-Usage ($mOpus.todayUsd -eq 5.2 -and $mOpus.todayCacheWriteTok -eq 200000 -and $mOpus.pricingSource -eq 'catalog') 'Antigravity cache write pricing (claude-opus-5-5-high)'
        Assert-Usage ($mUnk.todayUsd -eq 2.0 -and $mUnk.pricingSource -eq 'fallback') 'Unknown model falls back to user default rate'

        # Codex expected USD:
        # std: fresh=50K*$8 + cache=50K*$0.4 + out=10K*$40 = 0.40 + 0.02 + 0.40 = $0.82
        # long (>272K): delta in=300K, cache=200K => fresh=100K*$16 + cache=200K*$0.8 + out=10K*$60 = 1.60 + 0.16 + 0.60 = $2.36
        # total = $3.18
        Assert-Usage ($cx.todayUsd -eq 3.18 -and $cx.models.Count -eq 1 -and $cx.models[0].name -eq 'gpt-6.3-astra') 'Codex turn_context model and >272K long-context tier'

        # Grok native ticks: 10577960000 / 1e10 = $1.0578
        Assert-Usage ($gk.todayUsd -eq 1.0578 -and $gk.models[0].pricingSource -eq 'native' -and $gk.models[0].name -eq 'grok-4.7-build') 'Grok native costUsdTicks pricing'

        # Copilot native nanoAiu: 36499500 / 1e11 = $0.000364995 -> rounded 4 decimals = 0.0004
        Assert-Usage ($cp.todayUsd -eq 0.0004 -and $cp.todayCacheWriteTok -eq 943 -and $cp.models[0].pricingSource -eq 'native' -and $cp.models[0].name -eq 'gpt-6-luna') 'Copilot native totalNanoAiu and cacheWriteTokens'

        # MiniMax expected USD:
        # MiniMax-M4: 1M*0.8 + 2M*0.05 + 0.1M*3.1 = 0.8 + 0.1 + 0.31 = $1.21
        # DeepSeek-Flash: 1M*0.3 + 1M*0.006 + 0.5M*1.2 = 0.3 + 0.006 + 0.6 = $0.906
        # total = $2.116, totalTok = 3100000 + 2500000 = 5600000, userMsgs = 1, calls = 2 (deduped m1)
        Assert-Usage ($mm.todayUsd -eq 2.116 -and $mm.todayTotalTok -eq 5600000 -and $mm.todayCalls -eq 2 -and $mm.todayUserMsgs -eq 1 -and $mm.models.Count -eq 2) 'MiniMax messages.jsonl deduplication and catalog pricing'

        # Open Design expected USD (amr + DSH opendesign routed together; delegated codex skipped):
        # amr deepseek-v4.1-flash: 0.1M*0.3 + 0.2M*0.006 + 0.1M*1.2 = $0.1512 (400,000 tok)
        # dsh opendesign deepseek-v4.1-flash-1214: 0.1M*0.3 + 1M*0.006 + 0.1M*1.2 = 0.03 + 0.006 + 0.12 = $0.156 (1,200,000 tok)
        # combined = $0.3072, totalTok = 1,600,000, calls = 2, models = 2
        Assert-Usage ($od.todayUsd -eq 0.3072 -and $od.todayTotalTok -eq 1600000 -and $od.todayCalls -eq 2 -and $od.models.Count -eq 2) 'Open Design combines desktop amr with DSH opendesign zstd and skips codex'

        # DeepSeek Harness expected USD (deepseek-v4-pro: $1.32 / $0.044 / $3.96):
        # 1M*1.32 + 1M*0.044 + 0.5M*3.96 = 1.32 + 0.044 + 1.98 = $3.344
        Assert-Usage ($dh.todayUsd -eq 3.344 -and $dh.todayTotalTok -eq 2500000 -and $dh.todayCalls -eq 1 -and $dh.models[0].name -eq 'deepseek-v4-pro') 'DeepSeek Harness zstd routes deepseek-account and prices deepseek-v4-pro'

        # User modelOverrides takes precedence over BOTH catalog and native on warm cache
        $ovPricing = @{
            inputUsdPerM = 2.0; cacheUsdPerM = 0.2; outputUsdPerM = 12.0; usdToCny = 7.0
            modelOverrides = @{
                'gpt-6-luna' = @{ inputUsdPerM = 100.0; cacheUsdPerM = 10.0; cacheWriteUsdPerM = 100.0; outputUsdPerM = 500.0 }
                'gemini-4-neon' = @{ inputUsdPerM = 1.0; cacheUsdPerM = 0.1; cacheWriteUsdPerM = 1.0; outputUsdPerM = 5.0 }
            }
        }
        $ovRes = & $scan -ProfileRoot $dir2 -Now $now -Cache $cache2 -Pricing $ovPricing
        $ovNeon = ($ovRes.agents | Where-Object { $_.name -eq 'Antigravity' }).models | Where-Object { $_.name -eq 'gemini-4-neon-medium' }
        $ovLuna = ($ovRes.agents | Where-Object { $_.name -eq 'Copilot' }).models | Where-Object { $_.name -eq 'gpt-6-luna' }
        # neon override: 1M*1 + 2M*0.1 + 0.1M*5 = $1.70
        # luna override: fresh=(18178-17232-943)=3*100 + 17232*10 + 943*100 + 149*500 = (300 + 172320 + 94300 + 74500)/1e6 = $0.34142 -> 0.3414
        Assert-Usage ($ovNeon.todayUsd -eq 1.7 -and $ovNeon.pricingSource -eq 'override') 'User prefix modelOverride beats catalog on warm cache'
        Assert-Usage ($ovLuna.todayUsd -eq 0.3414 -and $ovLuna.pricingSource -eq 'override') 'User exact modelOverride beats native cost and preserves freshIn=In-CacheR-CacheW'

        # Verify single-model agents serialize models as JSON array (not scalar)
        $jsonCheck = $mRes | ConvertTo-Json -Depth 6 -Compress
        Assert-Usage ($jsonCheck -match '"name":"Codex".*?"models":\[\{' -or $jsonCheck -match '"models":\[\{"[^"]+":"gpt-6\.3-astra"') 'Single-model agent serializes models as JSON array'
    } finally {
        if (Test-Path -LiteralPath $dir2) { Remove-Item -LiteralPath $dir2 -Recurse -Force }
    }
    Write-Host "PowerShell $($PSVersionTable.PSVersion) tests passed"
} finally {
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
