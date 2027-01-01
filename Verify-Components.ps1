#requires -Version 5.1
<#
.SYNOPSIS
    只读核对 SQL Server 2014 离线组件，无需管理员权限。
.DESCRIPTION
    按脚本旁的 components.sha256 逐项核对，不执行组件，不挂载镜像。
    默认仅列出根目录的可选 ISO。指定 -IsoPath 可计算单个镜像的 SHA-256。
    指定 -IsoSha256 可比对预期值。此时若省略 -IsoPath，根目录须恰有一份 ISO。
    返回 0 表示所选检查通过，1 表示文件缺失、不可读或不匹配，2 表示清单或目录无效。
.EXAMPLE
    .\Verify-Components.ps1
.EXAMPLE
    .\Verify-Components.ps1 -ComponentRoot D:\SQL2014DeployKit -IsoPath D:\SQL2014.iso
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()][string]$ComponentRoot,
    [ValidateNotNullOrEmpty()][string]$IsoPath,
    [ValidatePattern('^[a-fA-F0-9]{64}$')][string]$IsoSha256
)

$ErrorActionPreference = 'Stop'
if (-not $ComponentRoot) { $ComponentRoot = $PSScriptRoot }
$groups = [ordered]@{
    'netfx3'              = 2
    'ps2dlc'              = 197
    'redist'              = 10
    'SP3'                 = 1
    'SQL2014VSTAFix/vsta' = 8
    'VS2010Fix/vspatches' = 2
}

# 先核对清单格式、相对路径和每组条目数，防止空清单或截断的清单误报成功。
try {
    $root = Get-Item -LiteralPath $ComponentRoot -Force
    if ($root -isnot [System.IO.DirectoryInfo]) { throw '请指定本地组件目录。' }
    $manifest = Join-Path $PSScriptRoot 'components.sha256'
    $entries = [ordered]@{}
    $number = 0
    foreach ($line in (Get-Content -LiteralPath $manifest -Encoding UTF8)) {
        $number++
        if ($line -notmatch '^([a-f0-9]{64})  ([a-z0-9_~+-][a-z0-9_.~+-]*(?:/[a-z0-9_~+-][a-z0-9_.~+-]*)+)$') {
            throw "components.sha256 第 $number 行格式或路径无效。"
        }
        $path = $Matches[2]
        if ($entries.Contains($path)) { throw "清单存在重复路径 $path" }
        $entries.Add($path, $Matches[1])
    }
    $total = 0
    foreach ($group in $groups.Keys) {
        $count = @($entries.Keys -like "$group/*").Count
        if ($count -ne $groups[$group]) { throw "请核对清单中的 $group 组，应有 $($groups[$group]) 项，实际 $count 项。" }
        $total += $count
    }
    if ($total -ne $entries.Count) { throw '清单包含指定组件目录之外的条目。' }
} catch {
    Write-Output "[无法校验] $($_.Exception.Message)"
    exit 2
}

$passed = 0
foreach ($group in $groups.Keys) {
    $directory = Join-Path $root.FullName $group
    if (-not [System.IO.Directory]::Exists($directory)) {
        Write-Output "[缺少目录或无法访问] $group/（需要 $($groups[$group]) 个文件，详见 components.sha256）"
        continue
    }
    $matched = 0
    foreach ($path in ($entries.Keys -like "$group/*")) {
        $file = Join-Path $root.FullName $path
        if (-not [System.IO.File]::Exists($file)) {
            Write-Output "[缺少文件或无法访问] $path"
            continue
        }
        try {
            $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
            if ($hash -eq $entries[$path]) {
                $matched++
            } else {
                Write-Output "[SHA-256 不符] $path"
            }
        } catch {
            Write-Output "[读取失败] $path"
        }
    }
    $passed += $matched
    Write-Output "$group/  $matched/$($groups[$group]) 个文件一致。"
}
Write-Output "离线组件校验结果为 $passed/$total。"

# 允许不同语言或版本的安装介质。用户提供摘要时才判断 ISO 是否匹配。
try {
    if ($IsoPath) {
        $image = Get-Item -LiteralPath $IsoPath -Force
        if ($image -isnot [System.IO.FileInfo] -or $image.Extension -ine '.iso') {
            throw '请用 -IsoPath 指定一个 ISO 文件。'
        }
    } else {
        $images = @(Get-ChildItem -LiteralPath $root.FullName -File -Filter '*.iso')
        if ($IsoSha256) {
            if ($images.Count -ne 1) { throw '根目录没有 ISO 或存在多个 ISO，请用 -IsoPath 指定一个镜像。' }
            $image = $images[0]
        } elseif ($images.Count -eq 0) {
            Write-Output '[可选 ISO] 根目录未找到 *.iso。需要安装时请另备 SQL Server 2014 镜像。'
        } else {
            foreach ($item in $images) {
                Write-Output "[可选 ISO] $($item.Name)（$($item.Length) 字节，未核对摘要）"
            }
        }
    }
    if ($IsoPath -or $IsoSha256) {
        if ($image.Length -eq 0) { throw '所选 ISO 为空文件。' }
        $digest = (Get-FileHash -LiteralPath $image.FullName -Algorithm SHA256).Hash
        Write-Output "[ISO] $($image.Name)  SHA-256  $digest"
        if ($IsoSha256) {
            if ($digest -ne $IsoSha256) { throw '镜像与指定的 SHA-256 不符。' }
            Write-Output '[ISO] 与指定的 SHA-256 一致。'
        }
    }
} catch {
    Write-Output "[ISO 检查失败] $($_.Exception.Message)"
    exit 1
}
if ($passed -ne $total) { exit 1 }
exit 0
