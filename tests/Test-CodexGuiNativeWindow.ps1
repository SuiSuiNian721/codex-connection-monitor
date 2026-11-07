[CmdletBinding()]
param([string]$PowerShellSearchPath)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CodexGuiNativeVisibility {
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr window);
}
'@
$root = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('codex-gui-native-' + [guid]::NewGuid().ToString('N') + ' 中文')
$hostProcess = $null
$bootstrap = $null
$second = $null
function Find-GuiElement($Window, [string]$Id) {
    $condition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty,$Id)
    $Window.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
}
function Wait-NativeGui([scriptblock]$Condition, [string]$Name) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt 18) {
        if (& $Condition) { return }
        Start-Sleep -Milliseconds 100
    }
    throw "原生窗口验证超时：$Name"
}
function Invoke-GuiButton($Element) {
    $pattern = [Windows.Automation.InvokePattern]$Element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern)
    $pattern.Invoke()
}
try {
    New-Item -ItemType Directory -Path $fixture | Out-Null
    foreach ($file in @('Codex启动器.exe','Start-CodexLauncherGui.ps1','codex启动器.ico')) { Copy-Item -LiteralPath (Join-Path $root $file) -Destination (Join-Path $fixture $file) }
    Copy-Item -LiteralPath (Join-Path $root 'launcher-gui') -Destination (Join-Path $fixture 'launcher-gui') -Recurse
    $xamlPath = Join-Path $fixture 'launcher-gui\Launcher.xaml'
    $document = [Xml.XmlDocument]::new()
    $document.PreserveWhitespace = $true
    $document.Load($xamlPath)
    $document.DocumentElement.SetAttribute('WindowStartupLocation','Manual')
    $document.DocumentElement.SetAttribute('Left','-30000')
    $document.DocumentElement.SetAttribute('Top','-30000')
    $document.DocumentElement.SetAttribute('ShowInTaskbar','False')
    $settings = [Xml.XmlWriterSettings]::new()
    $settings.Encoding = [Text.UTF8Encoding]::new($false)
    $writer = [Xml.XmlWriter]::Create($xamlPath,$settings)
    try { $document.Save($writer) } finally { $writer.Dispose() }
    @'
$null = Get-Command pwsh.exe -ErrorAction Stop
Add-Content -LiteralPath (Join-Path $PSScriptRoot 'calls.txt') -Value 'Launch' -Encoding utf8
Write-Host '正在检查运行环境缓存。'
Start-Sleep -Milliseconds 1200
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'fail-launch')) {
    Write-Host '启动失败：假后端未打开窗口。'
    exit 9
}
Add-Content -LiteralPath (Join-Path $PSScriptRoot 'calls.txt') -Value 'LaunchComplete' -Encoding utf8
Write-Host 'Codex 窗口已打开。'
exit 0
'@ | Set-Content -LiteralPath (Join-Path $fixture 'Start-CodexWithProxy.ps1') -Encoding utf8
    @'
param([switch]$OpenPanel)
Add-Content -LiteralPath (Join-Path $PSScriptRoot 'calls.txt') -Value ('Panel:' + $OpenPanel.IsPresent) -Encoding utf8
exit 0
'@ | Set-Content -LiteralPath (Join-Path $fixture 'Start-CodexPerformanceMonitor.ps1') -Encoding utf8
    $hostPath = Join-Path $fixture 'Start-CodexLauncherGui.ps1'
    $startInfo = [Diagnostics.ProcessStartInfo]::new((Join-Path $fixture 'Codex启动器.exe'))
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.EnvironmentVariables['PATH'] = if ($PowerShellSearchPath) { $PowerShellSearchPath } else { Join-Path $env:WINDIR 'System32' }
    $bootstrap = [Diagnostics.Process]::Start($startInfo)
    Wait-NativeGui {
        $records = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'pwsh.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($hostPath,[StringComparison]::OrdinalIgnoreCase) -ge 0 })
        if ($records.Count -eq 1) {
            $script:nativeTestProcess = Get-Process -Id $records[0].ProcessId
            $condition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty,[int]$records[0].ProcessId)
            $script:nativeTestWindow = [Windows.Automation.AutomationElement]::RootElement.FindFirst([Windows.Automation.TreeScope]::Children,$condition)
            return $null -ne $script:nativeTestWindow
        }
        return $false
    } 'window-created'
    $hostProcess = $script:nativeTestProcess
    $window = $script:nativeTestWindow
    $windowHandle = [IntPtr]$window.Current.NativeWindowHandle
    Wait-NativeGui { $null -ne (Find-GuiElement $window 'LaunchCodexButton') } 'buttons-accessible'
    $launch = Find-GuiElement $window 'LaunchCodexButton'
    $panel = Find-GuiElement $window 'OpenPanelButton'
    Invoke-GuiButton $launch
    Wait-NativeGui { -not $launch.Current.IsEnabled -and -not $panel.Current.IsEnabled } 'busy-buttons-disabled'
    Wait-NativeGui { -not [CodexGuiNativeVisibility]::IsWindowVisible($windowHandle) } 'successful-launch-hidden'
    if ($hostProcess.HasExited) { throw '成功后应隐藏到后台，不能结束 GUI 宿主。' }
    if ((Get-Content -LiteralPath (Join-Path $fixture 'calls.txt'))[-1] -ne 'LaunchComplete') { throw '尚未完成启动就隐藏了窗口。' }
    $second = Start-Process -FilePath (Join-Path $fixture 'Codex启动器.exe') -WindowStyle Hidden -PassThru
    if (-not $second.WaitForExit(5000)) { throw '再次打开应由已有 GUI 接收唤回事件。' }
    Wait-NativeGui {
        $condition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty,[int]$hostProcess.Id)
        $script:restoredNativeWindow = [Windows.Automation.AutomationElement]::RootElement.FindFirst([Windows.Automation.TreeScope]::Children,$condition)
        return $null -ne $script:restoredNativeWindow
    } 'hidden-window-restored'
    $window = $script:restoredNativeWindow
    $windowHandle = [IntPtr]$window.Current.NativeWindowHandle
    $launch = Find-GuiElement $window 'LaunchCodexButton'
    $panel = Find-GuiElement $window 'OpenPanelButton'
    $records = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'pwsh.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($hostPath,[StringComparison]::OrdinalIgnoreCase) -ge 0 })
    if ($records.Count -ne 1 -or $records[0].ProcessId -ne $hostProcess.Id) { throw '重复打开没有复用原 GUI。' }
    Invoke-GuiButton $panel
    Wait-NativeGui { (Find-GuiElement $window 'StatusTitle').Current.Name -eq '已请求打开检测面板' } 'panel-completed'
    if (-not [CodexGuiNativeVisibility]::IsWindowVisible($windowHandle)) { throw '打开面板后不应隐藏启动器。' }
    if ((Get-Content -LiteralPath (Join-Path $fixture 'calls.txt'))[-1] -ne 'Panel:True') { throw '原生面板按钮没有传递打开参数。' }
    New-Item -ItemType File -Path (Join-Path $fixture 'fail-launch') | Out-Null
    Invoke-GuiButton $launch
    Wait-NativeGui { (Find-GuiElement $window 'StatusTitle').Current.Name -eq '本次操作没有完成' } 'failed-launch-visible'
    if (-not [CodexGuiNativeVisibility]::IsWindowVisible($windowHandle)) { throw '启动失败后必须保留可见的错误提示。' }
    Remove-Item -LiteralPath (Join-Path $fixture 'fail-launch')
    Invoke-GuiButton $launch
    Wait-NativeGui { -not $launch.Current.IsEnabled } 'second-launch-busy'
    Invoke-GuiButton (Find-GuiElement $window 'CloseLauncherButton')
    if (-not $hostProcess.WaitForExit(12000)) { throw '操作完成后 GUI 没有自然退出。' }
    $calls = @(Get-Content -LiteralPath (Join-Path $fixture 'calls.txt'))
    if (@($calls | Where-Object { $_ -eq 'LaunchComplete' }).Count -ne 2) { throw '关闭 GUI 截断了后台操作。' }
    Write-Host 'Native GUI: launch hides after success, same-PID restore, panel/failure visibility, busy state and close-while-running passed with fake backends.'
}
catch {
    Write-Host ('Native GUI verification failure: ' + $_.Exception.Message)
    throw
}
finally {
    # 原生引导器现在等候宿主退出。先清理本测试拥有的引导器，避免失败清理触发错误对话框。
    foreach ($ownedBootstrap in @($bootstrap,$second)) {
        if ($ownedBootstrap) {
            if (-not $ownedBootstrap.HasExited -and $ownedBootstrap.StartInfo.FileName -eq (Join-Path $fixture 'Codex启动器.exe')) {
                Stop-Process -InputObject $ownedBootstrap -ErrorAction SilentlyContinue
                [void]$ownedBootstrap.WaitForExit(3000)
            }
            $ownedBootstrap.Dispose()
        }
    }
    # 只清理当前测试目录启动的进程，按脚本绝对路径核对，不按进程名批量结束。
    $hostPath = Join-Path $fixture 'Start-CodexLauncherGui.ps1'
    $records = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'pwsh.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($fixture,[StringComparison]::OrdinalIgnoreCase) -ge 0 })
    foreach ($record in $records) {
        if ($record.CommandLine.IndexOf($hostPath,[StringComparison]::OrdinalIgnoreCase) -ge 0 -or $record.CommandLine.IndexOf((Join-Path $fixture 'launcher-gui\Invoke-Action.ps1'),[StringComparison]::OrdinalIgnoreCase) -ge 0) {
            $owned = Get-Process -Id $record.ProcessId -ErrorAction SilentlyContinue
            if ($owned) {
                $null = $owned.Handle
                if ([math]::Abs(($owned.StartTime.ToUniversalTime() - ([datetime]$record.CreationDate).ToUniversalTime()).TotalMilliseconds) -lt 1) {
                    Stop-Process -InputObject $owned -ErrorAction SilentlyContinue
                    [void]$owned.WaitForExit(3000)
                }
            }
        }
    }
    $full = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $full.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($full) -notlike 'codex-gui-native-*') { throw '原生测试目录边界无效。' }
    Remove-Item -LiteralPath $full -Recurse -Force
}
