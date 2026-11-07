Set-StrictMode -Version Latest

function Get-CodexGuiActionSpec {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RootPath, [Parameter(Mandatory)][ValidateSet('Launch','Panel')][string]$Action)
    $root = [IO.Path]::GetFullPath($RootPath)
    $scriptName = if ($Action -eq 'Launch') { 'Start-CodexWithProxy.ps1' } else { 'Start-CodexPerformanceMonitor.ps1' }
    $scriptPath = Join-Path $root $scriptName
    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw "缺少 $scriptName，请确认启动器文件夹已完整解压。" }
    $self = [Diagnostics.Process]::GetCurrentProcess()
    try { $powershell = $self.MainModule.FileName } finally { $self.Dispose() }
    if ([IO.Path]::GetFileName($powershell) -ine 'pwsh.exe') { $powershell = (Get-Command pwsh.exe -ErrorAction Stop).Source }
    $runner = Join-Path $PSScriptRoot 'Invoke-Action.ps1'
    if (-not (Test-Path -LiteralPath $runner -PathType Leaf)) { throw '图形启动器缺少后台操作文件，请重新完整解压。' }
    $arguments = @('-NoLogo','-NoProfile','-NonInteractive','-File',$runner,'-RootPath',$root,'-Action',$Action)
    if ($Action -eq 'Panel') { $arguments += '-OpenPanel' }
    [pscustomobject]@{Executable=$powershell;ScriptPath=$scriptPath;Arguments=[string[]]$arguments;WorkingDirectory=$root}
}

function Set-CodexGuiStatus {
    param($Context, [string]$State, [string]$Title, [string]$Description)
    $Context.State = $State
    $Context.Controls.StatusTitle.Text = $Title
    $Context.Controls.StatusDescription.Text = $Description
    $color = switch ($State) { 'running' { '#F6C6E6' } 'success' { '#B9F0E9' } 'error' { '#FFBACF' } default { '#FFE2AA' } }
    $Context.Controls.StatusDot.Fill = [Windows.Media.BrushConverter]::new().ConvertFromString($color)
}

function Show-CodexGuiWindow {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Context)
    if ($Context.Closed) { return }
    $Context.CloseWhenIdle = $false
    $Context.Window.Show()
    if ($Context.Window.WindowState -eq [Windows.WindowState]::Minimized) { $Context.Window.WindowState = [Windows.WindowState]::Normal }
    [void]$Context.Window.Activate()
}

function Start-CodexGuiAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)][ValidateSet('Launch','Panel')][string]$Action)
    if ($Context.Busy) { return }
    try {
        $specification = Get-CodexGuiActionSpec -RootPath $Context.RootPath -Action $Action
        $Context.Action = $Action
        $Context.Lines.Clear()
        $Context.FailureText = ''
        $Context.Controls.DetailsText.Text = ''
        $Context.Controls.LaunchButton.IsEnabled = $false
        $Context.Controls.PanelButton.IsEnabled = $false
        $Context.Controls.ActionProgress.IsIndeterminate = $true
        $Context.Controls.ActionProgress.Visibility = [Windows.Visibility]::Visible
        $Context.Busy = $true
        $title = if ($Action -eq 'Launch') { '正在启动 Codex…' } else { '正在打开检测面板…' }
        Set-CodexGuiStatus $Context 'running' $title '操作正在后台进行，请稍候。'
        $Context.Job = [CodexMonitorGui.ActionJob]::Start($specification.Executable, $specification.Arguments, $specification.WorkingDirectory)
    }
    catch {
        $Context.Job = $null
        $Context.Busy = $false
        $Context.LastResultCode = 1
        $Context.Controls.LaunchButton.IsEnabled = $true
        $Context.Controls.PanelButton.IsEnabled = $true
        $Context.Controls.ActionProgress.Visibility = [Windows.Visibility]::Collapsed
        Set-CodexGuiStatus $Context 'error' '操作未能开始' $_.Exception.Message
        $Context.Controls.DetailsText.Text = $_.Exception.Message
    }
}

function Update-CodexGuiState {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Context)
    if (-not $Context.Job) { return }
    # 先取得完成标记，再排空队列；避免恰在排空后退出时漏读最后一条错误。
    $completed = $Context.Job.IsCompleted
    foreach ($item in $Context.Job.DrainOutput()) {
        $line = [regex]::Replace($item.Text, '\x1b\[[0-?]*[ -/]*[@-~]', '').Trim()
        if (-not $line) { continue }
        $Context.Lines.Add($line)
        while ($Context.Lines.Count -gt 120) { $Context.Lines.RemoveAt(0) }
        if ($line -match '^(?:启动失败|打开失败|操作失败)[：:]\s*(.+)') { $Context.FailureText = $Matches[1] }
        elseif ($item.IsError -and $line -notmatch '^\s*(?:At |Line |\+|~|CategoryInfo|FullyQualifiedErrorId)') { $Context.FailureText = $line }
        if ($line -match '运行环境准备：(\d+)/(\d+)') {
            $Context.Controls.StatusDescription.Text = $line
            if ([double]$Matches[2] -gt 0) {
                $Context.Controls.ActionProgress.IsIndeterminate = $false
                $Context.Controls.ActionProgress.Value = [math]::Min(100, [double]$Matches[1] / [double]$Matches[2] * 100)
            }
        }
        elseif ($line -match '正在等待 Codex 窗口，已用 (\d+) 秒') {
            $Context.Controls.StatusDescription.Text = "正在等待 Codex 窗口 · 已用 $($Matches[1]) 秒。"
            $Context.Controls.ActionProgress.IsIndeterminate = $true
        }
        elseif ($line -match '正在检查运行环境缓存') { $Context.Controls.StatusDescription.Text = '正在检查运行环境，更新后的首次准备可能需要一点时间。' }
        elseif ($line -match '正在请求显示 Codex 窗口') { $Context.Controls.StatusDescription.Text = '正在唤起已有的 Codex 窗口。' }
    }
    $detail = $Context.Lines -join [Environment]::NewLine
    if ($detail.Length -gt 24000) { $detail = $detail.Substring($detail.Length - 24000) }
    $Context.Controls.DetailsText.Text = $detail
    $Context.Controls.DetailsText.ScrollToEnd()
    if (-not $completed) { return }
    $Context.LastResultCode = $Context.Job.ExitCode
    $Context.Job.Dispose()
    $Context.Job = $null
    $Context.Busy = $false
    $Context.Controls.LaunchButton.IsEnabled = $true
    $Context.Controls.PanelButton.IsEnabled = $true
    $Context.Controls.ActionProgress.Visibility = [Windows.Visibility]::Collapsed
    if ($Context.LastResultCode -eq 0) {
        $title = if ($Context.Action -eq 'Launch') { '启动流程已完成' } else { '已请求打开检测面板' }
        $description = if ($Context.Action -eq 'Launch') { '启动器已退到后台，再次双击快捷方式可以唤回。' } else { '面板会在默认浏览器打开，关闭启动器不影响后台采集。' }
        Set-CodexGuiStatus $Context 'success' $title $description
    }
    else {
        $description = if ($Context.FailureText) { $Context.FailureText } else { "操作退出，代码 $($Context.LastResultCode)。可展开详细输出核对原因后重试。" }
        if ($description.Length -gt 230) { $description = $description.Substring(0,230) + '…（详见输出）' }
        Set-CodexGuiStatus $Context 'error' '本次操作没有完成' $description
    }
    if ($Context.CloseWhenIdle) { $Context.Window.Close() }
    elseif ($Context.LastResultCode -eq 0 -and $Context.Action -eq 'Launch') { $Context.Window.Hide() }
}

function New-CodexGuiWindow {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RootPath)
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) { throw '图形启动器需要 STA 线程，请使用 Codex启动器.exe 打开。' }
    Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase
    if (-not ('CodexMonitorGui.ActionJob' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'ActionJob.cs') }
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $reader = [Xml.XmlReader]::Create((Join-Path $PSScriptRoot 'Launcher.xaml'), $settings)
    try { $window = [Windows.Markup.XamlReader]::Load($reader) } finally { $reader.Dispose() }
    $controls = @{}
    foreach ($name in @('LaunchButton','PanelButton','StatusTitle','StatusDescription','StatusDot','ActionProgress','DetailsText','DetailsExpander','CloseButton','MinimizeButton','TitleBar')) {
        $control = $window.FindName($name)
        if (-not $control) { throw "界面缺少控件：$name" }
        $controls[$name] = $control
    }
    $root = [IO.Path]::GetFullPath($RootPath)
    $icon = Join-Path $root 'codex启动器.ico'
    if (Test-Path -LiteralPath $icon -PathType Leaf) { $window.Icon = [Windows.Media.Imaging.BitmapFrame]::Create([uri]$icon) }
    $context = [pscustomobject]@{Window=$window;Controls=$controls;RootPath=$root;Job=$null;Busy=$false;Action='';State='ready';FailureText='';LastResultCode=$null;Lines=[Collections.Generic.List[string]]::new();CloseWhenIdle=$false;Application=$null;Timer=$null;Closed=$false}
    $controls.LaunchButton.Add_Click({ Start-CodexGuiAction -Context $context -Action Launch }.GetNewClosure())
    $controls.PanelButton.Add_Click({ Start-CodexGuiAction -Context $context -Action Panel }.GetNewClosure())
    $controls.CloseButton.Add_Click({ $context.Window.Close() }.GetNewClosure())
    $controls.MinimizeButton.Add_Click({ $context.Window.WindowState = [Windows.WindowState]::Minimized }.GetNewClosure())
    $controls.TitleBar.Add_MouseLeftButtonDown({
        param($sender,$eventArgs)
        if ($eventArgs.OriginalSource -is [Windows.Controls.Button]) { return }
        if ($eventArgs.LeftButton -eq [Windows.Input.MouseButtonState]::Pressed) { $context.Window.DragMove() }
    }.GetNewClosure())
    $window.Add_Closing({
        param($sender,$eventArgs)
        if ($context.Busy) {
            $eventArgs.Cancel = $true
            $context.CloseWhenIdle = $true
            $context.Window.Hide()
        }
    }.GetNewClosure())
    $window.Add_Closed({
        $context.Closed = $true
        if ($context.Timer) { $context.Timer.Stop() }
        if ($context.Application) { $context.Application.Shutdown() }
    }.GetNewClosure())
    $window.Add_IsVisibleChanged({
        if ($context.Timer) {
            $milliseconds = if (-not $context.Busy -and -not $context.Window.IsVisible) { 1000 } else { 100 }
            $context.Timer.Interval = [TimeSpan]::FromMilliseconds($milliseconds)
        }
    }.GetNewClosure())
    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(100)
    $timer.Add_Tick({ Update-CodexGuiState -Context $context }.GetNewClosure())
    $context.Timer = $timer
    return $context
}

function Export-CodexGuiPreview {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)][string]$Path)
    $size = [Windows.Size]::new($Context.Window.Width, $Context.Window.Height)
    $visual = $Context.Window.Content
    $visual.Measure($size)
    $visual.Arrange([Windows.Rect]::new(0,0,$size.Width,$size.Height))
    $visual.UpdateLayout()
    $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new([int]$size.Width,[int]$size.Height,96,96,[Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($visual)
    $encoder = [Windows.Media.Imaging.PngBitmapEncoder]::new()
    $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.File]::Create([IO.Path]::GetFullPath($Path))
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
}

Export-ModuleMember -Function Get-CodexGuiActionSpec,Start-CodexGuiAction,Update-CodexGuiState,New-CodexGuiWindow,Show-CodexGuiWindow,Export-CodexGuiPreview
