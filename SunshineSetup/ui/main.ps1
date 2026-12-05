# =====================================================================
#  ui\main.ps1  -  WinForms UI for the Sunshine setup wizard
#
#  Called from SunshineSetup.ps1 (dot-sourced) and started with:
#      Show-SetupWizard -Ctx $Ctx
#
#  Notes:
#   * pure ASCII source (Windows PowerShell 5.1 reads BOM-less files as ANSI)
#   * every visible text comes from i18n\<lang>.json via Get-SetupUiText
#   * steps always run inside a separate runspace; events come back through
#     a synchronized queue and are collected by a WinForms timer
#   * all custom surfaces are owner-drawn with GDI+ (no themes, no DLLs)
# =====================================================================

$script:SetupUi = $null

# ---------------------------------------------------------------------
#  Worker script: runs exactly ONE step action inside its own runspace.
#  No control is ever touched from here - everything is queued.
# ---------------------------------------------------------------------
$script:SetupUiJobSource = @'
param(
    [string]$StepPath,
    [string]$CommonPath,
    [string]$StepId,
    [string]$Action,
    [string]$Root,
    [string]$Language,
    [string]$LogFile,
    [string]$DownloadDir,
    [string]$WorkDir,
    $Options,
    $PriorSteps,
    $OutQueue,
    [int]$Index,
    [int]$Total
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

function Send-JobEvent {
    param([string]$Kind, $Data)
    try {
        $msg = @{}
        $msg['Kind'] = $Kind
        if ($null -ne $Data -and $Data -is [hashtable]) {
            foreach ($key in @($Data.Keys)) { $msg[[string]$key] = $Data[$key] }
        }
        $OutQueue.Enqueue($msg)
    } catch { }
}

function Convert-JobText {
    param($Value)
    try {
        if ($null -eq $Value) { return '' }
        return ([string]$Value)
    } catch { return '' }
}

function Convert-JobItems {
    param($Value)
    $list = New-Object System.Collections.ArrayList
    try {
        if ($null -ne $Value) {
            foreach ($entry in @($Value)) {
                if ($null -eq $entry) { continue }
                if ($entry -is [string]) { [void]$list.Add([string]$entry); continue }
                $item = @{ Ok = $false; Key = ''; Detail = '' }
                if ($entry -is [hashtable]) {
                    if ($entry.ContainsKey('Ok')) { $item['Ok'] = [bool]$entry['Ok'] }
                    if ($entry.ContainsKey('Key')) { $item['Key'] = Convert-JobText $entry['Key'] }
                    if ($entry.ContainsKey('Detail')) { $item['Detail'] = Convert-JobText $entry['Detail'] }
                } else {
                    try { $item['Ok'] = [bool]$entry.Ok } catch { }
                    try { $item['Key'] = Convert-JobText $entry.Key } catch { }
                    try { $item['Detail'] = Convert-JobText $entry.Detail } catch { }
                }
                [void]$list.Add($item)
            }
        }
    } catch { }
    return @($list)
}

function Convert-JobResult {
    param($Payload, [string]$Action)
    $ok = $false
    $code = ''
    $detail = ''
    $items = @()
    if ($null -ne $Payload) {
        if ($Payload -is [hashtable]) {
            if ($Payload.ContainsKey('Ok')) { try { $ok = [bool]$Payload['Ok'] } catch { } }
            if ($Payload.ContainsKey('Code')) { $code = Convert-JobText $Payload['Code'] }
            if ($Payload.ContainsKey('Detail')) { $detail = Convert-JobText $Payload['Detail'] }
            if ($Payload.ContainsKey('Items')) { $items = Convert-JobItems $Payload['Items'] }
        } else {
            try { $ok = [bool]$Payload.Ok } catch { }
            try { $code = Convert-JobText $Payload.Code } catch { }
            try { $detail = Convert-JobText $Payload.Detail } catch { }
            try { if ($null -ne $Payload.Items) { $items = Convert-JobItems $Payload.Items } } catch { }
        }
    }
    $code = $code.Trim()
    if ($Action -eq 'undo') {
        if (-not $code) {
            if ($ok) { $code = 'already' } else { $code = 'failed' }
        }
        return @{ Ok = $ok; Code = $code; Detail = $detail; Items = $items }
    }
    if (-not $code) {
        if ($ok) { $code = 'installed' } else { $code = 'failed' }
    }
    if ($ok -and $code -eq 'failed') { $code = 'installed' }
    if (-not $ok -and $code -eq 'already') { $code = 'failed' }
    return @{ Ok = $ok; Code = $code; Detail = $detail; Items = $items }
}

$ctx = @{
    Root        = $Root
    Language    = $Language
    LogFile     = $LogFile
    DownloadDir = $DownloadDir
    WorkDir     = $WorkDir
    Options     = $(if ($null -ne $Options) { $Options } else { @{} })
    Steps       = $(if ($null -ne $PriorSteps) { $PriorSteps } else { @{} })
    Log         = $null
    Progress    = $null
}

$ctx['Log'] = {
    param($level, $text)
    Send-JobEvent 'log' @{ Level = (Convert-JobText $level); Text = (Convert-JobText $text); StepId = $StepId }
}

$ctx['Progress'] = {
    param($percent, $text)
    $pct = 0.0
    try { $pct = [double]$percent } catch { $pct = 0.0 }
    if ($pct -lt 0) { $pct = 0 }
    if ($pct -gt 100) { $pct = 100 }
    $overall = $pct
    if ($Total -gt 0) { $overall = ((($Index + ($pct / 100.0)) / [double]$Total) * 100.0) }
    Send-JobEvent 'progress' @{ Percent = [double]$overall; StepPercent = [double]$pct; Text = (Convert-JobText $text); StepId = $StepId }
}

try {
    if ($CommonPath -and (Test-Path -LiteralPath $CommonPath)) {
        try {
            . $CommonPath
        } catch {
            Send-JobEvent 'log' @{ Level = 'warn'; Text = ('lib\common.ps1: ' + (Convert-JobText $_.Exception.Message)); StepId = $StepId }
        }
    }

    if (-not $StepPath -or -not (Test-Path -LiteralPath $StepPath)) {
        Send-JobEvent 'done' @{
            Ok = $false; Code = 'failed'
            Detail = ('Step module not found: ' + (Convert-JobText $StepPath))
            Items = @(); Action = $Action; StepId = $StepId
        }
        return
    }

    . $StepPath

    if ($Action -eq 'test') {
        $status = 'missing'
        $stateDetail = ''
        if (-not (Get-Command -Name 'Test-StepState' -CommandType Function -ErrorAction SilentlyContinue)) {
            throw 'Test-StepState is not defined in the step module'
        }
        $payload = Test-StepState -Ctx $ctx
        if ($null -ne $payload) {
            if ($payload -is [hashtable]) {
                if ($payload.ContainsKey('Status')) { $status = Convert-JobText $payload['Status'] }
                if ($payload.ContainsKey('Detail')) { $stateDetail = Convert-JobText $payload['Detail'] }
            } else {
                try { $status = Convert-JobText $payload.Status } catch { }
                try { $stateDetail = Convert-JobText $payload.Detail } catch { }
            }
        }
        $status = $status.Trim().ToLowerInvariant()
        if ($status -ne 'ok' -and $status -ne 'partial' -and $status -ne 'missing') { $status = 'missing' }
        Send-JobEvent 'done' @{
            Ok = ($status -eq 'ok'); Code = ''; Detail = $stateDetail; Items = @()
            Action = 'test'; StepId = $StepId
            State = @{ Status = $status; Detail = $stateDetail }
        }
        return
    }

    if ($Action -eq 'undo') {
        if (-not (Get-Command -Name 'Undo-Step' -CommandType Function -ErrorAction SilentlyContinue)) {
            Send-JobEvent 'done' @{
                Ok = $false; Code = 'skipped'
                Detail = 'Undo-Step is not supported by this step'
                Items = @(); Action = 'undo'; StepId = $StepId; Unsupported = $true
            }
            return
        }
        $payload = Undo-Step -Ctx $ctx
        $res = Convert-JobResult $payload 'undo'
        Send-JobEvent 'done' @{
            Ok = $res['Ok']; Code = $res['Code']; Detail = $res['Detail']; Items = $res['Items']
            Action = 'undo'; StepId = $StepId
        }
        return
    }

    if (-not (Get-Command -Name 'Invoke-Step' -CommandType Function -ErrorAction SilentlyContinue)) {
        throw 'Invoke-Step is not defined in the step module'
    }
    $payload = Invoke-Step -Ctx $ctx
    $res = Convert-JobResult $payload 'run'
    Send-JobEvent 'done' @{
        Ok = $res['Ok']; Code = $res['Code']; Detail = $res['Detail']; Items = $res['Items']
        Action = 'run'; StepId = $StepId
    }
} catch {
    $message = Convert-JobText $_.Exception.Message
    Send-JobEvent 'done' @{
        Ok = $false; Code = 'failed'; Detail = $message; Items = @()
        Action = $Action; StepId = $StepId
    }
}
'@

# ---------------------------------------------------------------------
#  i18n
# ---------------------------------------------------------------------
function Read-SetupUiStrings {
    param([string]$Root, [string]$Lang)

    $table = @{}
    $folder = Join-Path $Root 'i18n'
    $candidates = @($Lang)
    foreach ($extra in @('de', 'en')) {
        if ($candidates -notcontains $extra) { $candidates += $extra }
    }
    foreach ($candidate in $candidates) {
        $path = Join-Path $folder ($candidate + '.json')
        try {
            if (-not (Test-Path -LiteralPath $path)) { continue }
            $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            if (-not $raw) { continue }
            $obj = $raw | ConvertFrom-Json
            if ($null -eq $obj) { continue }
            foreach ($prop in $obj.PSObject.Properties) {
                if (-not $table.ContainsKey($prop.Name)) { $table[$prop.Name] = [string]$prop.Value }
            }
        } catch { }
    }
    return $table
}

function Get-SetupUiText {
    param([string]$Key, [object[]]$FormatArgs)

    $text = $null
    try {
        if ($script:SetupUi -and $script:SetupUi.ContainsKey('Strs') -and $script:SetupUi.Strs) {
            if ($script:SetupUi.Strs.ContainsKey($Key)) { $text = [string]$script:SetupUi.Strs[$Key] }
        }
    } catch { }
    if ($null -eq $text) { return $Key }
    if ($FormatArgs -and $FormatArgs.Count -gt 0) {
        try { return ($text -f $FormatArgs) } catch { return $text }
    }
    return $text
}

function T {
    param([string]$Key, [object[]]$FormatArgs)

    # short alias used in the i18n convention: T('key') falls back to the key
    return (Get-SetupUiText -Key $Key -FormatArgs $FormatArgs)
}

# ---------------------------------------------------------------------
#  drawing helpers (pure GDI+)
# ---------------------------------------------------------------------
function Enable-SetupUiFlickerFree {
    param($Control)

    if (-not $Control) { return }
    try {
        $flags = [int][System.Windows.Forms.ControlStyles]::OptimizedDoubleBuffer
        $flags = $flags -bor [int][System.Windows.Forms.ControlStyles]::AllPaintingInWmPaint
        $method = [System.Windows.Forms.Control].GetMethod('SetStyle', [System.Reflection.BindingFlags]'Instance,NonPublic')
        if ($method) { [void]$method.Invoke($Control, @([System.Windows.Forms.ControlStyles]$flags, $true)) }
    } catch { }
}

function Set-SetupUiDarkTitleBar {
    param($Form)

    if (-not $Form) { return }
    try {
        if (-not ('SunshineUiNative' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class SunshineUiNative {
    [DllImport("dwmapi.dll", PreserveSig = true)]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
}
"@
        }
        $value = 1
        $size = [System.Runtime.InteropServices.Marshal]::SizeOf($value)
        $result = [SunshineUiNative]::DwmSetWindowAttribute($Form.Handle, 20, [ref]$value, $size)
        if ($result -ne 0) {
            [void][SunshineUiNative]::DwmSetWindowAttribute($Form.Handle, 19, [ref]$value, $size)
        }
    } catch { }
}

function New-SetupUiRoundPath {
    param([single]$X, [single]$Y, [single]$Width, [single]$Height, [single]$Radius)

    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    if ($Width -le 0 -or $Height -le 0) { return $path }
    $r = $Radius
    if ($r -lt 0) { $r = 0 }
    $limit = [Math]::Min($Width / 2.0, $Height / 2.0)
    if ($r -gt $limit) { $r = [single]$limit }
    if ($r -lt 0.5) {
        $path.AddRectangle((New-Object System.Drawing.RectangleF($X, $Y, $Width, $Height)))
        return $path
    }
    $d = $r * 2.0
    $path.AddArc($X, $Y, $d, $d, 180, 90)
    $path.AddArc(($X + $Width - $d), $Y, $d, $d, 270, 90)
    $path.AddArc(($X + $Width - $d), ($Y + $Height - $d), $d, $d, 0, 90)
    $path.AddArc($X, ($Y + $Height - $d), $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

function Fill-SetupUiRoundRect {
    param($Graphics, $Brush, [single]$X, [single]$Y, [single]$Width, [single]$Height, [single]$Radius)

    if ($Width -le 0 -or $Height -le 0) { return }
    $path = New-SetupUiRoundPath $X $Y $Width $Height $Radius
    try { $Graphics.FillPath($Brush, $path) } finally { $path.Dispose() }
}

function Draw-SetupUiRoundRect {
    param($Graphics, $Pen, [single]$X, [single]$Y, [single]$Width, [single]$Height, [single]$Radius)

    if ($Width -le 0 -or $Height -le 0) { return }
    $path = New-SetupUiRoundPath $X $Y $Width $Height $Radius
    try { $Graphics.DrawPath($Pen, $path) } finally { $path.Dispose() }
}

function Get-SetupUiMix {
    param($Fore, $Back, [double]$Ratio)

    try {
        if ($Ratio -lt 0) { $Ratio = 0 }
        if ($Ratio -gt 1) { $Ratio = 1 }
        $r = [int][Math]::Round($Back.R + (($Fore.R - $Back.R) * $Ratio))
        $g = [int][Math]::Round($Back.G + (($Fore.G - $Back.G) * $Ratio))
        $b = [int][Math]::Round($Back.B + (($Fore.B - $Back.B) * $Ratio))
        return [System.Drawing.Color]::FromArgb($r, $g, $b)
    } catch {
        return $Back
    }
}

# ---------------------------------------------------------------------
#  fonts
# ---------------------------------------------------------------------
function Get-SetupUiFontFamily {
    param([string]$Preferred, [string[]]$Fallbacks)

    $ui = $script:SetupUi
    if (-not $ui) { return $Preferred }
    $cacheKey = 'fam:' + $Preferred
    try {
        if ($ui.FontFamilies.ContainsKey($cacheKey)) { return $ui.FontFamilies[$cacheKey] }
    } catch { }

    $chosen = ''
    try {
        if (-not $ui.FontFamilySet) {
            $set = @{}
            foreach ($family in [System.Drawing.FontFamily]::Families) { $set[[string]$family.Name] = $true }
            $ui.FontFamilySet = $set
        }
        $wanted = @($Preferred)
        foreach ($name in @($Fallbacks)) { if ($name) { $wanted += $name } }
        foreach ($name in $wanted) {
            if ($name -and $ui.FontFamilySet.ContainsKey($name)) { $chosen = $name; break }
        }
    } catch { }
    if (-not $chosen) { $chosen = 'Tahoma' }
    try { $ui.FontFamilies[$cacheKey] = $chosen } catch { }
    return $chosen
}

function New-SetupUiFace {
    param([string]$Family, [double]$Size, [System.Drawing.FontStyle]$Style)

    try {
        return (New-Object -TypeName System.Drawing.Font -ArgumentList @($Family, [single]$Size, $Style, [System.Drawing.GraphicsUnit]::Point))
    } catch {
        try { return (New-Object -TypeName System.Drawing.Font -ArgumentList @('Tahoma', [single]$Size, $Style, [System.Drawing.GraphicsUnit]::Point)) } catch { return $null }
    }
}

function Get-SetupUiFont {
    param([string]$Key)

    $ui = $script:SetupUi
    if (-not $ui) { return $null }
    if ($ui.Fonts.ContainsKey($Key)) { return $ui.Fonts[$Key] }

    $bodyFamily = Get-SetupUiFontFamily 'Segoe UI Variable Text' @('Segoe UI', 'Tahoma')
    $semiFamily = Get-SetupUiFontFamily 'Segoe UI Semibold' @('Segoe UI', 'Tahoma')

    $font = $null
    switch ($Key) {
        'Hero' {
            $style = [System.Drawing.FontStyle]::Bold
            if ($semiFamily -eq 'Segoe UI Semibold') { $style = [System.Drawing.FontStyle]::Regular }
            $font = New-SetupUiFace $semiFamily 17.5 $style
        }
        'Title' {
            $style = [System.Drawing.FontStyle]::Bold
            if ($semiFamily -eq 'Segoe UI Semibold') { $style = [System.Drawing.FontStyle]::Regular }
            $font = New-SetupUiFace $semiFamily 15 $style
        }
        'StepTitle' {
            $style = [System.Drawing.FontStyle]::Bold
            if ($semiFamily -eq 'Segoe UI Semibold') { $style = [System.Drawing.FontStyle]::Regular }
            $font = New-SetupUiFace $semiFamily 10.5 $style
        }
        'Strong' {
            $style = [System.Drawing.FontStyle]::Bold
            if ($semiFamily -eq 'Segoe UI Semibold') { $style = [System.Drawing.FontStyle]::Regular }
            $font = New-SetupUiFace $semiFamily 9.5 $style
        }
        'SmallBold' {
            $style = [System.Drawing.FontStyle]::Bold
            if ($semiFamily -eq 'Segoe UI Semibold') { $style = [System.Drawing.FontStyle]::Regular }
            $font = New-SetupUiFace $semiFamily 8.5 $style
        }
        'Badge' {
            $style = [System.Drawing.FontStyle]::Bold
            if ($semiFamily -eq 'Segoe UI Semibold') { $style = [System.Drawing.FontStyle]::Regular }
            $font = New-SetupUiFace $semiFamily 9.5 $style
        }
        'Button' {
            $style = [System.Drawing.FontStyle]::Bold
            if ($semiFamily -eq 'Segoe UI Semibold') { $style = [System.Drawing.FontStyle]::Regular }
            $font = New-SetupUiFace $semiFamily 9.5 $style
        }
        'Body'  { $font = New-SetupUiFace $bodyFamily 9.5 ([System.Drawing.FontStyle]::Regular) }
        'Small' { $font = New-SetupUiFace $bodyFamily 8.5 ([System.Drawing.FontStyle]::Regular) }
        'Log'   { $font = New-SetupUiFace 'Consolas' 8.5 ([System.Drawing.FontStyle]::Regular) }
        default { $font = New-SetupUiFace $bodyFamily 9.5 ([System.Drawing.FontStyle]::Regular) }
    }
    if ($null -eq $font) { $font = New-SetupUiFace 'Tahoma' 9 ([System.Drawing.FontStyle]::Regular) }
    $ui.Fonts[$Key] = $font
    return $font
}

function Get-SetupUiStatusColor {
    param([string]$Status)

    $ui = $script:SetupUi
    if (-not $ui) { return [System.Drawing.Color]::Gray }
    $colors = $ui.Colors
    switch ($Status) {
        'running' { return $colors.Warn }
        'done'    { return $colors.Ok }
        'failed'  { return $colors.Fail }
        'warn'    { return $colors.Warn }
        default   { return $colors.Idle }
    }
}

# ---------------------------------------------------------------------
#  log / status / progress
# ---------------------------------------------------------------------
function Add-SetupUiLog {
    param([string]$Level, [string]$Text, [string]$StepId)

    $ui = $script:SetupUi
    if (-not $ui) { return }
    if ($null -eq $Text) { $Text = '' }
    if ($null -eq $Level) { $Level = 'info' }

    $line = '[' + (Get-Date).ToString('HH:mm:ss') + '] '
    if ($StepId) { $line = $line + '[' + $StepId + '] ' }
    $line = $line + $Text

    try {
        if ($ui.Ctx -and $ui.Ctx.LogFile) {
            [System.IO.File]::AppendAllText([string]$ui.Ctx.LogFile, $line + "`r`n", $ui.Utf8)
        }
    } catch { }

    $box = $null
    if ($ui.Controls.ContainsKey('Log')) { $box = $ui.Controls['Log'] }
    if (-not $box) { return }
    try {
        $color = $ui.Colors.LogInk
        if ($Level -eq 'warn') { $color = $ui.Colors.LogWarn }
        elseif ($Level -eq 'error') { $color = $ui.Colors.LogError }
        elseif ($Level -eq 'ok') { $color = $ui.Colors.LogOk }

        if ($box.TextLength -gt 300000) { $box.Clear() }
        $box.SelectionStart = $box.TextLength
        $box.SelectionLength = 0
        $box.SelectionColor = $color
        $box.AppendText($line + "`r`n")
        $box.SelectionStart = $box.TextLength
        $box.ScrollToCaret()
    } catch { }
}

function Set-SetupUiStatus {
    param([string]$Text)

    $ui = $script:SetupUi
    if (-not $ui) { return }
    if ($ui.Controls.ContainsKey('Status') -and $ui.Controls['Status']) {
        $ui.Controls['Status'].Text = [string]$Text
    }
}

function Set-SetupUiProgress {
    param([int]$Value)

    $ui = $script:SetupUi
    if (-not $ui) { return }
    $bar = $null
    if ($ui.Controls.ContainsKey('Progress')) { $bar = $ui.Controls['Progress'] }
    if (-not $bar) { return }
    $v = $Value
    if ($v -lt 0) { $v = 0 }
    if ($v -gt 100) { $v = 100 }
    try {
        if (-not $bar.Tag) { $bar.Tag = @{ Value = 0 } }
        $bar.Tag['Value'] = $v
        $bar.Invalidate()
    } catch { }
}

function Update-SetupUiStepList {
    $ui = $script:SetupUi
    if (-not $ui) { return }
    if ($ui.Controls.ContainsKey('StepList') -and $ui.Controls['StepList']) {
        try { $ui.Controls['StepList'].Invalidate() } catch { }
    }
}

function Read-SetupUiQueue {
    $items = New-Object System.Collections.ArrayList
    $ui = $script:SetupUi
    if (-not $ui) { return $items }
    $queue = $ui.Queue
    if ($null -eq $queue) { return $items }
    try {
        [System.Threading.Monitor]::Enter($queue.SyncRoot)
        try {
            while ($queue.Count -gt 0) { [void]$items.Add($queue.Dequeue()) }
        } finally {
            [System.Threading.Monitor]::Exit($queue.SyncRoot)
        }
    } catch { }
    return ,$items
}

function Get-SetupUiStepById {
    param([string]$Id)

    $ui = $script:SetupUi
    if (-not $ui -or -not $Id) { return $null }
    foreach ($step in $ui.Steps) {
        if ($step.Id -eq $Id) { return $step }
    }
    return $null
}

function Get-SetupUiStepTitle {
    param($Step)

    if ($null -eq $Step) { return '' }
    $key = ''
    try { $key = [string]$Step.TitleKey } catch { }
    if (-not $key) { $key = 'step.' + $Step.Id + '.title' }
    $fallback = 'step.' + $Step.Id + '.title'
    $text = Get-SetupUiText $key
    if ($text -eq $key -and $key -ne $fallback) { $text = Get-SetupUiText $fallback }
    if ($text -eq $fallback) { return [string]$Step.Id }
    return $text
}

function Get-SetupUiStepDesc {
    param($Step)

    if ($null -eq $Step) { return '' }
    $key = ''
    try { $key = [string]$Step.DescKey } catch { }
    if (-not $key) { $key = 'step.' + $Step.Id + '.desc' }
    $fallback = 'step.' + $Step.Id + '.desc'
    $text = Get-SetupUiText $key
    if ($text -eq $key -and $key -ne $fallback) { $text = Get-SetupUiText $fallback }
    if ($text -eq $fallback) { return '' }
    return $text
}

function Get-SetupUiResultText {
    param([string]$StepId, [string]$Code)

    if (-not $Code) { return '' }
    $key = 'step.' + $StepId + '.result.' + $Code
    $text = Get-SetupUiText $key
    if ($text -eq $key) { return $Code }
    return $text
}

function Get-SetupUiStepStateText {
    param($Step)

    if ($null -eq $Step) { return '' }
    $text = ''
    if ($Step.HasResult -and $Step.Code) {
        $text = Get-SetupUiResultText $Step.Id ([string]$Step.Code)
    } else {
        switch ($Step.Status) {
            'running' { $text = Get-SetupUiText 'ui.state.running' }
            'done'    { $text = Get-SetupUiText 'ui.state.done' }
            'failed'  { $text = Get-SetupUiText 'ui.state.failed' }
            'warn'    { $text = Get-SetupUiText 'ui.state.warn' }
            default   { $text = Get-SetupUiText 'ui.state.open' }
        }
    }
    if ($Step.Optional) { $text = $text + ' - ' + (Get-SetupUiText 'ui.state.optional') }
    return $text
}

function Get-SetupUiVerifyLabel {
    param([string]$Key)

    if (-not $Key) { return '' }
    $id = $Key
    if ($id -notlike 'verify.*') {
        $alias = @{
            'port' = 'ports'; 'ports' = 'ports'
            'virtual_sink' = 'virtualSink'; 'virtualsink' = 'virtualSink'
            'default_device' = 'defaultDevice'; 'defaultdevice' = 'defaultDevice'
            'app' = 'apps'; 'appcount' = 'apps'
        }
        $lower = $id.ToLowerInvariant()
        if ($alias.ContainsKey($lower)) { $id = 'verify.' + $alias[$lower] }
        else { $id = 'verify.' + $id }
    }
    $text = Get-SetupUiText $id
    if ($text -eq $id) { return $Key }
    return $text
}

function Test-SetupUiAdmin {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Handle-SetupUiError {
    param($Record)

    $text = ''
    try {
        if ($Record -is [System.Management.Automation.ErrorRecord]) {
            $text = $Record.Exception.Message
        } else {
            $text = [string]$Record
        }
    } catch { }
    $message = Get-SetupUiText 'ui.error.unexpected' @($text)
    Add-SetupUiLog 'error' $message ''
    Set-SetupUiStatus $message
}

# ---------------------------------------------------------------------
#  audio devices (physical render endpoints)
# ---------------------------------------------------------------------
function Get-SetupUiDevices {
    $ui = $script:SetupUi
    if (-not $ui) { return @() }
    if ($null -ne $ui.Devices) { return @($ui.Devices) }

    $names = New-Object System.Collections.ArrayList
    $ids = @{}
    try {
        $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
        if (Test-Path -LiteralPath $root) {
            foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
                # only active endpoints (DeviceState = 1)
                $state = $null
                try {
                    $state = [int](Get-ItemProperty -LiteralPath $key.PSPath -Name 'DeviceState' -ErrorAction Stop).DeviceState
                } catch { continue }
                if ($state -ne 1) { continue }

                # same display name as the backend (Get-SSAudioDeviceDisplayName):
                # friendly name plus the adapter description in parentheses
                $name = ''
                $description = ''
                try {
                    $propsPath = $key.PSPath + '\Properties'
                    $props = Get-ItemProperty -LiteralPath $propsPath -ErrorAction Stop
                    $name = ([string]$props.'{a45c254e-df1c-4efd-8020-67d146a850e0},2').Trim()
                    $description = ([string]$props.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6').Trim()
                } catch { }
                if (-not $name) { continue }
                $display = $name
                if ($description -and $description -ine $name) { $display = $name + ' (' + $description + ')' }

                if ($display -match 'VB-Audio|Voicemeeter|Steam Streaming|CABLE') { continue }
                if (-not $names.Contains($display)) {
                    [void]$names.Add($display)
                    try { $ids[$display] = '{0.0.0.00000000}.' + [string]$key.PSChildName } catch { }
                }
            }
        }
    } catch { }

    if ($names.Count -eq 0) {
        try {
            foreach ($dev in @(Get-CimInstance -ClassName Win32_SoundDevice -ErrorAction Stop)) {
                $name = ''
                try { $name = [string]$dev.Name } catch { }
                if (-not $name) { continue }
                if ($name -match 'VB-Audio|Voicemeeter|Steam Streaming|CABLE') { continue }
                if (-not $names.Contains($name)) { [void]$names.Add($name) }
            }
        } catch { }
    }

    $sorted = @($names | Sort-Object)
    $ui.Devices = $sorted
    $ui.DeviceIds = $ids
    return $sorted
}

function Get-SetupUiExistingAppCount {
    try {
        $path = 'C:\Program Files\Sunshine\config\apps.json'
        if (-not (Test-Path -LiteralPath $path)) { return 0 }
        $raw = [System.IO.File]::ReadAllText($path)
        if (-not $raw) { return 0 }
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj) { return 0 }
        if ($null -eq $obj.apps) { return 0 }
        return @($obj.apps).Count
    } catch { return 0 }
}

# ---------------------------------------------------------------------
#  app templates (apps step)
# ---------------------------------------------------------------------
function Get-SetupUiAppTemplates {
    # "wait-all" has no own field in $ui.Apps, so it is carried inverted in
    # AutoDetach: a launcher that must not be waited for is auto-detached.
    return @(
        @{ Name = 'Desktop'; Cmd = 'cmd /c start "" "explorer.exe"'; WaitAll = $false; RequiresFile = '' },
        @{ Name = 'Steam'; Cmd = 'C:\Program Files (x86)\Steam\steam.exe'; WaitAll = $true; RequiresFile = 'C:\Program Files (x86)\Steam\steam.exe' },
        @{ Name = 'Explorer'; Cmd = 'C:\Windows\explorer.exe'; WaitAll = $false; RequiresFile = '' }
    )
}

function Add-SetupUiAppTemplate {
    param($Template)

    $ui = $script:SetupUi
    if (-not $ui -or -not $Template) { return }
    $name = ''
    $cmd = ''
    $waitAll = $true
    try { $name = [string]$Template.Name } catch { }
    try { $cmd = [string]$Template.Cmd } catch { }
    try { $waitAll = [bool]$Template.WaitAll } catch { }
    if (-not $name) { return }
    $autoDetach = (-not $waitAll)

    $existing = $null
    foreach ($entry in $ui.Apps) {
        if ([string]$entry.Name -ieq $name) { $existing = $entry; break }
    }
    if ($existing) {
        $existing.Path = $cmd
        $existing.AutoDetach = $autoDetach
    } else {
        [void]$ui.Apps.Add(@{ Name = $name; Path = $cmd; AutoDetach = $autoDetach })
    }
}

# ---------------------------------------------------------------------
#  context snapshots for the worker runspace
# ---------------------------------------------------------------------
function Get-SetupUiOptionsSnapshot {
    $ui = $script:SetupUi
    $options = @{}
    if (-not $ui) { return $options }

    $apps = @()
    foreach ($app in $ui.Apps) {
        $name = ''
        $path = ''
        $autoDetach = $false
        try { $name = [string]$app.Name } catch { }
        try { $path = [string]$app.Path } catch { }
        try { if ($null -ne $app.AutoDetach) { $autoDetach = [bool]$app.AutoDetach } } catch { }
        if (-not $name) { continue }
        $apps += @{ Name = $name; Path = $path; AutoDetach = $autoDetach }
    }
    $options['Apps'] = $apps

    $user = ''
    $pass = ''
    try { $user = [string]$ui.Credentials.Username } catch { }
    try { $pass = [string]$ui.Credentials.Password } catch { }
    $options['Credentials'] = @{ Username = $user; Password = $pass }

    $options['AudioDevice'] = $null
    $options['OutputDevice'] = $null
    if ($ui.SelectedDevice) {
        $name = [string]$ui.SelectedDevice
        $id = ''
        try { if ($ui.SelectedDeviceId) { $id = [string]$ui.SelectedDeviceId } } catch { }
        if (-not $id) {
            try {
                if ($ui.DeviceIds -and $ui.DeviceIds.ContainsKey($name)) { $id = [string]$ui.DeviceIds[$name] }
            } catch { }
        }
        # AudioDevice = display name (backend resolves it), OutputDevice = endpoint id.
        # Without an id (fallback list) the display name is passed in both fields.
        $options['AudioDevice'] = $name
        if ($id) { $options['OutputDevice'] = $id } else { $options['OutputDevice'] = $name }
    }
    return $options
}

function Get-SetupUiStepsSnapshot {
    $ui = $script:SetupUi
    $steps = @{}
    if (-not $ui) { return $steps }
    foreach ($key in @($ui.Results.Keys)) {
        $result = $ui.Results[$key]
        if ($null -eq $result) { continue }
        $steps[[string]$key] = @{
            Ok = [bool]$result.Ok
            Code = [string]$result.Code
            Detail = [string]$result.Detail
            Items = @($result.Items)
        }
    }
    return $steps
}

# ---------------------------------------------------------------------
#  worker lifecycle
# ---------------------------------------------------------------------
function Start-SetupUiJob {
    param([string]$StepId, [string]$Action, [int]$Index, [int]$Total)

    $ui = $script:SetupUi
    if (-not $ui) { return $false }
    if ($ui.Running) { return $false }
    $step = Get-SetupUiStepById $StepId
    if (-not $step) { return $false }

    $runspace = $null
    $shell = $null
    try {
        $queue = [System.Collections.Queue]::Synchronized((New-Object System.Collections.Queue))
        $ui.Queue = $queue

        $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $runspace.ApartmentState = [System.Threading.ApartmentState]::STA
        $runspace.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
        $runspace.Open()

        $shell = [System.Management.Automation.PowerShell]::Create()
        $shell.Runspace = $runspace

        [void]$shell.AddScript($script:SetupUiJobSource)
        [void]$shell.AddArgument([string]$step.File)
        [void]$shell.AddArgument([string]$ui.CommonPath)
        [void]$shell.AddArgument([string]$StepId)
        [void]$shell.AddArgument([string]$Action)
        [void]$shell.AddArgument([string]$ui.Root)
        [void]$shell.AddArgument([string]$ui.Lang)
        [void]$shell.AddArgument([string]$ui.Ctx.LogFile)
        [void]$shell.AddArgument([string]$ui.Ctx.DownloadDir)
        [void]$shell.AddArgument([string]$ui.Ctx.WorkDir)
        [void]$shell.AddArgument((Get-SetupUiOptionsSnapshot))
        [void]$shell.AddArgument((Get-SetupUiStepsSnapshot))
        [void]$shell.AddArgument($queue)
        [void]$shell.AddArgument([int]$Index)
        [void]$shell.AddArgument([int]$Total)

        $ui.Job = @{ Ps = $shell; Rs = $runspace; StepId = $StepId; Action = $Action; Handle = $null }
        $ui.Running = $true
        $ui.Job.Handle = $shell.BeginInvoke()
        Update-SetupUiControls
        return $true
    } catch {
        if ($shell) { try { $shell.Dispose() } catch { } }
        if ($runspace) { try { $runspace.Close(); $runspace.Dispose() } catch { } }
        $message = Get-SetupUiText 'ui.error.worker' @($_.Exception.Message)
        Add-SetupUiLog 'error' $message $StepId
        Set-SetupUiStatus $message
        $ui.Job = $null
        $ui.Queue = $null
        $ui.Running = $false
        return $false
    }
}

function Close-SetupUiJob {
    $ui = $script:SetupUi
    if (-not $ui) { return }
    $job = $ui.Job
    if ($job) {
        try { if ($job.Ps) { $job.Ps.Dispose() } } catch { }
        try {
            if ($job.Rs) {
                $job.Rs.Close()
                $job.Rs.Dispose()
            }
        } catch { }
    }
    $ui.Job = $null
    $ui.Queue = $null
    $ui.Running = $false
    Update-SetupUiControls
}

function Stop-SetupUiJob {
    $ui = $script:SetupUi
    if (-not $ui) { return }
    $job = $ui.Job
    if ($job -and $job.Ps) {
        try { $job.Ps.Stop() } catch { }
    }
    Close-SetupUiJob
    $ui.Flow = @{ Mode = 'idle'; Queue = @(); Position = 0; Total = 0 }

    foreach ($step in $ui.Steps) {
        if ($step.Status -eq 'running') {
            if ($step.HasResult) { $step.Status = 'warn' } else { $step.Status = 'idle' }
        }
    }
    Set-SetupUiStatus (Get-SetupUiText 'ui.status.canceled')
    Update-SetupUiStepList
    Update-SetupUiControls
}

function Update-SetupUiControls {
    $ui = $script:SetupUi
    if (-not $ui) { return }
    $ctl = $ui.Controls
    $running = [bool]$ui.Running
    $count = $ui.Steps.Count
    $index = $ui.CurrentIndex

    if ($ctl.ContainsKey('Form') -and $ctl['Form']) { $ctl['Form'].Text = Get-SetupUiText 'app.title' }
    if ($ctl.ContainsKey('StepsLabel') -and $ctl['StepsLabel']) { $ctl['StepsLabel'].Text = Get-SetupUiText 'ui.steps' }
    if ($ctl.ContainsKey('BrandSub') -and $ctl['BrandSub']) { $ctl['BrandSub'].Text = Get-SetupUiText 'app.subtitle' }

    if ($ctl.ContainsKey('BtnBack') -and $ctl['BtnBack']) {
        $ctl['BtnBack'].Text = Get-SetupUiText 'ui.back'
        $ctl['BtnBack'].Enabled = ((-not $running) -and ($index -gt 0))
    }
    if ($ctl.ContainsKey('BtnNext') -and $ctl['BtnNext']) {
        $nextKey = 'ui.next'
        if ($index -ge ($count - 1)) { $nextKey = 'ui.finish' }
        $ctl['BtnNext'].Text = Get-SetupUiText $nextKey
        $ctl['BtnNext'].Enabled = ((-not $running) -and ($count -gt 0))
    }
    if ($ctl.ContainsKey('BtnRunAll') -and $ctl['BtnRunAll']) {
        $ctl['BtnRunAll'].Text = Get-SetupUiText 'ui.runAll'
        $ctl['BtnRunAll'].Enabled = ((-not $running) -and ($count -gt 0))
    }
    if ($ctl.ContainsKey('BtnStop') -and $ctl['BtnStop']) {
        $ctl['BtnStop'].Text = Get-SetupUiText 'ui.stop'
        $ctl['BtnStop'].Enabled = $running
        $ctl['BtnStop'].Visible = $running
    }
    if ($ctl.ContainsKey('BtnCheck') -and $ctl['BtnCheck']) {
        $ctl['BtnCheck'].Text = Get-SetupUiText 'ui.check'
        $ctl['BtnCheck'].Enabled = (-not $running)
    }
    if ($ctl.ContainsKey('BtnRunStep') -and $ctl['BtnRunStep']) {
        $ctl['BtnRunStep'].Text = Get-SetupUiText 'ui.runStep'
        $ctl['BtnRunStep'].Enabled = (-not $running)
    }
    if ($ctl.ContainsKey('BtnUndo') -and $ctl['BtnUndo']) {
        $ctl['BtnUndo'].Text = Get-SetupUiText 'ui.undo'
        $ctl['BtnUndo'].Enabled = (-not $running)
    }
    if ($ctl.ContainsKey('BtnOpenLog') -and $ctl['BtnOpenLog']) {
        $ctl['BtnOpenLog'].Text = Get-SetupUiText 'ui.openLog'
    }
    if ($ctl.ContainsKey('LogTitle') -and $ctl['LogTitle']) { $ctl['LogTitle'].Text = Get-SetupUiText 'ui.log.title' }

    if ($ctl.ContainsKey('Lang') -and $ctl['Lang']) {
        try { $ctl['Lang'].Invalidate() } catch { }
    }
    if ($ctl.ContainsKey('Header') -and $ctl['Header']) {
        try { $ctl['Header'].Invalidate() } catch { }
    }
}

# ---------------------------------------------------------------------
#  event pump
# ---------------------------------------------------------------------
function Complete-SetupUiJob {
    param($Msg)

    $ui = $script:SetupUi
    if (-not $ui) { return }
    if ($null -eq $Msg) { return }

    $stepId = ''
    $action = ''
    $ok = $false
    $code = ''
    $detail = ''
    $items = @()
    try { if ($Msg.ContainsKey('StepId')) { $stepId = [string]$Msg['StepId'] } } catch { }
    try { if ($Msg.ContainsKey('Action')) { $action = [string]$Msg['Action'] } } catch { }
    try { if ($Msg.ContainsKey('Ok')) { $ok = [bool]$Msg['Ok'] } } catch { }
    try { if ($Msg.ContainsKey('Code')) { $code = [string]$Msg['Code'] } } catch { }
    try { if ($Msg.ContainsKey('Detail')) { $detail = [string]$Msg['Detail'] } } catch { }
    try { if ($Msg.ContainsKey('Items')) { $items = @($Msg['Items']) } } catch { }

    $step = Get-SetupUiStepById $stepId

    if ($action -eq 'test') {
        $status = 'missing'
        $stateDetail = $detail
        try {
            if ($Msg.ContainsKey('State') -and $Msg['State'] -is [hashtable]) {
                $state = $Msg['State']
                if ($state.ContainsKey('Status')) { $status = [string]$state['Status'] }
                if ($state.ContainsKey('Detail')) { $stateDetail = [string]$state['Detail'] }
            }
        } catch { }
        if ($step) {
            $step.CheckDetail = $stateDetail
            if ($status -eq 'ok') { $step.Status = 'done' }
            elseif ($status -eq 'partial') { $step.Status = 'warn' }
            else {
                if (-not $step.HasResult) { $step.Status = 'idle' }
            }
        }
        Add-SetupUiLog 'info' ('state: ' + $status + ' ' + $stateDetail) $stepId
        if ($step) {
            Set-SetupUiStatus (Get-SetupUiText 'ui.status.stepDone' @((Get-SetupUiStepTitle $step), (Get-SetupUiStepStateText $step)))
        }
    } else {
        $unsupported = $false
        try { if ($Msg.ContainsKey('Unsupported')) { $unsupported = [bool]$Msg['Unsupported'] } } catch { }
        if ($action -eq 'undo') {
            if ($unsupported) {
                Add-SetupUiLog 'info' (Get-SetupUiText 'ui.undoUnsupported') $stepId
                Set-SetupUiStatus (Get-SetupUiText 'ui.undoUnsupported')
            } else {
                $level = 'info'
                if (-not $ok) { $level = 'warn' }
                Add-SetupUiLog $level ('undo: ' + $code + ' ' + $detail) $stepId
                $undoText = Get-SetupUiText 'ui.undoDone'
                if (-not $ok) { $undoText = Get-SetupUiText 'ui.undoFailed' }
                Set-SetupUiStatus (Get-SetupUiText 'ui.status.stepDone' @((Get-SetupUiStepTitle $step), $undoText))
            }
        } else {
            if ($step) {
                $step.HasResult = $true
                $step.Code = $code
                $step.Detail = $detail
                $step.Items = $items
                if ($ok) { $step.Status = 'done' }
                elseif ($code -eq 'skipped' -or $code -eq 'needs-login') { $step.Status = 'warn' }
                else { $step.Status = 'failed' }
                if ($detail) { $step.CheckDetail = $detail }
            }
            $ui.Results[$stepId] = @{ Ok = $ok; Code = $code; Detail = $detail; Items = $items }
            $level = 'info'
            if (-not $ok) { $level = 'warn' }
            Add-SetupUiLog $level ('result: ' + $code + ' ' + $detail) $stepId
            if ($step) {
                $resText = Get-SetupUiResultText $stepId $code
                Set-SetupUiStatus (Get-SetupUiText 'ui.status.stepDone' @((Get-SetupUiStepTitle $step), $resText))
            }
        }
    }

    Close-SetupUiJob
    Update-SetupUiStepList
    Update-SetupUiStepDetail
    Update-SetupUiControls

    if ($action -eq 'run' -and $ui.Flow.Mode -eq 'all') {
        Start-SetupUiNextFlowJob
    }
}

function Handle-SetupUiEvent {
    param($Msg)

    if ($null -eq $Msg) { return }
    $kind = ''
    try { if ($Msg.ContainsKey('Kind')) { $kind = [string]$Msg['Kind'] } } catch { }
    $ui = $script:SetupUi
    if (-not $ui) { return }

    switch ($kind) {
        'log' {
            $level = 'info'
            $text = ''
            $stepId = ''
            try { if ($Msg.ContainsKey('Level')) { $level = [string]$Msg['Level'] } } catch { }
            try { if ($Msg.ContainsKey('Text')) { $text = [string]$Msg['Text'] } } catch { }
            try { if ($Msg.ContainsKey('StepId')) { $stepId = [string]$Msg['StepId'] } } catch { }
            Add-SetupUiLog $level $text $stepId
        }
        'progress' {
            $pct = 0
            try { if ($Msg.ContainsKey('Percent')) { $pct = [int][double]$Msg['Percent'] } } catch { }
            Set-SetupUiProgress $pct
            $text = ''
            try { if ($Msg.ContainsKey('Text')) { $text = [string]$Msg['Text'] } } catch { }
            if ($text -and $text -ne $ui.LastProgressText) {
                $ui.LastProgressText = $text
                Add-SetupUiLog 'info' ('progress: ' + $text) ''
            }
        }
        'done' {
            Complete-SetupUiJob $Msg
        }
        default { }
    }
}

function Update-SetupUiFromQueue {
    $ui = $script:SetupUi
    if (-not $ui) { return }
    if ($ui.Closing) { return }

    $items = Read-SetupUiQueue
    foreach ($msg in $items) {
        try { Handle-SetupUiEvent $msg } catch { Handle-SetupUiError $_ }
    }

    $job = $ui.Job
    if ($job -and $job.Handle -and $job.Handle.IsCompleted -and $ui.Running) {
        try { [void]$job.Ps.EndInvoke($job.Handle) } catch { }
        $extra = Read-SetupUiQueue
        foreach ($msg in $extra) {
            try { Handle-SetupUiEvent $msg } catch { Handle-SetupUiError $_ }
        }
        if ($ui.Running) {
            $errorText = ''
            try {
                $parts = @()
                foreach ($record in @($job.Ps.Streams.Error)) { $parts += [string]$record.ToString() }
                $errorText = ($parts -join ' | ')
            } catch { }
            if (-not $errorText) { $errorText = 'Background job ended without a result.' }
            $synthetic = @{
                Kind = 'done'; Action = [string]$job.Action; StepId = [string]$job.StepId
                Ok = $false; Code = 'failed'; Detail = $errorText; Items = @()
            }
            try { Complete-SetupUiJob $synthetic } catch { Handle-SetupUiError $_ }
        }
    }
}

# ---------------------------------------------------------------------
#  actions
# ---------------------------------------------------------------------
function Start-SetupUiSingleJob {
    param([string]$StepId, [string]$Action)

    $ui = $script:SetupUi
    if (-not $ui -or $ui.Running) { return }
    $step = Get-SetupUiStepById $StepId
    if (-not $step) { return }

    $ui.Flow = @{ Mode = 'idle'; Queue = @(); Position = 0; Total = 0 }
    $ui.LastProgressText = ''
    $title = Get-SetupUiStepTitle $step
    if ($Action -eq 'test') { Set-SetupUiStatus (Get-SetupUiText 'ui.status.testing' @($title)) }
    else { Set-SetupUiStatus (Get-SetupUiText 'ui.status.running' @($title)) }

    $step.Status = 'running'
    Update-SetupUiStepList
    Update-SetupUiStepDetail
    Update-SetupUiControls
    $started = Start-SetupUiJob -StepId $StepId -Action $Action -Index 0 -Total 1
    if (-not $started) {
        if ($step.Status -eq 'running') { $step.Status = 'idle' }
        Update-SetupUiStepList
        Update-SetupUiStepDetail
        Update-SetupUiControls
    }
}

function Start-SetupUiAllSteps {
    $ui = $script:SetupUi
    if (-not $ui -or $ui.Running) { return }
    $queue = @()
    foreach ($step in $ui.Steps) { $queue += [string]$step.Id }
    if ($queue.Count -eq 0) { return }

    $ui.Flow = @{ Mode = 'all'; Queue = $queue; Position = 0; Total = $queue.Count }
    $ui.LastProgressText = ''
    Set-SetupUiProgress 0
    Start-SetupUiNextFlowJob
}

function Start-SetupUiNextFlowJob {
    $ui = $script:SetupUi
    if (-not $ui) { return }
    $flow = $ui.Flow
    if ($flow.Mode -ne 'all') { return }

    if ($flow.Position -ge @($flow.Queue).Count) {
        $ui.Flow = @{ Mode = 'idle'; Queue = @(); Position = 0; Total = 0 }
        Set-SetupUiProgress 100
        Set-SetupUiStatus (Get-SetupUiText 'ui.status.finished')
        Update-SetupUiStepList
        Update-SetupUiControls
        Show-SetupUiSummary
        return
    }

    $index = [int]$flow.Position
    $total = [int]$flow.Total
    $stepId = [string]@($flow.Queue)[$index]
    $flow.Position = $index + 1

    $stepIndex = -1
    for ($i = 0; $i -lt $ui.Steps.Count; $i++) {
        if ($ui.Steps[$i].Id -eq $stepId) { $stepIndex = $i }
    }
    if ($stepIndex -ge 0) { Select-SetupUiStep -Index $stepIndex }

    $step = Get-SetupUiStepById $stepId
    if (-not $step) {
        Start-SetupUiNextFlowJob
        return
    }
    $step.Status = 'running'
    $ui.LastProgressText = ''
    Set-SetupUiStatus (Get-SetupUiText 'ui.status.running' @((Get-SetupUiStepTitle $step)))
    Update-SetupUiStepList
    Update-SetupUiStepDetail
    Update-SetupUiControls

    $started = Start-SetupUiJob -StepId $stepId -Action 'run' -Index $index -Total $total
    if (-not $started) {
        $step.HasResult = $true
        $step.Code = 'failed'
        $step.Detail = 'Worker could not be started.'
        $step.Status = 'failed'
        Update-SetupUiStepList
        Start-SetupUiNextFlowJob
    }
}

function Show-SetupUiSummary {
    $ui = $script:SetupUi
    if (-not $ui) { return }

    $steps = $ui.Steps.Count
    $failed = 0
    foreach ($step in $ui.Steps) {
        if ($step.Status -eq 'failed') { $failed++ }
    }

    $verify = Get-SetupUiStepById 'verify'
    $okCount = 0
    $failCount = 0
    $total = 0
    $lines = New-Object System.Collections.ArrayList
    if ($verify -and $verify.HasResult) {
        foreach ($item in @($verify.Items)) {
            $total++
            $itemOk = $false
            $key = ''
            $itemDetail = ''
            if ($item -is [hashtable]) {
                if ($item.ContainsKey('Ok')) { $itemOk = [bool]$item['Ok'] }
                if ($item.ContainsKey('Key')) { $key = [string]$item['Key'] }
                if ($item.ContainsKey('Detail')) { $itemDetail = [string]$item['Detail'] }
            } else {
                $key = [string]$item
            }
            if ($itemOk) { $okCount++ } else { $failCount++ }
            $mark = '[  ]'
            if ($itemOk) { $mark = '[ok]' }
            $label = Get-SetupUiVerifyLabel $key
            $line = $mark + ' ' + $label
            if ($itemDetail) { $line = $line + '  (' + $itemDetail + ')' }
            [void]$lines.Add($line)
        }
    }

    $summaryKey = 'verify.summary.fail'
    if ($total -gt 0) {
        if ($failCount -eq 0) { $summaryKey = 'verify.summary.ok' }
        elseif ($okCount -eq 0) { $summaryKey = 'verify.summary.fail' }
        else { $summaryKey = 'verify.summary.warn' }
    }

    $head = Get-SetupUiText $summaryKey
    $body = ''
    if ($total -gt 0) { $body = Get-SetupUiText 'ui.summary.body' @($okCount, $total) }

    $message = $head
    if ($body) { $message = $message + "`r`n`r`n" + $body }
    if ($total -eq 0) { $message = $message + "`r`n`r`n" + (Get-SetupUiText 'ui.result.none') }
    if ($lines.Count -gt 0) { $message = $message + "`r`n`r`n" + ($lines -join "`r`n") }
    if ($failed -gt 0) {
        $message = $message + "`r`n`r`n" + (Get-SetupUiText 'ui.summary.failed' @($failed))
    }

    Add-SetupUiLog 'info' ('summary: ' + ($head -replace "`r`n", ' ')) ''
    foreach ($line in $lines) { Add-SetupUiLog 'info' $line '' }

    $icon = [System.Windows.Forms.MessageBoxIcon]::Information
    if ($summaryKey -eq 'verify.summary.warn') { $icon = [System.Windows.Forms.MessageBoxIcon]::Warning }
    if ($summaryKey -eq 'verify.summary.fail') { $icon = [System.Windows.Forms.MessageBoxIcon]::Error }

    $owner = $null
    if ($ui.Controls.ContainsKey('Form')) { $owner = $ui.Controls['Form'] }
    try {
        if ($owner) {
            [void][System.Windows.Forms.MessageBox]::Show($owner, $message, (Get-SetupUiText 'ui.summary.title'), [System.Windows.Forms.MessageBoxButtons]::OK, $icon)
        } else {
            [void][System.Windows.Forms.MessageBox]::Show($message, (Get-SetupUiText 'ui.summary.title'), [System.Windows.Forms.MessageBoxButtons]::OK, $icon)
        }
    } catch { }
}

function Open-SetupUiLogFile {
    $ui = $script:SetupUi
    if (-not $ui) { return }
    $path = ''
    try { $path = [string]$ui.Ctx.LogFile } catch { }
    try {
        if ($path -and (Test-Path -LiteralPath $path)) {
            Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $path + '"')
        } else {
            Set-SetupUiStatus (Get-SetupUiText 'ui.error.logMissing' @($path))
        }
    } catch {
        Set-SetupUiStatus (Get-SetupUiText 'ui.error.logMissing' @($path))
    }
}

function Switch-SetupUiLanguage {
    param([string]$Lang)

    $ui = $script:SetupUi
    if (-not $ui) { return }
    if ($Lang -ne 'de' -and $Lang -ne 'en') { return }
    $ui.Lang = $Lang
    $ui.Strs = Read-SetupUiStrings -Root $ui.Root -Lang $Lang
    try { $ui.Ctx.Language = $Lang } catch { }

    Update-SetupUiControls
    Update-SetupUiStepDetail
    Update-SetupUiStepList
    if (-not $ui.Running) {
        if ($ui.CurrentIndex -ge 0 -and $ui.CurrentIndex -lt $ui.Steps.Count) {
            $step = $ui.Steps[$ui.CurrentIndex]
            Set-SetupUiStatus (Get-SetupUiText 'ui.status.stepDone' @((Get-SetupUiStepTitle $step), (Get-SetupUiStepStateText $step)))
        }
    }
}

function Select-SetupUiStep {
    param([int]$Index)

    $ui = $script:SetupUi
    if (-not $ui) { return }
    if ($Index -lt 0 -or $Index -ge $ui.Steps.Count) { return }
    $ui.CurrentIndex = $Index
    Update-SetupUiStepDetail
    Update-SetupUiControls
    if ($ui.Controls.ContainsKey('StepList')) { try { $ui.Controls['StepList'].Invalidate() } catch { } }
}

# ---------------------------------------------------------------------
#  custom controls
# ---------------------------------------------------------------------
function New-SetupUiButton {
    param([string]$Text, [int]$Width, [bool]$Primary, [int]$Height)

    $ui = $script:SetupUi
    if ($Height -le 0) { $Height = 34 }
    $button = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $button
    $button.Text = [string]$Text
    $button.Tag = @{ Primary = $Primary; Hover = $false; Down = $false }
    $button.Width = $Width
    $button.Height = $Height
    $button.BackColor = $ui.Colors.Surface
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    $button.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $button.TabStop = $true
    try {
        $selectFlags = [int][System.Windows.Forms.ControlStyles]::Selectable
        $selectFlags = $selectFlags -bor [int][System.Windows.Forms.ControlStyles]::StandardClick
        $setStyle = [System.Windows.Forms.Control].GetMethod('SetStyle', [System.Reflection.BindingFlags]'Instance,NonPublic')
        if ($setStyle) { [void]$setStyle.Invoke($button, @([System.Windows.Forms.ControlStyles]$selectFlags, $true)) }
    } catch { }

    $button.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state -or -not $sender.Tag) { return }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.Clear($sender.BackColor)
            $tag = $sender.Tag
            $primary = [bool]$tag['Primary']
            $hover = [bool]$tag['Hover']
            $down = [bool]$tag['Down']
            $enabled = $sender.Enabled
            $colors = $state.Colors
            $w = $sender.Width
            $h = $sender.Height
            $fill = $colors.Surface
            $ink = $colors.Ink
            $border = $colors.Line
            $drawBorder = $false

            if ($primary) {
                $fill = $colors.Accent
                if ($hover) { $fill = Get-SetupUiMix ([System.Drawing.Color]::White) $colors.Accent 0.12 }
                if ($down) { $fill = Get-SetupUiMix ([System.Drawing.Color]::Black) $colors.Accent 0.12 }
                $ink = $colors.OnAccent
                if (-not $enabled) {
                    $fill = Get-SetupUiMix $colors.Accent $sender.BackColor 0.4
                    $ink = Get-SetupUiMix $colors.OnAccent $sender.BackColor 0.4
                }
            } else {
                if ($hover) { $fill = $colors.SurfaceHi }
                if ($down) { $fill = Get-SetupUiMix ([System.Drawing.Color]::Black) $colors.SurfaceHi 0.15 }
                $drawBorder = $true
                if ($hover) { $border = Get-SetupUiMix $colors.Ink $colors.Line 0.25 }
                if (-not $enabled) {
                    $fill = $sender.BackColor
                    $ink = Get-SetupUiMix $colors.Ink $sender.BackColor 0.4
                    $border = Get-SetupUiMix $colors.Line $sender.BackColor 0.5
                }
            }

            $brush = New-Object System.Drawing.SolidBrush($fill)
            try { Fill-SetupUiRoundRect $g $brush 0.5 0.5 ($w - 1) ($h - 1) 6 } finally { $brush.Dispose() }
            if ($drawBorder) {
                $pen = New-Object System.Drawing.Pen($border, 1)
                try { Draw-SetupUiRoundRect $g $pen 0.5 0.5 ($w - 1) ($h - 1) 6 } finally { $pen.Dispose() }
            }
            if ($sender.Focused -and $enabled) {
                $focusPen = New-Object System.Drawing.Pen($colors.Accent, 1)
                try { Draw-SetupUiRoundRect $g $focusPen 2.5 2.5 ($w - 5) ($h - 5) 4 } finally { $focusPen.Dispose() }
            }

            $flags = [int][System.Windows.Forms.TextFormatFlags]::HorizontalCenter
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::VerticalCenter
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::SingleLine
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::NoPrefix
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::EndEllipsis
            $rect = New-Object System.Drawing.Rectangle(0, 0, $w, $h)
            [System.Windows.Forms.TextRenderer]::DrawText($g, [string]$sender.Text, (Get-SetupUiFont 'Button'), $rect, $ink, [System.Windows.Forms.TextFormatFlags]$flags)
        } catch { }
    })
    $button.Add_MouseEnter({
        param($sender, $e)
        try { if ($sender.Tag) { $sender.Tag['Hover'] = $true }; $sender.Invalidate() } catch { }
    })
    $button.Add_MouseLeave({
        param($sender, $e)
        try { if ($sender.Tag) { $sender.Tag['Hover'] = $false; $sender.Tag['Down'] = $false }; $sender.Invalidate() } catch { }
    })
    $button.Add_MouseDown({
        param($sender, $e)
        try { if ($sender.Tag) { $sender.Tag['Down'] = $true }; $sender.Invalidate() } catch { }
    })
    $button.Add_MouseUp({
        param($sender, $e)
        try { if ($sender.Tag) { $sender.Tag['Down'] = $false }; $sender.Invalidate() } catch { }
    })
    $button.Add_EnabledChanged({
        param($sender, $e)
        try { $sender.Invalidate() } catch { }
    })
    $button.Add_TextChanged({
        param($sender, $e)
        try { $sender.Invalidate() } catch { }
    })
    $button.Add_GotFocus({
        param($sender, $e)
        try { $sender.Invalidate() } catch { }
    })
    $button.Add_LostFocus({
        param($sender, $e)
        try { $sender.Invalidate() } catch { }
    })
    $button.Add_KeyDown({
        param($sender, $e)
        try {
            if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter -or $e.KeyCode -eq [System.Windows.Forms.Keys]::Space) {
                $onClick = [System.Windows.Forms.Control].GetMethod('OnClick', [System.Reflection.BindingFlags]'Instance,NonPublic')
                if ($onClick) {
                    [void]$onClick.Invoke($sender, @([System.EventArgs]::Empty))
                    $e.Handled = $true
                    $e.SuppressKeyPress = $true
                }
            }
        } catch { }
    })
    return $button
}

function New-SetupUiField {
    param([int]$Height, [int]$PaddingLeft, [int]$PaddingTop)

    $ui = $script:SetupUi
    if ($Height -le 0) { $Height = 34 }
    $field = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $field
    $field.Height = $Height
    $field.BackColor = $ui.Colors.Input
    $field.Padding = New-Object System.Windows.Forms.Padding($PaddingLeft, $PaddingTop, 8, $PaddingTop)
    $field.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 0)
    $field.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
            try { Draw-SetupUiRoundRect $g $pen 0.5 0.5 ($sender.Width - 1) ($sender.Height - 1) 6 } finally { $pen.Dispose() }
        } catch { }
    })
    return $field
}

# ---------------------------------------------------------------------
#  themed list (replaces the system ListBox: no white system scrollbars)
#  Rows are drawn by the panel itself, so no native scrollbar ever appears.
#  Overflow is handled by a narrow drawn scroll indicator (mouse wheel and
#  Up/Down keys scroll). Rows: alternated, hover = line, selected = 3 px
#  gold edge on the left.
# ---------------------------------------------------------------------
function Get-SetupUiListMetrics {
    param($List)

    $tag = $List.Tag
    $rows = @($tag['Rows'])
    $rowHeight = 26
    try { $rowHeight = [int]$tag['RowHeight'] } catch { }
    if ($rowHeight -lt 12) { $rowHeight = 12 }
    $top = 5
    $width = $List.Width
    $height = $List.Height
    $viewport = $height - ($top * 2)
    if ($viewport -lt 1) { $viewport = 1 }
    $content = $rows.Count * $rowHeight
    $maxScroll = 0
    if ($content -gt $viewport) { $maxScroll = $content - $viewport }
    $scroll = 0
    try { $scroll = [int]$tag['ScrollTop'] } catch { }
    if ($scroll -lt 0) { $scroll = 0 }
    if ($scroll -gt $maxScroll) { $scroll = $maxScroll }
    return @{
        Rows      = $rows
        RowHeight = $rowHeight
        Top       = $top
        Width     = $width
        Height    = $height
        Viewport  = $viewport
        Content   = $content
        Needed    = ($content -gt $viewport)
        TrackX    = ($width - 9)
        MaxScroll = $maxScroll
        Scroll    = $scroll
    }
}

function Get-SetupUiListThumb {
    param($List, $Metrics)

    if (-not $Metrics['Needed']) { return $null }
    $trackY = 6
    $trackH = [Math]::Max(1, ($Metrics['Height'] - 12))
    $thumbH = [int][Math]::Round($trackH * ($Metrics['Viewport'] / [double]$Metrics['Content']))
    if ($thumbH -lt 18) { $thumbH = 18 }
    if ($thumbH -gt $trackH) { $thumbH = $trackH }
    $span = $trackH - $thumbH
    $thumbY = $trackY
    if ($Metrics['MaxScroll'] -gt 0) {
        $thumbY = $trackY + [int][Math]::Round($span * ($Metrics['Scroll'] / [double]$Metrics['MaxScroll']))
    }
    return @{
        X = $Metrics['TrackX']; Y = $thumbY; Width = 4; Height = $thumbH
        TrackY = $trackY; TrackH = $trackH
    }
}

function Get-SetupUiListIndexAt {
    param($List, [int]$Y)

    $m = Get-SetupUiListMetrics $List
    $relative = ($Y - [int]$m['Top']) + [int]$m['Scroll']
    $index = [int][Math]::Floor([double]$relative / [double]$m['RowHeight'])
    if ($index -lt 0) { return -1 }
    if ($index -ge @($m['Rows']).Count) { return -1 }
    return $index
}

function Set-SetupUiListScroll {
    param($List, [int]$Value)

    if (-not $List -or -not $List.Tag) { return }
    $m = Get-SetupUiListMetrics $List
    if ($Value -lt 0) { $Value = 0 }
    if ($Value -gt [int]$m['MaxScroll']) { $Value = [int]$m['MaxScroll'] }
    if ([int]$List.Tag['ScrollTop'] -eq $Value) { return }
    $List.Tag['ScrollTop'] = $Value
    try { $List.Invalidate() } catch { }
}

function Scroll-SetupUiListBy {
    param($List, [int]$Delta)

    if (-not $List -or -not $List.Tag) { return }
    $m = Get-SetupUiListMetrics $List
    if (-not $m['Needed']) { return }
    Set-SetupUiListScroll $List ([int]$m['Scroll'] + $Delta)
}

function Set-SetupUiListSelectedIndex {
    param($List, [int]$Index, [bool]$EnsureVisible)

    if (-not $List -or -not $List.Tag) { return }
    $tag = $List.Tag
    $m = Get-SetupUiListMetrics $List
    $count = @($m['Rows']).Count
    if ($count -eq 0) { $Index = -1 }
    elseif ($Index -lt 0) { $Index = -1 }
    elseif ($Index -ge $count) { $Index = $count - 1 }

    $changed = ([int]$tag['SelectedIndex'] -ne $Index)
    $tag['SelectedIndex'] = $Index

    if ($EnsureVisible -and $Index -ge 0) {
        $rowTop = $Index * [int]$m['RowHeight']
        $rowBottom = $rowTop + [int]$m['RowHeight']
        $scroll = [int]$m['Scroll']
        if ($rowTop -lt $scroll) { $scroll = $rowTop }
        elseif ($rowBottom -gt ($scroll + [int]$m['Viewport'])) { $scroll = $rowBottom - [int]$m['Viewport'] }
        if ($scroll -lt 0) { $scroll = 0 }
        if ($scroll -gt [int]$m['MaxScroll']) { $scroll = [int]$m['MaxScroll'] }
        $tag['ScrollTop'] = $scroll
    }
    try { $List.Invalidate() } catch { }

    if ($changed) {
        $callback = $null
        try { $callback = $tag['OnSelect'] } catch { }
        if ($callback) {
            $text = ''
            if ($Index -ge 0) {
                $row = @($m['Rows'])[$Index]
                if ($row -is [hashtable]) { try { $text = [string]$row['Text'] } catch { } }
                elseif ($null -ne $row) { $text = [string]$row }
            }
            try { & $callback $Index $text } catch { }
        }
    }
}

function Get-SetupUiListSelectedIndex {
    param($List)

    if (-not $List -or -not $List.Tag) { return -1 }
    try { return [int]$List.Tag['SelectedIndex'] } catch { return -1 }
}

function New-SetupUiList {
    param(
        [object[]]$Rows,
        [int]$Height,
        [string]$EmptyText,
        [bool]$Selectable = $true,
        [int]$RowHeight,
        [string]$FontKey,
        [int]$SelectedIndex = -1,
        $OnSelect
    )

    $ui = $script:SetupUi
    if ($Height -le 0) { $Height = 112 }
    if ($RowHeight -le 0) { $RowHeight = 26 }
    if (-not $FontKey) { $FontKey = 'Body' }
    if ($null -eq $Selectable) { $Selectable = $true }
    $rowList = @()
    if ($null -ne $Rows) { $rowList = @($Rows) }

    $list = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $list
    $list.Height = $Height
    $list.BackColor = $ui.Colors.Surface
    $list.Margin = New-Object System.Windows.Forms.Padding(0)
    $list.TabStop = $true
    $list.Cursor = [System.Windows.Forms.Cursors]::Default
    $list.Tag = @{
        Rows          = $rowList
        SelectedIndex = $SelectedIndex
        HoverIndex    = -1
        ScrollTop     = 0
        RowHeight     = $RowHeight
        EmptyText     = [string]$EmptyText
        Selectable    = [bool]$Selectable
        FontKey       = [string]$FontKey
        OnSelect      = $OnSelect
        DragThumb     = $false
        DragStartY    = 0
        DragStartScroll = 0
    }
    try {
        $listFlags = [int][System.Windows.Forms.ControlStyles]::Selectable
        $listFlags = $listFlags -bor [int][System.Windows.Forms.ControlStyles]::StandardClick
        $setStyle = [System.Windows.Forms.Control].GetMethod('SetStyle', [System.Reflection.BindingFlags]'Instance,NonPublic')
        if ($setStyle) { [void]$setStyle.Invoke($list, @([System.Windows.Forms.ControlStyles]$listFlags, $true)) }
    } catch { }

    $list.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state -or -not $sender.Tag) { return }
            $colors = $state.Colors
            $tag = $sender.Tag
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.Clear($sender.BackColor)
            $w = $sender.Width
            $h = $sender.Height
            if ($w -lt 4 -or $h -lt 4) { return }

            $m = Get-SetupUiListMetrics $sender
            $rows = @($m['Rows'])
            $rowHeight = [int]$m['RowHeight']
            $selectable = [bool]$tag['Selectable']
            $hover = -1
            try { $hover = [int]$tag['HoverIndex'] } catch { }
            $selected = -1
            if ($selectable) {
                try { $selected = [int]$tag['SelectedIndex'] } catch { }
            }

            $bgBrush = New-Object System.Drawing.SolidBrush($colors.Surface)
            try { Fill-SetupUiRoundRect $g $bgBrush 0.5 0.5 ($w - 1) ($h - 1) 6 } finally { $bgBrush.Dispose() }

            $stripe = Get-SetupUiMix ([System.Drawing.Color]::White) $colors.Surface 0.035
            $font = Get-SetupUiFont ([string]$tag['FontKey'])
            $textRight = $w - 12
            if ($m['Needed']) { $textRight = [int]$m['TrackX'] - 8 }

            # rows (clipped so partly scrolled rows never paint over the border)
            $save = $g.Save()
            try {
                $clip = New-Object System.Drawing.Rectangle(1, 3, [Math]::Max(1, ($w - 2)), [Math]::Max(1, ($h - 6)))
                $g.SetClip($clip)
                $startY = [int]$m['Top'] - [int]$m['Scroll']
                for ($i = 0; $i -lt $rows.Count; $i++) {
                    $y = $startY + ($i * $rowHeight)
                    if (($y + $rowHeight) -le 1) { continue }
                    if ($y -ge ($h - 1)) { break }

                    $fill = $colors.Surface
                    if (($i % 2) -eq 1) { $fill = $stripe }
                    if ($selectable -and $i -eq $hover) { $fill = $colors.Line }
                    if ($selectable -and $i -eq $selected) { $fill = $colors.SurfaceHi }
                    $rowBrush = New-Object System.Drawing.SolidBrush($fill)
                    try {
                        $rowRect = New-Object System.Drawing.Rectangle(4, $y, [Math]::Max(1, ($w - 8)), $rowHeight)
                        $g.FillRectangle($rowBrush, $rowRect)
                    } finally { $rowBrush.Dispose() }

                    if ($selectable -and $i -eq $selected) {
                        $bar = New-Object System.Drawing.SolidBrush($colors.Accent)
                        try { Fill-SetupUiRoundRect $g $bar 3 ($y + 3) 3 ([Math]::Max(1, ($rowHeight - 6))) 1.5 } finally { $bar.Dispose() }
                    }

                    $row = $rows[$i]
                    $text = ''
                    $sub = ''
                    $dot = $null
                    if ($row -is [hashtable]) {
                        try { if ($row.ContainsKey('Text')) { $text = [string]$row['Text'] } } catch { }
                        try { if ($row.ContainsKey('Sub')) { $sub = [string]$row['Sub'] } } catch { }
                        try { if ($row.ContainsKey('Dot')) { $dot = $row['Dot'] } } catch { }
                    } elseif ($null -ne $row) {
                        $text = [string]$row
                    }

                    $left = 14
                    if ($dot -is [System.Drawing.Color]) {
                        $dotBrush = New-Object System.Drawing.SolidBrush($dot)
                        try { $g.FillEllipse($dotBrush, $left, ($y + [int](($rowHeight - 7) / 2)), 7, 7) } finally { $dotBrush.Dispose() }
                        $left = $left + 18
                    }

                    $flags = [int][System.Windows.Forms.TextFormatFlags]::SingleLine
                    $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::VerticalCenter
                    $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::EndEllipsis
                    $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::NoPrefix
                    $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::Left

                    $textWidth = [Math]::Max(10, ($textRight - $left))
                    if ($sub) {
                        $probe = New-Object System.Drawing.Size(10000, $rowHeight)
                        $mainSize = [System.Windows.Forms.TextRenderer]::MeasureText($text, $font, $probe, [System.Windows.Forms.TextFormatFlags]::NoPadding)
                        $subLeft = $left + $mainSize.Width + 14
                        if ($subLeft -lt ($textRight - 30)) {
                            $mainRect = New-Object System.Drawing.Rectangle($left, $y, [Math]::Max(10, ($mainSize.Width + 4)), $rowHeight)
                            [System.Windows.Forms.TextRenderer]::DrawText($g, $text, $font, $mainRect, $colors.Ink, [System.Windows.Forms.TextFormatFlags]$flags)
                            $subRect = New-Object System.Drawing.Rectangle($subLeft, $y, [Math]::Max(10, ($textRight - $subLeft)), $rowHeight)
                            [System.Windows.Forms.TextRenderer]::DrawText($g, $sub, $font, $subRect, $colors.Muted, [System.Windows.Forms.TextFormatFlags]$flags)
                        } else {
                            $textRect = New-Object System.Drawing.Rectangle($left, $y, $textWidth, $rowHeight)
                            [System.Windows.Forms.TextRenderer]::DrawText($g, ($text + '   ' + $sub), $font, $textRect, $colors.Ink, [System.Windows.Forms.TextFormatFlags]$flags)
                        }
                    } else {
                        $textRect = New-Object System.Drawing.Rectangle($left, $y, $textWidth, $rowHeight)
                        [System.Windows.Forms.TextRenderer]::DrawText($g, $text, $font, $textRect, $colors.Ink, [System.Windows.Forms.TextFormatFlags]$flags)
                    }
                }
            } finally {
                $g.Restore($save)
                $save = $null
            }

            $emptyText = ''
            try { $emptyText = [string]$tag['EmptyText'] } catch { }
            if ($rows.Count -eq 0 -and $emptyText) {
                $emptyFlags = [int][System.Windows.Forms.TextFormatFlags]::SingleLine
                $emptyFlags = $emptyFlags -bor [int][System.Windows.Forms.TextFormatFlags]::VerticalCenter
                $emptyFlags = $emptyFlags -bor [int][System.Windows.Forms.TextFormatFlags]::EndEllipsis
                $emptyFlags = $emptyFlags -bor [int][System.Windows.Forms.TextFormatFlags]::NoPrefix
                $emptyFlags = $emptyFlags -bor [int][System.Windows.Forms.TextFormatFlags]::Left
                $emptyRect = New-Object System.Drawing.Rectangle(14, 0, [Math]::Max(10, ($w - 28)), $h)
                [System.Windows.Forms.TextRenderer]::DrawText($g, $emptyText, $font, $emptyRect, $colors.Muted, [System.Windows.Forms.TextFormatFlags]$emptyFlags)
            }

            # own narrow scroll indicator: track = line colour, thumb = gold
            if ($m['Needed']) {
                $trackX = [int]$m['TrackX']
                $trackBrush = New-Object System.Drawing.SolidBrush($colors.Line)
                try { Fill-SetupUiRoundRect $g $trackBrush $trackX 6 4 ([Math]::Max(1, ($h - 12))) 2 } finally { $trackBrush.Dispose() }
                $thumb = Get-SetupUiListThumb $sender $m
                if ($thumb) {
                    $thumbBrush = New-Object System.Drawing.SolidBrush($colors.Accent)
                    try { Fill-SetupUiRoundRect $g $thumbBrush ([int]$thumb['X']) ([int]$thumb['Y']) 4 ([int]$thumb['Height']) 2 } finally { $thumbBrush.Dispose() }
                }
            }

            $borderPen = New-Object System.Drawing.Pen($colors.Line, 1)
            try { Draw-SetupUiRoundRect $g $borderPen 0.5 0.5 ($w - 1) ($h - 1) 6 } finally { $borderPen.Dispose() }
        } catch { }
    })
    $list.Add_MouseEnter({
        param($sender, $e)
        try {
            if ($sender.CanFocus -and -not $sender.Focused) { [void]$sender.Focus() }
        } catch { }
    })
    $list.Add_MouseMove({
        param($sender, $e)
        try {
            if (-not $sender.Tag) { return }
            $tag = $sender.Tag
            $m = Get-SetupUiListMetrics $sender
            if ([bool]$tag['DragThumb']) {
                $thumb = Get-SetupUiListThumb $sender $m
                if ($thumb) {
                    $span = [int]$thumb['TrackH'] - [int]$thumb['Height']
                    if ($span -gt 0) {
                        $delta = $e.Y - [int]$tag['DragStartY']
                        $value = [int]$tag['DragStartScroll'] + [int][Math]::Round(($delta / [double]$span) * [int]$m['MaxScroll'])
                        Set-SetupUiListScroll $sender $value
                    }
                }
                return
            }
            $index = -1
            if ($e.X -lt ([int]$m['TrackX'] - 2)) { $index = Get-SetupUiListIndexAt $sender $e.Y }
            if ([int]$tag['HoverIndex'] -ne $index) {
                $tag['HoverIndex'] = $index
                $sender.Invalidate()
            }
        } catch { }
    })
    $list.Add_MouseLeave({
        param($sender, $e)
        try {
            if ($sender.Tag -and [int]$sender.Tag['HoverIndex'] -ne -1) {
                $sender.Tag['HoverIndex'] = -1
                $sender.Invalidate()
            }
        } catch { }
    })
    $list.Add_MouseDown({
        param($sender, $e)
        try {
            if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
            if (-not $sender.Tag) { return }
            try { [void]$sender.Focus() } catch { }
            $tag = $sender.Tag
            $m = Get-SetupUiListMetrics $sender
            if ($m['Needed'] -and $e.X -ge ([int]$m['TrackX'] - 2)) {
                $thumb = Get-SetupUiListThumb $sender $m
                if ($thumb) {
                    if ($e.Y -ge [int]$thumb['Y'] -and $e.Y -le ([int]$thumb['Y'] + [int]$thumb['Height'])) {
                        $tag['DragThumb'] = $true
                        $tag['DragStartY'] = $e.Y
                        $tag['DragStartScroll'] = [int]$m['Scroll']
                        try { $sender.Capture = $true } catch { }
                    } elseif ($e.Y -lt [int]$thumb['Y']) {
                        Scroll-SetupUiListBy $sender (0 - [int]$m['Viewport'])
                    } else {
                        Scroll-SetupUiListBy $sender ([int]$m['Viewport'])
                    }
                }
                return
            }
            if ([bool]$tag['Selectable']) {
                $index = Get-SetupUiListIndexAt $sender $e.Y
                if ($index -ge 0) { Set-SetupUiListSelectedIndex $sender $index $false }
            }
        } catch { }
    })
    $list.Add_MouseUp({
        param($sender, $e)
        try { if ($sender.Tag) { $sender.Tag['DragThumb'] = $false }; $sender.Capture = $false } catch { }
    })
    $list.Add_MouseWheel({
        param($sender, $e)
        try {
            if (-not $sender.Tag) { return }
            $m = Get-SetupUiListMetrics $sender
            if (-not $m['Needed']) { return }
            $steps = [int]($e.Delta / 120)
            if ($steps -eq 0) { if ($e.Delta -gt 0) { $steps = 1 } else { $steps = -1 } }
            Scroll-SetupUiListBy $sender (0 - ($steps * [int]$m['RowHeight'] * 3))
            $e.Handled = $true
        } catch { }
    })
    $list.Add_KeyDown({
        param($sender, $e)
        try {
            if (-not $sender.Tag) { return }
            $tag = $sender.Tag
            $m = Get-SetupUiListMetrics $sender
            $count = @($m['Rows']).Count
            if ($count -eq 0) { return }
            $selectable = [bool]$tag['Selectable']
            $index = -1
            try { $index = [int]$tag['SelectedIndex'] } catch { }
            $page = [Math]::Max(1, ([int][Math]::Floor([double]$m['Viewport'] / [double]$m['RowHeight']) - 1))
            $handled = $true

            if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Up) {
                if ($selectable) {
                    if ($index -lt 0) { $index = 0 } elseif ($index -gt 0) { $index = $index - 1 }
                    Set-SetupUiListSelectedIndex $sender $index $true
                } else {
                    Scroll-SetupUiListBy $sender (0 - [int]$m['RowHeight'])
                }
            } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::Down) {
                if ($selectable) {
                    if ($index -lt 0) { $index = 0 } elseif ($index -lt ($count - 1)) { $index = $index + 1 }
                    Set-SetupUiListSelectedIndex $sender $index $true
                } else {
                    Scroll-SetupUiListBy $sender ([int]$m['RowHeight'])
                }
            } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::PageUp) {
                if ($selectable) {
                    if ($index -lt 0) { $index = 0 } else { $index = $index - $page }
                    Set-SetupUiListSelectedIndex $sender $index $true
                } else {
                    Scroll-SetupUiListBy $sender (0 - ([int]$m['RowHeight'] * $page))
                }
            } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::PageDown) {
                if ($selectable) {
                    if ($index -lt 0) { $index = 0 } else { $index = $index + $page }
                    Set-SetupUiListSelectedIndex $sender $index $true
                } else {
                    Scroll-SetupUiListBy $sender ([int]$m['RowHeight'] * $page)
                }
            } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::Home) {
                if ($selectable) { Set-SetupUiListSelectedIndex $sender 0 $true }
                else { Set-SetupUiListScroll $sender 0 }
            } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::End) {
                if ($selectable) { Set-SetupUiListSelectedIndex $sender ($count - 1) $true }
                else { Set-SetupUiListScroll $sender ([int]$m['MaxScroll']) }
            } else {
                $handled = $false
            }

            if ($handled) {
                $e.Handled = $true
                $e.SuppressKeyPress = $true
            }
        } catch { }
    })
    $list.Add_Resize({
        param($sender, $e)
        try { $sender.Invalidate() } catch { }
    })
    return $list
}

function Remove-SetupUiSelectedApp {
    param($Ui)

    if (-not $Ui) { $Ui = $script:SetupUi }
    if (-not $Ui) { return $false }
    if (-not $Ui.Controls.ContainsKey('AppsList')) { return $false }
    $list = $Ui.Controls['AppsList']
    $index = Get-SetupUiListSelectedIndex $list
    if ($index -lt 0 -or $index -ge $Ui.Apps.Count) { return $false }
    $Ui.Apps.RemoveAt($index)
    return $true
}

# ---------------------------------------------------------------------
#  themed scroll host for the step detail area (replaces AutoScroll, so
#  the form never draws a white system scrollbar next to the content)
# ---------------------------------------------------------------------
function Get-SetupUiScrollHostMetrics {
    param($Pane)

    $tag = $Pane.Tag
    $width = $Pane.ClientSize.Width
    $height = $Pane.ClientSize.Height
    $contentHeight = 0
    try { $contentHeight = [int]$tag['ContentHeight'] } catch { }
    if ($contentHeight -lt 0) { $contentHeight = 0 }
    $maxScroll = 0
    if ($contentHeight -gt $height) { $maxScroll = $contentHeight - $height }
    $scroll = 0
    try { $scroll = [int]$tag['ScrollTop'] } catch { }
    if ($scroll -lt 0) { $scroll = 0 }
    if ($scroll -gt $maxScroll) { $scroll = $maxScroll }
    return @{
        Width         = $width
        Height        = $height
        ContentHeight = $contentHeight
        Needed        = ($contentHeight -gt $height)
        MaxScroll     = $maxScroll
        Scroll        = $scroll
        TrackX        = ($width - 9)
    }
}

function Get-SetupUiScrollHostThumb {
    param($Pane, $Metrics)

    if (-not $Metrics['Needed']) { return $null }
    $trackY = 4
    $trackH = [Math]::Max(1, ($Metrics['Height'] - 8))
    $thumbH = [int][Math]::Round($trackH * ($Metrics['Height'] / [double]$Metrics['ContentHeight']))
    if ($thumbH -lt 18) { $thumbH = 18 }
    if ($thumbH -gt $trackH) { $thumbH = $trackH }
    $span = $trackH - $thumbH
    $thumbY = $trackY
    if ($Metrics['MaxScroll'] -gt 0) {
        $thumbY = $trackY + [int][Math]::Round($span * ($Metrics['Scroll'] / [double]$Metrics['MaxScroll']))
    }
    return @{ X = $Metrics['TrackX']; Y = $thumbY; Width = 4; Height = $thumbH; TrackY = $trackY; TrackH = $trackH }
}

function Set-SetupUiScrollHostScroll {
    param($Pane, [int]$Value)

    if (-not $Pane -or -not $Pane.Tag) { return }
    $m = Get-SetupUiScrollHostMetrics $Pane
    if ($Value -lt 0) { $Value = 0 }
    if ($Value -gt [int]$m['MaxScroll']) { $Value = [int]$m['MaxScroll'] }
    $Pane.Tag['ScrollTop'] = $Value
    $inner = $null
    try { $inner = $Pane.Tag['Inner'] } catch { }
    if ($inner) { $inner.Top = (0 - $Value) }
    try { $Pane.Invalidate() } catch { }
}

function Scroll-SetupUiScrollHostBy {
    param($Pane, [int]$Delta)

    if (-not $Pane -or -not $Pane.Tag) { return }
    $m = Get-SetupUiScrollHostMetrics $Pane
    if (-not $m['Needed']) { return }
    Set-SetupUiScrollHostScroll $Pane ([int]$m['Scroll'] + $Delta)
}

function Update-SetupUiScrollHostLayout {
    param($Pane)

    if (-not $Pane -or -not $Pane.Tag) { return }
    $tag = $Pane.Tag
    $inner = $null
    $content = $null
    try { $inner = $tag['Inner'] } catch { }
    try { $content = $tag['Content'] } catch { }
    if (-not $inner -or -not $content) { return }

    $width = $Pane.ClientSize.Width
    $height = $Pane.ClientSize.Height
    if ($width -le 0 -or $height -le 0) { return }

    $inner.Width = $width
    $content.Width = $width
    $content.PerformLayout()
    $inner.PerformLayout()
    $contentHeight = [int]$content.PreferredSize.Height
    if ($content.Height -gt $contentHeight) { $contentHeight = [int]$content.Height }
    if ($contentHeight -le 0) { $contentHeight = 1 }

    $needed = ($contentHeight -gt $height)
    if ($needed) {
        $inner.Width = [Math]::Max(1, ($width - 12))
        $content.Width = $inner.Width
        $content.PerformLayout()
        $inner.PerformLayout()
        $contentHeight = [int]$content.PreferredSize.Height
        if ($content.Height -gt $contentHeight) { $contentHeight = [int]$content.Height }
    }
    if ($contentHeight -le 0) { $contentHeight = 1 }

    $inner.Height = $contentHeight
    $tag['ContentHeight'] = $contentHeight
    $tag['Needed'] = $needed

    $scroll = 0
    try { $scroll = [int]$tag['ScrollTop'] } catch { }
    $maxScroll = [Math]::Max(0, ($contentHeight - $height))
    if ($scroll -lt 0) { $scroll = 0 }
    if ($scroll -gt $maxScroll) { $scroll = $maxScroll }
    $tag['ScrollTop'] = $scroll
    $inner.Top = (0 - $scroll)
    try { $Pane.Invalidate() } catch { }
}

function Register-SetupUiScrollWheel {
    param($Control, [int]$Depth)

    if (-not $Control) { return }
    if ($Depth -gt 8) { return }
    $ownScroll = $false
    try {
        if ($Control -is [System.Windows.Forms.TextBox]) { $ownScroll = $true }
        if ($Control -is [System.Windows.Forms.RichTextBox]) { $ownScroll = $true }
        if ($Control.Tag -is [hashtable]) {
            if ($Control.Tag.ContainsKey('Rows')) { $ownScroll = $true }
            if ($Control.Tag.ContainsKey('Content')) { $ownScroll = $true }
        }
    } catch { }
    if (-not $ownScroll) {
        $Control.Add_MouseWheel({
            param($sender, $e)
            try {
                $state = $script:SetupUi
                if (-not $state -or -not $state.Controls.ContainsKey('DetailScroll')) { return }
                $pane = $state.Controls['DetailScroll']
                $m = Get-SetupUiScrollHostMetrics $pane
                if (-not $m['Needed']) { return }
                $steps = [int]($e.Delta / 120)
                if ($steps -eq 0) { if ($e.Delta -gt 0) { $steps = 1 } else { $steps = -1 } }
                Scroll-SetupUiScrollHostBy $pane (0 - ($steps * 120))
                try { $e.Handled = $true } catch { }
            } catch { }
        })
    }
    foreach ($child in @($Control.Controls)) { Register-SetupUiScrollWheel $child ($Depth + 1) }
}

function New-SetupUiScrollHost {
    param($Content)

    $ui = $script:SetupUi
    $hostPanel = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $hostPanel
    $hostPanel.BackColor = $ui.Colors.Surface
    $hostPanel.Margin = New-Object System.Windows.Forms.Padding(0)
    $hostPanel.TabStop = $true
    $hostPanel.Cursor = [System.Windows.Forms.Cursors]::Default

    $inner = New-Object System.Windows.Forms.Panel
    $inner.BackColor = $ui.Colors.Surface
    $inner.Margin = New-Object System.Windows.Forms.Padding(0)
    $inner.Location = New-Object System.Drawing.Point(0, 0)
    if ($Content) {
        $Content.Dock = [System.Windows.Forms.DockStyle]::Top
        $Content.Margin = New-Object System.Windows.Forms.Padding(0)
        $inner.Controls.Add($Content)
    }
    $hostPanel.Controls.Add($inner)

    $hostPanel.Tag = @{
        Content         = $Content
        Inner           = $inner
        ScrollTop       = 0
        ContentHeight   = 0
        Needed          = $false
        DragThumb       = $false
        DragStartY      = 0
        DragStartScroll = 0
    }
    try {
        $hostFlags = [int][System.Windows.Forms.ControlStyles]::Selectable
        $hostFlags = $hostFlags -bor [int][System.Windows.Forms.ControlStyles]::StandardClick
        $setStyle = [System.Windows.Forms.Control].GetMethod('SetStyle', [System.Reflection.BindingFlags]'Instance,NonPublic')
        if ($setStyle) { [void]$setStyle.Invoke($hostPanel, @([System.Windows.Forms.ControlStyles]$hostFlags, $true)) }
    } catch { }

    $hostPanel.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state -or -not $sender.Tag) { return }
            $colors = $state.Colors
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.Clear($sender.BackColor)
            $m = Get-SetupUiScrollHostMetrics $sender
            if ($m['Needed']) {
                $trackX = [int]$m['TrackX']
                $trackH = [Math]::Max(1, ([int]$m['Height'] - 8))
                $trackBrush = New-Object System.Drawing.SolidBrush($colors.Line)
                try { Fill-SetupUiRoundRect $g $trackBrush $trackX 4 4 $trackH 2 } finally { $trackBrush.Dispose() }
                $thumb = Get-SetupUiScrollHostThumb $sender $m
                if ($thumb) {
                    $thumbBrush = New-Object System.Drawing.SolidBrush($colors.Accent)
                    try { Fill-SetupUiRoundRect $g $thumbBrush ([int]$thumb['X']) ([int]$thumb['Y']) 4 ([int]$thumb['Height']) 2 } finally { $thumbBrush.Dispose() }
                }
            }
        } catch { }
    })
    $hostPanel.Add_Resize({
        param($sender, $e)
        try { Update-SetupUiScrollHostLayout $sender } catch { }
    })
    $hostPanel.Add_MouseMove({
        param($sender, $e)
        try {
            if (-not $sender.Tag) { return }
            $tag = $sender.Tag
            if ([bool]$tag['DragThumb']) {
                $m = Get-SetupUiScrollHostMetrics $sender
                $thumb = Get-SetupUiScrollHostThumb $sender $m
                if ($thumb) {
                    $span = [int]$thumb['TrackH'] - [int]$thumb['Height']
                    if ($span -gt 0) {
                        $delta = $e.Y - [int]$tag['DragStartY']
                        $value = [int]$tag['DragStartScroll'] + [int][Math]::Round(($delta / [double]$span) * [int]$m['MaxScroll'])
                        Set-SetupUiScrollHostScroll $sender $value
                    }
                }
            }
        } catch { }
    })
    $hostPanel.Add_MouseDown({
        param($sender, $e)
        try {
            if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
            if (-not $sender.Tag) { return }
            $m = Get-SetupUiScrollHostMetrics $sender
            if (-not $m['Needed']) { return }
            if ($e.X -lt ([int]$m['TrackX'] - 3)) { return }
            $tag = $sender.Tag
            $thumb = Get-SetupUiScrollHostThumb $sender $m
            if ($thumb) {
                if ($e.Y -ge [int]$thumb['Y'] -and $e.Y -le ([int]$thumb['Y'] + [int]$thumb['Height'])) {
                    $tag['DragThumb'] = $true
                    $tag['DragStartY'] = $e.Y
                    $tag['DragStartScroll'] = [int]$m['Scroll']
                    try { $sender.Capture = $true } catch { }
                } elseif ($e.Y -lt [int]$thumb['Y']) {
                    Scroll-SetupUiScrollHostBy $sender (0 - [int]$m['Height'])
                } else {
                    Scroll-SetupUiScrollHostBy $sender ([int]$m['Height'])
                }
            }
        } catch { }
    })
    $hostPanel.Add_MouseUp({
        param($sender, $e)
        try { if ($sender.Tag) { $sender.Tag['DragThumb'] = $false }; $sender.Capture = $false } catch { }
    })
    $hostPanel.Add_MouseWheel({
        param($sender, $e)
        try {
            if (-not $sender.Tag) { return }
            $m = Get-SetupUiScrollHostMetrics $sender
            if (-not $m['Needed']) { return }
            $steps = [int]($e.Delta / 120)
            if ($steps -eq 0) { if ($e.Delta -gt 0) { $steps = 1 } else { $steps = -1 } }
            Scroll-SetupUiScrollHostBy $sender (0 - ($steps * 120))
            try { $e.Handled = $true } catch { }
        } catch { }
    })
    $hostPanel.Add_KeyDown({
        param($sender, $e)
        try {
            if (-not $sender.Tag) { return }
            $m = Get-SetupUiScrollHostMetrics $sender
            if (-not $m['Needed']) { return }
            $page = [Math]::Max(1, ([int]$m['Height'] - 40))
            $handled = $true
            if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Up) { Scroll-SetupUiScrollHostBy $sender (-40) }
            elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::Down) { Scroll-SetupUiScrollHostBy $sender 40 }
            elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::PageUp) { Scroll-SetupUiScrollHostBy $sender (0 - $page) }
            elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::PageDown) { Scroll-SetupUiScrollHostBy $sender $page }
            elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::Home) { Set-SetupUiScrollHostScroll $sender 0 }
            elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::End) { Set-SetupUiScrollHostScroll $sender ([int]$m['MaxScroll']) }
            else { $handled = $false }
            if ($handled) {
                $e.Handled = $true
                $e.SuppressKeyPress = $true
            }
        } catch { }
    })
    return $hostPanel
}

# ---------------------------------------------------------------------
#  themed drop-down (replaces the system ComboBox: no white system glyph)
# ---------------------------------------------------------------------
function Close-SetupUiSelectPopup {
    param($Select)

    if (-not $Select -or -not $Select.Tag) { return }
    $tag = $Select.Tag
    $popup = $null
    try { $popup = $tag['Popup'] } catch { }
    if (-not $popup) { return }
    $tag['Popup'] = $null
    try { $tag['ClosedAt'] = [DateTime]::Now } catch { }
    # keep the form hidden until the next open / destroy: disposing a form from
    # inside its own Deactivate handler is not safe
    try { $tag['Retired'] = $popup } catch { }
    try { $popup.Hide() } catch { }
    try { $Select.Invalidate() } catch { }
}

function Set-SetupUiSelectIndex {
    param($Select, [int]$Index, [bool]$Notify)

    if (-not $Select -or -not $Select.Tag) { return }
    $tag = $Select.Tag
    $items = @($tag['Items'])
    $count = $items.Count
    if ($count -eq 0) { $Index = -1 }
    elseif ($Index -lt 0) { $Index = 0 }
    elseif ($Index -ge $count) { $Index = $count - 1 }

    if ([int]$tag['SelectedIndex'] -eq $Index) {
        try { $Select.Invalidate() } catch { }
        return
    }
    $tag['SelectedIndex'] = $Index
    try { $Select.Invalidate() } catch { }

    if ($Notify) {
        $change = $null
        try { $change = $tag['OnChange'] } catch { }
        if ($change) {
            $text = ''
            if ($Index -ge 0 -and $Index -lt $count) { $text = [string]$items[$Index] }
            try { & $change $Index $text } catch { }
        }
    }
}

function Open-SetupUiSelectPopup {
    param($Select)

    if (-not $Select -or -not $Select.Tag) { return }
    $ui = $script:SetupUi
    if (-not $ui) { return }
    $tag = $Select.Tag
    try { if ($tag['Popup']) { return } } catch { }

    $items = @($tag['Items'])
    if ($items.Count -eq 0) { return }
    $colors = $ui.Colors

    # dispose the previous hidden popup outside of its own event handlers
    try {
        if ($tag['Retired']) {
            try { $tag['Retired'].Dispose() } catch { }
            $tag['Retired'] = $null
        }
    } catch { }

    $rowHeight = 30
    $visible = $items.Count
    if ($visible -gt 8) { $visible = 8 }
    $width = $Select.Width
    if ($width -lt 180) { $width = 180 }

    $popup = $null
    $list = $null
    try {
        $popup = New-Object System.Windows.Forms.Form
        $popup.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
        $popup.ShowInTaskbar = $false
        $popup.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
        $popup.BackColor = $colors.Surface
        $popup.ClientSize = New-Object System.Drawing.Size($width, (($visible * $rowHeight) + 10))
        $popup.KeyPreview = $true
        $popup.Tag = @{ Select = $Select }
        $popup.Add_Paint({
            param($sender, $e)
            try {
                $state = $script:SetupUi
                if (-not $state) { return }
                $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
                try {
                    $w = $sender.ClientSize.Width - 1
                    $h = $sender.ClientSize.Height - 1
                    if ($w -gt 0 -and $h -gt 0) { $e.Graphics.DrawRectangle($pen, 0, 0, $w, $h) }
                } finally { $pen.Dispose() }
            } catch { }
        })
        $popup.Add_Deactivate({
            param($sender, $e)
            try {
                $select = $null
                if ($sender.Tag) { $select = $sender.Tag['Select'] }
                Close-SetupUiSelectPopup $select
            } catch { }
        })
        $popup.Add_KeyDown({
            param($sender, $e)
            try {
                $select = $null
                if ($sender.Tag) { $select = $sender.Tag['Select'] }
                if (-not $select) { return }
                if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
                    Close-SetupUiSelectPopup $select
                    try { [void]$select.Focus() } catch { }
                    $e.Handled = $true
                    $e.SuppressKeyPress = $true
                }
            } catch { }
        })

        $rows = @()
        foreach ($item in $items) { $rows += @{ Text = [string]$item } }
        $list = New-SetupUiList -Rows $rows -Height $popup.ClientSize.Height -Selectable $true -RowHeight $rowHeight -FontKey 'Body' -SelectedIndex ([int]$tag['SelectedIndex'])
        $list.Dock = [System.Windows.Forms.DockStyle]::Fill
        $list.Tag['Select'] = $Select
        try { Set-SetupUiListSelectedIndex $list ([int]$tag['SelectedIndex']) $true } catch { }

        $list.Add_MouseUp({
            param($sender, $e)
            try {
                if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
                $select = $null
                if ($sender.Tag) { $select = $sender.Tag['Select'] }
                if (-not $select) { return }
                $index = Get-SetupUiListSelectedIndex $sender
                if ($index -lt 0) { return }
                Set-SetupUiSelectIndex $select $index $true
                Close-SetupUiSelectPopup $select
                try { [void]$select.Focus() } catch { }
            } catch { }
        })
        $list.Add_KeyDown({
            param($sender, $e)
            try {
                $select = $null
                if ($sender.Tag) { $select = $sender.Tag['Select'] }
                if (-not $select) { return }
                if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
                    Close-SetupUiSelectPopup $select
                    try { [void]$select.Focus() } catch { }
                    $e.Handled = $true
                    $e.SuppressKeyPress = $true
                } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
                    $index = Get-SetupUiListSelectedIndex $sender
                    if ($index -ge 0) { Set-SetupUiSelectIndex $select $index $true }
                    Close-SetupUiSelectPopup $select
                    try { [void]$select.Focus() } catch { }
                    $e.Handled = $true
                    $e.SuppressKeyPress = $true
                }
            } catch { }
        })

        $popup.Controls.Add($list)

        # position below the field, flip above when there is no room
        $point = $Select.PointToScreen((New-Object System.Drawing.Point(0, $Select.Height)))
        $area = [System.Windows.Forms.Screen]::FromPoint($point).WorkingArea
        $x = $point.X
        $y = $point.Y
        if (($x + $popup.Width) -gt $area.Right) { $x = $area.Right - $popup.Width }
        if ($x -lt $area.Left) { $x = $area.Left }
        if (($y + $popup.Height) -gt $area.Bottom) {
            $above = $Select.PointToScreen((New-Object System.Drawing.Point(0, 0)))
            $y = $above.Y - $popup.Height
        }
        if ($y -lt $area.Top) { $y = $area.Top }
        $popup.Location = New-Object System.Drawing.Point($x, $y)

        $tag['Popup'] = $popup
        $owner = $null
        try { $owner = $Select.FindForm() } catch { }
        if ($owner) { $popup.Show($owner) } else { $popup.Show() }
        try { [void]$list.Focus() } catch { }
        try { $Select.Invalidate() } catch { }
    } catch {
        try { if ($list) { $list.Dispose() } } catch { }
        try { if ($popup) { $popup.Dispose() } } catch { }
        try { $tag['Popup'] = $null } catch { }
    }
}

function New-SetupUiSelect {
    param([string[]]$Items, [int]$SelectedIndex, $OnChange)

    $ui = $script:SetupUi
    $select = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $select
    $select.Height = 34
    $select.BackColor = $ui.Colors.Surface
    $select.Cursor = [System.Windows.Forms.Cursors]::Hand
    $select.Margin = New-Object System.Windows.Forms.Padding(0)
    $select.TabStop = $true
    $select.Tag = @{
        Items = @($Items)
        SelectedIndex = $SelectedIndex
        Hover = $false
        Popup = $null
        Retired = $null
        ClosedAt = [DateTime]::MinValue
        OnChange = $OnChange
    }
    try {
        $selectFlags = [int][System.Windows.Forms.ControlStyles]::Selectable
        $selectFlags = $selectFlags -bor [int][System.Windows.Forms.ControlStyles]::StandardClick
        $setStyle = [System.Windows.Forms.Control].GetMethod('SetStyle', [System.Reflection.BindingFlags]'Instance,NonPublic')
        if ($setStyle) { [void]$setStyle.Invoke($select, @([System.Windows.Forms.ControlStyles]$selectFlags, $true)) }
    } catch { }

    $select.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state -or -not $sender.Tag) { return }
            $colors = $state.Colors
            $tag = $sender.Tag
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.Clear($sender.BackColor)
            $w = $sender.Width
            $h = $sender.Height

            $brush = New-Object System.Drawing.SolidBrush($colors.Surface)
            try { Fill-SetupUiRoundRect $g $brush 0.5 0.5 ($w - 1) ($h - 1) 6 } finally { $brush.Dispose() }

            $border = $colors.Line
            $open = $false
            try { if ($tag['Popup']) { $open = $true } } catch { }
            if ($sender.Focused -or $open) { $border = $colors.Accent }
            $pen = New-Object System.Drawing.Pen($border, 1)
            try { Draw-SetupUiRoundRect $g $pen 0.5 0.5 ($w - 1) ($h - 1) 6 } finally { $pen.Dispose() }

            $items = @($tag['Items'])
            $index = [int]$tag['SelectedIndex']
            $text = ''
            if ($index -ge 0 -and $index -lt $items.Count) { $text = [string]$items[$index] }

            $flags = [int][System.Windows.Forms.TextFormatFlags]::SingleLine
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::VerticalCenter
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::EndEllipsis
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::NoPrefix
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::Left
            $textRect = New-Object System.Drawing.Rectangle(14, 0, [Math]::Max(10, ($w - 44)), $h)
            [System.Windows.Forms.TextRenderer]::DrawText($g, $text, (Get-SetupUiFont 'Body'), $textRect, $colors.Ink, [System.Windows.Forms.TextFormatFlags]$flags)

            # hand drawn chevron (gold), no system drop-down button
            $cx = [single]($w - 21)
            $cy = [single]($h / 2.0)
            $chevPen = New-Object System.Drawing.Pen($colors.Accent, 2)
            try {
                $chevPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                $chevPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                $g.DrawLine($chevPen, ($cx - 5), ($cy - 3), $cx, ($cy + 3))
                $g.DrawLine($chevPen, $cx, ($cy + 3), ($cx + 5), ($cy - 3))
            } finally { $chevPen.Dispose() }
        } catch { }
    })
    $select.Add_MouseEnter({
        param($sender, $e)
        try { if ($sender.Tag) { $sender.Tag['Hover'] = $true }; $sender.Invalidate() } catch { }
    })
    $select.Add_MouseLeave({
        param($sender, $e)
        try { if ($sender.Tag) { $sender.Tag['Hover'] = $false }; $sender.Invalidate() } catch { }
    })
    $select.Add_MouseDown({
        param($sender, $e)
        try {
            if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
            if (-not $sender.Tag) { return }
            if ($sender.Tag['Popup']) {
                Close-SetupUiSelectPopup $sender
                return
            }
            # a click that just closed the popup must not re-open it at once
            $since = ([DateTime]::Now - [DateTime]$sender.Tag['ClosedAt']).TotalMilliseconds
            if ($since -lt 250) { return }
            try { [void]$sender.Focus() } catch { }
            Open-SetupUiSelectPopup $sender
        } catch { }
    })
    $select.Add_KeyDown({
        param($sender, $e)
        try {
            if (-not $sender.Tag) { return }
            $tag = $sender.Tag
            $count = @($tag['Items']).Count
            if ($count -eq 0) { return }
            if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Down) {
                $index = [int]$tag['SelectedIndex'] + 1
                if ($index -ge $count) { $index = $count - 1 }
                Set-SetupUiSelectIndex $sender $index $true
                $e.Handled = $true
                $e.SuppressKeyPress = $true
            } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::Up) {
                $index = [int]$tag['SelectedIndex'] - 1
                if ($index -lt 0) { $index = 0 }
                Set-SetupUiSelectIndex $sender $index $true
                $e.Handled = $true
                $e.SuppressKeyPress = $true
            } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter -or $e.KeyCode -eq [System.Windows.Forms.Keys]::Space) {
                Open-SetupUiSelectPopup $sender
                $e.Handled = $true
                $e.SuppressKeyPress = $true
            } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
                Close-SetupUiSelectPopup $sender
                $e.Handled = $true
                $e.SuppressKeyPress = $true
            }
        } catch { }
    })
    $select.Add_GotFocus({
        param($sender, $e)
        try { $sender.Invalidate() } catch { }
    })
    $select.Add_LostFocus({
        param($sender, $e)
        try { $sender.Invalidate() } catch { }
    })
    $select.Add_HandleDestroyed({
        param($sender, $e)
        try {
            Close-SetupUiSelectPopup $sender
            if ($sender.Tag -and $sender.Tag['Retired']) {
                try { $sender.Tag['Retired'].Dispose() } catch { }
                $sender.Tag['Retired'] = $null
            }
        } catch { }
    })
    return $select
}

# ---------------------------------------------------------------------
#  themed menu popup (small action menus, e.g. app templates)
#  Same look and behaviour as the themed drop-down above, but rows can be
#  disabled and picking a row calls back instead of setting a selection.
# ---------------------------------------------------------------------
function Close-SetupUiMenuPopup {
    param($Anchor)

    if (-not $Anchor -or -not $Anchor.Tag) { return }
    $tag = $Anchor.Tag
    $popup = $null
    try { $popup = $tag['MenuPopup'] } catch { }
    if (-not $popup) { return }
    $tag['MenuPopup'] = $null
    try { $tag['MenuClosedAt'] = [DateTime]::Now } catch { }
    # keep the form hidden until the next open / destroy (same pattern as
    # the select popup: no Dispose from inside the popup's own handlers)
    try { $tag['MenuRetired'] = $popup } catch { }
    try { $popup.Hide() } catch { }
    try { $Anchor.Invalidate() } catch { }
}

function Open-SetupUiMenuPopup {
    param($Anchor, $Rows, $OnPick)

    if (-not $Anchor -or -not $Rows) { return }
    $ui = $script:SetupUi
    if (-not $ui) { return }
    $rows = @($Rows)
    if ($rows.Count -eq 0) { return }
    $tag = $Anchor.Tag
    if (-not $tag) { return }
    try { if ($tag['MenuPopup']) { return } } catch { }
    $colors = $ui.Colors

    # dispose the previous hidden popup outside of its own event handlers
    try {
        if ($tag['MenuRetired']) {
            try { $tag['MenuRetired'].Dispose() } catch { }
            $tag['MenuRetired'] = $null
        }
    } catch { }

    $rowHeight = 32
    $width = [int]$Anchor.Width
    if ($width -lt 200) { $width = 200 }

    $popup = $null
    $list = $null
    try {
        $popup = New-Object System.Windows.Forms.Form
        $popup.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
        $popup.ShowInTaskbar = $false
        $popup.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
        $popup.BackColor = $colors.Surface
        $popup.Padding = New-Object System.Windows.Forms.Padding(1, 4, 1, 4)
        $popup.ClientSize = New-Object System.Drawing.Size($width, (($rows.Count * $rowHeight) + 8))
        $popup.KeyPreview = $true
        $popup.Tag = @{ Anchor = $Anchor }
        $popup.Add_Paint({
            param($sender, $e)
            try {
                $state = $script:SetupUi
                if (-not $state) { return }
                $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
                try {
                    $w = $sender.ClientSize.Width - 1
                    $h = $sender.ClientSize.Height - 1
                    if ($w -gt 0 -and $h -gt 0) { $e.Graphics.DrawRectangle($pen, 0, 0, $w, $h) }
                } finally { $pen.Dispose() }
            } catch { }
        })
        $popup.Add_Deactivate({
            param($sender, $e)
            try {
                $anchor = $null
                if ($sender.Tag) { $anchor = $sender.Tag['Anchor'] }
                Close-SetupUiMenuPopup $anchor
            } catch { }
        })
        $popup.Add_KeyDown({
            param($sender, $e)
            try {
                if ($e.KeyCode -ne [System.Windows.Forms.Keys]::Escape) { return }
                $anchor = $null
                if ($sender.Tag) { $anchor = $sender.Tag['Anchor'] }
                Close-SetupUiMenuPopup $anchor
                try { [void]$anchor.Focus() } catch { }
                $e.Handled = $true
                $e.SuppressKeyPress = $true
            } catch { }
        })

        $list = New-Object System.Windows.Forms.ListBox
        $list.BorderStyle = [System.Windows.Forms.BorderStyle]::None
        $list.BackColor = $colors.Surface
        $list.ForeColor = $colors.Ink
        $list.Font = Get-SetupUiFont 'Body'
        $list.DrawMode = [System.Windows.Forms.DrawMode]::OwnerDrawFixed
        $list.ItemHeight = $rowHeight
        $list.IntegralHeight = $false
        $list.Dock = [System.Windows.Forms.DockStyle]::Fill
        $list.Tag = @{ Anchor = $Anchor; Hover = -1; Rows = $rows; OnPick = $OnPick }
        foreach ($row in $rows) {
            $text = ''
            try { $text = [string]$row['Text'] } catch { }
            [void]$list.Items.Add($text)
        }

        $list.Add_DrawItem({
            param($sender, $e)
            try {
                if ($e.Index -lt 0) { return }
                $state = $script:SetupUi
                if (-not $state -or -not $sender.Tag) { return }
                $colors = $state.Colors
                $rows = @($sender.Tag['Rows'])
                $enabled = $true
                if ($e.Index -lt $rows.Count) {
                    try { $enabled = [bool]$rows[$e.Index]['Enabled'] } catch { }
                }
                $g = $e.Graphics
                $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
                $bounds = $e.Bounds
                $hover = -1
                try { $hover = [int]$sender.Tag['Hover'] } catch { }
                $fill = $colors.Surface
                if ($enabled -and $e.Index -eq $hover) { $fill = $colors.SurfaceHi }
                $brush = New-Object System.Drawing.SolidBrush($fill)
                try { $g.FillRectangle($brush, $bounds) } finally { $brush.Dispose() }
                $ink = $colors.Ink
                if (-not $enabled) { $ink = $colors.Idle }
                $flags = [int][System.Windows.Forms.TextFormatFlags]::SingleLine
                $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::VerticalCenter
                $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::EndEllipsis
                $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::NoPrefix
                $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::Left
                $textRect = New-Object System.Drawing.Rectangle(($bounds.X + 14), $bounds.Y, [Math]::Max(10, ($bounds.Width - 22)), $bounds.Height)
                [System.Windows.Forms.TextRenderer]::DrawText($g, [string]$sender.Items[$e.Index], (Get-SetupUiFont 'Body'), $textRect, $ink, [System.Windows.Forms.TextFormatFlags]$flags)
            } catch { }
        })
        $list.Add_MouseMove({
            param($sender, $e)
            try {
                $index = $sender.IndexFromPoint($e.Location)
                if ($index -lt 0) { $index = -1 }
                if ([int]$sender.Tag['Hover'] -ne $index) {
                    $sender.Tag['Hover'] = $index
                    $sender.Invalidate()
                }
            } catch { }
        })
        $list.Add_MouseLeave({
            param($sender, $e)
            try {
                $sender.Tag['Hover'] = -1
                $sender.Invalidate()
            } catch { }
        })
        $list.Add_MouseUp({
            param($sender, $e)
            try {
                if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
                $index = $sender.IndexFromPoint($e.Location)
                if ($index -lt 0) { return }
                $rows = @($sender.Tag['Rows'])
                if ($index -ge $rows.Count) { return }
                $row = $rows[$index]
                $enabled = $true
                try { $enabled = [bool]$row['Enabled'] } catch { }
                if (-not $enabled) { return }
                $anchor = $null
                try { $anchor = $sender.Tag['Anchor'] } catch { }
                $pick = $null
                try { $pick = $sender.Tag['OnPick'] } catch { }
                Close-SetupUiMenuPopup $anchor
                if ($pick) { & $pick $row }
            } catch { }
        })
        $list.Add_KeyDown({
            param($sender, $e)
            try {
                if (-not $sender.Tag) { return }
                $anchor = $sender.Tag['Anchor']
                if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
                    Close-SetupUiMenuPopup $anchor
                    try { [void]$anchor.Focus() } catch { }
                    $e.Handled = $true
                    $e.SuppressKeyPress = $true
                } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
                    $index = $sender.SelectedIndex
                    $rows = @($sender.Tag['Rows'])
                    $enabled = $false
                    if ($index -ge 0 -and $index -lt $rows.Count) {
                        try { $enabled = [bool]$rows[$index]['Enabled'] } catch { }
                    }
                    if (-not $enabled) { return }
                    $row = $rows[$index]
                    $pick = $sender.Tag['OnPick']
                    Close-SetupUiMenuPopup $anchor
                    if ($pick) { & $pick $row }
                    $e.Handled = $true
                    $e.SuppressKeyPress = $true
                }
            } catch { }
        })

        $popup.Controls.Add($list)

        # position below the anchor, flip above when there is no room
        $point = $Anchor.PointToScreen((New-Object System.Drawing.Point(0, $Anchor.Height)))
        $area = [System.Windows.Forms.Screen]::FromPoint($point).WorkingArea
        $x = $point.X
        $y = $point.Y
        if (($x + $popup.Width) -gt $area.Right) { $x = $area.Right - $popup.Width }
        if ($x -lt $area.Left) { $x = $area.Left }
        if (($y + $popup.Height) -gt $area.Bottom) {
            $above = $Anchor.PointToScreen((New-Object System.Drawing.Point(0, 0)))
            $y = $above.Y - $popup.Height
        }
        if ($y -lt $area.Top) { $y = $area.Top }
        $popup.Location = New-Object System.Drawing.Point($x, $y)

        $tag['MenuPopup'] = $popup
        $owner = $null
        try { $owner = $Anchor.FindForm() } catch { }
        if ($owner) { $popup.Show($owner) } else { $popup.Show() }
        try { [void]$list.Focus() } catch { }
    } catch {
        try { if ($list) { $list.Dispose() } } catch { }
        try { if ($popup) { $popup.Dispose() } } catch { }
        try { $tag['MenuPopup'] = $null } catch { }
    }
}

function New-SetupUiTextBlock {
    param([string]$Text, [int]$Height, $Font, $Color, [int]$TopMargin, [int]$BottomMargin, [int]$LeftMargin)

    $ui = $script:SetupUi
    $label = New-Object System.Windows.Forms.Label
    $label.Text = [string]$Text
    $label.AutoSize = $false
    $label.Dock = [System.Windows.Forms.DockStyle]::Top
    $label.Height = $Height
    if ($Font) { $label.Font = $Font }
    if ($Color) { $label.ForeColor = $Color } else { $label.ForeColor = $ui.Colors.Ink }
    $label.BackColor = $ui.Colors.Surface
    $label.TextAlign = [System.Drawing.ContentAlignment]::TopLeft
    $label.UseMnemonic = $false
    $label.Margin = New-Object System.Windows.Forms.Padding($LeftMargin, $TopMargin, 0, $BottomMargin)
    return $label
}

# ---------------------------------------------------------------------
#  detail builders
# ---------------------------------------------------------------------
function Update-SetupUiStepDetail {
    $ui = $script:SetupUi
    if (-not $ui) { return }
    $card = $null
    if ($ui.Controls.ContainsKey('Detail')) { $card = $ui.Controls['Detail'] }
    if (-not $card) { return }
    $colors = $ui.Colors

    foreach ($key in @('AppsList', 'PwdUser', 'PwdPass', 'PwdShow', 'AudioCombo', 'DetailScroll')) {
        if ($ui.Controls.ContainsKey($key)) { $ui.Controls.Remove($key) }
    }

    try { $card.SuspendLayout() } catch { }
    try {
        while ($card.Controls.Count -gt 0) {
            $child = $card.Controls[0]
            $card.Controls.RemoveAt(0)
            try { $child.Dispose() } catch { }
        }
    } catch { }

    $index = $ui.CurrentIndex
    if ($index -lt 0 -or $index -ge $ui.Steps.Count) {
        try { $card.ResumeLayout($true) } catch { }
        return
    }
    $step = $ui.Steps[$index]
    $stepId = [string]$step.Id

    if ($ui.Controls.ContainsKey('Title') -and $ui.Controls['Title']) {
        $ui.Controls['Title'].Text = Get-SetupUiStepTitle $step
    }
    if ($ui.Controls.ContainsKey('Desc') -and $ui.Controls['Desc']) {
        $ui.Controls['Desc'].Text = Get-SetupUiStepDesc $step
    }

    $table = New-Object System.Windows.Forms.TableLayoutPanel
    $table.Dock = [System.Windows.Forms.DockStyle]::Top
    $table.AutoSize = $true
    $table.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $table.ColumnCount = 1
    $table.RowCount = 0
    $table.GrowStyle = [System.Windows.Forms.TableLayoutPanelGrowStyle]::AddRows
    $table.BackColor = $colors.Surface
    [void]$table.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))

    $scrollHost = New-SetupUiScrollHost -Content $table
    $scrollHost.Dock = [System.Windows.Forms.DockStyle]::Fill
    $card.Controls.Add($scrollHost)
    $ui.Controls['DetailScroll'] = $scrollHost

    # ---- step specific block ----
    if ($stepId -eq 'apps') {
        $table.Controls.Add((New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.apps.hint') -Height 34 -Font (Get-SetupUiFont 'Small') -Color $colors.Muted -TopMargin 0 -BottomMargin 8 -LeftMargin 0))
        $table.Controls.Add((New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.apps.existing' @($ui.ExistingAppCount)) -Height 20 -Font (Get-SetupUiFont 'SmallBold') -Color $colors.Muted -TopMargin 0 -BottomMargin 4 -LeftMargin 0))

        $appRows = @()
        foreach ($app in $ui.Apps) {
            $name = ''
            $path = ''
            try { $name = [string]$app.Name } catch { }
            try { $path = [string]$app.Path } catch { }
            $label = $name
            if (-not $label) { $label = $path }
            $sub = ''
            if ($path -and $path -ne $label) { $sub = $path }
            $appRows += @{ Text = $label; Sub = $sub }
        }

        $appList = New-SetupUiList -Rows $appRows -Height 118 -EmptyText (Get-SetupUiText 'ui.apps.empty') -Selectable $true -RowHeight 26 -FontKey 'Body'
        $appList.Dock = [System.Windows.Forms.DockStyle]::Top
        $appList.Margin = New-Object System.Windows.Forms.Padding(0, 0, 12, 8)
        $table.Controls.Add($appList)
        $ui.Controls['AppsList'] = $appList

        $flow = New-Object System.Windows.Forms.FlowLayoutPanel
        $flow.Dock = [System.Windows.Forms.DockStyle]::Top
        $flow.Height = 38
        $flow.WrapContents = $false
        $flow.BackColor = $colors.Surface
        $flow.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $flow.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)

        $btnAdd = New-SetupUiButton -Text (Get-SetupUiText 'ui.apps.add') -Width 128 -Primary $false -Height 34
        $btnAdd.Add_Click({
            try {
                $state = $script:SetupUi
                if (-not $state) { return }
                $dialog = New-Object System.Windows.Forms.OpenFileDialog
                $dialog.Title = Get-SetupUiText 'ui.apps.addTitle'
                $dialog.Filter = Get-SetupUiText 'ui.apps.filter'
                $dialog.CheckFileExists = $true
                $dialog.Multiselect = $false
                if ($dialog.ShowDialog($state.Controls['Form']) -eq [System.Windows.Forms.DialogResult]::OK) {
                    $name = [System.IO.Path]::GetFileNameWithoutExtension($dialog.FileName)
                    if (-not $name) { $name = 'app' }
                    $existing = $null
                    foreach ($entry in $state.Apps) {
                        if ($entry.Name -eq $name) { $existing = $entry }
                    }
                    if ($existing) { $existing.Path = [string]$dialog.FileName }
                    else { [void]$state.Apps.Add(@{ Name = $name; Path = [string]$dialog.FileName; AutoDetach = $false }) }
                    Update-SetupUiStepDetail
                }
            } catch { Handle-SetupUiError $_ }
        })

        $btnRemove = New-SetupUiButton -Text (Get-SetupUiText 'ui.apps.remove') -Width 116 -Primary $false -Height 34
        $btnRemove.Add_Click({
            try {
                $state = $script:SetupUi
                if (-not $state) { return }
                if (Remove-SetupUiSelectedApp $state) { Update-SetupUiStepDetail }
            } catch { Handle-SetupUiError $_ }
        })

        $btnTemplates = New-SetupUiButton -Text (Get-SetupUiText 'ui.apps.templates') -Width 116 -Primary $false -Height 34
        $btnTemplates.Add_Click({
            param($sender, $eventArgs)
            try {
                $state = $script:SetupUi
                if (-not $state) { return }
                if (-not $sender -or -not $sender.Tag) { return }
                # a click that just closed the menu must not re-open it at once
                try {
                    $closedAt = [DateTime]$sender.Tag['MenuClosedAt']
                    if (([DateTime]::Now - $closedAt).TotalMilliseconds -lt 250) { return }
                } catch { }
                if ($sender.Tag['MenuPopup']) { return }
                $rows = @()
                foreach ($template in @(Get-SetupUiAppTemplates)) {
                    $enabled = $true
                    $required = ''
                    try { $required = [string]$template.RequiresFile } catch { }
                    if ($required) {
                        $enabled = $false
                        try { $enabled = Test-Path -LiteralPath $required } catch { $enabled = $false }
                    }
                    $rows += @{
                        Text = [string]$template.Name
                        Enabled = $enabled
                        Template = $template
                    }
                }
                $onPick = {
                    param($row)
                    try {
                        Add-SetupUiAppTemplate $row['Template']
                        Update-SetupUiStepDetail
                    } catch { Handle-SetupUiError $_ }
                }
                Open-SetupUiMenuPopup -Anchor $sender -Rows $rows -OnPick $onPick
            } catch { Handle-SetupUiError $_ }
        })
        $btnTemplates.Add_HandleDestroyed({
            param($sender, $e)
            try {
                Close-SetupUiMenuPopup $sender
                if ($sender.Tag -and $sender.Tag['MenuRetired']) {
                    try { $sender.Tag['MenuRetired'].Dispose() } catch { }
                    $sender.Tag['MenuRetired'] = $null
                }
            } catch { }
        })

        [void]$flow.Controls.Add($btnAdd)
        [void]$flow.Controls.Add($btnRemove)
        [void]$flow.Controls.Add($btnTemplates)
        $table.Controls.Add($flow)
    }
    elseif ($stepId -eq 'password') {
        $grid = New-Object System.Windows.Forms.TableLayoutPanel
        $grid.Dock = [System.Windows.Forms.DockStyle]::Top
        $grid.Height = 92
        $grid.ColumnCount = 3
        $grid.RowCount = 2
        $grid.BackColor = $colors.Surface
        $grid.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
        [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 82)))
        [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 128)))
        [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 42)))
        [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 42)))

        $lblUser = New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.password.user') -Height 34 -Font (Get-SetupUiFont 'Body') -Color $colors.Ink -TopMargin 4 -BottomMargin 4 -LeftMargin 0
        $lblUser.Dock = [System.Windows.Forms.DockStyle]::Fill
        $lblUser.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
        $grid.Controls.Add($lblUser, 0, 0)

        $userField = New-SetupUiField -Height 34 -PaddingLeft 10 -PaddingTop 6
        $userField.Dock = [System.Windows.Forms.DockStyle]::Fill
        $userField.Margin = New-Object System.Windows.Forms.Padding(0, 4, 10, 4)
        $tbUser = New-Object System.Windows.Forms.TextBox
        $tbUser.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tbUser.BorderStyle = [System.Windows.Forms.BorderStyle]::None
        $tbUser.BackColor = $colors.Input
        $tbUser.ForeColor = $colors.Ink
        $tbUser.Font = Get-SetupUiFont 'Body'
        $tbUser.Text = [string]$ui.Credentials.Username
        $tbUser.Margin = New-Object System.Windows.Forms.Padding(0)
        $tbUser.Add_TextChanged({
            try {
                $state = $script:SetupUi
                if ($state -and $state.Controls.ContainsKey('PwdUser')) {
                    $state.Credentials.Username = [string]$state.Controls['PwdUser'].Text
                }
            } catch { }
        })
        $userField.Controls.Add($tbUser)
        $grid.Controls.Add($userField, 1, 0)
        $ui.Controls['PwdUser'] = $tbUser

        $lblPass = New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.password.pass') -Height 34 -Font (Get-SetupUiFont 'Body') -Color $colors.Ink -TopMargin 4 -BottomMargin 4 -LeftMargin 0
        $lblPass.Dock = [System.Windows.Forms.DockStyle]::Fill
        $lblPass.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
        $grid.Controls.Add($lblPass, 0, 1)

        $passField = New-SetupUiField -Height 34 -PaddingLeft 10 -PaddingTop 6
        $passField.Dock = [System.Windows.Forms.DockStyle]::Fill
        $passField.Margin = New-Object System.Windows.Forms.Padding(0, 4, 10, 4)
        $tbPass = New-Object System.Windows.Forms.TextBox
        $tbPass.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tbPass.BorderStyle = [System.Windows.Forms.BorderStyle]::None
        $tbPass.BackColor = $colors.Input
        $tbPass.ForeColor = $colors.Ink
        $tbPass.Font = Get-SetupUiFont 'Body'
        $tbPass.Text = [string]$ui.Credentials.Password
        $tbPass.UseSystemPasswordChar = $true
        $tbPass.Margin = New-Object System.Windows.Forms.Padding(0)
        $tbPass.Add_TextChanged({
            try {
                $state = $script:SetupUi
                if ($state -and $state.Controls.ContainsKey('PwdPass')) {
                    $state.Credentials.Password = [string]$state.Controls['PwdPass'].Text
                }
            } catch { }
        })
        $passField.Controls.Add($tbPass)
        $grid.Controls.Add($passField, 1, 1)
        $ui.Controls['PwdPass'] = $tbPass

        $btnGenerate = New-SetupUiButton -Text (Get-SetupUiText 'ui.password.generate') -Width 128 -Primary $false -Height 34
        $btnGenerate.Dock = [System.Windows.Forms.DockStyle]::Fill
        $btnGenerate.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 4)
        $btnGenerate.Add_Click({
            try {
                $state = $script:SetupUi
                if (-not $state) { return }
                $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789'
                $bytes = New-Object byte[] 16
                $rng = $null
                try {
                    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
                    $rng.GetBytes($bytes)
                } finally {
                    if ($rng) { try { $rng.Dispose() } catch { } }
                }
                $builder = New-Object System.Text.StringBuilder
                foreach ($byte in $bytes) {
                    $position = [int]$byte % $alphabet.Length
                    [void]$builder.Append($alphabet[$position])
                }
                $password = $builder.ToString()
                if ($state.Controls.ContainsKey('PwdPass') -and $state.Controls['PwdPass']) {
                    $state.Controls['PwdPass'].Text = $password
                }
                $state.Credentials.Password = $password
            } catch { Handle-SetupUiError $_ }
        })
        $grid.Controls.Add($btnGenerate, 2, 1)

        $table.Controls.Add($grid)

        $chkShow = New-Object System.Windows.Forms.CheckBox
        $chkShow.Text = Get-SetupUiText 'ui.password.show'
        $chkShow.AutoSize = $true
        $chkShow.Dock = [System.Windows.Forms.DockStyle]::Top
        $chkShow.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
        $chkShow.BackColor = $colors.Surface
        $chkShow.ForeColor = $colors.Muted
        $chkShow.Font = Get-SetupUiFont 'Small'
        $chkShow.Checked = (-not $tbPass.UseSystemPasswordChar)
        $chkShow.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 6)
        $chkShow.Add_CheckedChanged({
            try {
                $state = $script:SetupUi
                if (-not $state) { return }
                if ($state.Controls.ContainsKey('PwdPass') -and $state.Controls['PwdPass']) {
                    $state.Controls['PwdPass'].UseSystemPasswordChar = (-not $state.Controls['PwdShow'].Checked)
                }
            } catch { }
        })
        $table.Controls.Add($chkShow)
        $ui.Controls['PwdShow'] = $chkShow

        $table.Controls.Add((New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.password.hint') -Height 34 -Font (Get-SetupUiFont 'Small') -Color $colors.Muted -TopMargin 2 -BottomMargin 0 -LeftMargin 0))
    }
    elseif ($stepId -eq 'audio') {
        $table.Controls.Add((New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.audio.label') -Height 22 -Font (Get-SetupUiFont 'SmallBold') -Color $colors.Muted -TopMargin 0 -BottomMargin 2 -LeftMargin 0))

        $row = New-Object System.Windows.Forms.TableLayoutPanel
        $row.Dock = [System.Windows.Forms.DockStyle]::Top
        $row.Height = 42
        $row.ColumnCount = 2
        $row.RowCount = 1
        $row.BackColor = $colors.Surface
        $row.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
        [void]$row.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$row.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 128)))

        $comboField = New-SetupUiField -Height 38 -PaddingLeft 4 -PaddingTop 4
        $comboField.Dock = [System.Windows.Forms.DockStyle]::Fill
        $comboField.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 0)

        $items = @()
        $items += (Get-SetupUiText 'ui.audio.auto')
        $devices = @(Get-SetupUiDevices)
        foreach ($device in $devices) { $items += [string]$device }
        $selected = 0
        if ($ui.SelectedDevice) {
            for ($i = 0; $i -lt $devices.Count; $i++) {
                if ($devices[$i] -eq $ui.SelectedDevice) { $selected = $i + 1 }
            }
        }
        $onChange = {
            param($index, $text)
            try {
                $state = $script:SetupUi
                if (-not $state) { return }
                if ($index -le 0) {
                    $state.SelectedDevice = $null
                    $state.SelectedDeviceId = $null
                }
                else {
                    $state.SelectedDevice = [string]$text
                    $state.SelectedDeviceId = $null
                    try {
                        if ($state.DeviceIds -and $state.DeviceIds.ContainsKey([string]$text)) {
                            $state.SelectedDeviceId = [string]$state.DeviceIds[[string]$text]
                        }
                    } catch { }
                }
            } catch { }
        }
        $combo = New-SetupUiSelect -Items $items -SelectedIndex $selected -OnChange $onChange
        $combo.Dock = [System.Windows.Forms.DockStyle]::Fill
        $comboField.Controls.Add($combo)
        $row.Controls.Add($comboField, 0, 0)
        $ui.Controls['AudioCombo'] = $combo

        $btnRefresh = New-SetupUiButton -Text (Get-SetupUiText 'ui.audio.refresh') -Width 128 -Primary $false -Height 38
        $btnRefresh.Dock = [System.Windows.Forms.DockStyle]::Fill
        $btnRefresh.Margin = New-Object System.Windows.Forms.Padding(0)
        $btnRefresh.Add_Click({
            try {
                $state = $script:SetupUi
                if (-not $state) { return }
                $state.Devices = $null
                Update-SetupUiStepDetail
            } catch { Handle-SetupUiError $_ }
        })
        $row.Controls.Add($btnRefresh, 1, 0)
        $table.Controls.Add($row)

        $hintText = Get-SetupUiText 'ui.audio.hint'
        if ($devices.Count -eq 0) { $hintText = Get-SetupUiText 'ui.audio.none' }
        $table.Controls.Add((New-SetupUiTextBlock -Text $hintText -Height 36 -Font (Get-SetupUiFont 'Small') -Color $colors.Muted -TopMargin 0 -BottomMargin 0 -LeftMargin 0))
        # Output device can be changed later in Voicemeeter (A1); muted tone #8A93A6, wraps naturally.
        $table.Controls.Add((New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.audio.changeHint') -Height 40 -Font (Get-SetupUiFont 'Small') -Color $colors.Muted -TopMargin 4 -BottomMargin 0 -LeftMargin 0))
    }
    else {
        $table.Controls.Add((New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.detail.generic') -Height 44 -Font (Get-SetupUiFont 'Body') -Color $colors.Muted -TopMargin 0 -BottomMargin 8 -LeftMargin 0))
        if ($step.LoadError) {
            $loadText = Get-SetupUiText 'ui.detail.loadError' @([string]$step.LoadError)
            if ([string]$step.LoadError -match 'not found|missing|Missing') {
                $loadText = Get-SetupUiText 'ui.detail.missingModule' @($stepId)
            }
            $table.Controls.Add((New-SetupUiTextBlock -Text $loadText -Height 38 -Font (Get-SetupUiFont 'Small') -Color $colors.Fail -TopMargin 0 -BottomMargin 6 -LeftMargin 0))
        }
    }

    # ---- result block ----
    $sep = New-Object System.Windows.Forms.Panel
    $sep.Dock = [System.Windows.Forms.DockStyle]::Top
    $sep.Height = 17
    $sep.BackColor = $colors.Surface
    $sep.Margin = New-Object System.Windows.Forms.Padding(0)
    $sep.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
            try { $e.Graphics.DrawLine($pen, 0, 8, $sender.Width, 8) } finally { $pen.Dispose() }
        } catch { }
    })
    $table.Controls.Add($sep)

    $table.Controls.Add((New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.detail.result') -Height 20 -Font (Get-SetupUiFont 'SmallBold') -Color $colors.Muted -TopMargin 0 -BottomMargin 2 -LeftMargin 0))

    $resultText = Get-SetupUiText 'ui.result.none'
    $resultColor = $colors.Muted
    if ($step.HasResult) {
        $resultText = Get-SetupUiResultText $stepId ([string]$step.Code)
        if (-not $resultText) { $resultText = Get-SetupUiText 'ui.result.none' }
        $resultColor = $colors.Ok
        if ($step.Status -eq 'failed') { $resultColor = $colors.Fail }
        elseif ($step.Status -eq 'warn') { $resultColor = $colors.Warn }
    } elseif ($step.Status -eq 'running') {
        $resultText = Get-SetupUiText 'ui.result.checking'
        $resultColor = $colors.Warn
    }
    $resultLabel = New-SetupUiTextBlock -Text $resultText -Height 24 -Font (Get-SetupUiFont 'Strong') -Color $resultColor -TopMargin 0 -BottomMargin 4 -LeftMargin 0
    $table.Controls.Add($resultLabel)

    if ($step.Detail) {
        $detailBox = New-Object System.Windows.Forms.TextBox
        $detailBox.Text = [string]$step.Detail
        $detailBox.Multiline = $true
        $detailBox.ReadOnly = $true
        $detailBox.BorderStyle = [System.Windows.Forms.BorderStyle]::None
        $detailBox.BackColor = $colors.Surface
        $detailBox.ForeColor = $colors.Muted
        $detailBox.Font = Get-SetupUiFont 'Small'
        $detailBox.Dock = [System.Windows.Forms.DockStyle]::Top
        $detailBox.Height = 46
        $detailBox.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
        $detailBox.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
        $table.Controls.Add($detailBox)
    }

    if ($step.CheckDetail -and $step.CheckDetail -ne $step.Detail) {
        $table.Controls.Add((New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.detail.check') -Height 20 -Font (Get-SetupUiFont 'SmallBold') -Color $colors.Muted -TopMargin 2 -BottomMargin 2 -LeftMargin 0))
        $checkBox = New-Object System.Windows.Forms.TextBox
        $checkBox.Text = [string]$step.CheckDetail
        $checkBox.Multiline = $true
        $checkBox.ReadOnly = $true
        $checkBox.BorderStyle = [System.Windows.Forms.BorderStyle]::None
        $checkBox.BackColor = $colors.Surface
        $checkBox.ForeColor = $colors.Muted
        $checkBox.Font = Get-SetupUiFont 'Small'
        $checkBox.Dock = [System.Windows.Forms.DockStyle]::Top
        $checkBox.Height = 42
        $checkBox.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
        $checkBox.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
        $table.Controls.Add($checkBox)
    }

    $items = @($step.Items)
    if ($items.Count -gt 0) {
        $table.Controls.Add((New-SetupUiTextBlock -Text (Get-SetupUiText 'ui.items') -Height 20 -Font (Get-SetupUiFont 'SmallBold') -Color $colors.Muted -TopMargin 4 -BottomMargin 2 -LeftMargin 0))
        $itemRows = @()
        foreach ($entry in $items) {
            $normalized = @{ Ok = $false; Key = ''; Detail = ''; Text = '' }
            if ($entry -is [hashtable]) {
                if ($entry.ContainsKey('Ok')) { $normalized['Ok'] = [bool]$entry['Ok'] }
                if ($entry.ContainsKey('Key')) { $normalized['Key'] = [string]$entry['Key'] }
                if ($entry.ContainsKey('Detail')) { $normalized['Detail'] = [string]$entry['Detail'] }
            } else {
                $normalized['Text'] = [string]$entry
            }
            $text = ''
            if ($normalized['Key']) { $text = Get-SetupUiVerifyLabel $normalized['Key'] }
            elseif ($normalized['Text']) { $text = $normalized['Text'] }
            if ($normalized['Detail']) { $text = $text + '   (' + $normalized['Detail'] + ')' }
            $dot = $colors.Fail
            if ($normalized['Ok']) { $dot = $colors.Ok }
            $itemRows += @{ Text = $text; Dot = $dot }
        }
        $itemList = New-SetupUiList -Rows $itemRows -Height ([Math]::Min(148, (26 * $itemRows.Count + 6))) -Selectable $false -RowHeight 24 -FontKey 'Small'
        $itemList.Dock = [System.Windows.Forms.DockStyle]::Top
        $itemList.Margin = New-Object System.Windows.Forms.Padding(0, 0, 12, 4)
        $table.Controls.Add($itemList)
    }

    try { $card.ResumeLayout($true) } catch { }
    try { Register-SetupUiScrollWheel $scrollHost 0 } catch { }
    try { Update-SetupUiScrollHostLayout $scrollHost } catch { }
}

# ---------------------------------------------------------------------
#  window
# ---------------------------------------------------------------------
function Initialize-SetupUiWindow {
    $ui = $script:SetupUi
    $colors = $ui.Colors

    $form = New-Object System.Windows.Forms.Form
    $form.Text = Get-SetupUiText 'app.title'
    $form.ClientSize = New-Object System.Drawing.Size(1000, 680)
    $form.MinimumSize = New-Object System.Drawing.Size(940, 640)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.BackColor = $colors.Bg
    $form.Font = Get-SetupUiFont 'Body'
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Font
    $form.ShowIcon = $false
    Enable-SetupUiFlickerFree $form
    $ui.Controls['Form'] = $form

    $root = New-Object System.Windows.Forms.TableLayoutPanel
    $root.Dock = [System.Windows.Forms.DockStyle]::Fill
    $root.ColumnCount = 1
    $root.RowCount = 3
    $root.BackColor = $colors.Bg
    $root.Margin = New-Object System.Windows.Forms.Padding(0)
    [void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 64)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 92)))
    Enable-SetupUiFlickerFree $root
    $form.Controls.Add($root)

    # ---------------- header ----------------
    $header = New-Object System.Windows.Forms.Panel
    $header.Dock = [System.Windows.Forms.DockStyle]::Fill
    $header.BackColor = $colors.Bg
    $header.Margin = New-Object System.Windows.Forms.Padding(0)
    Enable-SetupUiFlickerFree $header
    $header.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.Clear($state.Colors.Bg)

            $linePen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
            try { $g.DrawLine($linePen, 0, ($sender.Height - 1), $sender.Width, ($sender.Height - 1)) } finally { $linePen.Dispose() }

            # sun symbol (circle + eight rays, 28 px)
            $cx = 32.0
            $cy = 32.0
            $gold = New-Object System.Drawing.SolidBrush($state.Colors.Accent)
            try { $g.FillEllipse($gold, ($cx - 6.5), ($cy - 6.5), 13, 13) } finally { $gold.Dispose() }
            $rayPen = New-Object System.Drawing.Pen($state.Colors.Accent, 2)
            try {
                $rayPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                $rayPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                for ($i = 0; $i -lt 8; $i++) {
                    $angle = ($i * 45.0) * [Math]::PI / 180.0
                    $x1 = $cx + ([Math]::Cos($angle) * 9.5)
                    $y1 = $cy + ([Math]::Sin($angle) * 9.5)
                    $x2 = $cx + ([Math]::Cos($angle) * 13.5)
                    $y2 = $cy + ([Math]::Sin($angle) * 13.5)
                    $g.DrawLine($rayPen, [single]$x1, [single]$y1, [single]$x2, [single]$y2)
                }
            } finally { $rayPen.Dispose() }

            $flags = [int][System.Windows.Forms.TextFormatFlags]::NoPrefix
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::EndEllipsis
            $titleRect = New-Object System.Drawing.Rectangle(60, 10, ($sender.Width - 380), 28)
            [System.Windows.Forms.TextRenderer]::DrawText($g, (Get-SetupUiText 'app.title'), (Get-SetupUiFont 'Hero'), $titleRect, $state.Colors.Ink, [System.Windows.Forms.TextFormatFlags]$flags)
            $subRect = New-Object System.Drawing.Rectangle(62, 36, ($sender.Width - 380), 18)
            [System.Windows.Forms.TextRenderer]::DrawText($g, (Get-SetupUiText 'app.subtitle'), (Get-SetupUiFont 'Small'), $subRect, $state.Colors.Muted, [System.Windows.Forms.TextFormatFlags]$flags)
        } catch { }
    })
    $root.Controls.Add($header, 0, 0)
    $ui.Controls['Header'] = $header

    $headerRight = New-Object System.Windows.Forms.Panel
    $headerRight.Dock = [System.Windows.Forms.DockStyle]::Right
    $headerRight.Width = 280
    $headerRight.BackColor = $colors.Bg
    $headerRight.Margin = New-Object System.Windows.Forms.Padding(0)
    $header.Controls.Add($headerRight)

    $lblVersion = New-Object System.Windows.Forms.Label
    $verText = 'Version 1.3'
    try {
        $proc = [System.Diagnostics.Process]::GetCurrentProcess()
        if ($proc.ProcessName -like 'SunshineSetup*') {
            $fileVersion = (Get-Item $proc.MainModule.FileName).VersionInfo.FileVersion
            if ($fileVersion) {
                $parts = ([string]$fileVersion).Split('.')
                if ($parts.Count -ge 2) { $verText = 'Version ' + $parts[0] + '.' + $parts[1] }
            }
        }
    } catch { }
    $lblVersion.Text = $verText
    $lblVersion.Font = Get-SetupUiFont 'Small'
    $lblVersion.ForeColor = $colors.Idle
    $lblVersion.AutoSize = $false
    $lblVersion.BackColor = $colors.Bg
    $lblVersion.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $lblVersion.Location = New-Object System.Drawing.Point(40, 24)
    $lblVersion.Size = New-Object System.Drawing.Size(128, 18)
    $headerRight.Controls.Add($lblVersion)

    $segment = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $segment
    $segment.Location = New-Object System.Drawing.Point(184, 17)
    $segment.Size = New-Object System.Drawing.Size(96, 30)
    $segment.BackColor = $colors.Bg
    $segment.Cursor = [System.Windows.Forms.Cursors]::Hand
    $segment.Tag = @{ Hover = -1 }
    $segment.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.Clear($sender.BackColor)
            $w = $sender.Width
            $h = $sender.Height
            $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
            try {
                $brush = New-Object System.Drawing.SolidBrush($state.Colors.Surface)
                try { Fill-SetupUiRoundRect $g $brush 0.5 0.5 ($w - 1) ($h - 1) 7 } finally { $brush.Dispose() }
                Draw-SetupUiRoundRect $g $pen 0.5 0.5 ($w - 1) ($h - 1) 7
            } finally { $pen.Dispose() }

            $active = 1
            if ($state.Lang -eq 'de') { $active = 0 }
            $half = [int]($w / 2)
            $flagRect = New-Object System.Drawing.Rectangle(3, 3, ($half - 4), ($h - 6))
            $engRect = New-Object System.Drawing.Rectangle(($half + 1), 3, ($half - 4), ($h - 6))

            $fill = New-Object System.Drawing.SolidBrush($state.Colors.Accent)
            try {
                if ($active -eq 0) { Fill-SetupUiRoundRect $g $fill 3 3 ($half - 4) ($h - 6) 5 }
                else { Fill-SetupUiRoundRect $g $fill ($half + 1) 3 ($half - 4) ($h - 6) 5 }
            } finally { $fill.Dispose() }

            $deColor = $state.Colors.Muted
            if ($active -eq 0) { $deColor = $state.Colors.OnAccent }
            $enColor = $state.Colors.Muted
            if ($active -eq 1) { $enColor = $state.Colors.OnAccent }
            $flags = [int][System.Windows.Forms.TextFormatFlags]::HorizontalCenter
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::VerticalCenter
            $flags = $flags -bor [int][System.Windows.Forms.TextFormatFlags]::SingleLine
            [System.Windows.Forms.TextRenderer]::DrawText($g, 'DE', (Get-SetupUiFont 'SmallBold'), $flagRect, $deColor, [System.Windows.Forms.TextFormatFlags]$flags)
            [System.Windows.Forms.TextRenderer]::DrawText($g, 'EN', (Get-SetupUiFont 'SmallBold'), $engRect, $enColor, [System.Windows.Forms.TextFormatFlags]$flags)
        } catch { }
    })
    $segment.Add_MouseMove({
        param($sender, $e)
        try {
            $half = [int]($sender.Width / 2)
            $hover = 0
            if ($e.X -ge $half) { $hover = 1 }
            if ($sender.Tag['Hover'] -ne $hover) {
                $sender.Tag['Hover'] = $hover
                $sender.Invalidate()
            }
        } catch { }
    })
    $segment.Add_MouseLeave({
        param($sender, $e)
        try { $sender.Tag['Hover'] = -1; $sender.Invalidate() } catch { }
    })
    $segment.Add_Click({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $half = [int]($sender.Width / 2)
            $target = 'de'
            if ($e.X -ge $half) { $target = 'en' }
            if ($target -ne $state.Lang) { Switch-SetupUiLanguage -Lang $target }
        } catch { Handle-SetupUiError $_ }
    })
    $headerRight.Controls.Add($segment)
    $ui.Controls['Lang'] = $segment

    # ---------------- body ----------------
    $body = New-Object System.Windows.Forms.TableLayoutPanel
    $body.Dock = [System.Windows.Forms.DockStyle]::Fill
    $body.ColumnCount = 2
    $body.RowCount = 1
    $body.BackColor = $colors.Bg
    $body.Padding = New-Object System.Windows.Forms.Padding(16, 10, 16, 2)
    $body.Margin = New-Object System.Windows.Forms.Padding(0)
    [void]$body.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 300)))
    [void]$body.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$body.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    Enable-SetupUiFlickerFree $body
    $root.Controls.Add($body, 0, 1)

    # ---------------- sidebar ----------------
    $sidebar = New-Object System.Windows.Forms.TableLayoutPanel
    $sidebar.Dock = [System.Windows.Forms.DockStyle]::Fill
    $sidebar.ColumnCount = 1
    $sidebar.RowCount = 2
    $sidebar.BackColor = $colors.Bg
    $sidebar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 16, 0)
    [void]$sidebar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$sidebar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 26)))
    [void]$sidebar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $body.Controls.Add($sidebar, 0, 0)

    $lblSteps = New-Object System.Windows.Forms.Label
    $lblSteps.Text = Get-SetupUiText 'ui.steps'
    $lblSteps.Font = Get-SetupUiFont 'SmallBold'
    $lblSteps.ForeColor = $colors.Muted
    $lblSteps.AutoSize = $false
    $lblSteps.Dock = [System.Windows.Forms.DockStyle]::Fill
    $lblSteps.BackColor = $colors.Bg
    $lblSteps.TextAlign = [System.Drawing.ContentAlignment]::BottomLeft
    $lblSteps.Margin = New-Object System.Windows.Forms.Padding(2, 0, 0, 4)
    $sidebar.Controls.Add($lblSteps, 0, 0)
    $ui.Controls['StepsLabel'] = $lblSteps

    $list = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $list
    $list.Dock = [System.Windows.Forms.DockStyle]::Fill
    $list.BackColor = $colors.Bg
    $list.Cursor = [System.Windows.Forms.Cursors]::Hand
    $list.Margin = New-Object System.Windows.Forms.Padding(0)
    $ui.StepHoverIndex = -1
    $list.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.Clear($state.Colors.Bg)
            $cardH = 66
            $gap = 6
            $count = $state.Steps.Count
            for ($i = 0; $i -lt $count; $i++) {
                $step = $state.Steps[$i]
                $top = $i * ($cardH + $gap)
                $rect = New-Object System.Drawing.Rectangle(0, $top, ($sender.Width - 1), ($cardH - 1))
                $selected = ($i -eq $state.CurrentIndex)
                $hover = ((-not $selected) -and ($state.StepHoverIndex -eq $i))

                $fillColor = $state.Colors.Surface
                if ($hover) { $fillColor = $state.Colors.SurfaceHi }
                if ($selected) { $fillColor = $state.Colors.SurfaceHi }
                $fill = New-Object System.Drawing.SolidBrush($fillColor)
                try { Fill-SetupUiRoundRect $g $fill 0.5 ($top + 0.5) ($sender.Width - 1) ($cardH - 1) 8 } finally { $fill.Dispose() }

                $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
                try { Draw-SetupUiRoundRect $g $pen 0.5 ($top + 0.5) ($sender.Width - 1) ($cardH - 1) 8 } finally { $pen.Dispose() }

                if ($selected) {
                    $bar = New-Object System.Drawing.SolidBrush($state.Colors.Accent)
                    try { Fill-SetupUiRoundRect $g $bar 0 ($top + 11) 3 ($cardH - 22) 2 } finally { $bar.Dispose() }
                }

                # number badge
                $badgeX = 14
                $badgeY = $top + 19
                if ($selected) {
                    $badgeBrush = New-Object System.Drawing.SolidBrush($state.Colors.Accent)
                    try { $g.FillEllipse($badgeBrush, $badgeX, $badgeY, 26, 26) } finally { $badgeBrush.Dispose() }
                } else {
                    $badgeFill = New-Object System.Drawing.SolidBrush($state.Colors.Input)
                    try { $g.FillEllipse($badgeFill, $badgeX, $badgeY, 26, 26) } finally { $badgeFill.Dispose() }
                    $badgePen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
                    try { $g.DrawEllipse($badgePen, $badgeX, $badgeY, 26, 26) } finally { $badgePen.Dispose() }
                }
                $numberColor = $state.Colors.Accent
                if ($selected) { $numberColor = $state.Colors.OnAccent }
                $badgeRect = New-Object System.Drawing.Rectangle($badgeX, $badgeY, 26, 26)
                $centerFlags = [int][System.Windows.Forms.TextFormatFlags]::HorizontalCenter
                $centerFlags = $centerFlags -bor [int][System.Windows.Forms.TextFormatFlags]::VerticalCenter
                $centerFlags = $centerFlags -bor [int][System.Windows.Forms.TextFormatFlags]::SingleLine
                [System.Windows.Forms.TextRenderer]::DrawText($g, [string]($i + 1), (Get-SetupUiFont 'Badge'), $badgeRect, $numberColor, [System.Windows.Forms.TextFormatFlags]$centerFlags)

                $textFlags = [int][System.Windows.Forms.TextFormatFlags]::EndEllipsis
                $textFlags = $textFlags -bor [int][System.Windows.Forms.TextFormatFlags]::SingleLine
                $textFlags = $textFlags -bor [int][System.Windows.Forms.TextFormatFlags]::NoPrefix
                $titleRect = New-Object System.Drawing.Rectangle(50, ($top + 12), ($sender.Width - 78), 20)
                [System.Windows.Forms.TextRenderer]::DrawText($g, (Get-SetupUiStepTitle $step), (Get-SetupUiFont 'StepTitle'), $titleRect, $state.Colors.Ink, [System.Windows.Forms.TextFormatFlags]$textFlags)
                $stateRect = New-Object System.Drawing.Rectangle(50, ($top + 34), ($sender.Width - 62), 18)
                [System.Windows.Forms.TextRenderer]::DrawText($g, (Get-SetupUiStepStateText $step), (Get-SetupUiFont 'Small'), $stateRect, $state.Colors.Muted, [System.Windows.Forms.TextFormatFlags]$textFlags)

                $dotColor = Get-SetupUiStatusColor ([string]$step.Status)
                $dotBrush = New-Object System.Drawing.SolidBrush($dotColor)
                try { $g.FillEllipse($dotBrush, ($sender.Width - 20), ($top + 28), 8, 8) } finally { $dotBrush.Dispose() }
            }
        } catch { }
    })
    $list.Add_MouseMove({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $index = [int][Math]::Floor($e.Y / 72)
            if ($index -lt 0 -or $index -ge $state.Steps.Count) { $index = -1 }
            else {
                $inner = $e.Y - ($index * 72)
                if ($inner -gt 66) { $index = -1 }
            }
            if ($state.StepHoverIndex -ne $index) {
                $state.StepHoverIndex = $index
                $sender.Invalidate()
            }
        } catch { }
    })
    $list.Add_MouseLeave({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if ($state -and $state.StepHoverIndex -ne -1) {
                $state.StepHoverIndex = -1
                $sender.Invalidate()
            }
        } catch { }
    })
    $list.Add_MouseClick({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $index = [int][Math]::Floor($e.Y / 72)
            if ($index -lt 0 -or $index -ge $state.Steps.Count) { return }
            $inner = $e.Y - ($index * 72)
            if ($inner -gt 66) { return }
            if ($index -ne $state.CurrentIndex) { Select-SetupUiStep -Index $index }
        } catch { Handle-SetupUiError $_ }
    })
    $sidebar.Controls.Add($list, 0, 1)
    $ui.Controls['StepList'] = $list

    # ---------------- main area ----------------
    $main = New-Object System.Windows.Forms.TableLayoutPanel
    $main.Dock = [System.Windows.Forms.DockStyle]::Fill
    $main.ColumnCount = 1
    $main.RowCount = 2
    $main.BackColor = $colors.Bg
    $main.Margin = New-Object System.Windows.Forms.Padding(0)
    [void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 116)))
    Enable-SetupUiFlickerFree $main
    $body.Controls.Add($main, 1, 0)

    $card = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $card
    $card.Dock = [System.Windows.Forms.DockStyle]::Fill
    $card.BackColor = $colors.Bg
    $card.Padding = New-Object System.Windows.Forms.Padding(24, 18, 24, 14)
    $card.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
    $card.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $brush = New-Object System.Drawing.SolidBrush($state.Colors.Surface)
            try { Fill-SetupUiRoundRect $g $brush 0.5 0.5 ($sender.Width - 1) ($sender.Height - 1) 10 } finally { $brush.Dispose() }
            $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
            try { Draw-SetupUiRoundRect $g $pen 0.5 0.5 ($sender.Width - 1) ($sender.Height - 1) 10 } finally { $pen.Dispose() }
        } catch { }
    })
    $main.Controls.Add($card, 0, 0)

    $content = New-Object System.Windows.Forms.TableLayoutPanel
    $content.Dock = [System.Windows.Forms.DockStyle]::Fill
    $content.ColumnCount = 1
    $content.RowCount = 5
    $content.BackColor = $colors.Surface
    $content.Margin = New-Object System.Windows.Forms.Padding(0)
    [void]$content.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$content.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 30)))
    [void]$content.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))
    [void]$content.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 17)))
    [void]$content.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$content.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 44)))
    Enable-SetupUiFlickerFree $content
    $card.Controls.Add($content)

    $lblTitle = New-Object System.Windows.Forms.Label
    $lblTitle.Text = ''
    $lblTitle.Font = Get-SetupUiFont 'StepTitle'
    $lblTitle.ForeColor = $colors.Ink
    $lblTitle.AutoSize = $false
    $lblTitle.Dock = [System.Windows.Forms.DockStyle]::Fill
    $lblTitle.BackColor = $colors.Surface
    $lblTitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $lblTitle.UseMnemonic = $false
    $lblTitle.Margin = New-Object System.Windows.Forms.Padding(0)
    $content.Controls.Add($lblTitle, 0, 0)
    $ui.Controls['Title'] = $lblTitle

    $lblDesc = New-Object System.Windows.Forms.Label
    $lblDesc.Text = ''
    $lblDesc.Font = Get-SetupUiFont 'Body'
    $lblDesc.ForeColor = $colors.Muted
    $lblDesc.AutoSize = $false
    $lblDesc.Dock = [System.Windows.Forms.DockStyle]::Fill
    $lblDesc.BackColor = $colors.Surface
    $lblDesc.TextAlign = [System.Drawing.ContentAlignment]::TopLeft
    $lblDesc.UseMnemonic = $false
    $lblDesc.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
    $content.Controls.Add($lblDesc, 0, 1)
    $ui.Controls['Desc'] = $lblDesc

    $contentSep = New-Object System.Windows.Forms.Panel
    $contentSep.Dock = [System.Windows.Forms.DockStyle]::Fill
    $contentSep.BackColor = $colors.Surface
    $contentSep.Margin = New-Object System.Windows.Forms.Padding(0)
    $contentSep.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
            try { $e.Graphics.DrawLine($pen, 0, 8, $sender.Width, 8) } finally { $pen.Dispose() }
        } catch { }
    })
    $content.Controls.Add($contentSep, 0, 2)

    $detail = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $detail
    $detail.Dock = [System.Windows.Forms.DockStyle]::Fill
    $detail.BackColor = $colors.Surface
    $detail.AutoScroll = $false
    $detail.Margin = New-Object System.Windows.Forms.Padding(0)
    $content.Controls.Add($detail, 0, 3)
    $ui.Controls['Detail'] = $detail

    $actions = New-Object System.Windows.Forms.FlowLayoutPanel
    $actions.Dock = [System.Windows.Forms.DockStyle]::Fill
    $actions.WrapContents = $false
    $actions.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
    $actions.BackColor = $colors.Surface
    $actions.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)
    $btnCheck = New-SetupUiButton -Text (Get-SetupUiText 'ui.check') -Width 104 -Primary $false -Height 34
    $btnCheck.Add_Click({
        try {
            $state = $script:SetupUi
            if (-not $state -or $state.Running) { return }
            if ($state.CurrentIndex -lt 0 -or $state.CurrentIndex -ge $state.Steps.Count) { return }
            Start-SetupUiSingleJob -StepId ([string]$state.Steps[$state.CurrentIndex].Id) -Action 'test'
        } catch { Handle-SetupUiError $_ }
    })
    $btnRunStep = New-SetupUiButton -Text (Get-SetupUiText 'ui.runStep') -Width 196 -Primary $true -Height 34
    $btnRunStep.Add_Click({
        try {
            $state = $script:SetupUi
            if (-not $state -or $state.Running) { return }
            if ($state.CurrentIndex -lt 0 -or $state.CurrentIndex -ge $state.Steps.Count) { return }
            Start-SetupUiSingleJob -StepId ([string]$state.Steps[$state.CurrentIndex].Id) -Action 'run'
        } catch { Handle-SetupUiError $_ }
    })
    $btnUndo = New-SetupUiButton -Text (Get-SetupUiText 'ui.undo') -Width 124 -Primary $false -Height 34
    $btnUndo.Add_Click({
        try {
            $state = $script:SetupUi
            if (-not $state -or $state.Running) { return }
            if ($state.CurrentIndex -lt 0 -or $state.CurrentIndex -ge $state.Steps.Count) { return }
            Start-SetupUiSingleJob -StepId ([string]$state.Steps[$state.CurrentIndex].Id) -Action 'undo'
        } catch { Handle-SetupUiError $_ }
    })
    [void]$actions.Controls.Add($btnCheck)
    [void]$actions.Controls.Add($btnRunStep)
    [void]$actions.Controls.Add($btnUndo)
    $content.Controls.Add($actions, 0, 4)
    $ui.Controls['BtnCheck'] = $btnCheck
    $ui.Controls['BtnRunStep'] = $btnRunStep
    $ui.Controls['BtnUndo'] = $btnUndo

    # ---------------- log ----------------
    $logCard = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $logCard
    $logCard.Dock = [System.Windows.Forms.DockStyle]::Fill
    $logCard.BackColor = $colors.Bg
    $logCard.Padding = New-Object System.Windows.Forms.Padding(14, 8, 14, 10)
    $logCard.Margin = New-Object System.Windows.Forms.Padding(0)
    $logCard.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $brush = New-Object System.Drawing.SolidBrush($state.Colors.LogBg)
            try { Fill-SetupUiRoundRect $g $brush 0.5 0.5 ($sender.Width - 1) ($sender.Height - 1) 8 } finally { $brush.Dispose() }
            $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
            try { Draw-SetupUiRoundRect $g $pen 0.5 0.5 ($sender.Width - 1) ($sender.Height - 1) 8 } finally { $pen.Dispose() }
        } catch { }
    })
    $main.Controls.Add($logCard, 0, 1)

    $logLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $logLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
    $logLayout.ColumnCount = 1
    $logLayout.RowCount = 2
    $logLayout.BackColor = $colors.LogBg
    $logLayout.Margin = New-Object System.Windows.Forms.Padding(0)
    [void]$logLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$logLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 20)))
    [void]$logLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    Enable-SetupUiFlickerFree $logLayout
    $logCard.Controls.Add($logLayout)

    $lblLog = New-Object System.Windows.Forms.Label
    $lblLog.Text = Get-SetupUiText 'ui.log.title'
    $lblLog.Font = Get-SetupUiFont 'SmallBold'
    $lblLog.ForeColor = $colors.Muted
    $lblLog.AutoSize = $false
    $lblLog.Dock = [System.Windows.Forms.DockStyle]::Fill
    $lblLog.BackColor = $colors.LogBg
    $lblLog.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $lblLog.UseMnemonic = $false
    $lblLog.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 2)
    $logLayout.Controls.Add($lblLog, 0, 0)
    $ui.Controls['LogTitle'] = $lblLog

    $logBox = New-Object System.Windows.Forms.RichTextBox
    $logBox.Dock = [System.Windows.Forms.DockStyle]::Fill
    $logBox.ReadOnly = $true
    $logBox.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $logBox.BackColor = $colors.LogBg
    $logBox.ForeColor = $colors.LogInk
    $logBox.Font = Get-SetupUiFont 'Log'
    $logBox.WordWrap = $true
    $logBox.DetectUrls = $false
    $logBox.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::Vertical
    $logBox.Margin = New-Object System.Windows.Forms.Padding(0)
    $logLayout.Controls.Add($logBox, 0, 1)
    $ui.Controls['Log'] = $logBox

    # ---------------- footer ----------------
    $footer = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $footer
    $footer.Dock = [System.Windows.Forms.DockStyle]::Fill
    $footer.BackColor = $colors.Bg
    $footer.Margin = New-Object System.Windows.Forms.Padding(0)
    $footer.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $pen = New-Object System.Drawing.Pen($state.Colors.Line, 1)
            try { $e.Graphics.DrawLine($pen, 0, 0, $sender.Width, 0) } finally { $pen.Dispose() }
        } catch { }
    })
    $root.Controls.Add($footer, 0, 2)

    $footerLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $footerLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
    $footerLayout.ColumnCount = 1
    $footerLayout.RowCount = 2
    $footerLayout.BackColor = $colors.Bg
    $footerLayout.Padding = New-Object System.Windows.Forms.Padding(24, 12, 24, 14)
    $footerLayout.Margin = New-Object System.Windows.Forms.Padding(0)
    [void]$footerLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$footerLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 14)))
    [void]$footerLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $footer.Controls.Add($footerLayout)

    $progress = New-Object System.Windows.Forms.Panel
    Enable-SetupUiFlickerFree $progress
    $progress.Dock = [System.Windows.Forms.DockStyle]::Fill
    $progress.BackColor = $colors.Bg
    $progress.Tag = @{ Value = 0 }
    $progress.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 4)
    $progress.Add_Paint({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if (-not $state) { return }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $track = New-Object System.Drawing.SolidBrush($state.Colors.Line)
            try { Fill-SetupUiRoundRect $g $track 0 1 ($sender.Width - 1) 4 2 } finally { $track.Dispose() }
            $value = 0
            if ($sender.Tag -and $sender.Tag.ContainsKey('Value')) { $value = [int]$sender.Tag['Value'] }
            if ($value -gt 0) {
                $width = [single](($sender.Width - 1) * ($value / 100.0))
                if ($width -lt 2) { $width = 2 }
                $bar = New-Object System.Drawing.SolidBrush($state.Colors.Accent)
                try { Fill-SetupUiRoundRect $g $bar 0 1 $width 4 2 } finally { $bar.Dispose() }
            }
        } catch { }
    })
    $footerLayout.Controls.Add($progress, 0, 0)
    $ui.Controls['Progress'] = $progress

    $footerRow = New-Object System.Windows.Forms.TableLayoutPanel
    $footerRow.Dock = [System.Windows.Forms.DockStyle]::Fill
    $footerRow.ColumnCount = 2
    $footerRow.RowCount = 1
    $footerRow.BackColor = $colors.Bg
    $footerRow.Margin = New-Object System.Windows.Forms.Padding(0)
    [void]$footerRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$footerRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 624)))
    [void]$footerRow.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $footerLayout.Controls.Add($footerRow, 0, 1)

    $lblStatus = New-Object System.Windows.Forms.Label
    $lblStatus.Text = Get-SetupUiText 'ui.status.starting'
    $lblStatus.Font = Get-SetupUiFont 'Small'
    $lblStatus.ForeColor = $colors.Muted
    $lblStatus.AutoSize = $false
    $lblStatus.Dock = [System.Windows.Forms.DockStyle]::Fill
    $lblStatus.BackColor = $colors.Bg
    $lblStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $lblStatus.AutoEllipsis = $true
    $lblStatus.UseMnemonic = $false
    $lblStatus.Margin = New-Object System.Windows.Forms.Padding(0, 0, 12, 0)
    $footerRow.Controls.Add($lblStatus, 0, 0)
    $ui.Controls['Status'] = $lblStatus

    $nav = New-Object System.Windows.Forms.FlowLayoutPanel
    $nav.Dock = [System.Windows.Forms.DockStyle]::Fill
    $nav.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft
    $nav.WrapContents = $false
    $nav.BackColor = $colors.Bg
    $nav.Margin = New-Object System.Windows.Forms.Padding(0)
    $footerRow.Controls.Add($nav, 1, 0)

    $btnNext = New-SetupUiButton -Text (Get-SetupUiText 'ui.next') -Width 118 -Primary $true -Height 36
    $btnNext.Add_Click({
        try {
            $state = $script:SetupUi
            if (-not $state -or $state.Running) { return }
            if ($state.Steps.Count -eq 0) { return }
            if ($state.CurrentIndex -ge ($state.Steps.Count - 1)) { Show-SetupUiSummary }
            else { Select-SetupUiStep -Index ($state.CurrentIndex + 1) }
        } catch { Handle-SetupUiError $_ }
    })
    $btnBack = New-SetupUiButton -Text (Get-SetupUiText 'ui.back') -Width 96 -Primary $false -Height 36
    $btnBack.Add_Click({
        try {
            $state = $script:SetupUi
            if (-not $state -or $state.Running) { return }
            $target = $state.CurrentIndex - 1
            if ($target -lt 0) { $target = 0 }
            Select-SetupUiStep -Index $target
        } catch { Handle-SetupUiError $_ }
    })
    $btnRunAll = New-SetupUiButton -Text (Get-SetupUiText 'ui.runAll') -Width 158 -Primary $true -Height 36
    $btnRunAll.Add_Click({
        try { Start-SetupUiAllSteps } catch { Handle-SetupUiError $_ }
    })
    $btnStop = New-SetupUiButton -Text (Get-SetupUiText 'ui.stop') -Width 88 -Primary $false -Height 36
    $btnStop.Add_Click({
        try { Stop-SetupUiJob } catch { Handle-SetupUiError $_ }
    })
    $btnOpenLog = New-SetupUiButton -Text (Get-SetupUiText 'ui.openLog') -Width 112 -Primary $false -Height 36
    $btnOpenLog.Add_Click({
        try { Open-SetupUiLogFile } catch { Handle-SetupUiError $_ }
    })

    # right-to-left flow: first added sits at the far right
    foreach ($footerButton in @($btnStop, $btnRunAll, $btnNext, $btnOpenLog, $btnBack)) {
        $footerButton.BackColor = $colors.Bg
        $footerButton.Margin = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
        [void]$nav.Controls.Add($footerButton)
    }
    $ui.Controls['BtnNext'] = $btnNext
    $ui.Controls['BtnBack'] = $btnBack
    $ui.Controls['BtnRunAll'] = $btnRunAll
    $ui.Controls['BtnStop'] = $btnStop
    $ui.Controls['BtnOpenLog'] = $btnOpenLog
    $ui.Controls['BtnStop'].Visible = $false

    # ---------------- timer ----------------
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 120
    $timer.Add_Tick({
        try { Update-SetupUiFromQueue } catch { Handle-SetupUiError $_ }
    })
    $ui.Controls['Timer'] = $timer

    $form.Add_FormClosing({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            if ($state) { $state.Closing = $true }
            $t = $state.Controls['Timer']
            if ($t) { $t.Stop() }
            if ($state) { Stop-SetupUiJob }
        } catch { }
    })

    $form.Add_Shown({
        param($sender, $e)
        try {
            $state = $script:SetupUi
            Set-SetupUiDarkTitleBar $sender
            try { $sender.ActiveControl = $null } catch { }
            if ($state -and $state.Controls.ContainsKey('Timer')) { $state.Controls['Timer'].Start() }
        } catch { }
    })
}

# ---------------------------------------------------------------------
#  entry point used by SunshineSetup.ps1
# ---------------------------------------------------------------------
function Show-SetupWizard {
    param($Ctx)

    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        try { [System.Windows.Forms.Application]::EnableVisualStyles() } catch { }

        $root = ''
        try { $root = [string]$Ctx.Root } catch { }
        if (-not $root) { $root = (Split-Path -Parent $PSScriptRoot) }

        $script:SetupUi = @{
            Ctx = $Ctx
            Root = $root
            CommonPath = (Join-Path (Join-Path $root 'lib') 'common.ps1')
            Lang = 'de'
            Strs = @{}
            Steps = (New-Object System.Collections.ArrayList)
            CurrentIndex = 0
            Results = @{}
            Apps = (New-Object System.Collections.ArrayList)
            Credentials = @{ Username = ''; Password = '' }
            SelectedDevice = $null
            SelectedDeviceId = $null
            Devices = $null
            DeviceIds = $null
            Running = $false
            Flow = @{ Mode = 'idle'; Queue = @(); Position = 0; Total = 0 }
            Job = $null
            Queue = $null
            Controls = @{}
            Fonts = @{}
            FontFamilies = @{}
            FontFamilySet = $null
            StepHoverIndex = -1
            LangSwitching = $false
            Closing = $false
            LastProgressText = ''
            ExistingAppCount = 0
            Utf8 = (New-Object System.Text.UTF8Encoding($false))
            Colors = @{
                Bg = [System.Drawing.Color]::FromArgb(20, 24, 31)
                Surface = [System.Drawing.Color]::FromArgb(28, 34, 48)
                SurfaceHi = [System.Drawing.Color]::FromArgb(35, 43, 60)
                Input = [System.Drawing.Color]::FromArgb(16, 20, 28)
                White = [System.Drawing.Color]::FromArgb(28, 34, 48)
                Ink = [System.Drawing.Color]::FromArgb(230, 233, 239)
                Muted = [System.Drawing.Color]::FromArgb(138, 147, 166)
                Line = [System.Drawing.Color]::FromArgb(42, 50, 66)
                Accent = [System.Drawing.Color]::FromArgb(245, 185, 66)
                OnAccent = [System.Drawing.Color]::FromArgb(20, 24, 31)
                AccentSoft = [System.Drawing.Color]::FromArgb(48, 42, 28)
                Ok = [System.Drawing.Color]::FromArgb(76, 208, 125)
                Warn = [System.Drawing.Color]::FromArgb(245, 185, 66)
                Fail = [System.Drawing.Color]::FromArgb(240, 97, 109)
                Idle = [System.Drawing.Color]::FromArgb(116, 124, 140)
                LogBg = [System.Drawing.Color]::FromArgb(15, 19, 25)
                LogInk = [System.Drawing.Color]::FromArgb(200, 208, 222)
                LogWarn = [System.Drawing.Color]::FromArgb(245, 205, 130)
                LogError = [System.Drawing.Color]::FromArgb(240, 140, 150)
                LogOk = [System.Drawing.Color]::FromArgb(150, 220, 175)
            }
        }
        $ui = $script:SetupUi

        try {
            if ($Ctx.Language -eq 'en') { $ui.Lang = 'en' }
        } catch { }
        $ui.Strs = Read-SetupUiStrings -Root $ui.Root -Lang $ui.Lang

        # ---- steps from the backend definitions (defensive) ----
        $defs = @()
        try { if ($Ctx.StepDefs) { $defs = @($Ctx.StepDefs) } } catch { }
        if ($defs.Count -eq 0) { $defs = Get-SetupUiFallbackStepDefs -Root $ui.Root }

        foreach ($def in $defs) {
            $id = ''
            try { $id = [string]$def.Id } catch { }
            if (-not $id) { $id = 'step' + $ui.Steps.Count }
            $order = 999
            try {
                $orderValue = $def.Order
                if ($null -ne $orderValue -and [string]$orderValue -ne '') {
                    $order = [int]$orderValue
                }
            } catch {
                $order = 999
            }
            $titleKey = ''
            try { $titleKey = [string]$def.TitleKey } catch { }
            if (-not $titleKey) { $titleKey = 'step.' + $id + '.title' }
            $descKey = ''
            try { $descKey = [string]$def.DescKey } catch { }
            if (-not $descKey) { $descKey = 'step.' + $id + '.desc' }
            $optional = $false
            try { $optional = [bool]$def.Optional } catch { }
            $file = ''
            try { $file = [string]$def.File } catch { }
            if (-not $file) { $file = Join-Path (Join-Path $ui.Root 'lib') ('step-' + $id + '.ps1') }
            $loadError = ''
            try { $loadError = [string]$def.LoadError } catch { }

            $step = @{
                Id = $id
                Order = $order
                TitleKey = $titleKey
                DescKey = $descKey
                Optional = $optional
                File = $file
                LoadError = $loadError
                Status = 'idle'
                Code = ''
                Detail = ''
                Items = @()
                HasResult = $false
                CheckDetail = ''
            }
            if ($loadError) {
                $step.Status = 'failed'
                $step.HasResult = $true
                $step.Code = 'failed'
                $step.Detail = $loadError
            }
            [void]$ui.Steps.Add($step)
        }

        # ---- fachliche Reihenfolge ist verbindlich ----
        # Die Reihenfolge in $Ctx.StepDefs ist nicht verbindlich: die UI sortiert
        # immer selbst nach Order (aufsteigend), bei Gleichstand nach Id. Dadurch
        # beginnt der Assistent mit dem kleinsten Order (Sunshine, Order 10).
        if ($ui.Steps.Count -gt 1) {
            $orderedSteps = @($ui.Steps | Sort-Object @{ Expression = { [int]$_.Order } }, @{ Expression = { [string]$_.Id } })
            $ui.Steps.Clear()
            foreach ($orderedStep in $orderedSteps) { [void]$ui.Steps.Add($orderedStep) }
        }
        $startIndex = 0
        for ($i = 1; $i -lt $ui.Steps.Count; $i++) {
            if ([int]$ui.Steps[$i].Order -lt [int]$ui.Steps[$startIndex].Order) { $startIndex = $i }
        }
        $ui.CurrentIndex = $startIndex

        # ---- preload options coming from the caller ----
        try {
            if ($Ctx.Options) {
                if ($Ctx.Options.Apps) {
                    foreach ($app in @($Ctx.Options.Apps)) {
                        $name = ''
                        $path = ''
                        try { $name = [string]$app.Name } catch { }
                        try { $path = [string]$app.Path } catch { }
                        if ($name) { [void]$ui.Apps.Add(@{ Name = $name; Path = $path; AutoDetach = $false }) }
                    }
                }
                if ($Ctx.Options.Credentials) {
                    try { $ui.Credentials.Username = [string]$Ctx.Options.Credentials.Username } catch { }
                    try { $ui.Credentials.Password = [string]$Ctx.Options.Credentials.Password } catch { }
                }
                $presetName = ''
                $presetId = ''
                if ($Ctx.Options.AudioDevice) { $presetName = [string]$Ctx.Options.AudioDevice }
                if ($Ctx.Options.OutputDevice) { $presetId = [string]$Ctx.Options.OutputDevice }
                if ($presetId -and -not $presetName) {
                    # OutputDevice may be an endpoint id: resolve the display name.
                    try {
                        foreach ($deviceName in @(Get-SetupUiDevices)) {
                            if ($ui.DeviceIds -and $ui.DeviceIds.ContainsKey([string]$deviceName)) {
                                if ([string]$ui.DeviceIds[[string]$deviceName] -ieq $presetId) {
                                    $presetName = [string]$deviceName
                                    break
                                }
                            }
                        }
                    } catch { }
                    if (-not $presetName -and ($presetId -notmatch '^\{0\.0\.0\.00000000\}\.')) {
                        $presetName = $presetId
                    }
                }
                if ($presetName) { $ui.SelectedDevice = $presetName }
                if ($presetId) { $ui.SelectedDeviceId = $presetId }
            }
        } catch { }
        $ui.ExistingAppCount = Get-SetupUiExistingAppCount

        Initialize-SetupUiWindow

        if ($ui.Steps.Count -gt 0) { Select-SetupUiStep -Index $ui.CurrentIndex }
        else { Update-SetupUiStepDetail }
        Update-SetupUiControls
        Set-SetupUiStatus (Get-SetupUiText 'ui.status.ready')
        Add-SetupUiLog 'info' ('UI ready. Language: ' + $ui.Lang) ''
        Add-SetupUiLog 'info' ('Log file: ' + $ui.Ctx.LogFile) ''
        if (-not (Test-SetupUiAdmin)) {
            Add-SetupUiLog 'warn' (Get-SetupUiText 'ui.warn.noAdmin') ''
        }

        [void]$ui.Controls['Form'].ShowDialog()
    } catch {
        try {
            $message = 'Show-SetupWizard: ' + $_.Exception.Message
            Add-SetupUiLog 'error' $message ''
        } catch { }
        try {
            $detail = [string]$_.Exception.Message
            if ($_.ScriptStackTrace) { $detail = $detail + "`r`n`r`n" + $_.ScriptStackTrace }
            [void][System.Windows.Forms.MessageBox]::Show($detail, (Get-SetupUiText 'app.title'), [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
        } catch { }
    } finally {
        try {
            if ($script:SetupUi) {
                if ($script:SetupUi.Controls.ContainsKey('Timer') -and $script:SetupUi.Controls['Timer']) {
                    $script:SetupUi.Controls['Timer'].Stop()
                }
                if ($script:SetupUi.Controls.ContainsKey('Form') -and $script:SetupUi.Controls['Form']) {
                    $script:SetupUi.Controls['Form'].Dispose()
                }
            }
        } catch { }
        try { if ($script:SetupUi -and $script:SetupUi.Ctx) { $script:SetupUi.Ctx.Language = $script:SetupUi.Lang } } catch { }
        $script:SetupUi = $null
    }
}

function Get-SetupUiFallbackStepDefs {
    param([string]$Root)

    $known = @(
        @{ Id = 'sunshine'; Order = 10 },
        @{ Id = 'audio'; Order = 20 },
        @{ Id = 'tailscale'; Order = 30 },
        @{ Id = 'apps'; Order = 40 },
        @{ Id = 'password'; Order = 50 },
        @{ Id = 'verify'; Order = 90 }
    )
    $lib = Join-Path $Root 'lib'
    $defs = @()
    foreach ($entry in $known) {
        $file = Join-Path $lib ('step-' + $entry.Id + '.ps1')
        $loadError = ''
        if (-not (Test-Path -LiteralPath $file)) { $loadError = 'Step module not found: ' + $file }
        $defs += @{
            Id = $entry.Id
            Order = $entry.Order
            TitleKey = 'step.' + $entry.Id + '.title'
            DescKey = 'step.' + $entry.Id + '.desc'
            Optional = $false
            File = $file
            LoadError = $loadError
        }
    }
    return $defs
}
