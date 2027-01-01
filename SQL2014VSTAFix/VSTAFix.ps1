#Requires -Version 5.1
<#
  SQL Server 2014 安装卡死修复插件

  解决: 在 Windows 10/11 上安装 SQL Server 2014 时, 安装程序卡在
        "install_vsta_cpu32_action" (以及 Install_VCRuntime_Cpu32_Action /
        Install_VSShell_Cpu32_Action 等"安装支持组件"步骤) 不动。

  原因: 该阶段安装的是 VSTA 2.0 等 2008 时代旧组件, 安装器需要停掉并重启
        Windows Installer 服务 (msiserver), 在新系统上停不掉就死循环。

  方案: 1) 用 /SkipInstallerRunCheck 启动安装程序 (跳过该检查, 社区验证有效)
        2) 可选: 离线预装内置的 VSTA 2.0 运行时 (不需要安装介质)
        3) 可选: 结束卡住的 SQL/VSTA 安装进程后重新启动

  用法:
    .\VSTAFix.ps1               交互菜单
    .\VSTAFix.ps1 -Auto         自动检测介质，确认后清理匹配进程并带参数启动
    .\VSTAFix.ps1 -Auto -Preinstall  同上, 启动前先离线预装 VSTA 组件
    .\VSTAFix.ps1 -SetupPath D:\setup.exe -Auto   手动指定安装程序
    .\VSTAFix.ps1 -Auto -SkipRebootRule  同时跳过"重启标记"规则检查 (附加 /SkipRules)

  v1.3  识别 SQL Server 2014 x64 原版目录, 支持工具包根目录的 ISO, 按卷查询挂载盘符
  v1.2  新增 -SkipRebootRule: 同时跳过"重启标记"规则检查 (附加 /SkipRules=RebootRequiredCheck)
  v1.1  找不到介质时自动搜索本机 SQL 2014 ISO 并挂载; 支持 ISO 解压到文件夹的场景
#>

param(
    [switch]$Auto,
    [switch]$Preinstall,
    [switch]$SkipRebootRule,
    [string]$SetupPath = ''
)

$ErrorActionPreference = 'Continue'
try { $Host.UI.RawUI.WindowTitle = 'SQL Server 2014 安装卡死修复插件' } catch { }
$script:ToolVersion = '1.3'

# ---------- 管理员自提升 ----------
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
$isAdmin = $currentPrincipal.IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    Write-Host ''
    Write-Host '本插件需要管理员权限, 正在重新以管理员身份启动...' -ForegroundColor Yellow
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($Auto)       { $argList += '-Auto' }
    if ($Preinstall) { $argList += '-Preinstall' }
    if ($SkipRebootRule) { $argList += '-SkipRebootRule' }
    if ($SetupPath)  { $argList += @('-SetupPath', ('"{0}"' -f $SetupPath.Trim('"'))) }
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
$script:LogFile = Join-Path $LogDir ('vstafix_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.log')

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

# ---------- 检测 SQL Server 2014 安装介质 ----------
function Get-DriveRoots {
    $roots = @()
    foreach ($di in [System.IO.DriveInfo]::GetDrives()) {
        if ($di.IsReady) { $roots += $di.RootDirectory.FullName }
    }
    return $roots
}

function Test-Sql2014Media {
    param([string]$Root)
    # 实际中文 x64 介质只有根目录 setup.exe，120 为 SQL Server 2014 的组件目录。
    return (Test-Path -LiteralPath (Join-Path $Root 'setup.exe') -PathType Leaf) -and
           (Test-Path -LiteralPath (Join-Path $Root 'redist\VSTA') -PathType Container) -and
           ((Test-Path -LiteralPath (Join-Path $Root 'x64\Setup\sql_common_core_msi\PFiles\SqlServr\120') -PathType Container) -or
            (Test-Path -LiteralPath (Join-Path $Root 'x64\setup.exe') -PathType Leaf))
}

function Get-SpecifiedSetup {
    param([string]$Path)
    $file = Get-Item -LiteralPath $Path.Trim().Trim('"') -ErrorAction SilentlyContinue
    if ($file -and $file.Name -ieq 'setup.exe' -and (Test-Sql2014Media $file.DirectoryName)) {
        return $file.FullName
    }
    Write-Log ("未识别为 SQL Server 2014 x64 安装介质，请指定介质根目录的 setup.exe。输入路径为 {0}" -f $Path) 'Red'
    return $null
}

function Find-SQLSetup {
    if ($SetupPath) { return Get-SpecifiedSetup $SetupPath }
    # 1) 各盘根目录 (挂载 ISO 的场景)
    foreach ($r in (Get-DriveRoots)) {
        if (Test-Sql2014Media $r) { return (Join-Path $r 'setup.exe') }
    }
    # 2) 各盘一级子目录 (ISO 解压到文件夹的场景)
    foreach ($r in (Get-DriveRoots)) {
        foreach ($s in @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue)) {
            if (Test-Sql2014Media $s.FullName) { return (Join-Path $s.FullName 'setup.exe') }
        }
    }
    return $null
}

function Find-SqlIsoFile {
    # 优先使用工具包或插件内的镜像，避免被下载目录里更大的其他版本抢先匹配。
    $localDirs = @((Split-Path -Parent $ToolRoot), $ToolRoot)
    $otherDirs = @([Environment]::GetFolderPath('Desktop'),
                   (Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Downloads')) + @(Get-DriveRoots)
    foreach ($d in ($localDirs + $otherDirs | Select-Object -Unique)) {
        if (-not $d -or -not (Test-Path -LiteralPath $d -PathType Container)) { continue }
        $depth = if ($localDirs -contains $d) { 0 } else { 1 }
        $hits = @(Get-ChildItem -LiteralPath $d -Filter '*.iso' -File -Depth $depth -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match 'SQL.*2014|2014.*SQL' } |
            Sort-Object FullName)
        if ($hits.Count -gt 1) {
            Write-Log ("在 {0} 找到多个 SQL 2014 镜像，请手动挂载目标镜像，再选菜单 5。" -f $d) 'Yellow'
            return $null
        }
        if ($hits.Count -eq 1) { return $hits[0].FullName }
    }
    return $null
}

function Mount-SqlIso {
    param([string]$IsoPath)
    try {
        Write-Log ("正在挂载安装介质: {0}" -f $IsoPath) 'Yellow'
        $img = Get-DiskImage -ImagePath $IsoPath -ErrorAction SilentlyContinue
        if (-not $img -or -not $img.Attached) {
            Mount-DiskImage -ImagePath $IsoPath -ErrorAction Stop | Out-Null
        }
        # 盘符属于卷，不能直接从 MSFT_DiskImage 对象读取。
        for ($retry = 0; $retry -lt 20; $retry++) {
            $volumes = @(Get-DiskImage -ImagePath $IsoPath -ErrorAction SilentlyContinue |
                Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -match '^[A-Z]$' })
            foreach ($volume in $volumes) {
                $root = '{0}:\' -f $volume.DriveLetter
                if (Test-Sql2014Media $root) {
                    Write-Log ("已识别 SQL Server 2014 安装介质 {0}" -f $root) 'Green'
                    return (Join-Path $root 'setup.exe')
                }
            }
            Start-Sleep -Milliseconds 500
        }
        Write-Log '未能从镜像卷确认有效的 SQL Server 2014 x64 安装目录，请检查盘符及镜像内容。' 'Yellow'
    } catch {
        Write-Log ("挂载失败: {0}" -f $_.Exception.Message) 'Red'
    }
    return $null
}

function Resolve-SqlSetup {
    $setup = Find-SQLSetup
    if ($setup -or $SetupPath) { return $setup }
    $iso = Find-SqlIsoFile
    if ($iso) { return Mount-SqlIso -IsoPath $iso }
    return $null
}

# ---------- 只选本次安装的 setup.exe 和它派生的 VSTA 安装进程 ----------
function Get-StuckSqlSetupProcesses {
    param([string]$Setup)
    if (-not $Setup) { return }
    $byId = @{}
    foreach ($proc in (Get-CimInstance Win32_Process -ErrorAction Stop)) {
        $byId[[int]$proc.ProcessId] = $proc
    }
    $found = @()
    foreach ($proc in $byId.Values) {
        $name = [string]$proc.Name
        $isRoot = ($name -ieq 'setup.exe' -and $proc.ExecutablePath -ieq $Setup)
        $isVsta = ($name -imatch '^VSTA.*setup\.exe$') -or
                  ($name -ieq 'msiexec.exe' -and $proc.CommandLine -match 'VSTA')
        if (-not $isRoot -and -not $isVsta) { continue }
        $current = $proc
        $depth = 0
        # 父进程必须早于子进程，拒绝已复用的 PID 和断裂的进程链。
        while ($current -and $depth -lt 64) {
            if ($current.Name -ieq 'setup.exe' -and $current.ExecutablePath -ieq $Setup) {
                $found += [pscustomobject]@{
                    PID = $proc.ProcessId; Name = $name; Path = $proc.ExecutablePath
                    Created = $proc.CreationDate; Depth = $depth
                }
                break
            }
            $parent = $byId[[int]$current.ParentProcessId]
            if (-not $parent -or -not $parent.CreationDate -or -not $current.CreationDate -or
                $parent.CreationDate -gt $current.CreationDate) { break }
            $current = $parent
            $depth++
        }
    }
    return $found | Sort-Object Depth -Descending
}

function Stop-StuckSqlSetupProcesses {
    param([string]$Setup)
    try {
        $procs = @(Get-StuckSqlSetupProcesses -Setup $Setup)
    } catch {
        Write-Log ("查询安装进程失败，已取消后续操作。{0}" -f $_.Exception.Message) 'Red'
        return $false
    }
    if ($procs.Count -eq 0) {
        Write-Log '未发现与所选介质关联的 SQL/VSTA 安装进程。' 'Green'
        return $true
    }
    Write-Log '以下进程与本次安装有关，工具不能判断它们是否卡死。' 'Yellow'
    foreach ($p in $procs) {
        Write-Log ("  PID={0} 名称={1} 路径={2}" -f $p.PID, $p.Name, $p.Path) 'Yellow'
    }
    if ((Read-Host '确认已卡死并强制结束以上进程？输入 YES 确认，其他输入取消') -cne 'YES') {
        Write-Log '操作已取消，未结束进程，也不会重新启动安装。' 'Yellow'
        return $false
    }
    foreach ($p in $procs) {
        try {
            $current = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $p.PID) -ErrorAction Stop
            if (-not $current) { continue }
            if (-not $p.Created -or $current.CreationDate -ne $p.Created -or
                $current.Name -ine $p.Name -or $current.ExecutablePath -ine $p.Path) {
                throw '进程身份无法确认或已改变。'
            }
            Stop-Process -Id $p.PID -Force -ErrorAction Stop
            Write-Log ("已结束进程 PID={0}，名称为 {1}。" -f $p.PID, $p.Name) 'Green'
        } catch {
            Write-Log ("结束进程 PID={0} 失败，已停止后续操作。{1}" -f $p.PID, $_.Exception.Message) 'Red'
            return $false
        }
    }
    return $true
}

# ---------- 离线预装 VSTA 2.0 运行时 (内置包, 不依赖安装介质) ----------
function Get-VstaTargets {
    return @(
        @{ Label = 'x86 运行时';      Rel = 'runtime\x86\VSTA_RT30.msi' }
        @{ Label = 'x64 运行时';      Rel = 'runtime\x64\VSTA_RT30.msi' }
        @{ Label = 'x86 中文语言包';  Rel = 'rtlp\x86\VSTA_RTLP30.msi' }
        @{ Label = 'x64 中文语言包';  Rel = 'rtlp\x64\VSTA_RTLP30.msi' }
    )
}

function Test-VstaFiles {
    $vstaDir = Join-Path $ToolRoot 'vsta'
    $complete = $true
    foreach ($t in (Get-VstaTargets)) {
        foreach ($file in @($t.Rel, [IO.Path]::ChangeExtension($t.Rel, '.cab'))) {
            $item = Get-Item -LiteralPath (Join-Path $vstaDir $file) -ErrorAction SilentlyContinue
            if (-not $item -or $item.PSIsContainer -or $item.Length -le 0) {
                Write-Log ("VSTA 组件缺失或为空，无法预装。请检查 {0}" -f $file) 'Red'
                $complete = $false
            }
        }
    }
    return $complete
}

function Install-BundledVsta {
    Write-Log ''
    Write-Log '---- 离线预装 VSTA 2.0 运行时 (内置包) ----' 'Cyan'
    if (-not (Test-VstaFiles)) { return $false }
    $vstaDir = Join-Path $ToolRoot 'vsta'
    $allOk = $true
    foreach ($t in (Get-VstaTargets)) {
        $msi = Join-Path $vstaDir $t.Rel
        Write-Log ("  正在静默安装 VSTA {0} ..." -f $t.Label) 'Yellow'
        try {
            $p = Start-Process -FilePath 'msiexec.exe' `
                -ArgumentList @('/i', "`"$msi`"", '/q', 'REBOOT=ReallySuppress') `
                -Wait -PassThru -NoNewWindow -ErrorAction Stop
        } catch {
            Write-Log ("VSTA {0} 安装进程启动失败。{1}" -f $t.Label, $_.Exception.Message) 'Red'
            return $false
        }
        if (($p.ExitCode -eq 0) -or ($p.ExitCode -eq 3010)) {
            Write-Log ("  [成功] VSTA {0} (退出码 {1})" -f $t.Label, $p.ExitCode) 'Green'
        } else {
            Write-Log ("  [失败] VSTA {0}: 退出码 {1}" -f $t.Label, $p.ExitCode) 'Red'
            $allOk = $false
        }
    }
    if ($allOk) { Write-Log 'VSTA 预装完成。' 'Green' } else { Write-Log '部分 VSTA 组件未装成功，请检查安装日志。' 'Red' }
    return $allOk
}

# ---------- 带 /SkipInstallerRunCheck 启动安装程序 ----------
function Start-SqlSetup {
    param([string]$Setup, [switch]$SkipRule)
    $args = @('/SkipInstallerRunCheck')
    if ($SkipRule) { $args += '/SkipRules=RebootRequiredCheck' }
    Write-Log ("正在启动 SQL Server 2014 安装程序: {0}  {1}" -f $Setup, ($args -join ' ')) 'Green'
    try {
        Start-Process -FilePath $Setup -ArgumentList $args -ErrorAction Stop
    } catch {
        Write-Log ("启动 SQL Server 安装程序失败。{0}" -f $_.Exception.Message) 'Red'
        return $false
    }
    Write-Log '已启动安装向导，请在向导中继续操作。' 'Cyan'
    return $true
}

# ---------- 环境检查 ----------
function Show-Status {
    Write-Log ''
    Write-Log '================ 环境检查 ================' 'Cyan'
    $setup = Find-SQLSetup
    if ($setup) {
        Write-Log ("SQL Server 2014 安装介质: 已检测到 -> {0}" -f $setup) 'Green'
    } else {
        Write-Log 'SQL Server 2014 安装介质: 未检测到 (插件会尝试自动搜索本机 ISO 并挂载; 也可手动输入路径)' 'Yellow'
    }
    try {
        $stuck = @(Get-StuckSqlSetupProcesses -Setup $setup)
    } catch {
        Write-Log ("查询安装进程失败。{0}" -f $_.Exception.Message) 'Red'
        return $false
    }
    if ($stuck.Count -gt 0) {
        Write-Log ("疑似卡住的安装进程: {0} 个" -f $stuck.Count) 'Yellow'
        foreach ($p in $stuck) { Write-Log ("  PID={0} {1} {2}" -f $p.PID, $p.Name, $p.Path) 'Yellow' }
    } else {
        Write-Log '疑似卡住的安装进程: 无' 'Green'
    }
    $complete = Test-VstaFiles
    if ($complete) { Write-Log '内置 VSTA 离线包的四组 MSI 和 CAB 文件均存在且非空。' 'Green' }
    Write-Log '==========================================' 'Cyan'
    return $complete
}

# ---------- 一键自动模式 ----------
function Invoke-Auto {
    Write-Log ''
    Write-Log '================ 一键修复开始 ================' 'Cyan'
    if ($Preinstall -and -not (Install-BundledVsta)) { return 1 }
    $setup = Resolve-SqlSetup
    if (-not $setup) {
        Write-Log '未能自动找到 SQL Server 2014 安装介质, 请任选一种方式:' 'Red'
        Write-Log '  1) 双击 ISO 文件挂载 (或右键 -> 装载) 后再运行本插件;' 'Yellow'
        Write-Log '  2) 把 ISO 解压到某个盘的一级目录 (例如 D:\sql2014\setup.exe);' 'Yellow'
        Write-Log '  3) 手动指定: .\VSTAFix.ps1 -SetupPath D:\setup.exe -Auto' 'Yellow'
        return 1
    }
    if (-not (Stop-StuckSqlSetupProcesses -Setup $setup)) { return 1 }
    if (-not (Start-SqlSetup $setup -SkipRule:$SkipRebootRule)) { return 1 }
    Write-Log '=============================================' 'Cyan'
    return 0
}

# ---------- 菜单 ----------
function Show-Menu {
    Write-Host ''
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ('   SQL Server 2014 安装卡死修复插件 v' + $script:ToolVersion) -ForegroundColor Cyan
    Write-Host '   解决卡在 install_vsta_cpu32_action 不动' -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host '   1. 检测介质并带 /SkipInstallerRunCheck 启动安装 (推荐)'
    Write-Host '   2. 先结束卡住的安装进程, 再带参数启动'
    Write-Host '   3. 离线预装 VSTA 2.0 运行时 (内置包)'
    Write-Host '   4. 只做环境检查'
    Write-Host '   5. 手动输入 setup.exe 路径并带参数启动'
    Write-Host '   0. 退出'
    Write-Host '--------------------------------------------' -ForegroundColor Cyan
}

# ---------- 主流程 ----------
Write-Log '==================================================' 'Cyan'
Write-Log (' SQL Server 2014 安装卡死修复插件 v' + $script:ToolVersion + '  启动时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) 'Cyan'
Write-Log ("日志文件: {0}" -f $LogFile)
Write-Log '==================================================' 'Cyan'

if ($Auto) {
    $code = Invoke-Auto
    exit $code
}

while ($true) {
    Show-Menu
    $choice = Read-Host '请选择操作'
    switch ($choice) {
        '1' {
            $setup = Resolve-SqlSetup
            if (-not $setup) {
                Write-Log '未能自动找到安装介质: 请挂载 ISO、把 ISO 解压到某盘一级目录, 或改用菜单 5 手动输入路径。' 'Red'
            } else {
                if (-not (Start-SqlSetup $setup -SkipRule:$SkipRebootRule)) { exit 1 }
                exit 0
            }
            Pause-Screen
        }
        '2' {
            $setup = Resolve-SqlSetup
            if (-not $setup) {
                Write-Log '未能自动找到安装介质: 请挂载 ISO、把 ISO 解压到某盘一级目录, 或改用菜单 5 手动输入路径。' 'Red'
            } else {
                if (-not (Stop-StuckSqlSetupProcesses -Setup $setup)) { exit 1 }
                if (-not (Start-SqlSetup $setup -SkipRule:$SkipRebootRule)) { exit 1 }
                exit 0
            }
            Pause-Screen
        }
        '3' { if (-not (Install-BundledVsta)) { exit 1 }; Pause-Screen }
        '4' { if (-not (Show-Status)) { exit 1 }; Pause-Screen }
        '5' {
            $p = Read-Host '请输入 setup.exe 完整路径 (例如 D:\setup.exe)'
            if ($p) {
                $selected = Get-SpecifiedSetup $p
                if ($selected) {
                    if (-not (Start-SqlSetup $selected -SkipRule:$SkipRebootRule)) { exit 1 }
                    exit 0
                }
            }
            Pause-Screen
        }
        '0' { Write-Log '再见!' 'Green'; exit }
        default { Write-Log '无效输入, 请重新选择。' 'Red' }
    }
}
