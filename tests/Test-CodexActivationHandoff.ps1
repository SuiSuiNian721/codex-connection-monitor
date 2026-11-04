$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $projectRoot 'Start-CodexWithProxy.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw '启动器语法错误。' }
$definition = $ast.Find({ param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Request-CodexWindowActivation'
}, $true)
. ([scriptblock]::Create($definition.Extent.Text))
function Assert-Condition([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
$script:executable = 'C:\Program Files\WindowsApps\OpenAI.Codex_fixture\app\ChatGPT.exe'
$script:oldRoot = [pscustomobject]@{ Id = 41001; Path = $script:executable; StartTime = [datetime]::UtcNow.AddMinutes(-5); MainWindowHandle = 0 }
$script:prepared = 0
$script:started = 0
$script:restored = 0
$script:proxyUri = 'http://127.0.0.1:23456'
function Get-CimInstance {
    param($ClassName,$Filter,$ErrorAction)
    Assert-Condition ($ClassName -eq 'Win32_Process' -and $Filter -eq 'ProcessId = 41001') '查询了夹具以外的进程。'
    [pscustomobject]@{ ProcessId = 41001; ExecutablePath = $script:oldRoot.Path; CreationDate = $script:oldRoot.StartTime; CommandLine = ('"'+$script:executable+'"') }
}
function Write-LauncherLog { param($Message,$Level) }
function Show-CodexProcessWindow {
    param($Process)
    Assert-Condition ($Process.Id -eq 41001) '还原了错误的窗口。'
    $script:restored++
    $true
}
function Start-Process {
    param($FilePath,$WorkingDirectory,$ArgumentList,[switch]$PassThru)
    if ($script:prepared -ne 1) { throw '已复现：旧进程退出后，唤窗直接生成了未经缓存和代理准备的新实例。' }
    Assert-Condition ($FilePath -ceq $script:executable -and $ArgumentList -ceq ('--proxy-server='+$script:proxyUri) -and $PassThru) '接手成为主实例的进程必须携带本次固定代理入口，并返回可核对的 PID。'
    $script:started++
    [pscustomobject]@{ Id = 42002; Path = $FilePath; StartTime = [datetime]::UtcNow; MainWindowHandle = 0 }
}
function Stop-Process { throw '测试不允许关闭任何进程。' }
$profileBefore = $env:CODEX_ELECTRON_USER_DATA_PATH
try {
    Remove-Item -LiteralPath 'Env:CODEX_ELECTRON_USER_DATA_PATH' -ErrorAction SilentlyContinue
    $result = Request-CodexWindowActivation -Processes @($script:oldRoot) -PrepareActivation {
        param($executable)
        Assert-Condition ($executable -ceq $script:executable) '缓存准备必须使用核对过的原进程版本。'
        $script:prepared++
        [pscustomobject]@{ CodexExecutable = $executable; ProxyUri = $script:proxyUri }
    }
    Assert-Condition ($script:started -eq 1 -and $result.Id -eq 42002) '唤窗生成的新进程没有交给后续身份核对。'

    $script:prepared = 0
    $script:oldRoot.MainWindowHandle = 1234
    $null = Request-CodexWindowActivation -Processes @($script:oldRoot) -PrepareActivation { throw '已有窗口不应准备或启动另一个进程。' }
    Assert-Condition ($script:restored -eq 1 -and $script:started -eq 1) '已有窗口应直接还原，不能通过另起进程唤窗。'

    $script:oldRoot.MainWindowHandle = 0
    $caught = $false
    try { $null = Request-CodexWindowActivation -Processes @($script:oldRoot) -PrepareActivation { throw 'cache fixture failure' } }
    catch { $caught = $_.Exception.Message -eq 'cache fixture failure' }
    Assert-Condition ($caught -and $script:started -eq 1) '缓存准备失败后仍创建了新实例。'
    Write-Host 'Activation handoff passed: prepare before spawn, fixed proxy, native window restore and preparation failure.'
}
finally {
    if ($null -eq $profileBefore) { Remove-Item -LiteralPath 'Env:CODEX_ELECTRON_USER_DATA_PATH' -ErrorAction SilentlyContinue }
    else { $env:CODEX_ELECTRON_USER_DATA_PATH = $profileBefore }
}
