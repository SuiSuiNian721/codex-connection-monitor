[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$NoWatchdog,
    [switch]$NoPerformanceMonitor,
    [string]$ProxyServerOverride,
    [string]$CodexExecutableOverride
)

$ErrorActionPreference = 'Stop'
$launcherPath = $MyInvocation.MyCommand.Path
$scriptRoot = Split-Path -Parent $launcherPath
$logPath = Join-Path $scriptRoot 'launcher.log'
Import-Module (Join-Path $scriptRoot 'CodexProxyLauncher.psm1') -Force
Import-Module (Join-Path $scriptRoot 'CuaRuntime.psm1') -Force
Import-Module (Join-Path $scriptRoot 'CodexProxyRelay.psm1') -Force
Import-Module (Join-Path $scriptRoot 'CodexStartup.psm1') -Force
$launchMutex = $null
$ownsLaunchMutex = $false

function Write-LauncherLog {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        if ((Test-Path -LiteralPath $logPath) -and (Get-Item -LiteralPath $logPath).Length -ge 1MB) {
            Move-Item -LiteralPath $logPath -Destination ($logPath + '.1') -Force
        }
        Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
    }
    catch { Write-Warning "无法写入启动日志：$($_.Exception.Message)" }
}

function Get-RunningCodexProcesses {
    param([string]$ExecutablePath, [switch]$IncludeOtherVersions)
    $expected = [IO.Path]::GetFullPath($ExecutablePath)
    $processName = [IO.Path]::GetFileNameWithoutExtension($ExecutablePath)
    $names = if ($IncludeOtherVersions) { @($processName, 'ChatGPT', 'Codex') | Select-Object -Unique } else { @($processName) }
    @(Get-Process -Name $names -ErrorAction SilentlyContinue | Where-Object {
        try {
            $_.Path -and (([IO.Path]::GetFullPath($_.Path) -ieq $expected) -or
                ($IncludeOtherVersions -and $_.Path -match '\\WindowsApps\\OpenAI\.Codex_[^\\]+\\app\\(?:ChatGPT|Codex)\.exe$'))
        }
        catch { $false }
    })
}

function Request-CodexWindowActivation {
    param([object[]]$Processes, [scriptblock]$PrepareActivation)
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_ELECTRON_USER_DATA_PATH)) {
        throw '检测到独立的 Codex 配置目录，请从该会话原来的入口唤起窗口；未另开应用。'
    }
    # 单实例锁按桌面配置隔离；同名程序和安装路径相同都不足以确认是同一会话。
    $roots = @()
    foreach ($process in @($Processes)) {
        try {
            if ($process.PSObject.Methods['Refresh']) { $process.Refresh() }
            if ($process.HasExited) { continue }
            $processId = [int]$process.Id
            $executable = [IO.Path]::GetFullPath([string]$process.Path)
            if ($processId -le 0 -or $executable -notmatch '\\WindowsApps\\OpenAI\.Codex_[^\\]+\\app\\(?:ChatGPT|Codex)\.exe$') { throw 'Unverified executable.' }
            $records = @(Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $processId" -ErrorAction Stop)
            if ($records.Count -ne 1) { throw 'Process identity unavailable.' }
            $record = $records[0]
            if ([int]$record.ProcessId -ne $processId -or -not $record.ExecutablePath -or
                [IO.Path]::GetFullPath([string]$record.ExecutablePath) -ine $executable -or
                $null -eq $process.StartTime -or $null -eq $record.CreationDate -or
                [math]::Abs((([datetime]$record.CreationDate).ToUniversalTime() - ([datetime]$process.StartTime).ToUniversalTime()).TotalMilliseconds) -gt 1 -or
                [string]::IsNullOrWhiteSpace([string]$record.CommandLine)) { throw 'Process identity changed or unreadable.' }
        }
        catch {
            throw '无法核对后台 Codex 的进程身份，请从该会话原来的入口唤起窗口；未另开应用。'
        }
        $commandLine = [string]$record.CommandLine
        if ($commandLine -match '(?:^|\s|")--type(?:=|\s|"|$)') { continue }
        if ($commandLine -match '(?:^|\s|")--user-data-dir(?:=|\s|"|$)') {
            throw '检测到 Codex 使用独立配置，请从该会话原来的入口唤起窗口；未另开应用。'
        }
        $roots += $process
    }
    if ($roots.Count -ne 1) {
        throw '无法确认唯一的后台 Codex 主进程，请从该会话原来的入口唤起窗口；未另开应用。'
    }
    $root = $roots[0]
    $windowHandle = 0
    try {
        if ($root.PSObject.Methods['Refresh']) { $root.Refresh() }
        $windowHandle = $root.MainWindowHandle
    }
    catch { } # 退出期间仍允许使用已核对的入口完成准备后的启动。
    if ($windowHandle -ne 0 -and $null -ne $windowHandle) {
        if (Show-CodexProcessWindow -Process $root) {
            Write-LauncherLog "Requested restore of the existing Codex window. RootPID=$($root.Id)"
            return
        }
    }
    # 旧实例可能在显示请求抵达前退出，第二次执行就会成为新的主实例。
    # 所有可能生成新实例的请求都必须完成与正常启动相同的准备。
    if (-not $PrepareActivation) { throw '后台实例尚无窗口，缺少启动准备，未另开应用。' }
    $executable = [IO.Path]::GetFullPath([string]$root.Path)
    $context = & $PrepareActivation $executable
    if (-not $context -or $context.CodexExecutable -ine $executable -or
        $context.ProxyUri -notmatch '^http://127\.0\.0\.1:([0-9]{1,5})$' -or
        [int]$Matches[1] -lt 1 -or [int]$Matches[1] -gt 65535) {
        throw '后台窗口的启动准备结果无法核对，未另开应用。'
    }
    Write-Host '运行环境与监测入口已准备好，正在请求显示 Codex 窗口……'
    $started = Start-Process -FilePath $executable -WorkingDirectory (Split-Path $executable -Parent) `
        -ArgumentList ('--proxy-server=' + $context.ProxyUri) -PassThru
    Write-LauncherLog "Requested prepared activation. PreviousRootPID=$($root.Id) ActivationPID=$($started.Id) Proxy=$($context.ProxyUri)"
    return $started
}

function Confirm-CodexWindowReady {
    param([object]$Result)
    if ($Result.Status -eq 'Ready') { return $Result.Process }
    Write-LauncherLog "Codex window not ready. Status=$($Result.Status) PID(s)=$($Result.ProcessIds -join ',') Seconds=$($Result.ElapsedSeconds)" 'WARN'
    if ($Result.Status -eq 'TimedOut') {
        throw "已等待 $($Result.ElapsedSeconds) 秒，Codex 仍有后台进程，但没有可用窗口（PID：$($Result.ProcessIds -join ',')）。本次启动未完成，后台进程已保留；详细记录见 launcher.log。"
    }
    throw '等待窗口时 Codex 进程已经退出，本次启动未完成；详细记录见 launcher.log。'
}

function Get-CodexStartupBackgroundRoot {
    param(
        [Parameter(Mandatory = $true)][string]$CodexExecutable,
        [Parameter(Mandatory = $true)][datetime]$LaunchStartedAt,
        [Parameter(Mandatory = $true)][string]$ProxyUri
    )
    $expectedPath = [IO.Path]::GetFullPath($CodexExecutable)
    $earliestStart = $LaunchStartedAt.ToUniversalTime().AddMilliseconds(-1)
    $proxyArgument = [regex]::Escape('--proxy-server=' + $ProxyUri)
    $proxyPattern = '(?:^|\s)(?:' + $proxyArgument + '|"' + $proxyArgument + '")(?=\s|$)'
    $candidates = @(foreach ($candidate in @(Get-RunningCodexProcesses -ExecutablePath $CodexExecutable)) {
        try {
            if ($candidate.PSObject.Methods['Refresh']) { $candidate.Refresh() }
            if ($candidate.HasExited -or -not $candidate.Path -or
                [IO.Path]::GetFullPath($candidate.Path) -ine $expectedPath) { continue }
            $startedAt = $candidate.StartTime.ToUniversalTime()
            if ($startedAt -lt $earliestStart) { continue }
            $records = @(Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $($candidate.Id)" -ErrorAction Stop)
            if ($records.Count -ne 1) { continue }
            $record = $records[0]
            if ($record.ProcessId -ne $candidate.Id -or -not $record.ExecutablePath -or
                [IO.Path]::GetFullPath($record.ExecutablePath) -ine $expectedPath -or -not $record.CreationDate) { continue }
            # CIM 的创建时间精度可能低于 Process；仅容许不足 1 ms 的表示差。
            if ([math]::Abs(($record.CreationDate.ToUniversalTime() - $startedAt).TotalMilliseconds) -ge 1) { continue }
            if ([string]::IsNullOrWhiteSpace($record.CommandLine) -or
                $record.CommandLine -match '(?:^|\s)["'']?--(?:type|user-data-dir)(?:=|\s|["'']|$)') { continue }
            # 只接受本次固定代理入口，防止等待期间从其他入口新开的实例被绑定。
            if ($record.CommandLine -notmatch $proxyPattern -or
                [regex]::Matches($record.CommandLine, '(?:^|\s)"?--proxy-server(?:=|\s|"|$)').Count -ne 1) { continue }
            $candidate
        }
        catch { } # 身份无法核对或正好退出时，保留进程但不建立监测绑定。
    })
    if ($candidates.Count -eq 1) { return $candidates[0] }
    return $null
}

function Complete-CodexStartup {
    param(
        [Parameter(Mandatory = $true)][object]$StartupWindow,
        [Parameter(Mandatory = $true)][string]$CodexExecutable,
        [Parameter(Mandatory = $true)][datetime]$LaunchStartedAt,
        [Parameter(Mandatory = $true)][int]$InitialProcessId,
        [object]$GenerationConfiguration,
        [Parameter(Mandatory = $true)][string]$ProxyUri,
        [ValidateSet('System', 'Explicit')][string]$ProxyMode = 'System',
        [string]$RelayStatePath,
        [switch]$NoWatchdog,
        [switch]$NoPerformanceMonitor,
        [Parameter(Mandatory = $true)][scriptblock]$StartPerformanceMonitor
    )
    $rootProcess = $null
    if ($StartupWindow.Status -eq 'Ready') {
        $rootProcess = $StartupWindow.Process
        Write-LauncherLog "Codex window ready with proxy. InitialPID=$InitialProcessId RootPID=$($rootProcess.Id) PID(s)=$($StartupWindow.ProcessIds -join ',')"
    }
    elseif ($StartupWindow.Status -eq 'TimedOut') {
        $rootProcess = Get-CodexStartupBackgroundRoot -CodexExecutable $CodexExecutable -LaunchStartedAt $LaunchStartedAt -ProxyUri $ProxyUri
        if (-not $rootProcess) {
            Write-Host '无法确认本次启动的后台主进程，未绑定新的监测；已有进程已保留。'
            Write-LauncherLog '无法确认本次启动的后台主进程，未绑定新的监测；已有进程已保留。' 'WARN'
        }
    }

    if ($rootProcess) {
        if ($GenerationConfiguration) {
            try {
                Register-CodexGenerationBinding -Configuration $GenerationConfiguration -CodexProcess $rootProcess
                Write-LauncherLog "Realtime output collection bound. RootPID=$($rootProcess.Id)"
            }
            catch {
                Write-LauncherLog '实时输出采集身份注册失败，面板将标明不可核对；Codex 与原连接监测继续运行。' 'WARN'
            }
        }
        if (-not $NoWatchdog) {
            Start-ConnectionWatchdog -RootProcessId $rootProcess.Id -CodexExecutable $CodexExecutable -ProxyUri $ProxyUri -ProxyMode $ProxyMode -RelayStatePath $RelayStatePath
            Write-LauncherLog "Connection watchdog started. RootPID=$($rootProcess.Id)"
        }
        if (-not $NoPerformanceMonitor) {
            try {
                $performanceService = & $StartPerformanceMonitor
                Write-LauncherLog "Performance monitor started in background. PID=$($performanceService.ProcessId)"
            }
            catch {
                Write-LauncherLog '性能监测暂未启动；Codex 和原连接监测继续运行，可稍后单独打开性能面板。' 'WARN'
            }
        }
        if ($StartupWindow.Status -eq 'TimedOut') {
            if ($GenerationConfiguration -or -not $NoWatchdog -or -not $NoPerformanceMonitor) {
                Write-Host '窗口尚未出现，已为确认属于本次启动的后台主进程保留监测。'
                Write-LauncherLog "Startup window timed out; monitoring retained for the verified background root. RootPID=$($rootProcess.Id)" 'WARN'
            }
            else {
                Write-LauncherLog "Startup window timed out; background root verified, monitoring disabled by launch options. RootPID=$($rootProcess.Id)" 'WARN'
            }
        }
    }
    # 超时后的监测不代表窗口就绪，仍须返回启动未完成。
    Confirm-CodexWindowReady -Result $StartupWindow
}

function Start-CodexSessionMonitoring {
    param(
        [Parameter(Mandatory = $true)][string]$CodexExecutable,
        [object]$Relay,
        [datetime]$LaunchStartedAt = [datetime]::UnixEpoch,
        [ValidateSet('System', 'Explicit')][string]$ProxyMode = 'System',
        [switch]$NoWatchdog,
        [switch]$NoPerformanceMonitor,
        [Parameter(Mandatory = $true)][scriptblock]$StartPerformanceMonitor
    )

    # 性能面板可以独立运行，不能以 Codex 窗口是否出现作为启动前提。
    if (-not $NoPerformanceMonitor) {
        try {
            $service = & $StartPerformanceMonitor
            Write-LauncherLog "Performance monitor ready before window wait. PID=$($service.ProcessId)"
            Write-Host '性能监测已在后台就绪；需要查看时，可从原启动菜单按 2 打开面板。'
        }
        catch {
            Write-LauncherLog "Performance monitor preparation failed before window wait. $($_.Exception.Message)" 'WARN'
            Write-Host '性能监测暂未就绪，继续尝试显示 Codex 窗口；原因已记录到 launcher.log。'
        }
    }
    if ($NoWatchdog -or -not $Relay) { return }

    try {
        # 只能恢复已经核对为该入口的唯一主进程；不猜测旧会话的代理参数。
        $root = Get-CodexStartupBackgroundRoot -CodexExecutable $CodexExecutable `
            -LaunchStartedAt $LaunchStartedAt -ProxyUri $Relay.ClientProxyUri
        if (-not $root) {
            Write-LauncherLog 'Window wait monitoring: background root identity is not yet verified; connection monitoring was not attached.' 'WARN'
            return
        }
        Start-ConnectionWatchdog -RootProcessId $root.Id -CodexExecutable $CodexExecutable `
            -ProxyUri $Relay.ClientProxyUri -ProxyMode $ProxyMode -RelayStatePath $Relay.StatePath
        # Watchdog 自身按 PID、路径和创建时间互斥，重复打开不会留下重复监视器。
        Write-LauncherLog "Connection watchdog requested before window wait. RootPID=$($root.Id)"
    }
    catch {
        Write-LauncherLog "Connection monitoring preparation failed before window wait. $($_.Exception.Message)" 'WARN'
        Write-Host '连接监测暂未就绪，继续尝试显示 Codex 窗口；原因已记录到 launcher.log。'
    }
}

function Initialize-GenerationCollection {
    param([string]$RealCliPath, [switch]$Disabled)

    # 仅设置本次启动进程的环境，不修改系统或用户环境变量。
    foreach ($name in @('CODEX_GENERATION_NODE', 'CODEX_GENERATION_SCRIPT', 'CODEX_GENERATION_REAL_CLI',
            'CODEX_GENERATION_STATE_DIR', 'CODEX_GENERATION_LAUNCH_ID', 'CODEX_GENERATION_HOME_KEY')) {
        Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
    }
    Set-Item -LiteralPath 'Env:CODEX_CLI_PATH' -Value $RealCliPath
    if ($Disabled) { return $null }
    try {
        Import-Module (Join-Path $scriptRoot 'GenerationBridge.psm1') -Force
        $generationHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
        $configuration = Get-CodexGenerationConfiguration -RealCliPath $RealCliPath -CodexHome $generationHome -ProjectRoot $scriptRoot
        Set-Item -LiteralPath 'Env:CODEX_GENERATION_NODE' -Value $configuration.NodeExecutable
        Set-Item -LiteralPath 'Env:CODEX_GENERATION_SCRIPT' -Value $configuration.ScriptPath
        Set-Item -LiteralPath 'Env:CODEX_GENERATION_REAL_CLI' -Value $configuration.RealCliPath
        Set-Item -LiteralPath 'Env:CODEX_GENERATION_STATE_DIR' -Value $configuration.StateDirectory
        Set-Item -LiteralPath 'Env:CODEX_GENERATION_LAUNCH_ID' -Value $configuration.LaunchId
        Set-Item -LiteralPath 'Env:CODEX_GENERATION_HOME_KEY' -Value $configuration.HomeKey
        Set-Item -LiteralPath 'Env:CODEX_CLI_PATH' -Value $configuration.ForwarderPath
        return $configuration
    }
    catch {
        foreach ($name in @('CODEX_GENERATION_NODE', 'CODEX_GENERATION_SCRIPT', 'CODEX_GENERATION_REAL_CLI',
                'CODEX_GENERATION_STATE_DIR', 'CODEX_GENERATION_LAUNCH_ID', 'CODEX_GENERATION_HOME_KEY')) {
            Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
        }
        Set-Item -LiteralPath 'Env:CODEX_CLI_PATH' -Value $RealCliPath
        Write-LauncherLog '实时输出采集准备失败；使用原 CLI 继续启动，完成后的消息均速仍可查看。' 'WARN'
        return $null
    }
}

function Start-ConnectionWatchdog {
    param(
        [Parameter(Mandatory = $true)][int]$RootProcessId,
        [Parameter(Mandatory = $true)][string]$CodexExecutable,
        [Parameter(Mandatory = $true)][string]$ProxyUri,
        [ValidateSet('System', 'Explicit')][string]$ProxyMode = 'System',
        [string]$RelayStatePath
    )

    $watchdogPath = Join-Path $scriptRoot 'Watch-CodexConnection.ps1'
    if (-not (Test-Path -LiteralPath $watchdogPath -PathType Leaf)) {
        throw "连接监视器不存在：$watchdogPath"
    }

    $powershell = (Get-Command pwsh.exe -ErrorAction Stop).Source
    $arguments = @(
        '-NoProfile',
        '-WindowStyle', 'Hidden',
        '-ExecutionPolicy', 'Bypass',
        '-File', ('"{0}"' -f $watchdogPath),
        '-RootProcessId', $RootProcessId,
        '-CodexExecutable', ('"{0}"' -f $CodexExecutable),
        '-InitialProxyUri', $ProxyUri,
        '-ProxyMode', $ProxyMode
    )
    if ($RelayStatePath) { $arguments += @('-RelayStatePath', ('"{0}"' -f $RelayStatePath)) }
    Start-Process -FilePath $powershell -ArgumentList $arguments -WindowStyle Hidden | Out-Null
}

function Initialize-CodexLaunchEnvironment {
    param(
        [Parameter(Mandatory = $true)][string]$CodexExecutable,
        [Parameter(Mandatory = $true)][string]$UpstreamProxyUri,
        [ValidateSet('System', 'Explicit')][string]$ProxyMode,
        [switch]$NoPerformanceMonitor
    )

    Write-Host '正在检查运行环境缓存；更新后的首次准备会显示进度，请勿重复点击启动器。'
    Write-LauncherLog "CUA runtime preparation started. Codex=$CodexExecutable"
    $progressState = @{ LastReportedSeconds = -5 }
    try {
        $cuaRuntime = Sync-CodexCuaRuntime -CodexExecutable $CodexExecutable -OnProgress {
            param($progress)
            $percent = if ($progress.TotalFiles -gt 0) { [int](100 * $progress.CompletedFiles / $progress.TotalFiles) } else { 100 }
            Write-Progress -Activity '准备 GPT 运行环境' -Status "$($progress.CompletedFiles)/$($progress.TotalFiles) 个文件" -PercentComplete $percent
            if ($progress.ElapsedSeconds - $progressState.LastReportedSeconds -ge 5) {
                Write-Host "运行环境准备：$($progress.CompletedFiles)/$($progress.TotalFiles) 个文件，已用 $($progress.ElapsedSeconds) 秒。"
                $progressState.LastReportedSeconds = $progress.ElapsedSeconds
            }
        }
    }
    finally { Write-Progress -Activity '准备 GPT 运行环境' -Completed }
    $cacheAction = if ($cuaRuntime.Status -eq 'Reused') { '已校验并复用缓存' } else { '新缓存准备完成' }
    Write-Host "$cacheAction，用时 $($cuaRuntime.ElapsedSeconds) 秒。"
    Write-LauncherLog "CUA runtime ready. Status=$($cuaRuntime.Status) Validation=$($cuaRuntime.Validation) Fingerprint=$($cuaRuntime.Fingerprint) Files=$($cuaRuntime.FileCount) Seconds=$($cuaRuntime.ElapsedSeconds)"
    $runtimeCli = Sync-CodexRuntime -CodexExecutable $CodexExecutable
    Write-Host "Runtime: $runtimeCli"
    Write-LauncherLog "Preflight passed. Proxy=$UpstreamProxyUri Codex=$CodexExecutable"
    $relay = Start-CodexProxyRelay -ProxyMode $ProxyMode -InitialProxyUri $UpstreamProxyUri
    $clientProxyUri = $relay.ClientProxyUri
    Write-Host "客户端固定入口：$clientProxyUri；VPN 上游：$($relay.UpstreamProxyUri)"
    Write-LauncherLog "Proxy relay ready. ClientProxy=$clientProxyUri UpstreamProxy=$($relay.UpstreamProxyUri) Mode=$ProxyMode RelayPID=$($relay.ProcessId)"
    foreach ($name in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy')) {
        Set-Item -Path "Env:$name" -Value $clientProxyUri
    }
    foreach ($name in @('NO_PROXY', 'no_proxy')) {
        Set-Item -Path "Env:$name" -Value 'localhost,127.0.0.1,::1'
    }
    $generation = Initialize-GenerationCollection -RealCliPath $runtimeCli -Disabled:$NoPerformanceMonitor
    [pscustomobject]@{ CodexExecutable = $CodexExecutable; ProxyUri = $clientProxyUri; Relay = $relay; GenerationConfiguration = $generation }
}

function Open-CodexMonitoredExistingWindow {
    param(
        [Parameter(Mandatory = $true)][string]$CodexExecutable,
        [Parameter(Mandatory = $true)][string]$UpstreamProxyUri,
        [ValidateSet('System', 'Explicit')][string]$ProxyMode,
        [switch]$NoWatchdog,
        [switch]$NoPerformanceMonitor,
        [scriptblock]$OnProgress,
        [Parameter(Mandatory = $true)][scriptblock]$StartPerformanceMonitor
    )

    $existingRelay = Restore-CodexProxyRelay -CodexExecutable $CodexExecutable -ProxyMode $ProxyMode -InitialProxyUri $UpstreamProxyUri
    Start-CodexSessionMonitoring -CodexExecutable $CodexExecutable -Relay $existingRelay -ProxyMode $ProxyMode `
        -NoWatchdog:$NoWatchdog -NoPerformanceMonitor:$NoPerformanceMonitor -StartPerformanceMonitor $StartPerformanceMonitor
    $activation = @{ Context = $null; StartedAt = $null; Process = $null }
    $prepare = {
        param($executable)
        $activation.Context = Initialize-CodexLaunchEnvironment -CodexExecutable $executable `
            -UpstreamProxyUri $UpstreamProxyUri -ProxyMode $ProxyMode -NoPerformanceMonitor:$NoPerformanceMonitor
        $activation.StartedAt = [datetime]::UtcNow
        $activation.Context
    }
    $getProcesses = { Get-RunningCodexProcesses -ExecutablePath $CodexExecutable -IncludeOtherVersions }
    $request = {
        # 重新读取，不能沿用用户结束进程之前的快照。
        $running = @(& $getProcesses)
        if ($running.Count -gt 0) {
            $activation.Process = Request-CodexWindowActivation -Processes $running -PrepareActivation $prepare
        }
        else {
            $context = & $prepare $CodexExecutable
            $activation.Process = Start-Process -FilePath $context.CodexExecutable -ArgumentList ('--proxy-server=' + $context.ProxyUri) `
                -WorkingDirectory (Split-Path $context.CodexExecutable -Parent) -PassThru
            Write-LauncherLog "Existing Codex exited before activation; started a prepared instance. PID=$($activation.Process.Id)"
        }
    }
    $window = Open-CodexExistingWindow -GetProcesses $getProcesses -RequestActivation $request -OnProgress $OnProgress
    if ($window.Status -eq 'Exited' -and -not $activation.Context) {
        # 初次窗口检查前旧实例就退出时，也回到准备后的启动路径。
        & $request
        $window = Wait-CodexWindow -GetProcesses $getProcesses -OnProgress $OnProgress
    }
    if ($activation.Context) {
        $context = $activation.Context
        $newRoot = Get-CodexStartupBackgroundRoot -CodexExecutable $context.CodexExecutable `
            -LaunchStartedAt $activation.StartedAt -ProxyUri $context.ProxyUri
        if ($newRoot -and ($window.Status -ne 'Ready' -or $window.Process.Id -eq $newRoot.Id)) {
            Write-LauncherLog "Prepared activation became the new Codex instance. RootPID=$($newRoot.Id)"
            return Complete-CodexStartup -StartupWindow $window -CodexExecutable $context.CodexExecutable `
                -LaunchStartedAt $activation.StartedAt -InitialProcessId $activation.Process.Id -GenerationConfiguration $context.GenerationConfiguration `
                -ProxyUri $context.ProxyUri -ProxyMode $ProxyMode -RelayStatePath $context.Relay.StatePath `
                -NoWatchdog:$NoWatchdog -NoPerformanceMonitor:$NoPerformanceMonitor -StartPerformanceMonitor $StartPerformanceMonitor
        }
        # 显示请求交给了原实例时，保留它原来的实时采集绑定。
        Start-CodexSessionMonitoring -CodexExecutable $context.CodexExecutable -Relay $context.Relay -ProxyMode $ProxyMode `
            -NoWatchdog:$NoWatchdog -NoPerformanceMonitor:$NoPerformanceMonitor -StartPerformanceMonitor $StartPerformanceMonitor
    }
    Confirm-CodexWindowReady -Result $window
}

try {
    if ($ProxyServerOverride) {
        $proxyServer = $ProxyServerOverride
    }
    else {
        $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
        if ([int]$settings.ProxyEnable -ne 1) {
            throw 'Windows 系统代理未启用。请先在代理客户端中开启“系统代理”，不需要开启 TUN。'
        }
        $proxyServer = [string]$settings.ProxyServer
    }

    $proxyUri = ConvertTo-ProxyUri -ProxyServer $proxyServer
    if (-not $proxyUri) {
        throw '无法识别系统代理地址，请使用不含账号密码的本机 HTTP/HTTPS 代理端口。'
    }
    if (([uri]$proxyUri).Scheme -notin @('http', 'https')) {
        throw '连接监视器需要本机 HTTP/HTTPS 代理，请使用代理客户端的 HTTP 或 mixed 端口。'
    }
    if (-not (Test-LocalProxy -ProxyUri $proxyUri)) {
        throw "代理端口没有响应：$proxyUri。请先启动代理客户端。"
    }

    if ($CodexExecutableOverride) {
        $codexExecutable = $CodexExecutableOverride
    }
    else {
        $codexExecutable = Find-CodexExecutable
    }
    if (-not $codexExecutable -or -not (Test-Path -LiteralPath $codexExecutable -PathType Leaf)) {
        throw '未找到 Codex 桌面端。请确认 Codex 已通过 Microsoft Store 正确安装。'
    }

    Write-Host "Proxy : $proxyUri"
    Write-Host "Codex : $codexExecutable"

    $proxyMode = if ($ProxyServerOverride) { 'Explicit' } else { 'System' }
    if ($DryRun) {
        $relayPreview = Start-CodexProxyRelay -ProxyMode $proxyMode -InitialProxyUri $proxyUri -DryRun
        Write-Host "Relay : $($relayPreview.StatePath)（预检，不启动）"
        Write-Host 'DryRun: preflight checks passed; no process was stopped or started.'
        exit 0
    }

    $mutexKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($scriptRoot.ToLowerInvariant()))).Substring(0, 24)
    $launchMutex = [Threading.Mutex]::new($false, "Local\CodexProxyLauncher-$mutexKey")
    try { $ownsLaunchMutex = $launchMutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $ownsLaunchMutex = $true }
    if (-not $ownsLaunchMutex) { throw '另一个启动器正在准备或启动 Codex，请稍候；无需重复点击。' }
    $windowProgress = {
        param($progress)
        Write-Host "正在等待 Codex 窗口，已用 $($progress.ElapsedSeconds) 秒……"
        Write-LauncherLog "Waiting for Codex window. Seconds=$($progress.ElapsedSeconds) PID(s)=$($progress.ProcessIds -join ',')"
    }
    $existingProcesses = @(Get-RunningCodexProcesses -ExecutablePath $codexExecutable -IncludeOtherVersions)
    if ($existingProcesses.Count -gt 0) {
        $null = Open-CodexMonitoredExistingWindow -CodexExecutable $codexExecutable -UpstreamProxyUri $proxyUri -ProxyMode $proxyMode `
            -NoWatchdog:$NoWatchdog -NoPerformanceMonitor:$NoPerformanceMonitor -OnProgress $windowProgress `
            -StartPerformanceMonitor { & (Join-Path $scriptRoot 'Start-CodexPerformanceMonitor.ps1') }
        Write-Host 'Codex 已经运行，已完成窗口与启动状态核对。'
        Write-LauncherLog 'Existing Codex launch path completed.'
        exit 0
    }

    $launchContext = Initialize-CodexLaunchEnvironment -CodexExecutable $codexExecutable `
        -UpstreamProxyUri $proxyUri -ProxyMode $proxyMode -NoPerformanceMonitor:$NoPerformanceMonitor
    $existingProcesses = @(Get-RunningCodexProcesses -ExecutablePath $codexExecutable -IncludeOtherVersions)
    if ($existingProcesses.Count -gt 0) {
        $null = Open-CodexMonitoredExistingWindow -CodexExecutable $codexExecutable -UpstreamProxyUri $proxyUri -ProxyMode $proxyMode `
            -NoWatchdog:$NoWatchdog -NoPerformanceMonitor:$NoPerformanceMonitor -OnProgress $windowProgress `
            -StartPerformanceMonitor { & (Join-Path $scriptRoot 'Start-CodexPerformanceMonitor.ps1') }
        Write-Host '运行环境已准备好，Codex 已由其他入口打开，窗口已显示。'
        exit 0
    }

    $relay = $launchContext.Relay
    $proxyUri = $relay.ClientProxyUri
    $generationConfiguration = $launchContext.GenerationConfiguration

    $launchStartedAt = [datetime]::UtcNow
    $started = Start-Process -FilePath $codexExecutable -ArgumentList "--proxy-server=$proxyUri" -WorkingDirectory (Split-Path $codexExecutable -Parent) -PassThru
    Start-CodexSessionMonitoring -CodexExecutable $codexExecutable -Relay $relay -LaunchStartedAt $launchStartedAt -ProxyMode $proxyMode `
        -NoWatchdog:$NoWatchdog -NoPerformanceMonitor:$NoPerformanceMonitor `
        -StartPerformanceMonitor { & (Join-Path $scriptRoot 'Start-CodexPerformanceMonitor.ps1') }
    $startupWindow = Wait-CodexWindow -GetProcesses {
        Get-RunningCodexProcesses -ExecutablePath $codexExecutable
    } -OnProgress $windowProgress
    $rootProcess = Complete-CodexStartup -StartupWindow $startupWindow -CodexExecutable $codexExecutable `
        -LaunchStartedAt $launchStartedAt -InitialProcessId $started.Id -GenerationConfiguration $generationConfiguration `
        -ProxyUri $proxyUri -ProxyMode $proxyMode -RelayStatePath $relay.StatePath `
        -NoWatchdog:$NoWatchdog -NoPerformanceMonitor:$NoPerformanceMonitor `
        -StartPerformanceMonitor { & (Join-Path $scriptRoot 'Start-CodexPerformanceMonitor.ps1') }
    Write-Host 'Codex 窗口已打开，正在使用固定本地入口；系统代理模式下，新连接会跟随 VPN 上游切换。'
    exit 0
}
catch {
    $message = $_.Exception.Message
    try { Write-LauncherLog $message 'ERROR' } catch { }
    Write-Host "启动失败：$message" -ForegroundColor Red
    exit 1
}
finally {
    if ($ownsLaunchMutex) { $launchMutex.ReleaseMutex() }
    if ($launchMutex) { $launchMutex.Dispose() }
}
