$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$launcherPath = Join-Path $projectRoot 'Start-CodexWithProxy.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($launcherPath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw '启动器语法错误。' }
$definition = $ast.Find({ param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Start-CodexSessionMonitoring'
}, $true)
if (-not $definition) { throw '已有后台实例必须在等待窗口之前恢复监测，不能等窗口超时后直接退出。' }
. ([scriptblock]::Create($definition.Extent.Text))

function Assert-Condition([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Write-LauncherLog { param($Message, $Level) $script:messages.Add($Message) }
function Get-CodexStartupBackgroundRoot {
    param($CodexExecutable, $LaunchStartedAt, $ProxyUri)
    Assert-Condition ($CodexExecutable -eq 'C:\fixture\ChatGPT.exe' -and $ProxyUri -eq 'http://127.0.0.1:23456') '监测恢复必须核对原会话的可执行文件与固定入口。'
    $script:verifiedRoot
}
function Start-ConnectionWatchdog {
    param($RootProcessId, $CodexExecutable, $ProxyUri, $ProxyMode, $RelayStatePath)
    Assert-Condition ($RootProcessId -eq 101 -and $CodexExecutable -eq 'C:\fixture\ChatGPT.exe' -and $ProxyUri -eq 'http://127.0.0.1:23456' -and $ProxyMode -eq 'System' -and $RelayStatePath -eq 'C:\fixture\relay.json') '恢复的连接监测使用了错误的进程或入口。'
    $script:watchdogStarts++
    if ($script:watchdogFails) { throw 'watchdog fixture failure' }
}
function Start-Process { throw '隔离测试不允许启动系统进程。' }
function Stop-Process { throw '隔离测试不允许终止系统进程。' }
function Reset-Fixture {
    $script:verifiedRoot = [pscustomobject]@{ Id = 101; Path = 'C:\fixture\ChatGPT.exe' }
    $script:watchdogStarts = 0
    $script:performanceStarts = 0
    $script:watchdogFails = $false
    $script:performanceFails = $false
    $script:messages = [Collections.Generic.List[string]]::new()
}
$relay = [pscustomobject]@{ ClientProxyUri = 'http://127.0.0.1:23456'; StatePath = 'C:\fixture\relay.json' }
function Invoke-RecoveryFixture {
    param([object]$RelayValue = $relay, [switch]$NoWatchdog, [switch]$NoPerformanceMonitor)
    Start-CodexSessionMonitoring -CodexExecutable 'C:\fixture\ChatGPT.exe' -Relay $RelayValue -ProxyMode System `
        -NoWatchdog:$NoWatchdog -NoPerformanceMonitor:$NoPerformanceMonitor -StartPerformanceMonitor {
            $script:performanceStarts++
            if ($script:performanceFails) { throw 'performance fixture failure' }
            [pscustomobject]@{ ProcessId = 303 }
        }
}

Reset-Fixture
Invoke-RecoveryFixture
Assert-Condition ($script:performanceStarts -eq 1 -and $script:watchdogStarts -eq 1) '后台进程尚无窗口时应先恢复两项监测。'
Reset-Fixture
Invoke-RecoveryFixture -RelayValue $null
Assert-Condition ($script:performanceStarts -eq 1 -and $script:watchdogStarts -eq 0) '未绑定固定入口时，应保留性能采集，但不能猜测连接监测的入口。'
Reset-Fixture
$script:verifiedRoot = $null
Invoke-RecoveryFixture
Assert-Condition ($script:performanceStarts -eq 1 -and $script:watchdogStarts -eq 0) '无法核对进程身份时不能绑定连接监测，性能面板仍应可用。'
Reset-Fixture
Invoke-RecoveryFixture -NoWatchdog
Assert-Condition ($script:performanceStarts -eq 1 -and $script:watchdogStarts -eq 0) 'NoWatchdog 被恢复路径绕过。'
Reset-Fixture
Invoke-RecoveryFixture -NoPerformanceMonitor
Assert-Condition ($script:performanceStarts -eq 0 -and $script:watchdogStarts -eq 1) 'NoPerformanceMonitor 被恢复路径绕过。'
Reset-Fixture
Invoke-RecoveryFixture -NoWatchdog -NoPerformanceMonitor
Assert-Condition ($script:performanceStarts -eq 0 -and $script:watchdogStarts -eq 0) '禁用监测时仍启动了监测服务。'
Reset-Fixture
$script:performanceFails = $true
Invoke-RecoveryFixture
Assert-Condition ($script:watchdogStarts -eq 1) '性能监测失败阻断了连接监测或后续唤窗。'
Reset-Fixture
$script:watchdogFails = $true
Invoke-RecoveryFixture
Assert-Condition ($script:performanceStarts -eq 1) '连接监测失败阻断了性能面板或后续唤窗。'

# 检查实际启动路径的执行顺序，防止辅助函数存在却未被主流程调用。
$mainTry = @($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] })[-1]
$existingBranches = @($mainTry.FindAll({ param($node)
    $node -is [Management.Automation.Language.IfStatementAst] -and
    $node.Clauses[0].Item1.Extent.Text -eq '$existingProcesses.Count -gt 0'
}, $true))
Assert-Condition ($existingBranches.Count -eq 2) '未找到两个已有实例入口。'
foreach ($branch in $existingBranches) {
    $calls = @($branch.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true))
    Assert-Condition (@($calls | Where-Object { $_.GetCommandName() -eq 'Open-CodexMonitoredExistingWindow' }).Count -eq 1) '已有实例入口没有经过带监测的启动处理。'
}
$recovery = $ast.Find({ param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Open-CodexMonitoredExistingWindow'
}, $true)
Assert-Condition ($recovery.Extent.Text.IndexOf('Start-CodexSessionMonitoring') -lt $recovery.Extent.Text.IndexOf('Open-CodexExistingWindow')) '已有实例必须先恢复监测，再等待窗口。'
. ([scriptblock]::Create($recovery.Extent.Text))
$newLaunch = @($mainTry.FindAll({ param($node)
    $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-CodexSessionMonitoring'
}, $true) | Where-Object { $_.Parent.Extent.Text -match 'LaunchStartedAt' })
Assert-Condition ($newLaunch.Count -eq 1) '新启动也必须在等待窗口前启用独立监测。'

# 执行真实的已有实例分支，让窗口检查实际超时；服务与进程均由受控夹具提供。
Import-Module (Join-Path $projectRoot 'CodexStartup.psm1') -Force
$confirm = $ast.Find({ param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Confirm-CodexWindowReady'
}, $true)
. ([scriptblock]::Create($confirm.Extent.Text))
function Restore-CodexProxyRelay { param($CodexExecutable,$ProxyMode,$InitialProxyUri) $relay }
function Get-RunningCodexProcesses {
    param($ExecutablePath,[switch]$IncludeOtherVersions)
    [pscustomobject]@{ Id = 101; MainWindowHandle = 0; Responding = $true; StartTime = [datetime]::UnixEpoch }
}
function Request-CodexWindowActivation { param($Processes) $script:activationRequests++ }
function Open-CodexExistingWindow {
    param($GetProcesses,$RequestActivation,$OnProgress)
    CodexStartup\Open-CodexExistingWindow -GetProcesses $GetProcesses -RequestActivation $RequestActivation `
        -OnProgress $OnProgress -TimeoutSeconds 0
}
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('codex-window-timeout-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixtureRoot)
$collectorPath = Join-Path $fixtureRoot 'Start-CodexPerformanceMonitor.ps1'
$markerPath = Join-Path $fixtureRoot 'performance-requested.txt'
try {
    '[IO.File]::WriteAllText((Join-Path $PSScriptRoot ''performance-requested.txt''), ''ready'', [Text.UTF8Encoding]::new($false)); [pscustomobject]@{ ProcessId = 303 }' |
        Set-Content -LiteralPath $collectorPath -Encoding utf8
    Reset-Fixture
    $script:activationRequests = 0
    $codexExecutable = 'C:\fixture\ChatGPT.exe'
    $scriptRoot = $fixtureRoot
    $proxyMode = 'System'
    $proxyUri = 'http://127.0.0.1:7890'
    $NoWatchdog = $false
    $NoPerformanceMonitor = $false
    $windowProgress = { param($progress) }
    $existingProcesses = @(Get-RunningCodexProcesses -ExecutablePath $codexExecutable)
    $branchText = ($existingBranches[0].Clauses[0].Item2.Statements |
        Where-Object { $_ -isnot [Management.Automation.Language.ExitStatementAst] } |
        ForEach-Object { $_.Extent.Text }) -join "`n"
    $startupFailed = $false
    try { . ([scriptblock]::Create($branchText)) }
    catch {
        if ($_.Exception.Message -notmatch '启动未完成') { throw }
        $startupFailed = $true
    }
    Assert-Condition ($startupFailed -and $script:activationRequests -eq 1) '必须实际请求唤窗，并将持续无窗口报告为启动未完成。'
    Assert-Condition ((Test-Path -LiteralPath $markerPath) -and $script:watchdogStarts -eq 1) '已有实例窗口超时后没有保留性能与连接监测。'
}
finally {
    foreach ($path in @($collectorPath,$markerPath)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
    Remove-Item -LiteralPath $fixtureRoot
}
Write-Host 'Startup monitoring recovery passed: verified root, unbound sessions, disabled options, service failures and launch ordering.'
