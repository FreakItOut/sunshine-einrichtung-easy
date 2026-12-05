#Requires -Version 5.1
<#
    step-apps.ps1 - Step "apps" (CONTRACT.md section 6).

    Reads/writes C:\Program Files\Sunshine\config\apps.json and applies
    $Ctx.Options.Apps (@{ Name; Path; AutoDetach }) plus optional removals.
#>

$script:StepMeta = @{
    Id       = 'apps'
    Order    = 40
    TitleKey = 'step.apps.title'
    DescKey  = 'step.apps.desc'
    Optional = $true
    Admin    = $true
}

$script:SSAppsBackupName = 'apps.json.original'

<#
.SYNOPSIS
    Reads apps.json and returns @{ Data; Apps; Env; Missing }.
#>
function Read-SSAppsConfig {
    param([Parameter(Position = 0)][string] $Path)

    $missing = $false
    $data = $null

    if (Test-Path -LiteralPath $Path) {
        $data = Read-SSJsonFile $Path $null
    } else {
        $missing = $true
    }

    if ($null -eq $data) {
        $data = [pscustomobject]@{ apps = @(); env = [pscustomobject]@{} }
        $missing = $true
    } elseif (-not ($data -is [System.Management.Automation.PSCustomObject])) {
        # A corrupt file (array/scalar) must not destroy apps.json on write.
        Write-SSLog $null 'warn' ('apps.json has unexpected root type: ' + $data.GetType().Name)
        $data = [pscustomobject]@{ apps = @(); env = [pscustomobject]@{} }
        $missing = $true
    }

    $apps = @()
    try {
        $apps = @($data.apps)
    } catch {
        $apps = @()
    }
    $apps = @($apps | Where-Object { $null -ne $_ })

    $envObject = $null
    try { $envObject = $data.env } catch { $envObject = $null }
    if ($null -eq $envObject) {
        $envObject = [pscustomobject]@{}
        $null = Set-SSJsonMember $data 'env' $envObject
    }

    return [pscustomobject]@{ Data = $data; Apps = $apps; Env = $envObject; Missing = $missing }
}

<#
.SYNOPSIS
    Builds one apps.json entry, preserving unknown keys of a replaced entry.
#>
function New-SSAppsEntry {
    param(
        [Parameter(Position = 0)] $Spec,
        [Parameter(Position = 1)] $Existing = $null
    )

    $name = ([string]$Spec.Name).Trim()
    $path = ([string]$Spec.Path).Trim().Trim('"')

    $autoDetach = $true
    try {
        if ($null -ne $Spec.AutoDetach) { $autoDetach = [bool]$Spec.AutoDetach }
    } catch {
        $autoDetach = $true
    }

    $entry = [ordered]@{}
    if ($Existing) {
        foreach ($property in $Existing.PSObject.Properties) {
            $entry[$property.Name] = $property.Value
        }
    }

    if (-not $entry.Contains('wait-all')) { $entry['wait-all'] = $true }
    if (-not $entry.Contains('exit-timeout')) { $entry['exit-timeout'] = 5 }
    if (-not $entry.Contains('elevated')) { $entry['elevated'] = $false }
    if (-not $entry.Contains('exclude-global-prep-cmd')) { $entry['exclude-global-prep-cmd'] = $false }
    if (-not $entry.Contains('output')) { $entry['output'] = '' }
    if (-not $entry.Contains('image-path')) { $entry['image-path'] = '' }

    $entry['name'] = $name
    $entry['cmd'] = $path
    $entry['working-dir'] = (Split-Path -Parent $path)
    $entry['auto-detach'] = $autoDetach

    $arguments = ''
    try {
        if ($Spec.Arguments) { $arguments = ([string]$Spec.Arguments).Trim() }
    } catch {
        $arguments = ''
    }
    if (-not [string]::IsNullOrWhiteSpace($arguments)) {
        $entry['cmd'] = (ConvertTo-SSArgument $path) + ' ' + $arguments
    }

    return ([pscustomobject]$entry)
}

<#
.SYNOPSIS
    Compares the identity fields of an existing app entry with the wanted one.
#>
function Test-SSAppsEntryEqual {
    param(
        [Parameter(Position = 0)] $Existing,
        [Parameter(Position = 1)] $Wanted
    )

    if (-not $Existing) { return $false }
    try {
        if (([string]$Existing.name) -ine ([string]$Wanted.name)) { return $false }
        if (([string]$Existing.cmd) -ine ([string]$Wanted.cmd)) { return $false }
        if (([string]$Existing.'working-dir') -ine ([string]$Wanted.'working-dir')) { return $false }
        if ([bool]$Existing.'auto-detach' -ne [bool]$Wanted.'auto-detach') { return $false }
        if ([bool]$Existing.'wait-all' -ne [bool]$Wanted.'wait-all') { return $false }
        if ([int]$Existing.'exit-timeout' -ne [int]$Wanted.'exit-timeout') { return $false }
        return $true
    } catch {
        return $false
    }
}

function Test-StepState {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $path = Get-SSSunshineAppsPath
        if (-not (Test-Path -LiteralPath $path)) {
            return [pscustomobject]@{ Status = 'missing'; Detail = 'apps.json not present' }
        }

        $config = Read-SSAppsConfig $path
        if ($config.Apps.Count -gt 0) {
            return [pscustomobject]@{ Status = 'ok'; Detail = ('apps.json with ' + [string]$config.Apps.Count + ' apps') }
        }
        return [pscustomobject]@{ Status = 'partial'; Detail = 'apps.json present but empty' }
    } catch {
        return [pscustomobject]@{ Status = 'missing'; Detail = ('probe failed: ' + (Format-SSException $_)) }
    }
}

function Invoke-Step {
    param([Parameter(Position = 0)] $Ctx)

    $items = New-Object System.Collections.ArrayList

    try {
        Write-SSLog $Ctx 'info' 'step apps: start'
        Set-SSProgress $Ctx 5 'apps'

        $specs = @()
        $rawSpecs = Get-SSOption $Ctx 'Apps' $null
        if ($null -ne $rawSpecs) { $specs = @($rawSpecs) }

        $removals = @()
        $rawRemovals = Get-SSOption $Ctx 'AppsRemove' $null
        if ($null -ne $rawRemovals) { $removals = @($rawRemovals) }

        if (($specs.Count -eq 0) -and ($removals.Count -eq 0)) {
            Set-SSProgress $Ctx 90 'apps skipped'
            return New-SSResult $true 'skipped' 'no app definitions provided' @($items)
        }

        $path = Get-SSSunshineAppsPath
        # Keep the pre-setup apps.json for Undo-Step (first run only).
        $backupPath = Get-SSBackupPath $Ctx $script:SSAppsBackupName
        $null = Backup-SSFileOnce $Ctx $backupPath $path

        $config = Read-SSAppsConfig $path
        $apps = New-Object System.Collections.ArrayList
        foreach ($app in @($config.Apps)) { [void]$apps.Add($app) }

        $changed = $false

        foreach ($spec in $specs) {
            if ($null -eq $spec) { continue }

            $name = ''
            try { $name = ([string]$spec.Name).Trim() } catch { $name = '' }
            if ([string]::IsNullOrWhiteSpace($name)) {
                Write-SSLog $Ctx 'warn' 'app spec without name ignored'
                continue
            }

            $remove = $false
            try { if ($null -ne $spec.Remove) { $remove = [bool]$spec.Remove } } catch { $remove = $false }
            $pathValue = ''
            try { $pathValue = ([string]$spec.Path).Trim() } catch { $pathValue = '' }
            if ([string]::IsNullOrWhiteSpace($pathValue)) { $remove = $true }

            $index = -1
            for ($i = 0; $i -lt $apps.Count; $i++) {
                if (([string]$apps[$i].name) -ieq $name) { $index = $i; break }
            }

            if ($remove) {
                if ($index -ge 0) {
                    $apps.RemoveAt($index)
                    $changed = $true
                    [void]$items.Add('removed: ' + $name)
                }
                continue
            }

            $existing = $null
            if ($index -ge 0) { $existing = $apps[$index] }

            $entry = New-SSAppsEntry $spec $existing
            if ($index -ge 0) {
                if (Test-SSAppsEntryEqual $existing $entry) {
                    [void]$items.Add('unchanged: ' + $name)
                } else {
                    $apps[$index] = $entry
                    $changed = $true
                    [void]$items.Add('replaced: ' + $name)
                }
            } else {
                [void]$apps.Add($entry)
                $changed = $true
                [void]$items.Add('added: ' + $name)
            }
        }

        foreach ($removal in $removals) {
            $name = ([string]$removal).Trim()
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            for ($i = $apps.Count - 1; $i -ge 0; $i--) {
                if (([string]$apps[$i].name) -ieq $name) {
                    $apps.RemoveAt($i)
                    $changed = $true
                    [void]$items.Add('removed: ' + $name)
                }
            }
        }

        if ($changed -or $config.Missing) {
            $null = Set-SSJsonMember $config.Data 'apps' @($apps)
            $null = Set-SSJsonMember $config.Data 'env' $config.Env
            $null = Write-SSJsonFile $path $config.Data 6
            Write-SSLog $Ctx 'info' ('apps.json written: ' + $path + ' (' + [string]$apps.Count + ' apps)')
        } else {
            Write-SSLog $Ctx 'debug' 'apps.json unchanged'
        }

        [void]$items.Add('apps: ' + [string]$apps.Count)
        Set-SSProgress $Ctx 90 'apps done'

        $code = 'already'
        if ($changed) { $code = 'installed' }
        return New-SSResult $true $code ('apps.json entries=' + [string]$apps.Count) @($items)
    } catch {
        $message = Format-SSException $_
        Write-SSLog $Ctx 'error' ('step apps failed: ' + $message)
        return New-SSResult $false 'failed' $message @($items)
    }
}

<#
.SYNOPSIS
    Returns the app names this run created (from the last step result).

.DESCRIPTION
    Uses the "added: <name>" items of $Ctx.Steps['apps'] so replaced or
    pre-existing entries are never removed. Falls back to the configured
    $Ctx.Options.Apps names when no step result is available.
#>
function Get-SSAppsUndoCreatedNames {
    param([Parameter(Position = 0)] $Ctx)

    $names = New-Object System.Collections.ArrayList
    $usedResult = $false

    try {
        $steps = $null
        if ($Ctx) { $steps = $Ctx.Steps }
        $result = $null
        if ($steps -is [System.Collections.IDictionary]) {
            if ($steps.Contains('apps')) { $result = $steps['apps'] }
        } elseif ($steps) {
            $property = $steps.PSObject.Properties['apps']
            if ($property) { $result = $property.Value }
        }

        if ($result) {
            $usedResult = $true
            foreach ($item in @($result.Items)) {
                $text = [string]$item
                if ($text -match '^added:\s*(?<name>.+)$') {
                    $name = $Matches['name'].Trim()
                    if (-not [string]::IsNullOrWhiteSpace($name)) { [void]$names.Add($name) }
                }
            }
        }
    } catch {
        # Fall through to the option names.
    }

    if (-not $usedResult) {
        try {
            $specs = Get-SSOption $Ctx 'Apps' $null
            foreach ($spec in @($specs)) {
                if ($null -eq $spec) { continue }
                $name = ''
                try { $name = ([string]$spec.Name).Trim() } catch { $name = '' }
                if (-not [string]::IsNullOrWhiteSpace($name)) { [void]$names.Add($name) }
            }
        } catch {
            # No usable option names.
        }
    }

    return @($names)
}

function Undo-Step {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $path = Get-SSSunshineAppsPath
        $backup = Get-SSBackupPath $Ctx $script:SSAppsBackupName

        if (Test-Path -LiteralPath $backup) {
            if (Test-SSFileEqual $path $backup) {
                return [pscustomobject]@{ Ok = $true; Detail = 'nothing to undo' }
            }

            $directory = Split-Path -Parent $path
            if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
                New-Item -ItemType Directory -Force -Path $directory -ErrorAction Stop | Out-Null
            }
            Copy-Item -LiteralPath $backup -Destination $path -Force -ErrorAction Stop
            Write-SSLog $Ctx 'info' ('apps.json restored from backup: ' + $backup)
            return [pscustomobject]@{ Ok = $true; Detail = 'apps.json restored' }
        }

        # No backup: only remove the entries this run created. Never replace
        # the original file (it may contain entries the user added himself).
        if (-not (Test-Path -LiteralPath $path)) {
            return [pscustomobject]@{ Ok = $true; Detail = 'nothing to undo' }
        }

        $created = @(Get-SSAppsUndoCreatedNames $Ctx)
        if ($created.Count -eq 0) {
            return [pscustomobject]@{ Ok = $true; Detail = 'nothing to undo' }
        }

        $config = Read-SSAppsConfig $path
        $remaining = New-Object System.Collections.ArrayList
        $removed = New-Object System.Collections.ArrayList
        foreach ($app in @($config.Apps)) {
            $name = ''
            try { $name = ([string]$app.name).Trim() } catch { $name = '' }

            $isCreated = $false
            if (-not [string]::IsNullOrWhiteSpace($name)) {
                foreach ($candidate in $created) {
                    if ($name -ieq [string]$candidate) { $isCreated = $true; break }
                }
            }

            if ($isCreated) {
                [void]$removed.Add($name)
            } else {
                [void]$remaining.Add($app)
            }
        }

        if ($removed.Count -eq 0) {
            return [pscustomobject]@{ Ok = $true; Detail = 'nothing to undo' }
        }

        $null = Set-SSJsonMember $config.Data 'apps' @($remaining)
        $null = Set-SSJsonMember $config.Data 'env' $config.Env
        $null = Write-SSJsonFile $path $config.Data 6
        Write-SSLog $Ctx 'info' ('apps.json entries removed: ' + ($removed -join ', '))
        return [pscustomobject]@{ Ok = $true; Detail = ('removed: ' + ($removed -join ', ')) }
    } catch {
        return [pscustomobject]@{ Ok = $false; Detail = (Format-SSException $_) }
    }
}
