#Requires -Version 5.1
<#
  SQL Server 2014 部署修复工具 (适用于 Windows 10 / Windows 11 x64)

  解决在 Windows 11/10 上安装 SQL Server 2014 时的常见问题:
    1. 前置功能缺失  -> 启用 .NET Framework 3.5、Windows PowerShell 2.0
                        (Win11 24H2+ 已移除 PowerShell 2.0 时, 自动用内置 ps2DLC 应急恢复)
    2. 安装规则失败  -> 复查待重启标记, 仅菜单 4 允许确认备份后清理
    3. 环境问题      -> 系统版本 / 内存 / 磁盘 / 扇区 / 端口 / 已有 SQL Server 检查
  版本历史:
    v2.8.1  集成本地补丁与 PS2Restore, 修正介质定位、部署判定和注册表备份流程
    v2.8  .NET 3.5 离线源按系统自动选择: netfx3\sxs\win10 (22H2 版) 与 win11 (25H2 版)
    v2.7  新增菜单 9: 修复"需要更新的 VS2010 实例" (自动从介质安装 VS10sp1-KB983509.msp)
    v2.6  新增"跳过重启检测"开关 (-SkipRebootRule / 交互输 y): 残留 PFRO/CBS/WU 时
          仍可继续, 启动安装时附加 /SkipRules=RebootRequiredCheck
    v2.5  修正重启标记分类: SQL 规则实际检查 PFRO/CBS/WU 三项, 一律自动清理,
          仅 RunOnce 可跳过; 启动安装前再复查清理一次, 防止更新服务重新写入
    v2.4  融合内置"SQL 安装卡死修复插件"(SQL2014VSTAFix): 主菜单 8 / 部署后选项 4,
          可预装 VSTA 2.0、清理卡死进程、自动搜索并挂载 SQL ISO
    v2.3  启动 SQL 安装程序时自动附加 /SkipInstallerRunCheck, 解决 Win10/11 上
          卡在 install_vsta_cpu32_action 等"安装支持组件"步骤的死循环问题
    v2.2  修复待重启标记"空条目误报"问题; 非必要标记(CBS/WU/RunOnce)可跳过, 不影响就绪判定;
          VC++ 2008/2010 检测路径修正 + MSI 直装兜底; ps2DLC 恢复增加重试与诊断

  用法:
    .\SQL2014_FixTool.ps1             交互菜单
    .\SQL2014_FixTool.ps1 -Check      只检查环境并记录日志, 不执行修复
    .\SQL2014_FixTool.ps1 -FixAll     自动修复 (需确认, 加 -Force 跳过确认)
    .\SQL2014_FixTool.ps1 -Deploy     一键部署: 检查->修复->复核->状态报告->后续选项
                                      (加 -Force 自动部署前置组件, 保留待重启标记和 RunOnce)
    .\SQL2014_FixTool.ps1 -Deploy -Force -SkipRebootRule
                                      部署并允许跳过"重启标记"规则检查 (启动安装时带 /SkipRules)
    .\SQL2014_FixTool.ps1 -Deploy -NetFx3Source D:\sources\sxs
                                      指定 .NET 3.5 离线源(Windows安装镜像sources\sxs), 秒装免等待
#>

param(
    [switch]$Check,
    [switch]$FixAll,
    [switch]$Deploy,
    [switch]$Force,
    [switch]$SkipRebootRule,
    [string]$NetFx3Source = ''
)

$ErrorActionPreference = 'Continue'
try { $Host.UI.RawUI.WindowTitle = 'SQL Server 2014 部署修复工具' } catch { }
$script:ToolVersion = '2.8.1'

# ---------- 管理员自提升 ----------
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
$isAdmin = $currentPrincipal.IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    Write-Host ''
    Write-Host '本工具需要管理员权限, 正在重新以管理员身份启动...' -ForegroundColor Yellow
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($Check)  { $argList += '-Check' }
    if ($FixAll) { $argList += '-FixAll' }
    if ($Deploy) { $argList += '-Deploy' }
    if ($Force)  { $argList += '-Force' }
    if ($SkipRebootRule) { $argList += '-SkipRebootRule' }
    if ($NetFx3Source) { $argList += @('-NetFx3Source', ('"{0}"' -f $NetFx3Source)) }
    try {
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait -PassThru
        if ($proc) { exit $proc.ExitCode }
        exit 0
    } catch {
        Write-Host "自动提权失败: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host '请右键本工具 -> 以管理员身份运行。'
        exit 1
    }
}

# ---------- 日志与备份目录 ----------
$script:ToolRoot = $PSScriptRoot
$script:LogDir = Join-Path $ToolRoot 'logs'
$script:BakDir = Join-Path $ToolRoot 'backups'
New-Item -ItemType Directory -Force -Path $LogDir, $BakDir | Out-Null
$script:LogFile = Join-Path $LogDir ('修复日志_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.log')
$script:Silent = (($FixAll -or $Deploy) -and $Force)
$script:RebootKeys = @{
    SessionManager = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
    RebootPending = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
    RebootRequired = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    RunOnce = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'
}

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

# ---------- 检测: 待重启标记 ----------
function Get-PendingFlags {
    $result = [ordered]@{}
    # 只统计非空条目: PowerShell 会把"空字符串的 REG_MULTI_SZ"计成 1 条, 且删除后仍幽灵计数,
    # 导致"前 1 条 -> 后 1 条"且 reg.exe 却报"找不到"的矛盾现象
    $sm = Get-ItemProperty -LiteralPath $script:RebootKeys.SessionManager -ErrorAction Stop
    $result['PendingFileRename'] = 0
    foreach ($name in 'PendingFileRenameOperations', 'PendingFileRenameOperations2') {
        if ($sm.PSObject.Properties[$name]) {
            $result['PendingFileRename'] += @($sm.$name | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
        }
    }
    $result['CBS_RebootPending'] = Test-Path -LiteralPath $script:RebootKeys.RebootPending -ErrorAction Stop
    $result['WU_RebootRequired'] = Test-Path -LiteralPath $script:RebootKeys.RebootRequired -ErrorAction Stop
    $result['RunOnce'] = 0
    if (Test-Path -LiteralPath $script:RebootKeys.RunOnce -ErrorAction Stop) {
        $ro = Get-Item -LiteralPath $script:RebootKeys.RunOnce -ErrorAction Stop
        $result['RunOnce'] = @($ro.GetValueNames() | Where-Object { $_ -ne '' }).Count
    }
    return $result
}

# ---------- 环境检查报告 ----------
function Show-EnvironmentReport {
    $issues = New-Object System.Collections.Generic.List[string]

    Write-Log ''
    Write-Log '================== 环境检查报告 ==================' 'Cyan'

    $os = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $isWin11 = ([int]$os.CurrentBuildNumber -ge 22000)
    Write-Log ("系统: {0}  版本: {1}  Build {2}  [{3}位]" -f `
        $os.ProductName, $os.DisplayVersion, $os.CurrentBuildNumber, $env:PROCESSOR_ARCHITECTURE)
    if ($isWin11) {
        Write-Log '注意: 这是 Windows 11。SQL Server 2014 官方不支持 Win11, 安装后可能出现兼容性问题。' 'Yellow'
        $issues.Add('Windows 11 + SQL Server 2014 官方不支持, 建议改用 2017/2019/2022 或虚拟机')
    }

    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    if ($cs -and $cs.TotalPhysicalMemory) {
        Write-Log ("内存: {0} GB" -f [math]::Round($cs.TotalPhysicalMemory / 1GB, 1))
    }
    $disk = Get-PSDrive C -ErrorAction SilentlyContinue
    if ($disk) {
        Write-Log ("C盘剩余: {0} GB (建议 >= 20 GB)" -f [math]::Round($disk.Free / 1GB, 1))
        if ($disk.Free -lt 10GB) { $issues.Add('C盘剩余空间不足 10GB') }
    }

    $pd = Get-PhysicalDisk -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pd) {
        Write-Log ("磁盘扇区: 逻辑 {0}B / 物理 {1}B" -f $pd.LogicalSectorSize, $pd.PhysicalSectorSize)
        if ($pd.LogicalSectorSize -ge 4096) {
            Write-Log '警告: 逻辑扇区 >= 4KB, SQL Server 2014 不支持, 安装后服务可能无法启动!' 'Red'
            $issues.Add('逻辑扇区 >= 4KB, SQL Server 2014 不兼容')
        }
    }

    $net4 = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction SilentlyContinue
    if ($net4 -and $net4.Release) {
        Write-Log ("已装 .NET Framework 4.x: Release={0}" -f $net4.Release) 'Green'
    } else {
        Write-Log '.NET Framework 4.x: 未检测到' 'Red'
        $issues.Add('缺少 .NET Framework 4.x')
    }

    $stateNetFx3 = Get-FeatureState 'NetFx3'
    if ($stateNetFx3 -eq 'Enabled') {
        Write-Log 'Windows 功能 NetFx3 已启用。' 'Green'
    } else {
        Write-Log '未检测到 .NET Framework 3.5 已启用。' 'Red'
        $issues.Add('请检查 .NET Framework 3.5 状态')
    }
    $ps2 = Test-PowerShellV2Ready
    Write-Log ("PowerShell 2.0 检查结果: {0} (注册表={1}, GAC={2}, 实测={3})" -f
        $ps2.State, $ps2.Reg, $ps2.Gac, $ps2.Func) $(if ($ps2.Ready) { 'Green' } else { 'Yellow' })
    if (-not $ps2.Ready) {
        $issues.Add('PowerShell 2.0 未通过验证。可以用菜单 10 单独诊断')
        if (Test-Path -LiteralPath (Join-Path $ToolRoot 'ps2dlc\loadGAC.ps1') -PathType Leaf) {
            Write-Log '已找到内置 ps2DLC 应急恢复包。' 'Yellow'
        }
    }

    # 内置 .NET 3.5 离线源状态
    $builtinCab = Get-NetFx3BuiltinCab
    if ($builtinCab) {
        $which = if ($builtinCab.DirectoryName -match 'win11$') { 'Win11' }
                 elseif ($builtinCab.DirectoryName -match 'win10$') { 'Win10' }
                 else { '通用' }
        Write-Log ("内置 .NET 3.5 离线源: 可用 ({0} 版, {1}, {2} MB)" -f `
            $which, $builtinCab.Name, [math]::Round($builtinCab.Length / 1MB, 0)) 'Green'
    } else {
        Write-Log '内置 .NET 3.5 离线源: 未找到 (部署时将尝试联网或自动检测挂载的 Windows 镜像)' 'Yellow'
    }

    Write-Log '---- 待重启标记 ----' 'Cyan'
    $flags = Get-PendingFlags
    if ($flags.PendingFileRename) {
        Write-Log ("PendingFileRenameOperations: {0} 条待处理记录" -f $flags.PendingFileRename) 'Red'
        $issues.Add('存在待处理的文件操作记录 (会导致"重新启动计算机规则失败")')
    } else { Write-Log 'PendingFileRenameOperations: 无' 'Green' }
    if ($flags.CBS_RebootPending) {
        Write-Log 'CBS RebootPending: 存在 (系统组件更新未完成)' 'Red'
        $issues.Add('CBS 待重启标记存在')
    } else { Write-Log 'CBS RebootPending: 无' 'Green' }
    if ($flags.WU_RebootRequired) {
        Write-Log 'WindowsUpdate RebootRequired: 存在' 'Red'
        $issues.Add('Windows Update 待重启标记存在')
    } else { Write-Log 'WindowsUpdate RebootRequired: 无' 'Green' }
    if ($flags.RunOnce) {
        Write-Log ("RunOnce: {0} 条自启动任务" -f $flags.RunOnce) 'Yellow'
    } else { Write-Log 'RunOnce: 无' 'Green' }

    Write-Log '---- SQL Server 相关 ----' 'Cyan'
    $sqlServices = @(Get-Service -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like 'MSSQL*' -or $_.Name -like 'SQLSERVERAGENT*' })
    if ($sqlServices.Count -gt 0) {
        Write-Log ("已检测到 SQL Server 服务: {0}" -f (($sqlServices.Name) -join ', ')) 'Yellow'
    } else {
        Write-Log 'SQL Server 服务: 未检测到 (全新安装)' 'Green'
    }
    $port = Get-NetTCPConnection -LocalPort 1433 -State Listen -ErrorAction SilentlyContinue
    if ($port) {
        Write-Log '端口 1433: 已被占用, 安装时请使用命名实例或更换端口' 'Red'
    } else {
        Write-Log '端口 1433: 空闲' 'Green'
    }

    Write-Log '-----------------------------------------------' 'Cyan'
    if ($issues.Count -eq 0) {
        Write-Log '基础环境检查通过。VC++ 运行库以部署时的单独检测为准。' 'Green'
    } else {
        Write-Log '结论: 发现以下问题, 建议先处理:' 'Yellow'
        $i = 1
        foreach ($issue in $issues) {
            Write-Log ("  {0}. {1}" -f $i, $issue) 'Yellow'
            $i++
        }
        Write-Log '可使用菜单"5. 一键修复全部"自动处理大部分问题。' 'Cyan'
    }
    Write-Log '===============================================' 'Cyan'
}

# ---------- 修复: 启用 .NET Framework 3.5 ----------
function Test-DismSuccess {
    param([Nullable[int]]$Code)
    # 0 = 成功; 3010 = 成功但需要重启
    if ($null -eq $Code) { return $false }
    return ($Code -eq 0) -or ($Code -eq 3010)
}

function Get-NetFx3BuiltinCab {
    # 返回与当前系统匹配的内置 .NET 3.5 离线包 (FileInfo); 找不到返回 $null
    # 目录约定: netfx3\sxs\win10 与 netfx3\sxs\win11 各放对应系统的 cab
    $base = Join-Path $ToolRoot 'netfx3\sxs'
    $os = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $build = 0
    if ($os) { $build = [int]$os.CurrentBuildNumber }
    $order = if ($build -ge 22000) { @('win11', 'win10') } else { @('win10', 'win11') }
    foreach ($sub in $order) {
        $dir = Join-Path $base $sub
        if (Test-Path -LiteralPath $dir) {
            $cab = Get-ChildItem -LiteralPath $dir -Filter '*netfx3*' -File -ErrorAction SilentlyContinue |
                Select-Object -First 1
            if ($cab) { return $cab }
        }
    }
    # 兼容旧布局 (cab 直接放在 netfx3\sxs 下)
    $cab = Get-ChildItem -LiteralPath $base -Filter '*netfx3*' -File -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($cab) { return $cab }
    return $null
}

function Find-OfflineSxsSource {
    # 1) 工具内置的离线源 (软件包 netfx3\sxs, 按系统版本自动选择 win10/win11 包, 部署全程不联网)
    $cab = Get-NetFx3BuiltinCab
    if ($cab) { return $cab.DirectoryName }
    # 2) 已挂载的 Windows 安装介质 sources\sxs
    $drives = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter } |
        Select-Object -ExpandProperty DriveLetter)
    foreach ($d in $drives) {
        $p = "$d`:\sources\sxs"
        if (Test-Path -LiteralPath $p) {
            $cab = Get-ChildItem -LiteralPath $p -Filter '*netfx3*' -ErrorAction SilentlyContinue |
                Select-Object -First 1
            if ($cab) { return $p }
        }
    }
    return $null
}

function Invoke-NetFx3Dism {
    param([string]$Source = '')
    $dismArgs = @('/online', '/enable-feature', '/featurename:NetFx3', '/All', '/NoRestart')
    if ($Source) {
        $dismArgs += @('/LimitAccess', ('/Source:"{0}"' -f $Source))
    }
    $outFile = Join-Path $env:TEMP ('netfx3_dism_' + [guid]::NewGuid().ToString('N') + '.log')
    $errFile = Join-Path $env:TEMP ('netfx3_dism_' + [guid]::NewGuid().ToString('N') + '_err.log')
    try {
        $p = Start-Process -FilePath 'dism.exe' -ArgumentList $dismArgs -PassThru -NoNewWindow `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile -ErrorAction Stop
        if (-not $p) { throw '未获得 DISM 进程。' }
    } catch {
        Write-Log ("无法启动 DISM，未能启用 .NET 3.5。{0}" -f $_.Exception.Message) 'Red'
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
        return $false
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastMinute = 0
    while (-not $p.WaitForExit(10000)) {
        $min = [math]::Floor($sw.Elapsed.TotalMinutes)
        if ($min -ge 1 -and $min -ne $lastMinute) {
            $lastMinute = $min
            Write-Log ("  已进行 {0} 分钟, 仍在运行 (联网下载属正常, 请耐心等待)..." -f $min) 'Yellow'
        }
    }
    $p.WaitForExit()
    $code = $p.ExitCode
    if (-not (Test-DismSuccess $code)) {
        $tail = @(Get-Content -LiteralPath $outFile, $errFile -ErrorAction SilentlyContinue | Select-Object -Last 6)
        foreach ($line in $tail) { Write-Log ($line -replace '\s+$', '') }
        Write-Log '提示: 如果联网安装失败或太慢, 建议挂载 Windows 11 官方 ISO, 用其中的 sources\sxs 目录离线启用 (秒装)。' 'Yellow'
    }
    Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    if (Test-DismSuccess $code) {
        Write-Log '.NET 3.5 启用成功!' 'Green'
        if ($code -eq 3010) { Write-Log '提示: 需要重启电脑才能完全生效。' 'Yellow' }
        return $true
    }
    Write-Log '.NET 3.5 启用失败。' 'Red'
    return $false
}

function Enable-NetFx3 {
    Write-Log ''
    Write-Log '---- 启用 .NET Framework 3.5 ----' 'Cyan'
    $feat = Get-WindowsOptionalFeature -Online -FeatureName NetFx3 -ErrorAction SilentlyContinue
    if ($feat -and $feat.State -eq 'Enabled') {
        Write-Log '.NET 3.5 已经启用, 跳过。' 'Green'
        return $true
    }

    # 1) 命令行指定的离线源 (最快)
    if ($NetFx3Source) {
        if (Test-Path -LiteralPath $NetFx3Source) {
            Write-Log ("使用指定离线源: {0}" -f $NetFx3Source) 'Green'
            return Invoke-NetFx3Dism -Source $NetFx3Source
        }
        Write-Log ("指定的离线源不存在: {0}, 改用其他方式。" -f $NetFx3Source) 'Red'
    }

    # 2) 自动查找已挂载的 Windows 安装介质 sources\sxs
    $auto = Find-OfflineSxsSource
    if ($auto) {
        Write-Log ("检测到离线源: {0}, 使用离线方式启用 (速度快)。" -f $auto) 'Green'
        return Invoke-NetFx3Dism -Source $auto
    }

    # 3) 联网安装 (慢, 首次 5-15 分钟)
    if (-not $script:Silent) {
        Write-Log '没有检测到离线源。联网安装需要从 Windows 更新下载组件, 首次可能需要 5-15 分钟, 属正常现象。' 'Yellow'
        $ans = Read-Host '直接回车 = 继续联网安装; 输入 sxs 目录路径 = 改用离线源; 输入 s = 跳过'
        if ($ans -match '^[sS]$') {
            Write-Log '已跳过 .NET 3.5 启用。' 'Yellow'
            return $false
        }
        if ($ans -and (Test-Path -LiteralPath $ans)) {
            return Invoke-NetFx3Dism -Source $ans
        }
    } else {
        Write-Log '未找到离线源, 将通过 Windows 更新联网安装 (首次可能需要 5-15 分钟, 请耐心等待)...' 'Yellow'
    }
    return Invoke-NetFx3Dism
}

# ---------- 修复: 启用 Windows PowerShell 2.0 ----------
function Test-PowerShellV2Ready {
    # 原生功能和恢复包均须实测启动 2.0 引擎。兼容只返回 "2.0" 的版本字符串。
    $native = (Get-FeatureState 'MicrosoftWindowsPowerShellV2') -eq 'Enabled'
    $ver = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\PowerShell\1\PowerShellEngine' `
        -Name PowerShellVersion -ErrorAction SilentlyContinue).PowerShellVersion
    $gac = $false
    foreach ($relative in @(
        'assembly\GAC_MSIL\System.Management.Automation\1.0.0.0__31bf3856ad364e35\System.Management.Automation.dll'
        'Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation\v4.0_1.0.0.0__31bf3856ad364e35\System.Management.Automation.dll'
        'Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation\1.0.0.0_31bf3856ad364e35\System.Management.Automation.dll'
    )) {
        if (Test-Path -LiteralPath (Join-Path $env:SystemRoot $relative) -PathType Leaf) {
            $gac = $true
            break
        }
    }
    $func = $false
    try {
        $out = & powershell.exe -Version 2 -NonInteractive -NoProfile -Command '[Console]::Out.Write($PSVersionTable.PSVersion.ToString())' 2>$null
        $func = ($LASTEXITCODE -eq 0) -and (($out -join '').Trim() -match '^2\.0(?:\.\d+){0,2}$')
    } catch { }
    $restored = ($ver -eq '2.0') -and $gac
    $ready = $func -and ($native -or $restored)
    $state = if (-not $ready) { '未通过验证' } elseif ($native) { 'Enabled' } else { 'Restored(ps2DLC)' }
    return [pscustomobject]@{ Reg = ($ver -eq '2.0'); Gac = $gac; Func = $func; Ready = $ready; State = $state }
}

function Invoke-PS2DlcRestore {
    # 返回值: 0=恢复成功, 1=失败或已跳过, 2=未找到恢复包
    $loadGac = Join-Path $ToolRoot 'ps2dlc\loadGAC.ps1'
    if (-not (Test-Path -LiteralPath $loadGac)) {
        Write-Log ("未找到内置恢复包: {0}" -f $loadGac) 'Yellow'
        return 2
    }
    Write-Log '工具已内置 ps2DLC 应急恢复方案 (微软支持论坛提供): 向 GAC 安装 PowerShell 2.0 程序集并写入注册表引擎声明。' 'Yellow'
    $run = $false
    if ($script:Silent) {
        Write-Log '静默模式: 自动执行 ps2DLC 恢复 (会向系统 GAC 注入 DLL 并修改注册表)。' 'Yellow'
        $run = $true
    } else {
        $ans = Read-Host '是否执行 ps2DLC 恢复? 该操作会向系统 GAC 注入 DLL 并修改注册表 (y/n, 默认 n)'
        if ($ans -match '^[yY]') { $run = $true }
    }
    if (-not $run) {
        Write-Log '已跳过 ps2DLC 恢复。' 'Yellow'
        return 1
    }
    $net3 = Get-FeatureState 'NetFx3'
    if ($net3 -ne 'Enabled') {
        Write-Log '警告: PowerShell 2.0 引擎依赖 .NET Framework 3.5 (CLR 2.0), 当前未检测到已启用; 恢复后引擎实测可能不通过。' 'Yellow'
    }
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if ($attempt -gt 1) {
            Write-Log '首次执行后未生效, 等待 2 秒后重试一次...' 'Yellow'
            Start-Sleep -Seconds 2
        }
        Write-Log ("正在执行 loadGAC.ps1 (第 {0} 次, 视机器性能约需 10-60 秒)..." -f $attempt) 'Yellow'
        $out2 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $loadGac 2>&1
        $code = $LASTEXITCODE
        foreach ($line in $out2) {
            Write-Log ("  " + ($line | Out-String).Trim()) 'DarkGray'
        }
        Write-Log ("loadGAC.ps1 退出码: {0}" -f $code) 'DarkGray'
        $after = Test-PowerShellV2Ready
        if ($after.Ready) {
            Write-Log 'PowerShell 2.0 已恢复，且引擎实测通过。' 'Green'
            return 0
        }
        if ($after.Reg -and $after.Gac) {
            Write-Log '恢复组件已存在，但引擎实测未通过。请先重启再复查。' 'Yellow'
            break
        }
    }
    Write-Log 'ps2DLC 恢复后仍未检测到 PowerShell 2.0, 诊断信息:' 'Red'
    $diag = Test-PowerShellV2Ready
    Write-Log ("  注册表引擎声明 (PowerShellVersion=2.0): {0}" -f $diag.Reg) 'Yellow'
    Write-Log ("  GAC 程序集: {0}" -f $diag.Gac) 'Yellow'
    if (-not $diag.Func) {
        Write-Log '  引擎实测: 未通过 (需要 .NET Framework 3.5 / CLR 2.0)' 'Yellow'
    }
    return 1
}

function Enable-PowerShellV2 {
    Write-Log ''
    Write-Log '---- 启用 Windows PowerShell 2.0 ----' 'Cyan'
    $before = Test-PowerShellV2Ready
    if ($before.Ready) {
        Write-Log 'PowerShell 2.0 引擎实测已通过。' 'Green'
        return $true
    }
    if ((Get-FeatureState 'NetFx3') -ne 'Enabled') {
        Write-Log '请先启用 .NET Framework 3.5，若刚安装请重启后再检查。' 'Yellow'
        return $false
    }
    $pendingRestart = $false
    foreach ($name in 'MicrosoftWindowsPowerShellV2Root', 'MicrosoftWindowsPowerShellV2') {
        $state = Get-FeatureState $name
        if ($null -eq $state -or $state -eq 'Enabled') { continue }
        if ($state -eq 'EnablePending') { $pendingRestart = $true; continue }
        $out = & dism.exe /online /enable-feature /featurename:$name /All /NoRestart 2>&1
        if ($LASTEXITCODE -eq 3010) { $pendingRestart = $true }
        if (-not (Test-DismSuccess $LASTEXITCODE)) {
            Write-Log ("功能 {0}: 启用失败" -f $name) 'Red'
            $out | Select-Object -Last 2 | ForEach-Object { Write-Log ($_ -replace '\s+$', '') }
        }
    }
    $after = Test-PowerShellV2Ready
    if ($after.Ready) {
        Write-Log 'PowerShell 2.0 引擎实测已通过。' 'Green'
        return $true
    }
    if ($pendingRestart -or ($after.Reg -and $after.Gac)) {
        Write-Log '当前引擎未通过验证，请重启后通过菜单 10 重新检查。' 'Yellow'
        return $false
    }
    $rc = Invoke-PS2DlcRestore
    return ($rc -eq 0)
}

# ---------- 仅手动操作允许清理注册表。先完整备份所有选中的项 ----------
function Backup-RebootKeys {
    param([string[]]$Names)
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss_fff'
    try {
        foreach ($name in $Names) {
            # reg.exe 使用 HKLM\...，PowerShell 注册表提供程序使用 HKLM:\...。
            $source = $script:RebootKeys[$name] -replace '^HKLM:', 'HKLM'
            $file = Join-Path $BakDir ("{0}_{1}.reg" -f $name, $stamp)
            $null = & reg.exe export $source $file /y 2>&1
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $file -PathType Leaf)) {
                throw ("无法导出 {0}" -f $source)
            }
            $header = @(Get-Content -LiteralPath $file -TotalCount 3 -ErrorAction Stop)
            $expected = '[' + ($source -replace '^HKLM\\', 'HKEY_LOCAL_MACHINE\') + ']'
            if ($header -notcontains $expected) { throw ("无法验证备份内容: {0}" -f $file) }
            Write-Log ("已验证备份: {0}" -f $file) 'Green'
        }
        return $true
    } catch {
        Write-Log ("备份失败，已取消全部清理。{0}" -f $_.Exception.Message) 'Red'
        return $false
    }
}

function Clear-PendingReboot {
    Write-Log ''
    Write-Log '---- 检查待重启标记 ----' 'Cyan'
    $flags = Get-PendingFlags
    if ($script:Silent) {
        Write-Log '自动模式仅检查，保留全部重启标记和 RunOnce。' 'Yellow'
        return $false
    }
    $hasRule = ($flags.PendingFileRename -gt 0) -or $flags.CBS_RebootPending -or $flags.WU_RebootRequired
    if (-not $hasRule -and $flags.RunOnce -eq 0) {
        Write-Log '未发现待重启标记或 RunOnce 任务。' 'Green'
        return $true
    }
    Write-Log ("待处理文件 {0} 条，CBS={1}，Windows Update={2}，RunOnce {3} 条。" -f
        $flags.PendingFileRename, $flags.CBS_RebootPending, $flags.WU_RebootRequired, $flags.RunOnce)
    Write-Log '建议先完成系统更新并重启。清理标记可能干扰未完成的更新，无法代替重启。' 'Yellow'
    $names = @()
    if ($hasRule) {
        $ans = Read-Host '是否备份并清理上述待重启标记（不含 RunOnce）？输入 YES 确认，回车跳过'
        if ($ans -eq 'YES') {
            if ($flags.PendingFileRename -gt 0) { $names += 'SessionManager' }
            if ($flags.CBS_RebootPending) { $names += 'RebootPending' }
            if ($flags.WU_RebootRequired) { $names += 'RebootRequired' }
        }
    }
    if ($flags.RunOnce -gt 0) {
        Write-Log 'RunOnce 不参与就绪判断，删除会取消其他软件待执行的一次性任务。建议保留。' 'Yellow'
        $ans = Read-Host '如确需备份并清理 RunOnce 中全部命名任务，请输入 RUNONCE，回车保留'
        if ($ans -eq 'RUNONCE') { $names += 'RunOnce' }
    }
    if (-not $names.Count) {
        Write-Log '未选择任何清理操作，已保留原状。' 'Yellow'
        return $false
    }
    try {
        if ($names -contains 'RunOnce') {
            $ro = Get-Item -LiteralPath $script:RebootKeys.RunOnce -ErrorAction Stop
            $tasks = @($ro.GetValueNames() | Where-Object { $_ -ne '' })
        }
        if (-not (Backup-RebootKeys -Names $names)) { return $false }
        if ($names -contains 'SessionManager') {
            $sm = Get-ItemProperty -LiteralPath $script:RebootKeys.SessionManager -ErrorAction Stop
            foreach ($value in 'PendingFileRenameOperations', 'PendingFileRenameOperations2') {
                if ($sm.PSObject.Properties[$value]) {
                    Remove-ItemProperty -LiteralPath $script:RebootKeys.SessionManager -Name $value -ErrorAction Stop
                }
            }
        }
        foreach ($name in 'RebootPending', 'RebootRequired') {
            if ($names -contains $name) {
                Remove-Item -LiteralPath $script:RebootKeys[$name] -Recurse -Force -ErrorAction Stop
            }
        }
        if ($names -contains 'RunOnce') {
            # 按字面值删除已列出的名称，防止通配符匹配其他任务。
            $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce', $true)
            try {
                foreach ($task in $tasks) { $key.DeleteValue($task, $false) }
            } finally {
                if ($key) { $key.Dispose() }
            }
        }
        $after = Get-PendingFlags
        Write-Log ("复查结果: 待处理文件 {0} 条，CBS={1}，Windows Update={2}，RunOnce {3} 条。" -f
            $after.PendingFileRename, $after.CBS_RebootPending, $after.WU_RebootRequired, $after.RunOnce)
        return (($after.PendingFileRename -eq 0) -and (-not $after.CBS_RebootPending) -and
            (-not $after.WU_RebootRequired) -and (($names -notcontains 'RunOnce') -or ($after.RunOnce -eq 0)))
    } catch {
        Write-Log ("清理未完成，请检查备份与当前状态。{0}" -f $_.Exception.Message) 'Red'
        return $false
    }
}

# ---------- 一键部署 ----------
function Get-FeatureState {
    param([string]$Name)
    try { $feat = Get-WindowsOptionalFeature -Online -FeatureName $Name -ErrorAction Stop }
    catch { return $null }
    if ($feat) { return [string]$feat.State } else { return $null }
}

function Test-Sql2014Media {
    param([string]$Root)
    # 同时验证根目录安装程序、VSTA 和 SQL Server 2014 的 120 组件目录。
    return (Test-Path -LiteralPath (Join-Path $Root 'setup.exe') -PathType Leaf) -and
           (Test-Path -LiteralPath (Join-Path $Root 'redist\VSTA') -PathType Container) -and
           (Test-Path -LiteralPath (Join-Path $Root 'x64\Setup\sql_common_core_msi\PFiles\SqlServr\120') -PathType Container)
}

function Get-SpecifiedSetup {
    param([string]$Path)
    $pathText = $Path.Trim().Trim('"')
    if (-not $pathText) { return $null }
    $file = Get-Item -LiteralPath $pathText -ErrorAction SilentlyContinue
    if ($file -is [System.IO.FileInfo] -and $file.Name -ieq 'setup.exe' -and (Test-Sql2014Media $file.DirectoryName)) {
        return $file.FullName
    }
    Write-Log '无法确认 SQL Server 2014 x64 介质，请指定安装介质根目录的 setup.exe。' 'Red'
    return $null
}

function Get-BundledSqlIso {
    $hits = @(Get-ChildItem -LiteralPath $ToolRoot -Filter '*.iso' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match 'SQL.*2014|2014.*SQL' })
    if ($hits.Count -eq 1) { return $hits[0] }
    if ($hits.Count -gt 1) {
        Write-Log '找到多个 SQL 2014 镜像，请手动挂载需要的镜像，再指定其根目录的 setup.exe。' 'Yellow'
    }
    return $null
}

function Get-SqlIsoDrive {
    param([string]$Path)
    $img = Get-DiskImage -ImagePath $Path -ErrorAction SilentlyContinue
    if (-not $img -or -not $img.Attached) { return $null }
    # 光盘盘符属于卷，挂载完成后卷信息可能稍迟才出现。
    foreach ($vol in @($img | Get-Volume -ErrorAction SilentlyContinue)) {
        if ($vol.DriveLetter -match '^[A-Z]$' -and (Test-Sql2014Media "$($vol.DriveLetter):\")) {
            return $vol.DriveLetter
        }
    }
    return $null
}

function Find-SetupMedia {
    $iso = Get-BundledSqlIso
    if ($iso) {
        $letter = Get-SqlIsoDrive -Path $iso.FullName
        if ($letter) { return ("{0}:\setup.exe" -f $letter) }
    }
    $setups = @()
    foreach ($vol in @(Get-Volume -ErrorAction SilentlyContinue)) {
        if ($vol.DriveLetter -notmatch '^[A-Z]$') { continue }
        $root = "$($vol.DriveLetter):\"
        if (Test-Sql2014Media $root) { $setups += ($root + 'setup.exe') }
    }
    if ($setups.Count -eq 1) { return $setups[0] }
    if ($setups.Count -gt 1) { Write-Log '发现多个安装介质，请手动选择 setup.exe。' 'Yellow' }
    return $null
}

function Mount-BundledIso {
    $iso = Get-BundledSqlIso
    if (-not $iso) { return $null }
    try {
        $img = Get-DiskImage -ImagePath $iso.FullName -ErrorAction SilentlyContinue
        if (-not $img -or -not $img.Attached) {
            $null = Mount-DiskImage -ImagePath $iso.FullName -ErrorAction Stop
        }
        for ($retry = 0; $retry -lt 12; $retry++) {
            $letter = Get-SqlIsoDrive -Path $iso.FullName
            if ($letter) { return $letter }
            Start-Sleep -Milliseconds 500
        }
        Write-Log '未能在镜像中定位 setup.exe，请检查已挂载的安装介质。' 'Yellow'
    } catch {
        Write-Log ("挂载安装介质失败: {0}" -f $_.Exception.Message) 'Yellow'
    }
    return $null
}

# ---------- 部署 Visual C++ 运行库 ----------
function Test-VCRuntime {
    param([string]$Version, [string]$Arch, [string]$Pattern = '')
    $roots = @("HKLM:\SOFTWARE\Microsoft\VisualStudio\$Version\VC\Runtimes\$Arch")
    if ($env:PROCESSOR_ARCHITECTURE -ne 'X86') {
        $roots += "HKLM:\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\$Version\VC\Runtimes\$Arch"
    }
    if ($Version -eq '9.0') {
        # VC++ 2008 的检测键在 Microsoft\VC90\Runtimes (老代码查 VisualStudio\9.0 会漏检)
        $roots += "HKLM:\SOFTWARE\Microsoft\VC90\Runtimes\$Arch"
        if ($env:PROCESSOR_ARCHITECTURE -ne 'X86') {
            $roots += "HKLM:\SOFTWARE\WOW6432Node\Microsoft\VC90\Runtimes\$Arch"
        }
    }
    foreach ($root in $roots) {
        $installed = (Get-ItemProperty -LiteralPath $root -Name Installed -ErrorAction SilentlyContinue).Installed
        if ($installed -eq 1) { return $true }
    }
    # 兜底: 通过卸载列表 DisplayName 判断 (兼容半残/其他注册方式)
    if ($Pattern) {
        $unPaths = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
        if ($env:PROCESSOR_ARCHITECTURE -ne 'X86') {
            $unPaths += 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
        }
        foreach ($un in $unPaths) {
            foreach ($item in (Get-ChildItem -LiteralPath $un -ErrorAction SilentlyContinue)) {
                $dn = (Get-ItemProperty -LiteralPath $item.PSPath -Name DisplayName -ErrorAction SilentlyContinue).DisplayName
                if ($dn -and $dn -match $Pattern) { return $true }
            }
        }
    }
    return $false
}

function Install-VCRedistMsiFallback {
    param([string]$ExePath, [string]$StageBase, [string]$Name)
    # 引导器解包到纯英文临时目录, 再用 msiexec 直装, 绕过引导器兼容性问题 (2008 退出码 4096 / 2010 退出码 0 未生效)
    $dir = Join-Path $StageBase ('msi_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
    Start-Process -FilePath $ExePath -ArgumentList @(('/x:"{0}"' -f $dir), '/q') -Wait -NoNewWindow -ErrorAction Stop
    $msi = Join-Path $dir 'vc_red.msi'
    if (-not (Test-Path -LiteralPath $msi)) {
        Start-Process -FilePath $ExePath -ArgumentList @('/layout', ('"{0}"' -f $dir), '/q') -Wait -NoNewWindow -ErrorAction Stop
        $msi = Get-ChildItem -LiteralPath $dir -Filter '*.msi' -Recurse -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
    }
    if (-not $msi -or -not (Test-Path -LiteralPath $msi)) {
        Write-Log ("  [失败] {0}: 引导器解包失败, 无法得到 MSI" -f $Name) 'Red'
        return $null
    }
    Write-Log ("  {0}: 改用 MSI 直装 (REBOOT=ReallySuppress) ..." -f $Name) 'Yellow'
    $p3 = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', "`"$msi`"", '/q', 'REBOOT=ReallySuppress') `
        -Wait -PassThru -NoNewWindow -ErrorAction Stop
    return $p3.ExitCode
}

function Deploy-VCRedist {
    Write-Log ''
    Write-Log '---- 部署 Visual C++ 运行库 ----' 'Cyan'
    $redistDir = Join-Path $ToolRoot 'redist'
    if (-not (Test-Path -LiteralPath $redistDir)) {
        Write-Log ("未找到运行库安装包目录: {0}" -f $redistDir) 'Red'
        Write-Log '请把 VC++ 安装包放入 redist 目录, 或重新获取完整软件包。' 'Yellow'
        return $false
    }

    $is64 = ($env:PROCESSOR_ARCHITECTURE -eq 'AMD64') -or ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64')
    $targets = @(
        @{ Name = 'VC++ 2008 SP1 (x86)'; Version = '9.0';  Arch = 'X86'; File = '2008\vcredist_x86.exe'; Need = $true;  Pattern = 'Visual C\+\+ 2008 Redistributable - x86' }
        @{ Name = 'VC++ 2008 SP1 (x64)'; Version = '9.0';  Arch = 'X64'; File = '2008\vcredist_x64.exe'; Need = $is64; Pattern = 'Visual C\+\+ 2008 Redistributable - x64' }
        @{ Name = 'VC++ 2010 SP1 (x86)'; Version = '10.0'; Arch = 'X86'; File = '2010\vcredist_x86.exe'; Need = $true;  Pattern = 'Visual C\+\+ 2010\s+x86 Redistributable' }
        @{ Name = 'VC++ 2010 SP1 (x64)'; Version = '10.0'; Arch = 'X64'; File = '2010\vcredist_x64.exe'; Need = $is64; Pattern = 'Visual C\+\+ 2010\s+x64 Redistributable' }
        @{ Name = 'VC++ 2012 (x86)';     Version = '11.0'; Arch = 'X86'; File = '2012\vcredist_x86.exe'; Need = $true;  Pattern = 'Visual C\+\+ 2012 Redistributable \(x86\)' }
        @{ Name = 'VC++ 2012 (x64)';     Version = '11.0'; Arch = 'X64'; File = '2012\vcredist_x64.exe'; Need = $is64; Pattern = 'Visual C\+\+ 2012 Redistributable \(x64\)' }
        @{ Name = 'VC++ 2013 (x86)';     Version = '12.0'; Arch = 'X86'; File = '2013\vcredist_x86.exe'; Need = $true;  Pattern = 'Visual C\+\+ 2013 Redistributable \(x86\)' }
        @{ Name = 'VC++ 2013 (x64)';     Version = '12.0'; Arch = 'X64'; File = '2013\vcredist_x64.exe'; Need = $is64; Pattern = 'Visual C\+\+ 2013 Redistributable \(x64\)' }
        @{ Name = 'VC++ 2015-2022 (x86)'; Version = '14.0'; Arch = 'X86'; File = '2015-2022\vc_redist.x86.exe'; Need = $true;  Pattern = 'Visual C\+\+ 2015[ -]2022 Redistributable \(x86\)' }
        @{ Name = 'VC++ 2015-2022 (x64)'; Version = '14.0'; Arch = 'X64'; File = '2015-2022\vc_redist.x64.exe'; Need = $is64; Pattern = 'Visual C\+\+ 2015[ -]2022 Redistributable \(x64\)' }
    )

    $allOk = $true
    foreach ($t in $targets) {
        if (-not $t.Need) { continue }
        if (Test-VCRuntime $t.Version $t.Arch $t.Pattern) {
            Write-Log ("  [已安装] {0}" -f $t.Name) 'Green'
            continue
        }
        $installer = Join-Path $redistDir $t.File
        if (-not (Test-Path -LiteralPath $installer)) {
            Write-Log ("  [失败] {0}: 缺少安装包 {1}" -f $t.Name, $t.File) 'Red'
            $allOk = $false
            continue
        }
        Write-Log ("  正在静默安装 {0} ..." -f $t.Name) 'Yellow'
        # 老版本 VC++ 安装器(2008/2010)对非 ANSI 路径敏感, 统一复制到纯英文临时目录再安装
        $stageDir = Join-Path $env:TEMP 'SQL2014Redist'
        $staged = Join-Path $stageDir $t.File
        $args = @('/q', '/norestart')
        if ($t.Version -eq '9.0') {
            # VC++ 2008 官方静默参数是 /q, 不支持 /norestart (传了可能报 4096)
            $args = @('/q')
        } elseif ($t.Version -eq '14.0') {
            $args = @('/install', '/quiet', '/norestart')
        }
        try {
            New-Item -ItemType Directory -Force -Path (Split-Path $staged -Parent) -ErrorAction Stop | Out-Null
            Copy-Item -LiteralPath $installer -Destination $staged -Force -ErrorAction Stop
            $proc = Start-Process -FilePath $staged -ArgumentList $args -Wait -PassThru -ErrorAction Stop
        } catch {
            Write-Log ("  [失败] 无法准备或启动 {0}。{1}" -f $t.Name, $_.Exception.Message) 'Red'
            $allOk = $false
            continue
        }
        if ((Test-DismSuccess $proc.ExitCode) -and (Test-VCRuntime $t.Version $t.Arch $t.Pattern)) {
            Write-Log ("  [成功] {0}" -f $t.Name) 'Green'
            continue
        }
        if (Test-DismSuccess $proc.ExitCode) {
            Write-Log ("  [警告] {0} 引导器返回 0 但未检测到, 尝试 MSI 直装..." -f $t.Name) 'Yellow'
        } else {
            Write-Log ("  [失败] {0}: 引导器退出码 {1}, 尝试 MSI 直装..." -f $t.Name, $proc.ExitCode) 'Red'
        }
        try {
            $msiCode = Install-VCRedistMsiFallback -ExePath $staged -StageBase $stageDir -Name $t.Name
        } catch {
            Write-Log ("  [失败] {0} 解包或 MSI 直装失败。{1}" -f $t.Name, $_.Exception.Message) 'Red'
            $allOk = $false
            continue
        }
        if (($null -ne $msiCode) -and (Test-DismSuccess $msiCode) -and (Test-VCRuntime $t.Version $t.Arch $t.Pattern)) {
            if ($msiCode -eq 3010) {
                Write-Log ("  [成功] {0} (MSI 直装, 需要重启生效)" -f $t.Name) 'Green'
            } else {
                Write-Log ("  [成功] {0} (MSI 直装)" -f $t.Name) 'Green'
            }
        } else {
            Write-Log ("  [失败] {0}: 引导器与 MSI 直装均未生效 (MSI 退出码 {1})" -f $t.Name, $msiCode) 'Red'
            $allOk = $false
        }
    }
    if ($allOk) { Write-Log 'VC++ 运行库全部就绪。' 'Green' } else { Write-Log '部分 VC++ 运行库未就绪。' 'Red' }
    return $allOk
}

function Confirm-Reboot {
    $ans = Read-Host '确认立即重启这台电脑? (y/n)'
    if ($ans -match '^[yY]') {
        Write-Log '正在重启电脑, 重启完成后请重新运行一键部署...' 'Green'
        Restart-Computer -Force
    } else {
        Write-Log '已取消重启。' 'Yellow'
    }
}

function Invoke-BundledVstaPlugin {
    $plugin = Join-Path $ToolRoot 'SQL2014VSTAFix\VSTAFix.ps1'
    if (Test-Path -LiteralPath $plugin) {
        Write-Log '正在启动 SQL 安装卡死修复插件 (可预装 VSTA / 清理卡死进程 / 带 /SkipInstallerRunCheck 启动)...' 'Cyan'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $plugin | Out-Host
    } else {
        Write-Log ("未找到内置插件: {0}" -f $plugin) 'Red'
        Write-Log '请确认 SQL2014VSTAFix 文件夹与主脚本在同一目录。' 'Yellow'
    }
}

function Invoke-BundledPS2Plugin {
    $plugin = Join-Path $ToolRoot 'PS2Restore\PS2Restore.ps1'
    if (-not (Test-Path -LiteralPath $plugin -PathType Leaf)) {
        Write-Log ("缺少 PowerShell 2.0 恢复插件: {0}" -f $plugin) 'Red'
        return
    }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $plugin | Out-Host
}

function Show-SP3Options {
    $patch = Join-Path $ToolRoot 'SP3\SQLServer2014SP3-KB4022619-x64-CHS.exe'
    $url = 'https://www.microsoft.com/en-us/download/details.aspx?id=57474'
    if (Test-Path -LiteralPath $patch -PathType Leaf) {
        Write-Log ("本地 SQL Server 2014 SP3 中文 x64 补丁: {0}" -f $patch) 'Green'
        $choice = Read-Host '1 = 在资源管理器中选中补丁，2 = 打开官方下载页，回车返回'
        if ($choice -eq '1') {
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"{0}"' -f $patch)
        } elseif ($choice -eq '2') {
            Start-Process $url
        }
    } else {
        Write-Log '未找到本地 SP3 补丁。' 'Yellow'
        if ((Read-Host '是否打开微软官方下载页？输入 y 打开，回车返回') -eq 'y') {
            Start-Process $url
        }
    }
}

function Find-VS2010Sp1Patch {
    $local = Join-Path $ToolRoot 'VS2010Fix\vspatches\VS10sp1-KB983509.msp'
    if (Test-Path -LiteralPath $local -PathType Leaf) { return $local }
    # 本地补丁缺失时，继续查找已挂载或已解压的安装介质。
    $vols = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter } | Select-Object -ExpandProperty DriveLetter)
    foreach ($d in $vols) {
        $p = "$d`:\redist\VisualStudioShell\VS10sp1-KB983509.msp"
        if (Test-Path -LiteralPath $p) { return $p }
    }
    foreach ($d in $vols) {
        foreach ($s in @(Get-ChildItem -LiteralPath "$d`:\" -Directory -ErrorAction SilentlyContinue)) {
            $p = Join-Path $s.FullName 'redist\VisualStudioShell\VS10sp1-KB983509.msp'
            if (Test-Path -LiteralPath $p) { return $p }
        }
    }
    return $null
}

function Repair-VS2010ShellInstance {
    Write-Log ''
    Write-Log '---- 修复: 需要更新的 VS2010 实例 ----' 'Cyan'
    Write-Log 'SQL Server 2014 安装规则要求系统里的 VS2010 (Shell) 实例升级到 SP1, 否则报"需要更新以前的 Visual Studio 2010 实例"。' 'Yellow'
    $msp = Find-VS2010Sp1Patch
    if (-not $msp) {
        Write-Log '未找到 VS10sp1-KB983509.msp。请检查 VS2010Fix\vspatches 或挂载 SQL Server 2014 安装介质。' 'Red'
        return $false
    }
    Write-Log ("找到补丁: {0}" -f $msp) 'Green'
    if (-not $script:Silent) {
        $ans = Read-Host '确认安装这个补丁? (y/n, 默认 n)'
        if ($ans -notmatch '^[yY]') { Write-Log '已取消。' 'Yellow'; return $false }
    }
    Write-Log '正在安装 VS2010 SP1 补丁 (约 170MB, 可能需要几分钟, 请耐心等待)...' 'Yellow'
    $p = Start-Process -FilePath 'msiexec.exe' `
        -ArgumentList @('/p', "`"$msp`"", '/qn', 'REBOOT=ReallySuppress') `
        -Wait -PassThru -NoNewWindow
    if (Test-DismSuccess $p.ExitCode) {
        Write-Log ("补丁安装完成 (退出码 {0})。建议重启电脑后重新运行 SQL 安装程序。" -f $p.ExitCode) 'Green'
        return $true
    }
    Write-Log ("补丁安装失败 (退出码 {0})。可尝试先卸载旧的 Visual Studio 2010 组件, 或双击该 msp 查看详细报错。" -f $p.ExitCode) 'Red'
    return $false
}

function Confirm-LaunchDespiteRebootFlags {
    # 返回 $null = 无关键标记无需跳过; $true = 允许跳过并继续; $false = 取消
    $flags = Get-PendingFlags
    $hasRule = ($flags.PendingFileRename -gt 0) -or $flags.CBS_RebootPending -or $flags.WU_RebootRequired
    if (-not $hasRule) { return $null }
    if ($SkipRebootRule) {
        Write-Log '检测到重启标记, 已启用"跳过重启检测", 将继续 (启动时附加 /SkipRules=RebootRequiredCheck)。' 'Yellow'
        return $true
    }
    $ans = Read-Host '仍有关键重启标记, 安装可能报"重新启动计算机规则失败"。y = 跳过检测继续安装, 直接回车 = 取消'
    if ($ans -match '^[yY]') {
        Write-Log '已选择跳过重启检测, 将继续 (启动时附加 /SkipRules=RebootRequiredCheck)。' 'Yellow'
        return $true
    }
    Write-Log '已取消启动。建议先重启电脑, 或稍后重试。' 'Yellow'
    return $false
}

function Get-SetupLaunchArgs {
    param([bool]$SkipRule)
    $args = @('/SkipInstallerRunCheck')
    if ($SkipRule) { $args += '/SkipRules=RebootRequiredCheck' }
    return $args
}

function Show-DeployOptions {
    param([bool]$Ready)
    while ($true) {
        Write-Host ''
        if ($Ready) {
            Write-Log '部署完成。接下来可选操作:' 'Cyan'
            Write-Host '  1. 立即运行 SQL Server 2014 安装程序 (自动查找安装介质)'
            Write-Host '  2. 定位 SQL Server 2014 SP3 本地补丁或打开官方下载页'
            Write-Host '  3. 重启电脑 (推荐, 让修复完全生效)'
            Write-Host '  4. 若安装卡住, 运行内置卡死修复插件 (VSTA)'
            Write-Host '  0. 退出, 稍后手动安装'
        } else {
            Write-Log '部署未完全就绪, 可选操作:' 'Yellow'
            Write-Host '  1. 重启电脑后重新部署'
            Write-Host '  2. 重新检查环境'
            Write-Host '  0. 退出'
        }
        $ans = Read-Host '请选择'
        switch ($ans) {
            '1' {
                if ($Ready) {
                    $setup = Find-SetupMedia
                    if (-not $setup) {
                        $letter = Mount-BundledIso
                        if ($letter) { $setup = ("{0}:\setup.exe" -f $letter) }
                    }
                    if (-not $setup) {
                        $p = Read-Host '请指定安装介质根目录的 setup.exe 完整路径（直接回车跳过）'
                        if ($p) { $setup = Get-SpecifiedSetup -Path $p }
                    }
                    if ($setup) {
                        # 启动前只复查，不删除系统待处理任务。
                        $skipRule = Confirm-LaunchDespiteRebootFlags
                        if ($skipRule -eq $false) { return }
                        $setupArgs = Get-SetupLaunchArgs -SkipRule ($skipRule -eq $true)
                        Write-Log ("正在启动: {0}  {1}" -f $setup, ($setupArgs -join ' ')) 'Green'
                        Start-Process -FilePath $setup -ArgumentList $setupArgs
                        return
                    }
                } else {
                    Confirm-Reboot
                    return
                }
            }
            '2' {
                if ($Ready) {
                    Show-SP3Options
                } else {
                    Show-EnvironmentReport
                }
            }
            '3' {
                if ($Ready) {
                    Confirm-Reboot
                    return
                }
                Write-Log '无效选项, 请重新选择。' 'Red'
            }
            '4' {
                if ($Ready) {
                    Invoke-BundledVstaPlugin
                } else {
                    Write-Log '无效选项, 请重新选择。' 'Red'
                }
            }
            '0' { return }
            default { Write-Log '无效选项, 请重新选择。' 'Red' }
        }
    }
}

function Invoke-Deploy {
    Write-Log ''
    Write-Log '================ 一键部署开始 ================' 'Cyan'

    if (-not $Force) {
        $ans = Read-Host '将启用 .NET 3.5、PowerShell 2.0 并部署 VC++ 运行库，保留待重启标记及 RunOnce。确认继续？(y/n)'
        if ($ans -notmatch '^[yY]') {
            Write-Log '已取消部署。' 'Yellow'
            return 2
        }
    }

    $steps = New-Object System.Collections.Generic.List[object]
    $flagsBefore = Get-PendingFlags

    # 1. 环境检查
    Show-EnvironmentReport

    # 2. 启用 .NET Framework 3.5
    $r1 = Enable-NetFx3
    $steps.Add([pscustomobject]@{
        步骤 = '启用 .NET Framework 3.5'
        状态 = $(if ($r1) { '成功' } else { '失败' })
    })

    # 3. 启用 Windows PowerShell 2.0
    $r2 = Enable-PowerShellV2
    $steps.Add([pscustomobject]@{
        步骤 = '启用 Windows PowerShell 2.0'
        状态 = $(if ($r2) { '成功' } else { '未通过验证' })
    })

    # 4. 部署 Visual C++ 运行库
    $r3 = Deploy-VCRedist
    $steps.Add([pscustomobject]@{
        步骤 = '部署 Visual C++ 运行库'
        状态 = $(if ($r3) { '成功' } else { '失败' })
    })

    # 5. 复核前置组件和重启标记，不自动删除系统任务。
    $flagsAfter = Get-PendingFlags
    $net3State = Get-FeatureState 'NetFx3'
    $ps2 = Test-PowerShellV2Ready
    # SQL "重新启动计算机规则"实际检查 PFRO/CBS/WU 三项; RunOnce 不检查, 可跳过
    $ruleLeft = ($flagsAfter.PendingFileRename -gt 0) -or $flagsAfter.CBS_RebootPending -or $flagsAfter.WU_RebootRequired
    $runOnceLeft = ($flagsAfter.RunOnce -gt 0)
    $steps.Add([pscustomobject]@{
        步骤 = '复查待重启标记（自动模式保留原状）'
        状态 = $(if ($ruleLeft) { '仍需重启' } else { '成功' })
    })
    $ready = ($net3State -eq 'Enabled') -and $ps2.Ready -and ($r3 -is [bool]) -and $r3 -and
             ((-not $ruleLeft) -or $SkipRebootRule)
    $summary = if (-not $ready) { '未就绪: 请检查前置组件和重启标记' }
               elseif ($ruleLeft) { '前置组件就绪，仍有重启标记。已选择跳过重启检查' }
               else { '前置组件就绪，请另行确认 SQL Server 2014 安装介质' }

    # 6. 写结果文件
    $os = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $result = [pscustomobject]@{
        生成时间 = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        计算机名 = $env:COMPUTERNAME
        系统     = "$($os.ProductName) Build $($os.CurrentBuildNumber)"
        工具版本 = $script:ToolVersion
        '.NET 3.5'     = $net3State
        'PowerShell 2.0' = $ps2.State
        'PowerShell 2.0 引擎实测' = $ps2.Func
        'VC++ 运行库' = $r3
        待重启标记_前 = [pscustomobject]@{
            PendingFileRename = $flagsBefore.PendingFileRename
            CBS = $flagsBefore.CBS_RebootPending
            WU  = $flagsBefore.WU_RebootRequired
            RunOnce = $flagsBefore.RunOnce
        }
        待重启标记_后 = [pscustomobject]@{
            PendingFileRename = $flagsAfter.PendingFileRename
            CBS = $flagsAfter.CBS_RebootPending
            WU  = $flagsAfter.WU_RebootRequired
            RunOnce = $flagsAfter.RunOnce
        }
        部署步骤 = $steps
        结论 = $summary
    }
    $result | ConvertTo-Json -Depth 6 |
        Set-Content -LiteralPath (Join-Path $ToolRoot '部署状态.json') -Encoding UTF8

    $txt = New-Object System.Collections.Generic.List[string]
    $txt.Add('===== SQL Server 2014 一键部署结果 =====')
    $txt.Add("生成时间: $($result.生成时间)")
    $txt.Add("计算机名: $($result.计算机名)")
    $txt.Add("系统: $($result.系统)")
    $txt.Add("工具版本: $($script:ToolVersion)")
    $txt.Add('')
    $txt.Add('-- 部署步骤 --')
    foreach ($s in $steps) { $txt.Add("  [$($s.状态)] $($s.步骤)") }
    $txt.Add('')
    $txt.Add('-- 待重启标记 --')
    $txt.Add("  前: 文件操作 $($flagsBefore.PendingFileRename) 条, CBS=$($flagsBefore.CBS_RebootPending), WU=$($flagsBefore.WU_RebootRequired), RunOnce=$($flagsBefore.RunOnce) 条")
    $txt.Add("  后: 文件操作 $($flagsAfter.PendingFileRename) 条, CBS=$($flagsAfter.CBS_RebootPending), WU=$($flagsAfter.WU_RebootRequired), RunOnce=$($flagsAfter.RunOnce) 条")
    $txt.Add('')
    $txt.Add("结论: $($result.结论)")
    $txt.Add('=======================================')
    Set-Content -LiteralPath (Join-Path $ToolRoot '部署结果.txt') -Value $txt -Encoding UTF8

    # 7. 屏幕状态
    Write-Log ''
    Write-Log '================ 部署状态 ================' 'Cyan'
    foreach ($s in $steps) {
        $color = if ($s.状态 -eq '成功') { 'Green' }
                 elseif ($s.状态 -eq '仍需重启') { 'Yellow' }
                 else { 'Red' }
        Write-Log ("  [{0}] {1}" -f $s.状态, $s.步骤) $color
    }
    Write-Log ("待重启标记: 前({0}条/CBS={1}/WU={2}) -> 后({3}条/CBS={4}/WU={5})" -f `
        $flagsBefore.PendingFileRename, $flagsBefore.CBS_RebootPending, $flagsBefore.WU_RebootRequired, `
        $flagsAfter.PendingFileRename, $flagsAfter.CBS_RebootPending, $flagsAfter.WU_RebootRequired)
    if ($runOnceLeft) {
        Write-Log ("RunOnce 仍有 {0} 条残留 (SQL 规则不检查, 已跳过, 不影响就绪判定)。" -f $flagsAfter.RunOnce) 'Yellow'
    }
    if ($ruleLeft) {
        if ($SkipRebootRule) {
            Write-Log '仍有 SQL 规则检查的重启标记残留, 但已启用"跳过重启检测", 不阻塞就绪判定。' 'Yellow'
        } else {
            Write-Log '仍有 SQL 规则检查的重启标记残留 (PFRO/CBS/WU), 请重启电脑或按提示处理后再装。' 'Red'
        }
    }
    Write-Log ("结果文件: {0}" -f (Join-Path $ToolRoot '部署结果.txt')) 'DarkGray'

    if ($ready) {
        $setup = Find-SetupMedia
        if (-not $setup) {
            $isoDrive = Mount-BundledIso
            if ($isoDrive) { $setup = ("{0}:\setup.exe" -f $isoDrive) }
        }
        if ($setup) {
            Write-Log ("找到安装程序: {0}" -f $setup) 'Green'
        } else {
            Write-Log '未定位 SQL Server 2014 安装介质，请另行提供 ISO 或 setup.exe。' 'Yellow'
        }
        Write-Log $summary $(if ($ruleLeft) { 'Yellow' } else { 'Green' })
        Show-DeployOptions -Ready $true
        return 0
    }
    Write-Log '结论: 未就绪, 仍有问题需要处理 (见上方红色条目)。' 'Red'
    Show-DeployOptions -Ready $false
    return 1
}

# ---------- 一键修复 ----------
function Invoke-FixAll {
    Write-Log ''
    Write-Log '================ 一键修复 ================' 'Cyan'
    if (-not $Force) {
        Write-Host ''
        Write-Host '即将执行:' -ForegroundColor Yellow
        Write-Host '  1. 启用 .NET Framework 3.5' -ForegroundColor Yellow
        Write-Host '  2. 启用 Windows PowerShell 2.0 (必要时询问是否使用内置 ps2DLC 应急恢复)' -ForegroundColor Yellow
        Write-Host '  3. 部署 Visual C++ 运行库' -ForegroundColor Yellow
        Write-Host '  4. 复查待重启标记，保留全部标记和 RunOnce' -ForegroundColor Yellow
        $ans = Read-Host '确认在这台电脑上执行全部修复? (y/n)'
        if ($ans -notmatch '^[yY]') {
            Write-Log '已取消。' 'Yellow'
            return
        }
    }
    Show-EnvironmentReport
    $netOk = Enable-NetFx3
    $psOk = Enable-PowerShellV2
    $vcOk = Deploy-VCRedist
    $flags = Get-PendingFlags
    Write-Log ''
    if (-not ($netOk -and $psOk -and $vcOk)) {
        Write-Log '部分前置组件未通过验证，请检查上方记录。' 'Red'
    } elseif ($flags.PendingFileRename -gt 0 -or $flags.CBS_RebootPending -or $flags.WU_RebootRequired) {
        Write-Log '检测到待重启标记，已原样保留。请重启后复查。' 'Yellow'
    } else {
        Write-Log '前置组件修复完成。安装 SQL Server 2014 后可用菜单 6 定位 SP3 补丁。' 'Green'
    }
}

# ---------- 菜单 ----------
function Show-Menu {
    Write-Host ''
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ('   SQL Server 2014 部署修复工具 v' + $script:ToolVersion) -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host '   1. 环境检查报告'
    Write-Host '   2. 启用 .NET Framework 3.5'
    Write-Host '   3. 启用 Windows PowerShell 2.0 (24H2+ 用内置 ps2DLC 恢复)'
    Write-Host '   4. 检查待重启标记和 RunOnce（确认并备份后可手动清理）'
    Write-Host '   5. 一键修复前置组件 (2+3+7，保留重启标记和 RunOnce)'
    Write-Host '   6. 定位 SQL Server 2014 SP3 本地补丁或打开官方下载页'
    Write-Host '   7. 部署 Visual C++ 运行库'
    Write-Host '   8. SQL 安装卡死修复插件 (VSTA/清理卡死进程)'
    Write-Host '   9. 修复 VS2010 实例（优先使用内置 VS10 SP1 补丁）'
    Write-Host '  10. 打开 PowerShell 2.0 独立恢复插件（交互菜单）'
    Write-Host '   0. 退出'
    Write-Host '--------------------------------------------' -ForegroundColor Cyan
}

# ---------- 主流程 ----------
Write-Log '==================================================' 'Cyan'
Write-Log (' SQL Server 2014 部署修复工具 v' + $script:ToolVersion + '  启动时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) 'Cyan'
Write-Log ("日志文件: {0}" -f $LogFile)
Write-Log '==================================================' 'Cyan'

if ($Check) {
    Show-EnvironmentReport
    Write-Log '只检查模式结束, 未对系统做任何修改。' 'Green'
    exit
}

if ($Deploy) {
    $code = Invoke-Deploy
    exit $code
}

if ($FixAll) {
    Invoke-FixAll
    exit
}

while ($true) {
    Show-Menu
    $choice = Read-Host '请选择操作'
    switch ($choice) {
        '1' { Show-EnvironmentReport; Pause-Screen }
        '2' { $null = Enable-NetFx3; Pause-Screen }
        '3' { $null = Enable-PowerShellV2; Pause-Screen }
        '4' { $null = Clear-PendingReboot; Pause-Screen }
        '5' { Invoke-FixAll; Pause-Screen }
        '6' { Show-SP3Options }
        '7' { $null = Deploy-VCRedist; Pause-Screen }
        '8' { Invoke-BundledVstaPlugin; Pause-Screen }
        '9' { $null = Repair-VS2010ShellInstance; Pause-Screen }
        '10' { Invoke-BundledPS2Plugin; Pause-Screen }
        '0' { Write-Log '再见!' 'Green'; exit }
        default { Write-Log '无效输入, 请重新选择。' 'Red' }
    }
}
