$ErrorActionPreference = 'Stop'
foreach ($file in 'monitor.ps1','dust.ps1','test-dust.ps1') {
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $file),[ref]$null,[ref]$errors)
    if ($errors) { throw ($errors | Out-String) }
}
. "$PSScriptRoot\dust.ps1"

function Assert-Dust($Condition,$Message) {
    if (!$Condition) { throw $Message }
    Write-Host "PASS $Message"
}

# Synthetic sources keep the test independent of permissions and installed software.
function Get-DustItems($Source) {
    switch ($Source) {
        UserPath { New-DustItem 'C:\工具' 'C:\工具' '位置 1' }
        UserRun { New-DustItem 'agent' 'agent' 'old.exe' }
        Tasks { New-DustItem '\test' '\test' 'enabled' }
        MachineApps { New-DustItem 'app' 'App' '1.0' }
        UserEnv { New-DustItem 'API_KEY' 'API_KEY' '疑似密钥' }
    }
}
$dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
try {
    $a = New-DustSnapshot ' 安装前 | A '
    Save-DustSnapshot $dir $a
    $b = Read-DustSnapshot $dir $a.id
    Assert-Dust ($b.note -eq '安装前 | A' -and $b.sources.UserEnv.items[0].detail -eq '疑似密钥') 'Unicode JSON and secret label'
    Assert-Dust ($b.sources.CommonFolder.items.Count -eq 0 -and $b.sources.UserPath.items.Count -eq 1) 'Empty and singleton arrays'
    $diff = Compare-DustSnapshot $a $b
    Assert-Dust (!$diff.changes.Count -and !$diff.failures.Count) 'Round trip unchanged'
    $b.sources.UserPath.items[0].detail = '位置 2'
    $b.sources.UserRun.items = @()
    $b.sources.MachineApps.items[0].detail = '2.0'
    $b.sources.Tasks.items += New-DustItem '\new' '\new' 'enabled'
    $diff = Compare-DustSnapshot $a $b
    Assert-Dust ($diff.changes.Count -eq 4 -and @($diff.changes | Where-Object kind -eq '变化').Count -eq 2 -and
        ($diff.changes | Where-Object kind -eq '消失').source -eq 'UserRun' -and
        ($diff.changes | Where-Object kind -eq '新增').source -eq 'Tasks') 'Add, remove, version and PATH order'
    function Get-DustItems($Source) {
        if ($Source -eq 'Tasks') { New-DustItem 'partial' 'partial' ''; throw 'access denied' }
    }
    $c = New-DustSnapshot '失败测试'
    $c.sources.PSObject.Properties.Remove('UserRun')
    foreach ($diff in @((Compare-DustSnapshot $a $c),(Compare-DustSnapshot $c $a))) {
        Assert-Dust ($diff.failures.Count -eq 2 -and ($diff.failures -join '') -match '采集失败' -and
            !($diff.changes | Where-Object source -in 'Tasks','UserRun')) 'Failed, partial and missing sources excluded'
    }
    Save-DustSnapshot $dir $c
    Assert-Dust (@(Get-DustList $dir).Count -eq 2) 'List two snapshots'
    $rejected = $false
    try { Get-DustPath $dir '..\config' } catch { $rejected = $true }
    Assert-Dust $rejected 'Reject path traversal'
    [IO.File]::WriteAllText((Get-DustPath $dir $a.id),'{')
    Assert-Dust (@(Get-DustList $dir | Where-Object broken).Count -eq 1) 'Damaged snapshot identified'
    Write-Host "PowerShell $($PSVersionTable.PSVersion) syntax and tests passed"
} finally {
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
