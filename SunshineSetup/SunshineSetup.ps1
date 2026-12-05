#Requires -Version 5.1
<#
    Sunshine Setup-Assistent - Einstiegspunkt
    -----------------------------------------
    Ablauf:
      1. Adminrechte pruefen; falls nicht elevated, per Start-Process -Verb RunAs
         neu starten (UAC).
      2. Arbeitsordner (logs, downloads, work) anlegen und Logdatei oeffnen.
      3. lib\common.ps1 und alle lib\step-*.ps1 laden.
      4. ui\main.ps1 laden und Show-SetupWizard -Ctx $Ctx starten.

    Aufruf: Start.bat  oder
            powershell -NoProfile -ExecutionPolicy Bypass -File SunshineSetup.ps1
#>

[CmdletBinding()]
param(
    [ValidateSet('de', 'en')]
    [string]$Language = 'de'
)

$ErrorActionPreference = 'Stop'

$script:SetupRoot = $PSScriptRoot
if (-not $script:SetupRoot -and $PSCommandPath) { $script:SetupRoot = Split-Path -Parent $PSCommandPath }

# In einer mit ps2exe gebauten EXE sind $PSScriptRoot und $PSCommandPath leer.
# Dann liegt der Programmordner neben der laufenden EXE (dort entpackt ps2exe
# die eingebetteten Dateien).
if (-not $script:SetupRoot -or -not (Test-Path -LiteralPath (Join-Path $script:SetupRoot 'lib\common.ps1'))) {
    $exeCandidates = @()
    try { $exeCandidates += Split-Path -Parent ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) } catch { }
    try { $exeCandidates += Split-Path -Parent ([System.Reflection.Assembly]::GetEntryAssembly().Location) } catch { }
    try { $exeCandidates += (Get-Location).Path } catch { }
    foreach ($candidate in $exeCandidates) {
        if ($candidate -and (Test-Path -LiteralPath (Join-Path $candidate 'lib\common.ps1'))) {
            $script:SetupRoot = $candidate
            break
        }
    }
}
if (-not $script:SetupRoot) { $script:SetupRoot = (Get-Location).Path }
$script:SetupLogFile = $null
$script:SetupUtf8 = New-Object System.Text.UTF8Encoding($false)

try { Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction SilentlyContinue } catch { }
try {
    [System.Net.ServicePointManager]::SecurityProtocol = ([System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12)
} catch { }

# ---------------------------------------------------------------------
#  helpers
# ---------------------------------------------------------------------
function Test-SetupAdmin {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Write-SetupLogLine {
    param([string]$Level, [string]$Text)
    try {
        if (-not $script:SetupLogFile) { return }
        if ($null -eq $Level) { $Level = 'info' }
        $line = '[' + (Get-Date -Format 'HH:mm:ss') + '] [' + [string]$Level + '] ' + [string]$Text
        [System.IO.File]::AppendAllText($script:SetupLogFile, $line + "`r`n", $script:SetupUtf8)
    } catch { }
}

function Show-SetupFatalError {
    param([string]$Text)

    Write-SetupLogLine 'error' $Text
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show($Text, 'Sunshine Setup', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } catch {
        try { Write-Host ('Sunshine Setup: ' + $Text) } catch { }
    }
}

function Start-SetupElevated {
    param([string]$ScriptPath, [string]$Language)

    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $ScriptPath + '"'))
    if ($Language) { $arguments += @('-Language', $Language) }

    $exe = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        try { $exe = (Get-Process -Id $PID).Path } catch { $exe = 'powershell.exe' }
    }

    Write-Host 'Sunshine Setup braucht Administratorrechte (Requesting administrator rights) ...'
    Start-Process -FilePath $exe -ArgumentList $arguments -Verb RunAs | Out-Null
}

function Get-SetupMetaValue {
    param($Meta, [string]$Name)

    try {
        if ($null -eq $Meta) { return $null }
        if ($Meta -is [hashtable]) {
            if ($Meta.ContainsKey($Name)) { return $Meta[$Name] }
            return $null
        }
        $property = $Meta.PSObject.Properties[$Name]
        if ($property) { return $property.Value }
        return $null
    } catch {
        return $null
    }
}

# ---------------------------------------------------------------------
#  step discovery
#  Every lib\step-*.ps1 defines $script:StepMeta, Test-StepState,
#  Invoke-Step and optionally Undo-Step. All files define functions with
#  the same names, therefore every step runs in its own runspace later
#  (see ui\main.ps1). Here we only collect the metadata.
# ---------------------------------------------------------------------
function Import-SetupStepDefinitions {
    param([string]$Root)

    $defs = New-Object System.Collections.ArrayList
    $libDir = Join-Path $Root 'lib'
    $commonPath = Join-Path $libDir 'common.ps1'

    if (Test-Path -LiteralPath $commonPath) {
        try {
            . $commonPath
            Write-SetupLogLine 'info' 'lib\common.ps1 loaded'
        } catch {
            Write-SetupLogLine 'warn' ('lib\common.ps1 failed: ' + $_.Exception.Message)
        }
    } else {
        Write-SetupLogLine 'warn' ('lib\common.ps1 not found: ' + $commonPath)
    }

    $files = @()
    try {
        if (Test-Path -LiteralPath $libDir) {
            $files = @(Get-ChildItem -LiteralPath $libDir -Filter 'step-*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object Name)
        }
    } catch {
        Write-SetupLogLine 'warn' ('cannot list lib folder: ' + $_.Exception.Message)
    }

    foreach ($file in $files) {
        $id = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
        if ($id -like 'step-*') { $id = $id.Substring(5) }

        $entry = @{
            Id = $id
            Order = 999
            TitleKey = 'step.' + $id + '.title'
            DescKey = 'step.' + $id + '.desc'
            Optional = $false
            Admin = $true
            File = $file.FullName
            LoadError = ''
        }

        try {
            $script:StepMeta = $null
            . $file.FullName
            $meta = $script:StepMeta
            if ($null -eq $meta) {
                $entry.LoadError = 'No $script:StepMeta defined'
            } else {
                $metaId = [string](Get-SetupMetaValue $meta 'Id')
                if ($metaId) { $entry.Id = $metaId }
                $orderValue = Get-SetupMetaValue $meta 'Order'
                if ($null -ne $orderValue) {
                    try { $entry.Order = [int]$orderValue } catch { }
                }
                $titleKey = [string](Get-SetupMetaValue $meta 'TitleKey')
                if ($titleKey) { $entry.TitleKey = $titleKey } else { $entry.TitleKey = 'step.' + $entry.Id + '.title' }
                $descKey = [string](Get-SetupMetaValue $meta 'DescKey')
                if ($descKey) { $entry.DescKey = $descKey } else { $entry.DescKey = 'step.' + $entry.Id + '.desc' }
                $optionalValue = Get-SetupMetaValue $meta 'Optional'
                if ($null -ne $optionalValue) {
                    try { $entry.Optional = [bool]$optionalValue } catch { }
                }
                $adminValue = Get-SetupMetaValue $meta 'Admin'
                if ($null -ne $adminValue) {
                    try { $entry.Admin = [bool]$adminValue } catch { }
                }
                Write-SetupLogLine 'info' ('step loaded: ' + $entry.Id + ' (order ' + $entry.Order + ')')
            }
        } catch {
            $entry.LoadError = $_.Exception.Message
            Write-SetupLogLine 'error' ('step ' + $id + ' failed to load: ' + $_.Exception.Message)
        }

        [void]$defs.Add($entry)
    }

    # Contract steps that have no module must still show up (as failed).
    $known = @(
        @{ Id = 'sunshine'; Order = 10 },
        @{ Id = 'audio'; Order = 20 },
        @{ Id = 'tailscale'; Order = 30 },
        @{ Id = 'apps'; Order = 40 },
        @{ Id = 'password'; Order = 50 },
        @{ Id = 'verify'; Order = 90 }
    )
    foreach ($item in $known) {
        $exists = $false
        foreach ($def in $defs) {
            if ($def.Id -eq $item.Id) { $exists = $true }
        }
        if (-not $exists) {
            $path = Join-Path $libDir ('step-' + $item.Id + '.ps1')
            [void]$defs.Add(@{
                Id = $item.Id
                Order = $item.Order
                TitleKey = 'step.' + $item.Id + '.title'
                DescKey = 'step.' + $item.Id + '.desc'
                Optional = $false
                Admin = $true
                File = $path
                LoadError = 'Step module not found: ' + $path
            })
            Write-SetupLogLine 'warn' ('step module missing: ' + $path)
        }
    }

    # Verbindliche fachliche Reihenfolge: Order aufsteigend, bei Gleichstand Id.
    # Die UI sortiert zusaetzlich selbst, damit auch direkt uebergebene
    # Definitionen in der richtigen Reihenfolge erscheinen.
    $sorted = @($defs | Sort-Object `
        @{ Expression = { $sortOrder = 999; if ($null -ne $_.Order) { try { $sortOrder = [int]$_.Order } catch { $sortOrder = 999 } }; $sortOrder } }, `
        @{ Expression = { [string]$_.Id } })
    return $sorted
}

# ---------------------------------------------------------------------
#  main
# ---------------------------------------------------------------------
function Invoke-SetupMain {
    $root = [string]$script:SetupRoot
    if (-not $root) { throw 'The tool folder could not be determined.' }

    foreach ($name in @('logs', 'downloads', 'work')) {
        $path = Join-Path $root $name
        if (-not (Test-Path -LiteralPath $path)) {
            New-Item -ItemType Directory -Path $path -Force | Out-Null
        }
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $script:SetupLogFile = Join-Path (Join-Path $root 'logs') ('setup-' + $stamp + '.log')

    $header = @()
    $header += '============================================================'
    $header += 'Sunshine Setup-Assistent'
    $header += 'Started   : ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    $header += 'Tool dir  : ' + $root
    $header += 'User      : ' + [System.Environment]::UserName
    $header += 'Computer  : ' + [System.Environment]::MachineName
    $header += 'PowerShell: ' + $PSVersionTable.PSVersion.ToString()
    $header += 'Language  : ' + $Language
    $header += '============================================================'
    [System.IO.File]::WriteAllText($script:SetupLogFile, (($header -join "`r`n") + "`r`n"), $script:SetupUtf8)

    $ctx = @{
        Root = $root
        Language = $Language
        LogFile = [string]$script:SetupLogFile
        DownloadDir = (Join-Path $root 'downloads')
        WorkDir = (Join-Path $root 'work')
        Options = @{
            Apps = @()
            Credentials = @{ Username = ''; Password = '' }
            OutputDevice = $null
        }
        Steps = @{}
        StepDefs = @()
        Log = $null
        Progress = $null
    }

    $ctx['Log'] = {
        param($level, $text)
        Write-SetupLogLine ([string]$level) ([string]$text)
    }
    $ctx['Progress'] = {
        param($percent, $text)
    }

    $defs = @()
    $previousEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $defs = @(Import-SetupStepDefinitions -Root $root)
    } finally {
        $ErrorActionPreference = $previousEap
    }
    $ctx.StepDefs = $defs
    Write-SetupLogLine 'info' ('steps discovered: ' + $defs.Count)

    $uiPath = Join-Path (Join-Path $root 'ui') 'main.ps1'
    if (-not (Test-Path -LiteralPath $uiPath)) {
        throw ('ui\main.ps1 not found: ' + $uiPath)
    }

    . $uiPath
    if (-not (Get-Command -Name 'Show-SetupWizard' -CommandType Function -ErrorAction SilentlyContinue)) {
        throw 'Show-SetupWizard is not defined in ui\main.ps1'
    }

    Show-SetupWizard -Ctx $ctx
    Write-SetupLogLine 'info' 'wizard closed'
}

# ---------------------------------------------------------------------
#  run
# ---------------------------------------------------------------------
if (-not (Test-SetupAdmin)) {
    $scriptPath = $PSCommandPath
    if (-not $scriptPath) { $scriptPath = (Join-Path $script:SetupRoot 'SunshineSetup.ps1') }
    try {
        Start-SetupElevated -ScriptPath $scriptPath -Language $Language
    } catch {
        Show-SetupFatalError ('Could not request administrator rights. Start Start.bat as administrator.`r`n' + $_.Exception.Message)
        exit 1
    }
    exit 0
}

try {
    Invoke-SetupMain
} catch {
    $message = [string]$_.Exception.Message
    if ($_.ScriptStackTrace) { $message = $message + "`r`n`r`n" + $_.ScriptStackTrace }
    Show-SetupFatalError $message
    exit 1
}
