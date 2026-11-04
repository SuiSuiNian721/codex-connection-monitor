[CmdletBinding()]
param([string]$PreviewPath)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$mutex = $null
$activate = $null
$ownsMutex = $false
$context = $null
try {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) { throw '请双击 Codex启动器.exe，或使用 pwsh -STA 打开图形界面。' }
    Add-Type -AssemblyName PresentationFramework
    Import-Module (Join-Path $root 'launcher-gui\CodexGui.psm1') -Force
    if ($PreviewPath) {
        $preview = New-CodexGuiWindow -RootPath $root
        Export-CodexGuiPreview -Context $preview -Path $PreviewPath
        $preview.Window.Close()
        return
    }
    $key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($root.ToLowerInvariant()))).Substring(0,24)
    $name = "Local\CodexMonitorGui-$key"
    $activate = [Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::AutoReset,$name+'-Activate')
    $mutex = [Threading.Mutex]::new($false,$name)
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { [void]$activate.Set(); return }
    $context = New-CodexGuiWindow -RootPath $root
    $application = [Windows.Application]::new()
    $application.ShutdownMode = [Windows.ShutdownMode]::OnExplicitShutdown
    $context.Application = $application
    $context.Timer.Add_Tick({
        if (-not $context.Closed -and $activate.WaitOne(0)) {
            $context.CloseWhenIdle = $false
            $context.Window.Show()
            if ($context.Window.WindowState -eq [Windows.WindowState]::Minimized) { $context.Window.WindowState = [Windows.WindowState]::Normal }
            [void]$context.Window.Activate()
        }
    }.GetNewClosure())
    $context.Timer.Start()
    [void]$application.Run($context.Window)
}
catch {
    try {
        Add-Type -AssemblyName PresentationFramework
        [void][Windows.MessageBox]::Show($_.Exception.Message,'Codex 启动与检测',[Windows.MessageBoxButton]::OK,[Windows.MessageBoxImage]::Information)
    } catch { Write-Error '图形界面未能初始化，请检查 PowerShell 7 与启动器文件。' }
    exit 1
}
finally {
    if ($context -and $context.Timer) { $context.Timer.Stop() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
    if ($activate) { $activate.Dispose() }
}
