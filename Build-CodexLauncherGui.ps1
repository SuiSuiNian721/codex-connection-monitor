[CmdletBinding()]
param(
    [string]$SigningCertificateThumbprint,
    [uri]$TimestampServer
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) { $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) { throw '未找到 Windows 自带的 C# 编译器。' }
$source = Join-Path $root 'launcher-gui\LauncherBootstrap.cs'
$assemblyInfo = Join-Path $root 'launcher-gui\AssemblyInfo.cs'
$manifest = Join-Path $root 'launcher-gui\app.manifest'
$icon = Join-Path $root 'codex启动器.ico'
$output = Join-Path $root 'Codex启动器.exe'
foreach ($file in @($source,$assemblyInfo,$manifest,$icon)) { if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "缺少构建文件：$file" } }
$certificate = $null
if ($SigningCertificateThumbprint) {
    $thumbprint = $SigningCertificateThumbprint.Replace(' ','').ToUpperInvariant()
    if ($thumbprint -notmatch '^[0-9A-F]{40}$') { throw '签名证书指纹格式无效。' }
    $certificate = Get-Item -LiteralPath ('Cert:\CurrentUser\My\' + $thumbprint) -ErrorAction Stop
    if (-not $certificate.HasPrivateKey -or $certificate.NotBefore -gt (Get-Date) -or $certificate.NotAfter -le (Get-Date)) { throw '代码签名证书不可用或已过期。' }
    if (@($certificate.EnhancedKeyUsageList | Where-Object { $_.ObjectId -eq '1.3.6.1.5.5.7.3.3' }).Count -eq 0) { throw '该证书不具备代码签名用途。' }
}
if ($TimestampServer -and (-not $certificate -or -not $TimestampServer.IsAbsoluteUri -or $TimestampServer.Scheme -ne 'https')) { throw '时间戳地址须为 HTTPS，并配合有效的签名证书使用。' }
$receiptPath = Join-Path $root 'Codex启动器.build.json'
$staging = Join-Path $root ('.codex-gui-build-' + [guid]::NewGuid().ToString('N'))
$buildKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($root).ToLowerInvariant()))).Substring(0,24)
$buildMutex = [Threading.Mutex]::new($false,('Local\CodexGuiBuild-' + $buildKey))
$ownsBuildMutex = $false
$preserveStaging = $false
try {
    try { $ownsBuildMutex = $buildMutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsBuildMutex = $true }
    if (-not $ownsBuildMutex) { throw '同一目录已有构建任务，请等待该任务完成。' }
    New-Item -ItemType Directory -Path $staging | Out-Null
    $stagedOutput = Join-Path $staging 'Codex启动器.exe'
    $stagedReceipt = Join-Path $staging 'Codex启动器.build.json'
    $arguments = @('/nologo','/target:winexe','/platform:anycpu','/optimize+','/codepage:65001','/utf8output',('/out:'+$stagedOutput),('/win32icon:'+$icon),('/win32manifest:'+$manifest),'/reference:System.dll','/reference:System.Core.dll','/reference:System.Windows.Forms.dll',$source,$assemblyInfo)
    & $compiler @arguments
    if ($LASTEXITCODE -ne 0) { throw '图形启动器编译失败。' }
    if ($certificate) {
        $signing = @{FilePath=$stagedOutput;Certificate=$certificate;HashAlgorithm='SHA256'}
        if ($TimestampServer) { $signing.TimestampServer = $TimestampServer.AbsoluteUri }
        $signed = Set-AuthenticodeSignature @signing
        if ($signed.Status -ne 'Valid') { throw ('代码签名未通过验证：' + $signed.Status) }
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $stagedOutput
    $inputs = foreach ($relative in @('Build-CodexLauncherGui.ps1','launcher-gui\LauncherBootstrap.cs','launcher-gui\AssemblyInfo.cs','launcher-gui\app.manifest','codex启动器.ico')) {
        [pscustomobject]@{Path=$relative;SHA256=(Get-FileHash -LiteralPath (Join-Path $root $relative) -Algorithm SHA256).Hash}
    }
    $receipt = [ordered]@{
        Product = 'Codex 启动与检测'
        Publisher = 'SuiSuiNian721'
        Version = '2026.11.06.1'
        BuiltAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
        Compiler = 'Microsoft .NET Framework C# compiler'
        CompilerVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($compiler).FileVersion
        CompilerSHA256 = (Get-FileHash -LiteralPath $compiler -Algorithm SHA256).Hash
        DeterministicBuild = $false
        Inputs = @($inputs)
        ExecutableSHA256 = (Get-FileHash -LiteralPath $stagedOutput -Algorithm SHA256).Hash
        SignatureStatus = [string]$signature.Status
        Signer = if ($signature.SignerCertificate) { $signature.SignerCertificate.Subject } else { $null }
    }
    $receipt | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $stagedReceipt -Encoding utf8
    $hadOutput = Test-Path -LiteralPath $output -PathType Leaf
    $hadReceipt = Test-Path -LiteralPath $receiptPath -PathType Leaf
    $previousOutput = Join-Path $staging 'previous.exe'
    $previousReceipt = Join-Path $staging 'previous.build.json'
    if ($hadOutput) { Copy-Item -LiteralPath $output -Destination $previousOutput }
    if ($hadReceipt) { Copy-Item -LiteralPath $receiptPath -Destination $previousReceipt }
    $outputReplaced = $false
    try {
        [IO.File]::Move($stagedOutput,$output,$true)
        $outputReplaced = $true
        [IO.File]::Move($stagedReceipt,$receiptPath,$true)
    }
    catch {
        $commitError = $_.Exception.Message
        if ($outputReplaced) {
            try {
                if ($hadOutput) { [IO.File]::Copy($previousOutput,$output,$true) }
                else { Remove-Item -LiteralPath $output }
                if ($hadReceipt) { [IO.File]::Copy($previousReceipt,$receiptPath,$true) }
            }
            catch {
                $preserveStaging = $true
                throw "构建替换失败，回滚未完成；恢复副本保留在 $staging。原始错误：$commitError。恢复错误：$($_.Exception.Message)"
            }
        }
        throw
    }
    [pscustomobject]@{Executable=$output;SHA256=$receipt.ExecutableSHA256;BuildRecord=$receiptPath;SignatureStatus=$receipt.SignatureStatus}
}
finally {
    try {
        $fullStaging = [IO.Path]::GetFullPath($staging)
        $rootPrefix = [IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
        if (-not $fullStaging.StartsWith($rootPrefix,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($fullStaging) -notlike '.codex-gui-build-*') { throw '构建临时目录边界无效。' }
        if (-not $preserveStaging -and (Test-Path -LiteralPath $fullStaging)) { Remove-Item -LiteralPath $fullStaging -Recurse -Force }
    }
    finally {
        if ($ownsBuildMutex) { $buildMutex.ReleaseMutex() }
        $buildMutex.Dispose()
    }
}
