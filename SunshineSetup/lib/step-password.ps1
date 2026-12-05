#Requires -Version 5.1
<#
    step-password.ps1 - Step "password" (CONTRACT.md section 6).

    Stops SunshineService, writes the credentials with
    "sunshine.exe --creds <user> <pass>", starts the service again and
    verifies Basic-Auth against https://127.0.0.1:47990/api/apps.

    Credentials are never written to the log.
#>

$script:StepMeta = @{
    Id       = 'password'
    Order    = 50
    TitleKey = 'step.password.title'
    DescKey  = 'step.password.desc'
    Optional = $true
    Admin    = $true
}

$script:SSSunshineApiAppsUrl = 'https://127.0.0.1:47990/api/apps'

<#
.SYNOPSIS
    Reads $Ctx.Options.Credentials as @{ Username; Password } or $null.
#>
function Get-SSCredentials {
    param([Parameter(Position = 0)] $Ctx)

    $credentials = Get-SSOption $Ctx 'Credentials' $null
    if ($null -eq $credentials) { return $null }

    $user = $null
    $password = $null

    try {
        if ($credentials -is [System.Collections.IDictionary]) {
            if ($credentials.Contains('Username')) { $user = [string]$credentials['Username'] }
            if ($credentials.Contains('Password')) { $password = [string]$credentials['Password'] }
        } else {
            if ($credentials.Username) { $user = [string]$credentials.Username }
            if ($credentials.Password) { $password = [string]$credentials.Password }
        }
    } catch {
        return $null
    }

    if ([string]::IsNullOrWhiteSpace($user) -or [string]::IsNullOrWhiteSpace($password)) { return $null }
    return [pscustomobject]@{ Username = $user; Password = $password }
}

<#
.SYNOPSIS
    Returns the Basic-Auth status code for the Sunshine API.
#>
function Test-SSSunshineAuth {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $User,
        [Parameter(Position = 2)][string] $Password
    )

    try {
        return (Get-SSHttpStatus $Ctx $script:SSSunshineApiAppsUrl 15 -Insecure -User $User -Password $Password)
    } catch {
        return -1
    }
}

function Test-StepState {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $status = Get-SSServiceStatus (Get-SSSunshineServiceName)
        if ($status -eq 'missing') {
            return [pscustomobject]@{ Status = 'missing'; Detail = 'SunshineService missing' }
        }
        if ($status -ne 'Running') {
            return [pscustomobject]@{ Status = 'partial'; Detail = ('SunshineService ' + $status) }
        }

        $credentials = Get-SSCredentials $Ctx
        if (-not $credentials) {
            return [pscustomobject]@{ Status = 'partial'; Detail = 'service running; credentials not provided' }
        }

        $code = Test-SSSunshineAuth $Ctx $credentials.Username $credentials.Password
        if ($code -eq 200) {
            return [pscustomobject]@{ Status = 'ok'; Detail = 'service running; basic auth accepted' }
        }
        if ($code -eq 401) {
            return [pscustomobject]@{ Status = 'partial'; Detail = 'service running; basic auth rejected' }
        }
        return [pscustomobject]@{ Status = 'partial'; Detail = ('service running; api status ' + [string]$code) }
    } catch {
        return [pscustomobject]@{ Status = 'missing'; Detail = ('probe failed: ' + (Format-SSException $_)) }
    }
}

function Invoke-Step {
    param([Parameter(Position = 0)] $Ctx)

    $items = New-Object System.Collections.ArrayList

    try {
        Write-SSLog $Ctx 'info' 'step password: start'
        Set-SSProgress $Ctx 5 'password'

        $credentials = Get-SSCredentials $Ctx
        if (-not $credentials) {
            Set-SSProgress $Ctx 90 'password skipped'
            return New-SSResult $true 'skipped' 'credentials not provided' @($items)
        }

        $exe = Get-SSSunshineExePath
        if (-not (Test-Path -LiteralPath $exe)) {
            return New-SSResult $false 'failed' 'sunshine.exe missing' @($items)
        }

        $serviceName = Get-SSSunshineServiceName
        $status = Get-SSServiceStatus $serviceName
        if ($status -eq 'missing') {
            return New-SSResult $false 'failed' 'SunshineService missing' @($items)
        }

        # Idempotent: skip the service restart when the credentials already work.
        if ($status -eq 'Running') {
            $existingCode = Test-SSSunshineAuth $Ctx $credentials.Username $credentials.Password
            if ($existingCode -eq 200) {
                [void]$items.Add('auth: 200 (already valid)')
                Set-SSProgress $Ctx 92 'password done'
                return New-SSResult $true 'already' 'credentials already valid' @($items)
            }
        }

        Set-SSProgress $Ctx 20 'service stop'
        if ($status -eq 'Running') {
            $stopped = Set-SSServiceState $Ctx $serviceName $false 30
            if (-not $stopped) { throw 'SunshineService did not stop' }
            [void]$items.Add('service: stopped')
        } else {
            [void]$items.Add('service: already stopped')
        }

        Set-SSProgress $Ctx 40 'sunshine --creds'
        $arguments = '--creds ' + (ConvertTo-SSArgument $credentials.Username) + ' ' + (ConvertTo-SSArgument $credentials.Password)
        $run = Invoke-SSProcess $Ctx $exe $arguments 90 -Label 'sunshine-creds'
        if ($run.TimedOut) { throw 'sunshine --creds timed out' }
        if ($run.ExitCode -ne 0) { throw ('sunshine --creds exit code ' + [string]$run.ExitCode) }
        [void]$items.Add('creds: written')

        Set-SSProgress $Ctx 55 'service start'
        $started = Set-SSServiceState $Ctx $serviceName $true 30
        if (-not $started) { throw 'SunshineService did not start' }
        [void]$items.Add('service: Running')

        Set-SSProgress $Ctx 70 'service settle (25s)'
        Start-Sleep -Seconds 25

        $authCode = -1
        $authenticated = $false
        $deadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $deadline) {
            $authCode = Test-SSSunshineAuth $Ctx $credentials.Username $credentials.Password
            if ($authCode -eq 200) { $authenticated = $true; break }
            Start-Sleep -Milliseconds 2000
        }

        if ($authenticated) {
            [void]$items.Add('auth: 200')
            Set-SSProgress $Ctx 92 'password done'
            return New-SSResult $true 'installed' 'credentials applied; basic auth 200' @($items)
        }

        [void]$items.Add('auth: ' + [string]$authCode)
        return New-SSResult $false 'failed' ('basic auth failed; status=' + [string]$authCode) @($items)
    } catch {
        $message = Format-SSException $_
        Write-SSLog $Ctx 'error' ('step password failed: ' + $message)
        # Never risk credentials in the error text.
        if ($message -match 'creds|password|passwd') { $message = 'credential write failed (details redacted)' }
        return New-SSResult $false 'failed' $message @($items)
    }
}

function Undo-Step {
    param([Parameter(Position = 0)] $Ctx)

    # Stored credentials are intentionally kept.
    return [pscustomobject]@{ Ok = $false; Detail = 'undo not supported for step password' }
}
