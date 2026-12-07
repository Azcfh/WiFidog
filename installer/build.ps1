#Requires -Version 5.1
# 编译安装器：installer/WiFiDogSetup.cs -> dist/WiFiDogSetup.exe
$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) {
    $csc = 'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'
}
if (-not (Test-Path -LiteralPath $csc)) {
    throw '找不到 csc.exe，需要 .NET Framework 4.x（Windows 自带）'
}

$src = Join-Path $PSScriptRoot 'WiFiDogSetup.cs'
$icon = Join-Path $PSScriptRoot 'wifidog.ico'

# 生成一个简单的 Wi-Fi 图标（蓝底白弧线），只在缺失时生成
if (-not (Test-Path -LiteralPath $icon)) {
    Add-Type -AssemblyName System.Drawing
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

    $ico = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    $stream = [System.IO.File]::Create($icon)
    $ico.Save($stream)
    $stream.Close()
    $bmp.Dispose()
}

# csc 对带空格的参数支持不好，先在无空格的临时目录编译，再挪回 dist
$buildDir = Join-Path $env:TEMP 'wifidog_build'
if (Test-Path -LiteralPath $buildDir) { Remove-Item -LiteralPath $buildDir -Recurse -Force }
New-Item -ItemType Directory -Path $buildDir | Out-Null

$buildSrc = Join-Path $buildDir 'WiFiDogSetup.cs'
Copy-Item -LiteralPath $src -Destination $buildSrc -Force
$buildIcon = $null
if (Test-Path -LiteralPath $icon) {
    $buildIcon = Join-Path $buildDir 'wifidog.ico'
    Copy-Item -LiteralPath $icon -Destination $buildIcon -Force
}
$tempOut = Join-Path $buildDir 'WiFiDogSetup.exe'

try {
    $cscArgs = @(
        '/nologo'
        '/target:winexe'
        '/platform:anycpu'
        '/optimize+'
        '/r:System.Windows.Forms.dll'
        '/r:System.Drawing.dll'
        '/r:System.IO.Compression.dll'
        '/r:System.IO.Compression.FileSystem.dll'
    )
    $cscArgs += ('/out:' + $tempOut)
    if ($buildIcon) { $cscArgs += ('/win32icon:' + $buildIcon) }
    $cscArgs += $buildSrc

    & $csc @cscArgs
    if ($LASTEXITCODE -ne 0) {
        throw "编译失败，csc exit=$LASTEXITCODE"
    }

    $outDir = Join-Path $root 'dist'
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $out = Join-Path $outDir 'WiFiDogSetup.exe'
    Move-Item -LiteralPath $tempOut -Destination $out -Force

    $info = Get-Item -LiteralPath $out
    Write-Host ("已生成: {0} ({1} bytes)" -f $info.FullName, $info.Length)
}
finally {
    try { Remove-Item -LiteralPath $buildDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}
