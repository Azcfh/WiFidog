#Requires -Version 5.1
<#
.SYNOPSIS
    Wi-Fi 看门狗：断网或 Wi-Fi 被关闭时自动打开，并切换到指定网络。

.DESCRIPTION
    每 N 秒检查一次，只在必要时动手：
      1. 无线网卡被禁用  -> 启用网卡
      2. 无线电关闭（Wi-Fi 开关 / 飞行模式） -> 打开无线电
      3. 没有互联网      -> 先重连当前目标网络，再按优先级切换其它目标网络

    只会在 -Networks 列表里的网络之间切换，不会自己连陌生 Wi-Fi。
    网络正常时完全不碰连接。

    检查间隔和目标网络可以通过 WiFi-Auto-GUI.ps1 面板修改，保存在脚本目录的
    wifi-auto.config.json 里；命令行参数优先级高于配置文件。

    必须通过 WiFi-Auto.bat 打开控制面板启动（或在面板里开启开机自启）
    才会自动切换。直接运行脚本、其它程序拉起时只会打印提示并退出，不会碰 Wi-Fi。
    -Diagnose 是只读诊断，不受此限制。

.PARAMETER IntervalSeconds
    正常检查间隔（秒），默认 20。故障时会自动拉长到至少 60 秒，避免疯狂重连。

.PARAMETER Networks
    允许连接的目标网络，按优先级排列。默认为空，需要先在控制面板里填写，
    或写进 wifi-auto.config.json。只会在这些网络之间切换。

.PARAMETER Once
    只检查 / 修复一次就退出，适合手动验证。

.PARAMETER Ask
    需要切换时在控制台列出候选网络，按数字自己选；10 秒没选就用优先级第一个。
    后台 / 计划任务里运行会自动退化成分优先级选择。

.PARAMETER Diagnose
    打印当前状态（网卡、无线电、SSID、联网、可见目标网络）后退出。

.PARAMETER ShowState
    每次检查都记录状态，而不只是在执行动作时记录。

.PARAMETER LogFile
    日志路径，默认脚本目录下的 wifi-auto.log。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\wifi-auto.ps1 -Diagnose

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\wifi-auto.ps1 -Once

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\wifi-auto.ps1 -Ask
#>
[CmdletBinding()]
param(
    [int]$IntervalSeconds = 20,
    [string[]]$Networks = @(),
    [switch]$Autostart,
    [switch]$Once,
    [switch]$Ask,
    [switch]$Diagnose,
    [switch]$ShowState,
    [string]$LogFile = ''
)

if (-not $LogFile) {
    $LogFile = Join-Path $PSScriptRoot 'wifi-auto.log'
}

$ErrorActionPreference = 'Continue'

$script:LogPath = $LogFile
$script:LastStateMessage = ''
$script:RadioInitialized = $false
$script:RadioAvailable = $false
$script:RadioAsTask = $null

# 联网探测目标：TCP 能通即认为有网。前三个是国内公共 DNS，最后一个走域名顺便验证 DNS。
$script:ConnectivityTargets = @(
    @{ Host = '223.5.5.5';       Port = 53  }
    @{ Host = '119.29.29.29';    Port = 53  }
    @{ Host = '114.114.114.114'; Port = 53  }
    @{ Host = 'www.baidu.com';   Port = 443 }
)

# ---------------------------------------------------------------------------
# 运行设置（由 WiFi-Auto-GUI 写入 wifi-auto.config.json；命令行参数优先级更高）
# ---------------------------------------------------------------------------

function Read-WifiConfig {
    $path = Join-Path $PSScriptRoot 'wifi-auto.config.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json)
    } catch {
        return $null
    }
}

# 运行中重新读一次配置，界面改了间隔/目标网络不用重启监控
function Update-RuntimeConfig {
    $cfg = Read-WifiConfig
    if (-not $cfg) { return }

    if (-not $script:IntervalFromParam -and $cfg.intervalSeconds) {
        $parsed = 0
        if ([int]::TryParse([string]$cfg.intervalSeconds, [ref]$parsed) -and $parsed -ge 5) {
            $script:Interval = $parsed
        }
    }
    if (-not $script:NetworksFromParam -and $cfg.networks) {
        $fromConfig = @($cfg.networks | ForEach-Object { [string]$_ } | Where-Object { $_ })
        if ($fromConfig.Count) { $script:NetworkList = $fromConfig }
    }
}

$script:IntervalFromParam = $PSBoundParameters.ContainsKey('IntervalSeconds')
$script:NetworksFromParam = $PSBoundParameters.ContainsKey('Networks')

$initialConfig = Read-WifiConfig

$script:Interval = 20
if ($script:IntervalFromParam) {
    $script:Interval = [Math]::Max(5, $IntervalSeconds)
} elseif ($initialConfig -and $initialConfig.intervalSeconds) {
    $parsedInterval = 0
    if ([int]::TryParse([string]$initialConfig.intervalSeconds, [ref]$parsedInterval) -and $parsedInterval -ge 5) {
        $script:Interval = $parsedInterval
    }
}

$script:NetworkList = @()
if ($script:NetworksFromParam) {
    $script:NetworkList = @($Networks)
} elseif ($initialConfig -and $initialConfig.networks) {
    $fromConfig = @($initialConfig.networks | ForEach-Object { [string]$_ } | Where-Object { $_ })
    if ($fromConfig.Count) { $script:NetworkList = $fromConfig }
}

# ---------------------------------------------------------------------------
# 日志
# ---------------------------------------------------------------------------

function Initialize-Log {
    try {
        if (Test-Path -LiteralPath $script:LogPath) {
            $len = (Get-Item -LiteralPath $script:LogPath).Length
            if ($len -gt 2MB) {
                $old = "$($script:LogPath).old"
                Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue
                Move-Item -LiteralPath $script:LogPath -Destination $old -Force
            }
        }
    } catch { }
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR', 'ACTION')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level.PadRight(6), $Message
    try {
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch { }
    Write-Host $line
}

# 同样的故障状态只记一次，恢复后重置
function Write-StateLog {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [string]$Level = 'WARN'
    )
    if ($Message -eq $script:LastStateMessage) { return }
    $script:LastStateMessage = $Message
    Write-Log -Message $Message -Level $Level
}

# ---------------------------------------------------------------------------
# 网卡 / 无线电
# ---------------------------------------------------------------------------

function Get-WifiAdapter {
    $all = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
    if (-not $all.Count) {
        $all = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    }
    $wifi = @($all | Where-Object {
            $_.PhysicalMediaType -eq 'Native 802.11' -or
            $_.InterfaceDescription -match 'Wi-?Fi|Wireless|WLAN|802\.11|无线'
        })
    if (-not $wifi.Count) { return $null }

    $up = $wifi | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1
    if ($up) { return $up }
    return ($wifi | Where-Object { $_.Status -ne 'Not Present' } | Select-Object -First 1)
}

function Enable-WifiAdapter {
    param($Adapter)
    if (-not $Adapter) { return }
    if ($Adapter.Status -ne 'Disabled') { return }

    Write-Log ("无线网卡 {0} 处于禁用状态，尝试启用..." -f $Adapter.Name) 'ACTION'
    try {
        Enable-NetAdapter -Name $Adapter.Name -Confirm:$false -ErrorAction Stop
    } catch {
        Write-StateLog ("启用无线网卡失败：{0}（需要管理员权限）" -f $_.Exception.Message) 'WARN'
    }
}

function Initialize-WinRtRadio {
    if ($script:RadioInitialized) { return $script:RadioAvailable }
    $script:RadioInitialized = $true
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
        $null = [Windows.Devices.Radios.Radio, Windows.Devices.Radios, ContentType = WindowsRuntime]
        $script:RadioAsTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
                $_.Name -eq 'AsTask' -and
                $_.GetParameters().Count -eq 1 -and
                $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
            } | Select-Object -First 1)
        $script:RadioAvailable = $null -ne $script:RadioAsTask
    } catch {
        $script:RadioAvailable = $false
    }
    return $script:RadioAvailable
}

function Await-WinRt {
    param(
        $Operation,
        [Type]$ResultType,
        [int]$TimeoutMs = 8000
    )
    $task = $script:RadioAsTask.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    if (-not $task.Wait($TimeoutMs)) { return $null }
    return $task.Result
}

function Get-WifiRadio {
    if (-not (Initialize-WinRtRadio)) { return $null }
    try {
        $radios = Await-WinRt ([Windows.Devices.Radios.Radio]::GetRadiosAsync()) ([System.Collections.Generic.IReadOnlyList[Windows.Devices.Radios.Radio]])
        if (-not $radios) { return $null }
        return ($radios | Where-Object { $_.Kind -eq [Windows.Devices.Radios.RadioKind]::WiFi } | Select-Object -First 1)
    } catch {
        return $null
    }
}

function Enable-WifiRadio {
    $radio = Get-WifiRadio
    if (-not $radio) { return $false }
    if ([string]$radio.State -eq 'On') { return $true }

    Write-Log ("Wi-Fi 无线电当前为 {0}，尝试打开..." -f $radio.State) 'ACTION'
    try {
        $status = Await-WinRt ($radio.SetStateAsync([Windows.Devices.Radios.RadioState]::On)) ([Windows.Devices.Radios.RadioAccessStatus])
        if ($status -and [string]$status -ne 'Allowed') {
            Write-StateLog ("系统拒绝打开无线电：{0}（请在 设置 > 隐私和安全性 > 无线电 里允许，或关闭飞行模式）" -f $status) 'WARN'
        }
    } catch {
        Write-StateLog ("打开无线电失败：{0}" -f $_.Exception.Message) 'WARN'
    }

    Start-Sleep -Seconds 2
    $radio = Get-WifiRadio
    if ($radio -and [string]$radio.State -eq 'On') {
        Write-Log 'Wi-Fi 无线电已打开' 'OK'
        return $true
    }
    return $false
}

# ---------------------------------------------------------------------------
# 连接状态 / 联网探测
# ---------------------------------------------------------------------------

# 直接读 netsh 的原始字节再解码：不管控制台代码页是 936 还是 65001，中文 SSID 都不会乱码
function ConvertFrom-ConsoleBytes {
    param([byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -eq 0) { return '' }

    try {
        $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
        return $strictUtf8.GetString($Bytes)
    } catch { }

    try {
        $oem = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
        return $oem.GetString($Bytes)
    } catch { }

    return [System.Text.Encoding]::Default.GetString($Bytes)
}

function Invoke-Netsh {
    param([string[]]$Arguments)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'netsh.exe'
    $psi.Arguments = ($Arguments | ForEach-Object {
            if ($_ -match '\s') { '"' + $_ + '"' } else { $_ }
        }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $process = [System.Diagnostics.Process]::Start($psi)
    $errTask = $process.StandardError.ReadToEndAsync()
    $stream = New-Object System.IO.MemoryStream
    $process.StandardOutput.BaseStream.CopyTo($stream)
    $process.WaitForExit()
    $null = $errTask.Result

    return (ConvertFrom-ConsoleBytes -Bytes $stream.ToArray())
}

function Get-ConnectedSsid {
    $raw = (Invoke-Netsh -Arguments @('wlan', 'show', 'interfaces')) -split "\r?\n"
    foreach ($line in $raw) {
        $m = [regex]::Match($line, '^\s*SSID\s*:\s*(.+?)\s*$')
        if ($m.Success) {
            $ssid = $m.Groups[1].Value
            if ($ssid) { return $ssid }
        }
    }
    return $null
}

function Test-Internet {
    foreach ($t in $script:ConnectivityTargets) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $client.BeginConnect($t.Host, $t.Port, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(2500)) {
                if ($client.Connected) {
                    $client.EndConnect($iar)
                    return $true
                }
            }
        } catch {
        } finally {
            try { $client.Close() } catch { }
        }
    }
    return $false
}

# ---------------------------------------------------------------------------
# 扫描 / 连接
# ---------------------------------------------------------------------------

function Get-VisibleNetworks {
    $raw = (Invoke-Netsh -Arguments @('wlan', 'show', 'networks', 'mode=bssid')) -split "\r?\n"
    $blocks = @()
    $current = $null

    foreach ($line in $raw) {
        $m = [regex]::Match($line, '^\s*SSID\s+\d+\s*:\s*(.*?)\s*$')
        if ($m.Success) {
            if ($null -ne $current) { $blocks += $current }
            $current = [pscustomobject]@{ Ssid = $m.Groups[1].Value; Signal = 0 }
            continue
        }
        if ($null -ne $current) {
            $sig = [regex]::Match($line, '(?:信号|[Ss]ignal)\s*:\s*(\d{1,3})\s*%')
            if (-not $sig.Success -and $line -notmatch '利用|负载|utilization|load') {
                $sig = [regex]::Match($line, '(\d{1,3})\s*%')
            }
            if ($sig.Success) {
                $v = [int]$sig.Groups[1].Value
                if ($v -gt $current.Signal) { $current.Signal = $v }
            }
        }
    }
    if ($null -ne $current) { $blocks += $current }

    $blocks |
        Where-Object { $_.Ssid } |
        Group-Object -Property Ssid |
        ForEach-Object {
            [pscustomobject]@{
                Ssid   = $_.Name
                Signal = ($_.Group | Measure-Object -Property Signal -Maximum).Maximum
            }
        } |
        Sort-Object -Property Signal -Descending
}

function Get-PreferredCandidates {
    param($Visible, [string]$Exclude, [switch]$IncludeUnseen)

    $visibleMap = @{}
    foreach ($v in $Visible) { $visibleMap[$v.Ssid] = $v.Signal }

    $visibleOut = @()
    $unseenOut = @()
    for ($i = 0; $i -lt $script:NetworkList.Count; $i++) {
        $name = $script:NetworkList[$i]
        if ($Exclude -and ($name -eq $Exclude)) { continue }
        if ($visibleMap.ContainsKey($name)) {
            $visibleOut += [pscustomobject]@{
                Ssid     = $name
                Signal   = $visibleMap[$name]
                Priority = $i
            }
        } elseif ($IncludeUnseen) {
            $unseenOut += [pscustomobject]@{
                Ssid     = $name
                Signal   = 0
                Priority = $i
            }
        }
    }

    # 扫到的排前面；扫不到的不丢弃，netsh 照样可以尝试连接
    return @($visibleOut + $unseenOut)
}

function Select-Candidate {
    param($Candidates)

    if (-not $Ask -or $Candidates.Count -eq 0) { return $Candidates[0] }

    $interactive = $true
    try {
        if ([Console]::IsInputRedirected) { $interactive = $false }
    } catch {
        $interactive = $false
    }
    if (-not $interactive) { return $Candidates[0] }

    Write-Host ''
    Write-Host '可切换的 Wi-Fi（10 秒内按数字选择，否则自动用优先级第一个）：' -ForegroundColor Cyan
    for ($i = 0; $i -lt $Candidates.Count; $i++) {
        Write-Host ("  [{0}] {1}  ({2}%)" -f ($i + 1), $Candidates[$i].Ssid, $Candidates[$i].Signal)
    }

    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
        try {
            if ([Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                if ($key.KeyChar -match '^[1-9]$') {
                    $idx = [int][string]$key.KeyChar - 1
                    if ($idx -lt $Candidates.Count) { return $Candidates[$idx] }
                }
            }
        } catch {
            return $Candidates[0]
        }
        Start-Sleep -Milliseconds 100
    }
    return $Candidates[0]
}

function Connect-Wifi {
    param([string]$Ssid)
    Write-Log ("连接 Wi-Fi：{0}" -f $Ssid) 'ACTION'
    $null = & netsh wlan connect "name=$Ssid" "ssid=$Ssid" 2>&1
}

function Wait-WifiOnline {
    param(
        [string]$Ssid,
        [int]$AssocTimeoutSec = 12,
        [int]$OnlineTimeoutSec = 8
    )

    $associated = $false
    $deadline = (Get-Date).AddSeconds($AssocTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ((Get-ConnectedSsid) -eq $Ssid) {
            $associated = $true
            break
        }
        Start-Sleep -Seconds 2
    }
    if (-not $associated) { return 'failed' }

    $deadline = (Get-Date).AddSeconds($OnlineTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-Internet) { return 'online' }
        Start-Sleep -Seconds 2
    }
    return 'associated'
}

function Reset-Connection {
    param([string]$Ssid)
    $null = & netsh wlan disconnect 2>&1
    Start-Sleep -Seconds 2
    Connect-Wifi $Ssid
    return (Wait-WifiOnline -Ssid $Ssid)
}

# ---------------------------------------------------------------------------
# 核心检查
# ---------------------------------------------------------------------------

function Invoke-Check {
    if ($script:NetworkList.Count -eq 0) {
        Write-StateLog '还没有配置目标 Wi-Fi，请在控制面板里填写后重新启动监控' 'WARN'
        return 'no-config'
    }

    $adapter = Get-WifiAdapter
    if (-not $adapter) {
        Write-StateLog '找不到无线网卡' 'ERROR'
        return 'no-adapter'
    }

    # 1) 网卡被禁用 -> 启用
    if ($adapter.Status -eq 'Disabled') {
        Enable-WifiAdapter -Adapter $adapter
        Start-Sleep -Seconds 4
        $adapter = Get-WifiAdapter
        if (-not $adapter -or $adapter.Status -eq 'Disabled') {
            $null = Enable-WifiRadio
            Start-Sleep -Seconds 3
            $adapter = Get-WifiAdapter
        }
        if (-not $adapter -or $adapter.Status -eq 'Disabled') {
            Write-StateLog '无线网卡仍处于禁用状态（需要管理员权限或手动启用）' 'ERROR'
            return 'wifi-off'
        }
    }

    # 2) 无线电关闭（软开关 / 飞行模式）-> 打开
    $radioOff = $false
    $radio = Get-WifiRadio
    if ($radio -and [string]$radio.State -ne 'On') {
        $null = Enable-WifiRadio
        Start-Sleep -Seconds 2
        $radio = Get-WifiRadio
    }
    if ($radio -and [string]$radio.State -ne 'On') { $radioOff = $true }

    # 3) 有网就什么都不做
    if (Test-Internet) {
        if ($ShowState) {
            $ssid = Get-ConnectedSsid
            Write-Log ("网络正常（{0}）" -f ($(if ($ssid) { $ssid } else { '有线/其它链路' }))) 'INFO'
        }
        return 'ok'
    }

    if ($radioOff) {
        Write-StateLog 'Wi-Fi 无线电仍然关闭，无法联网' 'ERROR'
        return 'wifi-off'
    }

    $current = Get-ConnectedSsid
    Write-StateLog ("无法上网，当前连接：{0}" -f ($(if ($current) { $current } else { '未连接' }))) 'WARN'

    # 4) 当前就在目标网络上，先重连一次（DHCP / 认证掉线）
    if ($current -and ($script:NetworkList -contains $current)) {
        Write-Log ("重连当前目标网络 {0}" -f $current) 'ACTION'
        $result = Reset-Connection -Ssid $current
        if ($result -eq 'online') {
            Write-Log ("已恢复上网：{0}" -f $current) 'OK'
            return 'ok'
        }
        Write-StateLog ("重连 {0} 后仍无法上网" -f $current) 'WARN'
    }

    # 5) 按优先级尝试其它目标网络
    $visible = @(Get-VisibleNetworks)
    $candidates = @(Get-PreferredCandidates -Visible $visible -Exclude $current -IncludeUnseen)

    # 刚断开 / 刚打开无线电时扫描缓存可能是空的，等几秒重扫一次
    if (@($candidates | Where-Object { $_.Signal -gt 0 }).Count -eq 0) {
        Start-Sleep -Seconds 5
        $visible = @(Get-VisibleNetworks)
        $candidates = @(Get-PreferredCandidates -Visible $visible -Exclude $current -IncludeUnseen)
    }

    if ($candidates.Count -eq 0) {
        Write-StateLog ("目标列表里没有可尝试的 Wi-Fi（{0}）" -f ($script:NetworkList -join ' / ')) 'WARN'
        return 'no-network'
    }
    if ($ShowState) {
        Write-Log ("候选：" + (($candidates | ForEach-Object {
                    if ($_.Signal -gt 0) { "$($_.Ssid)($($_.Signal)%)" } else { "$($_.Ssid)(未扫到，直接尝试)" }
                }) -join '、')) 'INFO'
    }

    $pick = Select-Candidate -Candidates $candidates
    $attempts = @($pick) + @($candidates | Where-Object { $_.Ssid -ne $pick.Ssid })
    $associatedAny = $null

    foreach ($c in $attempts) {
        Connect-Wifi -Ssid $c.Ssid
        $result = Wait-WifiOnline -Ssid $c.Ssid

        if ($result -eq 'online') {
            Write-Log ("已切换到 {0}，网络恢复" -f $c.Ssid) 'OK'
            return 'ok'
        }
        if ($result -eq 'associated') {
            Write-Log ("已连上 {0}，但仍然无法上网" -f $c.Ssid) 'WARN'
            $associatedAny = $c.Ssid
            continue
        }
        Write-Log ("连接 {0} 失败" -f $c.Ssid) 'WARN'
    }

    if ($associatedAny) { return 'no-internet' }
    return 'switch-failed'
}

# ---------------------------------------------------------------------------
# 诊断
# ---------------------------------------------------------------------------

function Show-Diagnostics {
    $adapter = Get-WifiAdapter
    $radio = Get-WifiRadio
    $ssid = Get-ConnectedSsid
    $internet = Test-Internet
    $visible = @(Get-VisibleNetworks)

    Write-Host ''
    Write-Host '==== Wi-Fi 诊断 ====' -ForegroundColor Cyan
    Write-Host ("无线网卡 : {0}" -f ($(if ($adapter) { "$($adapter.Name) / $($adapter.InterfaceDescription) / 状态 $($adapter.Status)" } else { '未找到' })))
    Write-Host ("无线电   : {0}" -f ($(if ($radio) { [string]$radio.State } else { '无法读取（WinRT 不可用）' })))
    Write-Host ("已连接   : {0}" -f ($(if ($ssid) { $ssid } else { '无' })))
    Write-Host ("互联网   : {0}" -f ($(if ($internet) { '正常' } else { '不可用' })))
    $targetDisplay = if ($script:NetworkList.Count -gt 0) { $script:NetworkList -join '、' } else { '（未配置）' }
    Write-Host ("目标列表 : {0}" -f $targetDisplay)
    Write-Host '可见 Wi-Fi：'
    if (-not $visible.Count) {
        Write-Host '  （扫描不到任何网络）'
    }
    foreach ($n in $visible) {
        $mark = if ($script:NetworkList -contains $n.Ssid) { '  <== 目标' } else { '' }
        Write-Host ("  {0,-28} {1,3}%{2}" -f $n.Ssid, $n.Signal, $mark)
    }
    Write-Host ''
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------

if ($Diagnose) {
    Show-Diagnostics
    return
}

# 只允许两种来源进入自动切换：
#   1. WiFi-Auto.bat / 控制面板启动（设置 WIFI_AUTO_LAUNCHER=1）
#   2. 面板开启的开机自启计划任务（-Autostart）
# 直接跑脚本、别的程序拉起，都不会动你的 Wi-Fi。
if (($env:WIFI_AUTO_LAUNCHER -ne '1') -and (-not $Autostart)) {
    Write-Host '未通过 WiFi-Auto.bat 或控制面板启动，不执行自动切换。' -ForegroundColor Yellow
    Write-Host '请双击 WiFi-Auto.bat 打开面板（-Diagnose 只读诊断不受此限制）。'
    return
}

Initialize-Log

$mutex = New-Object System.Threading.Mutex($false, 'Local\WifiAutoFixer')
try {
    $hasLock = $mutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    $hasLock = $true
}
if (-not $hasLock) {
    Write-Host '已经有 wifi-auto.ps1 在运行了，本实例退出。'
    return
}

try {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Write-Log '当前非管理员：若需要“启用被禁用的无线网卡 / 打开无线电”，可能失败。建议以管理员身份运行。' 'WARN'
    }

    $targetText = if ($script:NetworkList.Count -gt 0) { $script:NetworkList -join '、' } else { '未配置' }
    Write-Log ("启动 Wi-Fi 看门狗；目标：{0}；检查间隔 {1}s" -f $targetText, $script:Interval) 'INFO'

    do {
        Update-RuntimeConfig
        $state = Invoke-Check
        if ($state -eq 'ok') { $script:LastStateMessage = '' }

        if ($Once) { break }

        $sleep = $script:Interval
        if ($state -in @('wifi-off', 'no-adapter', 'no-config', 'no-internet', 'switch-failed')) {
            $sleep = [Math]::Max($script:Interval, 60)
        }
        Start-Sleep -Seconds $sleep
    } while ($true)
}
finally {
    try { $mutex.ReleaseMutex() } catch { }
    try { $mutex.Dispose() } catch { }
    Write-Log 'Wi-Fi 看门狗已停止' 'INFO'
}
