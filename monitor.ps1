param(
    [switch]$Once,
    [string]$ConfigPath = (Join-Path $PSScriptRoot "config.json")
)

$ErrorActionPreference = "Stop"
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

$DataDir = Join-Path $PSScriptRoot "data"
if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }

$ApiKeysPath   = Join-Path $DataDir "api_keys.json"
$TokenCfgPath  = Join-Path $DataDir "token_pricing.json"
$WidgetPosPath = Join-Path $DataDir "widget_pos.json"
$LogFilePath   = Join-Path $DataDir "disconnect_logs.jsonl"
$DashboardPath = Join-Path $PSScriptRoot "dashboard.html"

function Classify-NetError([string]$ErrMsg, [string]$ProxyUri) {
    $m = if ($ErrMsg) { $ErrMsg } else { "" }
    # Check if local proxy port itself is unreachable
    if ($ProxyUri -match 'http://([^:]+):(\d+)') {
        $pHost = $Matches[1]; $pPort = [int]$Matches[2]
        $tcp = $null; $pAlive = $false
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $iar = $tcp.BeginConnect($pHost, $pPort, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(250, $false) -and $tcp.Connected) { $tcp.EndConnect($iar); $pAlive = $true }
        } catch {} finally { if ($tcp) { $tcp.Dispose() } }
        if (-not $pAlive) {
            return @{ code = "PROXY_DOWN"; reason = "本地代理端口 ($pHost`:$pPort) 无响应"; explain = "本地代理软件（如 Clash）可能已关闭、崩溃或端口被修改，请检查代理软件是否正在运行。" }
        }
    }
    if ($m -match 'sorry|风控|非 204') {
        return @{ code = "GOOGLE_BLOCKED"; reason = "Google 拦截/风控验证或异常跳转"; explain = "Google 未返回正常的 204 状态码，可能是当前出口 IP 触发了 Google 人机验证（/sorry）或流量被劫持。" }
    }
    if ($m -match 'HTTP\s*(\d{3})' -or $m -match '\((\d{3})\)') {
        $hc = $Matches[1]
        $exp = switch ($hc) {
            "403" { "目标服务器拒绝访问（403），可能是当前出口 IP 被目标站点风控拦截。" }
            "407" { "本地代理需要账号密码认证（407），请检查代理客户端认证设置。" }
            "429" { "请求过于频繁被限流（429），建议适当调大检测间隔或更换节点。" }
            "500" { "代理上游或目标服务器内部错误（500）。" }
            "502" { "网关错误（502 Bad Gateway），代理节点到目标网站之间链路异常。" }
            "503" { "服务暂时不可用（503），代理节点可能过载或正在重启。" }
            "504" { "网关超时（504 Gateway Timeout），代理节点转发请求超时。" }
            default { "目标服务器返回异常状态码 HTTP $hc。" }
        }
        return @{ code = "HTTP_$hc"; reason = "HTTP $hc 异常响应"; explain = $exp }
    }
    if ($m -match '超时|timed?\s*out|Timeout') {
        return @{ code = "TIMEOUT"; reason = "代理节点请求超时"; explain = "请求在设定时间内未收到回复，通常是当前代理节点拥堵、高丢包、线路断流或本机断网。" }
    }
    if ($m -match 'SSL|TLS|安全通道|trust|certificate|handshake') {
        return @{ code = "TLS_ERROR"; reason = "SSL/TLS 加密握手失败"; explain = "HTTPS 握手中断，常见于节点被干扰阻断、代理协议异常或系统时间不准确。" }
    }
    if ($m -match '解析|resolve|NameResolutionFailure|DNS') {
        return @{ code = "DNS_ERROR"; reason = "DNS 域名解析失败"; explain = "无法解析目标域名，请检查本机网络连接或代理软件的 DNS 配置。" }
    }
    if ($m -match '重置|关闭|reset|closed|aborted|强制关闭') {
        return @{ code = "NET_RESET"; reason = "网络连接被中途重置"; explain = "TCP 连接被对端或中间网络强制断开，常见于切换节点、热点波动或防火墙干扰。" }
    }
    if ($m -match '无法连接|refused|unreachable|ConnectFailure') {
        return @{ code = "CONN_FAIL"; reason = "无法建立网络连接"; explain = "无法连接到代理端口或远程服务器，请检查本机 Wi-Fi/热点和代理客户端状态。" }
    }
    return @{ code = "NET_ERROR"; reason = "网络连通异常"; explain = "发生未分类网络错误，请查看右侧原始报错详情。" }
}

function Load-Logs {
    $list = New-Object System.Collections.ArrayList
    if (Test-Path $LogFilePath) {
        try {
            $lines = Get-Content -Path $LogFilePath -Tail 500 -Encoding UTF8 -ErrorAction SilentlyContinue
            foreach ($l in $lines) {
                if (-not [string]::IsNullOrWhiteSpace($l)) {
                    try { [void]$list.Add(($l | ConvertFrom-Json)) } catch {}
                }
            }
        } catch {}
    }
    return ,$list
}

function Load-Config {
    if (-not (Test-Path $ConfigPath)) { throw "Config not found: $ConfigPath" }
    return ((Get-Content -Path $ConfigPath -Raw -Encoding UTF8) | ConvertFrom-Json)
}

function Mask-Key([string]$k) {
    if ([string]::IsNullOrWhiteSpace($k)) { return "" }
    if ($k.Length -le 8) { return "****" }
    return $k.Substring(0, 4) + "****" + $k.Substring($k.Length - 4)
}

function Load-ApiEntries {
    $list = New-Object System.Collections.ArrayList
    if (Test-Path $ApiKeysPath) {
        try {
            $raw = Get-Content -Path $ApiKeysPath -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $p = $raw | ConvertFrom-Json
                if ($p -is [System.Array]) { foreach ($x in $p) { [void]$list.Add($x) } }
                elseif ($null -ne $p) { [void]$list.Add($p) }
            }
        } catch {}
    }
    return ,$list
}

function Save-ApiEntries($list) {
    $arr = @($list)
    $json = if ($arr.Count -eq 0) { "[]" } elseif ($arr.Count -eq 1) { "[" + ($arr[0] | ConvertTo-Json -Depth 4 -Compress) + "]" } else { ($arr | ConvertTo-Json -Depth 4 -Compress) }
    Set-Content -Path $ApiKeysPath -Value $json -Encoding UTF8
}

function Load-TokenPricing {
    $def = [PSCustomObject]@{
        inputUsdPerM      = 2.0
        cacheUsdPerM      = 0.2
        cacheWriteUsdPerM = 2.0
        outputUsdPerM     = 12.0
        usdToCny          = 7.25
        modelOverrides    = [PSCustomObject]@{}
    }
    if (Test-Path $TokenCfgPath) {
        try {
            $raw = Get-Content -Path $TokenCfgPath -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $doc = $raw | ConvertFrom-Json
                if ($null -ne $doc.inputUsdPerM)      { $def.inputUsdPerM = [double]$doc.inputUsdPerM }
                if ($null -ne $doc.cacheUsdPerM)      { $def.cacheUsdPerM = [double]$doc.cacheUsdPerM }
                if ($null -ne $doc.cacheWriteUsdPerM) { $def.cacheWriteUsdPerM = [double]$doc.cacheWriteUsdPerM }
                else { $def.cacheWriteUsdPerM = $def.inputUsdPerM }
                if ($null -ne $doc.outputUsdPerM)     { $def.outputUsdPerM = [double]$doc.outputUsdPerM }
                if ($null -ne $doc.usdToCny -and [double]$doc.usdToCny -gt 0) { $def.usdToCny = [double]$doc.usdToCny }
                if ($null -ne $doc.modelOverrides)    { $def.modelOverrides = $doc.modelOverrides }
                return $def
            }
        } catch {}
    }
    return $def
}

function Resolve-ProxyUri($Config) {
    $h = if ($Config.proxyHost) { $Config.proxyHost } else { "127.0.0.1" }
    if ([int]$Config.proxyPort -gt 0) { return "http://${h}:$($Config.proxyPort)" }

    # 1. Follow Windows System Proxy first (matches real browser behavior!)
    try {
        $reg = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
        if ($reg -and [int]$reg.ProxyEnable -eq 1 -and -not [string]::IsNullOrWhiteSpace($reg.ProxyServer)) {
            $ps = [string]$reg.ProxyServer
            if ($ps -match 'https?=([^;]+)') { $ps = $Matches[1] }
            elseif ($ps -match '^([^;=]+)$') { $ps = $Matches[1] }
            if ($ps -and $ps -notmatch '^https?://') { $ps = "http://$ps" }
            if ($ps) { return $ps }
        }
    } catch {}

    # 2. If System Proxy is OFF, check if a TUN adapter (Clash Meta / Mihomo / Sing-box) is active -> use direct (system routing)
    try {
        $tun = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and ($_.Name -match 'Meta|Clash|Mihomo|Sing|TUN|Wintun' -or $_.InterfaceDescription -match 'Wintun|Meta Tunnel|Clash') } | Select-Object -First 1
        if ($tun) { return "" }
    } catch {}

    # 3. Otherwise stay Direct so it matches browser (if browser can't reach Google, robot turns RED immediately!)
    return ""
}

$googleProbeBlock = {
    param($Url, $ProxyUri, $TimeoutMs)
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $ok = $false; $ms = -1; $err = ""
    $resp = $null
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = "GET"
        $req.Timeout = [int]$TimeoutMs
        $req.ReadWriteTimeout = [int]$TimeoutMs
        $req.AllowAutoRedirect = $false
        $req.KeepAlive = $false
        $req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
        if ($ProxyUri) {
            $req.Proxy = New-Object System.Net.WebProxy($ProxyUri)
        } else {
            # Explicitly bypass stale proxies when System Proxy is OFF
            $req.Proxy = [System.Net.GlobalProxySelection]::GetEmptyWebProxy()
        }
        $resp = $req.GetResponse()
        $sw.Stop()
        $code = [int]$resp.StatusCode
        $expect204 = ($Url -match 'generate_204')
        if ($expect204) {
            if ($code -eq 204) {
                $ok = $true; $ms = [int]$sw.ElapsedMilliseconds
            } else {
                $loc = [string]$resp.Headers["Location"]
                $err = if ($loc -match 'sorry') { "HTTP $code (Google 触发风控验证 /sorry)" } else { "HTTP $code (非 204 响应，可能被劫持或拦截 $loc)" }
            }
        } elseif ($code -ge 200 -and $code -lt 300) {
            $ok = $true; $ms = [int]$sw.ElapsedMilliseconds
        } else {
            $err = "HTTP $code"
        }
    } catch {
        $err = $_.Exception.Message
    } finally { if ($resp) { $resp.Dispose() } }
    return [PSCustomObject]@{ ts = (Get-Date).ToString("HH:mm:ss"); ok = $ok; ms = $ms; err = $err }
}

$ipPurityBlock = {
    param($ProxyUri)
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $info = [PSCustomObject]@{
        ok            = $false
        ip            = ""
        country       = ""
        countryCode   = ""
        region        = ""
        city          = ""
        district      = ""
        town          = ""
        road          = ""
        zip           = ""
        lat           = $null
        lon           = $null
        timezone      = ""
        rdns          = ""
        fullLocation  = ""
        detailAddress = ""
        isp           = ""
        org           = ""
        asn           = ""
        ipType        = "未知"
        isNative      = $null
        humanPct      = $null
        isProxy       = $false
        isHosting     = $false
        isMobile      = $false
        riskScore     = -1
        riskSource    = "ip.xbuding.com"
        purityLabel   = "检测中"
        purityLevel   = "info"
        checkedAt     = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        error         = ""
    }

    function Fetch-Json($u, $pUri) {
        $r = $null
        try {
            $req = [System.Net.HttpWebRequest]::Create($u)
            $req.Method = "GET"; $req.Timeout = 9000; $req.UserAgent = "NetApiMonitor/1.0"
            if ($pUri) { $req.Proxy = New-Object System.Net.WebProxy($pUri) }
            $r = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($r.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $txt = $sr.ReadToEnd(); $sr.Close()
            return ($txt | ConvertFrom-Json)
        } finally { if ($r) { $r.Dispose() } }
    }

    # Step 1: Fast exit IP + Chinese district/town & coordinates from ip-api.com (with ipify fallback)
    try {
        $d1 = Fetch-Json "http://ip-api.com/json/?fields=status,country,countryCode,regionName,city,district,zip,lat,lon,timezone,isp,org,as,mobile,proxy,hosting,query&lang=zh-CN" $ProxyUri
        if ($d1 -and $d1.status -eq "success") {
            $info.ok          = $true
            $info.ip          = [string]$d1.query
            $info.country     = [string]$d1.country
            $info.countryCode = [string]$d1.countryCode
            $info.region      = [string]$d1.regionName
            $info.city        = [string]$d1.city
            $info.district    = [string]$d1.district
            $info.zip         = [string]$d1.zip
            if ($null -ne $d1.lat) { $info.lat = [Math]::Round([double]$d1.lat, 5) }
            if ($null -ne $d1.lon) { $info.lon = [Math]::Round([double]$d1.lon, 5) }
            if ($d1.timezone) { $info.timezone = [string]$d1.timezone }
            $info.isp         = [string]$d1.isp
            $info.org         = [string]$d1.org
            $info.asn         = [string]$d1.as
            $info.isProxy     = [bool]$d1.proxy
            $info.isHosting   = [bool]$d1.hosting
            $info.isMobile    = [bool]$d1.mobile
        }
    } catch {
        $info.error = $_.Exception.Message
    }

    if (-not $info.ok) {
        try {
            $ipf = Fetch-Json "https://api.ipify.org?format=json" $ProxyUri
            if ($ipf -and $ipf.ip) { $info.ok = $true; $info.ip = [string]$ipf.ip; $info.error = "" }
        } catch {}
    }

    # Step 2: Primary multi-source purity report from ip.xbuding.com
    if ($info.ok -and $info.ip) {
        $xbOk = $false
        try {
            $xb = Fetch-Json "https://ip.xbuding.com/api/ip/$($info.ip)" $ProxyUri
            if ($xb -and $xb.ok -and $xb.report) {
                $rep = $xb.report
                $xbOk = $true
                if ($null -ne $rep.riskScore) { $info.riskScore = [int]$rep.riskScore }
                if ($null -ne $rep.isNative)  { $info.isNative  = [bool]$rep.isNative }
                if ($rep.botRatio -and $null -ne $rep.botRatio.humanPct) {
                    $info.humanPct = [Math]::Round([double]$rep.botRatio.humanPct, 1)
                }
                if ($rep.asnType) { $info.ipType = [string]$rep.asnType }
                elseif ($rep.ipType) { $info.ipType = [string]$rep.ipType }
                if ([string]::IsNullOrWhiteSpace($info.country) -and $rep.countryName) { $info.country = [string]$rep.countryName }
                if ([string]::IsNullOrWhiteSpace($info.region) -and $rep.region)       { $info.region  = [string]$rep.region }
                if ([string]::IsNullOrWhiteSpace($info.city) -and $rep.city)           { $info.city    = [string]$rep.city }
                if ($null -ne $rep.lat) { $info.lat = [Math]::Round([double]$rep.lat, 5) }
                if ($null -ne $rep.lon) { $info.lon = [Math]::Round([double]$rep.lon, 5) }
                if ($rep.timezone) { $info.timezone = [string]$rep.timezone }
                if ($rep.rdns)     { $info.rdns     = [string]$rep.rdns }
                if ($rep.isp) { $info.isp = [string]$rep.isp }
                if ($rep.asn) { $info.asn = [string]$rep.asn }
                if ($rep.flags) {
                    if ($rep.flags.proxy -or $rep.flags.vpn -or $rep.flags.tor) { $info.isProxy = $true }
                    if ($rep.flags.hosting -or $rep.flags.datacenter) { $info.isHosting = $true }
                }
                # Extract finer district/city from proxycheck geoSource if ip-api district was empty
                if ([string]::IsNullOrWhiteSpace($info.district) -and $rep.geoSources) {
                    $pc = $rep.geoSources | Where-Object { $_.source -eq "proxycheck" } | Select-Object -First 1
                    if ($pc -and $pc.location) {
                        $segs = ($pc.location -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
                        if ($segs.Count -ge 3) { $info.district = $segs[$segs.Count - 1] }
                    }
                }
                $rl = [string]$rep.riskLevel
                if ($rl -eq "high" -or $info.riskScore -ge 66) {
                    $info.purityLabel = "高风险 (xbuding)"
                    $info.purityLevel = "err"
                } elseif ($rl -eq "medium" -or $info.riskScore -ge 35) {
                    $info.purityLabel = "中等风险 (xbuding)"
                    $info.purityLevel = "warn"
                } else {
                    $info.purityLabel = if ($info.isNative) { "高纯净 · 原生 IP" } else { "低风险 · 较干净" }
                    $info.purityLevel = "ok"
                }
            }
        } catch {}

        # Step 3: Reverse-geocode (lat, lon) via OSM Nominatim for town/street/postcode detail
        if ($null -ne $info.lat -and $null -ne $info.lon) {
            try {
                $nomUrl = "https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=$($info.lat)&lon=$($info.lon)&accept-language=zh-CN&zoom=16"
                $nom = Fetch-Json $nomUrl $ProxyUri
                if ($nom -and $nom.address) {
                    $ad = $nom.address
                    $dParts = New-Object System.Collections.Generic.List[string]
                    foreach ($seg in @($ad.country, $ad.state, $ad.province, $ad.county, $ad.city, $ad.city_district, $ad.suburb, $ad.town, $ad.village, $ad.quarter, $ad.neighbourhood, $ad.road)) {
                        $s = [string]$seg
                        if (-not [string]::IsNullOrWhiteSpace($s)) {
                            $clean = ($s -split '/')[0].Trim()
                            if ($clean -and -not $dParts.Contains($clean)) { $dParts.Add($clean) }
                        }
                    }
                    if ($dParts.Count -gt 0) { $info.detailAddress = ($dParts -join " · ") }
                    if ($ad.postcode -and [string]::IsNullOrWhiteSpace($info.zip)) { $info.zip = [string]$ad.postcode }
                    if ($ad.town) { $info.town = [string]$ad.town }
                    elseif ($ad.suburb) { $info.town = [string]$ad.suburb }
                    elseif ($ad.quarter) { $info.town = [string]$ad.quarter }
                    if ($ad.road) { $info.road = [string]$ad.road }
                }
            } catch {}
        }

        # Build detailed location string
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($seg in @($info.country, $info.region, $info.city, $info.district, $info.town)) {
            if (-not [string]::IsNullOrWhiteSpace($seg) -and -not $parts.Contains($seg)) { $parts.Add($seg) }
        }
        $info.fullLocation = ($parts -join " · ")
        if ([string]::IsNullOrWhiteSpace($info.detailAddress)) { $info.detailAddress = $info.fullLocation }

        if (-not $xbOk) {
            $info.riskSource = "ip-api.com (备用)"
            $info.ipType = if ($info.isMobile) { "移动网络" } elseif ($info.isHosting) { "机房 (Hosting)" } else { "住宅 (Residential)" }
            if ($info.isProxy) { $info.purityLabel = "高风险 / 代理标记"; $info.purityLevel = "err" }
            elseif ($info.isHosting) { $info.purityLabel = "较干净（云机房）"; $info.purityLevel = "ok" }
            else { $info.purityLabel = "高纯净（住宅 IP）"; $info.purityLevel = "ok" }
        }
    }
    return $info
}

function Get-LiveAgentProgress {
    $brainDir = Join-Path $env:USERPROFILE ".gemini\antigravity\brain"
    if (-not (Test-Path $brainDir)) {
        return [PSCustomObject]@{ available = $false; state = "none"; runningCount = 0; label = ""; updatedAt = "" }
    }
    try {
        $now = Get-Date
        $cut = $now.AddMinutes(-60)
        $logs = Get-ChildItem -Path $brainDir -Filter "transcript.jsonl" -Recurse -Depth 3 -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -ge $cut } | Sort-Object LastWriteTime -Descending
        if (-not $logs -or @($logs).Count -eq 0) {
            return [PSCustomObject]@{ available = $true; state = "done"; runningCount = 0; label = "全部完成"; updatedAt = "" }
        }
        $runningCount = 0
        $latestTime = ""
        foreach ($lf in $logs) {
            if (-not $latestTime) { $latestTime = $lf.LastWriteTime.ToString("HH:mm:ss") }
            $ageSec = ($now - $lf.LastWriteTime).TotalSeconds
            $tail = Get-Content -Path $lf.FullName -Tail 3 -Encoding UTF8 -ErrorAction SilentlyContinue
            $lastObj = $null
            for ($i = @($tail).Count - 1; $i -ge 0; $i--) {
                if (-not [string]::IsNullOrWhiteSpace($tail[$i])) {
                    try { $lastObj = $tail[$i] | ConvertFrom-Json; break } catch {}
                }
            }
            if ($lastObj) {
                $isRun = $false
                if ($lastObj.status -eq "RUNNING" -and $ageSec -lt 1800) { $isRun = $true }
                elseif ($lastObj.type -in @("USER_INPUT", "GENERIC", "SYSTEM_MESSAGE") -and $ageSec -lt 600) { $isRun = $true }
                elseif ($lastObj.type -eq "PLANNER_RESPONSE" -and ($lastObj.status -ne "DONE" -or ($lastObj.tool_calls -and @($lastObj.tool_calls).Count -gt 0)) -and $ageSec -lt 1800) { $isRun = $true }
                if ($isRun) { $runningCount++ }
            }
        }
        return [PSCustomObject]@{
            available    = $true
            state        = if ($runningCount -gt 0) { "running" } else { "done" }
            runningCount = $runningCount
            label        = if ($runningCount -gt 0) { "${runningCount}个进行中" } else { "全部完成" }
            updatedAt    = $latestTime
        }
    } catch {
        return [PSCustomObject]@{ available = $false; state = "none"; runningCount = 0; label = ""; updatedAt = "" }
    }
}

$cfg = Load-Config
$taskbarScript = Join-Path $PSScriptRoot 'taskbar-status.ps1'

if ($Once) {
    $pUri = Resolve-ProxyUri $cfg
    $g = & $googleProbeBlock $cfg.googleTestUrl $pUri $cfg.timeoutMs
    $sampleTime = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $ip = & $ipPurityBlock $pUri
    $oncePort = if ($cfg.webPort -gt 0) { [int]$cfg.webPort } else { 25776 }
    try { & $taskbarScript $g $ip ([bool]$pUri) $sampleTime $cfg.highLatencyMs $cfg.googleIntervalMs $cfg.timeoutMs $oncePort } catch {}
    Write-Host "Proxy: $(if($pUri){$pUri}else{'Direct'}) | Google: $(if($g.ok){"$($g.ms)ms"}else{'FAIL'}) | IP: $($ip.ip) ($($ip.fullLocation)) | Risk: $($ip.riskScore) ($($ip.purityLabel))"
    exit 0
}

$mutexName = "Global\NetApiMonitorShareableMutex"
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    Start-Process "http://127.0.0.1:$($cfg.webPort)/"
    exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$shared = [hashtable]::Synchronized(@{
    Running           = $true
    ProxyUri          = (Resolve-ProxyUri $cfg)
    GoogleHistory     = (New-Object System.Collections.ArrayList)
    GoogleSummaryJson = '{"ok":false,"ms":-1,"avgMs":-1,"minMs":-1,"maxMs":-1,"jitterMs":0,"uptimePct":0,"lossPct":0,"history":[]}'
    IpPurityJson      = '{"ok":false,"purityLabel":"正在检测 IP 纯净度...","purityLevel":"info"}'
    ApiEntries        = (Load-ApiEntries)
    Logs              = (Load-Logs)
    TokenPricing      = (Load-TokenPricing)
    TokenStatsJson    = '{}'
    AgentProgressJson = '{"available":false,"state":"none","label":"","updatedAt":""}'
    TriggerIpRefresh  = $true
    TriggerApiRefresh = $true
    TriggerTokenScan  = $true
    ApiKeysPath       = $ApiKeysPath
    TokenCfgPath      = $TokenCfgPath
    LogFilePath       = $LogFilePath
})

function Add-DisconnectLog([string]$Level, [string]$Code, [string]$Reason, [string]$Explain, [string]$RawDetail) {
    $entry = [PSCustomObject]@{
        time    = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        level   = $Level
        code    = $Code
        reason  = $Reason
        explain = $Explain
        detail  = $RawDetail
    }
    [System.Threading.Monitor]::Enter($shared.SyncRoot)
    try {
        if ($null -eq $shared.Logs) { $shared.Logs = New-Object System.Collections.ArrayList }
        [void]$shared.Logs.Add($entry)
        while ($shared.Logs.Count -gt 500) { $shared.Logs.RemoveAt(0) }
    } finally { [System.Threading.Monitor]::Exit($shared.SyncRoot) }
    try { Add-Content -Path $LogFilePath -Value ($entry | ConvertTo-Json -Compress) -Encoding UTF8 } catch {}
}

# Dust has a single writer. Neither the HTTP loop nor the tray waits for collection.
$dustScript = Join-Path $PSScriptRoot 'dust.ps1'
. $dustScript
[void](Submit-DustRequest $shared @{action='refresh'})
$dustPs = [powershell]::Create()
[void]$dustPs.AddScript({
    param($State,$ScriptFile,$Dir)
    $ErrorActionPreference = 'Stop'
    try {
        . $ScriptFile
        Invoke-DustWorker $State $Dir
    } catch {
        $State.DustFatal = $_.Exception.Message
        $State.DustBusy = $false
    }
}).AddArgument($shared).AddArgument($dustScript).AddArgument((Join-Path $DataDir 'snapshots'))
$dustHandle = $dustPs.BeginInvoke()

# Embedded HTTP Server Runspace
$webPort = if ($cfg.webPort -gt 0) { [int]$cfg.webPort } else { 25776 }
$httpPs = [powershell]::Create()
[void]$httpPs.AddScript({
    param($Shared, $Port, $DashPath, $DustScript)
    . $DustScript
    function Mask-K($k) {
        if ([string]::IsNullOrWhiteSpace($k)) { return "" }
        if ($k.Length -le 8) { return "****" }
        return $k.Substring(0, 4) + "****" + $k.Substring($k.Length - 4)
    }
    function Save-Apis($list, $path) {
        $arr = @($list)
        $json = if ($arr.Count -eq 0) { "[]" } elseif ($arr.Count -eq 1) { "[" + ($arr[0] | ConvertTo-Json -Depth 4 -Compress) + "]" } else { ($arr | ConvertTo-Json -Depth 4 -Compress) }
        Set-Content -Path $path -Value $json -Encoding UTF8
    }

    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:$Port/")
    try { $listener.Start() } catch { return }

    while ($Shared.Running -and $listener.IsListening) {
        $resp = $null
        try {
            $ctx = $listener.GetContext()
            $req = $ctx.Request
            $resp = $ctx.Response
            $path = $req.Url.AbsolutePath

            $contentType = "application/json; charset=utf-8"
            $body = ""

            if ($path -eq "/" -or $path -eq "/index.html") {
                $contentType = "text/html; charset=utf-8"
                $body = if (Test-Path $DashPath) { Get-Content -Path $DashPath -Raw -Encoding UTF8 } else { "<h1>dashboard.html not found</h1>" }
            }
            elseif ($path -eq '/api/dust') {
                $resp.Headers['Cache-Control'] = 'no-store'
                if ($req.Headers['X-Dust'] -ne '1' -or
                    ($req.Headers['Origin'] -and $req.Headers['Origin'] -ne "http://127.0.0.1:$Port")) {
                    $resp.StatusCode = 403
                    $body = '{"error":"仅限本地仪表盘"}'
                } elseif ($Shared.DustFatal) {
                    $body = @{error=$Shared.DustFatal} | ConvertTo-Json -Compress
                } elseif ($req.HttpMethod -eq 'GET') {
                    $body = if ($Shared.DustBusy) { '{"busy":true}' } else { $Shared.DustJson }
                } elseif ($req.HttpMethod -eq 'POST' -and $req.ContentLength64 -gt 0 -and $req.ContentLength64 -le 4096) {
                    $reader = [IO.StreamReader]::new($req.InputStream,[Text.Encoding]::UTF8)
                    try { $job = ConvertFrom-Json -InputObject $reader.ReadToEnd() -ErrorAction Stop }
                    finally { $reader.Dispose() }
                    if (Submit-DustRequest $Shared $job) { $body = '{"busy":true}' }
                    else { $resp.StatusCode = 409; $body = '{"error":"后台忙，请稍后重试"}' }
                } else { $resp.StatusCode = 400; $body = '{"error":"请求无效"}' }
            }
            elseif ($path -eq "/api/network") {
                $body = "{`"proxy`":`"$($Shared.ProxyUri)`",`"google`":$($Shared.GoogleSummaryJson),`"ip`":$($Shared.IpPurityJson),`"progress`":$($Shared.AgentProgressJson)}"
            }
            elseif ($path -eq "/api/ip/refresh" -and $req.HttpMethod -eq "POST") {
                $Shared.TriggerIpRefresh = $true
                $body = '{"accepted":true}'
            }
            elseif ($path -eq "/api/tokens" -and $req.HttpMethod -eq "GET") {
                $body = $Shared.TokenStatsJson
            }
            elseif ($path -eq "/api/tokens" -and $req.HttpMethod -eq "POST") {
                $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                $inObj = ($sr.ReadToEnd()) | ConvertFrom-Json
                $sr.Close()
                $inR = if ($null -ne $inObj.inputUsdPerM) { [math]::Max(0.0, [double]$inObj.inputUsdPerM) } else { 2.0 }
                $caR = if ($null -ne $inObj.cacheUsdPerM) { [math]::Max(0.0, [double]$inObj.cacheUsdPerM) } else { 0.2 }
                $cwR = if ($null -ne $inObj.cacheWriteUsdPerM) { [math]::Max(0.0, [double]$inObj.cacheWriteUsdPerM) } else { $inR }
                $ouR = if ($null -ne $inObj.outputUsdPerM) { [math]::Max(0.0, [double]$inObj.outputUsdPerM) } else { 12.0 }
                $fx  = if ($null -ne $inObj.usdToCny -and [double]$inObj.usdToCny -gt 0) { [double]$inObj.usdToCny } else { 7.25 }
                $cleanOv = [ordered]@{}
                if ($null -ne $inObj.modelOverrides -and $inObj.modelOverrides.PSObject -and $inObj.modelOverrides.PSObject.Properties) {
                    foreach ($ep in $inObj.modelOverrides.PSObject.Properties) {
                        $mk = ([string]$ep.Name).Trim().ToLowerInvariant()
                        $mv = $ep.Value
                        if (-not $mk -or $mk.Length -gt 120 -or -not $mv) { continue }
                        $mIn = if ($null -ne $mv.inputUsdPerM) { [math]::Max(0.0, [double]$mv.inputUsdPerM) } else { $inR }
                        $mCa = if ($null -ne $mv.cacheUsdPerM) { [math]::Max(0.0, [double]$mv.cacheUsdPerM) } else { $caR }
                        $mCw = if ($null -ne $mv.cacheWriteUsdPerM) { [math]::Max(0.0, [double]$mv.cacheWriteUsdPerM) } else { $mIn }
                        $mOu = if ($null -ne $mv.outputUsdPerM) { [math]::Max(0.0, [double]$mv.outputUsdPerM) } else { $ouR }
                        $cleanOv[$mk] = [ordered]@{
                            inputUsdPerM      = $mIn
                            cacheUsdPerM      = $mCa
                            cacheWriteUsdPerM = $mCw
                            outputUsdPerM     = $mOu
                        }
                    }
                }
                $newP = [PSCustomObject]@{
                    inputUsdPerM      = $inR
                    cacheUsdPerM      = $caR
                    cacheWriteUsdPerM = $cwR
                    outputUsdPerM     = $ouR
                    usdToCny          = $fx
                    modelOverrides    = [PSCustomObject]$cleanOv
                }
                [System.Threading.Monitor]::Enter($Shared.SyncRoot)
                try {
                    $Shared.TokenPricing = $newP
                    Set-Content -Path $Shared.TokenCfgPath -Value ($newP | ConvertTo-Json -Depth 5 -Compress) -Encoding UTF8
                } finally { [System.Threading.Monitor]::Exit($Shared.SyncRoot) }
                $Shared.TriggerTokenScan = $true
                $body = '{"ok":true}'
            }
            elseif ($path -eq "/api/apis" -and $req.HttpMethod -eq "GET") {
                $out = @()
                [System.Threading.Monitor]::Enter($Shared.SyncRoot)
                try {
                    if ($null -ne $Shared.ApiEntries) {
                        foreach ($a in $Shared.ApiEntries) {
                            $out += [PSCustomObject]@{
                                id          = $a.id
                                name        = $a.name
                                provider    = $a.provider
                                endpoint    = $a.endpoint
                                maskedKey   = (Mask-K $a.apiKey)
                                budget      = [double]$a.budget
                                currency    = $a.currency
                                useProxy    = [bool]$a.useProxy
                                lastBalance = if ($null -ne $a.lastBalance) { [double]$a.lastBalance } else { $null }
                                usedPct     = if ($null -ne $a.usedPct) { [double]$a.usedPct } else { 0 }
                                isAvailable = [bool]$a.isAvailable
                                lastChecked = $a.lastChecked
                                lastError   = $a.lastError
                            }
                        }
                    }
                } finally { [System.Threading.Monitor]::Exit($Shared.SyncRoot) }
                $body = if ($out.Count -eq 0) { "[]" } elseif ($out.Count -eq 1) { "[" + ($out[0] | ConvertTo-Json -Compress) + "]" } else { ($out | ConvertTo-Json -Compress) }
            }
            elseif ($path -eq "/api/apis" -and $req.HttpMethod -eq "POST") {
                $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                $inObj = ($sr.ReadToEnd()) | ConvertFrom-Json
                $sr.Close()
                [System.Threading.Monitor]::Enter($Shared.SyncRoot)
                try {
                    if ($null -eq $Shared.ApiEntries) { $Shared.ApiEntries = New-Object System.Collections.ArrayList }
                    $newItem = [PSCustomObject]@{
                        id          = [Guid]::NewGuid().ToString("N").Substring(0, 10)
                        name        = if ($inObj.name) { [string]$inObj.name } else { "API 账号" }
                        provider    = if ($inObj.provider) { [string]$inObj.provider } else { "deepseek" }
                        endpoint    = if ($inObj.endpoint) { [string]$inObj.endpoint } else { "https://api.deepseek.com/user/balance" }
                        apiKey      = [string]$inObj.apiKey
                        budget      = if ($null -ne $inObj.budget -and "$($inObj.budget)" -ne "") { [double]$inObj.budget } else { 0 }
                        currency    = if ($inObj.currency) { [string]$inObj.currency } else { "CNY" }
                        useProxy    = [bool]$inObj.useProxy
                        lastBalance = if ($null -ne $inObj.lastBalance -and "$($inObj.lastBalance)" -ne "") { [double]$inObj.lastBalance } else { $null }
                        usedPct     = 0
                        isAvailable = $true
                        lastChecked = ""
                        lastError   = ""
                    }
                    [void]$Shared.ApiEntries.Add($newItem)
                    Save-Apis $Shared.ApiEntries $Shared.ApiKeysPath
                } finally { [System.Threading.Monitor]::Exit($Shared.SyncRoot) }
                $Shared.TriggerApiRefresh = $true
                $body = '{"ok":true}'
            }
            elseif ($path -eq "/api/apis/balance" -and $req.HttpMethod -eq "POST") {
                $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                $inObj = ($sr.ReadToEnd()) | ConvertFrom-Json
                $sr.Close()
                [System.Threading.Monitor]::Enter($Shared.SyncRoot)
                try {
                    foreach ($a in $Shared.ApiEntries) {
                        if ($a.id -eq $inObj.id) {
                            $a.lastBalance = [double]$inObj.lastBalance
                            $b = [double]$a.budget
                            $a.usedPct = if ($b -gt 0) { [Math]::Min(100, [Math]::Max(0, [Math]::Round((($b - $a.lastBalance) / $b) * 100, 1))) } else { 0 }
                            break
                        }
                    }
                    Save-Apis $Shared.ApiEntries $Shared.ApiKeysPath
                } finally { [System.Threading.Monitor]::Exit($Shared.SyncRoot) }
                $body = '{"ok":true}'
            }
            elseif ($path -eq "/api/apis" -and $req.HttpMethod -eq "DELETE") {
                $delId = $req.QueryString["id"]
                [System.Threading.Monitor]::Enter($Shared.SyncRoot)
                try {
                    for ($i = $Shared.ApiEntries.Count - 1; $i -ge 0; $i--) {
                        if ($Shared.ApiEntries[$i].id -eq $delId) { $Shared.ApiEntries.RemoveAt($i) }
                    }
                    Save-Apis $Shared.ApiEntries $Shared.ApiKeysPath
                } finally { [System.Threading.Monitor]::Exit($Shared.SyncRoot) }
                $body = '{"ok":true}'
            }
            elseif ($path -eq "/api/logs" -and $req.HttpMethod -eq "GET") {
                $lvl = $req.QueryString["level"]
                $q   = $req.QueryString["q"]
                $out = @()
                [System.Threading.Monitor]::Enter($Shared.SyncRoot)
                try {
                    if ($null -ne $Shared.Logs) {
                        for ($i = $Shared.Logs.Count - 1; $i -ge 0; $i--) {
                            $item = $Shared.Logs[$i]
                            if ($lvl -and $lvl -ne "ALL" -and $item.level -ne $lvl) { continue }
                            if ($q) {
                                $hay = "$($item.time) $($item.code) $($item.reason) $($item.explain) $($item.detail)"
                                if ($hay -notlike "*$q*") { continue }
                            }
                            $out += $item
                            if ($out.Count -ge 200) { break }
                        }
                    }
                } finally { [System.Threading.Monitor]::Exit($Shared.SyncRoot) }
                $body = if ($out.Count -eq 0) { "[]" } elseif ($out.Count -eq 1) { "[" + ($out[0] | ConvertTo-Json -Compress) + "]" } else { ($out | ConvertTo-Json -Compress) }
            }
            elseif ($path -eq "/api/logs/clear" -and $req.HttpMethod -eq "POST") {
                [System.Threading.Monitor]::Enter($Shared.SyncRoot)
                try {
                    if ($null -ne $Shared.Logs) { $Shared.Logs.Clear() }
                    Set-Content -Path $Shared.LogFilePath -Value "" -Encoding UTF8
                } finally { [System.Threading.Monitor]::Exit($Shared.SyncRoot) }
                $body = '{"ok":true}'
            }
            elseif ($path -eq "/api/logs/export" -and $req.HttpMethod -eq "GET") {
                $contentType = "text/csv; charset=utf-8"
                $resp.AddHeader("Content-Disposition", "attachment; filename=disconnect-logs.csv")
                $sb = New-Object System.Text.StringBuilder
                [void]$sb.AppendLine("时间,级别,错误代码,原因,说明,原始详情")
                [System.Threading.Monitor]::Enter($Shared.SyncRoot)
                try {
                    if ($null -ne $Shared.Logs) {
                        for ($i = $Shared.Logs.Count - 1; $i -ge 0; $i--) {
                            $l = $Shared.Logs[$i]
                            $esc = { param($s) '"' + (([string]$s) -replace '"', '""') + '"' }
                            [void]$sb.AppendLine("$(& $esc $l.time),$(& $esc $l.level),$(& $esc $l.code),$(& $esc $l.reason),$(& $esc $l.explain),$(& $esc $l.detail)")
                        }
                    }
                } finally { [System.Threading.Monitor]::Exit($Shared.SyncRoot) }
                $body = $sb.ToString()
            }
            elseif ($path -eq "/api/apis/refresh" -and $req.HttpMethod -eq "POST") {
                $Shared.TriggerApiRefresh = $true
                $body = '{"accepted":true}'
            }
            else {
                $resp.StatusCode = 404
                $body = '{"error":"not found"}'
            }

            $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
            $resp.ContentType = $contentType
            $resp.ContentLength64 = $bytes.Length
            $resp.OutputStream.Write($bytes, 0, $bytes.Length)
            $resp.OutputStream.Close()
        } catch {
            if (-not $Shared.Running) { break }
            try {
                if ($resp) {
                    $eb = [System.Text.Encoding]::UTF8.GetBytes((@{ error = $_.Exception.Message } | ConvertTo-Json -Compress))
                    $resp.StatusCode = 500; $resp.ContentType = "application/json; charset=utf-8"; $resp.ContentLength64 = $eb.Length
                    $resp.OutputStream.Write($eb, 0, $eb.Length); $resp.OutputStream.Close()
                }
            } catch {}
        }
    }
    try { $listener.Stop(); $listener.Close() } catch {}
}).AddArgument($shared).AddArgument($webPort).AddArgument($DashboardPath).AddArgument($dustScript)
$httpHandle = $httpPs.BeginInvoke()

# ===== Desktop network widget (Windows PowerShell 5.1 / .NET Framework) =====
Add-Type -ReferencedAssemblies System.Drawing,System.Windows.Forms -TypeDefinition @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using System.Diagnostics;

public sealed class NetworkCard : Form {
    [DllImport("user32")] static extern bool SetProcessDpiAwarenessContext(IntPtr context);
    [DllImport("user32")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32")] static extern bool SetProcessDPIAware();
    [DllImport("user32")] static extern IntPtr MonitorFromPoint(Point p, uint flags);
    [DllImport("shcore")] static extern int GetDpiForMonitor(IntPtr monitor, int type, out uint x, out uint y);
    [DllImport("dwmapi")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    [DllImport("gdi32")] static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32")] static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
    [DllImport("gdi32")] static extern bool DeleteObject(IntPtr obj);
    [DllImport("gdi32")] static extern bool DeleteDC(IntPtr dc);
    [DllImport("user32", SetLastError=true)]
    static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr dst, ref Point pos, ref Size size,
        IntPtr src, ref Point origin, int key, ref int blend, int flags);

    public static void EnableDpi() {
        IntPtr v2 = new IntPtr(-4);
        try {
            // PowerShell hosts may have already set process awareness.
            if (SetProcessDpiAwarenessContext(v2) || SetThreadDpiAwarenessContext(v2) != IntPtr.Zero) return;
        } catch (EntryPointNotFoundException) {}
        SetProcessDPIAware();
    }

    protected override CreateParams CreateParams {
        get {
            CreateParams cp = base.CreateParams;
            cp.ExStyle |= 0x80000 | 0x80; // WS_EX_LAYERED | WS_EX_TOOLWINDOW
            return cp;
        }
    }
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        int round = 2; // DWMWCP_ROUND. Per-pixel alpha also rounds unsupported layered windows.
        DwmSetWindowAttribute(Handle, 33, ref round, sizeof(int));
    }

    readonly Timer timer = new Timer();
    readonly Stopwatch clock = Stopwatch.StartNew();
    long leftAt, lastFrame;
    bool inside, pressed, dragged;
    Point down, start;
    float scale, progress = 1;
    public bool AutoFold = true;
    public int Tint = 235;
    public string Latency = "…", Jitter = "", Route = "";
    public Color Signal = Color.Silver;
    public Point CardLocation { get; private set; }
    public event EventHandler Dropped;
    public event EventHandler OpenDashboard;

    public NetworkCard() {
        FormBorderStyle = FormBorderStyle.None;
        AutoScaleMode = AutoScaleMode.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        Text = "Google 网络监控";
        Cursor = Cursors.Hand;
        timer.Tick += delegate { Frame(); };
    }

    int Px(float n) { return (int)Math.Round(n * scale); }

    // Store the expanded origin. Both sizes share the same bottom right corner.
    public void Place(Point p, bool restore) {
        Screen screen = Screen.FromPoint(pressed ? MousePosition : p);
        if (!restore || (!pressed && !screen.Bounds.Contains(p))) screen = Screen.PrimaryScreen;
        Rectangle area = screen.WorkingArea;
        uint x,y;
        scale = GetDpiForMonitor(MonitorFromPoint(area.Location, 2), 0, out x, out y) == 0 ? x/96f : 1;
        int right = area.Right - Px(240), bottom = area.Bottom - Px(68);
        if (!restore || (!pressed && !area.Contains(p))) p = new Point(right-Px(16), bottom-Px(16));
        CardLocation = new Point(Math.Max(area.Left, Math.Min(p.X,right)), Math.Max(area.Top, Math.Min(p.Y,bottom)));
    }

    protected override void WndProc(ref Message m) {
        // Re-evaluate the work area on monitor, taskbar or scale changes.
        if (m.Msg == 0x02E0 || m.Msg == 0x007E || m.Msg == 0x001A) {
            Place(CardLocation,true);
            if (m.Msg == 0x02E0) return; // WM_DPICHANGED: next frame applies the new scale.
        }
        base.WndProc(ref m);
    }
    protected override void OnVisibleChanged(EventArgs e) {
        base.OnVisibleChanged(e);
        if (!Visible) { timer.Stop(); return; }
        inside = pressed = false;
        progress = 1;
        leftAt = lastFrame = clock.ElapsedMilliseconds;
        Frame();
        timer.Start();
    }
    protected override void Dispose(bool disposing) {
        if (disposing) timer.Dispose();
        base.Dispose(disposing);
    }
    protected override void OnMouseEnter(EventArgs e) {
        base.OnMouseEnter(e);
        inside = true;
        timer.Interval = 15;
    }
    protected override void OnMouseLeave(EventArgs e) {
        base.OnMouseLeave(e);
        inside = false;
        leftAt = clock.ElapsedMilliseconds;
    }
    protected override void OnMouseDown(MouseEventArgs e) {
        base.OnMouseDown(e);
        if (e.Button != MouseButtons.Left) return;
        pressed = Capture = true;
        dragged = false;
        down = MousePosition;
        start = CardLocation;
    }
    protected override void OnMouseMove(MouseEventArgs e) {
        base.OnMouseMove(e);
        if (!pressed) return;
        Point p = MousePosition;
        int dx = p.X-down.X, dy = p.Y-down.Y;
        if (!dragged && Math.Abs(dx)+Math.Abs(dy) < Px(4)) return;
        dragged = true;
        Place(new Point(start.X+dx,start.Y+dy), true);
        Frame();
    }
    protected override void OnMouseUp(MouseEventArgs e) {
        base.OnMouseUp(e);
        if (!pressed || e.Button != MouseButtons.Left) return;
        pressed = Capture = false;
        leftAt = clock.ElapsedMilliseconds;
        if (dragged) { if (Dropped != null) Dropped(this,EventArgs.Empty); }
        else if (OpenDashboard != null) OpenDashboard(this,EventArgs.Empty);
    }

    void Frame() {
        long now = clock.ElapsedMilliseconds;
        if (pressed && !Capture) pressed = false;
        bool expand = inside || !AutoFold || now-leftAt < 8000;
        float delta = Math.Min(50, now-lastFrame)/220f;
        lastFrame = now;
        if (!pressed) progress = Math.Max(0,Math.Min(1,progress+(expand ? delta : -delta)));
        timer.Interval = progress > 0 && progress < 1 ? 15 : 80;
        float t = progress*progress*(3-2*progress);
        using (Bitmap b = Render(scale,t,now)) {
            Point pos = new Point(CardLocation.X+Px(240)-b.Width,CardLocation.Y+Px(68)-b.Height);
            Size size = b.Size;
            Point origin = Point.Empty;
            int blend = 0x01FF0000; // AC_SRC_OVER, constant alpha 255, AC_SRC_ALPHA
            IntPtr dc = CreateCompatibleDC(IntPtr.Zero);
            IntPtr hb = b.GetHbitmap(Color.FromArgb(0));
            IntPtr old = SelectObject(dc,hb);
            try {
                if (!UpdateLayeredWindow(Handle,IntPtr.Zero,ref pos,ref size,dc,ref origin,0,ref blend,2))
                    throw new System.ComponentModel.Win32Exception();
            } finally {
                SelectObject(dc,old);
                DeleteObject(hb);
                DeleteDC(dc);
            }
        }
    }

    static GraphicsPath Rounded(float x,float y,float w,float h,float r) {
        GraphicsPath p = new GraphicsPath();
        float d = Math.Min(2*r,h);
        p.AddArc(x,y,d,d,180,90);
        p.AddArc(x+w-d,y,d,d,270,90);
        p.AddArc(x+w-d,y+h-d,d,d,0,90);
        p.AddArc(x,y+h-d,d,d,90,90);
        p.CloseFigure();
        return p;
    }
    static void Label(Graphics g,string s,float x,float y,float width,float size,Color color,bool bold) {
        using (Font f = new Font(bold ? "Segoe UI" : "Microsoft YaHei UI",size,
                bold ? FontStyle.Bold : FontStyle.Regular,GraphicsUnit.Pixel))
        using (Brush b = new SolidBrush(color))
        using (StringFormat fmt = new StringFormat(StringFormat.GenericTypographic)) {
            fmt.FormatFlags |= StringFormatFlags.NoWrap;
            fmt.Trimming = StringTrimming.EllipsisCharacter;
            fmt.LineAlignment = StringAlignment.Center;
            g.DrawString(s,f,b,new RectangleF(x,y-12,width,24),fmt);
        }
    }
    public Bitmap Render(float dpiScale,float t,long ms) {
        Bitmap b = new Bitmap((int)Math.Round((96+144*t)*dpiScale),(int)Math.Round((32+36*t)*dpiScale),PixelFormat.Format32bppPArgb);
        using (Graphics g = Graphics.FromImage(b)) {
            g.SmoothingMode = SmoothingMode.HighQuality;
            g.CompositingQuality = CompositingQuality.AssumeLinear;
            // Grayscale coverage preserves alpha on any wallpaper without RGB fringes.
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            g.ScaleTransform(dpiScale,dpiScale);
            float w = b.Width/dpiScale, h = b.Height/dpiScale, px = 1/dpiScale;
            using (GraphicsPath shape = Rounded(px/2,px/2,w-px,h-px,16-3*t))
            using (Brush glass = new LinearGradientBrush(new RectangleF(0,0,w,h),
                Color.FromArgb(Tint,40,46,58),Color.FromArgb(Tint,19,23,32),70f))
            using (Pen rim = new Pen(Color.FromArgb(65,235,245,255),px)) {
                g.FillPath(glass,shape);
                g.DrawPath(rim,shape);
            }
            float x = 15+4*t, y = 16+6*t;
            float pulse = (float)(0.5+0.5*Math.Sin(ms*Math.PI/1500));
            float radius = 6+2*pulse;
            using (Brush halo = new SolidBrush(Color.FromArgb(22+(int)(26*pulse),Signal)))
            using (Brush dot = new SolidBrush(Signal)) {
                g.FillEllipse(halo,x-radius,y-radius,2*radius,2*radius);
                g.FillEllipse(dot,x-3.6f,y-3.6f,7.2f,7.2f);
            }
            Label(g,Latency,x+12,y,w-x-16,Latency.Length>=8 ? 12+3*t : Latency.Length>=7 ? 14+3*t : 16+3*t,Color.White,true);
            if (t>0.65f) {
                int a = (int)(255*Math.Min(1,(t-0.65f)/0.35f));
                Color muted = Color.FromArgb(a,193,204,220);
                Label(g,Route,31,h-19,w-42,12,muted,false);
                if (w>210) {
                    Label(g,Jitter,113,y,w-157,13,muted,false);
                    float cx = w-23;
                    using (GraphicsPath button = Rounded(cx-12,y-12,24,24,7))
                    using (Brush fill = new SolidBrush(Color.FromArgb(a/11,Color.White)))
                    using (Pen arrow = new Pen(Color.FromArgb(a,225,235,248),1.6f)) {
                        g.FillPath(fill,button);
                        arrow.StartCap = arrow.EndCap = LineCap.Round;
                        g.DrawLine(arrow,cx-4,y+4,cx+4,y-4);
                        g.DrawLine(arrow,cx-3,y-4,cx+4,y-4);
                        g.DrawLine(arrow,cx+4,y-4,cx+4,y+3);
                    }
                }
            }
        }
        return b;
    }
}
"@
[NetworkCard]::EnableDpi()

function Get-WidgetRoute($ipInfo, $proxy) {
    $mode = if ($proxy) { '代理' } else { '直连' }
    if (!$ipInfo.ok) { return $mode }
    $place = @($ipInfo.city, $ipInfo.region, $ipInfo.country) | Where-Object { $_ } | Select-Object -First 1
    if ($place.Length -gt 12) { $place = $place.Substring(0,11) + '…' }
    $kind = if ($null -eq $ipInfo.isNative) { $mode } elseif ($ipInfo.isNative) { '原生' } else { '广播' }
    $score = if ($null -ne $ipInfo.riskScore -and $ipInfo.riskScore -ge 0) { "$($ipInfo.riskScore)分" }
    return (@($place,$kind,$score) | Where-Object { $_ }) -join ' · '
}

$form = New-Object NetworkCard
$form.TopMost = $cfg.widget.topMost -ne $false
if ($cfg.widget.opacity -gt 0.3 -and $cfg.widget.opacity -le 1) { $form.Tint = [int](255 * $cfg.widget.opacity) }
$form.Route = Get-WidgetRoute $null $shared.ProxyUri
$form.Place([Drawing.Point]::Empty, $false)
if (Test-Path $WidgetPosPath) {
    try {
        $wp = Get-Content -Path $WidgetPosPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $wp.x -and $null -ne $wp.y) { $form.Place([Drawing.Point]::new($wp.x,$wp.y), $true) }
        if ($null -ne $wp.topMost) { $form.TopMost = [bool]$wp.topMost }
    } catch {}
}
$saveWidgetPos = {
    try {
        @{ x = $form.CardLocation.X; y = $form.CardLocation.Y; topMost = $form.TopMost } |
            ConvertTo-Json -Compress | Set-Content -Path $WidgetPosPath -Encoding UTF8
    } catch {}
}
$openWeb = { Start-Process "http://127.0.0.1:$webPort/" }
$form.Add_Dropped($saveWidgetPos)
$form.Add_OpenDashboard($openWeb)
if ($cfg.widget.enabled -ne $false) { $form.Show() }

# Tray Icon
$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
$notifyIcon.Icon = [System.Drawing.SystemIcons]::Shield
$notifyIcon.Text = "网络与 API 监控: 运行中"
$notifyIcon.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$itemToggleWidget = $menu.Items.Add("显示/隐藏网络挂件")
$itemTogglePeek   = $menu.Items.Add("8秒自动收起为极简胶囊")
$itemTogglePeek.CheckOnClick = $itemTogglePeek.Checked = $true
$itemPin = $menu.Items.Add("网络挂件置顶")
$itemPin.CheckOnClick = $true
$itemPin.Checked = $form.TopMost
$itemOpen         = $menu.Items.Add("打开监控面板 (http://127.0.0.1:$webPort)")
$itemDustCapture  = $menu.Items.Add("拍一次电脑快照")
$itemDustOpen     = $menu.Items.Add("打开变动对比页")
$itemIp           = $menu.Items.Add("重新检测 IP 纯净度")
$itemCfg          = $menu.Items.Add("打开配置文件")
$menu.Items.Add("-") | Out-Null
$itemExit = $menu.Items.Add("退出监控")
$notifyIcon.ContextMenuStrip = $menu

$itemToggleWidget.Add_Click({
    if ($form.Visible) { $form.Hide() } else { $form.Show() }
})
$itemTogglePeek.Add_Click({ $form.AutoFold = $itemTogglePeek.Checked })
$itemPin.Add_Click({ $form.TopMost = $itemPin.Checked; & $saveWidgetPos })
$itemOpen.Add_Click($openWeb)
$itemDustOpen.Add_Click({ Start-Process "http://127.0.0.1:$webPort/#dust" })
$itemDustCapture.Add_Click({
    $msg = if ($shared.DustFatal) { $shared.DustFatal }
    elseif (Submit-DustRequest $shared @{action='capture'; note='托盘快照'; tray=$true}) { '正在后台采集…' }
    else { '已有任务正在执行，请稍后重试' }
    $notifyIcon.ShowBalloonTip(3000,'Dust 电脑变动对比',$msg,[Windows.Forms.ToolTipIcon]::Info)
})
$notifyIcon.Add_DoubleClick({
    if ($cfg.widget.enabled -ne $false -and !$form.Visible) { $form.Show() } else { & $openWeb }
})
$itemIp.Add_Click({ $shared.TriggerIpRefresh = $true })
$itemCfg.Add_Click({ Start-Process notepad.exe $ConfigPath })

$st = @{
    GJob = $null; GHandle = $null; GBusy = $false
    IpJob = $null; IpHandle = $null; IpBusy = $false; LastIp = [DateTime]::MinValue
    ApiJob = $null; ApiHandle = $null; ApiBusy = $false; LastApi = [DateTime]::MinValue
    LastTok = [DateTime]::MinValue; TokenHandle = $null
    MaxPts = if ($cfg.maxHistoryPoints -gt 20) { [int]$cfg.maxHistoryPoints } else { 300 }
    IsDown = $false
    DownSince = [DateTime]::MinValue
    LastErrCode = ""
    LastErrLogAt = [DateTime]::MinValue
    ConsecFails = 0
}

$itemExit.Add_Click({
    $shared.Running = $false
    $gTimer.Stop(); $pollTimer.Stop()
    $form.Close(); $form.Dispose()
    $notifyIcon.Visible = $false; $notifyIcon.Dispose()
    try { (Invoke-WebRequest -Uri "http://127.0.0.1:$webPort/api/network" -TimeoutSec 1 -UseBasicParsing) | Out-Null } catch {}
    [System.Windows.Forms.Application]::Exit()
})

# Google probe timer
$gTimer = New-Object System.Windows.Forms.Timer
$gTimer.Interval = if ($cfg.googleIntervalMs -ge 500) { [int]$cfg.googleIntervalMs } else { 1000 }
$gTimer.Add_Tick({
    # 1s live agent progress check
    try {
        $pg = Get-LiveAgentProgress
        $shared.AgentProgressJson = ($pg | ConvertTo-Json -Compress)
    } catch {}

    if ($st.GBusy) { return }
    # Refresh system proxy dynamically so toggling System Proxy takes effect within 1 second
    $previousProxy = $shared.ProxyUri
    $shared.ProxyUri = Resolve-ProxyUri $cfg
    if ($previousProxy -ne $shared.ProxyUri) {
        $form.Route = Get-WidgetRoute $null $shared.ProxyUri
        $shared.TriggerIpRefresh = $true
    }
    $st.GBusy = $true
    $st.GoogleProxy = $shared.ProxyUri
    $ps = [powershell]::Create()
    [void]$ps.AddScript($googleProbeBlock).AddArgument($cfg.googleTestUrl).AddArgument($shared.ProxyUri).AddArgument($cfg.timeoutMs)
    $st.GJob = $ps; $st.GHandle = $ps.BeginInvoke()
})

# Main Poll Timer (250ms)
$tokenScript = Join-Path $PSScriptRoot 'tokens.ps1'
$tokenCache = @{}
$tokenWorker = [PowerShell]::Create()
# Keep at most one file write in flight. Slow disks only delay the taskbar.
$taskbarWorker = $null
try { if (Test-Path -LiteralPath $taskbarScript) { $taskbarWorker = [PowerShell]::Create() } } catch {}
$pollTimer = New-Object System.Windows.Forms.Timer
$pollTimer.Interval = 250
$pollTimer.Add_Tick({
    if ($shared.DustNotice) {
        $notifyIcon.ShowBalloonTip(4000,'Dust 电脑变动对比',$shared.DustNotice,[Windows.Forms.ToolTipIcon]::Info)
        $shared.DustNotice = $null
    }
    # 1. Google 1s result
    if ($st.GBusy -and $st.GHandle -and $st.GHandle.IsCompleted) {
        try {
            $out = $st.GJob.EndInvoke($st.GHandle)
            if ($out -and $out.Count -gt 0) {
                $pt = $out[0]
                $st.TaskbarGoogle = $pt
                $st.TaskbarTime = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                $st.TaskbarProxy = $st.GoogleProxy
                $st.TaskbarDirty = $true
                [void]$shared.GoogleHistory.Add($pt)
                while ($shared.GoogleHistory.Count -gt $st.MaxPts) { $shared.GoogleHistory.RemoveAt(0) }
                $arr = $shared.GoogleHistory.ToArray()
                $okArr = @($arr | Where-Object { $_.ok })
                $tot = [Math]::Max(1, @($arr).Count)
                $okCnt = @($okArr).Count
                $uptime = [Math]::Round(($okCnt / $tot) * 100, 1)
                $loss = [Math]::Round(100 - $uptime, 1)
                $avgMs = -1; $minMs = -1; $maxMs = -1; $jitter = 0
                if ($okCnt -gt 0) {
                    $m = $okArr | Measure-Object -Property ms -Average -Minimum -Maximum
                    $avgMs = [int][Math]::Round($m.Average)
                    $minMs = [int]$m.Minimum
                    $maxMs = [int]$m.Maximum
                    if ($okCnt -gt 1) {
                        $diffSum = 0
                        for ($i = 1; $i -lt $okCnt; $i++) { $diffSum += [Math]::Abs($okArr[$i].ms - $okArr[$i - 1].ms) }
                        $jitter = [int][Math]::Round($diffSum / ($okCnt - 1))
                    }
                }
                $recent = if (@($arr).Count -gt 90) { $arr[(@($arr).Count - 90)..(@($arr).Count - 1)] } else { $arr }
                $sumObj = [PSCustomObject]@{
                    ok        = $pt.ok
                    ms        = $pt.ms
                    err       = $pt.err
                    avgMs     = $avgMs
                    minMs     = $minMs
                    maxMs     = $maxMs
                    jitterMs  = $jitter
                    uptimePct = $uptime
                    lossPct   = $loss
                    ts        = $pt.ts
                    history   = $recent
                }
                $shared.GoogleSummaryJson = ($sumObj | ConvertTo-Json -Depth 4 -Compress)
                $tip = if ($pt.ok) { "Google: $($pt.ms)ms | 波动 ±${jitter}ms | 稳 ${uptime}%" } else { "Google: 连接超时" }
                $notifyIcon.Text = if ($tip.Length -gt 60) { $tip.Substring(0, 60) } else { $tip }

                $highLat = $cfg.highLatencyMs -gt 0 -and $pt.ms -ge [int]$cfg.highLatencyMs
                $form.Signal = if (!$pt.ok) { [Drawing.Color]::FromArgb(255,99,110) }
                    elseif ($highLat) { [Drawing.Color]::FromArgb(255,190,79) }
                    else { [Drawing.Color]::FromArgb(72,225,166) }
                $form.Latency = if ($pt.ok) { "$($pt.ms) ms" } else { "离线" }
                $form.Jitter = if ($pt.ok) { "±$jitter ms" } else { "" }

                # Disconnect / Recovery structured logging with Chinese error code explanations
                if (-not $pt.ok) {
                    $st.ConsecFails++
                    $cl = Classify-NetError $pt.err $shared.ProxyUri
                    if (-not $st.IsDown -and $st.ConsecFails -ge 2) {
                        $st.IsDown = $true
                        $st.DownSince = Get-Date
                        $st.LastErrCode = $cl.code
                        $st.LastErrLogAt = Get-Date
                        Add-DisconnectLog "ERROR" $cl.code $cl.reason $cl.explain $pt.err
                    } elseif ($st.IsDown) {
                        if ($cl.code -ne $st.LastErrCode -or (((Get-Date) - $st.LastErrLogAt).TotalSeconds -ge 60)) {
                            $st.LastErrCode = $cl.code
                            $st.LastErrLogAt = Get-Date
                            Add-DisconnectLog "ERROR" $cl.code $cl.reason $cl.explain $pt.err
                        }
                    }
                } else {
                    if ($st.IsDown) {
                        $durSec = [int][Math]::Round(((Get-Date) - $st.DownSince).TotalSeconds)
                        Add-DisconnectLog "INFO" "RECOVERED" "代理与网络已恢复正常" "本次掉线持续约 ${durSec} 秒，当前 Google 延迟 $($pt.ms) ms。" "ok ($($pt.ms)ms)"
                        $st.IsDown = $false
                        $st.LastErrCode = ""
                    }
                    $st.ConsecFails = 0
                }
            }
        } catch {} finally {
            if ($st.GJob) { $st.GJob.Dispose() }
            $st.GJob = $null; $st.GHandle = $null; $st.GBusy = $false
        }
    }

    # 2. IP Purity & Town Location refresh
    $ipInt = if ($cfg.ipCheckIntervalMinutes -gt 0) { [int]$cfg.ipCheckIntervalMinutes } else { 5 }
    if (-not $st.IpBusy -and ($shared.TriggerIpRefresh -or (((Get-Date) - $st.LastIp).TotalMinutes -ge $ipInt))) {
        $shared.TriggerIpRefresh = $false
        $shared.ProxyUri = Resolve-ProxyUri $cfg
        $st.IpProxy = $shared.ProxyUri
        $st.IpBusy = $true
        $ps = [powershell]::Create()
        [void]$ps.AddScript($ipPurityBlock).AddArgument($shared.ProxyUri)
        $st.IpJob = $ps; $st.IpHandle = $ps.BeginInvoke()
    }
    if ($st.IpBusy -and $st.IpHandle -and $st.IpHandle.IsCompleted) {
        try {
            $out = $st.IpJob.EndInvoke($st.IpHandle)
            if ($out -and $out.Count -gt 0 -and $st.IpProxy -eq $shared.ProxyUri) {
                $ipObj = $out[0]
                $st.TaskbarIp = $ipObj
                $st.TaskbarIpProxy = $st.IpProxy
                $st.TaskbarDirty = $true
                $shared.IpPurityJson = ($ipObj | ConvertTo-Json -Depth 4 -Compress)
                $form.Route = Get-WidgetRoute $ipObj $shared.ProxyUri
                if ($ipObj.ok) {
                    $st.LastIp = Get-Date
                } else {
                    $st.LastIp = (Get-Date).AddMinutes(-$ipInt).AddSeconds(10)
                }
            }
        } catch {
            $st.LastIp = (Get-Date).AddMinutes(-$ipInt).AddSeconds(10)
        } finally {
            if ($st.IpJob) { $st.IpJob.Dispose() }
            $st.IpJob = $null; $st.IpHandle = $null; $st.IpBusy = $false
        }
    }

    if ($taskbarWorker) {
        try {
            if ($st.TaskbarHandle -and $st.TaskbarHandle.IsCompleted) {
                try { [void]$taskbarWorker.EndInvoke($st.TaskbarHandle) }
                finally { $st.TaskbarHandle = $null }
            }
            if ($st.TaskbarDirty -and $st.TaskbarGoogle -and !$st.TaskbarHandle) {
                $matchingIp = if ($st.TaskbarIpProxy -eq $st.TaskbarProxy) { $st.TaskbarIp }
                $taskbarWorker.Commands.Clear()
                $taskbarWorker.Streams.ClearStreams()
                [void]$taskbarWorker.AddCommand($taskbarScript).AddArgument($st.TaskbarGoogle).AddArgument($matchingIp).
                    AddArgument([bool]$st.TaskbarProxy).AddArgument($st.TaskbarTime).AddArgument($cfg.highLatencyMs).
                    AddArgument($gTimer.Interval).AddArgument($cfg.timeoutMs).AddArgument($webPort)
                $st.TaskbarHandle = $taskbarWorker.BeginInvoke()
                $st.TaskbarDirty = $false
            }
        } catch {}
    }

    # 3. API Balances refresh
    $apiInt = if ($cfg.apiCheckIntervalMinutes -gt 0) { [int]$cfg.apiCheckIntervalMinutes } else { 5 }
    if (-not $st.ApiBusy -and ($shared.TriggerApiRefresh -or (((Get-Date) - $st.LastApi).TotalMinutes -ge $apiInt))) {
        $shared.TriggerApiRefresh = $false
        $snap = @()
        [System.Threading.Monitor]::Enter($shared.SyncRoot)
        try { if ($null -ne $shared.ApiEntries) { foreach ($a in $shared.ApiEntries) { $snap += $a } } } finally { [System.Threading.Monitor]::Exit($shared.SyncRoot) }
        if ($snap.Count -gt 0) {
            $st.ApiBusy = $true
            $ps = [powershell]::Create()
            [void]$ps.AddScript({
                param($Entries, $ProxyUri)
                [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
                $res = @()
                foreach ($Entry in $Entries) {
                    $nowStr = (Get-Date).ToString("HH:mm:ss")
                    $Entry.lastChecked = $nowStr
                    if ($Entry.provider -eq "custom") {
                        $b = [double]$Entry.budget; $rem = if ($null -ne $Entry.lastBalance) { [double]$Entry.lastBalance } else { 0 }
                        $Entry.usedPct = if ($b -gt 0) { [Math]::Min(100, [Math]::Max(0, [Math]::Round((($b - $rem) / $b) * 100, 1))) } else { 0 }
                        $Entry.isAvailable = ($rem -gt 0 -or $b -eq 0); $Entry.lastError = ""; $res += $Entry; continue
                    }
                    if ($Entry.provider -eq "kimi") {
                        $ep = if ($Entry.endpoint) { $Entry.endpoint } else { "https://api.moonshot.cn/v1/users/me/balance" }
                        $r = $null
                        try {
                            $req = [System.Net.HttpWebRequest]::Create($ep)
                            $req.Method = "GET"; $req.Timeout = 7000; $req.Headers.Add("Authorization", "Bearer $($Entry.apiKey)")
                            if ($Entry.useProxy -and $ProxyUri) { $req.Proxy = New-Object System.Net.WebProxy($ProxyUri) }
                            $r = $req.GetResponse()
                            $sr = New-Object System.IO.StreamReader($r.GetResponseStream(), [System.Text.Encoding]::UTF8)
                            $d = ($sr.ReadToEnd()) | ConvertFrom-Json; $sr.Close()
                            if ($d.data -and $null -ne $d.data.available_balance) {
                                $Entry.currency = "CNY"
                                $Entry.lastBalance = [Math]::Round([double]$d.data.available_balance, 2)
                                $Entry.isAvailable = ($Entry.lastBalance -gt 0)
                                $b = [double]$Entry.budget
                                $Entry.usedPct = if ($b -gt 0) { [Math]::Min(100, [Math]::Round(([Math]::Max(0, $b - $Entry.lastBalance) / $b) * 100, 1)) } else { 0 }
                            } else { $Entry.isAvailable = $true }
                            $Entry.lastError = ""
                        } catch { $Entry.isAvailable = $false; $Entry.lastError = $_.Exception.Message } finally { if ($r) { $r.Dispose() } }
                        $res += $Entry; continue
                    }
                    if ($Entry.provider -eq "gemini") {
                        $ep = if ($Entry.endpoint) { $Entry.endpoint } else { "https://generativelanguage.googleapis.com/v1beta/models" }
                        $r = $null
                        try {
                            $sw = [System.Diagnostics.Stopwatch]::StartNew()
                            $req = [System.Net.HttpWebRequest]::Create($ep)
                            $req.Method = "GET"; $req.Timeout = 7000; $req.Headers.Add("x-goog-api-key", "$($Entry.apiKey)")
                            if ($Entry.useProxy -and $ProxyUri) { $req.Proxy = New-Object System.Net.WebProxy($ProxyUri) }
                            $r = $req.GetResponse(); $sw.Stop()
                            $sr = New-Object System.IO.StreamReader($r.GetResponseStream(), [System.Text.Encoding]::UTF8)
                            $d = ($sr.ReadToEnd()) | ConvertFrom-Json; $sr.Close()
                            $cnt = if ($d.models) { @($d.models).Count } else { 0 }
                            $Entry.isAvailable = ($cnt -gt 0); $Entry.lastError = ""
                            $Entry.lastChecked = "$nowStr (有效 · ${cnt}模型 · $($sw.ElapsedMilliseconds)ms)"
                            $b = [double]$Entry.budget; $rem = if ($null -ne $Entry.lastBalance) { [double]$Entry.lastBalance } else { 0 }
                            $Entry.usedPct = if ($b -gt 0 -and $null -ne $Entry.lastBalance) { [Math]::Min(100, [Math]::Max(0, [Math]::Round((($b - $rem) / $b) * 100, 1))) } else { 0 }
                        } catch { $Entry.isAvailable = $false; $Entry.lastError = $_.Exception.Message } finally { if ($r) { $r.Dispose() } }
                        $res += $Entry; continue
                    }
                    if ($Entry.provider -in @("antdigital", "openai", "grok", "minimax", "huawei")) {
                        $defEp = switch ($Entry.provider) {
                            "openai"     { "https://api.openai.com/v1/models" }
                            "grok"       { "https://api.x.ai/v1/models" }
                            "minimax"    { "https://api.minimaxi.com/v1/models" }
                            "huawei"     { "https://api.modelarts-maas.com/v1/models" }
                            default      { "https://maas-api.antdigital.com/v1/models" }
                        }
                        $ep = if ($Entry.endpoint) { $Entry.endpoint } else { $defEp }
                        $r = $null
                        try {
                            $sw = [System.Diagnostics.Stopwatch]::StartNew()
                            $req = [System.Net.HttpWebRequest]::Create($ep)
                            $req.Method = "GET"; $req.Timeout = 7000; $req.Headers.Add("Authorization", "Bearer $($Entry.apiKey)")
                            if ($Entry.useProxy -and $ProxyUri) { $req.Proxy = New-Object System.Net.WebProxy($ProxyUri) }
                            $r = $req.GetResponse(); $sw.Stop()
                            $sr = New-Object System.IO.StreamReader($r.GetResponseStream(), [System.Text.Encoding]::UTF8)
                            $d = ($sr.ReadToEnd()) | ConvertFrom-Json; $sr.Close()
                            $cnt = if ($d.data) { @($d.data).Count } else { 1 }
                            $Entry.isAvailable = ($cnt -gt 0); $Entry.lastError = ""
                            $Entry.lastChecked = "$nowStr (有效 · ${cnt}模型 · $($sw.ElapsedMilliseconds)ms)"
                            $b = [double]$Entry.budget; $rem = if ($null -ne $Entry.lastBalance) { [double]$Entry.lastBalance } else { 0 }
                            $Entry.usedPct = if ($b -gt 0 -and $null -ne $Entry.lastBalance) { [Math]::Min(100, [Math]::Max(0, [Math]::Round((($b - $rem) / $b) * 100, 1))) } else { 0 }
                        } catch { $Entry.isAvailable = $false; $Entry.lastError = $_.Exception.Message } finally { if ($r) { $r.Dispose() } }
                        $res += $Entry; continue
                    }
                    # DeepSeek Official
                    $ep = if ($Entry.endpoint) { $Entry.endpoint } else { "https://api.deepseek.com/user/balance" }
                    $r = $null
                    try {
                        $req = [System.Net.HttpWebRequest]::Create($ep)
                        $req.Method = "GET"; $req.Timeout = 7000; $req.Headers.Add("Authorization", "Bearer $($Entry.apiKey)")
                        if ($Entry.useProxy -and $ProxyUri) { $req.Proxy = New-Object System.Net.WebProxy($ProxyUri) }
                        $r = $req.GetResponse()
                        $sr = New-Object System.IO.StreamReader($r.GetResponseStream(), [System.Text.Encoding]::UTF8)
                        $d = ($sr.ReadToEnd()) | ConvertFrom-Json; $sr.Close()
                        $Entry.isAvailable = [bool]$d.is_available
                        if ($d.balance_infos -and $d.balance_infos.Count -gt 0) {
                            $bi = $d.balance_infos[0]
                            $Entry.currency = $bi.currency; $Entry.lastBalance = [double]$bi.total_balance
                            $b = [double]$Entry.budget
                            $Entry.usedPct = if ($b -gt 0) { [Math]::Min(100, [Math]::Round(([Math]::Max(0, $b - $Entry.lastBalance) / $b) * 100, 1)) } else { 0 }
                        }
                        $Entry.lastError = ""
                    } catch { $Entry.isAvailable = $false; $Entry.lastError = $_.Exception.Message } finally { if ($r) { $r.Dispose() } }
                    $res += $Entry
                }
                return $res
            }).AddArgument($snap).AddArgument($shared.ProxyUri)
            $st.ApiJob = $ps; $st.ApiHandle = $ps.BeginInvoke()
        } else { $st.LastApi = Get-Date }
    }
    if ($st.ApiBusy -and $st.ApiHandle -and $st.ApiHandle.IsCompleted) {
        try {
            $out = $st.ApiJob.EndInvoke($st.ApiHandle)
            if ($out) {
                [System.Threading.Monitor]::Enter($shared.SyncRoot)
                try {
                    foreach ($u in $out) {
                        for ($i = 0; $i -lt $shared.ApiEntries.Count; $i++) {
                            if ($shared.ApiEntries[$i].id -eq $u.id) { $shared.ApiEntries[$i] = $u; break }
                        }
                    }
                    Save-ApiEntries $shared.ApiEntries
                } finally { [System.Threading.Monitor]::Exit($shared.SyncRoot) }
            }
        } catch {} finally {
            if ($st.ApiJob) { $st.ApiJob.Dispose() }
            $st.ApiJob = $null; $st.ApiHandle = $null; $st.ApiBusy = $false; $st.LastApi = Get-Date
        }
    }

    # 4. Only one local scan at a time. Keep disk I/O off the UI thread.
    if (!$st.TokenHandle -and ($shared.TriggerTokenScan -or ((Get-Date) - $st.LastTok).TotalSeconds -ge 10)) {
        $shared.TriggerTokenScan = $false
        $st.LastTok = Get-Date
        $tokenWorker.Commands.Clear()
        $tokenWorker.Streams.Error.Clear()
        [void]$tokenWorker.AddCommand($tokenScript).AddParameter('Pricing',$shared.TokenPricing).AddParameter('Cache',$tokenCache)
        $st.TokenHandle = $tokenWorker.BeginInvoke()
    }
    if ($st.TokenHandle -and $st.TokenHandle.IsCompleted) {
        try {
            $ts = $tokenWorker.EndInvoke($st.TokenHandle)[0]
            if (!$ts) { throw 'No usage statistics' }
            $shared.TokenStatsJson = ($ts | ConvertTo-Json -Depth 6 -Compress)
        } catch {} finally { $st.TokenHandle = $null }
    }
})

Add-DisconnectLog "INFO" "STARTUP" "监控服务已启动" "开始每秒检测境外 Google 连通性，并自动记录代理/网络掉线原因与报错代码。" "proxy=$($shared.ProxyUri)"
$pollTimer.Start()
$gTimer.Start()

try {
    [System.Windows.Forms.Application]::Run()
} finally {
    $shared.Running = $false
    try { if ($taskbarWorker) { $taskbarWorker.Stop(); $taskbarWorker.Dispose() } } catch {}
    try { $tokenWorker.Stop(); $tokenWorker.Dispose() } catch {}
    try { $dustPs.Stop(); $dustPs.Dispose() } catch {}
    try { $httpPs.Dispose() } catch {}
    if ($mutex) { try { $mutex.ReleaseMutex() } catch {}; $mutex.Dispose() }
}
