#Requires -Version 5.1
<#
  PowerShell 2.0 恢复插件 (ps2DLC)

  解决: Windows 11 24H2 (2025.8 起) / 25H2 及部分新系统已彻底移除
        PowerShell 2.0 可选功能, 导致 SQL Server 2014/2008 等老安装程序
        检查 PowerShell 2.0 失败。

  方案: 使用工具包共享的 ps2DLC 应急恢复包，也兼容独立插件目录:
        1) 把 PowerShell 2.0 程序集安装到系统 GAC;
        2) 写入注册表引擎声明 (PowerShellVersion=2.0)。
        恢复全程离线, 不依赖安装介质或网络。

  注意: PowerShell 2.0 引擎依赖 .NET Framework 3.5 (CLR 2.0),
        请先确保系统已启用 .NET 3.5 (可用总工具箱或 DISM 离线源)。

  用法:
    .\PS2Restore.ps1             交互菜单
    .\PS2Restore.ps1 -Auto       一键: 检测 -> 恢复 -> 验证 -> 提示重启
    .\PS2Restore.ps1 -Auto -NoRebootPrompt   一键但不询问重启
#>

param(
    [switch]$Auto,
    [switch]$NoRebootPrompt
)

$ErrorActionPreference = 'Continue'
try { $Host.UI.RawUI.WindowTitle = 'PowerShell 2.0 恢复插件 (ps2DLC)' } catch { }
$script:ToolVersion = '1.1'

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
$script:LogFile = Join-Path $LogDir ('ps2restore_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.log')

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
function Test-DismSuccess {
    param([int]$Code)
    return ($Code -eq 0) -or ($Code -eq 3010)
}

function Get-FeatureState {
    param([string]$Name)
    $feat = Get-WindowsOptionalFeature -Online -FeatureName $Name -ErrorAction SilentlyContinue
    if ($feat) { return $feat.State } else { return $null }
}

function Find-PS2DlcSource {
    # 工具包只保留根目录一份资源，独立分发时兼容插件目录里的 ps2dlc。
    $parent = Split-Path -Parent $ToolRoot
    foreach ($dir in @($parent, $ToolRoot)) {
        if (-not $dir) { continue }
        $src = Join-Path $dir 'ps2dlc'
        $engine = 'Binaries\{0}\System.Management.Automation.dll' -f $env:PROCESSOR_ARCHITECTURE
        if ((Test-Path -LiteralPath (Join-Path $src 'loadGAC.ps1') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $src $engine) -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $src 'regkeysNew\regkeyPowerShell.reg') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $src 'regkeysNew\regkeyPowerShellEngine.reg') -PathType Leaf)) {
            return $src
        }
    }
    return $null
}

function Test-PS2Ready {
    # 原生功能和共享恢复包都必须通过引擎实测，恢复包另需注册表和程序集。
    $native = (Get-FeatureState 'MicrosoftWindowsPowerShellV2') -eq 'Enabled'
    $ver = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\PowerShell\1\PowerShellEngine' `
        -Name PowerShellVersion -ErrorAction SilentlyContinue).PowerShellVersion
    # CLR 2.0 与 CLR 4 的缓存目录不同，版本与公钥标记之间有两个下划线。
    $gac = $false
    foreach ($relative in @(
        'assembly\GAC_MSIL\System.Management.Automation\1.0.0.0__31bf3856ad364e35\System.Management.Automation.dll',
        'Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation\v4.0_1.0.0.0__31bf3856ad364e35\System.Management.Automation.dll',
        'Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation\1.0.0.0_31bf3856ad364e35\System.Management.Automation.dll'
    )) {
        if (Test-Path -LiteralPath (Join-Path $env:SystemRoot $relative) -PathType Leaf) {
            $gac = $true
            break
        }
    }
    $func = $false
    try {
        $out = & powershell.exe -Version 2 -NoProfile -NonInteractive -Command '[Console]::Out.Write($PSVersionTable.PSVersion.ToString())' 2>$null
        $func = ($LASTEXITCODE -eq 0) -and (($out -join '').Trim() -match '^2\.0(?:\.\d+){0,2}$')
    } catch { }
    $reg = ($ver -eq '2.0')
    $ready = $func -and ($native -or ($reg -and $gac))
    return [pscustomobject]@{ Reg = $reg; Gac = $gac; Func = $func; Ready = $ready }
}

function Show-Status {
    Write-Log ''
    Write-Log '================ 状态检测 ================' 'Cyan'
    foreach ($name in 'MicrosoftWindowsPowerShellV2Root', 'MicrosoftWindowsPowerShellV2') {
        $feat = Get-WindowsOptionalFeature -Online -FeatureName $name -ErrorAction SilentlyContinue
        if ($feat) {
            $state = if ($feat.State -eq 'Enabled') { '已启用' } else { '未启用' }
            $color = if ($feat.State -eq 'Enabled') { 'Green' } else { 'Red' }
            Write-Log ("Windows功能 {0}: {1}" -f $name, $state) $color
        } else {
            Write-Log ("Windows功能 {0}: 此系统不提供 (24H2+/25H2 已移除)" -f $name) 'Yellow'
        }
    }
    $ps2 = Test-PS2Ready
    Write-Log ("注册表引擎声明 (PowerShellVersion=2.0): {0}" -f $ps2.Reg) $(if ($ps2.Reg) { 'Green' } else { 'Yellow' })
    Write-Log ("GAC 程序集: {0}" -f $ps2.Gac) $(if ($ps2.Gac) { 'Green' } else { 'Yellow' })
    Write-Log ("引擎实测 (powershell -Version 2): {0}" -f $ps2.Func) $(if ($ps2.Func) { 'Green' } else { 'Yellow' })
    $net3 = Get-FeatureState 'NetFx3'
    if ($net3 -eq 'Enabled') {
        Write-Log '.NET Framework 3.5: 已启用 (引擎运行依赖满足)' 'Green'
    } else {
        Write-Log '.NET Framework 3.5: 未启用! PowerShell 2.0 引擎需要它 (请先启用, 可用总工具箱离线源)' 'Red'
    }
    $source = Find-PS2DlcSource
    if ($source) {
        Write-Log ("离线恢复包路径为 {0}" -f $source) 'DarkGray'
    } else {
        Write-Log '找不到当前架构的完整恢复包，请检查工具包根目录或插件目录的 ps2dlc。' 'Yellow'
    }
    if ($ps2.Ready) {
        Write-Log 'PowerShell 2.0 验证通过，无需重复操作。' 'Green'
    } else {
        Write-Log 'PowerShell 2.0 尚未通过全部检测。请先核对 .NET 3.5 状态及上方各项结果。' 'Yellow'
    }
    Write-Log '检测结果仅适用于 PowerShell 2.0，SQL Server 安装条件需要单独检查。' 'DarkGray'
    Write-Log '==========================================' 'Cyan'
}

# ---------- 方式一: 系统还有可选功能时用 DISM ----------
function Enable-PS2ByDism {
    $enabled = $false
    foreach ($name in 'MicrosoftWindowsPowerShellV2Root', 'MicrosoftWindowsPowerShellV2') {
        $feat = Get-WindowsOptionalFeature -Online -FeatureName $name -ErrorAction SilentlyContinue
        if (-not $feat) { continue }
        if ($feat.State -eq 'Enabled') { $enabled = $true; continue }
        Write-Log ("正在用 DISM 启用功能 {0} ..." -f $name) 'Yellow'
        $out = & dism.exe /online /enable-feature /featurename:$name /All /NoRestart 2>&1
        if (Test-DismSuccess $LASTEXITCODE) {
            Write-Log ("  功能 {0}: 启用成功" -f $name) 'Green'
            if ($LASTEXITCODE -eq 3010) { Write-Log '  提示: 需要重启电脑才能完全生效。' 'Yellow' }
            $enabled = $true
        } else {
            Write-Log ("  功能 {0}: 启用失败" -f $name) 'Red'
            $out | Select-Object -Last 2 | ForEach-Object { Write-Log ("    " + $_) 'DarkGray' }
        }
    }
    return $enabled
}

# ---------- 方式二: ps2DLC 应急恢复 (内置包) ----------
function Invoke-PS2DlcRestore {
    Write-Log ''
    Write-Log '---- ps2DLC 应急恢复 (向 GAC 注入 DLL + 写入注册表引擎声明) ----' 'Cyan'
    $srcDlc = Find-PS2DlcSource
    if (-not $srcDlc) {
        Write-Log '未找到当前架构的完整恢复包。请检查 ..\ps2dlc 或 .\ps2dlc。' 'Red'
        return 1
    }
    Write-Log ("将使用 {0} 中的资源写入 GAC 和注册表。" -f $srcDlc) 'Yellow'
    # 只在恢复期间暂存，避免工具包内保留多份 DLL。
    $stage = Join-Path $env:TEMP ('PS2Restore_' + [guid]::NewGuid().ToString('N'))
    $stageCreated = $false
    try {
        New-Item -ItemType Directory -Path $stage -ErrorAction Stop | Out-Null
        $stageCreated = $true
        $stageDlc = Join-Path $stage 'ps2dlc'
        Copy-Item -LiteralPath $srcDlc -Destination $stageDlc -Recurse -ErrorAction Stop
        Write-Log ('恢复包已暂存到临时目录 {0}' -f $stageDlc) 'DarkGray'
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            if ($attempt -gt 1) {
                Write-Log '首次执行后未生效, 等待 2 秒后重试一次...' 'Yellow'
                Start-Sleep -Seconds 2
            }
            Write-Log ("正在执行 loadGAC.ps1 (第 {0} 次, 约需 10-60 秒)..." -f $attempt) 'Yellow'
            $out2 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $stageDlc 'loadGAC.ps1') 2>&1
            $code = $LASTEXITCODE
            foreach ($line in $out2) {
                Write-Log ("  " + ($line | Out-String).Trim()) 'DarkGray'
            }
            Write-Log ("loadGAC.ps1 退出码: {0}" -f $code) 'DarkGray'
            $after = Test-PS2Ready
            if ($after.Ready) {
                Write-Log 'PowerShell 2.0 验证通过。' 'Green'
                return 0
            }
            if ($after.Reg -and $after.Gac) {
                Write-Log '注册表和 GAC 已就绪，但引擎启动测试失败。请重启后重新检测。' 'Yellow'
                return 1
            }
        }
        Write-Log 'ps2DLC 恢复后仍未检测到 PowerShell 2.0, 诊断信息:' 'Red'
        $diag = Test-PS2Ready
        Write-Log ("  注册表引擎声明: {0}" -f $diag.Reg) 'Yellow'
        Write-Log ("  GAC 程序集: {0}" -f $diag.Gac) 'Yellow'
        if (-not $diag.Func) {
            Write-Log '  引擎实测: 未通过 (需要 .NET Framework 3.5 / CLR 2.0)' 'Yellow'
        }
        return 1
    } catch {
        Write-Log ("应急恢复失败。{0}" -f $_.Exception.Message) 'Red'
        return 1
    } finally {
        if ($stageCreated) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# ---------- 一键恢复 ----------
function Invoke-Restore {
    Write-Log ''
    Write-Log '================ 开始恢复 PowerShell 2.0 ================' 'Cyan'
    $ps2 = Test-PS2Ready
    if ($ps2.Ready) {
        Write-Log '检测到 PowerShell 2.0 已恢复, 无需重复操作。' 'Green'
        return 0
    }
    if ((Get-FeatureState 'NetFx3') -ne 'Enabled') {
        Write-Log '尚未确认 .NET Framework 3.5 已启用，已停止恢复。请先检查该功能并重启后再试。' 'Red'
        return 1
    }
    $anyFeature = $false
    foreach ($name in 'MicrosoftWindowsPowerShellV2Root', 'MicrosoftWindowsPowerShellV2') {
        if (Get-WindowsOptionalFeature -Online -FeatureName $name -ErrorAction SilentlyContinue) { $anyFeature = $true }
    }
    $ok = $false
    $method = ''
    if ($anyFeature) {
        Write-Log '系统仍提供 PowerShell 2.0 可选功能, 优先用 DISM 启用。' 'Yellow'
        $ok = Enable-PS2ByDism
        if ($ok) {
            if (-not (Test-PS2Ready).Ready) {
                Write-Log '系统功能已处理，PowerShell 2.0 尚未通过全部检测。请重启后用菜单 2 复查。' 'Yellow'
                return 1
            }
            $method = 'DISM 启用系统功能'
        }
    }
    if (-not $ok) {
        Write-Log '系统不提供 PowerShell 2.0 功能 (或 DISM 启用失败), 改用内置 ps2DLC 应急恢复。' 'Yellow'
        $rc = Invoke-PS2DlcRestore
        if ($rc -eq 0) { $ok = $true; $method = 'ps2DLC 应急恢复' }
    }
    if ($ok) {
        Write-Log ''
        Write-Log ("已通过验证，恢复方式为 {0}。" -f $method) 'Green'
        return 0
    }
    Write-Log ''
    Write-Log '恢复未成功, 请查看上方日志 (logs 目录)。' 'Red'
    return 1
}

# ---------- 菜单 ----------
function Show-Menu {
    Write-Host ''
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ('   PowerShell 2.0 恢复插件 (ps2DLC) v' + $script:ToolVersion) -ForegroundColor Cyan
    Write-Host '   解决: Win11 24H2+/25H2 缺少 PowerShell 2.0' -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host '   1. 一键恢复 PowerShell 2.0 (会修改系统)'
    Write-Host '   2. 只检测状态 (建议先检查)'
    Write-Host '   3. 重启电脑 (恢复完成后)'
    Write-Host '   0. 退出'
    Write-Host '--------------------------------------------' -ForegroundColor Cyan
}

# ---------- 主流程 ----------
Write-Log '==================================================' 'Cyan'
Write-Log (' PowerShell 2.0 恢复插件 (ps2DLC) v' + $script:ToolVersion + '  启动时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) 'Cyan'
Write-Log ("日志文件: {0}" -f $LogFile)
Write-Log '==================================================' 'Cyan'

if ($Auto) {
    Show-Status
    $code = Invoke-Restore
    if (($code -eq 0) -and (-not $NoRebootPrompt)) {
        Write-Host ''
        $ans = Read-Host '是否立即重启电脑? (y/n, 默认 n)'
        if ($ans -match '^[yY]') {
            Write-Log '正在重启电脑, 重启后请重新运行 SQL Server 2014 安装程序...' 'Green'
            Restart-Computer -Force
        } else {
            Write-Log '未重启。若引擎实测未通过, 请稍后手动重启一次。' 'Yellow'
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
            $code = Invoke-Restore
            if ($code -eq 0) {
                Write-Host ''
                $ans = Read-Host '是否立即重启电脑? (y/n, 默认 n)'
                if ($ans -match '^[yY]') {
                    Write-Log '正在重启电脑, 重启后请重新运行 SQL Server 2014 安装程序...' 'Green'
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
