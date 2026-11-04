function Wait-CodexWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][scriptblock]$GetProcesses,
        [ValidateRange(0, 600)][double]$TimeoutSeconds = 90,
        [ValidateRange(1, 5000)][int]$PollIntervalMilliseconds = 500,
        [scriptblock]$OnProgress
    )

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $lastProgressSeconds = -5
    do {
        $processes = @(& $GetProcesses)
        foreach ($candidate in ($processes | Sort-Object StartTime)) {
            try {
                # Process 会缓存窗口句柄；必须刷新后再检查。MainWindowHandle 排除隐藏窗口。
                if ($candidate.PSObject.Methods['Refresh']) { $candidate.Refresh() }
                if ($candidate.MainWindowHandle -ne 0 -and $candidate.Responding) {
                    return [pscustomobject]@{
                        Status = 'Ready'; Process = $candidate
                        ProcessIds = @($processes | ForEach-Object Id); ElapsedSeconds = [math]::Round($timer.Elapsed.TotalSeconds, 1)
                    }
                }
            }
            catch { } # 子进程可能正好退出；继续检查其他进程。
        }
        $elapsedSeconds = $timer.Elapsed.TotalSeconds
        if ($OnProgress -and $elapsedSeconds - $lastProgressSeconds -ge 5) {
            & $OnProgress ([pscustomobject]@{ ProcessIds = @($processes | ForEach-Object Id); ElapsedSeconds = [int]$elapsedSeconds }) | Out-Null
            $lastProgressSeconds = $elapsedSeconds
        }
        $remainingMilliseconds = ($TimeoutSeconds - $timer.Elapsed.TotalSeconds) * 1000
        if ($remainingMilliseconds -le 0) { break }
        Start-Sleep -Milliseconds ([int][math]::Min($PollIntervalMilliseconds, [math]::Ceiling($remainingMilliseconds)))
    } while ($true)

    [pscustomobject]@{
        Status = if ($processes.Count -gt 0) { 'TimedOut' } else { 'Exited' }
        Process = $null; ProcessIds = @($processes | ForEach-Object Id)
        ElapsedSeconds = [math]::Round($timer.Elapsed.TotalSeconds, 1)
    }
}

function Open-CodexExistingWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][scriptblock]$GetProcesses,
        [Parameter(Mandatory = $true)][scriptblock]$RequestActivation,
        [ValidateRange(0, 600)][double]$TimeoutSeconds = 90,
        [ValidateRange(1, 5000)][int]$PollIntervalMilliseconds = 500,
        [scriptblock]$OnProgress
    )

    $current = Wait-CodexWindow -GetProcesses $GetProcesses -TimeoutSeconds 0
    if ($current.Status -eq 'Exited') { return $current }
    # 最小化或被其他窗口遮挡时仍有句柄；也要请求应用恢复并显示窗口。
    # 请求应用自己的单实例机制显示窗口；请求发送不等于窗口已经出现。
    & $RequestActivation | Out-Null
    Wait-CodexWindow -GetProcesses $GetProcesses -TimeoutSeconds $TimeoutSeconds `
        -PollIntervalMilliseconds $PollIntervalMilliseconds -OnProgress $OnProgress
}

function Show-CodexProcessWindow {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Process)

    if (-not ('CodexStartup.NativeWindow' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace CodexStartup {
    public static class NativeWindow {
        [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr window);
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
        [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr window);
        [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr window, int command);
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    }
}
'@
    }
    try {
        if ($Process.PSObject.Methods['Refresh']) { $Process.Refresh() }
        $window = [IntPtr]$Process.MainWindowHandle
    }
    catch { return $false }
    [uint32]$ownerId = 0
    if ($window -eq [IntPtr]::Zero -or -not [CodexStartup.NativeWindow]::IsWindow($window)) { return $false }
    $null = [CodexStartup.NativeWindow]::GetWindowThreadProcessId($window, [ref]$ownerId)
    if ($ownerId -ne $Process.Id) { throw '窗口所属进程已变化，未操作该窗口。' }
    $command = if ([CodexStartup.NativeWindow]::IsIconic($window)) { 9 } else { 5 }
    if (-not [CodexStartup.NativeWindow]::ShowWindowAsync($window, $command)) { return $false }
    if (-not [CodexStartup.NativeWindow]::SetForegroundWindow($window)) {
        Write-Warning 'Codex 窗口已请求显示，Windows 暂未允许切换前台，可从任务栏打开。'
    }
    return $true
}

Export-ModuleMember -Function Wait-CodexWindow, Open-CodexExistingWindow, Show-CodexProcessWindow
