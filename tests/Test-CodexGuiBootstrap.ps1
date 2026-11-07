[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$exe = Join-Path $root 'Codex启动器.exe'
if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw '原生 GUI 引导程序尚未构建。' }
$assembly = [Reflection.Assembly]::LoadFile($exe)
$type = $assembly.GetType('CodexMonitorGui.Bootstrap', $true)
$pwsh = $type.GetMethod('FindPowerShell').Invoke($null,@())
if (-not (Test-Path -LiteralPath $pwsh -PathType Leaf)) { throw '没有找到 PowerShell 7。' }
$savedPath = $env:PATH
try {
    $env:PATH = Join-Path $env:WINDIR 'System32'
    $withoutToolPath = $type.GetMethod('FindPowerShell').Invoke($null,@())
    if (-not $withoutToolPath -or -not (Test-Path -LiteralPath $withoutToolPath -PathType Leaf)) { throw '没有工具注入 PATH 时，桌面入口找不到已存在的 PowerShell 7。' }
} finally { $env:PATH = $savedPath }
$info = $type.GetMethod('CreateStartInfo').Invoke($null,@([string]$root,[string]$pwsh))
if ($info.UseShellExecute -or -not $info.CreateNoWindow -or $info.WindowStyle -ne [Diagnostics.ProcessWindowStyle]::Hidden) { throw 'GUI 引导器没有隐藏控制台。' }
if ($info.Arguments -notmatch 'STA' -or $info.Arguments -notmatch 'Start-CodexLauncherGui') { throw 'GUI 引导器未调用 STA 界面入口。' }
if ($info.Arguments -match 'ExecutionPolicy|Bypass|EncodedCommand') { throw 'GUI 引导器不应覆盖执行策略或编码脚本命令。' }
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('codex-gui-argv-' + [guid]::NewGuid().ToString('N') + ' 中文')
New-Item -ItemType Directory -Path $fixture | Out-Null
try {
    $probe = Join-Path $fixture '参数检查.ps1'
    @'
param([string]$Empty,[string]$Chinese,[string]$Quoted,[string]$Trailing)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
@($Empty,$Chinese,$Quoted,$Trailing) | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath $probe -Encoding utf8
    $values = @('','空格 与 中文','with"quote','C:\trailing\')
    $arguments = @('-NoProfile','-NonInteractive','-File',$probe) + $values
    $quoted = foreach ($argument in $arguments) { $type.GetMethod('QuoteArgument').Invoke($null,@([string]$argument)) }
    $info.Arguments = $quoted -join ' '
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        [void]$process.Start()
        $output = $process.StandardOutput.ReadToEnd()
        $errorText = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw ('参数检查子进程失败：' + $errorText) }
        $actual = @($output | ConvertFrom-Json)
        if (($actual | ConvertTo-Json -Compress) -cne ($values | ConvertTo-Json -Compress)) { throw '原生参数转义没有保留空值、中文、引号或末尾反斜杠。' }
    } finally { $process.Dispose() }
    $blocked = $type.GetMethod('CreateStartInfo').Invoke($null,@([string]$root,[string]$pwsh))
    $restricted = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Restricted','-File',$probe)
    $blocked.Arguments = ($restricted | ForEach-Object { $type.GetMethod('QuoteArgument').Invoke($null,@([string]$_)) }) -join ' '
    $invocation = [object[]]@([Diagnostics.ProcessStartInfo]$blocked,$null)
    $blockedCode = $type.GetMethod('RunHost').Invoke($null,$invocation)
    if ($blockedCode -eq 0 -or [string]::IsNullOrWhiteSpace([string]$invocation[1])) { throw '执行策略拒绝时应保留退出码和可见错误依据。' }
    if ([string]$invocation[1] -notmatch 'PSSecurityException|UnauthorizedAccess|disabled|running scripts|执行脚本|执行策略') { throw '受限策略失败没有保留实际拒绝原因。' }
    $bytes = [IO.File]::ReadAllBytes($exe)
    $pe = [BitConverter]::ToInt32($bytes,0x3c)
    if ([BitConverter]::ToUInt16($bytes,$pe+24+68) -ne 2) { throw 'EXE 不是 Windows GUI 子系统。' }
    Write-Host 'GUI bootstrap: policy-respecting entry, policy failure diagnostics, PowerShell discovery, hidden STA, native argv and GUI subsystem passed.'
}
finally {
    $full = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $full.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($full) -notlike 'codex-gui-argv-*') { throw '临时参数检查目录边界无效。' }
    Remove-Item -LiteralPath $full -Recurse -Force
}
