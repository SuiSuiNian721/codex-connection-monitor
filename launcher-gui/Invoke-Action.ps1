[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RootPath,
    [Parameter(Mandatory)][ValidateSet('Launch','Panel')][string]$Action,
    [switch]$OpenPanel
)

$ErrorActionPreference = 'Stop'
# 隐藏进程没有控制台来继承 UTF-8 代码页；显式设置输出，避免中文被按系统代码页编码。
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Console]::OutputEncoding
if (Get-Variable -Name PSStyle -ErrorAction SilentlyContinue) { $PSStyle.OutputRendering = 'PlainText' }
try {
    $root = [IO.Path]::GetFullPath($RootPath)
    if ($Action -eq 'Launch') {
        if ($OpenPanel) { throw '启动操作不接受面板参数。' }
        & (Join-Path $root 'Start-CodexWithProxy.ps1')
    }
    else {
        if (-not $OpenPanel) { throw '面板操作缺少打开指令。' }
        & (Join-Path $root 'Start-CodexPerformanceMonitor.ps1') -OpenPanel
    }
    if ($null -ne $LASTEXITCODE) { exit ([int]$LASTEXITCODE) }
    exit 0
}
catch {
    Write-Host ('操作失败：' + $_.Exception.Message)
    exit 1
}
