#Requires -Version 5.1
<#
    common.ps1 - shared backend helpers for the Sunshine setup tool.

    Contract: CONTRACT.md section 2, 4, 5, 9.
    This file only provides technical helpers. It never shows UI and never
    returns user-visible sentences; callers translate codes via i18n.

    All helpers are prefixed with "SS" to avoid collisions with built-ins
    and with code from the frontend.
#>

$script:SSCommonLoaded  = $true
$script:SSVersion       = '1.0.0'
$script:SSUserAgent     = 'SunshineSetup/1.0 (Windows PowerShell 5.1)'
$script:SSLibDir        = $PSScriptRoot
$script:SSSunshineDir   = 'C:\Program Files\Sunshine'
$script:SSSunshineExe   = 'C:\Program Files\Sunshine\sunshine.exe'
$script:SSSunshineSvc   = 'SunshineService'
$script:SSVoicemeeterExe = 'C:\Program Files (x86)\VB\Voicemeeter\voicemeeterpro_x64.exe'
$script:SSVoicemeeterDir = 'C:\Program Files (x86)\VB\Voicemeeter'
$script:SSAudioExcludePattern = 'VB-Audio|Voicemeeter|Steam Streaming|CABLE'
$script:SSUtf8NoBom     = New-Object System.Text.UTF8Encoding($false)
$script:SSCurlPath      = $null
$script:SSDeviceInteropReady = $false

# ---------------------------------------------------------------------------
# Logging and progress (CONTRACT.md section 2)
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Writes one log line through $Ctx.Log (if set) and to $Ctx.LogFile (if set).
#>
function Write-SSLog {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Level = 'info',
        [Parameter(Position = 2)][string] $Text = ''
    )

    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
    $line = '[' + $stamp + '] [' + $Level.ToUpperInvariant() + '] ' + $Text

    $callbackUsed = $false
    try {
        if ($Ctx -and $Ctx.Log) {
            $null = & $Ctx.Log $Level $Text
            $callbackUsed = $true
        }
    } catch {
        # A broken UI callback must never break a step.
    }

    # The UI writes its own log file from the callback; only write here when
    # the step runs without a callback (headless/test).
    if ($callbackUsed) { return }

    try {
        $logFile = $null
        if ($Ctx -and $Ctx.LogFile) { $logFile = [string]$Ctx.LogFile }
        if (-not [string]::IsNullOrWhiteSpace($logFile)) {
            $dir = Split-Path -Parent $logFile
            if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
                New-Item -ItemType Directory -Force -Path $dir | Out-Null
            }
            [System.IO.File]::AppendAllText($logFile, $line + [Environment]::NewLine, $script:SSUtf8NoBom)
        }
    } catch {
        # Logging to disk is best effort.
    }
}

<#
.SYNOPSIS
    Reports progress through $Ctx.Progress (percent 0..100, technical text).
#>
function Set-SSProgress {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][int] $Percent = 0,
        [Parameter(Position = 2)][string] $Text = ''
    )

    if ($Percent -lt 0) { $Percent = 0 }
    if ($Percent -gt 100) { $Percent = 100 }

    try {
        if ($Ctx -and $Ctx.Progress) {
            $null = & $Ctx.Progress $Percent $Text
        }
    } catch {
        # Ignore UI callback failures.
    }
}

<#
.SYNOPSIS
    Returns a safe detail string for a caught exception.
#>
function Format-SSException {
    param([Parameter(Position = 0)] $ErrorRecord)

    if ($null -eq $ErrorRecord) { return 'unknown error' }
    try {
        $msg = [string]$ErrorRecord.Exception.Message
        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = [string]$ErrorRecord.ToString() }
        $inner = $ErrorRecord.Exception.InnerException
        if ($inner -and -not [string]::IsNullOrWhiteSpace([string]$inner.Message)) {
            $msg = $msg + ' (' + [string]$inner.Message + ')'
        }
        return $msg.Trim()
    } catch {
        return 'unknown error'
    }
}

<#
.SYNOPSIS
    Builds the standard step result object (CONTRACT.md section 3).
#>
function New-SSResult {
    param(
        [bool] $Ok = $false,
        [string] $Code = 'failed',
        [string] $Detail = '',
        [object[]] $Items = @()
    )

    try {
        return [pscustomobject]@{
            Ok     = $Ok
            Code   = $Code
            Detail = $Detail
            Items  = @($Items)
        }
    } catch {
        return [pscustomobject]@{
            Ok     = $false
            Code   = 'failed'
            Detail = 'result construction failed'
            Items  = @()
        }
    }
}

<#
.SYNOPSIS
    Reads a value from $Ctx.Options (hashtable safe) with a fallback.
#>
function Get-SSOption {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Name,
        [Parameter(Position = 2)] $Default = $null
    )

    try {
        if (-not $Ctx) { return $Default }
        $options = $Ctx.Options
        if ($null -eq $options) { return $Default }
        if ($options -is [System.Collections.IDictionary]) {
            if ($options.Contains($Name)) { return $options[$Name] }
            return $Default
        }
        $prop = $options.PSObject.Properties[$Name]
        if ($prop) { return $prop.Value }
    } catch {
        # Fall through to default.
    }
    return $Default
}

<#
.SYNOPSIS
    True when the current process runs elevated.
#>
function Test-SSAdmin {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Returns the tool root directory from $Ctx.Root or from this file's location.
#>
function Get-SSRoot {
    param([Parameter(Position = 0)] $Ctx)

    try {
        if ($Ctx -and $Ctx.Root -and -not [string]::IsNullOrWhiteSpace([string]$Ctx.Root)) {
            return [string]$Ctx.Root
        }
    } catch {
        # Ignore and use fallback.
    }

    if (-not [string]::IsNullOrWhiteSpace($script:SSLibDir)) {
        return (Split-Path -Parent $script:SSLibDir)
    }
    return (Get-Location).Path
}

<#
.SYNOPSIS
    Returns the download directory, creating it when needed.
#>
function Get-SSDownloadDir {
    param([Parameter(Position = 0)] $Ctx)

    $dir = $null
    try {
        if ($Ctx -and $Ctx.DownloadDir) { $dir = [string]$Ctx.DownloadDir }
    } catch {
        $dir = $null
    }
    if ([string]::IsNullOrWhiteSpace($dir)) { $dir = Join-Path (Get-SSRoot $Ctx) 'downloads' }

    try {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    } catch {
        throw ('cannot create download directory: ' + (Format-SSException $_))
    }
    return $dir
}

<#
.SYNOPSIS
    Returns the work directory, creating it when needed.
#>
function Get-SSWorkDir {
    param([Parameter(Position = 0)] $Ctx)

    $dir = $null
    try {
        if ($Ctx -and $Ctx.WorkDir) { $dir = [string]$Ctx.WorkDir }
    } catch {
        $dir = $null
    }
    if ([string]::IsNullOrWhiteSpace($dir)) { $dir = Join-Path (Get-SSRoot $Ctx) 'work' }

    try {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    } catch {
        throw ('cannot create work directory: ' + (Format-SSException $_))
    }
    return $dir
}

<#
.SYNOPSIS
    Ensures download/work/log directories exist.
#>
function Initialize-SSDirs {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $downloads = Get-SSDownloadDir $Ctx
        $work = Get-SSWorkDir $Ctx
        return [pscustomobject]@{ Downloads = $downloads; Work = $work }
    } catch {
        throw ('cannot initialize directories: ' + (Format-SSException $_))
    }
}

function Get-SSSunshineDir {
    try { return $script:SSSunshineDir } catch { return 'C:\Program Files\Sunshine' }
}
function Get-SSSunshineExePath {
    try { return $script:SSSunshineExe } catch { return 'C:\Program Files\Sunshine\sunshine.exe' }
}
function Get-SSSunshineServiceName {
    try { return $script:SSSunshineSvc } catch { return 'SunshineService' }
}
function Get-SSSunshineConfigPath {
    try { return (Join-Path (Get-SSSunshineDir) 'config\sunshine.conf') } catch { return 'C:\Program Files\Sunshine\config\sunshine.conf' }
}
function Get-SSSunshineAppsPath {
    try { return (Join-Path (Get-SSSunshineDir) 'config\apps.json') } catch { return 'C:\Program Files\Sunshine\config\apps.json' }
}
function Get-SSVoicemeeterExePath {
    try { return $script:SSVoicemeeterExe } catch { return 'C:\Program Files (x86)\VB\Voicemeeter\voicemeeterpro_x64.exe' }
}

# ---------------------------------------------------------------------------
# First-run backups (Undo-Step support)
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Returns the backup directory under $Ctx.WorkDir, creating it on demand.
#>
function Get-SSBackupDir {
    param([Parameter(Position = 0)] $Ctx)

    $work = Get-SSWorkDir $Ctx
    $dir = Join-Path $work 'backup'
    try {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
        }
    } catch {
        throw ('cannot create backup directory: ' + (Format-SSException $_))
    }
    return $dir
}

<#
.SYNOPSIS
    Returns the path of a named backup file in $Ctx.WorkDir\backup.
#>
function Get-SSBackupPath {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Name
    )

    try {
        return (Join-Path (Get-SSBackupDir $Ctx) $Name)
    } catch {
        # Fall back to the bare path so callers can still report a clear detail.
        return (Join-Path (Join-Path (Get-SSWorkDir $Ctx) 'backup') $Name)
    }
}

<#
.SYNOPSIS
    Copies a source file to a backup path once (first run only).

.DESCRIPTION
    Never overwrites an existing backup, so a later run cannot replace the
    original state. Never throws; returns $true when the copy was created.
#>
function Backup-SSFileOnce {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $BackupPath,
        [Parameter(Position = 2)][string] $SourcePath
    )

    try {
        if ([string]::IsNullOrWhiteSpace($BackupPath)) { return $false }
        if (Test-Path -LiteralPath $BackupPath) { return $false }
        if ([string]::IsNullOrWhiteSpace($SourcePath)) { return $false }
        if (-not (Test-Path -LiteralPath $SourcePath)) { return $false }

        $directory = Split-Path -Parent $BackupPath
        if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
            New-Item -ItemType Directory -Force -Path $directory -ErrorAction Stop | Out-Null
        }
        Copy-Item -LiteralPath $SourcePath -Destination $BackupPath -Force -ErrorAction Stop
        Write-SSLog $Ctx 'info' ('backup created: ' + $BackupPath)
        return $true
    } catch {
        Write-SSLog $Ctx 'warn' ('backup failed: ' + $SourcePath + ' -> ' + (Format-SSException $_))
        return $false
    }
}

<#
.SYNOPSIS
    True when both files exist and have identical content (SHA256).
#>
function Test-SSFileEqual {
    param(
        [Parameter(Position = 0)][string] $FirstPath,
        [Parameter(Position = 1)][string] $SecondPath
    )

    try {
        if ([string]::IsNullOrWhiteSpace($FirstPath) -or [string]::IsNullOrWhiteSpace($SecondPath)) { return $false }
        if (-not (Test-Path -LiteralPath $FirstPath) -or -not (Test-Path -LiteralPath $SecondPath)) { return $false }
        $first = (Get-FileHash -LiteralPath $FirstPath -Algorithm SHA256 -ErrorAction Stop).Hash
        $second = (Get-FileHash -LiteralPath $SecondPath -Algorithm SHA256 -ErrorAction Stop).Hash
        return ($first -eq $second)
    } catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# Process execution (no own windows)
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Quotes one argument for a Windows command line when needed.
#>
function ConvertTo-SSArgument {
    param([Parameter(Position = 0)] $Value)

    try {
        $text = [string]$Value
        if ($null -eq $Value) { return '""' }
        if ($text.Length -eq 0) { return '""' }
        if ($text -match '[\s"]') {
            $escaped = $text -replace '(\\*)"', '$1$1\"'
            if ($escaped -match '\\$') { $escaped = $escaped + '\' }
            return '"' + $escaped + '"'
        }
        return $text
    } catch {
        return ('"' + [string]$Value + '"')
    }
}

<#
.SYNOPSIS
    Runs a process without opening windows and optionally captures output.

.DESCRIPTION
    Returns [pscustomobject]@{ Ok; ExitCode; TimedOut; StdOut; StdErr }.
    Never throws; failures are reported in the return value.
#>
function Invoke-SSProcess {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $FilePath,
        [Parameter(Position = 2)][string] $Arguments = '',
        [Parameter(Position = 3)][int] $TimeoutSeconds = 0,
        [switch] $Capture,
        [Parameter(Position = 4)][string] $Label = ''
    )

    $result = [pscustomobject]@{
        Ok       = $false
        ExitCode = -1
        TimedOut = $false
        StdOut   = ''
        StdErr   = ''
    }

    if ($Label) { Write-SSLog $Ctx 'debug' ('process start: ' + $Label) }

    $process = $null
    try {
        if (-not (Test-Path -LiteralPath $FilePath) -and -not (Get-Command $FilePath -ErrorAction SilentlyContinue)) {
            throw ('executable not found: ' + $FilePath)
        }

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $extension = [System.IO.Path]::GetExtension($FilePath)
        if ($extension -ieq '.bat' -or $extension -ieq '.cmd') {
            $comspec = $env:ComSpec
            if ([string]::IsNullOrWhiteSpace($comspec)) { $comspec = 'cmd.exe' }
            $psi.FileName = $comspec
            $psi.Arguments = '/d /c ""' + $FilePath + '""'
        } else {
            $psi.FileName = $FilePath
            $psi.Arguments = $Arguments
        }
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
        if ($Capture) {
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
        }

        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $psi
        $started = $process.Start()
        if (-not $started) { throw 'process failed to start' }

        $outTask = $null
        $errTask = $null
        if ($Capture) {
            $outTask = $process.StandardOutput.ReadToEndAsync()
            $errTask = $process.StandardError.ReadToEndAsync()
        }

        $exited = $false
        if ($TimeoutSeconds -gt 0) {
            $exited = $process.WaitForExit($TimeoutSeconds * 1000)
        } else {
            $process.WaitForExit()
            $exited = $true
        }

        if (-not $exited) {
            $result.TimedOut = $true
            try { $process.Kill() } catch { }
            try { $process.WaitForExit(5000) | Out-Null } catch { }
        }

        if ($Capture) {
            if ($outTask) {
                try { $result.StdOut = [string]$outTask.Result } catch { }
            }
            if ($errTask) {
                try { $result.StdErr = [string]$errTask.Result } catch { }
            }
            if ($null -eq $result.StdOut) { $result.StdOut = '' }
            if ($null -eq $result.StdErr) { $result.StdErr = '' }
        }

        if ($exited) {
            $result.ExitCode = [int]$process.ExitCode
            $result.Ok = ($result.ExitCode -eq 0)
        }

        if ($Label) {
            Write-SSLog $Ctx 'debug' ('process exit: ' + $Label + ' code=' + [string]$result.ExitCode + ' timeout=' + [string]$result.TimedOut)
        }
    } catch {
        $result.Ok = $false
        $result.ExitCode = -1
        $result.StdErr = Format-SSException $_
        Write-SSLog $Ctx 'error' ('process failed: ' + $FilePath + ' -> ' + $result.StdErr)
    } finally {
        if ($process) {
            try { $process.Dispose() } catch { }
        }
    }

    return $result
}

# ---------------------------------------------------------------------------
# Wait helper
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Polls a condition until it is true or the timeout elapses.
#>
function Wait-SSUntil {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][scriptblock] $Condition,
        [Parameter(Position = 2)][int] $TimeoutSeconds = 60,
        [Parameter(Position = 3)][int] $IntervalMilliseconds = 1000,
        [Parameter(Position = 4)][string] $Label = 'condition'
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $ok = $false
        try { $ok = [bool](& $Condition) } catch { $ok = $false }
        if ($ok) { return $true }
        Start-Sleep -Milliseconds $IntervalMilliseconds
    }

    Write-SSLog $Ctx 'warn' ('timeout waiting for ' + $Label + ' (' + [string]$TimeoutSeconds + 's)')
    return $false
}

# ---------------------------------------------------------------------------
# Downloads and HTTP (CONTRACT.md section 5)
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Locates curl.exe once per process.
#>
function Get-SSCurlPath {
    if (-not [string]::IsNullOrWhiteSpace($script:SSCurlPath)) { return $script:SSCurlPath }

    try {
        $cmd = Get-Command 'curl.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) {
            $script:SSCurlPath = [string]$cmd.Source
            return $script:SSCurlPath
        }
    } catch {
        # Ignore and try the default path.
    }

    $fallback = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (Test-Path -LiteralPath $fallback) {
        $script:SSCurlPath = $fallback
        return $script:SSCurlPath
    }
    return $null
}

<#
.SYNOPSIS
    Enables TLS 1.2 for the current process (PS 5.1).
#>
function Enable-SSTls12 {
    try {
        $current = [System.Net.ServicePointManager]::SecurityProtocol
        $tls12 = [System.Net.SecurityProtocolType]::Tls12
        if (($current -band $tls12) -ne $tls12) {
            [System.Net.ServicePointManager]::SecurityProtocol = $current -bor $tls12
        }
    } catch {
        # Older runtimes without TLS 1.2: nothing else to do.
    }
}

<#
.SYNOPSIS
    Downloads a URL to $Ctx.DownloadDir\<FileName> with progress.

.DESCRIPTION
    Reuses an existing non-empty file unless -Force is set. Writes to a
    ".part" file first so an aborted download never leaves a corrupt target.
    Progress is mapped into the optional range ProgressStart..ProgressEnd.
#>
function Invoke-SSDownload {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Url,
        [Parameter(Position = 2)][string] $FileName,
        [Parameter(Position = 3)][int] $ProgressStart = 0,
        [Parameter(Position = 4)][int] $ProgressEnd = 100,
        [switch] $Force
    )

    if ([string]::IsNullOrWhiteSpace($Url)) { throw 'empty download url' }
    if ([string]::IsNullOrWhiteSpace($FileName)) {
        try {
            $FileName = [System.IO.Path]::GetFileName((New-Object System.Uri($Url)).AbsolutePath)
        } catch {
            $FileName = 'download.bin'
        }
    }
    if ([string]::IsNullOrWhiteSpace($FileName)) { $FileName = 'download.bin' }

    $dir = Get-SSDownloadDir $Ctx
    $target = Join-Path $dir $FileName

    if ((-not $Force) -and (Test-Path -LiteralPath $target)) {
        $length = 0
        try { $length = [long](Get-Item -LiteralPath $target).Length } catch { $length = 0 }
        if ($length -gt 0) {
            Set-SSProgress $Ctx $ProgressEnd ('reuse ' + $FileName)
            Write-SSLog $Ctx 'debug' ('download cached: ' + $target + ' (' + [string]$length + ' bytes)')
            return $target
        }
        try { Remove-Item -LiteralPath $target -Force } catch { }
    }

    Enable-SSTls12
    $partial = $target + '.part'
    if (Test-Path -LiteralPath $partial) {
        try { Remove-Item -LiteralPath $partial -Force } catch { }
    }

    Write-SSLog $Ctx 'info' ('download start: ' + $Url)
    Set-SSProgress $Ctx $ProgressStart ('download ' + $FileName)

    $response = $null
    $inputStream = $null
    $outputStream = $null

    try {
        $request = [System.Net.HttpWebRequest]::Create($Url)
        $request.Method = 'GET'
        $request.UserAgent = $script:SSUserAgent
        $request.Accept = '*/*'
        $request.Timeout = 30000
        $request.ReadWriteTimeout = 30000
        $request.AllowAutoRedirect = $true
        $request.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate

        $response = $request.GetResponse()
        $total = [long]$response.ContentLength
        $inputStream = $response.GetResponseStream()
        $outputStream = [System.IO.File]::Create($partial)

        $buffer = New-Object byte[] 81920
        $received = [long]0
        $lastReport = -1
        $span = $ProgressEnd - $ProgressStart

        while ($true) {
            $read = $inputStream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            $outputStream.Write($buffer, 0, $read)
            $received = $received + $read

            $percent = $ProgressStart
            if ($total -gt 0) {
                $percent = $ProgressStart + [int](($span * $received) / $total)
            }
            if ($percent -ne $lastReport) {
                $text = 'download ' + $FileName + ': ' + [string][math]::Round($received / 1MB, 1) + ' MB'
                if ($total -gt 0) { $text = $text + ' / ' + [string][math]::Round($total / 1MB, 1) + ' MB' }
                Set-SSProgress $Ctx $percent $text
                $lastReport = $percent
            }
        }

        $outputStream.Flush()
        $outputStream.Close()
        $outputStream = $null
        $inputStream.Close()
        $inputStream = $null
        $response.Close()
        $response = $null

        if (-not (Test-Path -LiteralPath $partial)) { throw 'download produced no file' }
        $size = [long](Get-Item -LiteralPath $partial).Length
        if ($size -le 0) { throw 'downloaded file is empty' }

        if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force }
        Move-Item -LiteralPath $partial -Destination $target -Force

        Set-SSProgress $Ctx $ProgressEnd ('download complete ' + $FileName)
        Write-SSLog $Ctx 'info' ('download complete: ' + $target + ' (' + [string]$size + ' bytes)')
        return $target
    } catch {
        $message = Format-SSException $_
        Write-SSLog $Ctx 'warn' ('http download failed, trying curl.exe: ' + $Url + ' -> ' + $message)

        $curl = Get-SSCurlPath
        if ($curl) {
            try {
                Set-SSProgress $Ctx $ProgressStart ('curl download ' + $FileName)
                $arguments = @('-L', '--fail', '--connect-timeout', '30', '--max-time', '1800', '--retry', '2',
                    '-A', $script:SSUserAgent, '-o', $partial, $Url)
                $null = & $curl @arguments 2>$null
                if (($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $partial)) {
                    $size = [long](Get-Item -LiteralPath $partial).Length
                    if ($size -gt 0) {
                        if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force }
                        Move-Item -LiteralPath $partial -Destination $target -Force
                        Set-SSProgress $Ctx $ProgressEnd ('download complete ' + $FileName)
                        Write-SSLog $Ctx 'info' ('download complete (curl): ' + $target + ' (' + [string]$size + ' bytes)')
                        return $target
                    }
                }
                Write-SSLog $Ctx 'error' ('curl download failed: exit=' + [string]$LASTEXITCODE + ' url=' + $Url)
            } catch {
                Write-SSLog $Ctx 'error' ('curl download exception: ' + (Format-SSException $_))
            }
        }

        Write-SSLog $Ctx 'error' ('download failed: ' + $Url + ' -> ' + $message)
        throw ('download failed: ' + $message)
    } finally {
        if ($outputStream) { try { $outputStream.Dispose() } catch { } }
        if ($inputStream) { try { $inputStream.Dispose() } catch { } }
        if ($response) { try { $response.Dispose() } catch { } }
        if (Test-Path -LiteralPath $partial) {
            try { Remove-Item -LiteralPath $partial -Force } catch { }
        }
    }
}

<#
.SYNOPSIS
    Fetches text over HTTPS. Uses curl.exe first (PS 5.1 redirects), falls
    back to a .NET HttpWebRequest. Returns $null on failure.
#>
function Get-SSHttpText {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Url,
        [Parameter(Position = 2)][int] $TimeoutSeconds = 30,
        [Parameter(Position = 3)][string[]] $Headers = @()
    )

    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }

    $curl = Get-SSCurlPath
    if ($curl) {
        try {
            $arguments = @('-sL', '--max-time', [string]$TimeoutSeconds, '-H', ('User-Agent: ' + $script:SSUserAgent))
            foreach ($header in @($Headers)) {
                if (-not [string]::IsNullOrWhiteSpace($header)) { $arguments += @('-H', $header) }
            }
            $arguments += $Url

            $output = & $curl @arguments 2>$null
            $exitCode = $LASTEXITCODE
            if ($exitCode -eq 0 -and $null -ne $output) {
                $text = ($output | Out-String)
                if (-not [string]::IsNullOrWhiteSpace($text)) { return $text }
            }
            Write-SSLog $Ctx 'debug' ('curl text failed: exit=' + [string]$exitCode + ' url=' + $Url)
        } catch {
            Write-SSLog $Ctx 'debug' ('curl text exception: ' + (Format-SSException $_))
        }
    }

    try {
        Enable-SSTls12
        $request = [System.Net.HttpWebRequest]::Create($Url)
        $request.UserAgent = $script:SSUserAgent
        $request.Timeout = $TimeoutSeconds * 1000
        $request.ReadWriteTimeout = $TimeoutSeconds * 1000
        $request.AllowAutoRedirect = $true
        $response = $request.GetResponse()
        try {
            $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
            $text = $reader.ReadToEnd()
            $reader.Dispose()
            return $text
        } finally {
            $response.Close()
        }
    } catch {
        Write-SSLog $Ctx 'debug' ('http text failed: ' + $Url + ' -> ' + (Format-SSException $_))
        return $null
    }
}

<#
.SYNOPSIS
    Returns the HTTP status code for a URL (-1 on failure). 200/401 mean the
    endpoint answered.

.DESCRIPTION
    -Insecure ignores certificate errors (Voicemeeter/Tailscale style self
    signed endpoints). curl.exe is preferred; a .NET fallback is provided.
#>
function Get-SSHttpStatus {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Url,
        [Parameter(Position = 2)][int] $TimeoutSeconds = 15,
        [switch] $Insecure,
        [string] $User,
        [string] $Password
    )

    if ([string]::IsNullOrWhiteSpace($Url)) { return -1 }

    $curl = Get-SSCurlPath
    if ($curl) {
        try {
            $arguments = @('-s', '--max-time', [string]$TimeoutSeconds, '-o', 'NUL', '-w', '%{http_code}')
            if ($Insecure) { $arguments += '-k' }
            if (-not [string]::IsNullOrWhiteSpace($User)) {
                $arguments += @('-u', ($User + ':' + [string]$Password))
            }
            $arguments += $Url

            $output = & $curl @arguments 2>$null
            $text = ($output | Out-String).Trim()
            $code = 0
            if ([int]::TryParse($text, [ref]$code)) {
                if ($code -gt 0) { return $code }
            }
            Write-SSLog $Ctx 'debug' ('curl status unparsable: "' + $text + '" url=' + $Url)
        } catch {
            Write-SSLog $Ctx 'debug' ('curl status exception: ' + (Format-SSException $_))
        }
    }

    $previousCallback = $null
    try {
        Enable-SSTls12
        $previousCallback = [System.Net.ServicePointManager]::ServerCertificateValidationCallback
        if ($Insecure) {
            [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { param($a, $b, $c, $d) return $true }
        }

        $request = [System.Net.HttpWebRequest]::Create($Url)
        $request.Method = 'GET'
        $request.UserAgent = $script:SSUserAgent
        $request.Timeout = $TimeoutSeconds * 1000
        $request.ReadWriteTimeout = $TimeoutSeconds * 1000
        $request.AllowAutoRedirect = $true
        if (-not [string]::IsNullOrWhiteSpace($User)) {
            $pair = $User + ':' + [string]$Password
            $token = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pair))
            $request.Headers['Authorization'] = 'Basic ' + $token
        }

        $response = $request.GetResponse()
        try {
            return [int]$response.StatusCode
        } finally {
            $response.Close()
        }
    } catch [System.Net.WebException] {
        $webResponse = $null
        try { $webResponse = $_.Exception.Response } catch { $webResponse = $null }
        if ($webResponse) {
            try { return [int]$webResponse.StatusCode } catch { }
        }
        return -1
    } catch {
        return -1
    } finally {
        try {
            if ($Insecure) { [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $previousCallback }
        } catch { }
    }
}

# ---------------------------------------------------------------------------
# Archives
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Extracts a ZIP file, replacing existing content when -Force is used.
#>
function Expand-SSArchive {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Path,
        [Parameter(Position = 2)][string] $Destination,
        [switch] $Force
    )

    if (-not (Test-Path -LiteralPath $Path)) { throw ('archive not found: ' + $Path) }
    if ([string]::IsNullOrWhiteSpace($Destination)) { throw 'archive destination missing' }

    if ((Test-Path -LiteralPath $Destination) -and $Force) {
        try { Remove-Item -LiteralPath $Destination -Recurse -Force } catch { }
    }
    if (-not (Test-Path -LiteralPath $Destination)) {
        New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    }

    try {
        Expand-Archive -LiteralPath $Path -DestinationPath $Destination -Force -ErrorAction Stop
        Write-SSLog $Ctx 'debug' ('archive extracted: ' + $Path + ' -> ' + $Destination)
        return $true
    } catch {
        Write-SSLog $Ctx 'warn' ('Expand-Archive failed, using Shell.Application: ' + (Format-SSException $_))
    }

    try {
        $shell = New-Object -ComObject Shell.Application
        $zip = $shell.NameSpace($Path)
        if (-not $zip) { throw 'archive namespace unavailable' }
        $folder = $shell.NameSpace($Destination)
        $folder.CopyHere($zip.Items(), 20)
        Start-Sleep -Milliseconds 800
        return $true
    } catch {
        throw ('cannot extract archive: ' + (Format-SSException $_))
    }
}

# ---------------------------------------------------------------------------
# Registry
# ---------------------------------------------------------------------------

function Get-SSRegistryValue {
    param(
        [Parameter(Position = 0)][string] $Path,
        [Parameter(Position = 1)][string] $Name
    )

    try {
        $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
        $property = $item.PSObject.Properties[$Name]
        if ($property) { return $property.Value }
    } catch {
        return $null
    }
    return $null
}

function Set-SSRegistryValue {
    param(
        [Parameter(Position = 0)][string] $Path,
        [Parameter(Position = 1)][string] $Name,
        [Parameter(Position = 2)] $Value,
        [Parameter(Position = 3)][string] $Type = 'String'
    )

    try {
        if (-not (Test-Path -LiteralPath $Path)) {
            New-Item -Path $Path -Force -ErrorAction Stop | Out-Null
        }
        New-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -PropertyType $Type -Force -ErrorAction Stop | Out-Null
        return $true
    } catch {
        Write-SSLog $null 'warn' ('registry write failed: ' + $Path + '\' + $Name + ' -> ' + (Format-SSException $_))
        return $false
    }
}

function Remove-SSRegistryValue {
    param(
        [Parameter(Position = 0)][string] $Path,
        [Parameter(Position = 1)][string] $Name
    )

    try {
        if (Test-Path -LiteralPath $Path) {
            Remove-ItemProperty -LiteralPath $Path -Name $Name -Force -ErrorAction Stop
        }
        return $true
    } catch {
        return $false
    }
}

<#
.SYNOPSIS
    True when a Run-key style value exists and points to the same executable.
#>
function Test-SSRegistryValueEquals {
    param(
        [Parameter(Position = 0)][string] $Path,
        [Parameter(Position = 1)][string] $Name,
        [Parameter(Position = 2)][string] $Expected
    )

    try {
        $current = Get-SSRegistryValue $Path $Name
        if ($null -eq $current) { return $false }
        $a = ([string]$current).Trim().Trim('"')
        $b = ([string]$Expected).Trim().Trim('"')
        return ($a -ieq $b)
    } catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# sunshine.conf handling (key = value, alphabetical, preserve unknown keys)
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Parses a key=value config file into a hashtable (case-insensitive keys).
#>
function Read-SSConfigFile {
    param([Parameter(Position = 0)][string] $Path)

    $data = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $data }

    try {
        foreach ($line in @(Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop)) {
            $trimmed = ([string]$line).Trim()
            if ($trimmed.Length -eq 0) { continue }
            if ($trimmed.StartsWith('#') -or $trimmed.StartsWith(';')) { continue }
            $index = $trimmed.IndexOf('=')
            if ($index -lt 1) { continue }
            $key = $trimmed.Substring(0, $index).Trim()
            $value = $trimmed.Substring($index + 1).Trim()
            if ($key.Length -gt 0) { $data[$key] = $value }
        }
    } catch {
        Write-SSLog $null 'warn' ('config read failed: ' + $Path + ' -> ' + (Format-SSException $_))
    }
    return $data
}

<#
.SYNOPSIS
    Returns one value from a config file, or $null.
#>
function Get-SSConfigValue {
    param(
        [Parameter(Position = 0)][string] $Path,
        [Parameter(Position = 1)][string] $Key
    )

    try {
        $data = Read-SSConfigFile $Path
        if ($data.ContainsKey($Key)) { return [string]$data[$Key] }
        return $null
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Merges values into a key=value config file.

.DESCRIPTION
    Existing keys are kept, only the supplied keys are overwritten or added.
    Comment lines are preserved at the top, keys are written alphabetically.
    Returns [pscustomobject]@{ Changed; Path; Keys }.
    A single .bak copy is kept next to the file.
#>
function Set-SSConfigValues {
    param(
        [Parameter(Position = 0)][string] $Path,
        [Parameter(Position = 1)] $Values
    )

    $changed = $false
    try {
        if ([string]::IsNullOrWhiteSpace($Path)) { throw 'config path missing' }
        if ($null -eq $Values) { throw 'config values missing' }

        $pairs = [ordered]@{}
        $comments = New-Object System.Collections.ArrayList
        $before = ''

        if (Test-Path -LiteralPath $Path) {
            try { $before = [System.IO.File]::ReadAllText($Path) } catch { $before = '' }
            foreach ($line in @(Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop)) {
                $trimmed = ([string]$line).Trim()
                if ($trimmed.Length -eq 0) { continue }
                if ($trimmed.StartsWith('#') -or $trimmed.StartsWith(';')) {
                    [void]$comments.Add($trimmed)
                    continue
                }
                $index = $trimmed.IndexOf('=')
                if ($index -lt 1) {
                    [void]$comments.Add($trimmed)
                    continue
                }
                $key = $trimmed.Substring(0, $index).Trim()
                $value = $trimmed.Substring($index + 1).Trim()
                if ($key.Length -gt 0) { $pairs[$key] = $value }
            }
        }

        $applyKeys = @()
        if ($Values -is [System.Collections.IDictionary]) {
            foreach ($key in $Values.Keys) {
                $value = $Values[$key]
                if ($null -eq $value) { continue }
                $pairs[[string]$key] = [string]$value
                $applyKeys += [string]$key
            }
        } else {
            foreach ($property in $Values.PSObject.Properties) {
                if ($null -eq $property.Value) { continue }
                $pairs[$property.Name] = [string]$property.Value
                $applyKeys += $property.Name
            }
        }

        $builder = New-Object System.Text.StringBuilder
        foreach ($comment in $comments) {
            [void]$builder.AppendLine([string]$comment)
        }
        if ($comments.Count -gt 0) { [void]$builder.AppendLine() }

        $sortedKeys = @($pairs.Keys) | Sort-Object -CaseSensitive:$false
        foreach ($key in $sortedKeys) {
            [void]$builder.AppendLine($key + ' = ' + [string]$pairs[$key])
        }
        $after = $builder.ToString()

        $directory = Split-Path -Parent $Path
        if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
            New-Item -ItemType Directory -Force -Path $directory | Out-Null
        }

        if (([string]$before).TrimEnd() -ne $after.TrimEnd()) {
            $changed = $true
            if (Test-Path -LiteralPath $Path) {
                try { [System.IO.File]::WriteAllText($Path + '.bak', $before, $script:SSUtf8NoBom) } catch { }
            }
            $temporary = $Path + '.tmp'
            [System.IO.File]::WriteAllText($temporary, $after, $script:SSUtf8NoBom)
            if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
            Move-Item -LiteralPath $temporary -Destination $Path -Force
        }

        return [pscustomobject]@{ Changed = $changed; Path = $Path; Keys = @($applyKeys) }
    } catch {
        throw ('cannot update config: ' + (Format-SSException $_))
    }
}

# ---------------------------------------------------------------------------
# JSON (apps.json and friends)
# ---------------------------------------------------------------------------

function Read-SSJsonFile {
    param(
        [Parameter(Position = 0)][string] $Path,
        [Parameter(Position = 1)] $Default = $null
    )

    if (-not (Test-Path -LiteralPath $Path)) { return $Default }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
        return ($raw | ConvertFrom-Json)
    } catch {
        throw ('cannot read json: ' + $Path + ' -> ' + (Format-SSException $_))
    }
}

function Write-SSJsonFile {
    param(
        [Parameter(Position = 0)][string] $Path,
        [Parameter(Position = 1)] $Data,
        [Parameter(Position = 2)][int] $Depth = 6
    )

    try {
        $json = $Data | ConvertTo-Json -Depth $Depth
        $directory = Split-Path -Parent $Path
        if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
            New-Item -ItemType Directory -Force -Path $directory | Out-Null
        }
        $temporary = $Path + '.tmp'
        [System.IO.File]::WriteAllText($temporary, $json, $script:SSUtf8NoBom)
        if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
        Move-Item -LiteralPath $temporary -Destination $Path -Force
        return $true
    } catch {
        throw ('cannot write json: ' + $Path + ' -> ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    Adds or replaces one member on a PSObject/deserialized JSON node.
#>
function Set-SSJsonMember {
    param(
        [Parameter(Position = 0)] $Object,
        [Parameter(Position = 1)][string] $Name,
        [Parameter(Position = 2)] $Value
    )

    if ($null -eq $Object) { return $Object }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) {
        try { $Object.$Name = $Value } catch { }
    } else {
        try { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force } catch { }
    }
    return $Object
}

# ---------------------------------------------------------------------------
# Services and ports
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Returns a service status string: Running, Stopped, ... or 'missing'.
#>
function Get-SSServiceStatus {
    param([Parameter(Position = 0)][string] $Name)

    try {
        $service = Get-Service -Name $Name -ErrorAction Stop
        return [string]$service.Status
    } catch {
        return 'missing'
    }
}

function Test-SSServiceRunning {
    param([Parameter(Position = 0)][string] $Name)
    try {
        return ((Get-SSServiceStatus $Name) -eq 'Running')
    } catch {
        return $false
    }
}

<#
.SYNOPSIS
    Starts or stops a service and waits for the requested state.
#>
function Set-SSServiceState {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Name,
        [Parameter(Position = 2)][bool] $Running,
        [Parameter(Position = 3)][int] $TimeoutSeconds = 30
    )

    try {
        $status = Get-SSServiceStatus $Name
        if ($status -eq 'missing') { return $false }

        if ($Running) {
            if ($status -ne 'Running') { Start-Service -Name $Name -ErrorAction Stop }
            return (Wait-SSUntil $Ctx { (Get-SSServiceStatus $Name) -eq 'Running' } $TimeoutSeconds 1000 ($Name + ' running'))
        }

        if ($status -ne 'Stopped') { Stop-Service -Name $Name -Force -ErrorAction Stop }
        return (Wait-SSUntil $Ctx { (Get-SSServiceStatus $Name) -eq 'Stopped' } $TimeoutSeconds 1000 ($Name + ' stopped'))
    } catch {
        Write-SSLog $Ctx 'error' ('service state change failed: ' + $Name + ' -> ' + (Format-SSException $_))
        return $false
    }
}

<#
.SYNOPSIS
    True when a TCP port is listening on any address.
#>
function Test-SSPortListening {
    param([Parameter(Position = 0)][int] $Port)

    try {
        $connections = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop)
        if ($connections.Count -gt 0) { return $true }
    } catch {
        # Fall back to netstat below.
    }

    try {
        $pattern = ':' + [string]$Port + '\s'
        foreach ($line in @(& netstat.exe -ano -p tcp 2>$null)) {
            $text = [string]$line
            if ($text -match 'LISTENING' -and $text -match $pattern) { return $true }
        }
    } catch {
        return $false
    }
    return $false
}

# ---------------------------------------------------------------------------
# Audio device enumeration (read only, used by audio + verify)
# ---------------------------------------------------------------------------

$script:SSDeviceInteropSource = @'
using System;
using System.Runtime.InteropServices;

namespace SunshineSetup.Devices
{
    public enum AudioDataFlow { eRender = 0, eCapture = 1, eAll = 2 }
    public enum AudioRenderRole { eConsole = 0, eMultimedia = 1, eCommunications = 2 }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    internal class MMDeviceEnumeratorComObject { }

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceEnumerator
    {
        int EnumAudioEndpoints(AudioDataFlow dataFlow, int stateMask, out IntPtr devices);
        int GetDefaultAudioEndpoint(AudioDataFlow dataFlow, AudioRenderRole role, out IMMDevice device);
        int GetDevice(string id, out IMMDevice device);
        int RegisterEndpointNotificationCallback(IntPtr client);
        int UnregisterEndpointNotificationCallback(IntPtr client);
    }

    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDevice
    {
        int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, out IntPtr ppInterface);
        int OpenPropertyStore(int stgmAccess, out IntPtr ppProperties);
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
        int GetState(out int pdwState);
    }

    public static class AudioEndpoints
    {
        public static string GetDefaultRenderId(int role)
        {
            IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
            IMMDevice device = null;
            int hr = enumerator.GetDefaultAudioEndpoint(AudioDataFlow.eRender, (AudioRenderRole)role, out device);
            if (hr != 0 || device == null) { return null; }
            string id;
            hr = device.GetId(out id);
            if (hr != 0) { return null; }
            return id;
        }
    }
}
'@

function Initialize-SSDeviceInterop {
    if ($script:SSDeviceInteropReady) { return $true }
    try {
        $existing = [System.Management.Automation.PSTypeName]'SunshineSetup.Devices.AudioEndpoints'
        if (-not $existing.Type) {
            Add-Type -TypeDefinition $script:SSDeviceInteropSource -Language CSharp -ErrorAction Stop
        }
        $script:SSDeviceInteropReady = $true
        return $true
    } catch {
        Write-SSLog $null 'debug' ('audio interop unavailable: ' + (Format-SSException $_))
        return $false
    }
}

<#
.SYNOPSIS
    Returns all render endpoints from the MMDevices registry.

.DESCRIPTION
    Objects: Guid, Id (endpoint id), Name (friendly name), Description,
    State (raw), Active (bool). Returns an empty array when no audio stack
    is present.
#>
function Get-SSAudioRenderDevices {
    $devices = New-Object System.Collections.ArrayList
    $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'

    try {
        if (-not (Test-Path -LiteralPath $root)) { return @() }

        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            try {
                $guid = [string]$key.PSChildName
                if ([string]::IsNullOrWhiteSpace($guid)) { continue }

                $state = 0
                try {
                    $stateValue = Get-ItemProperty -LiteralPath $key.PSPath -Name 'DeviceState' -ErrorAction Stop
                    $state = [int]$stateValue.DeviceState
                } catch {
                    $state = 0
                }

                $name = $null
                $description = $null
                $propertiesPath = Join-Path $key.PSPath 'Properties'
                if (Test-Path -LiteralPath $propertiesPath) {
                    try {
                        $properties = Get-ItemProperty -LiteralPath $propertiesPath -ErrorAction Stop
                        $name = [string]$properties.'{a45c254e-df1c-4efd-8020-67d146a850e0},2'
                        $description = [string]$properties.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'
                    } catch {
                        $name = $null
                    }
                }

                if ([string]::IsNullOrWhiteSpace($name)) { continue }

                [void]$devices.Add([pscustomobject]@{
                    Guid        = $guid
                    Id          = '{0.0.0.00000000}.' + $guid
                    Name        = $name.Trim()
                    Description = ([string]$description).Trim()
                    State       = $state
                    Active      = (($state -band 1) -eq 1)
                })
            } catch {
                # Skip a single broken endpoint.
            }
        }
    } catch {
        return @()
    }

    return @($devices)
}

<#
.SYNOPSIS
    Returns the current default render endpoint id for a role (0/1/2),
    or $null when the audio stack is unavailable.
#>
function Get-SSAudioDefaultRenderId {
    param([Parameter(Position = 0)][int] $Role = 0)

    if (-not (Initialize-SSDeviceInterop)) {
        # Fallback: read the per-user default endpoint registry hint.
        try {
            $hint = Get-SSRegistryValue 'HKCU:\Software\Microsoft\Multimedia\Audio' 'DefaultEndpoint'
            if (-not [string]::IsNullOrWhiteSpace([string]$hint)) { return [string]$hint }
        } catch { }
        return $null
    }

    try {
        return [SunshineSetup.Devices.AudioEndpoints]::GetDefaultRenderId($Role)
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Returns a render device object for an endpoint id, or $null.
#>
function Get-SSAudioDeviceById {
    param([Parameter(Position = 0)][string] $Id)

    try {
        if ([string]::IsNullOrWhiteSpace($Id)) { return $null }
        foreach ($device in @(Get-SSAudioRenderDevices)) {
            if ($device.Id -ieq $Id) { return $device }
        }
        return $null
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Returns the current default render device object, or $null.
#>
function Get-SSAudioDefaultDevice {
    param([Parameter(Position = 0)][int] $Role = 0)

    try {
        $id = Get-SSAudioDefaultRenderId $Role
        return (Get-SSAudioDeviceById $id)
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Finds active render devices whose friendly name matches a regex.
#>
function Find-SSAudioDevice {
    param(
        [Parameter(Position = 0)][string] $NamePattern,
        [switch] $IncludeInactive
    )

    $found = New-Object System.Collections.ArrayList
    try {
        foreach ($device in @(Get-SSAudioRenderDevices)) {
            if ((-not $IncludeInactive) -and (-not $device.Active)) { continue }
            if ($device.Name -match $NamePattern) { [void]$found.Add($device) }
        }
    } catch {
        return @()
    }
    return @($found)
}

<#
.SYNOPSIS
    Picks the physical output device for the Voicemeeter A1/B1 output.

.DESCRIPTION
    Uses the current default render device when it is a real (non virtual)
    endpoint. Otherwise picks the first active device that is not VB-Audio,
    Voicemeeter, Steam Streaming or a CABLE endpoint.
#>
function Resolve-SSPhysicalOutputDevice {
    param([string] $ExcludePattern = '')

    try {
        if ([string]::IsNullOrWhiteSpace($ExcludePattern)) { $ExcludePattern = $script:SSAudioExcludePattern }

        $default = Get-SSAudioDefaultDevice 0
        if ($default -and ($default.Name -notmatch $ExcludePattern)) { return $default }

        $candidates = New-Object System.Collections.ArrayList
        foreach ($device in @(Get-SSAudioRenderDevices)) {
            if (-not $device.Active) { continue }
            if ($device.Name -match $ExcludePattern) { continue }
            if ([string]::IsNullOrWhiteSpace($device.Name)) { continue }
            [void]$candidates.Add($device)
        }

        if ($candidates.Count -eq 0) { return $null }
        $sorted = @($candidates | Sort-Object -Property Name)
        return $sorted[0]
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Builds the display name Sunshine uses for a render endpoint
    ("FriendlyName (DeviceDescription)").
#>
function Get-SSAudioDeviceDisplayName {
    param([Parameter(Position = 0)] $Device)

    try {
        if ($null -eq $Device) { return '' }
        $name = [string]$Device.Name
        $description = [string]$Device.Description
        if (-not [string]::IsNullOrWhiteSpace($description) -and $description -ine $name) {
            return $name + ' (' + $description + ')'
        }
        return $name
    } catch {
        return ''
    }
}

# ---------------------------------------------------------------------------
# Endpoint peak meter (IAudioMeterInformation), used for the audible A1 test
# ---------------------------------------------------------------------------

$script:SSMeterInteropSource = @'
using System;
using System.Runtime.InteropServices;

namespace SunshineSetup.Meter
{
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    internal class MeterDeviceEnumerator { }

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceEnumeratorMeter
    {
        int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDeviceMeter device);
        int GetDevice(string id, out IMMDeviceMeter device);
        int RegisterEndpointNotificationCallback(IntPtr client);
        int UnregisterEndpointNotificationCallback(IntPtr client);
    }

    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceMeter
    {
        int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, out IntPtr ppInterface);
        int OpenPropertyStore(int stgmAccess, out IntPtr ppProperties);
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
        int GetState(out int pdwState);
    }

    [Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IAudioMeterInformation
    {
        int GetPeakValue(out float pfPeak);
        int GetMeteringChannelCount(out int pnChannelCount);
        int GetChannelsPeakValues(int u32ChannelCount, [Out] float[] afPeakValues);
        int QueryHardwareSupport(out int pdwHardwareSupportMask);
    }

    public static class AudioMeter
    {
        public static float GetPeak(string deviceId)
        {
            IMMDeviceEnumeratorMeter enumerator = (IMMDeviceEnumeratorMeter)(new MeterDeviceEnumerator());
            IMMDeviceMeter device = null;
            int hr = enumerator.GetDevice(deviceId, out device);
            if (hr != 0 || device == null) { return -1f; }

            Guid iid = typeof(IAudioMeterInformation).GUID;
            IntPtr pointer;
            hr = device.Activate(ref iid, 1, IntPtr.Zero, out pointer);
            if (hr != 0 || pointer == IntPtr.Zero) { return -1f; }

            try
            {
                IAudioMeterInformation meter = (IAudioMeterInformation)Marshal.GetObjectForIUnknown(pointer);
                float peak;
                hr = meter.GetPeakValue(out peak);
                if (hr != 0) { return -1f; }
                return peak;
            }
            finally
            {
                Marshal.Release(pointer);
            }
        }
    }
}
'@

$script:SSMeterInteropReady = $false

function Initialize-SSAudioMeterInterop {
    try {
        if ($script:SSMeterInteropReady) { return $true }
        $existing = [System.Management.Automation.PSTypeName]'SunshineSetup.Meter.AudioMeter'
        if (-not $existing.Type) {
            Add-Type -TypeDefinition $script:SSMeterInteropSource -Language CSharp -ErrorAction Stop
        }
        $script:SSMeterInteropReady = $true
        return $true
    } catch {
        Write-SSLog $null 'debug' ('audio meter interop unavailable: ' + (Format-SSException $_))
        return $false
    }
}

<#
.SYNOPSIS
    Returns the current peak (0..1) of a render endpoint, or -1 when the
    meter is unavailable.
#>
function Get-SSAudioEndpointPeak {
    param([Parameter(Position = 0)][string] $DeviceId)

    try {
        if ([string]::IsNullOrWhiteSpace($DeviceId)) { return -1.0 }
        if (-not (Initialize-SSAudioMeterInterop)) { return -1.0 }
        return [double][SunshineSetup.Meter.AudioMeter]::GetPeak($DeviceId)
    } catch {
        return -1.0
    }
}
