[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) { $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) { throw '未找到 Windows 自带的 C# 编译器。' }
$source = Join-Path $root 'launcher-gui\LauncherBootstrap.cs'
$icon = Join-Path $root 'codex启动器.ico'
$output = Join-Path $root 'Codex启动器.exe'
foreach ($file in @($source,$icon)) { if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "缺少构建文件：$file" } }
$arguments = @('/nologo','/target:winexe','/platform:anycpu','/optimize+','/codepage:65001','/utf8output',('/out:'+$output),('/win32icon:'+$icon),'/reference:System.dll','/reference:System.Core.dll','/reference:System.Windows.Forms.dll',$source)
& $compiler @arguments
if ($LASTEXITCODE -ne 0) { throw '图形启动器编译失败。' }
[pscustomobject]@{Executable=$output;SHA256=(Get-FileHash -LiteralPath $output -Algorithm SHA256).Hash}
