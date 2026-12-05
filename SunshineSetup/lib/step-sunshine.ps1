#Requires -Version 5.1
<#
    step-sunshine.ps1 - Step "sunshine" (CONTRACT.md section 6).

    Detect, download and install Sunshine, add the firewall rule, merge
    sunshine.conf (virtual_sink, external_ip, origin_web_ui_allowed,
    gamepad_driver) and restart the service.
#>

$script:StepMeta = @{
    Id       = 'sunshine'
    Order    = 10
    TitleKey = 'step.sunshine.title'
    DescKey  = 'step.sunshine.desc'
    Optional = $false
    Admin    = $true
}

$script:SSSunshineVirtualSinkFallback = 'Voicemeeter Input (VB-Audio Voicemeeter VAIO)'
$script:SSFirewallRuleBaseName = 'Sunshine Setup (sunshine.exe)'
$script:SSSunshineConfigBackupName = 'sunshine.conf.original'

<#
.SYNOPSIS
    Reads the latest Sunshine release asset for the current architecture.
#>
function Get-SSSunshineReleaseAsset {
    param([Parameter(Position = 0)] $Ctx)

    $api = 'https://api.github.com/repos/LizardByte/Sunshine/releases/latest'
    $text = Get-SSHttpText $Ctx $api 30 @('Accept: application/vnd.github+json')
    if ([string]::IsNullOrWhiteSpace($text)) { throw 'github release request failed' }

    $release = $null
    try {
        $release = $text | ConvertFrom-Json
    } catch {
        throw ('github release json invalid: ' + (Format-SSException $_))
    }
    if (-not $release -or -not $release.assets) { throw 'github release has no assets' }

    $architecture = 'AMD64'
    if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { $architecture = 'ARM64' }

    $expected = 'Sunshine-Windows-' + $architecture + '-installer.msi'
    $asset = @($release.assets | Where-Object { $_.name -ieq $expected }) | Select-Object -First 1
    if (-not $asset) {
        $asset = @($release.assets | Where-Object { $_.name -match ('^Sunshine-Windows-' + $architecture + '.*\.msi$') }) | Select-Object -First 1
    }
    if (-not $asset) { throw ('release asset missing for ' + $architecture) }

    return [pscustomobject]@{
        Name    = [string]$asset.name
        Url     = [string]$asset.browser_download_url
        Version = [string]$release.tag_name
        Arch    = $architecture
    }
}

<#
.SYNOPSIS
    Installs the Sunshine MSI silently. Returns $true on 0/3010.
#>
function Install-SSSunshineMsi {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $MsiPath
    )

    try {
        Write-SSLog $Ctx 'info' ('msiexec install: ' + $MsiPath)
        $arguments = '/i ' + (ConvertTo-SSArgument $MsiPath) + ' /qn /norestart'
        $run = Invoke-SSProcess $Ctx 'msiexec.exe' $arguments 900 -Label 'sunshine-msi'

        if ($run.TimedOut) { throw 'msiexec timed out' }
        if (($run.ExitCode -ne 0) -and ($run.ExitCode -ne 3010)) {
            throw ('msiexec exit code ' + [string]$run.ExitCode)
        }

        $found = Wait-SSUntil $Ctx { Test-Path -LiteralPath (Get-SSSunshineExePath) } 180 2000 'sunshine.exe'
        if (-not $found) { throw 'sunshine.exe not present after install' }
        return $true
    } catch {
        throw ('sunshine msi install failed: ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    Ensures an inbound firewall rule for sunshine.exe (TCP and UDP).
#>
function Add-SSSunshineFirewallRule {
    param([Parameter(Position = 0)] $Ctx)

    $exe = Get-SSSunshineExePath
    if (-not (Test-Path -LiteralPath $exe)) { return $false }

    $already = $false
    try {
        foreach ($filter in @(Get-NetFirewallApplicationFilter -Program $exe -ErrorAction Stop)) {
            $rule = $null
            try { $rule = $filter | Get-NetFirewallRule -ErrorAction SilentlyContinue } catch { $rule = $null }
            if ($rule -and $rule.Direction -eq 'Inbound' -and $rule.Enabled -eq 'True') {
                $already = $true
                break
            }
        }
    } catch {
        $already = $false
    }

    if ($already) {
        Write-SSLog $Ctx 'debug' 'firewall rule already present'
        return $false
    }

    $scriptBat = Join-Path (Get-SSSunshineDir) 'scripts\add-firewall-rule.bat'
    if (Test-Path -LiteralPath $scriptBat) {
        $run = Invoke-SSProcess $Ctx $scriptBat '' 120 -Label 'sunshine-firewall-bat'
        Write-SSLog $Ctx 'info' ('firewall bat exit=' + [string]$run.ExitCode)
        if ($run.ExitCode -eq 0) { return $true }
        Write-SSLog $Ctx 'warn' 'firewall bat failed, using New-NetFirewallRule'
    }

    $created = $false
    foreach ($protocol in @('TCP', 'UDP')) {
        try {
            $name = $script:SSFirewallRuleBaseName + ' ' + $protocol
            New-NetFirewallRule -DisplayName $name -Direction Inbound -Program $exe -Action Allow -Profile Any -Protocol $protocol -ErrorAction Stop | Out-Null
            $created = $true
        } catch {
            Write-SSLog $Ctx 'warn' ('firewall rule failed (' + $protocol + '): ' + (Format-SSException $_))
        }
    }
    return $created
}

<#
.SYNOPSIS
    Ensures the Sunshine service exists and returns its status.
#>
function Install-SSSunshineService {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $name = Get-SSSunshineServiceName
        $status = Get-SSServiceStatus $name
        if ($status -ne 'missing') { return $status }

        $installBat = Join-Path (Get-SSSunshineDir) 'scripts\install-service.bat'
        if (Test-Path -LiteralPath $installBat) {
            $run = Invoke-SSProcess $Ctx $installBat '' 180 -Label 'sunshine-install-service'
            Write-SSLog $Ctx 'info' ('install-service.bat exit=' + [string]$run.ExitCode)
        }

        $found = Wait-SSUntil $Ctx { (Get-SSServiceStatus (Get-SSSunshineServiceName)) -ne 'missing' } 60 1000 'SunshineService'
        if (-not $found) { throw 'SunshineService missing (install-service.bat not effective)' }
        return (Get-SSServiceStatus $name)
    } catch {
        throw ('sunshine service install failed: ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    Searches a Tailscale IPv4 address without requiring the tailscale step.
#>
function Get-SSSunshineTailscaleIp {
    param([Parameter(Position = 0)] $Ctx)

    $candidates = @('C:\Program Files\Tailscale\tailscale.exe')
    try {
        $command = Get-Command 'tailscale' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { $candidates += [string]$command.Source }
    } catch { }

    foreach ($candidate in $candidates) {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        try {
            $run = Invoke-SSProcess $Ctx $candidate 'ip -4' 20 -Capture -Label 'tailscale-ip'
            if ($run.ExitCode -ne 0) { continue }
            foreach ($line in ([string]$run.StdOut -split "`r?`n")) {
                $trimmed = $line.Trim()
                if ($trimmed -match '^\d{1,3}(\.\d{1,3}){3}$') { return $trimmed }
            }
        } catch {
            # Try the next candidate.
        }
    }
    return $null
}

<#
.SYNOPSIS
    Decides the gamepad_driver value for sunshine.conf.

.DESCRIPTION
    $null means "keep the current value" (it is already usable).
    Empty value: 'vigembus' when the ViGEmBus service exists, otherwise 'all'
    (Sunshine then picks a usable driver itself).
    'virtualhid' is the paid Virtual HID Driver; without a license it creates
    no controller and disables the ViGEmBus fallback, so it becomes 'all'
    (Virtual HID preferred when licensed, ViGEmBus fallback otherwise).
#>
function Resolve-SSGamepadDriver {
    param(
        [Parameter(Position = 0)][string] $Current = '',
        [Parameter(Position = 1)][string] $ViGEmBusStatus = 'missing'
    )

    try {
        $value = [string]$Current
        if ($null -eq $value) { $value = '' }
        $value = $value.Trim()

        if ([string]::IsNullOrWhiteSpace($value)) {
            if ($ViGEmBusStatus -ne 'missing') { return 'vigembus' }
            return 'all'
        }
        if ($value -ieq 'virtualhid') { return 'all' }
        return $null
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Merges the contract keys and gamepad_driver into sunshine.conf.

.DESCRIPTION
    Returns [pscustomobject]@{ Changed; Path; VirtualSink; ExternalIp; GamepadDriver }.
    external_ip is only written when a Tailscale IPv4 was found, so an
    existing valid value is never destroyed. Existing keys stay untouched.
#>
function Set-SSSunshineConfig {
    param([Parameter(Position = 0)] $Ctx)

    $path = Get-SSSunshineConfigPath
    $directory = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }

    # Keep the pre-setup config for Undo-Step (first run only).
    $backupPath = Get-SSBackupPath $Ctx $script:SSSunshineConfigBackupName
    $null = Backup-SSFileOnce $Ctx $backupPath $path

    $virtualSink = $script:SSSunshineVirtualSinkFallback
    try {
        $voiceMeeterInput = @(Find-SSAudioDevice '^Voicemeeter Input$') | Select-Object -First 1
        if (-not $voiceMeeterInput) {
            $voiceMeeterInput = @(Find-SSAudioDevice 'Voicemeeter Input') | Select-Object -First 1
        }
        if ($voiceMeeterInput) {
            $displayName = Get-SSAudioDeviceDisplayName $voiceMeeterInput
            if (-not [string]::IsNullOrWhiteSpace($displayName)) { $virtualSink = $displayName }
        }
    } catch {
        $virtualSink = $script:SSSunshineVirtualSinkFallback
    }

    $values = [ordered]@{
        'virtual_sink'          = $virtualSink
        'origin_web_ui_allowed' = 'wan'
    }

    # gamepad_driver: only rewrite when the current value is unusable. A paid
    # "virtualhid" without a license silently disables the ViGEmBus fallback.
    $currentGamepad = ''
    try {
        $config = Read-SSConfigFile $path
        if ($config.ContainsKey('gamepad_driver')) { $currentGamepad = [string]$config['gamepad_driver'] }
    } catch {
        $currentGamepad = ''
    }

    $gamepadDriver = ([string]$currentGamepad).Trim()
    $vigemBusStatus = Get-SSServiceStatus 'ViGEmBus'
    $resolvedGamepad = Resolve-SSGamepadDriver $currentGamepad $vigemBusStatus
    if ($null -ne $resolvedGamepad) {
        $values['gamepad_driver'] = $resolvedGamepad
        if ($gamepadDriver -ieq 'virtualhid') {
            Write-SSLog $Ctx 'warn' 'gamepad_driver=virtualhid disables the ViGEmBus fallback (unlicensed); switching to all'
        } else {
            Write-SSLog $Ctx 'info' ('gamepad_driver not set; using ' + $resolvedGamepad + ' (ViGEmBus=' + $vigemBusStatus + ')')
        }
        $gamepadDriver = $resolvedGamepad
    }
    if ([string]::IsNullOrWhiteSpace($gamepadDriver)) { $gamepadDriver = 'unset' }

    $externalIp = $null
    try { $externalIp = Get-SSSunshineTailscaleIp $Ctx } catch { $externalIp = $null }
    if (-not [string]::IsNullOrWhiteSpace($externalIp)) {
        $values['external_ip'] = $externalIp
    }

    $update = Set-SSConfigValues $path $values
    return [pscustomobject]@{
        Changed       = [bool]$update.Changed
        Path          = $path
        VirtualSink   = $virtualSink
        ExternalIp    = $externalIp
        GamepadDriver = $gamepadDriver
    }
}

function Test-StepState {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $exe = Get-SSSunshineExePath
        if (-not (Test-Path -LiteralPath $exe)) {
            return [pscustomobject]@{ Status = 'missing'; Detail = 'sunshine.exe not installed' }
        }

        $serviceStatus = Get-SSServiceStatus (Get-SSSunshineServiceName)
        $configPath = Get-SSSunshineConfigPath
        $config = Read-SSConfigFile $configPath
        $hasSink = $config.ContainsKey('virtual_sink') -and -not [string]::IsNullOrWhiteSpace([string]$config['virtual_sink'])
        $hasIp = $config.ContainsKey('external_ip') -and -not [string]::IsNullOrWhiteSpace([string]$config['external_ip'])

        if (($serviceStatus -eq 'Running') -and $hasSink -and $hasIp) {
            return [pscustomobject]@{ Status = 'ok'; Detail = 'sunshine.exe installed, service running, config complete' }
        }

        $missing = New-Object System.Collections.ArrayList
        if ($serviceStatus -ne 'Running') { [void]$missing.Add('service=' + $serviceStatus) }
        if (-not $hasSink) { [void]$missing.Add('virtual_sink missing') }
        if (-not $hasIp) { [void]$missing.Add('external_ip missing') }
        return [pscustomobject]@{ Status = 'partial'; Detail = ('sunshine.exe installed; ' + ($missing -join ', ')) }
    } catch {
        return [pscustomobject]@{ Status = 'missing'; Detail = ('probe failed: ' + (Format-SSException $_)) }
    }
}

function Invoke-Step {
    param([Parameter(Position = 0)] $Ctx)

    $items = New-Object System.Collections.ArrayList
    $installedNow = $false

    try {
        Write-SSLog $Ctx 'info' 'step sunshine: start'
        Set-SSProgress $Ctx 2 'sunshine'

        $exe = Get-SSSunshineExePath
        $msiName = ''

        if (-not (Test-Path -LiteralPath $exe)) {
            Set-SSProgress $Ctx 5 'sunshine release'
            $asset = Get-SSSunshineReleaseAsset $Ctx
            $msiName = $asset.Name
            Write-SSLog $Ctx 'info' ('sunshine release: ' + $asset.Version + ' / ' + $asset.Name + ' / ' + $asset.Arch)
            [void]$items.Add('release: ' + $asset.Version + ' (' + $asset.Arch + ')')

            Set-SSProgress $Ctx 10 ('download ' + $asset.Name)
            $msi = Invoke-SSDownload $Ctx $asset.Url $asset.Name 10 55
            [void]$items.Add('msi: ' + [System.IO.Path]::GetFileName($msi))

            Set-SSProgress $Ctx 58 'msiexec /qn'
            Install-SSSunshineMsi $Ctx $msi | Out-Null
            $installedNow = $true
            [void]$items.Add('install: msiexec exit 0')
        } else {
            [void]$items.Add('install: present')
        }

        if (-not (Test-Path -LiteralPath $exe)) { throw 'sunshine.exe missing after install' }

        Set-SSProgress $Ctx 62 'firewall'
        $firewallChanged = Add-SSSunshineFirewallRule $Ctx
        if ($firewallChanged) { [void]$items.Add('firewall: rule added') } else { [void]$items.Add('firewall: rule present') }

        Set-SSProgress $Ctx 68 'sunshine.conf'
        $configUpdate = Set-SSSunshineConfig $Ctx
        if ($configUpdate.Changed) { [void]$items.Add('config: updated') } else { [void]$items.Add('config: unchanged') }
        [void]$items.Add('virtual_sink: ' + $configUpdate.VirtualSink)
        [void]$items.Add('gamepad_driver: ' + $configUpdate.GamepadDriver)
        if ($configUpdate.ExternalIp) {
            [void]$items.Add('external_ip: ' + $configUpdate.ExternalIp)
        } else {
            [void]$items.Add('external_ip: not available (tailscale missing)')
        }

        Set-SSProgress $Ctx 74 'service'
        $serviceName = Get-SSSunshineServiceName
        $serviceStatus = Install-SSSunshineService $Ctx
        Write-SSLog $Ctx 'info' ('service status before restart: ' + $serviceStatus)

        $restarted = $false
        $needsRestart = ($installedNow -or $configUpdate.Changed -or ($serviceStatus -ne 'Running'))
        if (-not $needsRestart) {
            [void]$items.Add('service: Running (restart not required)')
        } else {
            try {
                if ($serviceStatus -eq 'Running') {
                    Restart-Service -Name $serviceName -Force -ErrorAction Stop
                    $restarted = $true
                } else {
                    Start-Service -Name $serviceName -ErrorAction Stop
                    $restarted = $true
                }
            } catch {
                [void]$items.Add('restart: failed (' + (Format-SSException $_) + ')')
                Write-SSLog $Ctx 'warn' ('service restart failed: ' + (Format-SSException $_))
            }
        }

        if ($restarted) {
            Set-SSProgress $Ctx 82 'service start (25s)'
            Start-Sleep -Seconds 25
            $running = Wait-SSUntil $Ctx { (Get-SSServiceStatus (Get-SSSunshineServiceName)) -eq 'Running' } 30 1000 'SunshineService running'
            if ($running) { [void]$items.Add('service: Running') } else { [void]$items.Add('service: not running') }

            $portsUp = Wait-SSUntil $Ctx { (Test-SSPortListening 47989) -and (Test-SSPortListening 47990) } 30 1000 'sunshine ports'
            if ($portsUp) { [void]$items.Add('ports: 47989, 47990 listening') } else { [void]$items.Add('ports: not listening yet') }
        }

        $finalStatus = Get-SSServiceStatus $serviceName
        $finalConfig = Read-SSConfigFile (Get-SSSunshineConfigPath)
        $sinkOk = $finalConfig.ContainsKey('virtual_sink') -and -not [string]::IsNullOrWhiteSpace([string]$finalConfig['virtual_sink'])

        Set-SSProgress $Ctx 88 'sunshine done'
        if (($finalStatus -eq 'Running') -and $sinkOk) {
            $code = 'already'
            if ($installedNow -or $configUpdate.Changed -or $firewallChanged) { $code = 'installed' }
            return New-SSResult $true $code ('sunshine ready; service=' + $finalStatus + '; config=' + $configUpdate.Path) @($items)
        }

        return New-SSResult $false 'failed' ('sunshine incomplete; service=' + $finalStatus + '; virtual_sink=' + [string]$sinkOk) @($items)
    } catch {
        $message = Format-SSException $_
        Write-SSLog $Ctx 'error' ('step sunshine failed: ' + $message)
        return New-SSResult $false 'failed' $message @($items)
    }
}

function Undo-Step {
    param(
        [Parameter(Position = 0)] $Ctx,
        # Undo target; defaults to the live config. The verification uses a copy.
        [string] $ConfigPath = '',
        [switch] $SkipServiceRestart
    )

    try {
        $target = $ConfigPath
        if ([string]::IsNullOrWhiteSpace($target)) { $target = Get-SSSunshineConfigPath }
        $backup = Get-SSBackupPath $Ctx $script:SSSunshineConfigBackupName

        if (-not (Test-Path -LiteralPath $backup)) {
            # No original state saved: do not touch anything.
            return [pscustomobject]@{ Ok = $false; Detail = ('backup missing: ' + $backup) }
        }

        if (Test-SSFileEqual $target $backup) {
            return [pscustomobject]@{ Ok = $true; Detail = 'nothing to undo' }
        }

        $directory = Split-Path -Parent $target
        if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
            New-Item -ItemType Directory -Force -Path $directory -ErrorAction Stop | Out-Null
        }

        Copy-Item -LiteralPath $backup -Destination $target -Force -ErrorAction Stop
        Write-SSLog $Ctx 'info' ('sunshine config restored from backup: ' + $backup)

        # The service only reads the config at start; restart it on the real
        # target. Test copies and explicit opt-out skip this.
        if ((-not $SkipServiceRestart) -and ($target -ieq (Get-SSSunshineConfigPath))) {
            $serviceName = Get-SSSunshineServiceName
            $status = Get-SSServiceStatus $serviceName
            if ($status -ne 'missing') {
                try {
                    if ($status -eq 'Running') {
                        Restart-Service -Name $serviceName -Force -ErrorAction Stop
                    } else {
                        Start-Service -Name $serviceName -ErrorAction Stop
                    }
                    $null = Wait-SSUntil $Ctx { (Get-SSServiceStatus $serviceName) -eq 'Running' } 30 1000 'SunshineService running'
                } catch {
                    Write-SSLog $Ctx 'warn' ('sunshine service restart failed: ' + (Format-SSException $_))
                }
            }
        }

        return [pscustomobject]@{ Ok = $true; Detail = 'config restored' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Detail = (Format-SSException $_) }
    }
}
