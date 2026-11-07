[CmdletBinding()]
param([string]$PreviewPath)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'launcher-gui\CodexGui.psm1'
if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) { throw 'GUI 功能尚未实现：缺少操作模块。' }
Import-Module $modulePath -Force
$checks = [Collections.Generic.List[string]]::new()
function Assert-Gui($Condition, [string]$Name) {
    if (-not $Condition) { throw "GUI 验证失败：$Name" }
    $checks.Add($Name)
}
function Wait-GuiIdle($Context) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($Context.Busy) {
        Update-CodexGuiState -Context $Context
        if ($watch.Elapsed.TotalSeconds -gt 15) { throw '假后端操作未按时完成。' }
        Start-Sleep -Milliseconds 30
    }
}
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('codex-gui-test-' + [guid]::NewGuid().ToString('N') + ' 空格')
New-Item -ItemType Directory -Path $fixture | Out-Null
try {
    @'
[CmdletBinding()]
param()
$null = Get-Command pwsh.exe -ErrorAction Stop
Add-Content -LiteralPath (Join-Path $PSScriptRoot 'calls.txt') -Value 'Launch' -Encoding utf8
Write-Host '正在检查运行环境缓存；请稍候。'
Write-Host '运行环境准备：1/2 个文件，已用 1 秒。'
Start-Sleep -Milliseconds 450
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'fail-launch')) {
    Write-Host '启动失败：假后端没有确认窗口。'
    exit 9
}
Write-Host 'Codex 窗口已打开。'
exit 0
'@ | Set-Content -LiteralPath (Join-Path $fixture 'Start-CodexWithProxy.ps1') -Encoding utf8
    @'
[CmdletBinding()]
param([switch]$OpenPanel)
Add-Content -LiteralPath (Join-Path $PSScriptRoot 'calls.txt') -Value ('Panel:' + $OpenPanel.IsPresent) -Encoding utf8
Start-Sleep -Milliseconds 100
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'fail-panel')) {
    Write-Host '打开失败：假后端暂时不可用，请稍后重试。'
    exit 7
}
Write-Host '检测面板已请求打开。'
exit 0
'@ | Set-Content -LiteralPath (Join-Path $fixture 'Start-CodexPerformanceMonitor.ps1') -Encoding utf8
    $launch = Get-CodexGuiActionSpec -RootPath $fixture -Action Launch
    $panel = Get-CodexGuiActionSpec -RootPath $fixture -Action Panel
    Assert-Gui ($launch.ScriptPath -eq (Join-Path $fixture 'Start-CodexWithProxy.ps1')) 'launch-target'
    Assert-Gui ($panel.Arguments -contains '-OpenPanel') 'panel-open-argument'
    Assert-Gui ($launch.Arguments -notcontains '-OpenPanel') 'launch-has-no-panel-argument'
    Assert-Gui ($launch.Arguments -contains '-NonInteractive') 'noninteractive-worker'
    Assert-Gui ($launch.Arguments -notcontains '-ExecutionPolicy' -and $launch.Arguments -notcontains 'Bypass') 'worker-respects-execution-policy'
    $rejected = $false
    try { $null = Get-CodexGuiActionSpec -RootPath $fixture -Action 'Other' } catch { $rejected = $true }
    Assert-Gui $rejected 'unknown-action-rejected'

    $context = New-CodexGuiWindow -RootPath $fixture
    $context.Window.Left = -30000
    $context.Window.Top = -30000
    $context.Window.ShowInTaskbar = $false
    $context.Window.Show()
    Assert-Gui ($context.Controls.LaunchButton.Content -ne $null) 'launch-button-present'
    Assert-Gui ($context.Controls.PanelButton.Content -ne $null) 'panel-button-present'
    if ($PreviewPath) { Export-CodexGuiPreview -Context $context -Path $PreviewPath }
    $context.Controls.LaunchButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert-Gui $context.Busy 'click-starts-worker'
    Assert-Gui $context.Window.IsVisible 'window-stays-visible-during-launch'
    Assert-Gui (-not $context.Controls.LaunchButton.IsEnabled -and -not $context.Controls.PanelButton.IsEnabled) 'buttons-disabled-while-busy'
    $context.Controls.LaunchButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Wait-GuiIdle $context
    Assert-Gui ($context.LastResultCode -eq 0 -and $context.State -eq 'success') 'launch-success-exit'
    Assert-Gui (-not $context.Window.IsVisible -and -not $context.Closed) 'successful-launch-hides-without-closing'
    Assert-Gui ($context.Timer.Interval.TotalMilliseconds -eq 1000) 'background-idle-polling-is-reduced'
    Assert-Gui ((Get-Content -LiteralPath (Join-Path $fixture 'calls.txt')).Count -eq 1) 'duplicate-click-not-dispatched'
    if ($context.Controls.DetailsText.Text -notmatch '运行环境准备：1/2') { throw ('中文输出异常：' + ($context.Lines.ToArray() | ConvertTo-Json -Compress -EscapeHandling EscapeNonAscii)) }
    Assert-Gui ($context.Controls.DetailsText.Text -match '运行环境准备：1/2') 'unicode-output-preserved'
    Assert-Gui ($context.Controls.LaunchButton.IsEnabled -and $context.Controls.PanelButton.IsEnabled) 'buttons-reenabled'
    Show-CodexGuiWindow -Context $context
    Assert-Gui ($context.Window.IsVisible -and $context.Timer.Interval.TotalMilliseconds -eq 100) 'activation-restores-window-and-foreground-polling'
    $context.Controls.PanelButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Wait-GuiIdle $context
    Assert-Gui ((Get-Content -LiteralPath (Join-Path $fixture 'calls.txt'))[-1] -eq 'Panel:True') 'panel-button-dispatches-open'
    Assert-Gui $context.Window.IsVisible 'panel-success-keeps-launcher-visible'
    New-Item -ItemType File -Path (Join-Path $fixture 'fail-panel') | Out-Null
    $context.Controls.PanelButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Wait-GuiIdle $context
    Assert-Gui ($context.State -eq 'error' -and $context.LastResultCode -eq 7) 'nonzero-exit-displayed'
    Assert-Gui ($context.Controls.StatusDescription.Text -match '假后端暂时不可用') 'failure-message-readable'
    Assert-Gui $context.Controls.PanelButton.IsEnabled 'retry-remains-available'
    New-Item -ItemType File -Path (Join-Path $fixture 'fail-launch') | Out-Null
    $context.Controls.LaunchButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Wait-GuiIdle $context
    Assert-Gui ($context.LastResultCode -eq 9 -and $context.State -eq 'error' -and $context.Window.IsVisible) 'failed-launch-stays-visible'
    Remove-Item -LiteralPath (Join-Path $fixture 'fail-launch')
    $context.Window.Close()

    $closing = New-CodexGuiWindow -RootPath $fixture
    $closing.Controls.LaunchButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    $closing.Window.Close()
    Assert-Gui ($closing.CloseWhenIdle -and $closing.Busy) 'close-defers-running-worker'
    Wait-GuiIdle $closing
    Assert-Gui ($closing.LastResultCode -eq 0) 'closing-does-not-break-worker'

    $savedPath = $env:PATH
    try {
        $env:PATH = Join-Path $env:WINDIR 'System32'
        $withoutPath = New-CodexGuiWindow -RootPath $fixture
        $withoutPath.Controls.LaunchButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
        Wait-GuiIdle $withoutPath
        Assert-Gui ($withoutPath.LastResultCode -eq 0) 'worker-reuses-powershell-without-injected-path'
        $withoutPath.Window.Close()
    } finally { $env:PATH = $savedPath }

    $exe = Join-Path $projectRoot 'Codex启动器.exe'
    if (Test-Path -LiteralPath $exe -PathType Leaf) {
        $bytes = [IO.File]::ReadAllBytes($exe)
        $peOffset = [BitConverter]::ToInt32($bytes, 0x3c)
        Assert-Gui ([BitConverter]::ToUInt16($bytes, $peOffset + 24 + 68) -eq 2) 'native-gui-subsystem'
    }
    [pscustomobject]@{Passed=$true;Checks=$checks.Count;Names=$checks.ToArray();Source='isolated-fake-backend-no-model-calls';Preview=$PreviewPath} | ConvertTo-Json -Compress
}
finally {
    $full = [IO.Path]::GetFullPath($fixture)
    $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $full.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($full) -notlike 'codex-gui-test-*') { throw '临时测试目录边界不正确。' }
    Remove-Item -LiteralPath $full -Recurse -Force
}
