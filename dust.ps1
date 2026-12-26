# Dust snapshots. All reads and file operations run in the dedicated worker.
$DustSources = [ordered]@{
    UserPath='用户 PATH'; MachinePath='系统 PATH'
    UserEnv='用户环境变量'; MachineEnv='系统环境变量'
    UserFolder='用户启动文件夹'; CommonFolder='公共启动文件夹'
    UserRun='HKCU Run'; MachineRun='HKLM Run'
    Tasks='计划任务'; UserApps='用户软件'; MachineApps='系统软件'
}
if ([Environment]::Is64BitOperatingSystem) {
    $DustSources.MachineRun32='HKLM Run (32 位)'
    $DustSources.MachineApps32='系统软件 (32 位)'
}

function Get-DustRegistry($Source) {
    $user = $Source -like 'User*'
    $hive = if ($user) { 'CurrentUser' } else { 'LocalMachine' }
    $view = if ($Source -like '*32') { 'Registry32' } else { 'Registry64' }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($hive,$view)
    $key = $null
    try {
        $path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\'
        switch -Regex ($Source) {
            'Apps' { $path += 'Uninstall' }
            'Run' { $path += 'Run' }
            default {
                $path = if ($user) { 'Environment' } else { 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' }
            }
        }
        $key = $base.OpenSubKey($path)
        if (!$key) {
            if ($Source -match 'Apps|Run') { return } # Optional keys may not exist.
            throw "找不到注册表项 $path"
        }
        if ($Source -like '*Path') {
            $position = 0
            $seen = @{}
            foreach ($entry in ([string]$key.GetValue('Path','','DoNotExpandEnvironmentNames') -split ';')) {
                $name = $entry.Trim()
                if (!$name) { continue }
                $position++
                $seen[$name] += @($position)
            }
            foreach ($name in $seen.Keys) { New-DustItem $name $name ("位置 " + ($seen[$name] -join ', ')) }
        } elseif ($Source -match 'Apps') {
            foreach ($id in $key.GetSubKeyNames()) {
                $app = $key.OpenSubKey($id)
                if (!$app) { throw '无法读取卸载子项' }
                try {
                    $name = $app.GetValue('DisplayName')
                    if ($name) { New-DustItem $id $name "$($app.GetValue('DisplayVersion')) $($app.GetValue('Publisher'))" }
                } finally { $app.Dispose() }
            }
        } else {
            foreach ($name in $key.GetValueNames()) {
                if (!$name) { continue }
                $detail = ''
                if ($Source -match 'Run') {
                    $detail = $key.GetValue($name,$null,'DoNotExpandEnvironmentNames')
                    if ($null -eq $detail) { throw '无法读取启动命令' }
                } elseif ($name -match 'KEY|TOKEN|SECRET|PASS(WORD|WD)?|PWD|CREDENTIAL|AUTH|PRIVATE') {
                    $detail = '疑似密钥'
                }
                New-DustItem $name $name $detail
            }
        }
    } finally {
        if ($key) { $key.Dispose() }
        $base.Dispose()
    }
}

function New-DustItem([string]$Id,[string]$Name,[string]$Detail) {
    [pscustomobject]@{id=$Id; name=$Name; detail=$Detail.Trim()}
}

function Get-DustItems($Source) {
    switch ($Source) {
        { $_ -like '*Folder' } {
            $folder = if ($Source -eq 'UserFolder') { 'Startup' } else { 'CommonStartup' }
            $dir = [Environment]::GetFolderPath($folder)
            foreach ($file in (Get-ChildItem -LiteralPath $dir -Force -File -ErrorAction Stop)) {
                if ($file.Name -ne 'desktop.ini') {
                    New-DustItem $file.Name $file.Name "$($file.Length) B · $($file.LastWriteTimeUtc.ToString('s')) UTC"
                }
            }
        }
        Tasks {
            foreach ($task in (Get-ScheduledTask -ErrorAction Stop)) {
                $id = $task.TaskPath + $task.TaskName
                $enabled = if ($task.State -eq 'Disabled') { '已禁用' } else { '已启用' }
                $actions = foreach ($a in $task.Actions) { "$($a.Execute) $($a.Arguments) $($a.ClassId)" }
                $triggers = foreach ($t in $task.Triggers) {
                    $type = $t.CimClass.CimClassName -replace '^MSFT_Task',''
                    "$type $($t.StartBoundary) $($t.Repetition.Interval) $($t.DaysOfWeek) $($t.Enabled)".Trim()
                }
                $detail = "$enabled · $($actions -join ' / ')"
                if ($triggers) { $detail += " · $($triggers -join ' / ')" }
                New-DustItem $id $id $detail
            }
        }
        default { Get-DustRegistry $Source }
    }
}

function New-DustSnapshot([string]$Note) {
    $ErrorActionPreference = 'Stop'
    $sources = [ordered]@{}
    foreach ($source in $DustSources.Keys) {
        try {
            $items = @(Get-DustItems $source)
            $sources[$source] = [pscustomobject]@{error=''; items=$items}
        } catch {
            $sources[$source] = [pscustomobject]@{error="采集失败 · $($_.Exception.Message)"; items=@()}
        }
    }
    [pscustomobject]@{version=1; id=[guid]::NewGuid().ToString('N'); note=$Note.Trim()
        time=[datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss.fff'); sources=[pscustomobject]$sources}
}

function Get-DustPath($Dir,[string]$Id) {
    if ($Id -cnotmatch '\A[a-f0-9]{32}\z') { throw '快照编号无效' }
    Join-Path $Dir "$Id.json"
}

function Save-DustSnapshot($Dir,$Snapshot) {
    $path = Get-DustPath $Dir $Snapshot.id
    [void][IO.Directory]::CreateDirectory($Dir)
    try {
        [IO.File]::WriteAllText("$path.tmp",($Snapshot | ConvertTo-Json -Depth 8 -Compress))
        [IO.File]::Move("$path.tmp",$path)
    } finally { [IO.File]::Delete("$path.tmp") }
}

function Read-DustSnapshot($Dir,$Id) {
    $ErrorActionPreference = 'Stop'
    $s = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Get-DustPath $Dir $Id)))
    if ($s.version -ne 1 -or $s.id -cne $Id -or !$s.time -or !$s.sources) { throw '快照格式无效' }
    foreach ($key in $DustSources.Keys) {
        $part = $s.sources.$key
        if (!$part) { continue } # Missing sources are reported during comparison.
        if ($part.error -isnot [string] -or $part.items -isnot [array]) { throw "快照来源损坏 · $key" }
        foreach ($item in $part.items) {
            if (!$item.id -or !$item.name -or $item.detail -isnot [string]) { throw "快照条目损坏 · $key" }
        }
    }
    $s
}

function Get-DustFailures($Snapshot) {
    foreach ($key in $DustSources.Keys) {
        $part = $Snapshot.sources.$key
        if (!$part) { "$($DustSources[$key]) · 缺少来源" }
        elseif ($part.error) { "$($DustSources[$key]) · $($part.error)" }
    }
}

function Compare-DustSnapshot($Before,$After) {
    $failures = @(
        foreach ($msg in (Get-DustFailures $Before)) { "基准 · $msg" }
        foreach ($msg in (Get-DustFailures $After)) { "目标 · $msg" }
    )
    $changes = foreach ($key in $DustSources.Keys) {
        $a = $Before.sources.$key
        $b = $After.sources.$key
        if (!$a -or !$b -or $a.error -or $b.error) { continue }
        $old = @{}
        foreach ($item in $a.items) { $old[$item.id] = $item }
        foreach ($item in $b.items) {
            $prev = $old[$item.id]
            $old.Remove($item.id)
            if ($prev -and $prev.name -ceq $item.name -and $prev.detail -ceq $item.detail) { continue }
            $kind = if ($prev) { '变化' } else { '新增' }
            [pscustomobject]@{source=$key; label=$DustSources[$key]; kind=$kind; before=$prev; after=$item}
        }
        foreach ($prev in $old.Values) {
            [pscustomobject]@{source=$key; label=$DustSources[$key]; kind='消失'; before=$prev; after=$null}
        }
    }
    [pscustomobject]@{before="$($Before.time) $($Before.note)"; after="$($After.time) $($After.note)"
        failures=$failures; changes=@($changes | Sort-Object label,kind)}
}

function Get-DustList($Dir) {
    if (!(Test-Path -LiteralPath $Dir -ErrorAction Stop)) { return }
    foreach ($file in (Get-ChildItem -LiteralPath $Dir -Filter '*.json' -File -ErrorAction Stop)) {
        $id = $file.BaseName
        if ($id -cnotmatch '\A[a-f0-9]{32}\z') { continue }
        try {
            $s = Read-DustSnapshot $Dir $id
            [pscustomobject]@{id=$id; time=$s.time; note=$s.note; failures=@(Get-DustFailures $s)}
        } catch {
            [pscustomobject]@{id=$id; time=''; note="损坏 · $id"; failures=@($_.Exception.Message); broken=$true}
        }
    }
}

function Submit-DustRequest($Shared,$Request) {
    if ($Request.action -cnotin 'capture','compare','delete','refresh') { throw '未知快照操作' }
    [Threading.Monitor]::Enter($Shared.SyncRoot)
    try {
        if ($Shared.DustBusy) { return $false }
        $Shared.DustBusy = $true
        $Shared.DustRequest = $Request
        return $true
    } finally { [Threading.Monitor]::Exit($Shared.SyncRoot) }
}

function Invoke-DustWorker($Shared,$Dir) {
    $ErrorActionPreference = 'Stop'
    $list = @()
    $report = $null
    while ($Shared.Running) {
        $request = $Shared.DustRequest
        if (!$request) { Start-Sleep -Milliseconds 150; continue }
        $message = ''
        $problem = ''
        try {
            switch ($request.action) {
                capture {
                    $note = ([string]$request.note).Trim()
                    if ($note.Length -gt 80) { throw '备注最多 80 字' }
                    $s = New-DustSnapshot $note
                    Save-DustSnapshot $Dir $s
                    $message = "已保存快照 · $($s.time)"
                    $failed = @(Get-DustFailures $s)
                    if ($failed.Count) { $message += " · $($failed.Count) 项采集失败" }
                }
                delete {
                    Remove-Item -LiteralPath (Get-DustPath $Dir $request.id) -ErrorAction Stop
                    $message = '已删除本地快照'
                }
                compare {
                    $before = Read-DustSnapshot $Dir $request.id
                    if ($request.target -eq 'live') { $after = New-DustSnapshot '当前状态' }
                    else { $after = Read-DustSnapshot $Dir $request.target }
                    $report = Compare-DustSnapshot $before $after
                    $message = '对比完成'
                }
            }
            if ($request.action -ne 'compare') {
                $report = $null
                $list = @(Get-DustList $Dir | Sort-Object time -Descending)
            }
        } catch { $problem = $_.Exception.Message; $report = $null }
        $Shared.DustJson = ConvertTo-Json -Depth 9 -Compress -InputObject @{
            snapshots=$list; report=$report; message=$message; error=$problem
        }
        if ($request.tray) {
            $Shared.DustNotice = if ($problem) { "快照失败 · $problem" } else { $message }
        }
        $Shared.DustRequest = $null
        $Shared.DustBusy = $false
    }
}
