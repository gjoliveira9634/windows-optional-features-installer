#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Install missing Features on Demand on the running Windows installation.
.DESCRIPTION
    Uses the Windows capability inventory and the configured DISM content sources.
    Installs sequentially, checks component store health and never initiates a restart.
    Repeat the same command after a requested restart to continue with missing items.
.PARAMETER CheckOnly
    Check readiness and the capability inventory without requesting installations.
.PARAMETER SkipLanguageFeatures
    Do not request optional language, speech, handwriting, or OCR capabilities.
.PARAMETER IncludeSenseClient
    Allow Microsoft Defender for Endpoint's SENSE capability to be installed on a
    supported edition. Microsoft documents that it cannot be uninstalled afterward.
#>
[CmdletBinding()]
param(
    [Alias('SomenteVerificar')]
    [switch]$CheckOnly,
    [switch]$SkipLanguageFeatures,
    [switch]$IncludeSenseClient
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$dismExe = Join-Path $env:windir 'System32\dism.exe'
$cbsKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
$wuKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update'
$languagePattern = 'Language\.|Speech\.|Handwriting\.|TextToSpeech\.|OCR\.'
$script:StatusPath = $null
$script:Inventory = $null
$script:InventoryTime = $null
$script:NeedsRefresh = $false
$script:Baseline = $null
$script:ExitCode = 0

function Write-Status([string]$Message) {
    $line = "[$(Get-Date -Format 'HH:mm:ss')] $Message"
    Write-Host $line
    if ($script:StatusPath) { Add-Content -LiteralPath $script:StatusPath -Value $line -Encoding UTF8 }
}

function Stop-Run([string]$Reason, [int]$Code = 1) {
    $script:ExitCode = $Code
    throw [InvalidOperationException]::new($Reason)
}

function Start-PowerRequest {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace OptionalFeatures {
    public sealed class StayAwake : IDisposable {
        // Includes the largest member of the native REASON_CONTEXT union.
        [StructLayout(LayoutKind.Sequential)]
        struct ReasonContext {
            public uint Version, Flags;
            public IntPtr Message;
            public uint UnusedId, UnusedCount;
            public IntPtr UnusedStrings;
        }

        const int SystemRequired = 1;
        const uint SimpleString = 1;
        [DllImport("kernel32.dll", ExactSpelling=true, SetLastError=true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        static extern SafeFileHandle PowerCreateRequest(ref ReasonContext context);
        [DllImport("kernel32.dll", ExactSpelling=true, SetLastError=true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        static extern bool PowerSetRequest(SafeFileHandle handle, int type);
        [DllImport("kernel32.dll", ExactSpelling=true, SetLastError=true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        static extern bool PowerClearRequest(SafeFileHandle handle, int type);

        readonly SafeFileHandle handle;
        StayAwake(SafeFileHandle handle) { this.handle = handle; }
        public static StayAwake Acquire() {
            IntPtr message = Marshal.StringToHGlobalUni("Installing Windows optional capabilities");
            SafeFileHandle handle = null;
            try {
                var context = new ReasonContext { Version=0, Flags=SimpleString, Message=message };
                handle = PowerCreateRequest(ref context);
                int error = Marshal.GetLastWin32Error();
                if (handle == null || handle.IsInvalid) throw new Win32Exception(error);
                if (!PowerSetRequest(handle, SystemRequired)) throw new Win32Exception(Marshal.GetLastWin32Error());
                return new StayAwake(handle);
            } catch {
                if (handle != null) handle.Dispose();
                throw;
            } finally {
                Marshal.FreeHGlobal(message);
            }
        }
        public void Dispose() {
            if (handle.IsClosed) return;
            try { PowerClearRequest(handle, SystemRequired); }
            finally { handle.Dispose(); }
        }
    }
}
'@
    [OptionalFeatures.StayAwake]::Acquire()
}

function New-UpdateInspector {
    $session = New-Object -ComObject 'Microsoft.Update.Session'
    $session.CreateUpdateInstaller()
}

function Get-ServicingState {
    $busy = @(Get-Process -Name 'dism','sfc','SetupHost','SetupPlatform' -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty Name -Unique)
    $updateBusy = $script:UpdateInspector.IsBusy
    if ($null -eq $updateBusy) { throw 'Could not determine Windows Update activity.' }
    if ($updateBusy) { $busy += 'Windows Update installer' }
    if (Test-Path "$cbsKey\RebootInProgress") { $busy += 'CBS\RebootInProgress' }
    $restart = @(foreach ($name in 'RebootPending','PackagesPending') { if (Test-Path "$cbsKey\$name") { "CBS\$name" } })
    if (Test-Path "$wuKey\RebootRequired") { $restart += 'Windows Update\RebootRequired' }
    if (Test-Path -LiteralPath "$env:windir\WinSxS\pending.xml") { $restart += 'CBS\pending.xml' }
    [pscustomobject]@{ Busy = $busy; Restart = $restart }
}

function Wait-ServicingIdle([switch]$NoWait) {
    $last = ''
    $restartOnlyWaits = 0
    for ($pass = 0; ; $pass++) {
        $state = Get-ServicingState
        $reasons = @($state.Busy) + @($state.Restart)
        if (-not $reasons.Count) { return }
        $message = $reasons -join '; '
        # Don't count the time an installer is active against the idle restart grace period.
        if ($state.Busy.Count) { $restartOnlyWaits = 0 }
        if ($NoWait -or $pass -ge 40 -or $restartOnlyWaits -ge 4) {
            if ($state.Busy.Count) { Stop-Run "Another servicing operation is active ($message). Let it finish and rerun." 2 }
            Stop-Run "Windows reports pending servicing ($message). Check Windows Update; restart normally if Windows requests it, then rerun." 2
        }
        if ($message -ne $last) { Write-Status "Waiting for Windows servicing: $message"; $last = $message }
        if (-not $state.Busy.Count) { $restartOnlyWaits++ }
        Start-Sleep -Seconds 15
    }
}

function Assert-FreeSpace {
    $drive = [IO.DriveInfo]::new($env:SystemDrive + '\')
    if ($drive.AvailableFreeSpace -lt 20GB) {
        Stop-Run "Less than 20 GiB free on $($env:SystemDrive). Free up space before continuing." 2
    }
}

function Read-Capabilities {
    Dism\Get-WindowsCapability -Online -ErrorAction Stop | Select-Object Name,@{Name='State';Expression={[string]$_.State}}
}

function Update-Inventory {
    $items = @(Read-Capabilities)
    if (-not $items.Count) { throw 'Windows returned an empty capability inventory.' }
    $map = @{}
    foreach ($item in $items) {
        if ($item.Name -notmatch '^[a-z0-9._~-]+$' -or $map.ContainsKey($item.Name)) { throw "Invalid or duplicate capability name: $($item.Name)" }
        if ([string]::IsNullOrWhiteSpace($item.State)) { throw "Unknown state in inventory: $($item.Name)" }
        $map[$item.Name] = $item.State
    }
    if ($script:Baseline) {
        $disappeared = @($script:Baseline.Keys | Where-Object { -not $map.ContainsKey($_) })
        if ($disappeared.Count) { Stop-Run "The capability catalog changed during this run (missing: $($disappeared -join ', ')). Review before retrying." }
    }
    $script:Inventory = $items
    $script:InventoryTime = Get-Date -Format o
    $script:NeedsRefresh = $false
    return $map
}

function Get-SelectedCapabilities {
    if ($SkipLanguageFeatures) { $script:Inventory | Where-Object Name -NotMatch $languagePattern }
    else { $script:Inventory }
}

function Assert-InventorySafe {
    $pending = @($script:Inventory | Where-Object { $_.State -match 'Pending' -or $_.State -in 'PartiallyInstalled','Unknown' })
    if ($pending.Count) { Stop-Run "Windows reported pending, partial, or unknown capability state: $($pending.Name -join ', '). Review before continuing." 2 }
}

function Invoke-DismNative([string[]]$Arguments, [string]$Label) {
    $base = Join-Path $report $Label
    $log = "$base.dism.log"
    $outFile = "$base.stdout.txt"
    $errFile = "$base.stderr.txt"
    $argsToRun = @('/English','/Online','/NoRestart') + $Arguments + @('/LogPath:"{0}"' -f $log)
    $child = Start-Process -FilePath $dismExe -ArgumentList ($argsToRun -join ' ') -WorkingDirectory (Split-Path -Parent $dismExe) -NoNewWindow -Wait -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    try {
        if ($null -eq $child.ExitCode) { throw "DISM did not report an exit code. See $log" }
        $rc = [int]$child.ExitCode
    } finally { $child.Dispose() }
    $raw = '0x{0:X8}' -f $rc
    $code = $raw
    if ($rc -notin 0,1641,3010) {
        $hit = if (Test-Path -LiteralPath $log) { Select-String -LiteralPath $log -Pattern 'DISM\.EXE:\s+DISM Package Manager processed the command line but failed\. HRESULT=([0-9a-f]{8})' | Select-Object -Last 1 }
        if ($hit) { $code = '0x' + $hit.Matches[0].Groups[1].Value.ToUpperInvariant() }
        elseif ($rc -gt 0 -and $rc -le 65535) { $code = '0x8007{0:X4}' -f $rc }
    }
    [pscustomobject]@{ Exit = $rc; Raw = $raw; Code = $code; Log = (Split-Path -Leaf $log); Text = (Get-Content -LiteralPath ($outFile,$errFile) -Raw) -join "`n" }
}

function Assert-StoreHealthy([string]$Label, [switch]$Full) {
    $operation = if ($Full) { '/ScanHealth' } else { '/CheckHealth' }
    if ($Full) { Write-Status 'Scanning the component store with DISM /ScanHealth.' }
    Wait-ServicingIdle -NoWait:$CheckOnly
    $check = Invoke-DismNative -Arguments @('/Cleanup-Image',$operation) -Label $Label
    if ($check.Exit -eq 1641) { Stop-Run "$operation reported a restart initiated by Windows. See $($check.Log)." 2 }
    if ($check.Exit -eq 3010) { Stop-Run "$operation reported that a restart is required. See $($check.Log)." 2 }
    if ($check.Exit -ne 0 -or $check.Text -notmatch 'No component store corruption detected\.?') {
        Stop-Run "DISM did not confirm a healthy component store ($operation, $($check.Code)). See $($check.Log) and $Label.stdout.txt."
    }
}

function Get-CapabilityPriority([string]$Name) {
    # Install known prerequisites first and leave LA57 until after the other features.
    switch -Wildcard ($Name) {
        'Tpm.TpmDiagnostics~*' { return 0 }
        'Rsat.ServerManager.Tools~*' { return 1 }
        'Rsat.ActiveDirectory.DS-LDS.Tools~*' { return 2 }
        'Rsat.FileServices.Tools~*' { return 3 }
        'SNMP.Client~*' { return 4 }
        'Language.Basic~*' { return 11 }
        'Language.Fonts.*' { return 12 }
        'Language.TextToSpeech~*' { return 13 }
        'Language.Speech~*' { return 15 }
        'Language.*' { return 14 }
        'Windows.Kernel.LA57~*' { return 30 }
        default { return 10 }
    }
}

function Install-RemainingCapabilities {
    # Only transport failures earn one retry. Stop rather than force servicing errors.
    $transient = @('0x80072EE2','0x80072EFD','0x80072EFE','0x80072EE7','0x8024401C','0x80244022','0x80244023')
    $itemOnly = @('0x800F081E','0x800F080C')
    $sourceMissing = @('0x800F081F','0x800F0950')
    $sourceFailures = 0
    $plan = @(Get-SelectedCapabilities | Where-Object State -NE Installed |
        Sort-Object @{Expression={ Get-CapabilityPriority $_.Name }}, Name)
    Write-Status "Capabilities to check for installation: $($plan.Count). DISM uses the configured Windows servicing sources."
    if (-not $plan.Count) {
        Assert-StoreHealthy 'health-check'
        Wait-ServicingIdle
        $null = Update-Inventory
        Assert-InventorySafe
        return
    }

    Assert-FreeSpace
    Assert-StoreHealthy 'health-before' -Full
    $attempts = 0
    $index = 0
    foreach ($item in $plan) {
        $index++
        $name = $item.Name
        for ($try = 1; $try -le 2; $try++) {
            Wait-ServicingIdle
            $states = Update-Inventory
            Assert-InventorySafe
            $beforeState = $states[$name]
            if ($beforeState -eq 'Installed') { Write-Status "Already installed: $name"; break }
            if ($beforeState -eq 'Superseded') { Write-Status "Not requested: Windows reports $name as Superseded."; break }
            if ($name -like 'Microsoft.Windows.Sense.Client~*' -and -not $IncludeSenseClient) {
                Write-Status "Not requested: $name cannot be uninstalled once added. Use -IncludeSenseClient only if you want this permanent change."
                break
            }
            Assert-FreeSpace
            Wait-ServicingIdle
            $label = 'item-{0:D3}' -f (++$attempts)
            $started = Get-Date -Format o
            Write-Status "($index/$($plan.Count)) Installing $name (attempt $try; previous state: $beforeState). Log: $label.dism.log"
            $script:NeedsRefresh = $true
            $native = Invoke-DismNative -Arguments @('/Add-Capability',"/CapabilityName:$name") -Label $label
            [pscustomobject]@{ Time = $started; Name = $name; Attempt = $try; Before = $beforeState; NativeExit = $native.Raw; HRESULT = $native.Code; Log = $native.Log } |
                Export-Csv -LiteralPath (Join-Path $report 'attempts.csv') -Append -NoTypeInformation -Encoding UTF8
            Write-Status "DISM: $($native.Code) (native exit $($native.Raw))."
            if ($native.Exit -eq 1641) { Stop-Run "Windows reports a restart already initiated for $name. Do not start another restart while Windows is working." 2 }
            if ($native.Exit -eq 3010) { Stop-Run "Windows requires a restart to finish $name. Restart normally after this script exits, then rerun the same command." 2 }
            if ($native.Exit -ne 0 -and $native.Code -notin ($transient + $itemOnly + $sourceMissing)) {
                Stop-Run "Failed to install $name ($($native.Code)). Stopping the queue rather than forcing a servicing failure. See $($native.Log)."
            }
            Wait-ServicingIdle
            $states = Update-Inventory
            Assert-InventorySafe
            $verifyFully = $native.Code -in ($transient + $sourceMissing)
            Assert-StoreHealthy "$label-health" -Full:$verifyFully
            if ($states[$name] -eq 'Installed') {
                $sourceFailures = 0
                Write-Status "Install confirmed: $name"
                break
            }
            if ($native.Code -in $itemOnly) { Write-Status "Windows did not accept $name ($($native.Code)). Continuing with other items."; break }
            if ($native.Code -in $sourceMissing) {
                $sourceFailures++
                if ($sourceFailures -ge 2) { Stop-Run "The configured source has failed twice without a successful install in between. Last: $name ($($native.Code)). Check the source and logs before retrying." 2 }
                Write-Status "Source unavailable for $name ($($native.Code)). The health scan passed; trying other items."
                break
            }
            if ($native.Code -in $transient) {
                if ($try -eq 2) { Stop-Run "Windows Update transport failed twice for $name ($($native.Code)). Check connectivity before retrying." 2 }
                Write-Status 'Temporary transport failure. Will check again and retry once in 60 seconds.'
                Start-Sleep -Seconds 60
                continue
            }
            if ($name -eq 'DirectX.Configuration.Database~~~~0.0.1.0') {
                Write-Status 'The DirectX database did not stay Installed. Windows can replace it with a newer online version; will not retry it in this run.'
                break
            }
            Stop-Run "DISM reported success, but Windows did not confirm Installed for $name (state: $($states[$name]))."
        }
    }
    Assert-StoreHealthy 'health-after' -Full
    Wait-ServicingIdle
    $null = Update-Inventory
    Assert-InventorySafe
}

if ($PSVersionTable.PSEdition -ne 'Desktop' -or ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess)) {
    throw 'Start the native Windows powershell.exe (Windows PowerShell 5.1) as administrator.'
}
$mutex = [Threading.Mutex]::new($false,'Global\WindowsOptionalCapabilitiesSafeInstall')
$locked = $false
$power = $null
try {
    try { $locked = $mutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { Stop-Run 'Another instance of this installer is running.' 2 }
    $runId = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
    $report = Join-Path $env:LOCALAPPDATA "WindowsOptionalFeaturesInstaller\Reports\$runId"
    New-Item -ItemType Directory -Path $report | Out-Null
    $script:StatusPath = Join-Path $report 'summary.txt'
    Write-Status "Report: $report"
    $scope = if ($SkipLanguageFeatures) { 'excluding language features' } else { 'including language features' }
    Write-Status "Scope: Windows Features on Demand, $scope."
    $script:UpdateInspector = New-UpdateInspector
    if (-not $CheckOnly) {
        $power = Start-PowerRequest
        Write-Status 'Idle-sleep prevention requested. Keep the PC plugged in, the lid open, and this terminal running.'
    }
    Wait-ServicingIdle -NoWait:$CheckOnly
    $script:Baseline = Update-Inventory
    $script:Inventory | Export-Csv -LiteralPath (Join-Path $report 'before.csv') -NoTypeInformation -Encoding UTF8
    Assert-InventorySafe
    if ($CheckOnly) {
        Assert-StoreHealthy 'check-only'
        Write-Status 'Check only: no DISM installation requested.'
    } else {
        Install-RemainingCapabilities
        if (@(Get-SelectedCapabilities | Where-Object State -NE Installed).Count) { $script:ExitCode = 2 }
    }
} catch {
    if ($script:ExitCode -eq 0) { $script:ExitCode = 1 }
    $failure = $_.Exception.Message
    try { Write-Status "Stopped: $failure" }
    catch { Write-Warning "Could not write the stop reason to the report: $($_.Exception.Message)" }
} finally {
    try {
        if ($script:Inventory) {
            $selected = @(Get-SelectedCapabilities)
            $missing = @($selected | Where-Object State -NE Installed | Sort-Object Name)
            $script:Inventory | Export-Csv -LiteralPath (Join-Path $report 'after.csv') -NoTypeInformation -Encoding UTF8
            if ($missing.Count) { $missing | Export-Csv -LiteralPath (Join-Path $report 'pending.csv') -NoTypeInformation -Encoding UTF8 }
            $new = @($selected | Where-Object { $_.State -eq 'Installed' -and $script:Baseline[$_.Name] -ne 'Installed' })
            Write-Status "Last verified inventory ($script:InventoryTime): $($selected.Count - $missing.Count)/$($selected.Count) installed ($($new.Count) new), $($missing.Count) pending."
            if ($script:NeedsRefresh) { Write-Status 'The last attempt was not rechecked in the inventory. See attempts.csv and the DISM log.' }
            if (-not $CheckOnly -and $script:ExitCode -eq 0) { Write-Status 'Complete: every capability in the selected scope is Installed.' }
        }
        if ($script:StatusPath) { Write-Status "Finished. Report: $report" }
    } catch {
        if ($script:ExitCode -eq 0) { $script:ExitCode = 1 }
        Write-Warning "Could not finish the report: $($_.Exception.Message)"
    } finally {
        try { if ($power) { $power.Dispose() } }
        finally {
            try { if ($locked) { $mutex.ReleaseMutex() } }
            finally { $mutex.Dispose() }
        }
    }
}
exit $script:ExitCode
