$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $projectRoot 'CodexStartup.psm1') -Force
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $projectRoot 'Start-CodexWithProxy.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw '启动器语法错误。' }
foreach ($name in @('Request-CodexWindowActivation','Open-CodexMonitoredExistingWindow','Complete-CodexStartup','Confirm-CodexWindowReady')) {
    $definition = $ast.Find({ param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $true)
    if (-not $definition) { throw ('缺少实际启动处理函数：'+$name) }
    . ([scriptblock]::Create($definition.Extent.Text))
}
function Assert-Condition([bool]$Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function Write-LauncherLog { param($Message,$Level) }
$script:executable = 'C:\Program Files\WindowsApps\OpenAI.Codex_fixture\app\ChatGPT.exe'
$script:proxyUri = 'http://127.0.0.1:23456'
function Reset-Fixture([string]$Mode) {
    $script:mode = $Mode
    $script:queries = 0
    $script:prepared = 0
    $script:starts = 0
    $script:restores = 0
    $script:bindings = @()
    $script:watchdogs = @()
    $script:performance = 0
    $script:oldRoot = [pscustomobject]@{ Id = 41001; Path = $script:executable; StartTime = [datetime]::UtcNow.AddMinutes(-5); MainWindowHandle = 0; Responding = $true }
    if ($Mode -eq 'ready') { $script:oldRoot.MainWindowHandle = 1234 }
    $script:newRoot = $null
    $script:restoredOriginal = $false
}
function Get-RunningCodexProcesses {
    param($ExecutablePath,[switch]$IncludeOtherVersions)
    Assert-Condition ($ExecutablePath -ceq $script:executable) '查询了夹具以外的程序。'
    $script:queries++
    if ($script:newRoot) { return $script:newRoot }
    if ($script:mode -eq 'gone-before-check') { return }
    if ($script:mode -eq 'gone-before-request' -and $script:queries -ge 2) { return }
    $script:oldRoot
}
function Get-CimInstance {
    param($ClassName,$Filter,$ErrorAction)
    Assert-Condition ($ClassName -eq 'Win32_Process' -and $Filter -eq 'ProcessId = 41001') '查询了夹具以外的进程。'
    [pscustomobject]@{ ProcessId = 41001; CreationDate = $script:oldRoot.StartTime; ExecutablePath = $script:oldRoot.Path; CommandLine = ('"'+$script:executable+'"') }
}
function Initialize-CodexLaunchEnvironment {
    param($CodexExecutable,$UpstreamProxyUri,$ProxyMode,[switch]$NoPerformanceMonitor)
    Assert-Condition ($CodexExecutable -ceq $script:executable -and $UpstreamProxyUri -eq 'http://127.0.0.1:7890') '预备了错误的应用版本或上游。'
    $script:prepared++
    [pscustomobject]@{
        CodexExecutable = $CodexExecutable; ProxyUri = $script:proxyUri
        Relay = [pscustomobject]@{ ClientProxyUri = $script:proxyUri; StatePath = 'C:\fixture\relay.json' }
        GenerationConfiguration = if ($NoPerformanceMonitor) { $null } else { [pscustomobject]@{ Enabled = $true; LaunchId = 'fixture' } }
    }
}
function Start-Process {
    param($FilePath,$ArgumentList,$WorkingDirectory,[switch]$PassThru)
    Assert-Condition ($script:prepared -eq 1 -and $FilePath -ceq $script:executable -and $ArgumentList -eq ('--proxy-server='+$script:proxyUri) -and $PassThru) '进程交接时绕过了缓存、代理准备或可核对的 PID。'
    $script:starts++
    $child = [pscustomobject]@{ Id = 42002; Path = $FilePath; StartTime = [datetime]::UtcNow; MainWindowHandle = 9876; Responding = $true }
    if ($script:mode -eq 'keeps-original') {
        $script:oldRoot.MainWindowHandle = 1234
        $script:restoredOriginal = $true
    }
    else { $script:newRoot = $child }
    $child
}
function Show-CodexProcessWindow { param($Process) $script:restores++; $true }
function Restore-CodexProxyRelay { param($CodexExecutable,$ProxyMode,$InitialProxyUri) $null }
function Start-CodexSessionMonitoring {
    param($CodexExecutable,$Relay,$LaunchStartedAt,$ProxyMode,[switch]$NoWatchdog,[switch]$NoPerformanceMonitor,$StartPerformanceMonitor)
    if (-not $NoPerformanceMonitor) { $null = & $StartPerformanceMonitor }
}
function Get-CodexStartupBackgroundRoot {
    param($CodexExecutable,$LaunchStartedAt,$ProxyUri)
    Assert-Condition ($CodexExecutable -ceq $script:executable -and $ProxyUri -eq $script:proxyUri) '新实例的身份核对使用了错误的入口。'
    if ($script:newRoot -and $script:newRoot.StartTime.ToUniversalTime() -ge $LaunchStartedAt.ToUniversalTime()) { $script:newRoot }
}
function Register-CodexGenerationBinding { param($Configuration,$CodexProcess) $script:bindings += $CodexProcess.Id }
function Start-ConnectionWatchdog { param($RootProcessId,$CodexExecutable,$ProxyUri,$ProxyMode,$RelayStatePath) $script:watchdogs += $RootProcessId }
function Stop-Process { throw '不允许关闭任何系统进程。' }
function Invoke-Fixture {
    param([switch]$Disabled)
    Open-CodexMonitoredExistingWindow -CodexExecutable $script:executable -UpstreamProxyUri 'http://127.0.0.1:7890' `
        -ProxyMode System -NoWatchdog:$Disabled -NoPerformanceMonitor:$Disabled `
        -StartPerformanceMonitor { $script:performance++; [pscustomobject]@{ProcessId=303} }
}
$originalProfile = $env:CODEX_ELECTRON_USER_DATA_PATH
try {
    Remove-Item -LiteralPath 'Env:CODEX_ELECTRON_USER_DATA_PATH' -ErrorAction SilentlyContinue
    foreach ($mode in @('handoff','gone-before-request','gone-before-check')) {
        Reset-Fixture $mode
        $actual = Invoke-Fixture
        Assert-Condition ($actual.Id -eq 42002 -and $script:prepared -eq 1 -and $script:starts -eq 1) "未在同一次操作中完成经过准备的新启动：$mode"
        Assert-Condition ($script:bindings.Count -eq 1 -and $script:bindings[0] -eq 42002 -and $script:watchdogs[0] -eq 42002) "新主进程没有接入正确的监测：$mode"
    }
    Reset-Fixture 'keeps-original'
    $actual = Invoke-Fixture
    Assert-Condition ($actual.Id -eq 41001 -and $script:bindings.Count -eq 0) '唤窗交给原实例后，不应把新采集配置绑定到原实例。'
    Reset-Fixture 'ready'
    $actual = Invoke-Fixture
    Assert-Condition ($actual.Id -eq 41001 -and $script:starts -eq 0 -and $script:prepared -eq 0 -and $script:restores -eq 1) '已有可用窗口时应直接还原，不应重复准备或启动。'
    Reset-Fixture 'handoff'
    $actual = Invoke-Fixture -Disabled
    Assert-Condition ($actual.Id -eq 42002 -and $script:bindings.Count -eq 0 -and $script:watchdogs.Count -eq 0 -and $script:performance -eq 0) '进程交接绕过了监测禁用选项。'
    Write-Host 'Existing launch passed: process handoff, both exit windows, new monitoring binding and preserved original session.'
}
finally {
    if ($null -eq $originalProfile) { Remove-Item -LiteralPath 'Env:CODEX_ELECTRON_USER_DATA_PATH' -ErrorAction SilentlyContinue }
    else { $env:CODEX_ELECTRON_USER_DATA_PATH = $originalProfile }
}
