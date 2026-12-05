#Requires -Version 5.1
<#
    step-audio.ps1 - Step "audio" (CONTRACT.md section 6).

    Voicemeeter Banana: detect, silent install (-i), start, patch the
    template profile (OutputDev index 1 = physical WDM device), load/save it
    through the Voicemeeter Remote API, set the Windows default playback
    device to Voicemeeter Input (all three roles) and add the autostart entry.

    Safety rules (practice test):
      * the existing %APPDATA% profile is backed up before any change
      * A1 must exist in Voicemeeter's own device list
      * after Command.Load the profile is saved to a temp file and A1 is
        verified to be a real device (never "-")
      * on any profile/role failure the backup and the previous default
        roles are restored

    The 5 minute watchdog adopts a live A1 the user picked in the Voicemeeter
    window (MME on a real render endpoint), and only repairs real faults:
    unset A1 (stored wish), another driver (same device as MME) or a gone
    device (physical default, wish profile kept).
#>

$script:StepMeta = @{
    Id       = 'audio'
    Order    = 20
    TitleKey = 'step.audio.title'
    DescKey  = 'step.audio.desc'
    Optional = $false
    Admin    = $true
}

$script:SSVoiceMeeterRemoteDll = 'C:\Program Files (x86)\VB\Voicemeeter\VoicemeeterRemote64.dll'
$script:SSVoiceMeeterInputName = 'Voicemeeter Input'
$script:SSVoiceMeeterAutostartKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$script:SSVoiceMeeterAutostartName = 'Voicemeeter'
$script:SSVoiceMeeterBackupFile = 'voicemeeter-default-backup.xml'
$script:SSVoiceMeeterAppDataBackup = 'voicemeeter-appdata.original.xml'
$script:SSVoiceMeeterCandidateFile = 'voicemeeter-candidate.xml'
$script:SSVoiceMeeterVerifyFile = 'voicemeeter-verify.xml'
$script:SSAudioRoleNames = @('console', 'multimedia', 'communications')
$script:SSVmSessionActive = $false
$script:SSVoiceMeeterLayoutDir = 'C:\ProgramData\VoiceMeeter'
$script:SSVoiceMeeterLayoutScript = 'apply-layout.ps1'
$script:SSVoiceMeeterLayoutProfile = 'sunshine.xml'
$script:SSVoiceMeeterLayoutLog = 'apply-layout.log'
$script:SSVoiceMeeterLayoutShortcut = 'Voicemeeter Layout.lnk'
$script:SSVoiceMeeterLayoutTask = 'Voicemeeter Layout Watch'
$script:SSVoiceMeeterLayoutVbs = 'apply-layout.vbs'
$script:SSTestToneFile = 'voicemeeter-test-tone.wav'
$script:SSAudioPeakThreshold = 0.01
$script:SSAudioRoleMode = $null   # $null | 'legacy' | 'factory' (learned per process)

# ---------------------------------------------------------------------------
# Interop definitions (compiled once per process)
# ---------------------------------------------------------------------------

$script:SSVoiceMeeterInteropTemplate = @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace SunshineSetup.Voicemeeter
{
    public static class Remote
    {
        [DllImport(@"__DLLPATH__", CallingConvention = CallingConvention.StdCall)]
        public static extern int VBVMR_Login();

        [DllImport(@"__DLLPATH__", CallingConvention = CallingConvention.StdCall)]
        public static extern int VBVMR_Logout();

        [DllImport(@"__DLLPATH__", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
        public static extern int VBVMR_SetParameterStringA(string paramName, string paramValue);

        [DllImport(@"__DLLPATH__", CallingConvention = CallingConvention.StdCall)]
        public static extern int VBVMR_Output_GetDeviceNumber();

        [DllImport(@"__DLLPATH__", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)]
        public static extern int VBVMR_Output_GetDeviceDescA(int index, out int deviceType, [Out] StringBuilder deviceName, [Out] StringBuilder hardwareId);
    }
}
'@

$script:SSSoundInteropSource = @'
using System;
using System.Runtime.InteropServices;

namespace SunshineSetup.Sound
{
    public enum PolicyRole { eConsole = 0, eMultimedia = 1, eCommunications = 2 }

    [Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IPolicyConfig
    {
        int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, out IntPtr ppFormat);
        int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, int bDefault, out IntPtr ppFormat);
        int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId);
        int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, IntPtr pEndpointFormat, IntPtr pMixFormat);
        int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, int bDefault, out long phnsDefaultDevicePeriod, out long phnsMinimumDevicePeriod);
        int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, ref long phnsPeriod);
        int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, out IntPtr pMode);
        int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, IntPtr mode);
        int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, IntPtr key, out IntPtr pv);
        int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, IntPtr key, IntPtr pv);
        // PreserveSig: a missing/changed interface is reported as HRESULT
        // (E_NOINTERFACE = 0x80004002) instead of throwing a COMException.
        [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, PolicyRole eRole);
        int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string wszDeviceId, int bVisible);
    }

    [ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")]
    internal class CPolicyConfigClient { }

    public static class AudioPolicy
    {
        // IIDs of the internal WinRT class "Windows.Media.Internal.AudioPolicyConfig".
        // The older {2a59116d-6c53-45e9-a1f3-e40ee6a40b24} (3 arguments) does not
        // exist on Windows 11 24H2/25H2 and answers E_NOINTERFACE.
        private static readonly string[] FactoryIids = new string[]
        {
            "ab3d4648-e242-459f-b02f-541c70306324", // Windows 11 / Windows 10 21H2+
            "2a59116d-6c4f-45e0-a74f-707e3fef9258", // Windows 10 1803 .. 21H1
            "32aa8e18-6496-4e24-9f94-b800e7eccc45"  // Windows 10 1709
        };

        [DllImport("combase.dll", ExactSpelling = true)]
        private static extern int RoGetActivationFactory(IntPtr activatableClassId, ref Guid iid, out IntPtr factory);

        [DllImport("combase.dll", ExactSpelling = true)]
        private static extern int WindowsCreateString([MarshalAs(UnmanagedType.LPWStr)] string sourceString, int length, out IntPtr hstring);

        [DllImport("combase.dll", ExactSpelling = true)]
        private static extern int WindowsDeleteString(IntPtr hstring);

        [DllImport("combase.dll", ExactSpelling = true)]
        private static extern int RoInitialize(int initType);

        [DllImport("combase.dll", ExactSpelling = true)]
        private static extern void RoUninitialize();

        // WinRT ABI: IUnknown (3) + IInspectable (3) + 19 IAudioPolicyConfig
        // members, so SetPersistedDefaultAudioEndpoint is vtable slot 25.
        private const int SetPersistedSlot = 25;

        [UnmanagedFunctionPointer(CallingConvention.StdCall)]
        private delegate int SetPersistedDefaultAudioEndpointDelegate(IntPtr self, uint processId, int flow, int role, IntPtr deviceId);

        private static bool Enter()
        {
            try
            {
                // MTA; RPC_E_CHANGED_MODE means the thread is already initialized.
                return RoInitialize(0) == 0;
            }
            catch
            {
                return false;
            }
        }

        private static void Leave(bool owner)
        {
            if (owner)
            {
                try { RoUninitialize(); } catch { }
            }
        }

        public static int SetDefaultLegacy(string deviceId, int role)
        {
            bool owner = Enter();
            object client = null;
            try
            {
                client = new CPolicyConfigClient();
                IPolicyConfig policy = (IPolicyConfig)client;
                return policy.SetDefaultEndpoint(deviceId, (PolicyRole)role);
            }
            catch (InvalidCastException ex) { return ex.HResult; }
            catch (COMException ex) { return ex.HResult; }
            catch (Exception ex) { return ex.HResult; }
            finally
            {
                if (client != null)
                {
                    try { Marshal.FinalReleaseComObject(client); } catch { }
                }
                Leave(owner);
            }
        }

        public static int SetDefaultFactory(string deviceId, int role, out int variant)
        {
            variant = 0;
            bool owner = Enter();
            IntPtr classH = IntPtr.Zero;
            string className = "Windows.Media.Internal.AudioPolicyConfig";
            try
            {
                int hr = WindowsCreateString(className, className.Length, out classH);
                if (hr != 0) { return hr; }

                int last = unchecked((int)0x80004005);
                int first = 0;
                for (int index = 0; index < FactoryIids.Length; index++)
                {
                    IntPtr factoryPtr = IntPtr.Zero;
                    IntPtr deviceH = IntPtr.Zero;
                    try
                    {
                        Guid iid = new Guid(FactoryIids[index]);
                        hr = RoGetActivationFactory(classH, ref iid, out factoryPtr);
                        if (hr != 0 || factoryPtr == IntPtr.Zero)
                        {
                            last = hr;
                            if (first == 0) { first = hr; }
                            continue;
                        }

                        hr = WindowsCreateString(deviceId, deviceId.Length, out deviceH);
                        if (hr != 0)
                        {
                            last = hr;
                            if (first == 0) { first = hr; }
                            continue;
                        }

                        IntPtr vtable = Marshal.ReadIntPtr(factoryPtr);
                        IntPtr function = Marshal.ReadIntPtr(vtable, SetPersistedSlot * IntPtr.Size);
                        if (function == IntPtr.Zero)
                        {
                            last = unchecked((int)0x80004003);
                            if (first == 0) { first = last; }
                            continue;
                        }

                        SetPersistedDefaultAudioEndpointDelegate call =
                            (SetPersistedDefaultAudioEndpointDelegate)Marshal.GetDelegateForFunctionPointer(
                                function, typeof(SetPersistedDefaultAudioEndpointDelegate));

                        // processId 0 = the user-wide default (older builds); on
                        // 21H2+ the same call is per-app and answers E_INVALIDARG.
                        hr = call(factoryPtr, 0u, 0, role, deviceH);
                        if (hr == 0)
                        {
                            variant = index + 1;
                            return 0;
                        }
                        last = hr;
                        if (first == 0) { first = hr; }
                    }
                    catch (Exception ex)
                    {
                        last = ex.HResult;
                        if (first == 0) { first = last; }
                    }
                    finally
                    {
                        if (deviceH != IntPtr.Zero) { try { WindowsDeleteString(deviceH); } catch { } }
                        if (factoryPtr != IntPtr.Zero) { try { Marshal.Release(factoryPtr); } catch { } }
                    }
                }
                return first != 0 ? first : last;
            }
            catch (Exception ex)
            {
                return ex.HResult;
            }
            finally
            {
                if (classH != IntPtr.Zero) { try { WindowsDeleteString(classH); } catch { } }
                Leave(owner);
            }
        }
    }
}
'@

<#
.SYNOPSIS
    Compiles the Voicemeeter Remote API bindings against the installed DLL.
#>
function Initialize-SSVoiceMeeterInterop {
    try {
        $existing = [System.Management.Automation.PSTypeName]'SunshineSetup.Voicemeeter.Remote'
        if ($existing.Type) {
            return $true
        }

        $dll = $script:SSVoiceMeeterRemoteDll
        if (-not (Test-Path -LiteralPath $dll)) { return $false }

        $escaped = $dll.Replace('"', '""')
        $source = $script:SSVoiceMeeterInteropTemplate.Replace('__DLLPATH__', $escaped)
        Add-Type -TypeDefinition $source -Language CSharp -ErrorAction Stop
        return $true
    } catch {
        Write-SSLog $null 'debug' ('voicemeeter interop unavailable: ' + (Format-SSException $_))
        return $false
    }
}

<#
.SYNOPSIS
    Compiles the IPolicyConfig (default endpoint) bindings.
#>
function Initialize-SSSoundInterop {
    try {
        $existing = [System.Management.Automation.PSTypeName]'SunshineSetup.Sound.AudioPolicy'
        if ($existing.Type) {
            return $true
        }
        Add-Type -TypeDefinition $script:SSSoundInteropSource -Language CSharp -ErrorAction Stop
        return $true
    } catch {
        Write-SSLog $null 'debug' ('sound policy interop unavailable: ' + (Format-SSException $_))
        return $false
    }
}

# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------

function Test-SSVoiceMeeterInstalled {
    try {
        return (Test-Path -LiteralPath (Get-SSVoicemeeterExePath))
    } catch {
        return $false
    }
}

<#
.SYNOPSIS
    True when a Voicemeeter process is running.
#>
function Test-SSVoiceMeeterProcess {
    try {
        $names = @('voicemeeterpro_x64', 'voicemeeterpro', 'voicemeeter_x64', 'voicemeeter')
        foreach ($name in $names) {
            $process = Get-Process -Name $name -ErrorAction SilentlyContinue
            if ($process) { return $true }
        }
    } catch {
        return $false
    }
    return $false
}

<#
.SYNOPSIS
    True when the "Voicemeeter Input" render endpoint exists.
#>
function Test-SSVoiceMeeterEndpoint {
    try {
        $devices = @(Find-SSAudioDevice $script:SSVoiceMeeterInputName)
        if ($devices.Count -gt 0) { return $true }
    } catch {
        # Fall back to the audio-info tool below.
    }

    try {
        $audioInfo = Join-Path (Get-SSSunshineDir) 'tools\audio-info.exe'
        if (Test-Path -LiteralPath $audioInfo) {
            $run = Invoke-SSProcess $null $audioInfo '' 20 -Capture -Label 'audio-info'
            if ($run.StdOut -match [regex]::Escape($script:SSVoiceMeeterInputName)) { return $true }
        }
    } catch {
        return $false
    }
    return $false
}

<#
.SYNOPSIS
    True when a Voicemeeter uninstall entry exists (installer exit code is
    unreliable, see the practice test).
#>
function Test-SSVoiceMeeterUninstallEntry {
    try {
        $roots = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
        )
        foreach ($root in $roots) {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
                try {
                    $property = Get-ItemProperty -LiteralPath $key.PSPath -Name 'DisplayName' -ErrorAction Stop
                    if ([string]$property.DisplayName -match 'Voicemeeter') { return $true }
                } catch {
                    # Skip entries without DisplayName.
                }
            }
        }
    } catch {
        return $false
    }
    return $false
}

function Get-SSVoiceMeeterProfilePath {
    try {
        $appData = $env:APPDATA
        if ([string]::IsNullOrWhiteSpace($appData)) {
            try { $appData = [Environment]::GetFolderPath('ApplicationData') } catch { $appData = $null }
        }
        if ([string]::IsNullOrWhiteSpace($appData)) { return $null }
        return (Join-Path $appData 'VoiceMeeterBananaDefault.xml')
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Reads A1 name and type from a Voicemeeter profile XML.

.DESCRIPTION
    Returns @{ Name; Type }. Type is the raw attribute string ('3' = WDM on
    the reference PC). Missing values are $null.
#>
function Get-SSVoiceMeeterA1Info {
    param([Parameter(Position = 0)][string] $Path)

    try {
        if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
            return @{ Name = $null; Type = $null }
        }
        $text = [System.IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($text)) { return @{ Name = $null; Type = $null } }

        $line = [regex]::Match($text, '<OutputDev\s+index=(?:''1''|"1")(?<attributes>[^>]*)>')
        if (-not $line.Success) { return @{ Name = $null; Type = $null } }
        $attributes = $line.Groups['attributes'].Value

        $name = $null
        $nameMatch = [regex]::Match($attributes, '\bname="([^"]*)"')
        if ($nameMatch.Success) { $name = $nameMatch.Groups[1].Value.Trim() }

        $type = $null
        $typeMatch = [regex]::Match($attributes, '\btype=(?:''([^'']*)''|"([^"]*)")')
        if ($typeMatch.Success) {
            if ($typeMatch.Groups[1].Success) { $type = $typeMatch.Groups[1].Value.Trim() }
            elseif ($typeMatch.Groups[2].Success) { $type = $typeMatch.Groups[2].Value.Trim() }
        }

        return @{ Name = $name; Type = $type }
    } catch {
        return @{ Name = $null; Type = $null }
    }
}

<#
.SYNOPSIS
    Reads the A1 output device name from a Voicemeeter profile XML.
#>
function Read-SSVoiceMeeterProfileA1 {
    param([Parameter(Position = 0)][string] $Path)

    try {
        $info = Get-SSVoiceMeeterA1Info $Path
        return $info.Name
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    True when an A1 device name is set (not "-", not empty).
#>
function Test-SSVoiceMeeterA1Name {
    param([Parameter(Position = 0)][string] $Name)

    try {
        if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
        return (($Name.Trim()) -ne '-')
    } catch {
        return $false
    }
}

<#
.SYNOPSIS
    Maps a profile A1 name to an active Windows render endpoint.

.DESCRIPTION
    Matches the full display name ("FriendlyName (Description)") or the
    friendly name. Voicemeeter truncates long names in some modes, so a
    unique prefix match is accepted as well. Returns $null when nothing fits.
#>
function Find-SSAudioDeviceByProfileName {
    param([Parameter(Position = 0)][string] $Name)

    try {
        if (-not (Test-SSVoiceMeeterA1Name $Name)) { return $null }
        $wanted = $Name.Trim()

        $devices = @(Get-SSAudioRenderDevices | Where-Object { $_.Active })
        foreach ($device in $devices) {
            if (((Get-SSAudioDeviceDisplayName $device) -ieq $wanted) -or ($device.Name -ieq $wanted)) {
                return $device
            }
        }

        if ($wanted.Length -ge 8) {
            foreach ($device in $devices) {
                $display = Get-SSAudioDeviceDisplayName $device
                if ($display -like ($wanted + '*')) { return $device }
                if ($wanted -like ($display + '*')) { return $device }
            }
        }
        return $null
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Returns Voicemeeter's own output device list (WDM entries preferred).

.DESCRIPTION
    Uses VBVMR_Output_GetDeviceNumber / VBVMR_Output_GetDeviceDescA inside
    the persistent remote session. Objects: Index, Type, Name, HardwareId.
    Returns an empty array when the remote API is unavailable.
#>
function Get-SSVoiceMeeterDeviceList {
    param([Parameter(Position = 0)] $Ctx)

    $devices = New-Object System.Collections.ArrayList
    try {
        if (-not (Open-SSVoiceMeeterSession $Ctx 15)) { return @() }

        $count = -1
        try {
            $count = [int][SunshineSetup.Voicemeeter.Remote]::VBVMR_Output_GetDeviceNumber()
        } catch {
            $count = -1
        }
        Write-SSLog $Ctx 'debug' ('voicemeeter device count: ' + [string]$count)

        if ($count -gt 0 -and $count -lt 1000) {
            for ($index = 0; $index -lt $count; $index++) {
                try {
                    $deviceType = 0
                    $nameBuffer = New-Object System.Text.StringBuilder 512
                    $hardwareBuffer = New-Object System.Text.StringBuilder 512
                    $result = [SunshineSetup.Voicemeeter.Remote]::VBVMR_Output_GetDeviceDescA($index, [ref]$deviceType, $nameBuffer, $hardwareBuffer)
                    if ($result -ne 0) { continue }
                    $name = $nameBuffer.ToString().Trim()
                    if ([string]::IsNullOrWhiteSpace($name)) { continue }
                    [void]$devices.Add([pscustomobject]@{
                        Index      = $index
                        Type       = $deviceType
                        Name       = $name
                        HardwareId = $hardwareBuffer.ToString().Trim()
                    })
                } catch {
                    # Skip a single broken entry.
                }
            }
        }
    } catch {
        Write-SSLog $Ctx 'warn' ('voicemeeter device list failed: ' + (Format-SSException $_))
        return @()
    }

    return @($devices)
}

<#
.SYNOPSIS
    Returns the device names Voicemeeter accepts for A1 for a driver.

.DESCRIPTION
    MME (type 1) is the working default on the reference PC; WDM (type 3) is
    opt-in. Falls back to the Windows endpoint list when the remote API is
    unavailable.
#>
function Get-SSVoiceMeeterDeviceNames {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Driver = 'mme'
    )

    $names = New-Object System.Collections.ArrayList
    $wantedType = 1
    if ($Driver -ieq 'wdm') { $wantedType = 3 }
    elseif ($Driver -ieq 'all') { $wantedType = 0 }

    try {
        $list = @(Get-SSVoiceMeeterDeviceList $Ctx)
        if ($wantedType -gt 0) {
            $typed = @($list | Where-Object { $_.Type -eq $wantedType })
            if ($typed.Count -gt 0) { $list = $typed }
        }
        foreach ($device in $list) {
            if (-not [string]::IsNullOrWhiteSpace($device.Name)) { [void]$names.Add($device.Name) }
        }
    } catch {
        $names.Clear()
    }

    if ($names.Count -eq 0) {
        # Fallback: compare against the Windows endpoint list.
        foreach ($device in @(Get-SSAudioRenderDevices)) {
            try {
                if (-not $device.Active) { continue }
                if ($device.Name -match $script:SSAudioExcludePattern) { continue }
                $display = Get-SSAudioDeviceDisplayName $device
                if (-not [string]::IsNullOrWhiteSpace($display)) {
                    [void]$names.Add($display)
                    if ($Driver -ine 'wdm') {
                        [void]$names.Add((Get-SSVoiceMeeterProfileDeviceName $display $Driver))
                    }
                }
                if (-not [string]::IsNullOrWhiteSpace($device.Name)) { [void]$names.Add($device.Name) }
            } catch {
                # Skip a single broken endpoint.
            }
        }
    }

    return @($names)
}

<#
.SYNOPSIS
    True when a device name exists in Voicemeeter's device list.
#>
function Test-SSVoiceMeeterDeviceName {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Name,
        [Parameter(Position = 2)][string[]] $Names = @()
    )

    try {
        if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
        if ($null -eq $Names -or @($Names).Count -eq 0) {
            $Names = @(Get-SSVoiceMeeterDeviceNames $Ctx 'all')
        }

        $wanted = $Name.Trim()
        foreach ($candidate in @($Names)) {
            if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
            $current = $candidate.Trim()
            if ($current -ieq $wanted) { return $true }
            # MME truncates names to 31 characters.
            if ($wanted.Length -ge 12 -and $current.Length -gt $wanted.Length -and $current.StartsWith($wanted, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
            if ($current.Length -eq 31 -and $wanted.Length -gt $current.Length -and $wanted.StartsWith($current, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
        return $false
    } catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# Download and install
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Resolves the current Voicemeeter Banana setup ZIP URL from the vendor page.
#>
function Get-SSVoiceMeeterZipUrl {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $pageUrl = 'https://vb-audio.com/Voicemeeter/banana.htm'
        $html = Get-SSHttpText $Ctx $pageUrl 30
        if ([string]::IsNullOrWhiteSpace($html)) { throw 'voicemeeter page unavailable' }

        $pattern = 'https://download\.vb-audio\.com/Download_CABLE/VoicemeeterSetup_v\d+\.zip'
        $match = [regex]::Match($html, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $match.Success) { throw 'voicemeeter zip url not found on vendor page' }
        return $match.Value
    } catch {
        throw ('voicemeeter download lookup failed: ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    Downloads and silently installs Voicemeeter Banana (-i).
#>
function Install-SSVoiceMeeter {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $zipUrl = Get-SSVoiceMeeterZipUrl $Ctx
        $uri = New-Object System.Uri($zipUrl)
        $zipName = [System.IO.Path]::GetFileName($uri.AbsolutePath)
        if ([string]::IsNullOrWhiteSpace($zipName)) { $zipName = 'VoicemeeterSetup.zip' }

        Write-SSLog $Ctx 'info' ('voicemeeter download: ' + $zipUrl)
        $zip = Invoke-SSDownload $Ctx $zipUrl $zipName 8 40

        $work = Join-Path (Get-SSWorkDir $Ctx) 'voicemeeter'
        Set-SSProgress $Ctx 44 'voicemeeter extract'
        Expand-SSArchive $Ctx $zip $work -Force | Out-Null

        $setup = $null
        try {
            $setup = @(Get-ChildItem -LiteralPath $work -Recurse -File -Filter 'voicemeeterprosetup.exe' -ErrorAction Stop) | Select-Object -First 1
        } catch {
            $setup = $null
        }
        if (-not $setup) { throw 'voicemeeterprosetup.exe not found in archive' }

        Write-SSLog $Ctx 'info' ('voicemeeter setup: ' + $setup.FullName + ' -i')
        Set-SSProgress $Ctx 50 'voicemeeter install'
        $run = Invoke-SSProcess $Ctx $setup.FullName '-i' 900 -Label 'voicemeeter-setup'

        Write-SSLog $Ctx 'info' ('voicemeeter setup exit code=' + [string]$run.ExitCode + ' timeout=' + [string]$run.TimedOut)
        if ($run.TimedOut) { throw 'voicemeeter setup timed out' }
        if (@(0, 1, 3010) -notcontains $run.ExitCode) {
            Write-SSLog $Ctx 'warn' ('voicemeeter setup returned unexpected exit code ' + [string]$run.ExitCode + '; checking installed state')
        }

        # The vendor installer reports exit code 1 even when the install
        # succeeded. The installed state decides, not the exit code.
        $stateOk = Wait-SSUntil $Ctx {
            (Test-SSVoiceMeeterProcess) -or
            (Test-SSVoiceMeeterEndpoint) -or
            (Test-SSVoiceMeeterInstalled) -or
            (Test-SSVoiceMeeterUninstallEntry)
        } 180 2000 'voicemeeter installation state'
        if (-not $stateOk) {
            throw ('voicemeeter installation not detected (setup exit code ' + [string]$run.ExitCode + ')')
        }
        Write-SSLog $Ctx 'info' 'voicemeeter installation state detected'

        $installed = Wait-SSUntil $Ctx { Test-Path -LiteralPath (Get-SSVoicemeeterExePath) } 120 2000 'voicemeeterpro_x64.exe'
        if (-not $installed) { throw 'voicemeeterpro_x64.exe missing after setup' }

        Set-SSProgress $Ctx 58 'voicemeeter driver'
        $endpoint = Wait-SSUntil $Ctx { Test-SSVoiceMeeterEndpoint } 90 2000 'Voicemeeter Input endpoint'
        if (-not $endpoint) {
            # Not fatal: Start-SSVoiceMeeter and the step wait once more.
            Write-SSLog $Ctx 'warn' 'Voicemeeter Input endpoint not visible yet; continuing'
        }

        return $true
    } catch {
        throw ('voicemeeter install failed: ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    Starts Voicemeeter when it is not running and waits for the remote API.
#>
function Start-SSVoiceMeeter {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $exe = Get-SSVoicemeeterExePath
        if (-not (Test-Path -LiteralPath $exe)) { throw 'voicemeeterpro_x64.exe missing' }

        $started = $false
        if (-not (Test-SSVoiceMeeterProcess)) {
            Write-SSLog $Ctx 'info' 'voicemeeter start'
            try {
                Start-Process -FilePath $exe | Out-Null
                $started = $true
            } catch {
                throw ('cannot start voicemeeter: ' + (Format-SSException $_))
            }
        }

        Set-SSProgress $Ctx 60 'voicemeeter start (8s)'
        Start-Sleep -Seconds 8

        $ready = Wait-SSUntil $Ctx { Test-SSVoiceMeeterProcess } 30 1000 'voicemeeter process'
        if (-not $ready) { throw 'voicemeeter process did not start' }

        return [pscustomobject]@{ Started = $started; Running = $true }
    } catch {
        throw ('voicemeeter start failed: ' + (Format-SSException $_))
    }
}

# ---------------------------------------------------------------------------
# Remote API and profile
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Opens the Voicemeeter Remote API session once per process.

.DESCRIPTION
    Logging in/out repeatedly makes Voicemeeter silently ignore later
    Command.Load/Command.Save calls. The session therefore stays open for the
    life of the PowerShell process (it is released when the process exits).
#>
function Open-SSVoiceMeeterSession {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][int] $TimeoutSeconds = 15
    )

    try {
        if ($script:SSVmSessionActive) { return $true }
        if (-not (Initialize-SSVoiceMeeterInterop)) { return $false }

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ((Get-Date) -lt $deadline) {
            try {
                $login = [SunshineSetup.Voicemeeter.Remote]::VBVMR_Login()
                if ($login -ge 0) {
                    $script:SSVmSessionActive = $true
                    Write-SSLog $Ctx 'debug' ('voicemeeter remote login: ' + [string]$login)
                    return $true
                }
            } catch {
                # Voicemeeter not ready yet.
            }
            Start-Sleep -Milliseconds 1000
        }

        Write-SSLog $Ctx 'warn' 'voicemeeter remote login failed'
        return $false
    } catch {
        return $false
    }
}

<#
.SYNOPSIS
    Keeps the remote session open (see Open-SSVoiceMeeterSession).
#>
function Close-SSVoiceMeeterSession {
    param([Parameter(Position = 0)] $Ctx)

    try {
        # Intentionally a no-op during the process lifetime. Voicemeeter drops
        # commands from a session that was opened after a Logout in the same
        # process, so logging out would break every later step run.
        Write-SSLog $Ctx 'debug' 'voicemeeter remote session stays open for this process'
        return $true
    } catch {
        return $false
    }
}

<#
.SYNOPSIS
    Calls VBVMR_SetParameterStringA inside the persistent session.
#>
function Invoke-SSVoiceMeeterRemote {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Name,
        [Parameter(Position = 2)][string] $Value,
        [Parameter(Position = 3)][int] $TimeoutSeconds = 15
    )

    if (-not (Open-SSVoiceMeeterSession $Ctx $TimeoutSeconds)) {
        return [pscustomobject]@{ Ok = $false; Detail = 'voicemeeter remote login failed' }
    }

    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $result = -1
        try {
            $result = [SunshineSetup.Voicemeeter.Remote]::VBVMR_SetParameterStringA($Name, $Value)
        } catch {
            $result = -1
        }

        if ($result -eq 0) {
            Write-SSLog $Ctx 'debug' ('voicemeeter ' + $Name + ' => 0')
            return [pscustomobject]@{ Ok = $true; Detail = 'result=0' }
        }

        Write-SSLog $Ctx 'warn' ('voicemeeter ' + $Name + ' => ' + [string]$result)
        if ($attempt -eq 1) {
            # Maybe Voicemeeter restarted: open a fresh session once.
            $script:SSVmSessionActive = $false
            $null = Open-SSVoiceMeeterSession $Ctx $TimeoutSeconds
        }
    }

    return [pscustomobject]@{ Ok = $false; Detail = ('result=' + [string]$result) }
}

<#
.SYNOPSIS
    Builds the patched profile content for A1.

.DESCRIPTION
    Takes assets\voicemeeter-template.xml (or the profile passed as
    $SourcePath, so every other setting is preserved) and replaces only the
    OutputDev index='1' line. The default driver is MME (type='1') with the
    device name truncated to 31 characters; WDM (type='3') is used when
    $Driver is 'wdm'. Throws when the device name is empty or "-"; a profile
    with an unset A1 is never produced.
#>
function New-SSVoiceMeeterProfileContent {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $DeviceName,
        [Parameter(Position = 2)][string] $Driver = 'mme',
        [Parameter(Position = 3)][string] $SourcePath = ''
    )

    try {
        if (-not (Test-SSVoiceMeeterA1Name $DeviceName)) { throw 'A1 device name required' }

        $template = $SourcePath
        if ([string]::IsNullOrWhiteSpace($template)) {
            $root = Get-SSRoot $Ctx
            $template = Join-Path $root 'assets\voicemeeter-template.xml'
        }
        if (-not (Test-Path -LiteralPath $template)) { throw ('voicemeeter template missing: ' + $template) }

        $content = [System.IO.File]::ReadAllText($template)
        if ([string]::IsNullOrWhiteSpace($content)) { throw 'voicemeeter template empty' }

        $profileName = Get-SSVoiceMeeterProfileDeviceName $DeviceName $Driver
        if (-not (Test-SSVoiceMeeterA1Name $profileName)) { throw 'A1 device name required' }

        $deviceType = '1'
        if ($Driver -ieq 'wdm') { $deviceType = '3' }

        $escapedName = $profileName
        $escapedName = $escapedName.Replace('&', '&amp;')
        $escapedName = $escapedName.Replace('"', '&quot;')
        $escapedName = $escapedName.Replace('<', '&lt;')
        $escapedName = $escapedName.Replace('>', '&gt;')

        $replacement = '<OutputDev index=''1'' type=''' + $deviceType + ''' name="' + $escapedName + '" />'
        $pattern = '<OutputDev\s+index=(?:''1''|"1")[^>]*?/>'
        $regex = New-Object System.Text.RegularExpressions.Regex($pattern)
        $match = $regex.Match($content)
        if (-not $match.Success) { throw 'OutputDev index 1 not found in template' }

        # Manual splice: replacement strings with "$" in a device name stay literal.
        return ($content.Substring(0, $match.Index) + $replacement + $content.Substring($match.Index + $match.Length))
    } catch {
        throw ('cannot build voicemeeter profile: ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    Copies the current profile to the work folder before any change.
#>
function Backup-SSVoiceMeeterProfile {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $ProfilePath
    )

    try {
        $work = Get-SSWorkDir $Ctx
        $backup = Join-Path $work $script:SSVoiceMeeterBackupFile

        if (Test-Path -LiteralPath $ProfilePath) {
            Copy-Item -LiteralPath $ProfilePath -Destination $backup -Force -ErrorAction Stop
            Write-SSLog $Ctx 'info' ('voicemeeter profile backup: ' + $backup)
            return $backup
        }

        if (Test-Path -LiteralPath $backup) {
            try { Remove-Item -LiteralPath $backup -Force -ErrorAction Stop } catch { }
        }
        Write-SSLog $Ctx 'debug' 'voicemeeter profile backup: no existing profile'
        return $null
    } catch {
        throw ('voicemeeter profile backup failed: ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    Restores the backed up profile, reloads it and verifies A1.

.DESCRIPTION
    After copying the backup back, the profile is loaded and A1 is checked
    via Command.Save. If the live state still has no usable A1, Voicemeeter
    is restarted once so it reads the restored profile at startup.
#>
function Restore-SSVoiceMeeterProfileFile {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $BackupPath,
        [Parameter(Position = 2)][string] $ProfilePath
    )

    try {
        $fromBackup = $false
        if (-not [string]::IsNullOrWhiteSpace($BackupPath) -and (Test-Path -LiteralPath $BackupPath)) {
            if (-not [string]::IsNullOrWhiteSpace($ProfilePath)) {
                Copy-Item -LiteralPath $BackupPath -Destination $ProfilePath -Force -ErrorAction Stop
            }
            $fromBackup = $true
        }

        $loadTarget = $BackupPath
        if (-not $fromBackup) { $loadTarget = $ProfilePath }
        if (-not [string]::IsNullOrWhiteSpace($loadTarget) -and (Test-Path -LiteralPath $loadTarget)) {
            $load = Invoke-SSVoiceMeeterRemote $Ctx 'Command.Load' $loadTarget 20
            Write-SSLog $Ctx 'warn' ('voicemeeter profile restore load: ' + $load.Detail)
            Start-Sleep -Seconds 3
        }

        $work = Get-SSWorkDir $Ctx
        $checkPath = Join-Path $work 'voicemeeter-rollback-check.xml'
        $check = Get-SSVoiceMeeterSavedA1 $Ctx $checkPath
        if ($check.Ok) {
            Write-SSLog $Ctx 'warn' ('voicemeeter profile restored; A1=' + $check.Name)
            return $true
        }

        # The live state could not be repaired remotely: restart Voicemeeter so
        # the restored AppData profile is read at startup.
        Write-SSLog $Ctx 'warn' 'voicemeeter state not restored remotely; restarting voicemeeter'
        $script:SSVmSessionActive = $false
        foreach ($name in @('voicemeeterpro_x64', 'voicemeeterpro', 'voicemeeter_x64', 'voicemeeter')) {
            try {
                $process = Get-Process -Name $name -ErrorAction SilentlyContinue
                if ($process) { $process | Stop-Process -Force -ErrorAction Stop }
            } catch { }
        }
        Start-Sleep -Seconds 2
        Start-SSVoiceMeeter $Ctx | Out-Null
        Start-Sleep -Seconds 2

        $check = Get-SSVoiceMeeterSavedA1 $Ctx $checkPath
        Write-SSLog $Ctx 'warn' ('voicemeeter restart restore: ok=' + [string]$check.Ok + ' A1=' + [string]$check.Name)
        return [bool]$check.Ok
    } catch {
        Write-SSLog $Ctx 'error' ('voicemeeter profile restore failed: ' + (Format-SSException $_))
        return $false
    }
}

<#
.SYNOPSIS
    Saves the live Voicemeeter state to a temp file and verifies A1.

.DESCRIPTION
    Returns @{ Ok; Name; Detail }. Ok is only true when A1 is a real device
    name (not empty, not "-").
#>
function Get-SSVoiceMeeterSavedA1 {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $SavePath
    )

    try {
        if ([string]::IsNullOrWhiteSpace($SavePath)) { return @{ Ok = $false; Name = ''; Detail = 'save path missing' } }
        if (Test-Path -LiteralPath $SavePath) {
            try { Remove-Item -LiteralPath $SavePath -Force -ErrorAction Stop } catch { }
        }

        $save = Invoke-SSVoiceMeeterRemote $Ctx 'Command.Save' $SavePath 20
        if (-not $save.Ok) {
            return @{ Ok = $false; Name = ''; Detail = ('Command.Save failed: ' + $save.Detail) }
        }

        # Command.Save is processed asynchronously by Voicemeeter.
        $appeared = Wait-SSUntil $Ctx { Test-Path -LiteralPath $SavePath } 8 250 'voicemeeter save file'
        if (-not $appeared) {
            return @{ Ok = $false; Name = ''; Detail = 'Command.Save produced no file' }
        }

        $name = Read-SSVoiceMeeterProfileA1 $SavePath
        $info = Get-SSVoiceMeeterA1Info $SavePath
        $ok = Test-SSVoiceMeeterA1Name $name
        return @{ Ok = $ok; Name = $name; Type = $info.Type; Detail = ('A1=' + [string]$name) }
    } catch {
        return @{ Ok = $false; Name = ''; Detail = (Format-SSException $_) }
    }
}

<#
.SYNOPSIS
    Builds the device name stored in the profile for a driver.

.DESCRIPTION
    WDM uses the full "FriendlyName (Description)". MME (default) is
    limited to 31 characters by Voicemeeter.
#>
function Get-SSVoiceMeeterProfileDeviceName {
    param(
        [Parameter(Position = 0)][string] $Name,
        [Parameter(Position = 1)][string] $Driver = 'mme'
    )

    try {
        if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
        $clean = $Name.Trim()
        if ($Driver -ieq 'wdm') { return $clean }
        if ($clean.Length -gt 31) { return $clean.Substring(0, 31) }
        return $clean
    } catch {
        return ''
    }
}

<#
.SYNOPSIS
    Returns the driver requested in $Ctx.Options ('mme' default, 'wdm' opt-in).
#>
function Get-SSAudioDriver {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $requested = [string](Get-SSOption $Ctx 'AudioDriver' '')
        if ($requested.Trim() -ieq 'wdm') { return 'wdm' }
        return 'mme'
    } catch {
        return 'mme'
    }
}

<#
.SYNOPSIS
    True when a saved A1 name is usable: set, known to Voicemeeter or
    resolvable to a Windows endpoint (handles truncated names).
#>
function Test-SSVoiceMeeterSavedA1Accepted {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Name
    )

    try {
        if (-not (Test-SSVoiceMeeterA1Name $Name)) { return $false }
        if (Test-SSVoiceMeeterDeviceName $Ctx $Name) { return $true }
        if (Find-SSAudioDeviceByProfileName $Name) { return $true }
        return $false
    } catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# Configured (desired) A1 device and device-loss fallback
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Reads the A1 device the user wants: AppData profile first, layout profile
    as a second source.

.DESCRIPTION
    Returns @{ Name; Type; Source } or $null when no profile carries a real
    A1 device name. The AppData profile is the one this step writes, so it
    drives the decision; the ProgramData layout profile is only used when the
    AppData profile has no usable A1.
#>
function Get-SSAudioConfiguredA1Info {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $sources = New-Object System.Collections.ArrayList
        $profilePath = Get-SSVoiceMeeterProfilePath
        if (-not [string]::IsNullOrWhiteSpace($profilePath)) { [void]$sources.Add($profilePath) }
        [void]$sources.Add((Join-Path $script:SSVoiceMeeterLayoutDir $script:SSVoiceMeeterLayoutProfile))

        foreach ($source in @($sources)) {
            if ([string]::IsNullOrWhiteSpace($source)) { continue }
            if (-not (Test-Path -LiteralPath $source)) { continue }
            $info = Get-SSVoiceMeeterA1Info $source
            if (Test-SSVoiceMeeterA1Name $info.Name) {
                return [pscustomobject]@{
                    Name   = [string]$info.Name
                    Type   = $info.Type
                    Source = [string]$source
                }
            }
        }
    } catch {
        # A broken profile means "not configured"; the automatic path runs.
    }
    return $null
}

<#
.SYNOPSIS
    Resolves the configured A1 device to an active physical render endpoint.

.DESCRIPTION
    Returns @{ Name; Device; Present; Source }. Present is only true when the
    configured name maps to an active, non virtual render endpoint. A missing
    device (unplugged USB headset) therefore reports Name set, Present false.
#>
function Resolve-SSAudioConfiguredDevice {
    param([Parameter(Position = 0)] $Ctx)

    $result = [pscustomobject]@{ Name = $null; Device = $null; Present = $false; Source = $null }
    try {
        $info = Get-SSAudioConfiguredA1Info $Ctx
        if (-not $info) { return $result }

        $result.Name = [string]$info.Name
        $result.Source = [string]$info.Source

        $device = Find-SSAudioDeviceByProfileName $info.Name
        if ($device -and ($device.Name -notmatch $script:SSAudioExcludePattern)) {
            $result.Device = $device
            $result.Present = $true
        }
    } catch {
        # Treated as "not resolvable" by the caller.
    }
    return $result
}

<#
.SYNOPSIS
    Points the live Voicemeeter state at a A1 device without publishing it.

.DESCRIPTION
    Used when the configured A1 device has disappeared: a temporary profile
    (copy of the desired profile, only the A1 line replaced) is loaded through
    Command.Load and verified through Command.Save. Neither the AppData profile
    nor the ProgramData layout profile is touched, so the wish configuration
    comes back as soon as the device returns. Never throws.
#>
function Set-SSVoiceMeeterRuntimeA1 {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $ProfileDeviceName,
        [Parameter(Position = 2)][string] $Driver = 'mme',
        [Parameter(Position = 3)][string] $SourcePath = ''
    )

    try {
        if (-not (Test-SSVoiceMeeterA1Name $ProfileDeviceName)) {
            return [pscustomobject]@{ Ok = $false; Name = ''; Changed = $false; Detail = 'A1 device name required' }
        }

        $work = Get-SSWorkDir $Ctx
        $runtime = Join-Path $work 'voicemeeter-runtime.xml'
        $verify = Join-Path $work 'voicemeeter-runtime-verify.xml'

        if ([string]::IsNullOrWhiteSpace($SourcePath) -or -not (Test-Path -LiteralPath $SourcePath)) {
            $SourcePath = Get-SSVoiceMeeterProfilePath
        }

        $content = $null
        if (-not [string]::IsNullOrWhiteSpace($SourcePath) -and (Test-Path -LiteralPath $SourcePath)) {
            $content = New-SSVoiceMeeterProfileContent $Ctx $ProfileDeviceName $Driver $SourcePath
        } else {
            $content = New-SSVoiceMeeterProfileContent $Ctx $ProfileDeviceName $Driver
        }
        [System.IO.File]::WriteAllText($runtime, $content, (New-Object System.Text.UTF8Encoding($false)))

        $expectedType = '1'
        if ($Driver -ieq 'wdm') { $expectedType = '3' }

        $live = Get-SSVoiceMeeterSavedA1 $Ctx $verify
        $already = $false
        if ($live.Ok -and ([string]$live.Type -eq $expectedType) -and ([string]$live.Name -ieq $ProfileDeviceName)) {
            $already = $true
        }

        if (-not $already) {
            $load = Invoke-SSVoiceMeeterRemote $Ctx 'Command.Load' $runtime 20
            if (-not $load.Ok) {
                return [pscustomobject]@{ Ok = $false; Name = ''; Changed = $false; Detail = ('Command.Load failed: ' + $load.Detail) }
            }
            Start-Sleep -Seconds 2
        }

        $check = Get-SSVoiceMeeterSavedA1 $Ctx $verify
        if (-not $check.Ok) {
            return [pscustomobject]@{ Ok = $false; Name = ''; Changed = $false; Detail = ('runtime A1 verification failed: ' + $check.Detail) }
        }
        if (-not (Test-SSVoiceMeeterSavedA1Accepted $Ctx $check.Name)) {
            return [pscustomobject]@{ Ok = $false; Name = [string]$check.Name; Changed = $false; Detail = 'runtime A1 device unknown to voicemeeter' }
        }

        Write-SSLog $Ctx 'warn' ('runtime A1 loaded without publishing the profile: A1=' + [string]$check.Name + ' (' + $Driver + ', temporary)')
        return [pscustomobject]@{
            Ok      = $true
            Name    = [string]$check.Name
            Changed = (-not $already)
            Runtime = $runtime
            Detail  = ('A1=' + [string]$check.Name)
        }
    } catch {
        return [pscustomobject]@{ Ok = $false; Name = ''; Changed = $false; Detail = (Format-SSException $_) }
    }
}

<#
.SYNOPSIS
    Loads the patched profile, verifies A1 and only then publishes it.

.DESCRIPTION
    The AppData profile is only written after Command.Save to a temp file
    proves that A1 is a real device. On failure the backup is restored and
    the function throws "A1 device could not be set".
#>
function Set-SSVoiceMeeterProfile {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $DeviceName,
        [Parameter(Position = 2)][string] $ProfilePath,
        [Parameter(Position = 3)][string] $BackupPath,
        [Parameter(Position = 4)][string] $Driver = 'mme'
    )

    $work = $null
    try {
        $work = Get-SSWorkDir $Ctx
        $candidate = Join-Path $work $script:SSVoiceMeeterCandidateFile
        $verify = Join-Path $work $script:SSVoiceMeeterVerifyFile

        $content = New-SSVoiceMeeterProfileContent $Ctx $DeviceName $Driver
        [System.IO.File]::WriteAllText($candidate, $content, (New-Object System.Text.UTF8Encoding($false)))

        $load = Invoke-SSVoiceMeeterRemote $Ctx 'Command.Load' $candidate 20
        if (-not $load.Ok) { throw ('Command.Load failed: ' + $load.Detail) }
        Start-Sleep -Seconds 2

        $check = Get-SSVoiceMeeterSavedA1 $Ctx $verify
        if (-not $check.Ok) {
            Write-SSLog $Ctx 'error' ('A1 verification failed: ' + $check.Detail)
            Restore-SSVoiceMeeterProfileFile $Ctx $BackupPath $ProfilePath | Out-Null
            throw 'A1 device could not be set'
        }
        # The saved name must also be a device Voicemeeter actually lists;
        # a literal unknown name would leave the user without sound.
        if (-not (Test-SSVoiceMeeterSavedA1Accepted $Ctx $check.Name)) {
            Write-SSLog $Ctx 'error' ('A1 device unknown to voicemeeter: ' + [string]$check.Name)
            Restore-SSVoiceMeeterProfileFile $Ctx $BackupPath $ProfilePath | Out-Null
            throw 'A1 device could not be set'
        }

        # Verified: publish the saved (real) state as the AppData profile.
        Copy-Item -LiteralPath $verify -Destination $ProfilePath -Force -ErrorAction Stop
        $publish = Invoke-SSVoiceMeeterRemote $Ctx 'Command.Save' $ProfilePath 20
        if (-not $publish.Ok) {
            Restore-SSVoiceMeeterProfileFile $Ctx $BackupPath $ProfilePath | Out-Null
            throw ('Command.Save failed: ' + $publish.Detail)
        }

        $finalName = Read-SSVoiceMeeterProfileA1 $ProfilePath
        if (-not (Test-SSVoiceMeeterA1Name $finalName)) {
            Restore-SSVoiceMeeterProfileFile $Ctx $BackupPath $ProfilePath | Out-Null
            throw 'A1 device could not be set'
        }
        if (-not (Test-SSVoiceMeeterSavedA1Accepted $Ctx $finalName)) {
            Restore-SSVoiceMeeterProfileFile $Ctx $BackupPath $ProfilePath | Out-Null
            throw 'A1 device could not be set'
        }

        Write-SSLog $Ctx 'info' ('voicemeeter profile verified: A1=' + $finalName)
        return [pscustomobject]@{ Name = $finalName; Candidate = $candidate; Verified = $verify }
    } catch {
        try { Restore-SSVoiceMeeterProfileFile $Ctx $BackupPath $ProfilePath | Out-Null } catch { }
        throw (Format-SSException $_)
    }
}

# ---------------------------------------------------------------------------
# Audible A1 test (3 s 440 Hz tone + IAudioMeterInformation on the endpoint)
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Creates a 3 s 440 Hz 16 bit/44.1 kHz mono WAV in $Ctx.WorkDir.
#>
function New-SSAudioTestTone {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][int] $Seconds = 3,
        [Parameter(Position = 2)][int] $Frequency = 440,
        [Parameter(Position = 3)][int] $SampleRate = 44100
    )

    try {
        $work = Get-SSWorkDir $Ctx
        $path = Join-Path $work $script:SSTestToneFile

        $samples = $Seconds * $SampleRate
        $dataSize = $samples * 2
        $buffer = New-Object byte[] (44 + $dataSize)
        $ascii = [System.Text.Encoding]::ASCII

        $ascii.GetBytes('RIFF').CopyTo($buffer, 0)
        [System.BitConverter]::GetBytes([int](36 + $dataSize)).CopyTo($buffer, 4)
        $ascii.GetBytes('WAVE').CopyTo($buffer, 8)
        $ascii.GetBytes('fmt ').CopyTo($buffer, 12)
        [System.BitConverter]::GetBytes([int]16).CopyTo($buffer, 16)
        [System.BitConverter]::GetBytes([int16]1).CopyTo($buffer, 20)
        [System.BitConverter]::GetBytes([int16]1).CopyTo($buffer, 22)
        [System.BitConverter]::GetBytes([int]$SampleRate).CopyTo($buffer, 24)
        [System.BitConverter]::GetBytes([int]($SampleRate * 2)).CopyTo($buffer, 28)
        [System.BitConverter]::GetBytes([int16]2).CopyTo($buffer, 32)
        [System.BitConverter]::GetBytes([int16]16).CopyTo($buffer, 34)
        $ascii.GetBytes('data').CopyTo($buffer, 36)
        [System.BitConverter]::GetBytes([int]$dataSize).CopyTo($buffer, 40)

        $amplitude = 12000
        $step = 2.0 * [math]::PI * $Frequency / $SampleRate
        for ($index = 0; $index -lt $samples; $index++) {
            $value = [int]([math]::Sin($step * $index) * $amplitude)
            $unsigned = $value -band 0xFFFF
            $offset = 44 + ($index * 2)
            $buffer[$offset] = [byte]($unsigned -band 0xFF)
            $buffer[$offset + 1] = [byte](($unsigned -shr 8) -band 0xFF)
        }

        [System.IO.File]::WriteAllBytes($path, $buffer)
        return $path
    } catch {
        throw ('cannot create test tone: ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    Plays the test tone and measures the peak of the physical endpoint.

.DESCRIPTION
    Returns @{ Ok; Peak; Measured; Detail }. Peak is -1 when the meter is
    unavailable (Measured = $false).
#>
function Measure-SSAudioTestTone {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $DeviceId,
        [Parameter(Position = 2)][int] $Seconds = 3
    )

    $player = $null
    try {
        if ([string]::IsNullOrWhiteSpace($DeviceId)) {
            return @{ Ok = $false; Peak = -1; Measured = $false; Detail = 'endpoint id missing' }
        }

        $wav = New-SSAudioTestTone $Ctx $Seconds
        if (-not (Test-Path -LiteralPath $wav)) {
            return @{ Ok = $false; Peak = -1; Measured = $false; Detail = 'test tone missing' }
        }

        $player = New-Object System.Media.SoundPlayer($wav)
        $player.Load()

        $peak = 0.0
        $readings = 0
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $player.Play()

        try {
            while ($watch.Elapsed.TotalSeconds -lt $Seconds) {
                $value = Get-SSAudioEndpointPeak $DeviceId
                if ($value -ge 0) {
                    $readings++
                    if ($value -gt $peak) { $peak = [double]$value }
                }
                Start-Sleep -Milliseconds 100
            }
        } finally {
            $watch.Stop()
            try { $player.Stop() } catch { }
        }

        if ($readings -eq 0) {
            return @{ Ok = $false; Peak = -1; Measured = $false; Detail = 'peak meter unavailable' }
        }

        $ok = ($peak -gt $script:SSAudioPeakThreshold)
        return @{
            Ok       = $ok
            Peak     = $peak
            Measured = $true
            Detail   = ('peak=' + [string][math]::Round($peak, 4))
        }
    } catch {
        return @{ Ok = $false; Peak = -1; Measured = $false; Detail = (Format-SSException $_) }
    } finally {
        if ($player) {
            try { $player.Dispose() } catch { }
        }
    }
}

# ---------------------------------------------------------------------------
# Logon layout (stable ProgramData path, independent of the tool folder)
# ---------------------------------------------------------------------------

$script:SSApplyLayoutTemplate = @'
# Generated by Sunshine Setup. Checks and repairs the Voicemeeter A1 layout
# and the Windows default playback roles (console/multimedia/communications).
$ErrorActionPreference = 'SilentlyContinue'
$Directory = 'C:\ProgramData\VoiceMeeter'
$LogPath = Join-Path $Directory 'apply-layout.log'
$ProfilePath = Join-Path $Directory 'sunshine.xml'
$CheckPath = Join-Path $Directory 'apply-check.xml'
$AppDataProfile = Join-Path $env:APPDATA 'VoiceMeeterBananaDefault.xml'
$ExePath = 'C:\Program Files (x86)\VB\Voicemeeter\voicemeeterpro_x64.exe'
$DefaultDeviceName = 'Voicemeeter Input'
$RoleLabels = @('console', 'multimedia', 'communications')
$ExcludeDevices = 'VB-Audio|Voicemeeter|Steam Streaming|CABLE'

function Write-LayoutLog {
    param([string]$Message)
    try {
        $line = '[' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '] ' + $Message
        [System.IO.File]::AppendAllText($LogPath, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Test-VoicemeeterRunning {
    foreach ($name in @('voicemeeterpro_x64', 'voicemeeterpro', 'voicemeeter_x64', 'voicemeeter')) {
        if (Get-Process -Name $name -ErrorAction SilentlyContinue) { return $true }
    }
    return $false
}

function Get-A1Info {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { $text = [System.IO.File]::ReadAllText($Path) } catch { return $null }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }

    $match = [regex]::Match($text, '<OutputDev\s+index=(?:''1''|"1")(?<attributes>[^>]*)>')
    if (-not $match.Success) { return $null }
    $attributes = $match.Groups['attributes'].Value

    $name = ''
    $nameMatch = [regex]::Match($attributes, '\bname="([^"]*)"')
    if ($nameMatch.Success) { $name = $nameMatch.Groups[1].Value.Trim() }

    $type = ''
    $typeMatch = [regex]::Match($attributes, '\btype=(?:''([^'']*)''|"([^"]*)")')
    if ($typeMatch.Success) {
        if ($typeMatch.Groups[1].Success) { $type = $typeMatch.Groups[1].Value.Trim() }
        else { $type = $typeMatch.Groups[2].Value.Trim() }
    }

    return [pscustomobject]@{ Name = $name; Type = $type; Line = $match.Value.Trim() }
}

function Save-LiveProfile {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue }
    $result = -1
    try { $result = [SunshineLayout.Remote]::VBVMR_SetParameterStringA('Command.Save', $Path) } catch { return $null }
    if ($result -ne 0) { return $null }

    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $Path) { break }
        Start-Sleep -Milliseconds 250
    }
    if (-not (Test-Path -LiteralPath $Path)) { return $null }

    # Command.Save writes asynchronously: wait until the size is stable.
    $lastSize = -1
    $stable = 0
    $sizeDeadline = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $sizeDeadline) {
        $size = 0
        try { $size = [long](Get-Item -LiteralPath $Path).Length } catch { $size = 0 }
        if ($size -gt 0 -and $size -eq $lastSize) {
            $stable++
            if ($stable -ge 2) { break }
        } else {
            $stable = 0
        }
        $lastSize = $size
        Start-Sleep -Milliseconds 250
    }

    return (Get-A1Info $Path)
}

$code = 'using System; using System.Runtime.InteropServices; namespace SunshineLayout { public static class Remote { [DllImport(@"C:\Program Files (x86)\VB\Voicemeeter\VoicemeeterRemote64.dll", CallingConvention = CallingConvention.StdCall)] public static extern int VBVMR_Login(); [DllImport(@"C:\Program Files (x86)\VB\Voicemeeter\VoicemeeterRemote64.dll", CallingConvention = CallingConvention.StdCall)] public static extern int VBVMR_Logout(); [DllImport(@"C:\Program Files (x86)\VB\Voicemeeter\VoicemeeterRemote64.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Ansi)] public static extern int VBVMR_SetParameterStringA(string paramName, string paramValue); } }'

# Default playback roles without any third party tool: IMMDeviceEnumerator
# reports the current endpoint, IPolicyConfig sets it, and the internal
# IAudioPolicyConfigFactory is tried when IPolicyConfig is unavailable.
$roleCode = 'using System; using System.Runtime.InteropServices; namespace SunshineLayout { [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] internal class MMDeviceEnumeratorComObject { } [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] internal interface IMMDeviceEnumerator { int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices); int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device); int GetDevice(string id, out IMMDevice device); int RegisterEndpointNotificationCallback(IntPtr client); int UnregisterEndpointNotificationCallback(IntPtr client); } [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] internal interface IMMDevice { int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, out IntPtr ppInterface); int OpenPropertyStore(int stgmAccess, out IntPtr ppProperties); int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId); int GetState(out int pdwState); } [Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] internal interface IPolicyConfig { int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string id, out IntPtr f); int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, int bDefault, out IntPtr f); int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id); int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr a, IntPtr b); int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, int bDefault, out long a, out long b); int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, ref long p); int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, out IntPtr m); int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr m); int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr k, out IntPtr v); int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr k, IntPtr v); [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role); int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string id, int visible); } [ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")] internal class CPolicyConfigClient { } public static class Roles { [DllImport("combase.dll", ExactSpelling = true)] private static extern int RoGetActivationFactory(IntPtr activatableClassId, ref Guid iid, out IntPtr factory); [DllImport("combase.dll", ExactSpelling = true)] private static extern int WindowsCreateString([MarshalAs(UnmanagedType.LPWStr)] string sourceString, int length, out IntPtr hstring); [DllImport("combase.dll", ExactSpelling = true)] private static extern int WindowsDeleteString(IntPtr hstring); [DllImport("combase.dll", ExactSpelling = true)] private static extern int RoInitialize(int initType); [DllImport("combase.dll", ExactSpelling = true)] private static extern void RoUninitialize(); [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int SetPersistedDefaultAudioEndpointDelegate(IntPtr self, uint processId, int flow, int role, IntPtr deviceId); private static readonly string[] FactoryIids = new string[] { "ab3d4648-e242-459f-b02f-541c70306324", "2a59116d-6c4f-45e0-a74f-707e3fef9258", "32aa8e18-6496-4e24-9f94-b800e7eccc45" }; private static bool Enter() { try { return RoInitialize(0) == 0; } catch { return false; } } private static void Leave(bool owner) { if (owner) { try { RoUninitialize(); } catch { } } } public static string GetDefault(int role) { bool owner = Enter(); try { IMMDeviceEnumerator e = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject()); IMMDevice d = null; int hr = e.GetDefaultAudioEndpoint(0, role, out d); if (hr != 0 || d == null) { return ""; } string id; hr = d.GetId(out id); return hr == 0 ? id : ""; } catch { return ""; } finally { Leave(owner); } } public static int SetDefault(string deviceId, int role) { int hr = SetLegacy(deviceId, role); if (hr == 0) { return 0; } return SetFactory(deviceId, role); } public static int SetLegacy(string deviceId, int role) { bool owner = Enter(); object client = null; try { client = new CPolicyConfigClient(); IPolicyConfig policy = (IPolicyConfig)client; return policy.SetDefaultEndpoint(deviceId, role); } catch (Exception ex) { return ex.HResult; } finally { if (client != null) { try { Marshal.FinalReleaseComObject(client); } catch { } } Leave(owner); } } public static int SetFactory(string deviceId, int role) { bool owner = Enter(); IntPtr classH = IntPtr.Zero; try { string cn = "Windows.Media.Internal.AudioPolicyConfig"; int hr = WindowsCreateString(cn, cn.Length, out classH); if (hr != 0) { return hr; } int last = unchecked((int)0x80004005); for (int index = 0; index < FactoryIids.Length; index++) { IntPtr factoryPtr = IntPtr.Zero; IntPtr deviceH = IntPtr.Zero; try { Guid iid = new Guid(FactoryIids[index]); hr = RoGetActivationFactory(classH, ref iid, out factoryPtr); if (hr != 0 || factoryPtr == IntPtr.Zero) { last = hr; continue; } hr = WindowsCreateString(deviceId, deviceId.Length, out deviceH); if (hr != 0) { last = hr; continue; } IntPtr vtable = Marshal.ReadIntPtr(factoryPtr); IntPtr fn = Marshal.ReadIntPtr(vtable, 25 * IntPtr.Size); if (fn == IntPtr.Zero) { last = unchecked((int)0x80004003); continue; } SetPersistedDefaultAudioEndpointDelegate call = (SetPersistedDefaultAudioEndpointDelegate)Marshal.GetDelegateForFunctionPointer(fn, typeof(SetPersistedDefaultAudioEndpointDelegate)); hr = call(factoryPtr, 0u, 0, role, deviceH); if (hr == 0) { return 0; } last = hr; } catch (Exception ex) { last = ex.HResult; } finally { if (deviceH != IntPtr.Zero) { WindowsDeleteString(deviceH); } if (factoryPtr != IntPtr.Zero) { Marshal.Release(factoryPtr); } } } return last; } finally { if (classH != IntPtr.Zero) { WindowsDeleteString(classH); } Leave(owner); } } } }'

function Format-RoleName {
    param([string]$Id, $Names)
    if ([string]::IsNullOrWhiteSpace($Id)) { return 'none' }
    if ($Names -and $Names.ContainsKey($Id)) { return [string]$Names[$Id] }
    return $Id
}

# Active render endpoints: endpoint id -> friendly name (from MMDevices).
function Get-RenderEndpointMap {
    $map = @{}
    $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
    foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
        $state = 0
        try { $state = [int](Get-ItemProperty -LiteralPath $key.PSPath -Name 'DeviceState' -ErrorAction Stop).DeviceState } catch { $state = 0 }
        if (($state -band 1) -ne 1) { continue }

        $name = ''
        try {
            $properties = Join-Path $key.PSPath 'Properties'
            $name = [string](Get-ItemProperty -LiteralPath $properties -ErrorAction Stop).'{a45c254e-df1c-4efd-8020-67d146a850e0},2'
        } catch { $name = '' }
        if ([string]::IsNullOrWhiteSpace($name)) { continue }

        $map[('{0.0.0.00000000}.' + $key.PSChildName)] = $name.Trim()
    }
    return $map
}

# True when a profile A1 name maps to an active render endpoint. Voicemeeter
# MME truncates names to 31 characters, so a prefix match is accepted as well.
function Get-ActiveRenderEndpoints {
    $list = @()
    $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
    foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
        $state = 0
        try { $state = [int](Get-ItemProperty -LiteralPath $key.PSPath -Name 'DeviceState' -ErrorAction Stop).DeviceState } catch { $state = 0 }
        if (($state -band 1) -ne 1) { continue }

        $name = ''
        $description = ''
        try {
            $properties = Join-Path $key.PSPath 'Properties'
            $props = Get-ItemProperty -LiteralPath $properties -ErrorAction Stop
            $name = ([string]$props.'{a45c254e-df1c-4efd-8020-67d146a850e0},2').Trim()
            $description = ([string]$props.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6').Trim()
        } catch { $name = '' }
        if ([string]::IsNullOrWhiteSpace($name)) { continue }

        $display = $name
        if ((-not [string]::IsNullOrWhiteSpace($description)) -and ($description -ine $name)) {
            $display = $name + ' (' + $description + ')'
        }
        $list += [pscustomobject]@{
            Id      = '{0.0.0.00000000}.' + $key.PSChildName
            Name    = $name
            Display = $display
        }
    }
    return @($list)
}

function Test-ActiveRenderName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    $wanted = $Name.Trim()
    if ($wanted -eq '-') { return $false }

    foreach ($endpoint in @(Get-ActiveRenderEndpoints)) {
        $display = [string]$endpoint.Display
        $friendly = [string]$endpoint.Name
        if (($display -ieq $wanted) -or ($friendly -ieq $wanted)) { return $true }
        if ($wanted.Length -ge 8) {
            if ($display.StartsWith($wanted, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
    }
    return $false
}

function Test-A1Name {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    return (($Name.Trim()) -ne '-')
}

# True when a profile A1 name maps to an active render endpoint that is not a
# virtual cable: only such a device may be adopted from the live state.
function Test-AdoptableRenderName {
    param([string]$Name)
    if (-not (Test-ActiveRenderName $Name)) { return $false }
    $wanted = $Name.Trim()

    foreach ($endpoint in @(Get-ActiveRenderEndpoints)) {
        $display = [string]$endpoint.Display
        $friendly = [string]$endpoint.Name
        $hit = ($display -ieq $wanted) -or ($friendly -ieq $wanted)
        if ((-not $hit) -and ($wanted.Length -ge 8) -and $display.StartsWith($wanted, [System.StringComparison]::OrdinalIgnoreCase)) {
            $hit = $true
        }
        if (-not $hit) { continue }
        if (($friendly -match $ExcludeDevices) -or ($display -match $ExcludeDevices)) { return $false }
        return $true
    }
    return $false
}

# MME names are limited to 31 characters by Voicemeeter.
function Get-MMEName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    $value = $Name.Trim()
    if ($value.Length -gt 31) { $value = $value.Substring(0, 31) }
    return $value
}

function ConvertTo-XmlAttributeText {
    param([string]$Text)
    $value = [string]$Text
    $value = $value.Replace('&', '&amp;')
    $value = $value.Replace('"', '&quot;')
    $value = $value.Replace('<', '&lt;')
    $value = $value.Replace('>', '&gt;')
    return $value
}

# Writes an adopted MME A1 into the stored layout profile. Only the A1 line is
# replaced, so every other Voicemeeter setting stays untouched. The live name is
# written verbatim: Voicemeeter keeps the MME string it reports on Save.
function Update-LayoutProfileA1 {
    param([string]$Path, [string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    $mme = $Name.Trim()
    if ($mme -eq '-') { return $false }

    $text = ''
    try { $text = [System.IO.File]::ReadAllText($Path) } catch { return $false }
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }

    $replacement = '<OutputDev index=''1'' type=''1'' name="' + (ConvertTo-XmlAttributeText $mme) + '" />'
    $match = [regex]::Match($text, '<OutputDev\s+index=(?:''1''|"1")[^>]*?/>')
    if (-not $match.Success) { return $false }

    $patched = $text.Substring(0, $match.Index) + $replacement + $text.Substring($match.Index + $match.Length)
    $temp = $Path + '.adopt.tmp'
    try {
        [System.IO.File]::WriteAllText($temp, $patched, (New-Object System.Text.UTF8Encoding($false)))
        Copy-Item -LiteralPath $temp -Destination $Path -Force -ErrorAction Stop
    } catch {
        try { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue } catch { }
        return $false
    }
    try { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue } catch { }
    return $true
}

# Current physical default render device, virtual cables excluded. Same
# selection as the setup step: the default endpoint when it is physical,
# otherwise the first physical endpoint by name.
function Get-PhysicalDefaultRenderName {
    $Exclude = $ExcludeDevices
    $endpoints = @(Get-ActiveRenderEndpoints)

    $defaultId = ''
    try { $defaultId = [string][SunshineLayout.Roles]::GetDefault(0) } catch { $defaultId = '' }
    if (-not [string]::IsNullOrWhiteSpace($defaultId)) {
        foreach ($endpoint in $endpoints) {
            if (([string]$endpoint.Id -ieq $defaultId) -and ([string]$endpoint.Name -notmatch $Exclude)) {
                return [string]$endpoint.Display
            }
        }
    }

    $physical = @($endpoints | Where-Object {
        ([string]$_.Name -notmatch $Exclude) -and (-not [string]::IsNullOrWhiteSpace([string]$_.Name))
    } | Sort-Object -Property Name)
    if ($physical.Count -eq 0) { return '' }
    return [string]$physical[0].Display
}

# Copies the desired profile to a runtime file and replaces only the A1 line.
# The stored profiles stay untouched so a returning device is used again.
function New-RuntimeLayoutProfile {
    param([string]$SourcePath, [string]$DeviceName, [string]$TargetPath)
    $text = ''
    try { $text = [System.IO.File]::ReadAllText($SourcePath) } catch { return $false }
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }

    $profileName = $DeviceName.Trim()
    if ($profileName.Length -gt 31) { $profileName = $profileName.Substring(0, 31) }
    $escaped = $profileName
    $escaped = $escaped.Replace('&', '&amp;')
    $escaped = $escaped.Replace('"', '&quot;')
    $escaped = $escaped.Replace('<', '&lt;')
    $escaped = $escaped.Replace('>', '&gt;')

    $replacement = '<OutputDev index=''1'' type=''1'' name="' + $escaped + '" />'
    $match = [regex]::Match($text, '<OutputDev\s+index=(?:''1''|"1")[^>]*?/>')
    if (-not $match.Success) { return $false }

    $patched = $text.Substring(0, $match.Index) + $replacement + $text.Substring($match.Index + $match.Length)
    try {
        [System.IO.File]::WriteAllText($TargetPath, $patched, (New-Object System.Text.UTF8Encoding($false)))
    } catch { return $false }
    return $true
}

function Get-RoleState {
    param($Names)
    $ids = @()
    $parts = @()
    for ($role = 0; $role -lt 3; $role++) {
        $id = ''
        try { $id = [string][SunshineLayout.Roles]::GetDefault($role) } catch { $id = '' }
        $ids += $id
        $label = 'role'
        if ($role -lt $RoleLabels.Count) { $label = [string]$RoleLabels[$role] }
        $parts += ($label + '=' + (Format-RoleName $id $Names))
    }
    return [pscustomobject]@{ Ids = $ids; Text = ($parts -join ' | ') }
}

# Repairs the three Windows default roles only when they deviate.
function Update-DefaultRoles {
    param($ExpectedId, $Names)

    $before = Get-RoleState $Names
    $drift = $false
    foreach ($id in @($before.Ids)) {
        if ($id -ine $ExpectedId) { $drift = $true }
    }
    if (-not $drift) { return $true }

    Write-LayoutLog ('roles: drift ' + $before.Text)

    foreach ($role in @(0, 1, 2)) {
        $hr = -1
        try { $hr = [SunshineLayout.Roles]::SetDefault($ExpectedId, $role) } catch { $hr = -1 }
        if ($hr -ne 0) {
            Write-LayoutLog ('roles: set role ' + [string]$role + ' failed (hr=' + [string]$hr + ')')
        }
    }
    Start-Sleep -Seconds 1

    $after = Get-RoleState $Names
    $fixed = $true
    foreach ($id in @($after.Ids)) {
        if ($id -ine $ExpectedId) { $fixed = $false }
    }
    Write-LayoutLog ('roles: now ' + $after.Text)
    return [bool]$fixed
}

try {
    if (-not (Test-Path -LiteralPath $ProfilePath)) {
        Write-LayoutLog 'layout profile missing, nothing to do'
        exit 1
    }

    # Stored wish A1. It may be empty when the user loaded a blank profile;
    # the live state then decides what to restore.
    $storedInfo = Get-A1Info $ProfilePath
    $storedName = ''
    if ($storedInfo -and (Test-A1Name $storedInfo.Name)) { $storedName = [string]$storedInfo.Name }

    $running = $false
    $deadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $deadline) {
        if (Test-VoicemeeterRunning) { $running = $true; break }
        Start-Sleep -Seconds 2
    }

    if (-not $running) {
        Write-LayoutLog 'voicemeeter not running, starting it'
        try { Start-Process -FilePath $ExePath | Out-Null } catch { Write-LayoutLog ('start failed: ' + $_.Exception.Message) }
        $startDeadline = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $startDeadline) {
            if (Test-VoicemeeterRunning) { $running = $true; break }
            Start-Sleep -Seconds 2
        }
    }

    if (-not $running) {
        Write-LayoutLog 'voicemeeter did not start'
        exit 1
    }

    try { [void][SunshineLayout.Remote] } catch { Add-Type -TypeDefinition $code -ErrorAction SilentlyContinue }
    try { [void][SunshineLayout.Roles] } catch { Add-Type -TypeDefinition $roleCode -ErrorAction SilentlyContinue }

    $login = -1
    $loginDeadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $loginDeadline) {
        try {
            $login = [SunshineLayout.Remote]::VBVMR_Login()
            if ($login -ge 0) { break }
        } catch { $login = -1 }
        Start-Sleep -Seconds 1
    }
    if ($login -lt 0) {
        Write-LayoutLog 'remote login failed'
        exit 1
    }

    $live = Save-LiveProfile $CheckPath
    $liveName = ''
    $liveType = ''
    if ($live) {
        if (-not [string]::IsNullOrWhiteSpace($live.Name)) { $liveName = $live.Name.Trim() }
        $liveType = [string]$live.Type
    }

    $fallbackUsed = $false

    # 1) Adopt a live A1 the user picked in the Voicemeeter window. Only a
    #    working MME device on a real (non virtual) render endpoint counts;
    #    anything else is a fault to repair. Voicemeeter's MME entries are
    #    limited to 31 characters, so a longer name is a dead entry.
    if ($live -and ($liveType -eq '1') -and ($liveName.Length -le 31) -and (Test-AdoptableRenderName $liveName)) {
        $storedNeedsUpdate = ($storedName -ine $liveName) -or (-not $storedInfo) -or ([string]$storedInfo.Type -ne '1')
        if ($storedNeedsUpdate) {
            if (-not (Update-LayoutProfileA1 $ProfilePath $liveName)) {
                Write-LayoutLog ('adopt failed: cannot update layout profile (' + $liveName + ')')
                exit 1
            }
            Write-LayoutLog ('adopted live A1: ' + $liveName)
            $storedName = $liveName
        }

        # Keep the AppData profile (read by Voicemeeter at startup) in sync so
        # the adopted device survives a restart.
        $appInfo = Get-A1Info $AppDataProfile
        $appOk = ($appInfo -and ([string]$appInfo.Type -eq '1') -and ($appInfo.Name -ieq $liveName))
        if (-not $appOk) {
            $save = -1
            try { $save = [SunshineLayout.Remote]::VBVMR_SetParameterStringA('Command.Save', $AppDataProfile) } catch { $save = -1 }
            if ($save -ne 0) {
                Write-LayoutLog ('appdata update failed (result=' + [string]$save + ')')
                exit 1
            }
            Write-LayoutLog ('appdata updated: ' + $AppDataProfile)
        }
    } else {
        # 2) Repair only a real fault; a valid live state was adopted above.
        $runtimePath = Join-Path $Directory 'apply-runtime.xml'
        $loadPath = $ProfilePath
        $targetName = ''
        $reason = ''

        if (-not $live) {
            $reason = 'live state unavailable'
        } elseif (-not (Test-A1Name $liveName)) {
            $reason = 'live A1 unset'
        } elseif ($liveType -ne '1') {
            $reason = 'live driver type=' + $liveType
        } elseif ($liveName.Length -gt 31) {
            $reason = 'live A1 is not an MME device entry: ' + $liveName
        } elseif (Test-ActiveRenderName $liveName) {
            $reason = 'live A1 device is virtual: ' + $liveName
        } else {
            $reason = 'live A1 device missing: ' + $liveName
        }

        # WDM/KS stays silent on some PCs and a name longer than the MME
        # limit never binds: same device, a real MME entry.
        $switchToMme = (Test-A1Name $liveName) -and (Test-ActiveRenderName $liveName) -and
            (($liveType -ne '1') -or ($liveName.Length -gt 31))
        if ($switchToMme) {
            if (-not (New-RuntimeLayoutProfile $ProfilePath $liveName $runtimePath)) {
                Write-LayoutLog ($reason + '; cannot build MME runtime profile for ' + $liveName)
                if (Test-Path -LiteralPath $CheckPath) { Remove-Item -LiteralPath $CheckPath -Force -ErrorAction SilentlyContinue }
                exit 1
            }
            $loadPath = $runtimePath
            $targetName = Get-MMEName $liveName
        } elseif (-not [string]::IsNullOrWhiteSpace($storedName) -and (Test-ActiveRenderName $storedName)) {
            # Restore the stored wish device (A1 unset, or the live device is
            # gone). The stored profiles keep the wish configuration. A stored
            # MME line is loaded verbatim; a stored WDM line is re-loaded as an
            # MME runtime copy so a silent driver cannot come back.
            $storedIsMme = ($storedInfo -and ([string]$storedInfo.Type -eq '1') -and
                ([string]$storedInfo.Name -ieq $storedName) -and ($storedName.Length -le 31))
            if ($storedIsMme) {
                $loadPath = $ProfilePath
                $targetName = $storedName
            } elseif (New-RuntimeLayoutProfile $ProfilePath $storedName $runtimePath) {
                $loadPath = $runtimePath
                $targetName = Get-MMEName $storedName
            } else {
                $loadPath = $ProfilePath
                $targetName = $storedName
            }
        } else {
            # No usable stored device either: fall back to the physical
            # default in the live state only; the wish profile is untouched.
            $fallbackName = Get-PhysicalDefaultRenderName
            if ([string]::IsNullOrWhiteSpace($fallbackName)) {
                Write-LayoutLog ($reason + '; no physical fallback available')
                if (Test-Path -LiteralPath $CheckPath) { Remove-Item -LiteralPath $CheckPath -Force -ErrorAction SilentlyContinue }
                exit 1
            }
            if (-not (New-RuntimeLayoutProfile $ProfilePath $fallbackName $runtimePath)) {
                Write-LayoutLog ($reason + '; cannot build runtime profile for ' + $fallbackName)
                if (Test-Path -LiteralPath $CheckPath) { Remove-Item -LiteralPath $CheckPath -Force -ErrorAction SilentlyContinue }
                exit 1
            }
            $loadPath = $runtimePath
            $targetName = Get-MMEName $fallbackName
            $fallbackUsed = $true
        }

        $liveText = 'none'
        if ($live) { $liveText = 'type=' + $liveType + ' name=' + $liveName }
        $targetText = $targetName
        if ($fallbackUsed) { $targetText = $targetName + ' (fallback)' }
        Write-LayoutLog ('drift detected: live ' + $liveText + '; expected type=1 name=' + $targetText)

        $load = [SunshineLayout.Remote]::VBVMR_SetParameterStringA('Command.Load', $loadPath)
        Write-LayoutLog ('Command.Load result=' + $load)
        Start-Sleep -Seconds 2

        # Verify the repair through Command.Save: A1 must be a real MME device.
        $after = Save-LiveProfile $CheckPath
        $corrected = ($after -and ($after.Type -eq '1') -and (Test-A1Name $after.Name) -and ($after.Name -ieq $targetName))
        if (-not $corrected) {
            $afterText = 'none'
            if ($after) { $afterText = 'type=' + $after.Type + ' name=' + $after.Name }
            Write-LayoutLog ('correction failed: live ' + $afterText)
            if (Test-Path -LiteralPath $CheckPath) { Remove-Item -LiteralPath $CheckPath -Force -ErrorAction SilentlyContinue }
            exit 1
        }

        Write-LayoutLog ('corrected: ' + $after.Line)
        if ($fallbackUsed) {
            Write-LayoutLog ('appdata kept: desired A1 preserved (' + $storedName + ')')
        } else {
            if (($targetName -ine $storedName) -and (Update-LayoutProfileA1 $ProfilePath $targetName)) {
                Write-LayoutLog ('layout profile updated: A1=' + $targetName)
                $storedName = $targetName
            }
            try {
                Copy-Item -LiteralPath $ProfilePath -Destination $AppDataProfile -Force -ErrorAction Stop
                $null = [SunshineLayout.Remote]::VBVMR_SetParameterStringA('Command.Save', $AppDataProfile)
                Write-LayoutLog ('appdata updated: ' + $AppDataProfile)
            } catch {
                Write-LayoutLog ('appdata update failed: ' + $_.Exception.Message)
            }
        }
    }

    # The three Windows default roles must point at Voicemeeter Input as well;
    # Voicemeeter restarts and profile loads can move them to VAIO3/AUX.
    # Runs after the A1 repair because that load can bounce the roles again.
    $roleOk = $true
    $names = Get-RenderEndpointMap
    $expectedRoleId = $null
    foreach ($id in @($names.Keys)) {
        if ([string]$names[$id] -ieq $DefaultDeviceName) { $expectedRoleId = [string]$id; break }
    }

    if ([string]::IsNullOrWhiteSpace($expectedRoleId)) {
        Write-LayoutLog ('roles: drift expected endpoint missing (' + $DefaultDeviceName + ')')
        $roleOk = $false
    } else {
        $roleOk = Update-DefaultRoles $expectedRoleId $names
    }

    if (Test-Path -LiteralPath $CheckPath) { Remove-Item -LiteralPath $CheckPath -Force -ErrorAction SilentlyContinue }
    if (-not $roleOk) { exit 1 }
    exit 0
} catch {
    Write-LayoutLog ('failed: ' + $_.Exception.Message)
    if (Test-Path -LiteralPath $CheckPath) { Remove-Item -LiteralPath $CheckPath -Force -ErrorAction SilentlyContinue }
    exit 1
}
'@

$script:SSApplyLayoutVbsTemplate = @'
Dim sh, cmd
Set sh = CreateObject("WScript.Shell")
cmd = "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ""__SCRIPT__"""
sh.Run cmd, 0, False
'@

<#
.SYNOPSIS
    Copies the verified profile to the layout path, forcing A1 to MME.

.DESCRIPTION
    The watchdog enforces MME (type 1). Keeping the full profile content
    preserves every other Voicemeeter setting; only the A1 line is rewritten.
#>
function Write-SSVoiceMeeterLayoutProfile {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $SourcePath,
        [Parameter(Position = 2)][string] $TargetPath
    )

    try {
        if (-not (Test-Path -LiteralPath $SourcePath)) { throw ('profile missing: ' + $SourcePath) }
        $text = [System.IO.File]::ReadAllText($SourcePath)
        if ([string]::IsNullOrWhiteSpace($text)) { throw 'profile empty' }

        $info = Get-SSVoiceMeeterA1Info $SourcePath
        if (-not (Test-SSVoiceMeeterA1Name $info.Name)) {
            Copy-Item -LiteralPath $SourcePath -Destination $TargetPath -Force -ErrorAction Stop
            return $false
        }

        $profileName = Get-SSVoiceMeeterProfileDeviceName $info.Name 'mme'
        if (-not (Test-SSVoiceMeeterA1Name $profileName)) {
            Copy-Item -LiteralPath $SourcePath -Destination $TargetPath -Force -ErrorAction Stop
            return $false
        }

        $escapedName = $profileName
        $escapedName = $escapedName.Replace('&', '&amp;')
        $escapedName = $escapedName.Replace('"', '&quot;')
        $escapedName = $escapedName.Replace('<', '&lt;')
        $escapedName = $escapedName.Replace('>', '&gt;')

        $replacement = '<OutputDev index=''1'' type=''1'' name="' + $escapedName + '" />'
        $regex = New-Object System.Text.RegularExpressions.Regex('<OutputDev\s+index=''1''[^>]*?/>')
        $match = $regex.Match($text)
        if (-not $match.Success) { throw 'OutputDev index 1 not found in profile' }

        $patched = $text.Substring(0, $match.Index) + $replacement + $text.Substring($match.Index + $match.Length)
        [System.IO.File]::WriteAllText($TargetPath, $patched, (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch {
        throw ('cannot write layout profile: ' + (Format-SSException $_))
    }
}

<#
.SYNOPSIS
    True when the scheduled task runs wscript.exe with apply-layout.vbs.
#>
function Test-SSVoiceMeeterLayoutTask {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $arguments = '/Query /TN "' + $script:SSVoiceMeeterLayoutTask + '" /XML'
        $run = Invoke-SSProcess $Ctx 'schtasks.exe' $arguments 60 -Capture -Label 'layout-task-query'
        if ($run.ExitCode -ne 0) { return $false }
        $xmlText = [string]$run.StdOut
        if ([string]::IsNullOrWhiteSpace($xmlText)) { return $false }

        $commandOk = ($xmlText -match '<Command>\s*wscript\.exe\s*</Command>')
        $vbsOk = ($xmlText -match 'apply-layout\.vbs')
        return ($commandOk -and $vbsOk)
    } catch {
        return $false
    }
}

<#
.SYNOPSIS
    Writes apply-layout.ps1 + apply-layout.vbs + sunshine.xml and creates the
    Startup shortcut and the 5 minute scheduled task.

.DESCRIPTION
    -PreserveProfile keeps an existing layout profile untouched. It is used
    when the configured A1 device is missing: the wish configuration must
    survive so the device works again once it is plugged back in. The layout
    profile is still created when it does not exist yet.
#>
function Install-SSVoiceMeeterLayout {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $ProfilePath,
        [switch] $PreserveProfile
    )

    try {
        if (-not (Test-Path -LiteralPath $ProfilePath)) { throw ('profile missing: ' + $ProfilePath) }

        $directory = $script:SSVoiceMeeterLayoutDir
        if (-not (Test-Path -LiteralPath $directory)) {
            New-Item -ItemType Directory -Force -Path $directory -ErrorAction Stop | Out-Null
        }

        $layoutProfile = Join-Path $directory $script:SSVoiceMeeterLayoutProfile
        if ($PreserveProfile -and (Test-Path -LiteralPath $layoutProfile)) {
            Write-SSLog $Ctx 'info' ('layout profile kept (configured A1 device missing): ' + $layoutProfile)
        } else {
            $null = Write-SSVoiceMeeterLayoutProfile $Ctx $ProfilePath $layoutProfile
        }

        $scriptPath = Join-Path $directory $script:SSVoiceMeeterLayoutScript
        [System.IO.File]::WriteAllText($scriptPath, $script:SSApplyLayoutTemplate, (New-Object System.Text.UTF8Encoding($false)))

        # wscript wrapper: no console window flashes every 5 minutes.
        $vbsPath = Join-Path $directory $script:SSVoiceMeeterLayoutVbs
        $vbsContent = $script:SSApplyLayoutVbsTemplate.Replace('__SCRIPT__', $scriptPath)
        [System.IO.File]::WriteAllText($vbsPath, ($vbsContent -replace "`r?`n", "`r`n"), [System.Text.Encoding]::ASCII)

        $startup = [Environment]::GetFolderPath('Startup')
        if ([string]::IsNullOrWhiteSpace($startup)) { throw 'startup folder unavailable' }
        New-Item -ItemType Directory -Force -Path $startup -ErrorAction Stop | Out-Null

        $shortcutPath = Join-Path $startup $script:SSVoiceMeeterLayoutShortcut
        $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
        if (-not (Test-Path -LiteralPath $wscript)) { $wscript = 'wscript.exe' }

        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = $wscript
        $shortcut.Arguments = '"' + $vbsPath + '"'
        $shortcut.WorkingDirectory = $directory
        $shortcut.WindowStyle = 7
        $shortcut.Description = 'Restore Voicemeeter layout at logon'
        $shortcut.Save()

        # A 5 minute scheduled task adopts live A1 changes and keeps the layout
        # from drifting back to a silent driver. It runs via wscript.exe so no
        # console window is shown.
        $taskName = $script:SSVoiceMeeterLayoutTask
        $taskOk = $false
        $taskDetail = ''
        $taskRun = 'wscript.exe "' + $vbsPath + '"'
        $escapedRun = $taskRun.Replace('"', '\"')

        try {
            $taskArguments = '/Create /TN "' + $taskName + '" /TR "' + $escapedRun + '" /SC MINUTE /MO 5 /F'
            $taskRunResult = Invoke-SSProcess $Ctx 'schtasks.exe' $taskArguments 120 -Capture -Label 'layout-task-create'
            $taskDetail = ('create exit ' + [string]$taskRunResult.ExitCode)
            Write-SSLog $Ctx 'debug' ('layout task create: ' + $taskDetail)
        } catch {
            $taskDetail = ('create failed: ' + (Format-SSException $_))
            Write-SSLog $Ctx 'warn' ('layout task via schtasks failed: ' + (Format-SSException $_))
        }

        $taskOk = Test-SSVoiceMeeterLayoutTask $Ctx
        if (-not $taskOk) {
            # schtasks /Change may print a password prompt but still succeeds.
            try {
                $changeArguments = '/Change /TN "' + $taskName + '" /TR "' + $escapedRun + '"'
                $null = Invoke-SSProcess $Ctx 'schtasks.exe' $changeArguments 60 -Capture -Label 'layout-task-change'
            } catch {
                Write-SSLog $Ctx 'debug' ('layout task change: ' + (Format-SSException $_))
            }
            $taskOk = Test-SSVoiceMeeterLayoutTask $Ctx
            if ($taskOk) { $taskDetail = 'schtasks change' }
        }

        if (-not $taskOk) {
            try {
                $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $vbsPath + '"')
                $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
                Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Description 'Restore the Voicemeeter layout every 5 minutes' -Force -ErrorAction Stop | Out-Null
                $taskOk = Test-SSVoiceMeeterLayoutTask $Ctx
                $taskDetail = 'Register-ScheduledTask'
            } catch {
                $taskDetail = ($taskDetail + ' / ' + (Format-SSException $_)).Trim()
                Write-SSLog $Ctx 'warn' ('layout task registration failed: ' + (Format-SSException $_))
            }
        }

        Write-SSLog $Ctx 'info' ('voicemeeter layout autostart: ' + $shortcutPath + '; vbs=' + $vbsPath + '; task=' + $taskName + ' ok=' + [string]$taskOk)
        return [pscustomobject]@{
            Ok       = $true
            Script   = $scriptPath
            Vbs      = $vbsPath
            Profile  = $layoutProfile
            Shortcut = $shortcutPath
            Task     = $taskName
            TaskOk   = $taskOk
            TaskDetail = $taskDetail
        }
    } catch {
        Write-SSLog $Ctx 'warn' ('voicemeeter layout autostart failed: ' + (Format-SSException $_))
        return [pscustomobject]@{ Ok = $false; Detail = (Format-SSException $_) }
    }
}

# ---------------------------------------------------------------------------
# Default playback device roles and auto start
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Formats an HRESULT as an 8 digit hex string ('0x80004002').

.DESCRIPTION
    Negative .NET values are shown in two's complement, so an E_NOINTERFACE
    from COM reads as 0x80004002 and not as 0xFFFFFFFF80004002.
#>
function Format-SSAudioHResult {
    param([Parameter(Position = 0)] $Value)

    try {
        # 0xFFFFFFFFL is an Int64 mask; 0xFFFFFFFF alone is Int32 -1 in PS 5.1.
        $number = ([int64]$Value) -band ([int64]4294967295)
        return ('0x' + $number.ToString('X8'))
    } catch {
        return '0x80004005'
    }
}

<#
.SYNOPSIS
    Sets one Windows default playback role.

.DESCRIPTION
    Order: IPolicyConfig (SetDefaultEndpoint) -> internal
    IAudioPolicyConfigFactory (SetPersistedDefaultAudioEndpoint) -> error object.
    Never throws. Returns @{ Ok; Hr; Mode; Detail }; Mode names the interface
    that answered and Detail carries every HRESULT that was seen.
    The working interface is remembered for the rest of the process.
#>
function Set-SSAudioDefaultRole {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $DeviceId,
        [Parameter(Position = 2)][int] $Role
    )

    $outcome = [pscustomobject]@{ Ok = $false; Hr = -1; Mode = 'none'; Detail = '' }

    try {
        if ([string]::IsNullOrWhiteSpace($DeviceId)) {
            $outcome.Detail = 'device id missing'
            return $outcome
        }
        if (-not (Initialize-SSSoundInterop)) {
            $outcome.Detail = 'audio policy interop unavailable'
            return $outcome
        }

        # 1) IPolicyConfig (Win7 interface, still the default path on 25H2).
        $legacyHr = $null
        if ($script:SSAudioRoleMode -ne 'factory') {
            try {
                $legacyHr = [SunshineSetup.Sound.AudioPolicy]::SetDefaultLegacy($DeviceId, $Role)
            } catch {
                $legacyHr = -1
            }
            if ($legacyHr -eq 0) {
                $script:SSAudioRoleMode = 'legacy'
                $outcome.Ok = $true
                $outcome.Hr = 0
                $outcome.Mode = 'IPolicyConfig'
                $outcome.Detail = 'IPolicyConfig hr=' + (Format-SSAudioHResult 0)
                return $outcome
            }
            Write-SSLog $Ctx 'debug' ('IPolicyConfig role ' + [string]$Role + ' failed: ' + (Format-SSAudioHResult $legacyHr))
        }

        # 2) IAudioPolicyConfigFactory (Win10 1803+, internal WinRT class).
        $variant = 0
        $factoryHr = -1
        try {
            $factoryHr = [SunshineSetup.Sound.AudioPolicy]::SetDefaultFactory($DeviceId, $Role, [ref]$variant)
        } catch {
            $factoryHr = -1
        }
        if ($factoryHr -eq 0) {
            $script:SSAudioRoleMode = 'factory'
            $outcome.Ok = $true
            $outcome.Hr = 0
            $outcome.Mode = 'IAudioPolicyConfigFactory'
            $outcome.Detail = 'IAudioPolicyConfigFactory hr=' + (Format-SSAudioHResult 0) + ' (variant ' + [string]$variant + ')'
            return $outcome
        }

        # 3) Clean failure with every HRESULT that was tried.
        $outcome.Hr = $factoryHr
        $parts = New-Object System.Collections.ArrayList
        if ($null -ne $legacyHr) {
            [void]$parts.Add('IPolicyConfig hr=' + (Format-SSAudioHResult $legacyHr))
        }
        [void]$parts.Add('IAudioPolicyConfigFactory hr=' + (Format-SSAudioHResult $factoryHr))
        $outcome.Detail = 'role ' + [string]$Role + ' not set: ' + ($parts -join '; ')
        Write-SSLog $Ctx 'warn' $outcome.Detail
        return $outcome
    } catch {
        $outcome.Detail = 'role ' + [string]$Role + ' set failed: ' + (Format-SSException $_)
        Write-SSLog $Ctx 'warn' $outcome.Detail
        return $outcome
    }
}

<#
.SYNOPSIS
    Sets the Windows default playback device for all three roles.
#>
function Set-SSAudioDefaultDevice {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $DeviceId
    )

    try {
        if ([string]::IsNullOrWhiteSpace($DeviceId)) {
            return [pscustomobject]@{ Ok = $false; Detail = 'device id missing'; Mode = 'none' }
        }
        if (-not (Initialize-SSSoundInterop)) {
            return [pscustomobject]@{ Ok = $false; Detail = 'policy config interop unavailable'; Mode = 'none' }
        }

        $codes = New-Object System.Collections.ArrayList
        $errors = New-Object System.Collections.ArrayList
        $modes = New-Object System.Collections.ArrayList
        $ok = $true
        foreach ($role in @(0, 1, 2)) {
            $set = Set-SSAudioDefaultRole $Ctx $DeviceId $role
            [void]$codes.Add((Format-SSAudioHResult $set.Hr))
            if ($set.Ok) {
                [void]$modes.Add($set.Mode)
            } else {
                $ok = $false
                [void]$errors.Add($set.Detail)
            }
        }

        $mode = 'none'
        if ($modes.Count -gt 0) { $mode = [string]$modes[0] }

        if ($ok) {
            $detail = 'hr=' + ($codes -join ',') + ' via ' + $mode
            Write-SSLog $Ctx 'info' ('default roles set via ' + $mode + ' (' + $detail + ')')
        } else {
            $detail = ($errors -join '; ')
            Write-SSLog $Ctx 'warn' ('default roles not set: ' + $detail)
        }

        return [pscustomobject]@{ Ok = $ok; Detail = $detail; Mode = $mode }
    } catch {
        return [pscustomobject]@{ Ok = $false; Detail = (Format-SSException $_); Mode = 'none' }
    }
}

<#
.SYNOPSIS
    Reads the current default endpoint id for all three roles.
#>
function Get-SSAudioRoleSnapshot {
    param([Parameter(Position = 0)] $Ctx)

    $snapshot = @{}
    foreach ($role in @(0, 1, 2)) {
        $id = ''
        try { $id = [string](Get-SSAudioDefaultRenderId $role) } catch { $id = '' }
        $snapshot[[string]$role] = $id
    }
    return $snapshot
}

<#
.SYNOPSIS
    Restores the default roles captured in a snapshot (best effort).
#>
function Restore-SSAudioRoleSnapshot {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)] $Snapshot
    )

    try {
        if ($null -eq $Snapshot) { return $false }
        $restored = $true
        foreach ($role in @(0, 1, 2)) {
            $id = [string]$Snapshot[[string]$role]
            if ([string]::IsNullOrWhiteSpace($id)) { continue }
            $set = Set-SSAudioDefaultRole $Ctx $id $role
            if (-not $set.Ok) { $restored = $false }
        }
        Write-SSLog $Ctx 'warn' ('default audio roles restored: ' + [string]$restored)
        return $restored
    } catch {
        Write-SSLog $Ctx 'error' ('default role restore failed: ' + (Format-SSException $_))
        return $false
    }
}

<#
.SYNOPSIS
    Compares the live default roles with an expected endpoint id.
#>
function Test-SSAudioDefaultRoles {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $ExpectedId
    )

    $results = New-Object System.Collections.ArrayList
    try {
        for ($role = 0; $role -lt 3; $role++) {
            $actual = ''
            try { $actual = [string](Get-SSAudioDefaultRenderId $role) } catch { $actual = '' }
            $name = $actual
            try {
                $device = Get-SSAudioDeviceById $actual
                if ($device) { $name = [string]$device.Name }
            } catch { }

            $ok = (-not [string]::IsNullOrWhiteSpace($ExpectedId)) -and ($actual -ieq $ExpectedId)
            $roleName = 'role'
            if ($role -lt $script:SSAudioRoleNames.Count) { $roleName = $script:SSAudioRoleNames[$role] }

            [void]$results.Add([pscustomobject]@{
                Role     = $role
                RoleName = $roleName
                Ok       = $ok
                Actual   = $actual
                Name     = $name
            })
        }
    } catch {
        Write-SSLog $Ctx 'warn' ('default role check failed: ' + (Format-SSException $_))
    }
    return @($results)
}

<#
.SYNOPSIS
    Sets all three default roles and verifies them, retrying once.
#>
function Set-AndVerify-SSAudioRoles {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $DeviceId,
        [Parameter(Position = 2)][int] $Attempts = 3
    )

    try {
        $results = @()
        $policy = $null

        if ([string]::IsNullOrWhiteSpace($DeviceId)) {
            return [pscustomobject]@{ Ok = $false; Results = @(); Policy = $null }
        }

        for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
            $policy = Set-SSAudioDefaultDevice $Ctx $DeviceId
            $null = Wait-SSUntil $Ctx {
                ((Get-SSAudioDefaultRenderId 0) -ieq $DeviceId) -and
                ((Get-SSAudioDefaultRenderId 1) -ieq $DeviceId) -and
                ((Get-SSAudioDefaultRenderId 2) -ieq $DeviceId)
            } 10 500 'default audio roles'

            $results = @(Test-SSAudioDefaultRoles $Ctx $DeviceId)
            $ok = ($results.Count -eq 3)
            foreach ($roleResult in $results) {
                if (-not $roleResult.Ok) { $ok = $false }
            }
            if ($ok) {
                # Confirm after a short settle: a profile/engine restart can
                # still bounce the endpoint right after the set.
                Start-Sleep -Milliseconds 1000
                $confirm = @(Test-SSAudioDefaultRoles $Ctx $DeviceId)
                $confirmOk = ($confirm.Count -eq 3)
                foreach ($roleResult in $confirm) {
                    if (-not $roleResult.Ok) { $confirmOk = $false }
                }
                if ($confirmOk) {
                    return [pscustomobject]@{ Ok = $true; Results = $confirm; Policy = $policy }
                }
                $results = $confirm
            }

            Write-SSLog $Ctx 'warn' ('default roles attempt ' + [string]$attempt + ' mismatch: ' + (Get-SSAudioRoleSummary $results))
            if ($attempt -lt $Attempts) { Start-Sleep -Seconds 1 }
        }

        return [pscustomobject]@{ Ok = $false; Results = $results; Policy = $policy }
    } catch {
        Write-SSLog $Ctx 'error' ('default role set failed: ' + (Format-SSException $_))
        return [pscustomobject]@{ Ok = $false; Results = @(); Policy = $null }
    }
}

<#
.SYNOPSIS
    Formats role results for the step Detail.
#>
function Get-SSAudioRoleSummary {
    param([Parameter(Position = 0)] $Results)

    try {
        $parts = New-Object System.Collections.ArrayList
        foreach ($result in @($Results)) {
            $text = [string]$result.RoleName + '=' + [string]$result.Name
            if (-not $result.Ok) { $text = $text + ' (expected Voicemeeter Input)' }
            [void]$parts.Add($text)
        }
        return ($parts -join '; ')
    } catch {
        return 'role check unavailable'
    }
}

# ---------------------------------------------------------------------------
# Device selection (verified against Voicemeeter's own list)
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Resolves the device requested in $Ctx.Options, or $null.

.DESCRIPTION
    The UI passes OutputDevice (endpoint id) and AudioDevice (display name).
    Only an active Windows render endpoint is accepted; an option that cannot
    be resolved returns $null so the caller can fall back to the automatic
    selection (see Get-SSAudioRequestedLabel for the note).
#>
function Get-SSAudioRequestedDevice {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $idValues = New-Object System.Collections.ArrayList
        $nameValues = New-Object System.Collections.ArrayList

        foreach ($optionName in @('OutputDevice', 'AudioDevice', 'AudioOutput')) {
            $value = Get-SSOption $Ctx $optionName $null
            if ($null -eq $value) { continue }

            if ($value -is [string]) {
                $text = ([string]$value).Trim()
                if ([string]::IsNullOrWhiteSpace($text)) { continue }
                # A string may be an endpoint id or a display name.
                [void]$idValues.Add($text)
                [void]$nameValues.Add($text)
            } else {
                try {
                    $id = [string]$value.Id
                    if (-not [string]::IsNullOrWhiteSpace($id)) { [void]$idValues.Add($id.Trim()) }
                } catch { }
                try {
                    $name = [string]$value.Name
                    if (-not [string]::IsNullOrWhiteSpace($name)) { [void]$nameValues.Add($name.Trim()) }
                } catch { }
            }
        }

        # 1) Endpoint id (OutputDevice).
        foreach ($id in @($idValues)) {
            $device = Get-SSAudioDeviceById $id
            if ($device -and $device.Active) { return $device }
        }

        $devices = @(Get-SSAudioRenderDevices | Where-Object { $_.Active })

        # 2) Exact display name ("FriendlyName (Description)").
        foreach ($name in @($nameValues)) {
            foreach ($device in $devices) {
                if ((Get-SSAudioDeviceDisplayName $device) -ieq $name) { return $device }
            }
        }

        # 3) Exact friendly name, but only when it identifies one device.
        foreach ($name in @($nameValues)) {
            $exact = @($devices | Where-Object { $_.Name -ieq $name })
            if ($exact.Count -eq 1) { return $exact[0] }
            if ($exact.Count -gt 1) {
                $defaultDevice = Get-SSAudioDefaultDevice 0
                if ($defaultDevice) {
                    foreach ($device in $exact) {
                        if ($device.Id -ieq $defaultDevice.Id) { return $device }
                    }
                }
            }
        }

        # 4) Unique prefix match (UI may pass a shortened friendly name).
        foreach ($name in @($nameValues)) {
            if ($name.Length -lt 8) { continue }
            $matches = New-Object System.Collections.ArrayList
            foreach ($device in $devices) {
                $display = Get-SSAudioDeviceDisplayName $device
                if (($display -like ($name + '*')) -or ($name -like ($display + '*'))) { [void]$matches.Add($device) }
            }
            if ($matches.Count -eq 1) { return $matches[0] }
            if ($matches.Count -gt 1) {
                # Ambiguous label: prefer the current default when it is one of them.
                $defaultDevice = Get-SSAudioDefaultDevice 0
                if ($defaultDevice) {
                    foreach ($device in $matches) {
                        if ($device.Id -ieq $defaultDevice.Id) { return $device }
                    }
                }
                break
            }
        }

        Write-SSLog $Ctx 'warn' ('requested audio device not resolvable: ' + ((Get-SSAudioRequestedLabel $Ctx)))
        return $null
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Returns the requested device label for log/detail lines ('unknown' when empty).
#>
function Get-SSAudioRequestedLabel {
    param([Parameter(Position = 0)] $Ctx)

    try {
        foreach ($optionName in @('OutputDevice', 'AudioDevice', 'AudioOutput')) {
            $value = Get-SSOption $Ctx $optionName $null
            if ($null -eq $value) { continue }
            $text = ''
            if ($value -is [string]) {
                $text = [string]$value
            } else {
                try { $text = [string]$value.Name } catch { $text = '' }
                if ([string]::IsNullOrWhiteSpace($text)) {
                    try { $text = [string]$value.Id } catch { $text = '' }
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($text)) { return $text.Trim() }
        }
    } catch { }
    return 'unknown'
}

<#
.SYNOPSIS
    Returns ordered candidate devices for A1.

.DESCRIPTION
    Order: explicit option, live A1 (when it is a working MME device),
    current profile A1, current physical default, remaining active physical
    endpoints (alphabetical). Deduplicated by id.
#>
function Get-SSAudioCandidateDevices {
    param([Parameter(Position = 0)] $Ctx)

    $candidates = New-Object System.Collections.ArrayList
    $seen = @{}

    try {
        $requested = Get-SSAudioRequestedDevice $Ctx
        if ($requested) {
            $key = ([string]$requested.Id).ToLowerInvariant()
            if (-not $seen.ContainsKey($key)) {
                $seen[$key] = $true
                [void]$candidates.Add($requested)
            }
        }
    } catch { }

    try {
        # The device Voicemeeter is using right now wins over a stale stored
        # profile: an already correct layout must not be replaced.
        $livePath = Join-Path (Get-SSWorkDir $Ctx) 'voicemeeter-live.xml'
        $live = Get-SSVoiceMeeterSavedA1 $Ctx $livePath
        if ($live.Ok -and ([string]$live.Type -eq '1')) {
            $device = Find-SSAudioDeviceByProfileName $live.Name
            if ($device -and ($device.Name -notmatch $script:SSAudioExcludePattern)) {
                $key = ([string]$device.Id).ToLowerInvariant()
                if (-not $seen.ContainsKey($key)) {
                    $seen[$key] = $true
                    [void]$candidates.Add($device)
                }
            }
        }
    } catch { }

    try {
        $profilePath = Get-SSVoiceMeeterProfilePath
        if ($profilePath -and (Test-Path -LiteralPath $profilePath)) {
            $a1 = Read-SSVoiceMeeterProfileA1 $profilePath
            if (Test-SSVoiceMeeterA1Name $a1) {
                $device = Find-SSAudioDeviceByProfileName $a1
                if ($device -and ($device.Name -notmatch $script:SSAudioExcludePattern)) {
                    $key = ([string]$device.Id).ToLowerInvariant()
                    if (-not $seen.ContainsKey($key)) {
                        $seen[$key] = $true
                        [void]$candidates.Add($device)
                    }
                }
            }
        }
    } catch { }

    try {
        $defaultDevice = Get-SSAudioDefaultDevice 0
        if ($defaultDevice -and ($defaultDevice.Name -notmatch $script:SSAudioExcludePattern)) {
            $key = ([string]$defaultDevice.Id).ToLowerInvariant()
            if (-not $seen.ContainsKey($key)) {
                $seen[$key] = $true
                [void]$candidates.Add($defaultDevice)
            }
        }
    } catch { }

    try {
        $physical = @(Get-SSAudioRenderDevices | Where-Object {
            $_.Active -and ($_.Name -notmatch $script:SSAudioExcludePattern) -and -not [string]::IsNullOrWhiteSpace($_.Name)
        } | Sort-Object -Property Name)
        foreach ($device in $physical) {
            $key = ([string]$device.Id).ToLowerInvariant()
            if (-not $seen.ContainsKey($key)) {
                $seen[$key] = $true
                [void]$candidates.Add($device)
            }
        }
    } catch { }

    return @($candidates)
}

<#
.SYNOPSIS
    Picks the first candidate that Voicemeeter actually lists as output.

.DESCRIPTION
    The profile name depends on the driver: MME (default) uses the name
    truncated to 31 characters, WDM uses the full display name. Invalid
    candidates are skipped with a log warning. Returns $null when no
    candidate is usable - the caller must not write any profile then.
#>
function Select-SSVoiceMeeterOutputDevice {
    param(
        [Parameter(Position = 0)] $Ctx,
        [Parameter(Position = 1)][string] $Driver = 'mme'
    )

    try {
        $names = @(Get-SSVoiceMeeterDeviceNames $Ctx $Driver)
        Write-SSLog $Ctx 'debug' ('voicemeeter ' + $Driver + ' output devices: ' + [string]$names.Count)

        $skipped = New-Object System.Collections.ArrayList
        foreach ($device in @(Get-SSAudioCandidateDevices $Ctx)) {
            $display = Get-SSAudioDeviceDisplayName $device
            $profileName = Get-SSVoiceMeeterProfileDeviceName $display $Driver
            if (Test-SSVoiceMeeterDeviceName $Ctx $profileName $names) {
                return [pscustomobject]@{
                    Device  = $device
                    Name    = $profileName
                    Display = $display
                    Driver  = $Driver
                    Skipped = @($skipped)
                }
            }
            [void]$skipped.Add($display)
            Write-SSLog $Ctx 'warn' ('A1 device not in voicemeeter list, trying next: ' + $display + ' (' + $Driver + ')')
        }

        return $null
    } catch {
        Write-SSLog $Ctx 'error' ('A1 device selection failed: ' + (Format-SSException $_))
        return $null
    }
}

<#
.SYNOPSIS
    True when the user explicitly selected an output device.
#>
function Test-SSAudioDeviceOption {
    param([Parameter(Position = 0)] $Ctx)

    try {
        foreach ($name in @('AudioDevice', 'OutputDevice', 'AudioOutput')) {
            $value = Get-SSOption $Ctx $name $null
            if ($null -ne $value) {
                if ($value -is [string]) {
                    if (-not [string]::IsNullOrWhiteSpace($value)) { return $true }
                } else {
                    return $true
                }
            }
        }
        return $false
    } catch {
        return $false
    }
}

<#
.SYNOPSIS
    Ensures the HKCU Run entry for Voicemeeter. Returns $true when changed.
#>
function Set-SSVoiceMeeterAutostart {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $exe = Get-SSVoicemeeterExePath
        if (-not (Test-Path -LiteralPath $exe)) { return $false }

        $expected = '"' + $exe + '"'
        if (Test-SSRegistryValueEquals $script:SSVoiceMeeterAutostartKey $script:SSVoiceMeeterAutostartName $expected) {
            Write-SSLog $Ctx 'debug' 'voicemeeter autostart already set'
            return $false
        }

        $written = Set-SSRegistryValue $script:SSVoiceMeeterAutostartKey $script:SSVoiceMeeterAutostartName $expected 'String'
        if ($written) { Write-SSLog $Ctx 'info' ('voicemeeter autostart set: ' + $expected) }
        return $written
    } catch {
        Write-SSLog $Ctx 'warn' ('voicemeeter autostart failed: ' + (Format-SSException $_))
        return $false
    }
}

# ---------------------------------------------------------------------------
# Live A1 adoption (user changed A1 in the Voicemeeter window)
# ---------------------------------------------------------------------------

<#
.SYNOPSIS
    Returns the live Voicemeeter A1 as a usable selection, or $null.

.DESCRIPTION
    A setup run must not undo an output the user picked in the Voicemeeter
    window. Only a working MME A1 (type='1') on an active, non virtual render
    endpoint is adopted; an unset A1, another driver or a gone device returns
    $null so the stored wish / automatic selection still runs.
#>
function Get-SSAudioLiveA1Selection {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $work = Get-SSWorkDir $Ctx
        $livePath = Join-Path $work 'voicemeeter-live-a1.xml'
        $live = Get-SSVoiceMeeterSavedA1 $Ctx $livePath
        if (-not $live.Ok) {
            Write-SSLog $Ctx 'debug' ('live A1 not adoptable: ' + [string]$live.Detail)
            return $null
        }
        if ([string]$live.Type -ne '1') {
            Write-SSLog $Ctx 'debug' ('live A1 driver is not MME: type=' + [string]$live.Type)
            return $null
        }

        $device = Find-SSAudioDeviceByProfileName $live.Name
        if (-not $device) {
            Write-SSLog $Ctx 'debug' ('live A1 is not an active endpoint: ' + [string]$live.Name)
            return $null
        }
        if ($device.Name -match $script:SSAudioExcludePattern) {
            Write-SSLog $Ctx 'debug' ('live A1 is virtual: ' + [string]$live.Name)
            return $null
        }

        # Normalize to the MME name the profile accepts (31 character limit);
        # the resolved device stays the same.
        $display = Get-SSAudioDeviceDisplayName $device
        $profileName = Get-SSVoiceMeeterProfileDeviceName $display 'mme'
        if (-not (Test-SSVoiceMeeterA1Name $profileName)) {
            Write-SSLog $Ctx 'debug' ('live A1 has no usable MME name: ' + [string]$live.Name)
            return $null
        }

        return [pscustomobject]@{
            Device  = $device
            Name    = $profileName
            Display = $display
            Driver  = 'mme'
            Skipped = @()
        }
    } catch {
        return $null
    }
}

# ---------------------------------------------------------------------------
# Step contract
# ---------------------------------------------------------------------------

function Test-StepState {
    param([Parameter(Position = 0)] $Ctx)

    try {
        if (-not (Test-SSVoiceMeeterInstalled)) {
            return [pscustomobject]@{ Status = 'missing'; Detail = 'voicemeeterpro_x64.exe not installed' }
        }

        $details = New-Object System.Collections.ArrayList
        $running = Test-SSVoiceMeeterProcess
        if (-not $running) { [void]$details.Add('process not running') }

        $profilePath = Get-SSVoiceMeeterProfilePath
        $a1Name = $null
        $a1Type = $null
        $a1Device = $null
        if ($profilePath -and (Test-Path -LiteralPath $profilePath)) {
            $a1Info = Get-SSVoiceMeeterA1Info $profilePath
            $a1Name = $a1Info.Name
            $a1Type = $a1Info.Type
        }
        $profileOk = Test-SSVoiceMeeterA1Name $a1Name
        if (-not $profileOk) {
            [void]$details.Add('A1 not set')
        } elseif (([string]$a1Type -ne '1') -and ([string]$a1Type -ne '3')) {
            $profileOk = $false
            [void]$details.Add('A1 driver type unsupported (type=' + [string]$a1Type + ')')
        } else {
            $a1Device = Find-SSAudioDeviceByProfileName $a1Name
            if (-not $a1Device) {
                $profileOk = $false
                [void]$details.Add('A1 device not present: ' + [string]$a1Name)
            } elseif ($a1Device.Name -match $script:SSAudioExcludePattern) {
                $profileOk = $false
                [void]$details.Add('A1 device is virtual: ' + [string]$a1Name)
            }
        }

        $voiceMeeterInput = $null
        try { $voiceMeeterInput = @(Find-SSAudioDevice ('^' + [regex]::Escape($script:SSVoiceMeeterInputName) + '$')) | Select-Object -First 1 } catch { $voiceMeeterInput = $null }
        $expectedId = ''
        if ($voiceMeeterInput) { $expectedId = [string]$voiceMeeterInput.Id }

        $roles = @(Test-SSAudioDefaultRoles $Ctx $expectedId)
        $rolesOk = ($roles.Count -eq 3) -and ([string]::IsNullOrWhiteSpace($expectedId) -eq $false)
        foreach ($roleResult in $roles) {
            if (-not $roleResult.Ok) { $rolesOk = $false }
        }
        if (-not $rolesOk) { [void]$details.Add('default roles: ' + (Get-SSAudioRoleSummary $roles)) }

        # Report the resolved device: Voicemeeter MME entries are truncated to
        # 31 characters, the device is still known by its full display name.
        $a1Text = [string]$a1Name
        if ($a1Device) {
            $resolvedText = Get-SSAudioDeviceDisplayName $a1Device
            if (-not [string]::IsNullOrWhiteSpace($resolvedText)) { $a1Text = $resolvedText }
        }
        if ([string]::IsNullOrWhiteSpace($a1Text)) { $a1Text = 'none' }

        if ($running -and $profileOk -and $rolesOk) {
            return [pscustomobject]@{
                Status = 'ok'
                Detail = ('voicemeeter running; A1=' + $a1Text + '; roles=' + (Get-SSAudioRoleSummary $roles))
            }
        }
        return [pscustomobject]@{ Status = 'partial'; Detail = ($details -join '; ') }
    } catch {
        return [pscustomobject]@{ Status = 'missing'; Detail = ('probe failed: ' + (Format-SSException $_)) }
    }
}

function Invoke-Step {
    param([Parameter(Position = 0)] $Ctx)

    $items = New-Object System.Collections.ArrayList
    $installedNow = $false
    $roleSnapshot = $null
    $profilePath = $null
    $backupPath = $null
    $profileDone = $false
    $driver = 'mme'
    $usedFallback = $false
    $peakText = 'n/a'
    $runtimeOnly = $false
    $runtimeDone = $false
    $runtimeChanged = $false
    $runtimeA1 = ''
    $fallbackNote = ''
    $configuredName = ''

    try {
        Write-SSLog $Ctx 'info' 'step audio: start'
        Set-SSProgress $Ctx 2 'audio'

        $profilePath = Get-SSVoiceMeeterProfilePath
        if (-not $profilePath) { throw 'APPDATA unavailable' }

        # First-run original AppData profile (Undo-Step restores it once).
        $appDataBackup = Get-SSBackupPath $Ctx $script:SSVoiceMeeterAppDataBackup
        $null = Backup-SSFileOnce $Ctx $appDataBackup $profilePath

        # Backup + role snapshot before anything is touched.
        $backupPath = Backup-SSVoiceMeeterProfile $Ctx $profilePath
        $roleSnapshot = Get-SSAudioRoleSnapshot $Ctx
        $endpointBefore = Test-SSVoiceMeeterEndpoint
        $driver = Get-SSAudioDriver $Ctx

        if (-not (Test-SSVoiceMeeterInstalled)) {
            Install-SSVoiceMeeter $Ctx | Out-Null
            $installedNow = $true
            [void]$items.Add('install: voicemeeter banana (-i)')
        } else {
            [void]$items.Add('install: present')
        }

        Set-SSProgress $Ctx 58 'voicemeeter state'
        Start-SSVoiceMeeter $Ctx | Out-Null
        [void]$items.Add('process: running')

        $endpointUp = Wait-SSUntil $Ctx { Test-SSVoiceMeeterEndpoint } 60 2000 'Voicemeeter Input endpoint'
        if ($endpointUp) { [void]$items.Add('endpoint: Voicemeeter Input') } else { [void]$items.Add('endpoint: missing') }

        Set-SSProgress $Ctx 61 'voicemeeter remote'
        if (-not (Open-SSVoiceMeeterSession $Ctx 20)) {
            Restore-SSAudioRoleSnapshot $Ctx $roleSnapshot | Out-Null
            return New-SSResult $false 'failed' 'voicemeeter remote login failed' @($items)
        }
        [void]$items.Add('remote: session open')

        $voiceMeeterInput = $null
        try {
            $voiceMeeterInput = @(Find-SSAudioDevice ('^' + [regex]::Escape($script:SSVoiceMeeterInputName) + '$')) | Select-Object -First 1
        } catch {
            $voiceMeeterInput = $null
        }

        Set-SSProgress $Ctx 62 'A1 device check'
        $hasOption = Test-SSAudioDeviceOption $Ctx
        $selection = $null
        $selectionError = ''
        $selectionNote = ''

        # A device the user picked in the Voicemeeter window wins over the
        # stored profile: a setup run must not undo it. An explicit option
        # ($Ctx.Options.AudioDevice/OutputDevice) still wins over both.
        $configured = $null
        if (-not $hasOption) {
            $liveSelection = Get-SSAudioLiveA1Selection $Ctx
            if ($liveSelection) {
                $selection = $liveSelection
                $driver = 'mme'
                Write-SSLog $Ctx 'info' ('live A1 adopted: ' + $liveSelection.Name + ' (mme)')
            } else {
                # No usable live A1: the configured (desired) device from the
                # stored profile decides. When it is back it must win, so a
                # device-loss fallback never replaces the wish configuration.
                $configured = Resolve-SSAudioConfiguredDevice $Ctx
                if ($configured.Name) { $configuredName = [string]$configured.Name }

                if ($configured.Present) {
                    $display = Get-SSAudioDeviceDisplayName $configured.Device
                    $profileName = Get-SSVoiceMeeterProfileDeviceName $display $driver
                    $names = @(Get-SSVoiceMeeterDeviceNames $Ctx $driver)
                    if (Test-SSVoiceMeeterDeviceName $Ctx $profileName $names) {
                        $selection = [pscustomobject]@{
                            Device  = $configured.Device
                            Name    = $profileName
                            Display = $display
                            Driver  = $driver
                            Skipped = @()
                        }
                    } else {
                        Write-SSLog $Ctx 'warn' ('configured A1 device not listed by voicemeeter: ' + $display + '; automatic selection')
                    }
                } elseif ($configured.Name) {
                    # Device gone (e.g. unplugged USB headset): only the runtime
                    # state may move to the current physical default device.
                    $runtimeOnly = $true
                    $driver = 'mme'
                    $fallback = Resolve-SSPhysicalOutputDevice
                    if ($fallback) {
                        $display = Get-SSAudioDeviceDisplayName $fallback
                        $profileName = Get-SSVoiceMeeterProfileDeviceName $display $driver
                        $names = @(Get-SSVoiceMeeterDeviceNames $Ctx $driver)
                        if (Test-SSVoiceMeeterDeviceName $Ctx $profileName $names) {
                            $fallbackNote = 'configured A1 device missing: ' + $configured.Name + '; using ' + $display
                            Write-SSLog $Ctx 'warn' $fallbackNote
                            $selection = [pscustomobject]@{
                                Device  = $fallback
                                Name    = $profileName
                                Display = $display
                                Driver  = $driver
                                Skipped = @()
                            }
                        } else {
                            Write-SSLog $Ctx 'warn' ('fallback A1 device not listed by voicemeeter: ' + $display)
                        }
                    } else {
                        Write-SSLog $Ctx 'warn' ('no physical fallback for missing A1 device: ' + $configured.Name)
                    }
                }
            }
        }

        if ($hasOption) {
            # A device the user picked must not be silently replaced, but an
            # option that is not an active render endpoint falls back to the
            # automatic selection (with a note) instead of failing the step.
            $requested = Get-SSAudioRequestedDevice $Ctx
            if ($requested) {
                $display = Get-SSAudioDeviceDisplayName $requested
                $profileName = Get-SSVoiceMeeterProfileDeviceName $display $driver
                $names = @(Get-SSVoiceMeeterDeviceNames $Ctx $driver)
                if (-not (Test-SSVoiceMeeterDeviceName $Ctx $profileName $names)) {
                    $selectionError = 'requested output device not available in voicemeeter: ' + $display
                } else {
                    $selection = [pscustomobject]@{
                        Device  = $requested
                        Name    = $profileName
                        Display = $display
                        Driver  = $driver
                        Skipped = @()
                    }
                }
            } else {
                $selectionNote = 'requested output device not found: ' + (Get-SSAudioRequestedLabel $Ctx) + '; using automatic selection'
                Write-SSLog $Ctx 'warn' $selectionNote
            }
        }

        if ((-not $selection) -and (-not $selectionError)) {
            $selection = Select-SSVoiceMeeterOutputDevice $Ctx $driver
            if (-not $selection) {
                $physical = @(Get-SSAudioRenderDevices | Where-Object {
                    $_.Active -and ($_.Name -notmatch $script:SSAudioExcludePattern) -and -not [string]::IsNullOrWhiteSpace($_.Name)
                })
                if ($physical.Count -eq 0) {
                    $selectionError = 'no physical output device'
                } else {
                    $selectionError = 'no valid output device for A1'
                }
            }
        }

        if ($runtimeOnly -and $selection -and (-not $fallbackNote)) {
            $fallbackNote = 'configured A1 device missing: ' + $configuredName + '; using ' + (Get-SSAudioDeviceDisplayName $selection.Device)
            Write-SSLog $Ctx 'warn' $fallbackNote
        }

        if (-not $selection) {
            # Default roles are still required when only part of the install
            # is usable (Voicemeeter Input exists). Then report the failure.
            if ($voiceMeeterInput) {
                $roleFix = Set-AndVerify-SSAudioRoles $Ctx $voiceMeeterInput.Id 2
                if ($roleFix.Ok) {
                    [void]$items.Add('default: ' + (Get-SSAudioRoleSummary $roleFix.Results))
                } else {
                    [void]$items.Add('default: not set')
                    Write-SSLog $Ctx 'warn' 'default roles could not be set'
                }
            }
            Write-SSLog $Ctx 'error' ('step audio failed: ' + $selectionError)
            return New-SSResult $false 'failed' $selectionError @($items)
        }

        foreach ($skippedName in @($selection.Skipped)) {
            [void]$items.Add('output skipped: ' + [string]$skippedName)
        }
        if ($selectionNote) { [void]$items.Add('output: ' + $selectionNote) }
        if ($fallbackNote) { [void]$items.Add($fallbackNote) }
        [void]$items.Add('output: ' + $selection.Display + ' (' + $driver + ')')
        Write-SSLog $Ctx 'info' ('A1 device accepted: ' + $selection.Name + ' (' + $driver + ')')

        Set-SSProgress $Ctx 66 'voicemeeter profile'
        if ($runtimeOnly) {
            # Configured device is gone: adjust only the live state through a
            # temporary profile. AppData and ProgramData profiles stay as the
            # wish configuration so the device works again when it returns.
            $runtime = Set-SSVoiceMeeterRuntimeA1 $Ctx $selection.Name $driver
            if (-not $runtime.Ok) {
                Restore-SSAudioRoleSnapshot $Ctx $roleSnapshot | Out-Null
                Write-SSLog $Ctx 'error' ('runtime A1 fallback failed: ' + $runtime.Detail)
                return New-SSResult $false 'failed' ('cannot apply fallback A1: ' + $runtime.Detail) @($items)
            }
            $runtimeDone = $true
            $runtimeChanged = [bool]$runtime.Changed
            $runtimeA1 = [string]$runtime.Name
            $profileInfo = [pscustomobject]@{ Name = $runtimeA1 }
            [void]$items.Add('profile: kept (desired A1=' + $configuredName + ')')
            [void]$items.Add('runtime: A1=' + $runtimeA1 + ' (temporary profile)')
        } else {
            try {
                $profileInfo = Set-SSVoiceMeeterProfile $Ctx $selection.Name $profilePath $backupPath $driver
                $profileDone = $true
            } catch {
                $message = Format-SSException $_
                Restore-SSAudioRoleSnapshot $Ctx $roleSnapshot | Out-Null
                Write-SSLog $Ctx 'error' ('voicemeeter profile aborted: ' + $message)
                return New-SSResult $false 'failed' $message @($items)
            }
            [void]$items.Add('profile: A1=' + $profileInfo.Name + ' (type=' + $(if ($driver -ieq 'wdm') { '3' } else { '1' }) + ')')
            [void]$items.Add('remote: loaded, verified, saved')
        }

        if (-not $voiceMeeterInput) {
            try {
                $voiceMeeterInput = @(Find-SSAudioDevice ('^' + [regex]::Escape($script:SSVoiceMeeterInputName) + '$')) | Select-Object -First 1
            } catch {
                $voiceMeeterInput = $null
            }
        }
        if (-not $voiceMeeterInput) {
            Restore-SSAudioRoleSnapshot $Ctx $roleSnapshot | Out-Null
            return New-SSResult $false 'failed' 'Voicemeeter Input endpoint not found for default device' @($items)
        }

        # The test tone enters through the default device, so the roles must
        # be set before the audible check.
        Set-SSProgress $Ctx 71 'default device'
        $roleCheck = Set-AndVerify-SSAudioRoles $Ctx $voiceMeeterInput.Id 3
        if (-not $roleCheck.Ok) {
            $roleDetail = Get-SSAudioRoleSummary $roleCheck.Results
            Restore-SSAudioRoleSnapshot $Ctx $roleSnapshot | Out-Null
            [void]$items.Add('default: mismatch (' + $roleDetail + ')')
            return New-SSResult $false 'failed' ('default roles mismatch: ' + $roleDetail) @($items)
        }
        if ($roleCheck.Policy) {
            Write-SSLog $Ctx 'info' ('default role backend: ' + [string]$roleCheck.Policy.Mode + ' (' + [string]$roleCheck.Policy.Detail + ')')
        }
        [void]$items.Add('default: ' + (Get-SSAudioRoleSummary $roleCheck.Results))

        Set-SSProgress $Ctx 75 'audio test (3s)'
        $audioTest = Measure-SSAudioTestTone $Ctx $selection.Device.Id 3
        if ($audioTest.Measured) {
            $peakText = ([double]$audioTest.Peak).ToString('0.####', [System.Globalization.CultureInfo]::InvariantCulture)
            [void]$items.Add('audio: peak=' + $peakText + ' (' + $driver + ')')
        } else {
            Write-SSLog $Ctx 'warn' ('A1 audio test inconclusive: ' + $audioTest.Detail)
            [void]$items.Add('audio: meter unavailable (' + $audioTest.Detail + ')')
        }

        if ($audioTest.Measured -and (-not $audioTest.Ok)) {
            if ($driver -ieq 'wdm') {
                Write-SSLog $Ctx 'warn' ('A1 WDM produced no audio (peak=' + $peakText + '); switching to MME')
                $driver = 'mme'
                $mmeName = Get-SSVoiceMeeterProfileDeviceName $selection.Display $driver
                $mmeNames = @(Get-SSVoiceMeeterDeviceNames $Ctx $driver)

                if (-not (Test-SSVoiceMeeterDeviceName $Ctx $mmeName $mmeNames)) {
                    Restore-SSVoiceMeeterProfileFile $Ctx $backupPath $profilePath | Out-Null
                    $null = Set-AndVerify-SSAudioRoles $Ctx $voiceMeeterInput.Id 2
                    return New-SSResult $false 'failed' 'A1 set but no audio measured' @($items)
                }

                try {
                    $profileInfo = Set-SSVoiceMeeterProfile $Ctx $mmeName $profilePath $backupPath $driver
                    $usedFallback = $true
                    [void]$items.Add('profile: A1=' + $profileInfo.Name + ' (type=1, MME fallback)')
                } catch {
                    $message = Format-SSException $_
                    Restore-SSAudioRoleSnapshot $Ctx $roleSnapshot | Out-Null
                    return New-SSResult $false 'failed' $message @($items)
                }

                $roleCheck = Set-AndVerify-SSAudioRoles $Ctx $voiceMeeterInput.Id 3
                if (-not $roleCheck.Ok) {
                    $roleDetail = Get-SSAudioRoleSummary $roleCheck.Results
                    Restore-SSVoiceMeeterProfileFile $Ctx $backupPath $profilePath | Out-Null
                    Restore-SSAudioRoleSnapshot $Ctx $roleSnapshot | Out-Null
                    return New-SSResult $false 'failed' ('default roles mismatch: ' + $roleDetail) @($items)
                }

                Set-SSProgress $Ctx 80 'audio test MME (3s)'
                $audioTest = Measure-SSAudioTestTone $Ctx $selection.Device.Id 3
                if ($audioTest.Measured) {
                    $peakText = ([double]$audioTest.Peak).ToString('0.####', [System.Globalization.CultureInfo]::InvariantCulture)
                    [void]$items.Add('audio: peak=' + $peakText + ' (mme)')
                } else {
                    Write-SSLog $Ctx 'warn' ('A1 audio test inconclusive: ' + $audioTest.Detail)
                    [void]$items.Add('audio: meter unavailable (' + $audioTest.Detail + ')')
                }
            }

            if ($audioTest.Measured -and (-not $audioTest.Ok)) {
                Restore-SSVoiceMeeterProfileFile $Ctx $backupPath $profilePath | Out-Null
                # Keep the (already verified) default roles even though A1
                # could not be confirmed; the profile load can bounce them.
                $null = Set-AndVerify-SSAudioRoles $Ctx $voiceMeeterInput.Id 2
                Write-SSLog $Ctx 'error' ('A1 set but no audio measured (driver=' + $driver + ', peak=' + $peakText + ')')
                return New-SSResult $false 'failed' 'A1 set but no audio measured' @($items)
            }
        }

        if ($usedFallback) {
            [void]$items.Add('driver: mme (fallback from wdm)')
        } else {
            [void]$items.Add('driver: ' + $driver)
        }

        Set-SSProgress $Ctx 86 'autostart'
        $autostartChanged = Set-SSVoiceMeeterAutostart $Ctx
        if ($autostartChanged) { [void]$items.Add('autostart: set') } else { [void]$items.Add('autostart: present') }

        # A freshly installed Voicemeeter sink only exists after the service restart.
        if (($installedNow -or (-not $endpointBefore)) -and (Test-SSServiceRunning (Get-SSSunshineServiceName))) {
            try {
                Restart-Service -Name (Get-SSSunshineServiceName) -Force -ErrorAction Stop
                Set-SSProgress $Ctx 90 'sunshine restart (25s)'
                Start-Sleep -Seconds 25
                [void]$items.Add('sunshine: restarted (virtual sink)')
            } catch {
                [void]$items.Add('sunshine: restart failed')
                Write-SSLog $Ctx 'warn' ('sunshine restart failed: ' + (Format-SSException $_))
            }
        }

        Set-SSProgress $Ctx 92 'layout autostart'
        $layout = Install-SSVoiceMeeterLayout $Ctx $profilePath -PreserveProfile:$runtimeOnly
        if ($layout.Ok) {
            $taskText = 'layout task failed'
            if ($layout.TaskOk) { $taskText = 'task every 5 min (invisible via wscript)' }
            [void]$items.Add('layout: applied at logon (' + $layout.Script + '); ' + $taskText)
        } else {
            [void]$items.Add('layout: failed (' + [string]$layout.Detail + ')')
        }

        # Set and verify the default roles last: loading a Voicemeeter profile
        # can make Windows fall back to another VAIO endpoint.
        Set-SSProgress $Ctx 95 'default device'
        $finalRoleCheck = Set-AndVerify-SSAudioRoles $Ctx $voiceMeeterInput.Id 3
        if (-not $finalRoleCheck.Ok) {
            $roleDetail = Get-SSAudioRoleSummary $finalRoleCheck.Results
            Restore-SSAudioRoleSnapshot $Ctx $roleSnapshot | Out-Null
            [void]$items.Add('default: mismatch (' + $roleDetail + ')')
            return New-SSResult $false 'failed' ('default roles mismatch: ' + $roleDetail) @($items)
        }
        $roleResults = @($finalRoleCheck.Results)

        Set-SSProgress $Ctx 97 'audio done'
        $running = Test-SSVoiceMeeterProcess
        $finalA1 = Read-SSVoiceMeeterProfileA1 $profilePath

        $completed = ($profileDone -and (Test-SSVoiceMeeterA1Name $finalA1))
        if ($runtimeOnly -and $runtimeDone) { $completed = $true }

        if ($running -and $completed) {
            $effectiveA1 = $finalA1
            if ($runtimeOnly) { $effectiveA1 = $runtimeA1 }
            $code = 'already'
            if ($installedNow -or $autostartChanged -or $usedFallback -or ($runtimeOnly -and $runtimeChanged)) { $code = 'installed' }
            $detail = 'voicemeeter ready; A1=' + $effectiveA1 + '; driver=' + $driver + '; peak=' + $peakText + '; roles=' + (Get-SSAudioRoleSummary $roleResults)
            if ($selectionNote) { $detail = $detail + '; ' + $selectionNote }
            if ($fallbackNote) { $detail = $detail + '; ' + $fallbackNote }
            if ($runtimeOnly) { $detail = $detail + '; profile kept (desired A1=' + $configuredName + ')' }
            return New-SSResult $true $code $detail @($items)
        }

        return New-SSResult $false 'failed' ('voicemeeter incomplete; running=' + [string]$running + '; A1=' + [string]$finalA1) @($items)
    } catch {
        $message = Format-SSException $_
        Write-SSLog $Ctx 'error' ('step audio failed: ' + $message)
        if ((-not $profileDone) -and (-not $runtimeOnly)) {
            try { Restore-SSVoiceMeeterProfileFile $Ctx $backupPath $profilePath | Out-Null } catch { }
        }
        try { Restore-SSAudioRoleSnapshot $Ctx $roleSnapshot | Out-Null } catch { }
        return New-SSResult $false 'failed' $message @($items)
    }
}

function Undo-Step {
    param([Parameter(Position = 0)] $Ctx)

    try {
        $removed = New-Object System.Collections.ArrayList
        $restored = New-Object System.Collections.ArrayList

        # 1) Remove the layout watchdog task.
        $taskDelete = Invoke-SSProcess $Ctx 'schtasks.exe' ('/Delete /TN "' + $script:SSVoiceMeeterLayoutTask + '" /F') 60 -Capture -Label 'layout-task-delete'
        if ($taskDelete.ExitCode -eq 0) {
            [void]$removed.Add('task ' + $script:SSVoiceMeeterLayoutTask)
        }

        # 2) Remove the logon shortcut the step created.
        $startup = [Environment]::GetFolderPath('Startup')
        if (-not [string]::IsNullOrWhiteSpace($startup)) {
            $shortcutPath = Join-Path $startup $script:SSVoiceMeeterLayoutShortcut
            if (Test-Path -LiteralPath $shortcutPath) {
                Remove-Item -LiteralPath $shortcutPath -Force -ErrorAction Stop
                [void]$removed.Add('shortcut ' + $script:SSVoiceMeeterLayoutShortcut)
            }
        }

        # 3) Remove generated layout files; log files are kept on purpose.
        if (Test-Path -LiteralPath $script:SSVoiceMeeterLayoutDir) {
            $generated = @(
                $script:SSVoiceMeeterLayoutScript,
                $script:SSVoiceMeeterLayoutVbs,
                $script:SSVoiceMeeterLayoutProfile,
                'apply-check.xml',
                'apply-runtime.xml'
            )
            foreach ($name in $generated) {
                $file = Join-Path $script:SSVoiceMeeterLayoutDir $name
                if (Test-Path -LiteralPath $file) {
                    Remove-Item -LiteralPath $file -Force -ErrorAction Stop
                    [void]$removed.Add($name)
                }
            }
        }

        # 4) Restore the original AppData profile when the backup exists.
        $backup = Get-SSBackupPath $Ctx $script:SSVoiceMeeterAppDataBackup
        $profilePath = Get-SSVoiceMeeterProfilePath
        if ((Test-Path -LiteralPath $backup) -and (-not [string]::IsNullOrWhiteSpace($profilePath))) {
            if (-not (Test-SSFileEqual $profilePath $backup)) {
                $directory = Split-Path -Parent $profilePath
                if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
                    New-Item -ItemType Directory -Force -Path $directory -ErrorAction Stop | Out-Null
                }
                Copy-Item -LiteralPath $backup -Destination $profilePath -Force -ErrorAction Stop
                [void]$restored.Add('appdata profile')
            }
        }

        if (($removed.Count -eq 0) -and ($restored.Count -eq 0)) {
            return [pscustomobject]@{ Ok = $true; Detail = 'nothing to undo' }
        }

        $parts = New-Object System.Collections.ArrayList
        if ($removed.Count -gt 0) { [void]$parts.Add('removed: ' + ($removed -join ', ')) }
        if ($restored.Count -gt 0) { [void]$parts.Add('restored: ' + ($restored -join ', ')) }
        return [pscustomobject]@{ Ok = $true; Detail = ($parts -join '; ') }
    } catch {
        return [pscustomobject]@{ Ok = $false; Detail = (Format-SSException $_) }
    }
}
