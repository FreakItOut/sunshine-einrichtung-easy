#Requires -Version 5.1
<#
    step-tailscale.ps1 - Step "tailscale" (CONTRACT.md section 6).

    Detect Tailscale, install it as a best effort, read the Tailnet IPv4,
    write it to sunshine.conf (external_ip), tune the VPN transfer settings
    (packetsize from the Tailscale MTU, ping_timeout) and probe the HTTPS port.
#>

$script:StepMeta = @{
    Id       = 'tailscale'
    Order    = 30
    TitleKey = 'step.tailscale.title'
    DescKey  = 'step.tailscale.desc'
    Optional = $true
    Admin    = $true
}

$script:SSTailscaleInstallUrl = 'https://pkgs.tailscale.com/stable/tailscale-setup-latest.exe'
$script:SSTailscaleIpPattern = '^\d{1,3}(\.\d{1,3}){3}$'
$script:SSTailscalePingTimeout = '15000'
$script:SSTailscalePacketOverhead = 28 + 16

<#
.SYNOPSIS
    Returns the tailscale.exe path or $null.
#>
function Get-SSTailscaleExe {
    $candidates = @('C:\Program Files\Tailscale\tailscale.exe')
    try {
        $command = Get-Command 'tailscale' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { $candidates += [string]$command.Source }
    } catch {
        # Ignore lookup errors.
    }

    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

<#
.SYNOPSIS
    Returns the own Tailnet IPv4 (prefers 100.x.y.z) or $null.
#>
function Get-SSTailscaleIp {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Exe = ''
    )

    if ([string]::IsNullOrWhiteSpace($Exe)) { $Exe = Get-SSTailscaleExe }
    if ([string]::IsNullOrWhiteSpace($Exe)) { return $null }

    try {
        $run = Invoke-SSProcess $Ctx $Exe 'ip -4' 20 -Capture -Label 'tailscale-ip'
        if ($run.ExitCode -ne 0) {
            Write-SSLog $Ctx 'debug' ('tailscale ip failed: exit=' + [string]$run.ExitCode)
            return $null
        }

        $fallback = $null
        foreach ($line in ([string]$run.StdOut -split "`r?`n")) {
            $trimmed = $line.Trim()
            if ($trimmed -notmatch $script:SSTailscaleIpPattern) { continue }
            if ($trimmed.StartsWith('100.')) { return $trimmed }
            if (-not $fallback) { $fallback = $trimmed }
        }
        return $fallback
    } catch {
        Write-SSLog $Ctx 'debug' ('tailscale ip exception: ' + (Format-SSException $_))
        return $null
    }
}

<#
.SYNOPSIS
    Installs Tailscale silently. Best effort, returns a result object.
#>
function Install-SSTailscale {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $installer = Invoke-SSDownload $Ctx $script:SSTailscaleInstallUrl 'tailscale-setup-latest.exe' 5 35
        Set-SSProgress $Ctx 45 'tailscale install'
        $run = Invoke-SSProcess $Ctx $installer '/quiet' 600 -Label 'tailscale-setup'
        if ($run.TimedOut) { return [pscustomobject]@{ Ok = $false; Detail = 'tailscale setup timed out' } }
        if (($run.ExitCode -ne 0) -and ($run.ExitCode -ne 3010)) {
            return [pscustomobject]@{ Ok = $false; Detail = ('tailscale setup exit code ' + [string]$run.ExitCode) }
        }

        $found = Wait-SSUntil $Ctx { $null -ne (Get-SSTailscaleExe) } 120 2000 'tailscale.exe'
        if (-not $found) { return [pscustomobject]@{ Ok = $false; Detail = 'tailscale.exe missing after setup' } }
        return [pscustomobject]@{ Ok = $true; Detail = 'installed' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Detail = (Format-SSException $_) }
    }
}

<#
.SYNOPSIS
    Writes external_ip into sunshine.conf when the config exists.
#>
function Set-SSTailscaleExternalIp {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Ip
    )

    try {
        $configPath = Get-SSSunshineConfigPath
        $directory = Split-Path -Parent $configPath
        if (-not (Test-Path -LiteralPath $directory)) {
            return [pscustomobject]@{ Changed = $false; Path = $configPath; Skipped = $true; Detail = 'sunshine.conf directory missing' }
        }

        $values = [ordered]@{ 'external_ip' = $Ip }
        $update = Set-SSConfigValues $configPath $values
        return [pscustomobject]@{ Changed = [bool]$update.Changed; Path = $configPath; Skipped = $false; Detail = 'external_ip set' }
    } catch {
        throw ('cannot write external_ip: ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    Returns the IPv4 MTU of the Tailscale interface, or $null.

.DESCRIPTION
    Primary source: Get-NetIPInterface (InterfaceAlias *Tailscale*).
    Fallback: "netsh interface ipv4 show subinterfaces".
#>
function Get-SSTailscaleMtu {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $interfaces = @(Get-NetIPInterface -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { [string]$_.InterfaceAlias -like '*Tailscale*' })
        foreach ($interface in $interfaces) {
            $mtu = 0
            if ([int]::TryParse([string]$interface.NlMtu, [ref]$mtu)) {
                if (($mtu -gt 0) -and ($mtu -le 65535)) { return $mtu }
            }
        }
    } catch {
        Write-SSLog $Ctx 'debug' ('Get-NetIPInterface failed: ' + (Format-SSException $_))
    }

    try {
        $run = Invoke-SSProcess $Ctx 'netsh.exe' 'interface ipv4 show subinterfaces' 15 -Capture -Label 'tailscale-mtu'
        if ($run.ExitCode -eq 0) {
            foreach ($line in ([string]$run.StdOut -split "`r?`n")) {
                if ($line -notmatch 'Tailscale') { continue }
                if ($line -match '^\s*(\d{2,5})\s') {
                    $mtu = [int]$Matches[1]
                    if (($mtu -gt 0) -and ($mtu -le 65535)) { return $mtu }
                }
            }
        }
    } catch {
        Write-SSLog $Ctx 'debug' ('netsh mtu probe failed: ' + (Format-SSException $_))
    }

    return $null
}

<#
.SYNOPSIS
    Computes Sunshine's packetsize for a VPN MTU (MTU - 28 IP/UDP - 16).

.DESCRIPTION
    Returns an int clamped to 200..65535, or $null for an unusable MTU.
#>
function Get-SSPacketSize {
    param([Parameter(Position = 0)] $Mtu)

    try {
        $mtuValue = 0
        if (-not [int]::TryParse([string]$Mtu, [ref]$mtuValue)) { return $null }
        if ($mtuValue -le 0) { return $null }

        $size = $mtuValue - $script:SSTailscalePacketOverhead
        if ($size -lt 200) { $size = 200 }
        if ($size -gt 65535) { $size = 65535 }
        return $size
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Merges packetsize (from the Tailscale MTU) and ping_timeout into sunshine.conf.

.DESCRIPTION
    Returns [pscustomobject]@{ Changed; Skipped; Path; Mtu; PacketSize; PingTimeout; Detail }.
    When the MTU cannot be detected nothing is written at all (warning in the log).
#>
function Set-SSTailscaleNetworkTuning {
    param([Parameter(Position = 0)] $Ctx)

    $pingTimeout = $script:SSTailscalePingTimeout
    try {
        $configPath = Get-SSSunshineConfigPath
        $directory = Split-Path -Parent $configPath
        if (-not (Test-Path -LiteralPath $directory)) {
            return [pscustomobject]@{ Changed = $false; Skipped = $true; Path = $configPath; Mtu = $null; PacketSize = $null; PingTimeout = $pingTimeout; Detail = 'sunshine.conf directory missing' }
        }

        $mtu = Get-SSTailscaleMtu $Ctx
        $packetSize = $null
        if ($null -ne $mtu) { $packetSize = Get-SSPacketSize $mtu }
        if ($null -eq $packetSize) {
            Write-SSLog $Ctx 'warn' 'tailscale mtu not detected; packetsize and ping_timeout not changed'
            return [pscustomobject]@{ Changed = $false; Skipped = $true; Path = $configPath; Mtu = $mtu; PacketSize = $null; PingTimeout = $pingTimeout; Detail = 'tailscale mtu not detected' }
        }

        $values = [ordered]@{
            'packetsize'   = [string]$packetSize
            'ping_timeout' = $pingTimeout
        }
        $update = Set-SSConfigValues $configPath $values
        Write-SSLog $Ctx 'info' ('packetsize=' + [string]$packetSize + ' (MTU ' + [string]$mtu + '), ping_timeout=' + $pingTimeout + ', changed=' + [string][bool]$update.Changed)

        return [pscustomobject]@{
            Changed     = [bool]$update.Changed
            Skipped     = $false
            Path        = $configPath
            Mtu         = $mtu
            PacketSize  = $packetSize
            PingTimeout = $pingTimeout
            Detail      = 'network tuning merged'
        }
    } catch {
        $message = Format-SSException $_
        Write-SSLog $Ctx 'warn' ('network tuning failed: ' + $message)
        return [pscustomobject]@{ Changed = $false; Skipped = $true; Path = (Get-SSSunshineConfigPath); Mtu = $null; PacketSize = $null; PingTimeout = $pingTimeout; Detail = $message }
    }
}

function Test-StepState {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $exe = Get-SSTailscaleExe
        if (-not $exe) {
            return [pscustomobject]@{ Status = 'missing'; Detail = 'tailscale.exe not installed' }
        }

        $ip = Get-SSTailscaleIp $Ctx $exe
        if (-not $ip) {
            return [pscustomobject]@{ Status = 'partial'; Detail = 'tailscale installed, no IPv4 (not logged in?)' }
        }

        $configPath = Get-SSSunshineConfigPath
        $configValue = Get-SSConfigValue $configPath 'external_ip'
        if (-not ($configValue -and ($configValue.Trim() -eq $ip))) {
            return [pscustomobject]@{ Status = 'partial'; Detail = ('tailscale ip ' + $ip + ' not in sunshine.conf') }
        }

        # VPN transfer tuning: packetsize must match the current Tailscale MTU
        # (only checked when the MTU is readable), ping_timeout must be present.
        $tuningMissing = New-Object System.Collections.ArrayList
        $packetSize = Get-SSConfigValue $configPath 'packetsize'
        $pingTimeout = Get-SSConfigValue $configPath 'ping_timeout'
        if ([string]::IsNullOrWhiteSpace([string]$packetSize)) { [void]$tuningMissing.Add('packetsize missing') }
        if ([string]::IsNullOrWhiteSpace([string]$pingTimeout)) { [void]$tuningMissing.Add('ping_timeout missing') }

        $mtu = Get-SSTailscaleMtu $Ctx
        if ($null -ne $mtu) {
            $expected = Get-SSPacketSize $mtu
            if (($null -ne $expected) -and (-not [string]::IsNullOrWhiteSpace([string]$packetSize))) {
                if ([string]$packetSize -ne [string]$expected) {
                    [void]$tuningMissing.Add('packetsize=' + [string]$packetSize + ' (expected ' + [string]$expected + ' for MTU ' + [string]$mtu + ')')
                }
            }
        }

        if ($tuningMissing.Count -eq 0) {
            return [pscustomobject]@{ Status = 'ok'; Detail = ('tailscale ip ' + $ip + ' in sunshine.conf; packetsize=' + [string]$packetSize + '; ping_timeout=' + [string]$pingTimeout) }
        }
        return [pscustomobject]@{ Status = 'partial'; Detail = ('tailscale ip ' + $ip + ' in sunshine.conf; ' + ($tuningMissing -join ', ')) }
    } catch {
        return [pscustomobject]@{ Status = 'missing'; Detail = ('probe failed: ' + (Format-SSException $_)) }
    }
}

function Invoke-Step {
    param([Parameter(Position = 0)] $Ctx)

    $items = New-Object System.Collections.ArrayList
    $installedNow = $false

    try {
        Write-SSLog $Ctx 'info' 'step tailscale: start'
        Set-SSProgress $Ctx 3 'tailscale'

        $exe = Get-SSTailscaleExe
        if (-not $exe) {
            Set-SSProgress $Ctx 10 'tailscale download'
            $install = Install-SSTailscale $Ctx
            if (-not $install.Ok) {
                Write-SSLog $Ctx 'warn' ('tailscale install failed: ' + $install.Detail)
                # Best effort only (CONTRACT.md 5): report as a hint, not as a step failure.
                return New-SSResult $true 'skipped' ('tailscale unavailable: ' + $install.Detail) @($items)
            }
            $installedNow = $true
            $exe = Get-SSTailscaleExe
            [void]$items.Add('install: tailscale (' + (Split-Path -Leaf $exe) + ')')
        } else {
            [void]$items.Add('install: present')
        }

        if (-not $exe) {
            return New-SSResult $true 'skipped' 'tailscale.exe missing' @($items)
        }

        Set-SSProgress $Ctx 55 'tailscale ip'
        $ip = Get-SSTailscaleIp $Ctx $exe
        if (-not $ip) {
            [void]$items.Add('ip: none (not logged in)')
            return New-SSResult $false 'needs-login' 'tailscale not logged in; user must run "tailscale up"' @($items)
        }
        [void]$items.Add('ip: ' + $ip)

        Set-SSProgress $Ctx 70 'sunshine.conf external_ip'
        $update = Set-SSTailscaleExternalIp $Ctx $ip
        if ($update.Skipped) {
            [void]$items.Add('external_ip: skipped (' + $update.Detail + ')')
            Write-SSLog $Ctx 'warn' 'external_ip not written: sunshine.conf directory missing'
        } elseif ($update.Changed) {
            [void]$items.Add('external_ip: set')
        } else {
            [void]$items.Add('external_ip: unchanged')
        }

        Set-SSProgress $Ctx 74 'sunshine.conf packetsize'
        $tuning = Set-SSTailscaleNetworkTuning $Ctx
        if ($tuning.Skipped) {
            [void]$items.Add('packetsize: not set (' + $tuning.Detail + ')')
            Write-SSLog $Ctx 'warn' ('packetsize/ping_timeout not written: ' + $tuning.Detail)
        } else {
            $tuningSuffix = ''
            if (-not $tuning.Changed) { $tuningSuffix = ' (already)' }
            [void]$items.Add('packetsize: ' + [string]$tuning.PacketSize + ' (MTU ' + [string]$tuning.Mtu + ')' + $tuningSuffix)
            [void]$items.Add('ping_timeout: ' + $tuning.PingTimeout + $tuningSuffix)
        }

        # sunshine.conf changed after the sunshine step: restart so it takes effect.
        if ((-not $update.Skipped) -and ($update.Changed -or $tuning.Changed)) {
            $serviceName = Get-SSSunshineServiceName
            if ((Get-SSServiceStatus $serviceName) -eq 'Running') {
                try {
                    Restart-Service -Name $serviceName -Force -ErrorAction Stop
                    Set-SSProgress $Ctx 76 'sunshine restart (25s)'
                    Start-Sleep -Seconds 25
                    [void]$items.Add('sunshine: restarted')
                } catch {
                    [void]$items.Add('sunshine: restart failed')
                    Write-SSLog $Ctx 'warn' ('sunshine restart failed: ' + (Format-SSException $_))
                }
            }
        }

        Set-SSProgress $Ctx 82 'tailscale reachability'
        $url = 'https://' + $ip + ':47990/'
        $status = Get-SSHttpStatus $Ctx $url 15 -Insecure
        $reachable = ($status -eq 200) -or ($status -eq 401)
        if ($reachable) {
            [void]$items.Add('https: ' + [string]$status + ' (reachable)')
        } else {
            [void]$items.Add('https: ' + [string]$status + ' (unreachable)')
            Write-SSLog $Ctx 'warn' ('tailscale https probe failed: ' + [string]$status)
        }

        Set-SSProgress $Ctx 88 'tailscale done'
        $code = 'already'
        if ($installedNow -or $update.Changed -or $tuning.Changed) { $code = 'installed' }
        return New-SSResult $true $code ('tailscale ready; ip=' + $ip + '; https=' + [string]$status) @($items)
    } catch {
        $message = Format-SSException $_
        Write-SSLog $Ctx 'error' ('step tailscale failed: ' + $message)
        return New-SSResult $false 'failed' $message @($items)
    }
}

function Undo-Step {
    param([Parameter(Position = 0)] $Ctx)

    # Tailscale and the written external_ip are intentionally kept.
    return [pscustomobject]@{ Ok = $false; Detail = 'undo not supported for step tailscale' }
}
