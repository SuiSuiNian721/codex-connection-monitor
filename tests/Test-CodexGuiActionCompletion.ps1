[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Add-Type -Path (Join-Path $root 'launcher-gui\ActionJob.cs')
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('codex-action-completion-' + [guid]::NewGuid().ToString('N'))
$child = $null
$worker = $null
$job = $null
try {
    New-Item -ItemType Directory -Path $fixture | Out-Null
    @'
param([int]$ResultCode)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$info = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
$info.UseShellExecute = $false
$info.CreateNoWindow = $true
foreach ($argument in @('-NoProfile','-NonInteractive','-Command','Start-Sleep -Seconds 60')) { $info.ArgumentList.Add($argument) }
$child = [Diagnostics.Process]::Start($info)
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'child.json'), ([pscustomobject]@{Id=$child.Id;StartTime=$child.StartTime.ToUniversalTime().ToString('o')} | ConvertTo-Json))
[Console]::Out.WriteLine('Codex 窗口已打开。')
[Console]::Error.WriteLine('末尾错误信息')
exit $ResultCode
'@ | Set-Content -LiteralPath (Join-Path $fixture 'worker.ps1') -Encoding utf8
    foreach ($code in @(0,7)) {
        $job = [CodexMonitorGui.ActionJob]::Start((Get-Process -Id $PID).Path,[string[]]@('-NoProfile','-File',(Join-Path $fixture 'worker.ps1'),'-ResultCode',"$code"),$fixture)
        $worker = Get-Process -Id $job.ProcessId
        if (-not $worker.WaitForExit(10000)) { throw '测试工作进程没有退出。' }
        $record = Get-Content -LiteralPath (Join-Path $fixture 'child.json') -Raw -Encoding utf8 | ConvertFrom-Json
        $child = Get-Process -Id $record.Id
        if ($child.StartTime.ToUniversalTime() -ne [datetime]$record.StartTime) { throw '子进程身份不一致。' }
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not $job.IsCompleted -and $watch.Elapsed.TotalSeconds -lt 5) { Start-Sleep -Milliseconds 30 }
        [pscustomobject]@{WorkerExited=$worker.HasExited;ChildRunning=(-not $child.HasExited);JobCompleted=$job.IsCompleted;ResultCode=$code} | ConvertTo-Json -Compress
        if (-not $job.IsCompleted) { throw '工作进程已退出，但后台子进程持有输出管道时，GUI 操作仍未完成。' }
        if ($job.ExitCode -ne $code) { throw '退出码丢失。' }
        $lines = $job.DrainOutput()
        if ('Codex 窗口已打开。' -notin $lines.Text -or '末尾错误信息' -notin $lines.Text) { throw '末尾输出丢失。' }
        if ($child.HasExited) { throw '完成操作不应关闭后台子进程。' }
        Stop-Process -InputObject $child
        [void]$child.WaitForExit(3000)
        $child.Dispose(); $child = $null
        $job.Dispose(); $job = $null
        $worker.Dispose(); $worker = $null
    }
    Write-Host 'Action completion: inherited output handles do not delay success/failure; final output retained; child remains running.'
}
finally {
    if ($child) { if (-not $child.HasExited) { Stop-Process -InputObject $child }; $child.Dispose() }
    if ($worker) { if (-not $worker.HasExited) { Stop-Process -InputObject $worker }; $worker.Dispose() }
    if ($job) { $job.Dispose() }
    $full = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $full.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($full) -notlike 'codex-action-completion-*') { throw '测试目录边界无效。' }
    Remove-Item -LiteralPath $full -Recurse -Force
}
