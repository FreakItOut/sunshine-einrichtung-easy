<#
    Baut aus dem Setup-Assistenten eine einzelne, klickbare EXE.

    - WinForms-Anwendung ohne Konsolenfenster
    - Administrator-Manifest (UAC beim Start)
    - Icon + Versionsinformationen
    - lib\, i18n\ und assets\ werden eingebettet und beim Start neben die EXE
      entpackt (funktioniert nur in beschreibbaren Ordnern - nicht in Program Files)

    Aufruf:
      powershell -ExecutionPolicy Bypass -File build-exe.ps1
#>
param(
    [string]$Version = '1.3.0.0'
)

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot 'SunshineSetup'
$dist = Join-Path $PSScriptRoot 'dist'
$exe = Join-Path $dist 'SunshineSetup.exe'
$icon = Join-Path $root 'assets\app.ico'

# Version auf vier Stellen normalisieren (1.3.4 -> 1.3.4.0)
if ($Version -notmatch '^\d+\.\d+\.\d+\.\d+$') {
    $parts = @($Version.Split('.'))
    while ($parts.Count -lt 4) { $parts += '0' }
    $Version = (($parts[0..3]) -join '.')
}

Write-Host '== 1/4  Vorbereitung =='
if (-not (Test-Path (Join-Path $root 'SunshineSetup.ps1'))) { throw 'SunshineSetup.ps1 fehlt' }
if (-not (Test-Path $icon)) { throw 'assets\app.ico fehlt (make-icon.ps1 ausfuehren)' }
Remove-Item $dist -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $dist | Out-Null
Write-Host ("   Quelle: " + $root)

Write-Host '== 2/4  Dateien fuer das Einbetten sammeln =='
$embed = @{}
foreach ($dir in 'lib', 'ui', 'i18n', 'assets') {
    $base = Join-Path $root $dir
    if (-not (Test-Path $base)) { continue }
    foreach ($f in (Get-ChildItem $base -Recurse -File)) {
        $rel = $f.FullName.Substring($root.Length + 1)
        if ($rel -ieq 'assets\app.ico') { continue }   # Icon steckt in der EXE
        $embed['.\' + $rel] = $f.FullName
    }
}
Write-Host ("   " + $embed.Count + " Dateien")
$embed.Keys | Sort-Object | ForEach-Object { Write-Host ('   ' + $_) }

Write-Host '== 3/4  EXE bauen =='
Import-Module ps2exe -ErrorAction Stop
Invoke-PS2EXE -inputFile (Join-Path $root 'SunshineSetup.ps1') `
    -outputFile $exe `
    -noConsole `
    -STA `
    -winFormsDPIAware `
    -requireAdmin `
    -x64 `
    -iconFile $icon `
    -title 'Sunshine Setup-Assistent' `
    -description 'Richtet Sunshine, Audio-Trennung, Gamepad und Fernzugriff ein' `
    -company 'Sunshine Setup' `
    -product 'Sunshine Setup-Assistent' `
    -copyright ('(c) ' + (Get-Date -Format 'yyyy')) `
    -version $Version `
    -embedFiles $embed

if (-not (Test-Path $exe)) { throw 'EXE wurde nicht erzeugt' }

# Anleitung mit ins Paket legen
$readme = Join-Path $root 'README.md'
if (Test-Path $readme) { Copy-Item $readme (Join-Path $dist 'README.md') -Force }

Write-Host '== 4/4  Ergebnis =='
$info = (Get-Item $exe).VersionInfo
Write-Host ("   Datei:    " + $exe)
Write-Host ("   Groesse:  " + [math]::Round((Get-Item $exe).Length / 1KB, 1) + " KB")
Write-Host ("   Version:  " + $info.FileVersion)
Write-Host ("   Produkt:  " + $info.ProductName)
