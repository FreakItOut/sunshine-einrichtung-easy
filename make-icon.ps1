<#
    Erzeugt ein Anwendungsicon (assets\app.ico) für den Setup-Assistenten.
    256x256, dunkler Hintergrund, Sonne als Markenzeichen.
#>
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$out = Join-Path (Join-Path $PSScriptRoot 'SunshineSetup\assets') 'app.ico'
$size = 256
$bmp = New-Object System.Drawing.Bitmap($size, $size)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$g.Clear([System.Drawing.Color]::Transparent)

# Hintergrund: abgerundetes Quadrat mit Verlauf
$rect = New-Object System.Drawing.Rectangle 8, 8, 240, 240
$brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, [System.Drawing.Color]::FromArgb(255, 30, 36, 48), [System.Drawing.Color]::FromArgb(255, 17, 21, 28), 45.0)
$path = New-Object System.Drawing.Drawing2D.GraphicsPath
$r = 44
$path.AddArc(8, 8, $r, $r, 180, 90)
$path.AddArc(248 - $r, 8, $r, $r, 270, 90)
$path.AddArc(248 - $r, 248 - $r, $r, $r, 0, 90)
$path.AddArc(8, 248 - $r, $r, $r, 90, 90)
$path.CloseFigure()
$g.FillPath($brush, $path)

# Sonne mit Strahlen
$center = New-Object System.Drawing.PointF 128, 128
$sunBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.Rectangle 78, 78, 100, 100), [System.Drawing.Color]::FromArgb(255, 255, 214, 102), [System.Drawing.Color]::FromArgb(255, 255, 158, 44), 90.0)
$g.FillEllipse($sunBrush, 78, 78, 100, 100)

$pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 255, 190, 80)), 10
$pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
$pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
for ($i = 0; $i -lt 8; $i++) {
    $angle = $i * 45 * [Math]::PI / 180
    $x1 = 128 + [Math]::Cos($angle) * 64
    $y1 = 128 + [Math]::Sin($angle) * 64
    $x2 = 128 + [Math]::Cos($angle) * 86
    $y2 = 128 + [Math]::Sin($angle) * 86
    $g.DrawLine($pen, [single]$x1, [single]$y1, [single]$x2, [single]$y2)
}

$g.Dispose()
$bmp.Save("$env:TEMP\ss-icon.png", [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()

# PNG in ICO-Container verpacken (256x256, PNG-komprimiert)
$png = [System.IO.File]::ReadAllBytes("$env:TEMP\ss-icon.png")
$ms = New-Object System.IO.MemoryStream
$bw = New-Object System.IO.BinaryWriter($ms)
$bw.Write([UInt16]0)      # reserved
$bw.Write([UInt16]1)      # type = icon
$bw.Write([UInt16]1)      # count
$bw.Write([byte]0)        # width 256
$bw.Write([byte]0)        # height 256
$bw.Write([byte]0)        # color count
$bw.Write([byte]0)        # reserved
$bw.Write([UInt16]1)      # planes
$bw.Write([UInt16]32)     # bit count
$bw.Write([UInt32]$png.Length)
$bw.Write([UInt32]22)     # offset
$bw.Write($png)
$bw.Flush()
[System.IO.File]::WriteAllBytes($out, $ms.ToArray())
$bw.Close()

Write-Output ("Icon erstellt: " + $out + " (" + [math]::Round((Get-Item $out).Length / 1KB, 1) + " KB)")
