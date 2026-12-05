#Requires -Version 5.1
<#
    step-verify.ps1 - Step "verify" (CONTRACT.md section 6).

    Runs read-only checks and returns Items with @{ Ok; Key; Detail }.
    The frontend translates the Keys.
#>

$script:StepMeta = @{
    Id       = 'verify'
    Order    = 90
    TitleKey = 'step.verify.title'
    DescKey  = 'step.verify.desc'
    Optional = $false
    Admin    = $true
}

<#
.SYNOPSIS
    Counts real app entries in apps.json without depending on the apps step
    functions. Only objects with a non-empty name or cmd are counted; an
    empty "apps" list (and the "env" object) yields 0.
#>
function Get-SSVerifyAppCount {
    param([Parameter(Position = 0)][string] $Path = '')

    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = Get-SSSunshineAppsPath }
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    try {
        $data = Read-SSJsonFile $path $null
        if ($null -eq $data) { return 0 }

        $apps = $null
        try { $apps = $data.apps } catch { $apps = $null }
        if ($null -eq $apps) { return 0 }

        $count = 0
        foreach ($app in @($apps)) {
            if ($null -eq $app) { continue }
            if ($app -is [string]) { continue }

            $name = ''
            $cmd = ''
            try { $name = [string]$app.name } catch { $name = '' }
            try { $cmd = [string]$app.cmd } catch { $cmd = '' }
            if (-not [string]::IsNullOrWhiteSpace($name) -or -not [string]::IsNullOrWhiteSpace($cmd)) {
                $count++
            }
        }
        return $count
    } catch {
        return 0
    }
}

<#
.SYNOPSIS
    Builds the verification item list.

.DESCRIPTION
    -SkipNetwork skips the HTTPS reachability probe (used by Test-StepState).
#>
function Get-SSVerifyItems {
    param(
        [Parameter(Position = 0)] $Ctx,
        [switch] $SkipNetwork
    )

    $items = New-Object System.Collections.ArrayList

    # service
    $serviceStatus = Get-SSServiceStatus (Get-SSSunshineServiceName)
    [void]$items.Add([pscustomobject]@{
        Ok     = ($serviceStatus -eq 'Running')
        Key    = 'verify.service'
        Detail = ('SunshineService=' + $serviceStatus)
    })

    # ports (Sunshine oeffnet sie erst nach der Encoder-Initialisierung,
    # deshalb mit Wartezeit pruefen - im Praxistest waren sie direkt nach
    # der Installation noch zu)
    $portsReady = Wait-SSUntil $Ctx {
        (Test-SSPortListening 47989) -and (Test-SSPortListening 47990)
    } 60 2000 'sunshine ports'
    $port1 = Test-SSPortListening 47989
    $port2 = Test-SSPortListening 47990
    [void]$items.Add([pscustomobject]@{
        Ok     = ($port1 -and $port2)
        Key    = 'verify.ports'
        Detail = ('tcp 47989=' + [string]$port1 + ', 47990=' + [string]$port2)
    })

    # voicemeeter process
    $voiceMeeterRunning = $false
    try {
        foreach ($name in @('voicemeeterpro_x64', 'voicemeeterpro', 'voicemeeter_x64', 'voicemeeter')) {
            if (Get-Process -Name $name -ErrorAction SilentlyContinue) { $voiceMeeterRunning = $true; break }
        }
    } catch {
        $voiceMeeterRunning = $false
    }
    [void]$items.Add([pscustomobject]@{
        Ok     = $voiceMeeterRunning
        Key    = 'verify.voicemeeter'
        Detail = ('process=' + [string]$voiceMeeterRunning)
    })

    # default playback device
    $defaultDeviceName = ''
    $defaultOk = $false
    try {
        $defaultDevice = Get-SSAudioDefaultDevice 0
        if ($defaultDevice) {
            $defaultDeviceName = [string]$defaultDevice.Name
            $defaultOk = ($defaultDeviceName -match 'Voicemeeter Input')
        }
    } catch {
        $defaultOk = $false
    }
    [void]$items.Add([pscustomobject]@{
        Ok     = $defaultOk
        Key    = 'verify.defaultDevice'
        Detail = ('default=' + $defaultDeviceName)
    })

    # virtual_sink in sunshine.conf
    $sinkValue = ''
    $sinkOk = $false
    try {
        $config = Read-SSConfigFile (Get-SSSunshineConfigPath)
        if ($config.ContainsKey('virtual_sink')) { $sinkValue = [string]$config['virtual_sink'] }
        $sinkOk = -not [string]::IsNullOrWhiteSpace($sinkValue)
    } catch {
        $sinkOk = $false
    }
    [void]$items.Add([pscustomobject]@{
        Ok     = $sinkOk
        Key    = 'verify.virtualSink'
        Detail = ('virtual_sink=' + $sinkValue)
    })

    # gamepad driver (unlicensed "virtualhid" creates no controller and
    # disables the ViGEmBus fallback)
    $gamepadDriver = ''
    $vigemBusStatus = Get-SSServiceStatus 'ViGEmBus'
    try {
        $config = Read-SSConfigFile (Get-SSSunshineConfigPath)
        if ($config.ContainsKey('gamepad_driver')) { $gamepadDriver = ([string]$config['gamepad_driver']).Trim() }
    } catch {
        $gamepadDriver = ''
    }

    $gamepadKey = $gamepadDriver.ToLowerInvariant()
    $usableDrivers = @('vigembus', 'all', 'x360', 'xone', 'ds4', 'ds5', 'switch', 'generic')
    $gamepadOk = ($usableDrivers -contains $gamepadKey) -or ($vigemBusStatus -eq 'Running')
    if ($gamepadKey -eq 'virtualhid') { $gamepadOk = $false }

    $gamepadText = $gamepadDriver
    if ([string]::IsNullOrWhiteSpace($gamepadText)) { $gamepadText = 'unset' }
    [void]$items.Add([pscustomobject]@{
        Ok     = $gamepadOk
        Key    = 'verify.gamepad'
        Detail = ('gamepad_driver=' + $gamepadText + '; ViGEmBus=' + $vigemBusStatus)
    })

    # apps
    $appCount = Get-SSVerifyAppCount
    [void]$items.Add([pscustomobject]@{
        Ok     = ($appCount -gt 0)
        Key    = 'verify.apps'
        Detail = ('apps=' + [string]$appCount)
    })

    # tailscale reachability
    $tailscaleOk = $false
    $tailscaleDetail = 'tailscale missing'
    try {
        $tailscaleExe = $null
        if (Get-Command 'Get-SSTailscaleExe' -ErrorAction SilentlyContinue) {
            $tailscaleExe = Get-SSTailscaleExe
        } else {
            $candidate = 'C:\Program Files\Tailscale\tailscale.exe'
            if (Test-Path -LiteralPath $candidate) { $tailscaleExe = $candidate }
        }

        if ($tailscaleExe) {
            $ip = $null
            if (Get-Command 'Get-SSTailscaleIp' -ErrorAction SilentlyContinue) {
                $ip = Get-SSTailscaleIp $Ctx $tailscaleExe
            } else {
                $run = Invoke-SSProcess $Ctx $tailscaleExe 'ip -4' 20 -Capture -Label 'verify-tailscale-ip'
                foreach ($line in ([string]$run.StdOut -split "`r?`n")) {
                    $trimmed = $line.Trim()
                    if ($trimmed -match '^\d{1,3}(\.\d{1,3}){3}$') { $ip = $trimmed; break }
                }
            }

            if (-not $ip) {
                $tailscaleDetail = 'no tailscale ip (not logged in)'
            } elseif ($SkipNetwork) {
                $tailscaleOk = $true
                $tailscaleDetail = ('ip=' + $ip + ' (https not probed)')
            } else {
                $url = 'https://' + $ip + ':47990/'
                $status = Get-SSHttpStatus $Ctx $url 15 -Insecure
                $tailscaleOk = ($status -eq 200) -or ($status -eq 401)
                $tailscaleDetail = ('ip=' + $ip + '; https=' + [string]$status)
            }
        }
    } catch {
        $tailscaleOk = $false
        $tailscaleDetail = ('probe failed: ' + (Format-SSException $_))
    }
    [void]$items.Add([pscustomobject]@{
        Ok     = $tailscaleOk
        Key    = 'verify.tailscale'
        Detail = $tailscaleDetail
    })

    return @($items)
}

<#
.SYNOPSIS
    Counts failed items in an item list.
#>
function Get-SSVerifyFailureCount {
    param([Parameter(Position = 0)] $Items)

    try {
        $failed = 0
        foreach ($item in @($Items)) {
            if (-not $item.Ok) { $failed++ }
        }
        return $failed
    } catch {
        return 0
    }
}

function Test-StepState {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $items = Get-SSVerifyItems $Ctx -SkipNetwork
        $failed = Get-SSVerifyFailureCount $items
        $total = @($items).Count

        if ($failed -eq 0) {
            return [pscustomobject]@{ Status = 'ok'; Detail = ('verify ' + [string]$total + '/' + [string]$total + ' ok') }
        }
        if ($failed -lt $total) {
            return [pscustomobject]@{ Status = 'partial'; Detail = ('verify ' + [string]$failed + ' of ' + [string]$total + ' checks failed') }
        }
        return [pscustomobject]@{ Status = 'missing'; Detail = 'no verification check passed' }
    } catch {
        return [pscustomobject]@{ Status = 'missing'; Detail = ('probe failed: ' + (Format-SSException $_)) }
    }
}

function Invoke-Step {
    param([Parameter(Position = 0)] $Ctx)

    try {
        Write-SSLog $Ctx 'info' 'step verify: start'
        Set-SSProgress $Ctx 5 'verify'

        $items = Get-SSVerifyItems $Ctx
        $total = @($items).Count
        $failed = Get-SSVerifyFailureCount $items
        $passed = $total - $failed

        foreach ($item in @($items)) {
            $state = 'ok'
            if (-not $item.Ok) { $state = 'fail' }
            Write-SSLog $Ctx 'info' ('verify ' + $item.Key + ': ' + $state + ' (' + $item.Detail + ')')
        }

        Set-SSProgress $Ctx 95 'verify done'

        if ($failed -eq 0) {
            return New-SSResult $true 'installed' ('verify ' + [string]$passed + '/' + [string]$total + ' ok') @($items)
        }
        return New-SSResult $false 'failed' ('verify ' + [string]$passed + '/' + [string]$total + ' ok') @($items)
    } catch {
        $message = Format-SSException $_
        Write-SSLog $Ctx 'error' ('step verify failed: ' + $message)
        return New-SSResult $false 'failed' $message @()
    }
}

function Undo-Step {
    param([Parameter(Position = 0)] $Ctx)

    # Verification is read only, nothing to roll back.
    return [pscustomobject]@{ Ok = $true; Detail = 'verify is read only' }
}
