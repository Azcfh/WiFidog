#Requires -Version 5.1
<#
.SYNOPSIS
    Wi-Fi 自动切换控制面板。

.DESCRIPTION
    可视化修改检查间隔、目标 Wi-Fi、开机自启，并启停后台监控。
    设置写入 wifi-auto.config.json，wifi-auto.ps1 启动和运行中都会读取。

.PARAMETER SelfTest
    不显示界面，验证配置读写和界面构建后退出（调试用）。
#>
param([switch]$SelfTest)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:BaseDir = $PSScriptRoot
$script:ScriptPath = Join-Path $script:BaseDir 'wifi-auto.ps1'
$script:ConfigPath = Join-Path $script:BaseDir 'wifi-auto.config.json'
$script:LogPath = Join-Path $script:BaseDir 'wifi-auto.log'
$script:TaskName = 'WiFiAutoFixer'
$script:UserId = "$env:USERDOMAIN\$env:USERNAME"
$script:PowerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:SuppressAutoStartEvent = $false

# ---------------------------------------------------------------------------
# 配置 / 系统状态
# ---------------------------------------------------------------------------

function Read-Config {
    $result = [pscustomobject]@{
        intervalSeconds = 20
        networks        = @()
        powerOffEnabled = $false
        powerOffTime    = '23:00'
        powerOffMode    = 'hibernate'
        powerOnEnabled  = $false
        powerOnTime     = '08:00'
    }

    if (-not (Test-Path -LiteralPath $script:ConfigPath)) { return $result }

    try {
        $json = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
        $parsedInterval = 0
        if ($json.intervalSeconds -and [int]::TryParse([string]$json.intervalSeconds, [ref]$parsedInterval) -and $parsedInterval -ge 5) {
            $result.intervalSeconds = $parsedInterval
        }
        if ($json.networks) {
            $nets = @($json.networks | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
            if ($nets.Count) { $result.networks = $nets }
        }

        if ($json.powerOffEnabled) { $result.powerOffEnabled = [bool]$json.powerOffEnabled }
        if ($json.powerOnEnabled) { $result.powerOnEnabled = [bool]$json.powerOnEnabled }
        if ([string]$json.powerOffMode -eq 'shutdown') { $result.powerOffMode = 'shutdown' }

        $span = [TimeSpan]::Zero
        if ($json.powerOffTime -and [TimeSpan]::TryParse([string]$json.powerOffTime, [ref]$span)) {
            $result.powerOffTime = $span.ToString('hh\:mm')
        }
        $span = [TimeSpan]::Zero
        if ($json.powerOnTime -and [TimeSpan]::TryParse([string]$json.powerOnTime, [ref]$span)) {
            $result.powerOnTime = $span.ToString('hh\:mm')
        }
    } catch { }

    return $result
}

function Write-Config {
    param(
        [Parameter(Mandatory = $true)][int]$Interval,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Networks,
        [hashtable]$Schedule
    )

    # 没传定时设置就沿用文件里已有的，避免保存 Wi-Fi 设置时把定时任务清掉
    if (-not $Schedule) {
        $current = Read-Config
        $Schedule = @{
            powerOffEnabled = $current.powerOffEnabled
            powerOffTime    = $current.powerOffTime
            powerOffMode    = $current.powerOffMode
            powerOnEnabled  = $current.powerOnEnabled
            powerOnTime     = $current.powerOnTime
        }
    }

    $obj = [ordered]@{
        intervalSeconds = $Interval
        networks        = @($Networks)
        powerOffEnabled = [bool]$Schedule.powerOffEnabled
        powerOffTime    = [string]$Schedule.powerOffTime
        powerOffMode    = [string]$Schedule.powerOffMode
        powerOnEnabled  = [bool]$Schedule.powerOnEnabled
        powerOnTime     = [string]$Schedule.powerOnTime
    }
    $json = ConvertTo-Json -InputObject $obj -Depth 4
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($script:ConfigPath, $json, $utf8NoBom)
}

# ---------------------------------------------------------------------------
# 定时开关机
# ---------------------------------------------------------------------------

function Get-NextScheduleTime {
    param([string]$Time)
    $at = [datetime]::Today.Add([TimeSpan]::Parse($Time))
    # 时间已经过了就排到明天，避免注册后立刻触发一次关机
    if ($at -le (Get-Date)) { $at = $at.AddDays(1) }
    return $at
}

function Set-PowerSchedule {
    param([hashtable]$Schedule)

    $shutdownTask = 'WiFiAutoShutdown'
    $wakeTask = 'WiFiAutoWake'
    $shutdownExe = Join-Path $env:SystemRoot 'System32\shutdown.exe'
    $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'

    if ($Schedule.powerOffEnabled) {
        if ($Schedule.powerOffMode -eq 'hibernate') {
            $arguments = '/h'
        } else {
            $arguments = '/s /t 60 /f'
        }
        $action = New-ScheduledTaskAction -Execute $shutdownExe -Argument $arguments
        $trigger = New-ScheduledTaskTrigger -Daily -At (Get-NextScheduleTime $Schedule.powerOffTime)
        $settings = New-ScheduledTaskSettingsSet -Hidden -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
        $principal = New-ScheduledTaskPrincipal -UserId $script:UserId -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $shutdownTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
    } else {
        Unregister-ScheduledTask -TaskName $shutdownTask -Confirm:$false -ErrorAction SilentlyContinue
    }

    if ($Schedule.powerOnEnabled) {
        # 这个任务本身什么都不做，只借 WakeToRun 把机器叫醒
        $action = New-ScheduledTaskAction -Execute $cmdExe -Argument '/c exit'
        $trigger = New-ScheduledTaskTrigger -Daily -At (Get-NextScheduleTime $Schedule.powerOnTime)
        $settings = New-ScheduledTaskSettingsSet -Hidden -WakeToRun -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
        $principal = New-ScheduledTaskPrincipal -UserId $script:UserId -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $wakeTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null

        # 打开休眠、允许唤醒定时器（管理员权限下才生效）
        & cmd.exe /c 'powercfg /hibernate on' 2>$null | Out-Null
        & cmd.exe /c 'powercfg /setacvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE 1' 2>$null | Out-Null
        & cmd.exe /c 'powercfg /setdcvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE 1' 2>$null | Out-Null
        & cmd.exe /c 'powercfg /setactive SCHEME_CURRENT' 2>$null | Out-Null
    } else {
        Unregister-ScheduledTask -TaskName $wakeTask -Confirm:$false -ErrorAction SilentlyContinue
    }
}

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-MonitorProcesses {
    try {
        return @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -and ($_.CommandLine -match 'wifi-auto\.ps1') -and ($_.CommandLine -notmatch '-Diagnose') })
    } catch {
        return @()
    }
}

function Start-Monitor {
    # 只有设置了这个环境变量，wifi-auto.ps1 才会进入自动切换模式
    $env:WIFI_AUTO_LAUNCHER = '1'
    $process = Start-Process -FilePath $script:PowerShellExe -ArgumentList @(
        '-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $script:ScriptPath + '"')
    ) -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 1500
    return $process
}

function Stop-Monitor {
    foreach ($p in @(Get-MonitorProcesses)) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch { }
    }
    Start-Sleep -Milliseconds 900
    return ((@(Get-MonitorProcesses)).Count -eq 0)
}

# ---------------------------------------------------------------------------
# 开机自启（计划任务 WiFiAutoFixer）
# ---------------------------------------------------------------------------

function Test-AutoStartEnabled {
    try {
        return ($null -ne (Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue))
    } catch {
        return $false
    }
}

function Get-AutoStartTaskPath {
    try {
        $task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction Stop
        $args = [string]$task.Actions[0].Arguments
        $m = [regex]::Match($args, '-File\s+"?([^"]+\.ps1)"?')
        if ($m.Success) { return $m.Groups[1].Value }
    } catch { }
    return $null
}

# 计划任务里存的是创建时的绝对路径；文件夹移动过就把任务重建到当前位置
function Repair-AutoStartPath {
    if (-not (Test-AutoStartEnabled)) { return $false }

    $recorded = Get-AutoStartTaskPath
    if (-not $recorded) { return $false }
    if ($recorded -eq $script:ScriptPath) { return $false }

    try {
        Set-AutoStartEnabled -Enabled $true
        return $true
    } catch {
        return $false
    }
}

function Set-AutoStartEnabled {
    param([bool]$Enabled)

    if (-not $Enabled) {
        if (Test-AutoStartEnabled) {
            Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction Stop
        }
        return
    }

    # 用 -File + -Autostart 启动：命令行里带脚本路径，面板才能识别/停止这个进程
    $argument = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Autostart' -f $script:ScriptPath

    $action = New-ScheduledTaskAction -Execute $script:PowerShellExe -Argument $argument
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $script:UserId
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero)
    $principal = New-ScheduledTaskPrincipal -UserId $script:UserId -LogonType Interactive -RunLevel Highest

    Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
}

# ---------------------------------------------------------------------------
# 状态检测（调用 wifi-auto.ps1 -Diagnose，按原始字节解码避免中文乱码）
# ---------------------------------------------------------------------------

function ConvertFrom-ConsoleBytes {
    param([byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -eq 0) { return '' }

    try {
        return (New-Object System.Text.UTF8Encoding($false, $true)).GetString($Bytes)
    } catch { }

    try {
        $oem = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
        return $oem.GetString($Bytes)
    } catch { }

    return [System.Text.Encoding]::Default.GetString($Bytes)
}

function Invoke-DiagnoseText {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:PowerShellExe
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Diagnose' -f $script:ScriptPath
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

# ---------------------------------------------------------------------------
# 界面辅助
# ---------------------------------------------------------------------------

function Update-MonitorState {
    $procs = @(Get-MonitorProcesses)
    if ($procs.Count -gt 0) {
        $monitorLabel.Text = "监控运行中（PID $($procs[0].ProcessId)）"
        $btnStart.Enabled = $false
        $btnStop.Enabled = $true
    } else {
        $monitorLabel.Text = '监控未运行'
        $btnStart.Enabled = $true
        $btnStop.Enabled = $false
    }

    if ($null -ne $miStart) { $miStart.Enabled = $btnStart.Enabled }
    if ($null -ne $miStop) { $miStop.Enabled = $btnStop.Enabled }
}

function Update-LogTail {
    if (-not (Test-Path -LiteralPath $script:LogPath)) {
        $txtLog.Text = '（还没有日志，启动监控后就会写进来）'
        return
    }

    try {
        $lines = @(Get-Content -LiteralPath $script:LogPath -Tail 100 -Encoding UTF8 -ErrorAction Stop)
    } catch {
        return
    }

    $text = $lines -join "`r`n"
    if ($txtLog.Text -ne $text) {
        $txtLog.Text = $text
        $txtLog.SelectionStart = $txtLog.Text.Length
        $txtLog.ScrollToCaret()
    }
}

function Update-StatusDisplay {
    $btnRefresh.Enabled = $false
    $oldCursor = $form.Cursor
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $txtStatus.Text = '正在检测，请稍等...'
    $txtStatus.Refresh()

    try {
        $text = Invoke-DiagnoseText
        if ($text -and $text.Trim()) {
            # WinForms TextBox 需要 CRLF，单独 \n 会被吞掉
            $text = $text -replace "`r?`n", "`r`n"
            $txtStatus.Text = $text.Trim()
        } else {
            $txtStatus.Text = '（没有输出，检查 wifi-auto.ps1 -Diagnose）'
        }
    } catch {
        $txtStatus.Text = "检测失败：$($_.Exception.Message)"
    } finally {
        $form.Cursor = $oldCursor
        $btnRefresh.Enabled = $true
    }
}

function Set-TimePickerValue {
    param($Picker, [string]$Value)
    $span = [TimeSpan]::Zero
    if ([TimeSpan]::TryParse($Value, [ref]$span)) {
        $Picker.Value = [datetime]::Today.Add($span)
    }
}

function Get-ScheduleFromUi {
    return @{
        powerOffEnabled = $chkPowerOff.Checked
        powerOffTime    = $dtPowerOff.Value.ToString('HH:mm')
        powerOffMode    = if ($cmbOffMode.SelectedIndex -eq 1) { 'shutdown' } else { 'hibernate' }
        powerOnEnabled  = $chkPowerOn.Checked
        powerOnTime     = $dtPowerOn.Value.ToString('HH:mm')
    }
}

# ---------------------------------------------------------------------------
# 界面
# ---------------------------------------------------------------------------

try {
    Add-Type -Namespace Native -Name DpiHelper -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();' -ErrorAction Stop
    [Native.DpiHelper]::SetProcessDPIAware() | Out-Null
} catch { }

[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Wi-Fi 自动切换'
$form.ClientSize = New-Object System.Drawing.Size(660, 920)
$form.MinimumSize = New-Object System.Drawing.Size(700, 980)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

# --- 当前状态 -------------------------------------------------------------

$grpStatus = New-Object System.Windows.Forms.GroupBox
$grpStatus.Text = '当前状态'
$grpStatus.Location = New-Object System.Drawing.Point(12, 10)
$grpStatus.Size = New-Object System.Drawing.Size(636, 206)
$grpStatus.Anchor = 'Top,Left,Right'

$txtStatus = New-Object System.Windows.Forms.TextBox
$txtStatus.Multiline = $true
$txtStatus.ReadOnly = $true
$txtStatus.WordWrap = $true
$txtStatus.ScrollBars = 'Vertical'
$txtStatus.Font = New-Object System.Drawing.Font('Consolas', 8.5)
$txtStatus.Location = New-Object System.Drawing.Point(12, 22)
$txtStatus.Size = New-Object System.Drawing.Size(612, 172)
$txtStatus.Anchor = 'Top,Left,Right'
$grpStatus.Controls.Add($txtStatus)

# --- 设置 -----------------------------------------------------------------

$grpConfig = New-Object System.Windows.Forms.GroupBox
$grpConfig.Text = '设置'
$grpConfig.Location = New-Object System.Drawing.Point(12, 222)
$grpConfig.Size = New-Object System.Drawing.Size(636, 224)
$grpConfig.Anchor = 'Top,Left,Right'

$lblInterval = New-Object System.Windows.Forms.Label
$lblInterval.Text = '检查间隔（秒）'
$lblInterval.AutoSize = $true
$lblInterval.Location = New-Object System.Drawing.Point(16, 30)

$numInterval = New-Object System.Windows.Forms.NumericUpDown
$numInterval.Location = New-Object System.Drawing.Point(150, 26)
$numInterval.Size = New-Object System.Drawing.Size(90, 24)
$numInterval.Minimum = 5
$numInterval.Maximum = 3600
$numInterval.Value = 20

$lblIntervalHint = New-Object System.Windows.Forms.Label
$lblIntervalHint.Text = '5 – 3600 秒，断网时最少 60 秒'
$lblIntervalHint.AutoSize = $true
$lblIntervalHint.ForeColor = [System.Drawing.Color]::Gray
$lblIntervalHint.Location = New-Object System.Drawing.Point(252, 30)

$chkAutoStart = New-Object System.Windows.Forms.CheckBox
$chkAutoStart.Text = '开机自动启动（登录后在后台运行）'
$chkAutoStart.AutoSize = $true
$chkAutoStart.Location = New-Object System.Drawing.Point(16, 62)

$chkStopOnClose = New-Object System.Windows.Forms.CheckBox
$chkStopOnClose.Text = '关闭面板时停止监控'
$chkStopOnClose.AutoSize = $true
$chkStopOnClose.Checked = $true
$chkStopOnClose.Location = New-Object System.Drawing.Point(356, 62)

$lblNetworks = New-Object System.Windows.Forms.Label
$lblNetworks.Text = '目标 Wi-Fi（每行一个，顺序就是优先级）'
$lblNetworks.AutoSize = $true
$lblNetworks.Location = New-Object System.Drawing.Point(16, 94)

$txtNetworks = New-Object System.Windows.Forms.TextBox
$txtNetworks.Multiline = $true
$txtNetworks.ScrollBars = 'Vertical'
$txtNetworks.AcceptsReturn = $true
$txtNetworks.Location = New-Object System.Drawing.Point(16, 114)
$txtNetworks.Size = New-Object System.Drawing.Size(604, 56)

$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = '保存设置'
$btnSave.Location = New-Object System.Drawing.Point(16, 182)
$btnSave.Size = New-Object System.Drawing.Size(96, 30)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '启动监控'
$btnStart.Location = New-Object System.Drawing.Point(120, 182)
$btnStart.Size = New-Object System.Drawing.Size(96, 30)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '停止监控'
$btnStop.Location = New-Object System.Drawing.Point(224, 182)
$btnStop.Size = New-Object System.Drawing.Size(96, 30)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = '刷新状态'
$btnRefresh.Location = New-Object System.Drawing.Point(328, 182)
$btnRefresh.Size = New-Object System.Drawing.Size(96, 30)

$btnOpenLog = New-Object System.Windows.Forms.Button
$btnOpenLog.Text = '打开日志'
$btnOpenLog.Location = New-Object System.Drawing.Point(432, 182)
$btnOpenLog.Size = New-Object System.Drawing.Size(96, 30)

$btnElevate = New-Object System.Windows.Forms.Button
$btnElevate.Text = '提权运行'
$btnElevate.Location = New-Object System.Drawing.Point(536, 182)
$btnElevate.Size = New-Object System.Drawing.Size(84, 30)

$grpConfig.Controls.AddRange(@(
        $lblInterval, $numInterval, $lblIntervalHint,
        $chkAutoStart, $chkStopOnClose,
        $lblNetworks, $txtNetworks,
        $btnSave, $btnStart, $btnStop, $btnRefresh, $btnOpenLog, $btnElevate
    ))

# --- 定时开关机 -------------------------------------------------------------

$grpSchedule = New-Object System.Windows.Forms.GroupBox
$grpSchedule.Text = '定时开关机'
$grpSchedule.Location = New-Object System.Drawing.Point(12, 452)
$grpSchedule.Size = New-Object System.Drawing.Size(636, 170)
$grpSchedule.Anchor = 'Top,Left,Right'

$chkPowerOff = New-Object System.Windows.Forms.CheckBox
$chkPowerOff.Text = '每天关机'
$chkPowerOff.AutoSize = $true
$chkPowerOff.Location = New-Object System.Drawing.Point(16, 30)

$dtPowerOff = New-Object System.Windows.Forms.DateTimePicker
$dtPowerOff.Format = 'Custom'
$dtPowerOff.CustomFormat = 'HH:mm'
$dtPowerOff.ShowUpDown = $true
$dtPowerOff.Width = 120
$dtPowerOff.Location = New-Object System.Drawing.Point(125, 26)
$dtPowerOff.Value = [datetime]::Today.AddHours(23)

$cmbOffMode = New-Object System.Windows.Forms.ComboBox
$cmbOffMode.DropDownStyle = 'DropDownList'
$cmbOffMode.Location = New-Object System.Drawing.Point(260, 26)
$cmbOffMode.Width = 220
[void]$cmbOffMode.Items.Add('休眠（推荐，可唤醒）')
[void]$cmbOffMode.Items.Add('彻底关机')
$cmbOffMode.SelectedIndex = 0

$btnApplySchedule = New-Object System.Windows.Forms.Button
$btnApplySchedule.Text = '应用定时任务'
$btnApplySchedule.Location = New-Object System.Drawing.Point(490, 24)
$btnApplySchedule.Size = New-Object System.Drawing.Size(134, 30)

$chkPowerOn = New-Object System.Windows.Forms.CheckBox
$chkPowerOn.Text = '每天唤醒（休眠/睡眠）'
$chkPowerOn.AutoSize = $true
$chkPowerOn.Location = New-Object System.Drawing.Point(16, 66)

$dtPowerOn = New-Object System.Windows.Forms.DateTimePicker
$dtPowerOn.Format = 'Custom'
$dtPowerOn.CustomFormat = 'HH:mm'
$dtPowerOn.ShowUpDown = $true
$dtPowerOn.Width = 120
$dtPowerOn.Location = New-Object System.Drawing.Point(248, 62)
$dtPowerOn.Value = [datetime]::Today.AddHours(8)

$lblScheduleHint = New-Object System.Windows.Forms.Label
$lblScheduleHint.Text = '彻底关机后无法唤醒，需要 BIOS 的定时开机功能；休眠/睡眠可以。'
$lblScheduleHint.AutoSize = $true
$lblScheduleHint.ForeColor = [System.Drawing.Color]::Gray
$lblScheduleHint.Location = New-Object System.Drawing.Point(16, 104)

$btnCancelShutdown = New-Object System.Windows.Forms.Button
$btnCancelShutdown.Text = '取消待执行关机'
$btnCancelShutdown.Location = New-Object System.Drawing.Point(16, 128)
$btnCancelShutdown.Size = New-Object System.Drawing.Size(150, 30)

$grpSchedule.Controls.AddRange(@(
        $chkPowerOff, $dtPowerOff, $cmbOffMode, $btnApplySchedule,
        $chkPowerOn, $dtPowerOn, $lblScheduleHint, $btnCancelShutdown
    ))

# --- 日志 -----------------------------------------------------------------

$grpLog = New-Object System.Windows.Forms.GroupBox
$grpLog.Text = '运行日志（最近 100 行）'
$grpLog.Location = New-Object System.Drawing.Point(12, 628)
$grpLog.Size = New-Object System.Drawing.Size(636, 262)
$grpLog.Anchor = 'Top,Bottom,Left,Right'

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.WordWrap = $false
$txtLog.ScrollBars = 'Both'
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtLog.Location = New-Object System.Drawing.Point(12, 22)
$txtLog.Size = New-Object System.Drawing.Size(612, 230)
$txtLog.Anchor = 'Top,Bottom,Left,Right'
$grpLog.Controls.Add($txtLog)

# --- 底部状态栏 -----------------------------------------------------------

$statusStrip = New-Object System.Windows.Forms.StatusStrip
$monitorLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
$monitorLabel.Text = '监控未运行'
$statusLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
$statusLabel.Text = '就绪'
$statusLabel.Spring = $true
$statusLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
[void]$statusStrip.Items.Add($monitorLabel)
[void]$statusStrip.Items.Add($statusLabel)

$form.Controls.Add($grpStatus)
$form.Controls.Add($grpConfig)
$form.Controls.Add($grpSchedule)
$form.Controls.Add($grpLog)
$form.Controls.Add($statusStrip)

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 5000

# ---------------------------------------------------------------------------
# 托盘图标
# ---------------------------------------------------------------------------

function Show-PanelWindow {
    $form.Show()
    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
        $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    }
    $form.Activate()
    $form.BringToFront()
}

function New-TrayIcon {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)

    $circle = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 0, 120, 212))
    $g.FillEllipse($circle, 0, 0, 31, 31)

    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 2.4)
    $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
    $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round

    $g.DrawArc($pen, 2, 8, 28, 28, 225, 90)
    $g.DrawArc($pen, 8, 14, 16, 16, 225, 90)
    $g.DrawArc($pen, 12, 18, 8, 8, 225, 90)

    $dot = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $g.FillEllipse($dot, 14, 20, 4, 4)
    $g.Dispose()

    # 位图要留着，否则 Icon 的句柄会失效
    $script:TrayIconBitmap = $bmp
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$script:AllowExit = $false
$script:TrayHintShown = $false

$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
try {
    $notifyIcon.Icon = New-TrayIcon
} catch {
    $notifyIcon.Icon = [System.Drawing.SystemIcons]::Application
}
$notifyIcon.Text = 'Wi-Fi 自动切换'

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $trayMenu.Items.Add('打开面板')
$miStart = $trayMenu.Items.Add('启动监控')
$miStop = $trayMenu.Items.Add('停止监控')
$null = $trayMenu.Items.Add('-')
$miExit = $trayMenu.Items.Add('退出')
$notifyIcon.ContextMenuStrip = $trayMenu

$notifyIcon.Add_DoubleClick({ Show-PanelWindow })
$miOpen.Add_Click({ Show-PanelWindow })
$miStart.Add_Click({
        if ($btnStart.Enabled) { $btnStart.PerformClick() }
    })
$miStop.Add_Click({
        if ($btnStop.Enabled) { $btnStop.PerformClick() }
    })
$miExit.Add_Click({
        $script:AllowExit = $true
        if (@(Get-MonitorProcesses).Count -gt 0) {
            Stop-Monitor | Out-Null
        }
        $form.Close()
    })

# ---------------------------------------------------------------------------
# 初始值（先赋值，后挂事件，避免加载时误触发）
# ---------------------------------------------------------------------------

$initialConfig = Read-Config
$numInterval.Value = [decimal]$initialConfig.intervalSeconds
$txtNetworks.Text = ($initialConfig.networks -join "`r`n")

$chkPowerOff.Checked = [bool]$initialConfig.powerOffEnabled
$chkPowerOn.Checked = [bool]$initialConfig.powerOnEnabled
Set-TimePickerValue -Picker $dtPowerOff -Value $initialConfig.powerOffTime
Set-TimePickerValue -Picker $dtPowerOn -Value $initialConfig.powerOnTime
if ($initialConfig.powerOffMode -eq 'shutdown') {
    $cmbOffMode.SelectedIndex = 1
} else {
    $cmbOffMode.SelectedIndex = 0
}

$script:IsAdmin = Test-IsAdmin
$btnElevate.Visible = -not $script:IsAdmin

# 文件夹被移动过的话，把开机自启任务重新指到当前位置
$script:RepairedAutoStart = $false
try {
    if ($script:IsAdmin) { $script:RepairedAutoStart = Repair-AutoStartPath }
} catch { }

try {
    $chkAutoStart.Checked = Test-AutoStartEnabled
} catch { }

$btnStop.Enabled = $false

# ---------------------------------------------------------------------------
# 事件
# ---------------------------------------------------------------------------

$btnSave.Add_Click({
        $networks = @($txtNetworks.Lines | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($networks.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show('目标 Wi-Fi 至少要填一个（每行一个）。', '提示', 'OK', 'Warning') | Out-Null
            return
        }

        try {
            Write-Config -Interval ([int]$numInterval.Value) -Networks $networks
            $msg = '设置已保存：间隔 {0} 秒，目标 {1}' -f [int]$numInterval.Value, ($networks -join ' / ')
            if (@(Get-MonitorProcesses).Count -gt 0) {
                $msg += '（监控会在下一轮读取新设置）'
            }
            $statusLabel.Text = $msg
        } catch {
            [System.Windows.Forms.MessageBox]::Show("保存失败：$($_.Exception.Message)", '错误', 'OK', 'Error') | Out-Null
        }
    })

$btnApplySchedule.Add_Click({
        # 定时开关机和 Wi-Fi 目标列表无关，没填网络也应该允许应用
        $networks = @($txtNetworks.Lines | ForEach-Object { $_.Trim() } | Where-Object { $_ })

        $schedule = Get-ScheduleFromUi
        try {
            Write-Config -Interval ([int]$numInterval.Value) -Networks $networks -Schedule $schedule
            Set-PowerSchedule -Schedule $schedule

            $parts = @()
            if ($schedule.powerOffEnabled) {
                $modeText = if ($schedule.powerOffMode -eq 'hibernate') { '休眠' } else { '关机' }
                $parts += ('每天 {0} {1}' -f $schedule.powerOffTime, $modeText)
            }
            if ($schedule.powerOnEnabled) {
                $parts += ('每天 {0} 唤醒' -f $schedule.powerOnTime)
            }

            if ($parts.Count -gt 0) {
                $statusLabel.Text = '定时任务已应用：' + ($parts -join '；')
                if ($schedule.powerOnEnabled -and $schedule.powerOffMode -eq 'shutdown') {
                    $statusLabel.Text += '（彻底关机后无法自动开机，需 BIOS 定时开机）'
                }
            } else {
                $statusLabel.Text = '定时任务已全部关闭'
            }
        } catch {
            [System.Windows.Forms.MessageBox]::Show("应用定时任务失败：$($_.Exception.Message)", '错误', 'OK', 'Error') | Out-Null
        }
    })

$btnCancelShutdown.Add_Click({
        $shutdownExe = Join-Path $env:SystemRoot 'System32\shutdown.exe'
        $null = & $shutdownExe /a 2>&1
        if ($LASTEXITCODE -eq 0) {
            $statusLabel.Text = '已取消待执行的关机'
        } else {
            $statusLabel.Text = '当前没有待执行的关机'
        }
    })

$btnStart.Add_Click({
        if (@(Get-MonitorProcesses).Count -gt 0) {
            $statusLabel.Text = '监控已经在运行'
            Update-MonitorState
            return
        }

        $networks = @($txtNetworks.Lines | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($networks.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show('目标 Wi-Fi 至少要填一个（每行一个）。', '提示', 'OK', 'Warning') | Out-Null
            return
        }

        try {
            Write-Config -Interval ([int]$numInterval.Value) -Networks $networks
            Start-Monitor | Out-Null
            Update-MonitorState
            Update-LogTail
            if (@(Get-MonitorProcesses).Count -gt 0) {
                $statusLabel.Text = '监控已启动（隐藏窗口运行）'
            } else {
                $statusLabel.Text = '启动失败，查看 wifi-auto.log'
            }
        } catch {
            [System.Windows.Forms.MessageBox]::Show("启动失败：$($_.Exception.Message)", '错误', 'OK', 'Error') | Out-Null
        }
    })

$btnStop.Add_Click({
        $stopped = Stop-Monitor
        Update-MonitorState
        Update-LogTail
        if ($stopped) {
            $statusLabel.Text = '监控已停止'
        } else {
            $statusLabel.Text = '停止失败：可能监控以更高权限运行，请点“提权运行”后重试'
        }
    })

$btnRefresh.Add_Click({
        Update-StatusDisplay
    })

$btnOpenLog.Add_Click({
        if (Test-Path -LiteralPath $script:LogPath) {
            Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $script:LogPath + '"') | Out-Null
        } else {
            [System.Windows.Forms.MessageBox]::Show('还没有日志文件，启动监控后才会生成。', '提示', 'OK', 'Information') | Out-Null
        }
    })

$chkAutoStart.Add_CheckedChanged({
        if ($script:SuppressAutoStartEvent) { return }

        $want = $chkAutoStart.Checked
        try {
            if ($want -and -not $script:IsAdmin) {
                throw '创建开机自启需要管理员权限，请先点“提权运行”。'
            }
            Set-AutoStartEnabled -Enabled $want
            if ((Test-AutoStartEnabled) -ne $want) {
                throw '计划任务操作没有生效，请检查系统权限。'
            }
            if ($want) {
                $statusLabel.Text = '已开启开机自启（下次登录生效）'
            } else {
                $statusLabel.Text = '已关闭开机自启'
            }
        } catch {
            $script:SuppressAutoStartEvent = $true
            $chkAutoStart.Checked = -not $want
            $script:SuppressAutoStartEvent = $false
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '操作失败', 'OK', 'Warning') | Out-Null
        }
    })

$btnElevate.Add_Click({
        try {
            $argList = @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File',
                ('"' + (Join-Path $script:BaseDir 'WiFi-Auto-GUI.ps1') + '"')
            )
            Start-Process -FilePath $script:PowerShellExe -Verb RunAs -ArgumentList $argList | Out-Null
            $form.Close()
        } catch {
            [System.Windows.Forms.MessageBox]::Show("提权失败：$($_.Exception.Message)", '错误', 'OK', 'Error') | Out-Null
        }
    })

$timer.Add_Tick({
        Update-MonitorState
        Update-LogTail
    })

$form.Add_Shown({
        Update-MonitorState
        Update-LogTail
        $timer.Start()
        if ($script:RepairedAutoStart) {
            $statusLabel.Text = '检测到文件夹已移动，开机自启已更新到当前位置'
        }
        Update-StatusDisplay
    })

$form.Add_FormClosing({
        param($sender, $e)

        if ($e.CloseReason -eq [System.Windows.Forms.CloseReason]::WindowsShutDown) { return }

        if ($script:AllowExit) {
            if ($chkStopOnClose.Checked -and (@(Get-MonitorProcesses).Count -gt 0)) {
                Stop-Monitor | Out-Null
            }
            return
        }

        if ($chkStopOnClose.Checked) {
            # 按设置：关面板就停监控并退出
            if (@(Get-MonitorProcesses).Count -gt 0) {
                Stop-Monitor | Out-Null
            }
            $script:AllowExit = $true
            return
        }

        # 不勾“关闭面板时停止监控”：缩到托盘继续跑
        $e.Cancel = $true
        $form.Hide()
        if (-not $script:TrayHintShown) {
            $script:TrayHintShown = $true
            $notifyIcon.BalloonTipTitle = 'Wi-Fi 自动切换'
            $notifyIcon.BalloonTipText = '面板已收到托盘，双击托盘图标可重新打开'
            $notifyIcon.ShowBalloonTip(3000)
        }
    })

$form.Add_FormClosed({
        $timer.Stop()
        $timer.Dispose()
        try {
            $notifyIcon.Visible = $false
            $notifyIcon.Dispose()
        } catch { }
    })

# ---------------------------------------------------------------------------
# 启动
# ---------------------------------------------------------------------------

if ($SelfTest) {
    $cfg = Read-Config
    Write-Config -Interval $cfg.intervalSeconds -Networks $cfg.networks
    $cfg = Read-Config
    Write-Host ('config OK: interval={0}, networks={1}' -f $cfg.intervalSeconds, ($cfg.networks -join ' / '))
    Write-Host 'UI construction OK'
    try {
        $notifyIcon.Visible = $false
        $notifyIcon.Dispose()
    } catch { }
    $form.Dispose()
    return
}

# ---------------------------------------------------------------------------
# 单实例：双击多次只留一个面板
# ---------------------------------------------------------------------------

$mutexName = 'Local\WiFiAutoGui'
$mutex = New-Object System.Threading.Mutex($false, $mutexName)

$hasLock = $false
try {
    $hasLock = $mutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    $hasLock = $true
}

if (-not $hasLock) {
    # 已经有面板在跑：把它的窗口找出来（隐藏到托盘也能找到）并叫到前台
    try {
        Add-Type -Namespace TrayWin -Name Api -MemberDefinition @'
[DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string lpClassName, string lpWindowName);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
'@ -ErrorAction Stop | Out-Null

        $hwnd = [TrayWin.Api]::FindWindow([NullString]::Value, 'Wi-Fi 自动切换')
        if ($hwnd -ne [IntPtr]::Zero) {
            [void][TrayWin.Api]::ShowWindow($hwnd, 9)   # SW_RESTORE
            [void][TrayWin.Api]::SetForegroundWindow($hwnd)
        }
    } catch { }

    try {
        $notifyIcon.Visible = $false
        $notifyIcon.Dispose()
    } catch { }
    try { $mutex.Dispose() } catch { }
    $form.Dispose()
    return
}

try {
    # 只有确认拿到单实例锁之后才显示托盘图标，避免第二次启动闪一下
    $notifyIcon.Visible = $true
    # 用 Application.Run 而不是 ShowDialog：隐藏到托盘后消息循环还要继续跑
    [System.Windows.Forms.Application]::Run($form)
}
finally {
    try { $mutex.ReleaseMutex() } catch { }
    try { $mutex.Dispose() } catch { }
}
