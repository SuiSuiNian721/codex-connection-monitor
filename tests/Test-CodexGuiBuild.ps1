[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$exe = Join-Path $root 'Codex启动器.exe'
$receiptPath = Join-Path $root 'Codex启动器.build.json'
if (-not (Test-Path -LiteralPath $receiptPath -PathType Leaf)) { throw '缺少可核对的启动器构建记录。' }
$receipt = Get-Content -LiteralPath $receiptPath -Raw -Encoding utf8 | ConvertFrom-Json
if ($receipt.ExecutableSHA256 -ne (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash) { throw '构建记录与 EXE 不符。' }
foreach ($inputFile in $receipt.Inputs) {
    if ($inputFile.SHA256 -ne (Get-FileHash -LiteralPath (Join-Path $root $inputFile.Path) -Algorithm SHA256).Hash) { throw ('构建输入哈希不符：' + $inputFile.Path) }
}
$version = [Diagnostics.FileVersionInfo]::GetVersionInfo($exe)
if ($version.CompanyName -ne 'SuiSuiNian721' -or $version.ProductName -ne 'Codex 启动与检测' -or $version.FileVersion -ne '1.1.0.0') { throw '启动器缺少真实发布者、产品或版本信息。' }
$signature = Get-AuthenticodeSignature -LiteralPath $exe
if ([string]$signature.Status -ne [string]$receipt.SignatureStatus) { throw '签名状态记录不真实。' }
$document = [xml](Get-Content -LiteralPath (Join-Path $root 'launcher-gui\app.manifest') -Raw -Encoding utf8)
$namespaces = [Xml.XmlNamespaceManager]::new($document.NameTable)
$namespaces.AddNamespace('asmv3','urn:schemas-microsoft-com:asm.v3')
$requestedLevel = $document.SelectSingleNode('//asmv3:requestedExecutionLevel',$namespaces)
if (-not $requestedLevel -or $requestedLevel.level -ne 'asInvoker' -or $requestedLevel.uiAccess -ne 'false') { throw '普通启动器不应申请提升权限。' }
$originalHash = $receipt.ExecutableSHA256
$rejected = $false
try { & (Join-Path $root 'Build-CodexLauncherGui.ps1') -SigningCertificateThumbprint ('0' * 40) | Out-Null } catch { $rejected = $true }
if (-not $rejected -or (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -ne $originalHash) { throw '无效签名证书应在改写成品之前拒绝。' }
$originalReceipt = [IO.File]::ReadAllBytes($receiptPath)
function Get-Item {
    param([string]$LiteralPath,$ErrorAction)
    if ($LiteralPath -like 'Cert:\*') { return [pscustomobject]@{HasPrivateKey=$true;NotBefore=(Get-Date).AddDays(-1);NotAfter=(Get-Date).AddDays(1);EnhancedKeyUsageList=@([pscustomobject]@{ObjectId='1.3.6.1.5.5.7.3.3'})} }
    Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath -ErrorAction Stop
}
function Set-AuthenticodeSignature {
    param($FilePath,$Certificate,$HashAlgorithm,$TimestampServer)
    throw '模拟签名失败：私钥暂时不可访问。'
}
$lateRejected = $false
$lateError = ''
try { & (Join-Path $root 'Build-CodexLauncherGui.ps1') -SigningCertificateThumbprint ('1' * 40) | Out-Null }
catch { $lateError = $_.Exception.Message; $lateRejected = $lateError -match '模拟签名失败' }
finally { Remove-Item -LiteralPath 'Function:\Get-Item','Function:\Set-AuthenticodeSignature' }
if (-not $lateRejected -or (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -ne $originalHash -or
    [Convert]::ToBase64String([IO.File]::ReadAllBytes($receiptPath)) -cne [Convert]::ToBase64String($originalReceipt)) { throw ('签名阶段失败时必须保留原 EXE 与构建记录。实际错误：' + $lateError) }
$beforeRecovery = @(Get-ChildItem -LiteralPath $root -Directory -Filter '.codex-gui-build-*' | ForEach-Object FullName)
$receiptLock = [IO.File]::Open($receiptPath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
$commitRejected = $false
try { & (Join-Path $root 'Build-CodexLauncherGui.ps1') | Out-Null }
catch { $commitRejected = $_.Exception.Message -match '恢复副本保留在' }
finally { $receiptLock.Dispose() }
$recoveryDirectories = @(Get-ChildItem -LiteralPath $root -Directory -Filter '.codex-gui-build-*' | Where-Object { $_.FullName -notin $beforeRecovery })
try {
    if (-not $commitRejected -or $recoveryDirectories.Count -ne 1) { throw '回滚未能完成时应保留恢复副本并报告位置。' }
    if ((Get-FileHash -LiteralPath (Join-Path $recoveryDirectories[0].FullName 'previous.exe') -Algorithm SHA256).Hash -ne $originalHash) { throw '保留的 EXE 恢复副本不符。' }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $recoveryDirectories[0].FullName 'previous.build.json'))) -cne [Convert]::ToBase64String($originalReceipt)) { throw '保留的构建记录恢复副本不符。' }
}
finally {
    foreach ($directory in $recoveryDirectories) {
        $resolved = [IO.Path]::GetFullPath($directory.FullName)
        $prefix = [IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
        if (-not $resolved.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($resolved) -notlike '.codex-gui-build-*') { throw '恢复测试目录边界无效。' }
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
$holderScript = Join-Path ([IO.Path]::GetTempPath()) ('codex-gui-build-holder-' + [guid]::NewGuid().ToString('N') + '.ps1')
$holder = $null
try {
    @'
param([string]$BuildRoot)
function Get-Item {
    param([string]$LiteralPath,$ErrorAction)
    if ($LiteralPath -like 'Cert:\*') { return [pscustomobject]@{HasPrivateKey=$true;NotBefore=(Get-Date).AddDays(-1);NotAfter=(Get-Date).AddDays(1);EnhancedKeyUsageList=@([pscustomobject]@{ObjectId='1.3.6.1.5.5.7.3.3'})} }
    Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath -ErrorAction Stop
}
function Set-AuthenticodeSignature {
    param($FilePath,$Certificate,$HashAlgorithm,$TimestampServer)
    [Console]::Out.WriteLine('signing-ready')
    [void][Console]::In.ReadLine()
    throw '模拟并行测试结束签名。'
}
try { & (Join-Path $BuildRoot 'Build-CodexLauncherGui.ps1') -SigningCertificateThumbprint ('1' * 40) | Out-Null }
catch { if ($_.Exception.Message -match '模拟并行测试结束签名') { exit 0 }; [Console]::Error.WriteLine($_.Exception.Message); exit 1 }
exit 1
'@ | Set-Content -LiteralPath $holderScript -Encoding utf8
    $info = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($argument in @('-NoProfile','-NonInteractive','-File',$holderScript,'-BuildRoot',$root)) { $info.ArgumentList.Add($argument) }
    $holder = [Diagnostics.Process]::Start($info)
    $holderError = $holder.StandardError.ReadToEndAsync()
    $ready = $holder.StandardOutput.ReadLineAsync()
    if (-not $ready.Wait(15000) -or $ready.Result -ne 'signing-ready') { throw '并行构建夹具未进入签名阶段。' }
    $secondRejected = $false
    try { & (Join-Path $root 'Build-CodexLauncherGui.ps1') | Out-Null } catch { $secondRejected = $_.Exception.Message -match '已有构建任务' }
    $holder.StandardInput.WriteLine('release')
    if (-not $holder.WaitForExit(5000) -or $holder.ExitCode -ne 0) { throw '并行构建夹具未正常收尾。' }
    if (-not $secondRejected) { throw '同目录第二个构建应被明确拒绝，不能交错替换文件。' }
    if ((Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -ne $originalHash -or
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($receiptPath)) -cne [Convert]::ToBase64String($originalReceipt)) { throw '失败／并行构建改变了原有成品。' }
}
finally {
    if ($holder) {
        if (-not $holder.HasExited) { Stop-Process -InputObject $holder; [void]$holder.WaitForExit(3000) }
        $holder.Dispose()
    }
    if (Test-Path -LiteralPath $holderScript) { Remove-Item -LiteralPath $holderScript }
}
Write-Host 'GUI build: publisher, privilege, hashes, signing failures, recovery copies and concurrent-build rejection passed.'
