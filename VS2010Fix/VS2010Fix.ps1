#Requires -Version 5.1
<#
  SQL Server 2014 "需要更新的 VS2010 实例" 修复插件

  解决: 安装 SQL Server 2014 时, 安装规则报
        "需要更新以前的 Visual Studio 2010 实例"
        (prior VS2010 instances requiring update)。

  原因: 系统里存在旧版 VS2010 (Shell) 实例 (常由 WinCC / Office / 其它软件带入),
        SQL Server 2014 要求其升级到 Service Pack 1。

  方案: 内置从 SQL Server 2014 官方介质提取的 VS2010 SP1 补丁
        (VS10sp1-KB983509.msp + 中文语言包补丁), 完全离线、自动应用。
        补丁会先复制到纯英文临时目录再安装, 不受中文路径/编码影响。

  用法:
    .\VS2010Fix.ps1             交互菜单
    .\VS2010Fix.ps1 -Auto       一键: 检查 -> 应用补丁 -> 提示重启
    .\VS2010Fix.ps1 -Auto -NoRebootPrompt   一键但不询问重启
#>

param(
    [switch]$Auto,
    [switch]$NoRebootPrompt
)

$ErrorActionPreference = 'Continue'
try { $Host.UI.RawUI.WindowTitle = 'SQL Server 2014 VS2010 实例修复插件' } catch { }
$script:ToolVersion = '1.0'

# ---------- 管理员自提升 ----------
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
$isAdmin = $currentPrincipal.IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    Write-Host ''
    Write-Host '本插件需要管理员权限, 正在重新以管理员身份启动...' -ForegroundColor Yellow
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($Auto)           { $argList += '-Auto' }
    if ($NoRebootPrompt) { $argList += '-NoRebootPrompt' }
    try {
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait -PassThru
        if ($proc) { exit $proc.ExitCode }
        exit 0
    } catch {
        Write-Host "自动提权失败: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host '请右键本插件 -> 以管理员身份运行。'
        exit 1
    }
}

# ---------- 日志 ----------
$script:ToolRoot = $PSScriptRoot
$script:LogDir = Join-Path $ToolRoot 'logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$script:LogFile = Join-Path $LogDir ('vs2010fix_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.log')

function Write-Log {
    param([string]$Msg, [string]$Color = 'Gray')
    Write-Host $Msg -ForegroundColor $Color
    Add-Content -LiteralPath $script:LogFile -Value $Msg -Encoding UTF8
}

function Pause-Screen {
    Write-Host ''
    Write-Host '按回车键继续...' -ForegroundColor DarkGray
    Read-Host | Out-Null
}

# ---------- 工具函数 ----------
function Get-PatchFile {
    param([string]$Name)
    $p = Join-Path $ToolRoot ('vspatches\' + $Name)
    if (Test-Path -LiteralPath $p) { return $p }
    return $null
}

function Get-VS2010Entries {
    # 列出卸载列表里所有 VS2010 相关组件 (含 Shell / 运行时)
    $res = @()
    $unPaths = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
    $unPaths += 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($un in $unPaths) {
        Get-ChildItem -LiteralPath $un -ErrorAction SilentlyContinue | ForEach-Object {
            $props = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
            $dn = [string]$props.DisplayName
            if ($dn -match 'Visual Studio 2010') {
                $res += [pscustomobject]@{
                    Name    = $dn
                    Version = [string]$props.DisplayVersion
                }
            }
        }
    }
    return $res
}

function Show-Status {
    Write-Log ''
    Write-Log '================ 环境检查 ================' 'Cyan'
    $entries = @(Get-VS2010Entries)
    if ($entries.Count -gt 0) {
        Write-Log ("检测到 {0} 个 VS2010 相关组件:" -f $entries.Count) 'Yellow'
        foreach ($e in $entries) {
            $ver = if ($e.Version) { $e.Version } else { '未知' }
            Write-Log ("  - {0}   (版本: {1})" -f $e.Name, $ver) 'Yellow'
        }
        Write-Log 'SQL Server 2014 报"需要更新的 VS2010 实例"时, 应用内置补丁即可解决。' 'Cyan'
    } else {
        Write-Log '未检测到 VS2010 相关组件。若 SQL 安装仍报"需要更新的 VS2010 实例", 多为注册表残留: 可先应用补丁(可能提示"不适用", 属正常), 或清理注册表中的 VS2010 残留项。' 'Yellow'
    }
    $main = Get-PatchFile 'VS10sp1-KB983509.msp'
    $lp   = Get-PatchFile 'VS10sp1-KB983509-lp.msp'
    if ($main -and $lp) {
        Write-Log '内置补丁: 主补丁 + 中文语言包补丁 均完整' 'Green'
    } else {
        Write-Log '内置补丁: 有缺失, 请重新获取完整插件包' 'Red'
    }
    Write-Log '==========================================' 'Cyan'
}

# ---------- 应用单个 MSP 补丁 ----------
function Invoke-MsiPatch {
    param([string]$MspPath, [string]$Label)
    Write-Log ("正在静默安装 {0} (msiexec /p, 请耐心等待)..." -f $Label) 'Yellow'
    $p = Start-Process -FilePath 'msiexec.exe' `
        -ArgumentList @('/p', "`"$MspPath`"", '/qn', 'REBOOT=ReallySuppress') `
        -Wait -PassThru -NoNewWindow
    $code = $p.ExitCode
    $ok = ($code -eq 0) -or ($code -eq 3010)
    if ($ok) {
        $note = if ($code -eq 3010) { ' (需要重启才能完全生效)' } else { '' }
        Write-Log ("  [成功] {0}: 退出码 {1}{2}" -f $Label, $code, $note) 'Green'
    } else {
        Write-Log ("  [失败] {0}: 退出码 {1}" -f $Label, $code) 'Red'
    }
    return $code
}

# ---------- 一键修复 ----------
function Invoke-Fix {
    Write-Log ''
    Write-Log '================ 应用 VS2010 SP1 补丁 ================' 'Cyan'
    $main = Get-PatchFile 'VS10sp1-KB983509.msp'
    if (-not $main) {
        Write-Log '补丁文件缺失 (vspatches\VS10sp1-KB983509.msp), 请重新获取完整插件包。' 'Red'
        return 1
    }

    # 暂存到纯英文临时目录, 避免中文/特殊路径引发 msiexec 问题
    $stage = Join-Path $env:TEMP ('VS2010Fix_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    try {
        $stagedMain = Join-Path $stage 'VS10sp1-KB983509.msp'
        Copy-Item -LiteralPath $main -Destination $stagedMain -Force
        Write-Log ('补丁已暂存到纯英文临时目录: {0}' -f $stage) 'DarkGray'
        Write-Log '主补丁约 165MB, 全程静默, 请勿关闭窗口或关机...' 'Yellow'
        $code = Invoke-MsiPatch -MspPath $stagedMain -Label 'VS2010 SP1 主补丁 (KB983509)'

        if (($code -eq 0) -or ($code -eq 3010)) {
            # 主补丁成功, 顺带尝试中文语言包补丁 (不适用时忽略, 属正常)
            $lp = Get-PatchFile 'VS10sp1-KB983509-lp.msp'
            if ($lp) {
                $stagedLp = Join-Path $stage 'VS10sp1-KB983509-lp.msp'
                Copy-Item -LiteralPath $lp -Destination $stagedLp -Force
                $lpCode = Invoke-MsiPatch -MspPath $stagedLp -Label 'VS2010 SP1 中文语言包补丁 (KB983509-lp)'
                if ($lpCode -in 1642, 1638, 1605) {
                    Write-Log '中文语言包补丁不适用，主补丁已成功。' 'Yellow'
                } elseif ($lpCode -notin 0, 3010) {
                    Write-Log '主补丁已应用，但中文语言包补丁失败，请检查日志。' 'Red'
                    return 1
                }
            }
            Write-Log ''
            Write-Log 'VS2010 SP1 补丁应用完成。建议重启电脑, 然后重新运行 SQL Server 2014 安装程序。' 'Green'
            return 0
        }

        if ($code -in 1642, 1638, 1605) {
            Write-Log ''
            Write-Log '系统里没有可升级的 VS2010 实例 (补丁"不适用")。' 'Yellow'
            Write-Log '如果 SQL 安装仍报"需要更新的 VS2010 实例", 通常是注册表残留: 建议先重启, 或用工具清理注册表里的 VS2010 残留后再装。' 'Yellow'
            return 2
        }

        Write-Log ''
        Write-Log '补丁安装失败。请查看 logs 目录日志; 若反复失败, 可尝试先卸载旧的 Visual Studio 2010 组件再安装 SQL。' 'Red'
        return 1
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------- 菜单 ----------
function Show-Menu {
    Write-Host ''
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ('   SQL Server 2014 VS2010 实例修复插件 v' + $script:ToolVersion) -ForegroundColor Cyan
    Write-Host '   解决: 需要更新的 VS2010 实例 (SQL 安装规则)' -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host '   1. 一键修复: 应用内置 VS2010 SP1 补丁 (推荐)'
    Write-Host '   2. 只检查环境 (已装组件 / 补丁文件)'
    Write-Host '   3. 重启电脑 (补丁应用完成后)'
    Write-Host '   0. 退出'
    Write-Host '--------------------------------------------' -ForegroundColor Cyan
}

# ---------- 主流程 ----------
Write-Log '==================================================' 'Cyan'
Write-Log (' SQL Server 2014 VS2010 实例修复插件 v' + $script:ToolVersion + '  启动时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) 'Cyan'
Write-Log ("日志文件: {0}" -f $LogFile)
Write-Log '==================================================' 'Cyan'

if ($Auto) {
    Show-Status
    $code = Invoke-Fix
    if (($code -eq 0) -and (-not $NoRebootPrompt)) {
        Write-Host ''
        $ans = Read-Host '是否立即重启电脑? (y/n, 默认 n)'
        if ($ans -match '^[yY]') {
            Write-Log '正在重启电脑, 重启完成后请重新运行 SQL Server 2014 安装程序...' 'Green'
            Restart-Computer -Force
        } else {
            Write-Log '未重启。建议稍后手动重启一次再安装 SQL。' 'Yellow'
        }
    }
    exit $code
}

while ($true) {
    Show-Menu
    $choice = Read-Host '请选择操作'
    switch ($choice) {
        '1' {
            Show-Status
            $code = Invoke-Fix
            if ($code -eq 0) {
                Write-Host ''
                $ans = Read-Host '是否立即重启电脑? (y/n, 默认 n)'
                if ($ans -match '^[yY]') {
                    Write-Log '正在重启电脑, 重启完成后请重新运行 SQL Server 2014 安装程序...' 'Green'
                    Restart-Computer -Force
                }
            }
            Pause-Screen
        }
        '2' { Show-Status; Pause-Screen }
        '3' {
            $ans = Read-Host '确认立即重启这台电脑? (y/n)'
            if ($ans -match '^[yY]') { Restart-Computer -Force }
        }
        '0' { Write-Log '再见!' 'Green'; exit }
        default { Write-Log '无效输入, 请重新选择。' 'Red' }
    }
}
